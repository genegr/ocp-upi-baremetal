---
name: ocp-upi-deploy
description: Install, reinstall or extend an OpenShift UPI cluster on VMs with this project (bare-metal flow, self-installing ISOs with static IPs, OpenTofu for VMs, Ansible for everything, all in a toolbox container on a Docker jump box). Use whenever the user wants to deploy or rebuild a cluster, run or resume a phase (tools, infra, preflight, ignition, isos, vms, baremetal, bootstrap, workers, complete), regenerate ignition or ISOs, recover a stuck install, change VM sizing, add nodes, extra NICs, users, a compact 3-node topology, or nested virtualization (OpenShift Virtualization).
---

# Deploy an OpenShift UPI cluster (bare metal on VMs)

Read `CLAUDE.md` first: hard rules, verified gotchas.

## Where things run
- **Authoring machine**: edit only, then `bash tools/sync.sh` (target in `.sync.env`: `SYNC_HOST`, `SYNC_DIR`). tar never deletes: after removing/renaming a file, `rm` it on the jump box too.
- **Jump box** (Docker only), checkout at `<SYNC_DIR>`; every tool runs in the toolbox:
  `ssh <SYNC_HOST> 'cd <SYNC_DIR> && docker compose run --rm -T -e ANSIBLE_VAULT_PASSWORD_FILE=/work/.state/vault-pass toolbox <cmd>'`
- Jump-box-only, never overwrite/delete (sync excludes them): `.state/` (vault-pass, ssh key, caches, per-cluster state, kubeconfigs), `clusters/vault.yml`.
- **Always `-e cluster=<name>`** (`ls clusters/*.yaml`); confirm which cluster a change is for.

## Flow
`<cmd>` = `ansible-playbook playbooks/deploy.yml -e cluster=<name> [--tags <phase>] [--check]`

Phases (tags, in order):
- `tools` (1-3 min first time): pin release, openshift-install/oc into `.state/bin/<rel>/`, RHCOS ISO, project SSH key.
- `infra` (1 min): DNS zone + HAProxy; skill `ocp-upi-infra`; shared CoreDNS needs consent.
- `preflight` (20 s): DNS, LB ports, node IPs free, platform objects, secrets.
- `ignition` (10 s): install-config + manifests + ignition. **Bootstrap certs valid 24 h.**
- `isos` (~10 s/node): one ISO per node; rebuilt only if its inputs digest changed.
- `vms` (5-8 min vSphere): OpenTofu apply (ISO uploads, VMs, power on) + boot order.
- `baremetal` (only with `machine: baremetal` workers): Redfish discover, the ISO media server, and an install only for the servers named in `-e '{"bm_install": [...]}'` (wipes their disk: a gate). Skill `ocp-upi-baremetal`.
- `bootstrap` (~20 min after power-on): waits `kube-system/bootstrap` complete + `EtcdBootstrapMemberRemoved`, then destroys bootstrap VM.
- `workers` (~25 min after power-on): `ocp_csr_approve` until workers Ready (compact: no-op).
- `complete` (15-30 min): ClusterVersion/operators healthy, eject ISOs, users (if enabled).

Full `deploy.yml` ~45 min: run in background (`nohup ... > .state/<name>-deploy.log 2>&1 &` on the jump box, because a step piped through a dying ssh session can be lost), then grep `fatal|PLAY RECAP`.

Access: `.state/clusters/<name>/install/auth/{kubeconfig,kubeadmin-password}`; oc via `playbooks/tools/oc.yml -e "oc_args='get co'"`. Never print the password or paste the kubeconfig: give the path.

## Normal
- Every node answers ping on static IP within a minute of power-on (live ISO); SSH only after the installed boot.
- NIC names are platform-dependent (vSphere vmx-21: `ens33`, ...): harmless, keyfiles match by MAC.
- Workers reboot once (OS update) before CSRs appear, ~20 min in.
- After bootstrap, an ingress pool with one node DOWN is expected.
- Installer warns if machine network overlaps Docker's default bridge: harmless.

## Recovery
- **isos refuses, bootstrap ignition > 20 h old**: fresh install, `--tags ignition -e ignition_force=true`, then `isos`, `vms`. Nodes already installed from old ignition must be recreated (`-e '{"vms_targets": ["<address>"]}'` won't replace them): destroy the cluster or replace that VM via OpenTofu.
- **Node reinstalls in a loop**: installed disk must boot before CD-ROM: rerun `--tags vms` (post_apply sets boot order).
- **Bootstrap never completes**: on bootstrap node `journalctl -b -u bootkube.service -u release-image.service`; check DNS (`api-int`), HAProxy 22623/6443 (`--tags preflight -e preflight_allow_alive=true`).
- **Node no network/wrong IP**: console screenshot (include `platforms/<p>/tasks/console.yml` with `-e console_node=<n>`, or platform UI); fix config, rebuild its ISO (`--tags isos -e '{"iso_nodes": ["<n>"]}'`), recreate VM.
- **Workers never Ready**: rerun `--tags workers` (idempotent); MCS reachable at `api-int:22623`?

## Changes after install
- **Memory/CPU/nested virtualization**: hot-add off, every change power-cycles the VM. Never apply them with `--tags vms` on a live cluster (reboots all changed nodes at once). Use `playbooks/rolling_update.yml` (`-e rolling_yes=true`, `-e '{"rolling_nodes": [...]}'`); check hypervisor capacity first.
- **Users**: `identity.htpasswd.enabled: true` + `clusters/<name>.htpasswd.yml` (roles: cluster-wide, `{role, namespace}`, `{role, namespace, kind: Role}`), then `playbooks/users.yml`. User list and passwords are the user's to choose: never invent. `htpasswd_remove_kubeadmin: true` is irreversible: confirm first.
- **Compact 3-node** = no workers in config: masters schedulable, carry ingress. If the HAProxy in use predates the config (ingress -> workers), run `playbooks/infra.yml --tags lb` first.
- **Extra NICs** come up disabled: configure with NMState NNCP (`maxUnavailable: "100%"` when it only adds addresses).
- **Add a worker**: add to config, rerun `infra` (DNS + ingress backends), `isos -e '{"iso_nodes": ["<n>"]}'`, `vms`, `workers`. `worker.ign` only points at the MCS: no ignition age limit.

Finish with skill `ocp-upi-status`; report the result in plain words.
