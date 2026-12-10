---
name: ocp-upi-jumpbox
description: Create, check, rebuild or destroy the Docker jump box this project runs from - a Linux VM on vSphere (pinned Ubuntu cloud-image OVA, cloud-init, pinned Docker Engine, the HAProxy VIPs) described by jumpboxes/<name>.yaml. The first one is made from the user's Windows or Linux workstation with tools/jumpbox.ps1 or tools/jumpbox.sh (OpenTofu only, no toolbox yet), which also copy the repository, the SSH key and the OpenTofu state onto it and build the toolbox; afterwards playbooks/jumpbox.yml in its toolbox manages it. Use whenever the user wants a new, replacement or second jump box, to start from nothing, to check or fix the jump box's cloud-init/Docker/addresses, or to destroy one, even if they only say "the jumpbox" or "from scratch".
---

# The jump box

Read `CLAUDE.md` first. One file per jump box: `jumpboxes/<name>.yaml` (gitignored, copy `jumpboxes/example.yaml`).
The OpenTofu module `platforms/vsphere/jumpbox/` is the only reader: it validates the config at plan time and renders
the cloud-init (`user-data.yaml.tftpl`). State: `.state/jumpboxes/<name>/terraform.tfstate`, in one place at a time.

## Before a first run: ask, never guess
Every value in the file is the user's: IP, prefix, gateway, DNS servers, search domain, a free MAC in vSphere's
manual range (`00:50:56:00-3f:xx:xx`) - or, for a throwaway box, DHCP: no ip/prefix/gateway/dns_servers/extra_ips, mac
optional (vSphere generates one); a box other configs name (infra host, VIPs, rhoso) needs a static ip - the VIPs if this box will be a cluster's infra host (`extra_ips`), vCenter
datacenter/cluster/ESXi host/datastore/folder/port group, their workstation's SSH public key. The scripts refuse
addresses that already answer ping. Pins: at least two weeks old; ask the user when a newer release exists.
Opt-in `extra_nics` (static primary only): more NICs, matched by MAC, no gateway. Example: a leg on a cluster VLAN,
carrying that cluster's VIPs, when physical workers sit behind filtered routing (`ocp-upi-baremetal`). They exist
at creation only: adding one to an existing box is a rebuild.

## Create (from the workstation; no toolbox exists yet)
```powershell
powershell -ExecutionPolicy Bypass -File tools\jumpbox.ps1 -Name <name> [-PlanOnly] [-AutoApprove]    # Windows
```
```bash
bash tools/jumpbox.sh <name> [--plan-only] [--auto-approve]                              # Linux
```
They prompt for the vCenter user and password (or read `VSPHERE_USER`/`VSPHERE_PASSWORD`), show the plan summary and
apply only after the user types `yes` (or with `-AutoApprove`, e.g. when Claude runs it with the credentials in the
environment); a plan that destroys anything is refused. With DHCP the target address is the module's output. Then they wait for cloud-init (first
boot: apt update + Docker, ~5-10 min), copy the repo to `~/ocp-upi` on the box plus `.state/ssh/id_ed25519` and the
state, create `.state/vault-pass`, build the toolbox (5-10 min), and rename the workstation's state
`terraform.tfstate.handed-over`. Re-running is safe until that rename; after it, the script refuses (the box manages
itself). The user runs the script (it prompts for secrets); give them the command and read their output.

After it: the vault on the box (`clusters/vault.yml` from the example, `ansible-vault encrypt` with
`.state/vault-pass`; values typed by the user, never on a command line), then `.sync.env` on the workstation
(`SYNC_HOST=<user>@<ip>`) for `tools/sync.sh`. Then `ocp-upi-full`.

## From the toolbox (afterwards)
```bash
ansible-playbook playbooks/jumpbox.yml -e jumpbox=<name> --tags check     # cloud-init, pinned Docker, addresses
ansible-playbook playbooks/jumpbox.yml -e jumpbox=<name> --check          # plan
ansible-playbook playbooks/jumpbox.yml -e jumpbox=<name>                  # create/converge (e.g. a second box)
ansible-playbook playbooks/jumpbox.yml -e jumpbox=<name> -e jumpbox_state=absent   # destroy, from a box holding its state
```
- **Destroy** needs the user's yes every time, names the VM and IP first, and never runs on the box itself. Usually
  from its workstation: `tools\jumpbox.ps1 -Name <name> -Destroy` / `bash tools/jumpbox.sh <name> --destroy` takes the
  state back from the box (the `.handed-over` copy if it doesn't answer), shows the plan, wants the name typed
  (`-ConfirmName` / `--confirm <name>` once the user said yes in chat). The playbook only from a box holding its state. Say what lives only there: `.state/` (vault password, SSH key, OpenTofu states, kubeconfigs), the vaults,
  the HAProxy containers for the VIPs it holds.
- **Rebuild** = a new box (other name and address, or destroy first from the workstation), then move `.state/` and the
  vaults across. Cloud-init runs once: editing the config never changes a running box (`ignore_changes`), so a
  plan with changes after creation means the config's CPU/memory/disk or placement changed.

## Troubleshooting
| Symptom | Look at |
|---------|---------|
| Plan fails with `jumpboxes/<name>.yaml: ...` | the listed config checks (MAC range, addresses in one prefix, pins) |
| No SSH after 20 min | VM console in vCenter: cloud-init output, netplan (MAC must match the vNIC), DNS |
| `cloud-init status` error | `/var/log/cloud-init-output.log` on the box: apt pins not found (version gone from the repo), GPG key fetch |
| `--tags check`: package not at its pin | someone upgraded by hand; `apt-mark showhold` |
| Toolbox build fails resolving names | CLAUDE.md "Docker DNS" (host networking already used by the scripts) |
