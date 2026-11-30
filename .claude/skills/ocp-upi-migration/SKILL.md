---
name: ocp-upi-migration
description: Migrate VMs from VMware vSphere to OpenShift Virtualization on a cluster built with this project, with the Migration Toolkit for Virtualization (MTV) and Everpure/Pure FlashArray copy offload (XCOPY), plus the Portworx post-migration hook that moves the disks onto Portworx volumes - via playbooks/migration.yml (tags array, vsphere, mtv) in the toolbox. Use when the user wants MTV, a vSphere source provider, storage or network maps, a migration plan, XCOPY or copy offload, a migration datastore on the array, the vCenter account or ESXi SSH keys for MTV, or asks why a migration plan isn't ready or a migration is slow or failed, even if they only say "move the VMs from VMware".
---

# VM migration: MTV + FlashArray copy offload

Toolbox prefix and rules as in `ocp-upi-deploy`; always `-e cluster=<name>`. See README "Optional: VM migration from
vSphere", `cluster.example.yaml` (`migration:`), `CLAUDE.md` gotchas (MTV, realms, SSO).

## Before a first run
1. MTV installed as addon via `playbooks/addons.yml`: `mtv-operator`, newest Red Hat channel, ForkliftController
   `feature_copy_offload: "true"`.
2. Reachability from the nodes, not just the jump box: vCenter 443, ESXi 443 and 22 (clone hosts), DNS for the vCenter and clone-host names.
   Test from a node (`/dev/tcp`, `getent`). No VDDK needed (vSAN sources excepted).
3. Copy offload fits? (read-only) Source datastores VMFS on the same FlashArray over SCSI (`naa.624a9370…` LUNs, FC or
   iSCSI; `eui.` = NVMe, won't work); cluster's Portworx on ISCSI or FC; datastore in the cluster's realm and pod.
   In practice: a new migration datastore (`copy_offload.datastores`), VMs moved onto it first with Storage vMotion.
4. Array objects: ESXi hosts and host group as the array names them (`purefa_info hosts`, find the ESXi WWNs/IQNs).
   They get realm access; their other connections stay untouched.
5. vCenter: SSO system domain (`govc sso.idp.ls`), SSO admin in the vault (`admin_*_var`), clone hosts that see the
   new datastore's LUN.
6. Ask before (each is a change outside the cluster, a consent gate): realm access and a new volume on a shared
   array, a new SSO user/role on a shared vCenter, root SSH keys on production ESXi hosts.

## Run
`--check` first; every tag reruns `changed=0`.

| Tag | Checks after it |
|---|---|
| `array` | resource accesses listed for hosts and host group; volume connected to the group, LUN reported |
| `vsphere` | MTV user logs in and sees the datacenter; datastore mounted by the clone hosts |
| `mtv` | Provider Ready (SSHNotReady may still list non-clone hosts: harmless), StorageMap/NetworkMap Ready, forced-command check answers `SSH_OK`, each Plan Ready |

Start a migration only when the user asks: skill `ocp-upi-migration-demo` (`--tags run -e plan_name=<plan>`, reset
with `-e reset=true -e confirm=<plan>`) or the console (Migration > Plans). Watch Plan `status.migration.vms[].pipeline`, PVCs in the target namespace (`prime-…` FADA volume of
the populator, then `pxd-…` from the hook), the hook pod in `openshift-mtv`.

## Triage
- Plan not Ready: read every condition's `suggestion` (SSH setup, static IPs on the pod network, datastore not mapped).
- Disk transfer fails or falls back slow: wrong transport (NVMe), cross-pod/realm source, VMware snapshots on the VM (delete
  first), clone host doesn't see the LUN, `Disk.MaxLUN` too low for many disks.
- Hook fails: VM stays on its FADA PVCs and works. Read the `…-posthook-…` pod logs; rerun only the hook with
  Portworx's `portworx-post-migration-hook.yaml`; check `PURE_CLUSTER_PREFIX` against a real FADA volume name
  (`<realm>::<pod>::px_<uid8>-pvc-…`).
- After the migration: VMI LiveMigratable, PVC on `pxd_storageclass`, guest IP (DHCP on the pod network), no leftover
  `prime-…`/FADA volume in the realm pod.
