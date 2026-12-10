#!/usr/bin/env bash
# Create and initialize a Docker jump box on vSphere from a Linux workstation, before any toolbox exists; or destroy one.
#   bash tools/jumpbox.sh <name> [--plan-only] [--auto-approve] [--remote-dir ocp-upi]
#   bash tools/jumpbox.sh <name> --destroy [--confirm <name>] [--plan-only]
# The bootstrap of this project (the Windows twin is tools/jumpbox.ps1, same steps). Needs only bash, curl,
# sha256sum, tar, ssh, scp, ping. Reads jumpboxes/<name>.yaml, then:
#   1. downloads the pinned OpenTofu (tools/bootstrap.env) and the pinned OVA (image.url) into .state/,
#      checksum-verified; creates the toolbox SSH key .state/ssh/id_ed25519 if missing;
#   2. asks for the vCenter credentials (or takes VSPHERE_USER / VSPHERE_PASSWORD) and hands them to OpenTofu as
#      TF_VAR_* in the environment only, never on a command line;
#   3. plans platforms/<platform>/jumpbox (state .state/jumpboxes/<name>/), refuses a plan that destroys anything,
#      applies after a typed "yes" (or --auto-approve); a DHCP box's address comes from the module's output;
#   4. waits for cloud-init and checks Docker;
#   5. initializes the box: copies the repository (like tools/sync.sh), the SSH key and this jump box's OpenTofu
#      state into ~/<remote-dir>/.state, creates the vault password, builds the toolbox image.
# From then on the jump box manages itself (playbooks/jumpbox.yml); this workstation's state copy is retired.
# Re-running is safe: nothing is created twice and files already in the jump box's .state are never overwritten.
# --destroy: a jump box can't destroy itself, so its workstation does. The state comes back from the box first (the
# handed-over copy only if the box doesn't answer); the destroy plan is applied only after the jump box's name is
# typed (or given as --confirm). Never the machine this runs on.
set -euo pipefail

name=""; remote_dir=ocp-upi; plan_only=false; auto_approve=false; destroy=false; confirm=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --plan-only) plan_only=true ;;
    --auto-approve) auto_approve=true ;;  # no typed yes; a plan that destroys anything is still refused
    --destroy) destroy=true ;;
    --confirm) confirm=$2; shift ;;  # --destroy without the prompt: must be the jump box's name
    --remote-dir) remote_dir=$2; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) name=$1 ;;
  esac
  shift
done
[[ -n $name ]] || { echo "usage: bash tools/jumpbox.sh <name> [--plan-only] [--auto-approve] [--destroy [--confirm <name>]] [--remote-dir ocp-upi]" >&2; exit 2; }

root=$(cd "$(dirname "$0")/.." && pwd)
config=$root/jumpboxes/$name.yaml
state=$root/.state
jdir=$state/jumpboxes/$name
key=$state/ssh/id_ed25519
tfstate=$jdir/terraform.tfstate
handed_over=$tfstate.handed-over
[[ -f $config ]] || { echo "No $config. Copy jumpboxes/example.yaml to it and fill it in." >&2; exit 1; }
if [[ -e $handed_over ]] && ! $destroy; then
  echo "Jump box $name manages itself now (its toolbox holds the state): use playbooks/jumpbox.yml there." >&2; exit 1
fi
mkdir -p "$state/bin" "$state/cache" "$state/ssh" "$state/tofu-console" "$jdir"
chmod 700 "$state" "$state/ssh"

get_verified() {  # url path sha256
  if [[ -f $2 ]] && echo "$3  $2" | sha256sum -c --status; then return; fi
  echo "Downloading $1"
  curl -fL --retry 3 -o "$2.part" "$1"
  echo "$3  $2.part" | sha256sum -c --status || { rm -f "$2.part"; echo "Checksum mismatch for $1" >&2; exit 1; }
  mv "$2.part" "$2"
}

# --- 1. OpenTofu, the config, the image, the SSH key ----------------------------------------------------------------
# shellcheck source=bootstrap.env
source "$root/tools/bootstrap.env"
tofu=$state/bin/tofu-$TOFU_VERSION/tofu
if [[ ! -x $tofu ]]; then
  tgz=$state/cache/tofu_${TOFU_VERSION}_linux_amd64.tar.gz
  get_verified "https://github.com/opentofu/opentofu/releases/download/v$TOFU_VERSION/tofu_${TOFU_VERSION}_linux_amd64.tar.gz" \
    "$tgz" "$TOFU_SHA256_LINUX_AMD64_TGZ"
  mkdir -p "$(dirname "$tofu")" && tar -xzf "$tgz" -C "$(dirname "$tofu")" tofu
fi

