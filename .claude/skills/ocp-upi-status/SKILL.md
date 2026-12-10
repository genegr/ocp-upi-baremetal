---
name: ocp-upi-status
description: Read-only health check of an OpenShift UPI cluster built with this project and everything it depends on (DNS records, HAProxy pools, the VMs and their nested-virtualization flag, nodes, cluster operators, pending CSRs), via playbooks/status.yml in the toolbox container. Use whenever the user asks whether a cluster is up, healthy or finished installing, wants a sanity check before or after a change, asks why the API, console or *.apps routes don't answer, or reports any cluster problem needing first-line triage, even if they just say "the cluster" or "the lab".
---

# Cluster status

Read-only. From the toolbox on the jump box (prefix in skill `ocp-upi-deploy`), one cluster per run (`ls clusters/*.yaml`):

```bash
ansible-playbook playbooks/status.yml -e cluster=<name>
```

Checks, in order: 1. every DNS record vs `dns_servers[0]` (dig); 2. VIP ports and HAProxy pools (stats CSV); 3. each VM's power and nested-virt flag (platform `vm_state.yml`); 4. physical workers (`machine: baremetal`): power and an install ISO still inserted, by Redfish GETs (a rejected BMC login is a FAIL: don't rerun until the vault is fixed, BMCs lock accounts); 5. ClusterVersion, nodes, cluster operators, pending CSRs.

`Report` task lists `ok`/`WARN`/`FAIL` lines, ends `RESULT: HEALTHY` (maybe "with warnings"). Any FAIL fails the playbook.
Report in plain words: say whether the cluster is usable, then list only the WARN/FAIL lines and what they mean.

## Reading results
- Ingress pool with fewer nodes UP than exist: normal (fewer routers than nodes); FAIL only when no backend is UP.
- Missing bootstrap VM: expected after the bootstrap phase.
- ClusterVersion not Available/Progressing during the first ~30 min after bootstrap: install in progress.
- `nested_virt is X, config says Y`: VM drifted from config; `playbooks/rolling_update.yml` reconciles node by node (power cycle).
- Pending CSRs on a running cluster: usually a new or rebuilt node. Check they belong to expected nodes, then `deploy.yml --tags workers` (approves only listed nodes).

## Deeper triage
- `playbooks/tools/oc.yml -e cluster=<name> -e "oc_args='get co'"` (also `get nodes -o wide`, `adm top nodes`, …).
- Console without SSH: include `platforms/<platform>/tasks/console.yml` with `-e console_node=<n>`; screenshot lands in `.state/clusters/<name>/`, read the image.
- Node shell from the toolbox: `ssh -i .state/ssh/id_ed25519 -o UserKnownHostsFile=/dev/null core@<node-ip>` (rebuilt nodes reuse IPs with new host keys; the project key is authorized on nodes this framework installed).
