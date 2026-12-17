# CLAUDE.md

`ocp-upi-baremetal` (short name `ocp-upi`: labels, DNS markers, skills, the jump box folder; keep it there).
OpenShift UPI "bare metal" on VMs: OpenTofu creates VMs on a virtualization platform, each VM boots a self-installing
RHCOS ISO carrying its static IP and ignition, then it's the plain bare-metal flow. Workers can also be physical servers
(`machine: baremetal`), booting the same kind of ISO over Redfish virtual media. Ansible drives every phase from a
pinned toolbox container on a Docker jump box. Human docs: `README.md`.

## Hard rules
- **Everything runs in the toolbox** (`docker compose run --rm toolbox …`) on the jump box. Never install tools on the
  jump box or its home. An authoring workstation only edits files and syncs them (`tools/sync.sh`). A new tool = a new
  pinned entry in `docker/Dockerfile` or `docker/requirements.{txt,yml}`. The one exception is the bootstrap
  `tools/jumpbox.{ps1,sh}`, which creates the jump box from a workstation before any toolbox exists: it downloads
  only the pinned OpenTofu (`tools/bootstrap.env`, same release as the Dockerfile) and the OVA, into `.state/`.
- **No shell scripts**: Ansible modules or OpenTofu resources. Sanctioned `command` uses, each with `creates:` or
  `changed_when: false`:
  - `openshift-install` (ignition, stream metadata), `coreos-installer iso customize` and its read-back
    `iso network extract` (bare-metal ISOs): no module exists;
  - `ping` in preflight (no module sends ICMP);
  - `playbooks/tools/oc.yml`, a human convenience;
  - `govc` in the migration roles, only for what no module manages: `sso.user.ls/create` (vCenter SSO users; the
    new user's password can only go in as `-p`, so `no_log`, toolbox only), `find -i` (host IDs), `host.esxcli system ssh key
    list/add` (MTV's restricted key for root, via vCenter).

  Custom modules (`plugins/modules/`): `ocp_csr_approve.py` (no module approves CSRs: the approval is a subresource);
  `purefa_realm_admin.py` (`everpure.flasharray` 1.45.1 can't make a role-less, policy-only user; retire once a pinned
  release has `purefa_user` `access_policy`, PR Everpure-Ansible/FlashArray-Collection#1087, in 1.46.0);
  `purefa_resource_access.py` (array-level hosts/host groups realm access, `purehost access create --realm`; the
  collection only does it as a side effect of `purefa_host` `move`, which needs a host without connections);
  `purefa_volume_info.py` (a volume's serial without the volumes scan broken on Purity 6.12, #1103).
  Shell files: the optional `tools/sync.sh`, and the bootstrap `tools/jumpbox.ps1` (Windows) / `tools/jumpbox.sh` (Linux),
  two twins doing the same steps (change both together). Anything after the bootstrap is Ansible/OpenTofu again.
- **Secrets never on a command line.** OpenTofu gets credentials as `TF_VAR_*` via `environment:` (`community.general.terraform`
  echoes `-var` on failure). Secrets live in `clusters/vault.yml` (Ansible Vault); tasks carrying them use `no_log: true`.
- **Pin every version** (Dockerfile ARGs, `docker/requirements.{txt,yml}`, `platforms/*/versions.tf`). Only releases at
  least two weeks old (a default: always ask the user when a newer release exists).
- **Idempotent**: a second run of any playbook/phase reports `changed=0`. ISO rebuilds are decided by an inputs digest,
  not Ansible's `changed` (also flips on file modes).
- **Platform-neutral core**: roles, filters, playbooks are hypervisor-neutral. Hypervisor code only in `platforms/<name>/`
  (OpenTofu module, `tasks/*.yml`, `vm_address.j2`) and the `PLATFORMS` table in `plugins/filter/cluster_model.py`.
  Contract: `platforms/README.md`. Implemented: `vsphere`. No code for a platform that can't be tested end to end.
- **Opt-in features** (nested virtualization, extra NICs, users) default to off; the default is a regular cluster.
- **Published on GitHub: no environment values in tracked files.** Real addresses, hostnames, vCenter names, datastores,
  credentials only in gitignored files: `clusters/*` except examples, `.state/`, `.sync.env`. Examples use RFC 5737
  addresses and example.com. Before finishing, grep the tracked files (`git add -A --dry-run`).
- **Never commit or sync** `.state/` or `clusters/vault.yml`.

## Working rules
- Every playbook takes `-e cluster=<name>` (`clusters/<name>.yaml`). With several configs always pass it explicitly: a
  phase against the wrong cluster is the most damaging mistake here.
- The cluster model `c` (`cluster_model` role/filter) is the single source of truth. Derived values (FQDNs, MACs, LB
  backends, DNS records) are computed in the filter only. OpenTofu reads `.state/clusters/<name>/cluster.json`.
- Shared CoreDNS (`infra.dns.mode: shared`) and AD DNS (`ad`, over WinRM) serve other environments: run
  `playbooks/infra.yml --check --diff` and get the user's explicit go-ahead before a real run.
- `destroy.yml`, `storage.yml --tags teardown`, `jumpbox.yml -e jumpbox_state=absent` and `tools/jumpbox.{ps1,sh}` with
  `-Destroy`/`--destroy` each need the user's explicit consent every time. Never destroy the jump box the toolbox runs
  on (the role and the scripts refuse), and never apply a create plan that destroys anything (the scripts refuse): a
  jump box carries `.state/`, the vaults and often the HAProxy VIPs.
- A bare-metal install (`-e '{"bm_install": [...]}'`: the `baremetal` phase or `baremetal.yml --tags install`) wipes
  each named server's `install_disk`: the user names every server in a reply, every time. Never change a
  `protected: true` server. Never rerun after a rejected BMC login (the account locks). BMC credentials only in the
  vault.
- Long runs (full deploy, rolling updates, `storage.yml --tags nics|node`): background, output to `.state/<name>.log`,
  then `grep -E "fatal|PLAY RECAP" -A8` it.
- Storage (`playbooks/storage.yml`) touches a shared FlashArray: only the cluster's own realm, pod, policy, user are
  created. Never point a cluster at another cluster's realm. The admin token stays in the vault; the realm user's token
  lives only in `.state/clusters/<name>/` and the `px-pure-secret` Secret.

## Short and spoken prompts
Often dictated (`/voice`): short, no flags or file names, misheard words.
- **Map**: "O C P", "open shift", "the cluster" → this repo. "rose so", "row so", "R H O S O", "OpenStack", "the cloud" →
  sibling RHOSO checkout `../rhoso` (own CLAUDE.md and skills; read them from there if not loaded). "port works", "PX" →
  Portworx. "flash array", "the array", "Pure" → FlashArray. "jump box" → `SYNC_HOST`; "new / rebuild the jump box" →
  skill `ocp-upi-jumpbox`. "physical nodes", "the servers", "iDRAC", "I L O", "B M C", "red fish" → skill
  `ocp-upi-baremetal`.
- **Entry points**: "deploy / rebuild / continue the cluster", "where are we" → skill `ocp-upi-full`. "is it up?" →
  `ocp-upi-status`. OpenStack or "the whole lab" → `../rhoso/.claude/skills/rhoso-lab/SKILL.md`.
- **Target**: one non-example `clusters/*.yaml` → use it, say its name in the first line. Several → ask.
- **Gates stay gates**: a dictated "deploy it" covers the steps, never consent. Shared DNS, the FlashArray, `destroy.yml`,
  storage teardown, a bare-metal install need a yes in a reply to the shown plan. "Clean up", "reset", "wipe", "start
  over" may be destructive: say what would be deleted and ask. Ask too when a name, host or number reads garbled.
- **Replies**: one-line plan first (steps, time, where it stops for a yes), then a line per finished step, then a few
  plain sentences, no tables.

## Checks before declaring done (in the toolbox)
- `python3 tests/filters_test.py`
- `ansible-playbook <each playbook> --syntax-check -e cluster=<name>`
- `tofu -chdir=platforms/<name> fmt -check` (and `validate` after an init), also `platforms/<name>/jumpbox`
- `python3 tests/no_env_values.py`: no environment value in a tracked file (addresses, MACs, domains, binaries)
- Phase changes: run twice against a live cluster (`--check` first); the second run must be `changed=0`.

## Layout
```
compose.yaml, docker/    toolbox image (Fedora 44: coreos-installer, OpenTofu, govc, Helm, ansible-core + collections,
                         everpure.flasharray/flashblade)
ansible.cfg, inventory/  localhost; infra host added at run time (cluster_model)
playbooks/               deploy (tags = phases), baremetal (tags = steps), infra, users, rolling_update, storage (tags =
                         phases; teardown only with --tags teardown), addons, migration (tags array, vsphere, mtv),
                         backup, status, destroy, tools/oc, jumpbox (a jump box VM from the toolbox, after the bootstrap)
roles/                   one per phase; vms reused by bootstrap, install_complete, rolling_update, destroy;
                         olm_operator installs one pinned OLM operator (Manual approval); storage_ifaces reads the
                         storage NICs' names from the running nodes (for storage_node, portworx)
                         baremetal: Redfish discover/media/install/eject of machine: baremetal workers
plugins/filter|modules   filters cluster_model, htpasswd, k8s; modules ocp_csr_approve, purefa_realm_admin,
                         purefa_resource_access, purefa_volume_info (why: Hard rules)
platforms/<name>/        OpenTofu module + tasks/{credentials,preflight,post_apply,vm_state,console}.yml;
                         jumpbox/: the jump box OpenTofu module (reads jumpboxes/<name>.yaml, renders the cloud-init)
jumpboxes/               <name>.yaml (gitignored), example.yaml
tools/                   sync.sh; jumpbox.ps1 / jumpbox.sh (bootstrap from a workstation), bootstrap.env (their pins)
clusters/                <name>.yaml, <name>.htpasswd.yml, vault.yml (gitignored), examples
.state/                  vault-pass, ssh/, cache/, bin/<release>/, clusters/<name>/ (state, install, iso, nodes; bare
                         metal: nodes/<n>/bmc.json, armed.json), jumpboxes/<name>/ (OpenTofu state, inputs)
```

## Known gotchas (verified)
- **Docker DNS**: lab DNS servers can sit inside docker0's 172.17.0.0/16, so the image builds and runs with host
  networking (`docker buildx bake -f compose.yaml --allow=network.host toolbox`).
- **OpenShift's HTPasswd provider** only accepts bcrypt labelled `$2y$` ("Unrecognized hash type" for `$2b$`); the htpasswd filter relabels.
- **Bootstrap ignition certs expire after 24 h**: the isos phase refuses a bootstrap ISO from ignition older than 20 h.
  `master.ign`/`worker.ign` only point at the MCS, so workers added later reuse the same install dir.
- **Rebuilt nodes reuse IPs with new host keys**: ssh with `UserKnownHostsFile=/dev/null` (as `ansible.cfg`).
- **Workers reboot once (OS update) before their CSRs appear**, ~20 min after power-on: not a failure.
- An ingress pool with one node DOWN is normal (2 routers on 3 nodes).
- **RHCOS ships the same `/etc/nvme/hostnqn` and `hostid` on every node**; the array tells hosts apart by NQN, so the
  `storage_node` MachineConfig derives them once from the SMBIOS UUID.
- **Dead iSCSI sessions deadlock drains**: when an array port leaves iSCSI (e.g. moved to `nvme-tcp`) under a logged-in
  node, PX-CSI's NodeUnstage fails on the vanished device ("no such device"), the volume stays attached, its Pod
  can't start on another node and PodDisruptionBudgets block the drain (found 2026-12-17 in an MCO rollout). Log out
  and delete the records for that portal on every node before moving the port.
- **MachineConfig systemd units: order late (`Before=kubelet.service`), never against early-boot units.**
  `Before=multipathd.service` (runs before `local-fs-pre.target`) plus default `After=sysinit.target` is an ordering
  cycle: systemd dropped the job, master2 had no IP ("Failed to find a suitable node IP"), the MCO stalled with it down.
  Recovery without SSH, from the toolbox with pyvmomi: give the VM a temporary firmware boot delay, reset it sending
  arrow keys to stop GRUB, edit the entry to add `systemd.mask=<unit>`, boot, fix the MachineConfig, restore the delay.
  If the node then goes Degraded with "content mismatch" against its old rendered config: on 4.22 neither
  `/run/machine-config-daemon-force` nor patching node annotations helps. The MCD validates against its on-disk record
  `/etc/machine-config-daemon/currentconfig`: write the old content back, byte for byte from the old rendered
  MachineConfig; the MCD then validates and does a normal update to the new render. Do that only after a reboot
  *without* the `systemd.mask` karg, else the MCD's enable step fails on the masked unit and leaves every OpenShift unit
  disabled (kubelet, ovs-configuration, nodeip-configuration, ...); if so, re-enable the units the rendered config marks
  `enabled` and reboot.
- **Draining a master needs `force`** (unmanaged static-pod guard Pods). A PDB can block an eviction for a while right after the
  previous node's drain, so the drain retries.
- **NICs hot-plug on vSphere**, no reboot: `rolling_update` waits for a new bootID only if the VM's boot time changed.
- **NMState's webhook stamps a timestamp on every NNCP update**: apply only when the spec differs, or never `changed=0`.
- **FlashArray policy membership** can't change with `PATCH admins` (`management_access_policies` refused): use the
  policy-members endpoints, adding before removing. A role user is a member of the built-in policy named after the
  role; a role patch on a policy-only user fails "User is not a role user".
- `module_defaults` group for Pure modules: `group/everpure.flasharray.everpure.flasharray`.
- **PX Enterprise cloud drives over NVMe-oF need native NVMe multipath off**: PX won't start without
  `nvme_core.multipath=N` ("FlashArray software dependencies missing"). PX-CSI alone works with it on. The filter derives
  `c.storage.kernel_args`; the `storage_node` MachineConfig sets it.
- **NVMe/TCP fails on an array that also serves NVMe-FC** (PX 3.7.1.1, cloud drives): the array returns the same subsystem
  NQN on its FC ports with no portal, PX runs `nvme connect -t tcp -a ""` against them, every attach fails ("failed to
  execute nvme cmd"). After one failed provision PX labels the node `portworx.io/provision-storage-node-handled` and
  every restart is storage-less ("Storage less node detected" on kvdb). Use iSCSI (`PURE_ISCSI_ALLOWED_CIDRS`, derived
  from `storage.networks`, keeps PX off unreachable portals) or an array whose FC ports serve SCSI only. Before a
  retry, uninstall the StorageCluster (UninstallAndDelete) and remove the NVMe hosts PX left in the realm.
- **`PURE_ISCSI_ALLOWED_IFACES` takes the host's NIC names**: on RHCOS/vSphere `ens33` (machine network), `ens34`,
  `ens35`, never `eth3,eth4` from other platforms' specs (nothing matches, login fails). Not configured:
  `storage.portworx.iscsi.bind_interfaces` makes the `storage_ifaces` role read each storage network's NIC (by MAC)
  from the running nodes' NodeNetworkState. `ENABLE_SUBNET_AWARE_ISCSI_LOGIN` needs PX-CSI >= 26.1. A `host_offset`
  without `host:` selects offset mode (before the fix: silently ignored for `host: same`). **Every allowed NIC must
  also be an open-iscsi interface record** (`/var/lib/iscsi/ifaces/`, `iface.net_ifacename` = the NIC): RHCOS has
  only `default` and `iser`, so the PX-CSI node plugin exits "no ifaces of '' match allowed ifaces 'ens34,ens35'" and
  every node crash-loops (StorageCluster Degraded, phase times out). The `node` phase declares the records as files in
  the iSCSI MachineConfig and checks them; never create them by hand with `iscsiadm`.
- **PX-CSI integration in PX Enterprise is one-way** (`portworx.io/pure-csi-integration`): once on, can't be disabled.
  Needs PX Enterprise ≥ 3.7.0; serves the FADA volumes. License activated via `pxctl` in a Portworx pod (`k8s_exec`),
  only while the SKU reads Trial.
- **A rebuild must not inherit OpenTofu flags**: `tofu.tfvars.json` keeps `bootstrap_enabled`/`attach_iso` (both false)
  from the old cluster's finished install. The `vms` role ignores them when the state has no managed resources. Before
  that fix, a rebuild booted VMs with no ISO and no bootstrap and stopped in the EFI Boot Manager.
- **vCenter renames break OpenTofu destroys**: state stores datastore names, and every plan, even targeted, refreshes
  `vsphere_file` with the old name. Recovery that worked: first update the cluster config to the new datastore names,
  then delete the VMs by the UUIDs in the state (`vmware_guest`, after checking name and folder), delete the ISOs with
  `vsphere_file` under the new name, then archive the state.
- **`purefa_info` `volumes` (also `purefa_volume`, `purefa_vg`) fails on Purity//FA 6.12** (`AttributeError`) when any
  volume has no priority adjustment (Everpure-Ansible/FlashArray-Collection#1103). Fix #1105 is on master after 1.46.0. Until a pinned release has it,
  `storage_smoke` checks the realm pod's provisioned space (`pods` subset), not the volume list. `purefa_volume` creates
  but fails on an existing volume, so the migration datastore volume is created only when not yet connected to its
  host group (`hgroups` subset `vols`).
- **`purefa_user` (1.45.1)** returns a new API token as a plain string in `user_info`, not `user_info.user_api` as documented; given a
  `password` for an existing user without `old_password` it does nothing. A token is shown only at creation: keep it in
  the same task run.
- **A realm host can't take a non-realm volume**: PX-CSI (realm user, `Realm` in `pure.json`) creates node hosts inside
  the realm (`<realm>::<node>-<uuid>`), and a node has one IQN/NQN. An array-wide consumer of the same initiators
  fails: OpenStack Cinder's Pure driver (no realm support in 19.0) logs "Re-using existing purity host" and "Unable to
  connect or find connection to host" (found 2026-11-13, RHOSO Glance on Cinder, compact cluster). Fix: array mode,
  `storage.flasharray.realm: false` (array-level pod and hosts, user in built-in `storage_admin` policy). Switching an
  existing cluster = `storage.yml --tags teardown` of the realm and new PVs. Array-mode teardown removes only the
  pod's connections, leaving shared hosts.
- **MTV copy offload (XCOPY) on FlashArray**: SCSI only (iSCSI/FC, no NVMe datastores); source datastore + FADA volumes
  + PX cloud drives on the same array, realm and pod. A realm volume connects to an array-level host group only when the
  **group itself** has realm access ("Connection outside of the realm without resource access is not allowed"); host
  access isn't enough. Some hosts of a group may not see a new high LUN (LUN 251: two of four didn't, even after
  rescans): format through a host that sees it and pin the clones (`clone_hosts`, which become
  `dedicatedMigrationHosts`) to such hosts.
- **vCenter SSO**: system domain isn't always `vsphere.local` (`govc sso.idp.ls`); default password policy caps
  passwords at 20 characters ("password policy is not satisfied").
- **MTV with the Portworx hook**: the hook adds the target namespace's ServiceAccount to the `fa-pxd-converter`
  ClusterRoleBinding and SCC at run time; reapplying with a fixed subject list removes it (create the binding only when
  missing, never set the SCC's `users`). On the pod network set `preserveStaticIPs: false` and give the guest a netplan
  matching the NIC driver (static on `vmxnet3`, DHCP on `virtio_net`). The hook finds a datastore's offload secret in
  the StorageMap **by ID**: a name-only `source` fails ("no offload secret found for datastore"), so the role writes
  `{id, name}`. A Plan migrates a VM once (then `VMAlreadyExists`/`MacConflicts`); a re-run needs the migrated VM gone,
  and MTV's finished conversion pod (labels `migration`, `vmID`) keeps the disk PVC alive via `pvc-protection` until
  it's deleted too (`--tags run -e reset=true` does both).
- **`oc` short names collide with ACM**: `subscription` resolves to ACM's `apps.open-cluster-management.io`
  Subscription; use `subscriptions.operators.coreos.com` for OLM.
- **Portworx Backup 3.x needs the `pxc-credentials` Secret (six keys) before `helm install`** (pre-install hook fails
  "secret pxc-credentials not found"). The role generates them once into `.state/clusters/<name>/px-backup/`.
  `mongodb-master-encryption-key` (96 characters) can never change: losing it loses the backup metadata. A failed first
  install leaves a `failed` Helm release and a failed `pre-install-check` Job: uninstall and delete them first.
- **Portworx Backup API**: Keycloak (`/auth/realms/master/...` via the UI Route, client `pxcentral`) refuses a token for
  `admin` until its first UI login sets a new password ("Account is not fully set up"). The REST gateway (`px-backup`
  port 10001, `/swagger.json`) isn't behind the UI: it gets its own Route. Statuses:
  `backup_location.backup_location_info.status.status`, `cluster.clusterInfo.status.status`. S3 locations have no
  "skip TLS verify" (`disable_ssl` = plain http); RHCOS's curl `--aws-sigv4` fails with SignatureDoesNotMatch on
  FlashBlade: test S3 keys with the AWS CLI (`AWS_REQUEST_CHECKSUM_CALCULATION=when_required`).
- **Physical workers (verified in the former ocp-bm-install lab, Dell iDRAC 9):**
  - **Bare Metal Operator:** not usable when the BMCs sit on a management network. BMO serves its images from a master
    on the cluster VLAN (`https://<master>:6183/...`); every host failed "Unable to locate the ISO or IMG image file".
    The ISO goes from an nginx on the media host instead, over a management-side address.
  - **Trunk switch ports:** the ISO needs an ethernet parent keyfile (no IP, `uuid` from the MAC) plus a VLAN keyfile
    carrying the address (`network.vlan`). A plain static keyfile still puts the address up, so "it has an IP" proves
    nothing. A port's tagging shows in a VLAN sub-interface's RX counter (`ip link add link <nic> name vl<id> type vlan
    id <id>`, then `ip -s link`), from the live console.
  - **Reinstall loop:** a self-installing ISO reinstalls on every boot from it. The one-time boot override is used up
    by the first boot, so the media must come out once the install is written (eject only; don't also restart a host
    that is already rebooting). ocp-bm-install re-armed the CD boot on every run, and its eject (empty `image_url`)
    did nothing. Here bare-metal ISOs carry `coreos.liveiso.fromram` (verified in the RHCOS 9.6 live initramfs: the
    rootfs is copied to RAM, the ISO unmounted), and the install step ejects as soon as the live system answers on 22.
  - **Remediation:** use `fence_redfish`. `fence_idrac` is IPMI-based and rejects `--ssl-insecure`. Use each node's own
    password: ocp-bm-install's template used one node's password for every node.
  - **Lockout:** iDRAC locks an account after repeated failed logins. Stop at the first rejection, never try variants.

## Skills
`.claude/skills/`: `ocp-upi-full` (end-to-end runbook, the entry point), `ocp-upi-jumpbox`, `ocp-upi-deploy`,
`ocp-upi-infra`, `ocp-upi-baremetal`, `ocp-upi-status`, `ocp-upi-storage`, `ocp-upi-migration`, `ocp-upi-migration-demo`,
`ocp-upi-teardown`. To also load the RHOSO skills and
CLAUDE.md: `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1 claude --add-dir ../rhoso` (or `/add-dir ../rhoso`). A
`permissions.additionalDirectories` setting grants file access only, loads no skills.