# OpenTofu reads the YAML (no YAML parser needed here): its console evaluates against the config file.
cfg() {  # an expression with CFG for the config; prints a string (lists: joined with spaces)
  local expr=${1//CFG/yamldecode(file(\"$config\"))}
  local out
  out=$(echo "$expr" | "$tofu" -chdir="$state/tofu-console" console) || { echo "Cannot read $1 from $config" >&2; exit 1; }
  out=${out#\"}; echo "${out%\"}"
}
platform=$(cfg 'CFG.platform')
user=$(cfg 'try(CFG.user, "ocpadmin")')
# The static addresses (none with DHCP).
read -r -a addresses <<< "$(cfg 'join(" ", concat(try([CFG.ip], []), try(CFG.extra_ips, []), flatten([for n in try(CFG.extra_nics, []) : concat([n.ip], try(n.extra_ips, []))])))')"
image_url=$(cfg 'CFG.image.url')
ova=$state/cache/$(basename "$(dirname "$image_url")")-$(basename "$image_url")
get_verified "$image_url" "$ova" "$(cfg 'CFG.image.sha256')"

[[ -f $key ]] || ssh-keygen -q -t ed25519 -C "ocp-pxe toolbox" -N "" -f "$key"
# Rebuilt boxes reuse addresses with new host keys: no known_hosts.
ssh_opts=(-i "$key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=15)

# A field of the jumpbox output recorded in a state file (empty if none).
state_box() {  # path field
  local out
  out=$(echo "try(jsondecode(file(\"$1\")).outputs.jumpbox.value.$2, \"\")" | "$tofu" -chdir="$state/tofu-console" console) || out=""
  out=${out#\"}; out=${out%\"}; [[ $out == null ]] && out=""
  echo "$out"
}

# --- Destroy: the state back from the box ---------------------------------------------------------------------------
fetched=false; destroyed=false
# A state taken back from the box and not destroyed: the box keeps the only live copy.
trap 'if $fetched && ! $destroyed; then rm -f "$tfstate"; fi' EXIT
if $destroy; then
  if [[ -e $handed_over ]]; then
    box="$(state_box "$handed_over" user)@$(state_box "$handed_over" ip)"
    echo "Taking the current state back from $box"
    fetched=true
    if ! scp "${ssh_opts[@]}" -q "$box:$remote_dir/.state/jumpboxes/$name/terraform.tfstate" "$tfstate"; then
      echo "WARNING: the box doesn't answer: destroying from the state handed over at its creation." >&2
      cp "$handed_over" "$tfstate"
    fi
  fi
  box_ip=$(state_box "$tfstate" ip); box_vm=$(state_box "$tfstate" name)
  [[ -n $box_vm ]] || { echo "No OpenTofu state for jump box $name in $jdir or on the box: nothing to destroy from here." >&2; exit 1; }
  if [[ " $(hostname -I 2>/dev/null) " == *" $box_ip "* || $(hostname -s) == "$box_vm" ]]; then
    echo "Jump box $name ($box_ip) is this machine: destroy it from its workstation." >&2; exit 1
  fi
fi

# --- 2. vCenter credentials, environment only -----------------------------------------------------------------------
vc_user=${VSPHERE_USER:-}
[[ -n $vc_user ]] || read -rp "vCenter user (e.g. administrator@vsphere.local): " vc_user
vc_password=${VSPHERE_PASSWORD:-}
[[ -n $vc_password ]] || { read -rsp "vCenter password: " vc_password; echo; }
export TF_VAR_vsphere_user=$vc_user TF_VAR_vsphere_password=$vc_password
export TF_DATA_DIR=$jdir/.terraform TF_IN_AUTOMATION=1

# --- 3. Plan, then apply after a yes (destroy: after the name) ------------------------------------------------------
if ! $destroy && ! grep -qs '"mode": "managed"' "$tfstate"; then
  for a in "${addresses[@]}"; do
    if ping -c1 -W1 "$a" >/dev/null 2>&1; then
      echo "$a already answers ping, and this jump box is not deployed yet: pick a free address." >&2; exit 1
    fi
  done
fi

module=$root/platforms/$platform/jumpbox
cat > "$jdir/tofu.tfvars.json" <<EOF
{
  "config_file": "$config",
  "ova_path": "../../../.state/cache/$(basename "$ova")",
  "toolbox_pubkey_file": "$key.pub"
}
EOF
plan=$jdir/tfplan
"$tofu" -chdir="$module" init -input=false -backend-config="path=$tfstate"
plan_args=(plan -input=false -var-file="$jdir/tofu.tfvars.json" -out="$plan")
$destroy && plan_args+=(-destroy)
"$tofu" -chdir="$module" "${plan_args[@]}"
summary=$("$tofu" -chdir="$module" show -no-color "$plan" | grep -E '^(Plan: |No changes)' | head -1 || true)

if $destroy; then
  if $plan_only; then echo "Plan only: $summary"; exit 0; fi
  if [[ $summary != "No changes"* ]]; then
    typed=$confirm
    [[ -n $typed ]] || read -rp "$summary Type the jump box name ($name) to destroy VM $box_vm ($box_ip): " typed
    [[ $typed == "$name" ]] || { echo "Not destroyed." >&2; exit 1; }
    "$tofu" -chdir="$module" apply -input=false "$plan"
  fi
  rm -f "$plan" "$handed_over"
  destroyed=true
  echo "Jump box $name destroyed. Its config jumpboxes/$name.yaml is kept; delete it if it won't come back."
  exit 0
fi

if [[ $summary =~ ([0-9]+)\ to\ destroy ]] && (( BASH_REMATCH[1] > 0 )); then
  echo "The plan destroys ${BASH_REMATCH[1]} resource(s): refused. A rebuild is --destroy, then a create." >&2
  exit 1
fi
if $plan_only; then echo "Plan only: $summary"; exit 0; fi
if [[ $summary != "No changes"* ]]; then
  if $auto_approve; then
    echo "$summary Applying (--auto-approve)."
  else
    read -rp "$summary Type yes to apply: " answer
    [[ $answer == yes ]] || { echo "Not applied." >&2; exit 1; }
  fi
  "$tofu" -chdir="$module" apply -input=false "$plan"
fi
rm -f "$plan"
# The address to reach: the configured ip, or the one the guest got from DHCP.
out=$("$tofu" -chdir="$module" output -json jumpbox)
[[ $out =~ \"ip\":\"([^\"]+)\" ]] || { echo "No address for jump box $name in the OpenTofu output: look at the VM in vCenter." >&2; exit 1; }
ip=${BASH_REMATCH[1]}
unset TF_VAR_vsphere_user TF_VAR_vsphere_password vc_password

# --- 4. Cloud-init done, Docker answers -----------------------------------------------------------------------------
echo "Waiting for SSH on $ip (first boot: apt update + Docker, a few minutes)"
deadline=$((SECONDS + 1200))
until timeout 3 bash -c "</dev/tcp/$ip/22" 2>/dev/null; do
  (( SECONDS < deadline )) || { echo "No SSH on $ip after 20 minutes: look at the VM console in vCenter." >&2; exit 1; }
  sleep 10
done
target=$user@$ip
# cloud-init status: 0 done, 2 done with warnings (recoverable), 1 failed.
ssh "${ssh_opts[@]}" "$target" 'cloud-init status --wait >/dev/null; rc=$?; cloud-init status; test $rc -ne 1 && docker version --format {{.Server.Version}} && docker compose version && docker buildx version'

# --- 5. Initialize: repository, key, state, vault password, toolbox -------------------------------------------------
bundle=$jdir/bootstrap
rm -rf "$bundle" && mkdir -m 700 "$bundle"
tar -C "$root" -czf "$bundle/repo.tgz" --exclude=./.git --exclude=./.state --exclude=./.sync.env \
  --exclude=./clusters/vault.yml --exclude='*/.terraform' .
cp "$key" "$key.pub" "$tfstate" "$bundle/"
cat > "$bundle/init.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
d="\$HOME/$remote_dir"; s="\$HOME/.jumpbox-bootstrap"; j="\$d/.state/jumpboxes/$name"
mkdir -p "\$d" && tar -xzf "\$s/repo.tgz" -C "\$d"
mkdir -p "\$d/.state/home" "\$d/.state/ssh" "\$j" && chmod 700 "\$d/.state" "\$d/.state/ssh" "\$j"
[ -e "\$d/.state/ssh/id_ed25519" ] || install -m 600 "\$s/id_ed25519" "\$d/.state/ssh/id_ed25519"
[ -e "\$d/.state/ssh/id_ed25519.pub" ] || install -m 644 "\$s/id_ed25519.pub" "\$d/.state/ssh/id_ed25519.pub"
[ -e "\$j/terraform.tfstate" ] || install -m 600 "\$s/terraform.tfstate" "\$j/terraform.tfstate"
[ -e "\$d/.state/vault-pass" ] || (umask 077; python3 -c "import secrets; print(secrets.token_urlsafe(32))" > "\$d/.state/vault-pass")
rm -rf "\$s"
cd "\$d" && docker buildx bake -f compose.yaml --allow=network.host toolbox
EOF
ssh "${ssh_opts[@]}" "$target" 'rm -rf ~/.jumpbox-bootstrap && mkdir -m 700 ~/.jumpbox-bootstrap'
scp "${ssh_opts[@]}" -q "$bundle"/{repo.tgz,id_ed25519,id_ed25519.pub,terraform.tfstate,init.sh} "$target:.jumpbox-bootstrap/"
rm -rf "$bundle"
ssh "${ssh_opts[@]}" "$target" 'bash .jumpbox-bootstrap/init.sh'

# The jump box holds the state now: retire this copy, so it is never applied from here again.
mv "$tfstate" "$tfstate.handed-over"
cat <<EOF

Jump box $name is up and initialized: ssh -i $key $target
On it, in ~/$remote_dir:
  - the vault: cp clusters/vault.yml.example clusters/vault.yml, fill it in, then
    docker compose run --rm toolbox ansible-vault encrypt clusters/vault.yml --vault-password-file .state/vault-pass
  - check it from its own toolbox:
    docker compose run --rm -e ANSIBLE_VAULT_PASSWORD_FILE=/work/.state/vault-pass toolbox ansible-playbook playbooks/jumpbox.yml -e jumpbox=$name --tags check
  - later edits from this workstation: tools/sync.sh (SYNC_HOST=$target, SYNC_DIR=$remote_dir).
  - destroy it (from this workstation, never from itself): bash tools/jumpbox.sh $name --destroy
EOF
