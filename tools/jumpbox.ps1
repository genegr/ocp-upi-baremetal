<#
.SYNOPSIS
  Create and initialize a Docker jump box on vSphere from a Windows workstation, before any toolbox exists; or
  destroy one (-Destroy).

.DESCRIPTION
  The bootstrap of this project (the Linux twin is tools/jumpbox.sh). Needs only what Windows ships: PowerShell,
  the OpenSSH client, tar.exe. Reads jumpboxes/<Name>.yaml, then:
    1. downloads the pinned OpenTofu (tools/bootstrap.env) and the pinned OVA (image.url) into .state/,
       checksum-verified; creates the toolbox SSH key .state/ssh/id_ed25519 if missing;
    2. asks for the vCenter credentials (or takes VSPHERE_USER / VSPHERE_PASSWORD) and hands them to OpenTofu as
       TF_VAR_* in this process's environment only, never on a command line;
    3. plans platforms/<platform>/jumpbox (state .state/jumpboxes/<Name>/), refuses a plan that destroys anything,
       applies after a typed "yes" (or -AutoApprove); a DHCP box's address comes from the module's output;
    4. waits for cloud-init and checks Docker;
    5. initializes the box: copies the repository (like tools/sync.sh), the SSH key and this jump box's OpenTofu
       state into ~/<RemoteDir>/.state, creates the vault password, builds the toolbox image.
  From then on the jump box manages itself (playbooks/jumpbox.yml); this workstation's state copy is retired
  (terraform.tfstate.handed-over). Re-running is safe: nothing is created twice and files already in the jump box's
  .state are never overwritten.

  -Destroy: a jump box can't destroy itself, so its workstation does. The state comes back from the box first (the
  handed-over copy only if the box doesn't answer); the destroy plan is applied only after the jump box's name is
  typed (or given as -ConfirmName). Never the machine this runs on.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\jumpbox.ps1 -Name jumpbox
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\jumpbox.ps1 -Name jumpbox -PlanOnly
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools\jumpbox.ps1 -Name jumpbox -Destroy
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$RemoteDir = 'ocp-upi',
    [switch]$PlanOnly,
    [switch]$AutoApprove,   # apply without the typed yes; a plan that destroys anything is still refused
    [switch]$Destroy,
    [string]$ConfirmName    # -Destroy without the prompt: must be the jump box's name
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest crawls with the progress bar on

$Root = Split-Path -Parent $PSScriptRoot
$Config = Join-Path $Root "jumpboxes\$Name.yaml"
$State = Join-Path $Root '.state'
$JDir = Join-Path $State "jumpboxes\$Name"
$Key = Join-Path $State 'ssh\id_ed25519'
$Tar = Join-Path $env:SystemRoot 'System32\tar.exe'   # not Git's GNU tar, which reads C: as a remote host
$TfState = Join-Path $JDir 'terraform.tfstate'
$HandedOver = "$TfState.handed-over"

if (-not (Test-Path $Config)) { throw "No $Config. Copy jumpboxes\example.yaml to it and fill it in." }
if ((Test-Path $HandedOver) -and -not $Destroy) {
    throw "Jump box $Name manages itself now (its toolbox holds the state): use playbooks/jumpbox.yml there."
}
foreach ($d in "$State\bin", "$State\cache", "$State\ssh", "$State\tofu-console", $JDir) {
    New-Item -ItemType Directory -Force $d | Out-Null
}

function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $Exe) $($Arguments[0]) failed (exit $LASTEXITCODE)" }
}

function Get-Verified([string]$Url, [string]$Path, [string]$Sha256) {
    if ((Test-Path $Path) -and (Get-FileHash $Path -Algorithm SHA256).Hash -eq $Sha256.ToUpper()) { return }
    Write-Host "Downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile "$Path.part" -UseBasicParsing
    $got = (Get-FileHash "$Path.part" -Algorithm SHA256).Hash
    if ($got -ne $Sha256.ToUpper()) { Remove-Item "$Path.part"; throw "Checksum mismatch for ${Url}: $got" }
    Move-Item -Force "$Path.part" $Path
}

