---
name: ocp-upi-storage
description: Add or check persistent storage on an OpenShift UPI cluster built with this project - Portworx CSI (PX-CSI) on an Everpure/Pure Storage FlashArray, with a dedicated FlashArray realm, pod, policy and realm-scoped user per cluster, over NVMe/TCP or iSCSI data NICs configured with NMState - via playbooks/storage.yml in the toolbox. Use when the user wants PVCs, a StorageClass, Portworx, PX-CSI, FlashArray, a realm, NVMe/TCP or iSCSI on a cluster, asks why volumes don't provision or attach, or wants the storage NICs or multipath set up, even if they only say "storage for the cluster".
---

# Persistent storage: PX-CSI on FlashArray

Everything runs in the toolbox on the jump box (prefix: `ocp-upi-deploy` skill), always `-e cluster=<name>`. Reference: README "Optional:
persistent storage".

## Before a first run
1. **Data path**: array data portals (`purefa_info` subset `network`; NVMe/TCP: `nvme-tcp` service, port 4420) and the
   platform networks (port groups) reaching them. FC ports with NVMe-FC can make PX-CSI pick the wrong transport:
   check before choosing NVMe/TCP.
2. **Free addresses**: never guess; probe from a node already on those networks (ARP duplicate-address check).
   `host: same` reuses each node's machine-network host number.
3. **Config**: `roles.<role>.extra_networks`, `storage.networks`, `storage.flasharray` (endpoint, quota),
   `storage.portworx.enabled`. Filter validates collisions, NIC indexes, names (`tests/filters_test.py`).
4. **Secret**: `vault_flasharray_api_token` (array admin; only creates the realm objects) in `clusters/vault.yml`:
   decrypt, add, re-encrypt in the toolbox; value over stdin, never on a command line.

## Run
`--check` first, then phase by phase; each must rerun with `changed=0`.

| Tag | Notes |
|---|---|
| `nics` | `-e rolling_yes=true`; long: background, `.state/<name>.log`; hot-plug, no reboot |
| `network` | NMState; then check each node has its storage addresses and reaches the portals |
| `node` | MachineConfig, MCO reboots nodes in turn (~10-15 min each; background). Ends with per-node check: unique NQN, multipath + udev files, `nvme_tcp` |
| `flasharray` | realm, pod, policy, user on a **shared array**, nothing else; rerun must not create a new token |
| `portworx` | pinned operator CSV (Manual approval), StorageCluster, StorageClass |
| `smoke` | `-e storage_smoke_test=true`: PVC + Pod; pass = realm pod provisioned space grows by PVC size; cleanup always runs |
| `teardown` | only `--tags teardown`; irreversible: **ask the user every time**, `--check` first, show its plan. Uninstalls Portworx (UninstallAndDelete), then removes hosts, realm(s) with pods and volumes, policy, user. Older layouts: `cleanup_realms`/`cleanup_hosts`/`cleanup_users`/`cleanup_policies` |

- **Transport**: `storage.portworx.san_type` picks the node MachineConfig `99-<role>-pure-nvme-tcp` or
  `99-<role>-pure-iscsi`; a switch removes the other in the same run (one rolling reboot), storage NICs must be on the
  new VLANs first (`nics`, `network`). iSCSI: `PURE_ISCSI_ALLOWED_CIDRS` from `storage.networks`, so Portworx ignores
  unreachable portals.
- **iSCSI opt-ins**: `storage.portworx.iscsi.bind_interfaces` (`PURE_ISCSI_ALLOWED_IFACES`: only the storage networks'
  NICs; no names in the config, never `eth3,eth4` from another platform: the `node` and `portworx` phases read each
  storage network's NIC from the running nodes' NodeNetworkState, so the cluster must exist first; the `node` phase
  declares an open-iscsi interface record per NIC as MachineConfig files in `/var/lib/iscsi/ifaces`, which PX-CSI
  requires, else every node plugin exits "no ifaces of '' match allowed ifaces" and crash-loops; never create them by
  hand with `iscsiadm`) and `iscsi.subnet_aware_login` (`ENABLE_SUBNET_AWARE_ISCSI_LOGIN`). Before choosing storage
  addresses on an iSCSI VLAN, look for a DHCP service on it (a pool there is why `host_offset` exists) and for the
  addresses other hosts use; probe with ARP.
