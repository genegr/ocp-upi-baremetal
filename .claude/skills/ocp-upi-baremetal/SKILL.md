---
name: ocp-upi-baremetal
description: Physical (bare-metal) workers in a cluster of this project - nodes with machine: baremetal, installed from their self-installing RHCOS ISO over Redfish virtual media (discover, media server, install, eject) via playbooks/baremetal.yml or the baremetal phase of deploy.yml, in the toolbox. Use when the user wants to add, install, reinstall, check or troubleshoot real servers as workers, talks about iDRAC, iLO, BMC, Redfish, virtual media, a server that keeps reinstalling, VLAN trunk ports for the nodes, or choosing a server's install disk, even if they only say "the physical nodes" or "the Dell servers".
---

# Physical workers (Redfish)

Masters and bootstrap stay VMs; only workers can be `machine: baremetal`. Config keys: README "Optional: physical
workers" and the commented node in `cluster.example.yaml`. Every command in the toolbox (prefix in `ocp-upi-deploy`),
always `-e cluster=<name>`.

## Gates (never skip)
- **`install` wipes `install_disk`.** The consent is `-e '{"bm_install": ["<node>"]}'` naming each server, given by the
  user in a reply to the shown plan (the node, its BMC address, model and serial from `discover`, the disk). A
  dictated "deploy it" is not that yes. Never add a node to `bm_install` on your own.
- **`protected: true`** servers are only read (discover, status). The role refuses every change. Never flip it
  without the user's explicit word.
- **Credentials:** only in the vault (`vault_bmc_user` / `vault_bmc_password`, or the node's `bmc.user_var` /
  `password_var`), added by the user with `ansible-vault edit`. Never ask for them in chat. Never on a command line.
- **Lockout:** a rejected login stops the run (HTTP 401/403). Don't rerun until the user has fixed the vault and
  checked the account isn't locked: every retry counts toward the BMC's lockout (iDRAC: 3 by default).

## Steps
1. **ISOs:** `deploy.yml --tags isos`. For bare-metal nodes the role reads the keyfiles back out of the ISO and asserts
   the address, VLAN id, parent link and the `coreos.liveiso.fromram` kernel argument.
2. **Discover** (read-only): `baremetal.yml --tags discover` (or `-e '{"baremetal_nodes": [...]}'`). It checks:
   - the MAC is one of the server's NICs;
   - there is a CD slot with InsertMedia (HTTP, when the slot lists protocols);
   - `Cd` is a one-time boot target.

   The drive list (name, size, model, serial, identifiers) is what the user picks `install_disk` from. Prefer
   `/dev/disk/by-id/wwn-0x<NAA identifier>` or a `by-path` the user knows. A RAID controller shows the virtual disk
   (Volume) to Linux, not the drives.
3. **Media:** `baremetal.yml --tags media`. nginx on the media host serves `http://<media.address>:<port>/<node>-<sha8>.iso`,
   then a HEAD check runs from the toolbox. This proves the toolbox route only: the BMC's route shows only at install.
4. **Install:** `baremetal.yml --tags install -e '{"bm_install": [...]}'`. Run `--check` first to show what it would
   do. The order:
   1. fresh discovery;
   2. the gates;
   3. eject our old image;
   4. insert the ISO;
   5. one-time boot from Cd;
   6. ForceRestart, or PowerOn if the server is off;
   7. `nodes/<node>/armed.json`;
   8. wait for the live system on port 22 (default up to 40 min, `-e bm_boot_timeout=<s>`), then eject at once. The
      ISO runs from RAM (`coreos.liveiso.fromram`) and keeps installing, so its reboot can only boot the disk.
5. **Join:** `deploy.yml --tags workers` approves both CSR rounds, the same as for VM workers.
6. **Eject (safety net):** `deploy.yml --tags complete` or `baremetal.yml --tags eject`. It runs on joined nodes,
   plus those named in `-e '{"bm_eject": [...]}'`, and touches only our image.

## Troubleshooting
| Symptom | Cause / fix |
|---|---|
| Server reinstalls on every reboot, never joins | The ISO stayed inserted (the install run was interrupted before its eject) and the boot order puts the virtual CD first. Run `--tags eject -e '{"bm_eject": ["<node>"]}'`. |
| "didn't answer on <ip>:22" after the restart | The server didn't come up from the ISO: see its BMC console (media fetch, boot override, network). The ISO is still inserted. |
| Install POSTs fine, server boots its old OS | The one-time boot was consumed or ignored. Check discover's `boot` line (override mode UEFI/Legacy must match the server). |
| BMC can't fetch the ISO (insert fails, or boots to "no media") | The BMC can't route to `baremetal.media.address`: a management-side address is needed. Test from the BMC UI's virtual media URL field. |
| Node boots the ISO but gets no network | Trunk port without `network.vlan`, or the wrong VLAN. The ISO read-back shows what's embedded. An address on the NIC proves nothing; a VLAN sub-interface's RX counter shows the port's tagging (CLAUDE.md, physical workers). |
| "virtual CD holds another image" | Someone mounted media by hand. The user ejects it in the BMC; we never eject a foreign image. |
| "armed before ... API does not answer" | A reinstall after a past install while the cluster is down. Remove `nodes/<node>/armed.json` only when the user confirms a reinstall. |
| BMO / Metal3 | Not used: BMO serves images from a master on the cluster VLAN, which BMCs on a management network can't reach. |

## Remediation (not automated yet)
Node Health Check + Fence Agents Remediation need per-node `fence_redfish` parameters. `fence_idrac` is IPMI-based
and rejects `--ssl-insecure`. Each node's password comes from the vault: a shared template with one node's password
breaks every other node.