# The jumpbox output recorded in a state file (address, user), or $null.
function Get-StateBox([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    $s = Get-Content $Path -Raw | ConvertFrom-Json
    if ($s.outputs -and $s.outputs.jumpbox) { return $s.outputs.jumpbox.value }
    return $null
}

# --- 1. OpenTofu, the config, the image, the SSH key ----------------------------------------------------------------
$Pins = @{}
foreach ($line in Get-Content (Join-Path $Root 'tools\bootstrap.env')) {
    if ($line -match '^([A-Z0-9_]+)=(.+)$') { $Pins[$Matches[1]] = $Matches[2].Trim() }
}
$TofuVersion = $Pins['TOFU_VERSION']
$Tofu = Join-Path $State "bin\tofu-$TofuVersion\tofu.exe"
if (-not (Test-Path $Tofu)) {
    $zip = Join-Path $State "cache\tofu_${TofuVersion}_windows_amd64.zip"
    Get-Verified "https://github.com/opentofu/opentofu/releases/download/v$TofuVersion/tofu_${TofuVersion}_windows_amd64.zip" `
        $zip $Pins['TOFU_SHA256_WINDOWS_AMD64_ZIP']
    Expand-Archive -Force $zip -DestinationPath (Split-Path $Tofu)
}

# OpenTofu reads the YAML (no YAML parser needed here): its console evaluates against the config file.
function Get-Config([string]$Expr) {
    $cfg = "yamldecode(file(`"$($Config -replace '\\', '/')`"))"
    $out = "jsonencode($($Expr -replace 'CFG', $cfg))" | & $Tofu "-chdir=$State\tofu-console" console
    if ($LASTEXITCODE -ne 0) { throw "Cannot read $Expr from $Config" }
    # An HCL string holding JSON. Assigned first: Windows PowerShell's ConvertFrom-Json writes an array as one item,
    # and returning the variable enumerates it, so @(Get-Config ...) gets the elements.
    $value = (($out -join "`n") | ConvertFrom-Json) | ConvertFrom-Json
    return $value
}
$Platform = Get-Config 'CFG.platform'
$User = Get-Config 'try(CFG.user, "ocpadmin")'
# The static addresses (none with DHCP).
$Addresses = @(Get-Config 'concat(try([CFG.ip], []), try(CFG.extra_ips, []), flatten([for n in try(CFG.extra_nics, []) : concat([n.ip], try(n.extra_ips, []))]))')
$ImageUrl = Get-Config 'CFG.image.url'
# The provider checks the OVA on every plan of an existing VM, a destroy included.
$Ova = Join-Path $State ("cache\" + ($ImageUrl -split '/')[-2] + '-' + ($ImageUrl -split '/')[-1])
Get-Verified $ImageUrl $Ova (Get-Config 'CFG.image.sha256')

if (-not (Test-Path $Key)) {
    # An empty passphrase: Windows PowerShell (and pwsh < 7.3) drops a bare "" argument.
    $modern = $PSVersionTable.PSVersion.Major -ge 7 -and $null -ne $PSNativeCommandArgumentPassing -and
        $PSNativeCommandArgumentPassing -ne 'Legacy'
    $empty = if ($modern) { '' } else { '""' }
    Invoke-Native ssh-keygen @('-q', '-t', 'ed25519', '-C', 'ocp-pxe toolbox', '-N', $empty, '-f', $Key)
}
# Rebuilt boxes reuse addresses with new host keys: a throwaway known_hosts, emptied on every run. Not NUL: Windows'
# OpenSSH writes that as a file named NUL in the current directory.
$KnownHosts = Join-Path $State 'ssh\known_hosts.bootstrap'
Remove-Item -Force $KnownHosts -ErrorAction SilentlyContinue
$Ssh = @('-i', $Key, '-o', 'StrictHostKeyChecking=no', '-o', "UserKnownHostsFile=$KnownHosts", '-o', 'BatchMode=yes',
    '-o', 'ConnectTimeout=15')

# --- Destroy: the state back from the box ---------------------------------------------------------------------------
$fetched = $false
if ($Destroy) {
    if (Test-Path $HandedOver) {
        $box = Get-StateBox $HandedOver
        Write-Host "Taking the current state back from $($box.user)@$($box.ip)"
        & scp ($Ssh + @('-q', "$($box.user)@$($box.ip):$RemoteDir/.state/jumpboxes/$Name/terraform.tfstate", $TfState))
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "The box doesn't answer: destroying from the state handed over at its creation."
            Copy-Item -Force $HandedOver $TfState
        }
        $fetched = $true
    }
    $box = Get-StateBox $TfState
    if (-not $box) { throw "No OpenTofu state for jump box $Name in $JDir or on the box: nothing to destroy from here." }
    $own = @([Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) | ForEach-Object { $_.IPAddressToString })
    if ($own -contains $box.ip -or $env:COMPUTERNAME -eq $box.name) {
        throw "Jump box $Name ($($box.ip)) is this machine: destroy it from its workstation."
    }
}