- **iSCSI to NVMe/TCP on a running cluster** (PX-CSI >= 26.3, operator >= 26.4): NVMe/TCP subnets as
  `storage.networks` with `protocol: nvme-tcp`, on the same NICs if the VLAN is shared (one interface, two
  addresses), plus `storage.nvme_host: true` (`network`, `node` phases). Then `storage.portworx.node_san_types:
  {<node>: NVMEOF-TCP}` and `playbooks/px_protocol.yml -e px_node=<node>`, one node per run: drain, `spec.nodes[]`
  entry, node-plugin restart, `StorageNodeInitiator` `sanTypes` check, uncordon. PX-CSI moves its own array host
  (`purityHostName`) to the NQN; the playbook refuses while another array host holds that NQN (e.g. one OpenStack
  Cinder created). The array's ports need the `nvme-tcp` service (one service per port on Purity//FA).
  - **Before any drain, no dead iSCSI sessions** on the node: a session to a portal that moved off iSCSI makes
    PX-CSI's NodeUnstage fail ("open /dev/sdX: no such device"), the volume stays attached, its Pod can't start
    elsewhere and the drain deadlocks on PodDisruptionBudgets (also an MCO rollout's drain). Log them out and delete
    their records first (`oc debug node/<node> -- chroot /host iscsiadm -m node -p <portal>:3260 -u`, then `-o delete`).
  - **After each node**: the drain left it without volumes, so its NVMe path is untested. Attach a test PVC with a
    Pod pinned to it (`nodeName`) and check the array host has the NQN, no IQN, and `nvme list-subsys` on the node
    shows a live controller per array port, before draining the next node. The drain's "timeout reached while pods
    were still running" lists only the static (mirror) Pods, which a drain never evicts.
  - PX-CSI deletes its array host when the node's last volume detaches: an idle node has none until the next
    attach. Right after a first attach the array may report `port_connectivity` "None" for a while; the node's
    `nvme list-subsys` is the truth. New `nvme-tcp` ports are picked up at the next attach (one controller each).
  - Once every node is on NVMe/TCP, its iSCSI sessions are logged out and their records deleted (nothing logs in
    again), so the array's last iSCSI ports can move too. Then `san_type: NVMEOF-TCP` cluster-wide with
    `node_san_types` emptied replaces the iSCSI MachineConfig (`iscsid` off; one more rolling reboot).
- **Mode** `storage.portworx.mode`: `csi` (PX-CSI only) or `enterprise` (Portworx Enterprise on FlashArray cloud
  drives in the realm pod + one-way PX-CSI integration for FADA volumes; needs `vault_px_activation_code`). Enterprise
  auto-builds a Kube Datastore per FlashArray (`pxctl kubedatastore list`); the operator adds
  `px-rwx-*-kubevirt-<array>` StorageClasses pinned to it (`kube_datastore_affinity`).
- Day-2 operators (OpenShift Virtualization, ACM): `addons:` config, `playbooks/addons.yml`.

## Triage
- `playbooks/status.yml`: policies, StorageCluster phase, CSI driver per node, StorageClass, realm usage vs quota.
- PVC Pending: `oc get storagecluster -n portworx`, CSI Pod logs in `portworx`, `px-pure-secret` (realm user token,
  realm name).
- Created but Pod can't attach: data path (addresses, MTU, portal reachability), multipathd, unique hostnqn per node
  (identical NQNs make every node one host on the array).
- Enterprise nodes stuck Initializing / "Storage less node detected": first provision attempt in the node journal
  (`journalctl -t portworx`). "failed to execute nvme cmd" with a portal-less target = array also serves NVMe-FC:
  switch `san_type` to `ISCSI` (see CLAUDE.md).
- Never use the array-admin token in the cluster; never reuse another cluster's realm or user.
- **Array mode** (`storage.flasharray.realm: false`): array-level pod `<cluster>-px-csi` and hosts, user in built-in
  `storage_admin` policy. Needed when an array-wide consumer (OpenStack Cinder's Pure driver) shares the nodes'
  initiators; realm conflict symptom: "Unable to connect or find connection to host" after "Re-using existing purity
  host '<realm>::…'". Switching an existing cluster: teardown of the realm (all its PVs), then fresh `flasharray` +
  `portworx`. No migration copy offload in array mode.
