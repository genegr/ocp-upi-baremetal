---
name: ocp-upi-teardown
description: Safely destroy an OpenShift UPI cluster built with this project (its VMs and install ISOs on the virtualization platform, optionally its DNS zone and HAProxy), via playbooks/destroy.yml in the toolbox container. Use whenever the user wants to delete, tear down, wipe or start over with a cluster, free its IPs, or clean up after a failed install.
---

# Tear down a cluster

Destroying a cluster is irreversible: every workload and persistent volume on it is lost. Before running anything:

1. Confirm **which cluster** (`cluster.name`, platform folder) and that they mean destroy, not reinstall in place. Needs an
   explicit yes in this conversation (prior or dictated approval doesn't count).
2. If the cluster is reachable, say what outlives the VMs, not cleaned up here: storage on external arrays (CSI
   volumes, hosts, connections from a storage operator), DNS records outside this project, kubeconfig copies.

Then from the toolbox on the jump box (prefix in `ocp-upi-deploy`):

```bash
ansible-playbook playbooks/destroy.yml -e cluster=<name>                    # asks you to type the name
ansible-playbook playbooks/destroy.yml -e cluster=<name> -e confirm=<name>  # non-interactive (only if asked)
... -e destroy_infra=true                                                    # also remove its DNS zone + HAProxy
```

- `destroy_infra=true` in shared-DNS mode edits a CoreDNS other environments use: follow `ocp-upi-infra` (dry-run
  first, explicit approval). It doesn't un-comment old `legacy_zone_file` records; restore them from the `*~`
  backups on the Docker host if wanted back.
- `.state/clusters/<name>/` is kept, incl. `install/` (kubeadmin password, logs). A new install starts with
  `--tags ignition -e ignition_force=true` (old install dir kept as `install.<timestamp>`).
- Verify: `playbooks/status.yml` reports VMs not found, node IPs don't ping, `deploy.yml --tags vms --check` would
  create everything from scratch.