# --- 2. vCenter credentials, environment only -----------------------------------------------------------------------
$vcUser = if ($env:VSPHERE_USER) { $env:VSPHERE_USER } else { Read-Host 'vCenter user (e.g. administrator@vsphere.local)' }
if ($env:VSPHERE_PASSWORD) { $vcPassword = $env:VSPHERE_PASSWORD } else {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR((Read-Host 'vCenter password' -AsSecureString))
    try { $vcPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

$destroyed = $false
try {
    $env:TF_VAR_vsphere_user = $vcUser
    $env:TF_VAR_vsphere_password = $vcPassword
    $env:TF_DATA_DIR = Join-Path $JDir '.terraform'
    $env:TF_IN_AUTOMATION = '1'

    # --- 3. Plan, then apply after a yes (destroy: after the name) --------------------------------------------------
    $deployed = (Test-Path $TfState) -and
        @((Get-Content $TfState -Raw | ConvertFrom-Json).resources | Where-Object { $_.mode -eq 'managed' }).Count -gt 0
    if (-not $deployed -and -not $Destroy) {
        foreach ($a in $Addresses) {
            if (Test-Connection -ComputerName $a -Count 1 -Quiet) {
                throw "$a already answers ping, and this jump box is not deployed yet: pick a free address."
            }
        }
    }

    $Module = Join-Path $Root "platforms\$Platform\jumpbox"
    $vars = [ordered]@{
        config_file         = $Config -replace '\\', '/'
        # Relative to the module: the state keeps it, and it must resolve on the jump box too.
        ova_path            = '../../../.state/cache/' + (Split-Path -Leaf $Ova)
        toolbox_pubkey_file = "$Key.pub" -replace '\\', '/'
    }
    [IO.File]::WriteAllText((Join-Path $JDir 'tofu.tfvars.json'), ($vars | ConvertTo-Json))   # UTF-8, no BOM
    $plan = Join-Path $JDir 'tfplan'
    $planArgs = @("-chdir=$Module", 'plan', '-input=false', "-var-file=$JDir\tofu.tfvars.json", "-out=$plan")
    if ($Destroy) { $planArgs += '-destroy' }
    Invoke-Native $Tofu @("-chdir=$Module", 'init', '-input=false', "-backend-config=path=$TfState")
    Invoke-Native $Tofu $planArgs
    $summary = (& $Tofu "-chdir=$Module" show -no-color $plan | Select-String '^(Plan: |No changes)' | Select-Object -First 1).Line

    if ($Destroy) {
        if ($PlanOnly) { Write-Host "Plan only: $summary"; return }
        if ($summary -notmatch '^No changes') {
            $typed = if ($ConfirmName) { $ConfirmName } else {
                Read-Host "$summary Type the jump box name ($Name) to destroy VM $($box.name) ($($box.ip))"
            }
            if ($typed -ne $Name) { throw 'Not destroyed.' }
            Invoke-Native $Tofu @("-chdir=$Module", 'apply', '-input=false', $plan)
        }
        Remove-Item -Force $plan
        Remove-Item -Force $HandedOver -ErrorAction SilentlyContinue
        $destroyed = $true
        Write-Host "Jump box $Name destroyed. Its config jumpboxes\$Name.yaml is kept; delete it if it won't come back."
        return
    }

    if ($summary -match '(\d+) to destroy' -and [int]$Matches[1] -gt 0) {
        throw "The plan destroys $($Matches[1]) resource(s): refused. A rebuild is -Destroy, then a create."
    }
    if ($PlanOnly) { Write-Host "Plan only: $summary"; return }
    if ($summary -notmatch '^No changes') {
        if ($AutoApprove) { Write-Host "$summary Applying (-AutoApprove)." }
        elseif ((Read-Host "$summary Type yes to apply") -ne 'yes') { throw 'Not applied.' }
        Invoke-Native $Tofu @("-chdir=$Module", 'apply', '-input=false', $plan)
    }
    Remove-Item -Force $plan
    # The address to reach: the configured ip, or the one the guest got from DHCP.
    $Ip = ((& $Tofu "-chdir=$Module" output -json jumpbox) -join "`n" | ConvertFrom-Json).ip
    if (-not $Ip) { throw "No address for jump box $Name in the OpenTofu output: look at the VM in vCenter." }
}
finally {
    Remove-Item Env:TF_VAR_vsphere_password, Env:TF_VAR_vsphere_user -ErrorAction SilentlyContinue
    # A state taken back from the box and not destroyed: the box keeps the only live copy.
    if ($fetched -and -not $destroyed) { Remove-Item -Force $TfState -ErrorAction SilentlyContinue }
}

# --- 4. Cloud-init done, Docker answers -----------------------------------------------------------------------------
Write-Host "Waiting for SSH on $Ip (first boot: apt update + Docker, a few minutes)"
$deadline = (Get-Date).AddMinutes(20)
while ($true) {
    $tcp = New-Object Net.Sockets.TcpClient
    try { if ($tcp.BeginConnect($Ip, 22, $null, $null).AsyncWaitHandle.WaitOne(3000) -and $tcp.Connected) { break } }
    catch { } finally { $tcp.Close() }
    if ((Get-Date) -gt $deadline) { throw "No SSH on $Ip after 20 minutes: look at the VM console in vCenter." }
    Start-Sleep -Seconds 10
}
$Target = "$User@$Ip"
# cloud-init status: 0 done, 2 done with warnings (recoverable), 1 failed. No double quotes in native arguments:
# Windows PowerShell passes them unescaped.
Invoke-Native ssh ($Ssh + @($Target, 'cloud-init status --wait >/dev/null; rc=$?; cloud-init status; test $rc -ne 1 && docker version --format {{.Server.Version}} && docker compose version && docker buildx version'))

# --- 5. Initialize: repository, key, state, vault password, toolbox -------------------------------------------------
$bundle = Join-Path $JDir 'bootstrap'
New-Item -ItemType Directory -Force $bundle | Out-Null
Invoke-Native $Tar @('-czf', "$bundle\repo.tgz", '--exclude=./.git', '--exclude=./.state', '--exclude=./.sync.env',
    '--exclude=./clusters/vault.yml', '--exclude=*/.terraform', '-C', $Root, '.')
Copy-Item -Force $Key, "$Key.pub", $TfState $bundle
# The same steps as tools/jumpbox.sh, run on the jump box. Written as a file with LF line endings: an argument would
# lose its quotes, piped stdin would get CRLF.
$init = @(
    '#!/usr/bin/env bash'
    'set -euo pipefail'
    "d=`"`$HOME/$RemoteDir`"; s=`"`$HOME/.jumpbox-bootstrap`"; j=`"`$d/.state/jumpboxes/$Name`""
    'mkdir -p "$d" && tar -xzf "$s/repo.tgz" -C "$d"'
    'mkdir -p "$d/.state/home" "$d/.state/ssh" "$j" && chmod 700 "$d/.state" "$d/.state/ssh" "$j"'
    '[ -e "$d/.state/ssh/id_ed25519" ] || install -m 600 "$s/id_ed25519" "$d/.state/ssh/id_ed25519"'
    '[ -e "$d/.state/ssh/id_ed25519.pub" ] || install -m 644 "$s/id_ed25519.pub" "$d/.state/ssh/id_ed25519.pub"'
    '[ -e "$j/terraform.tfstate" ] || install -m 600 "$s/terraform.tfstate" "$j/terraform.tfstate"'
    '[ -e "$d/.state/vault-pass" ] || (umask 077; python3 -c "import secrets; print(secrets.token_urlsafe(32))" > "$d/.state/vault-pass")'
    'rm -rf "$s"'
    'cd "$d" && docker buildx bake -f compose.yaml --allow=network.host toolbox'
    ''
) -join "`n"
[IO.File]::WriteAllText("$bundle\init.sh", $init)
Invoke-Native ssh ($Ssh + @($Target, 'rm -rf ~/.jumpbox-bootstrap && mkdir -m 700 ~/.jumpbox-bootstrap'))
Invoke-Native scp ($Ssh + @('-q', "$bundle\repo.tgz", "$bundle\id_ed25519", "$bundle\id_ed25519.pub",
        "$bundle\terraform.tfstate", "$bundle\init.sh", "${Target}:.jumpbox-bootstrap/"))
Remove-Item -Recurse -Force $bundle
Invoke-Native ssh ($Ssh + @($Target, 'bash .jumpbox-bootstrap/init.sh'))

# The jump box holds the state now: retire this copy, so it is never applied from here again.
Move-Item -Force $TfState $HandedOver
Write-Host @"

Jump box $Name is up and initialized: ssh -i $Key $Target
On it, in ~/${RemoteDir}:
  - the vault: cp clusters/vault.yml.example clusters/vault.yml, fill it in, then
    docker compose run --rm toolbox ansible-vault encrypt clusters/vault.yml --vault-password-file .state/vault-pass
  - check it from its own toolbox:
    docker compose run --rm -e ANSIBLE_VAULT_PASSWORD_FILE=/work/.state/vault-pass toolbox ansible-playbook playbooks/jumpbox.yml -e jumpbox=$Name --tags check
  - later edits from this workstation: tools/sync.sh (SYNC_HOST=$Target, SYNC_DIR=$RemoteDir).
  - destroy it (from this workstation, never from itself): tools\jumpbox.ps1 -Name $Name -Destroy
"@
