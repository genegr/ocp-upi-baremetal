---
name: ocp-upi-infra
description: Deploy, update, verify or roll back the DNS records and HAProxy load balancer an OpenShift UPI cluster of this project depends on, as containers on the infra Docker host (role infra, playbooks/infra.yml, run from the toolbox container). Use whenever the user wants to set up or change the cluster DNS zone or load balancer, add records or nodes to HAProxy, switch between managed and shared CoreDNS, cut over from a hand-made HAProxy, debug api/api-int/*.apps resolution or LB ports 6443/22623/80/443, or remove a cluster's infra.
---

# Cluster DNS + HAProxy on the infra Docker host

Run from the toolbox on the jump box (prefix: skill `ocp-upi-deploy`); always `-e cluster=<name>`:

```bash
ansible-playbook playbooks/infra.yml -e cluster=<name> --check --diff   # ALWAYS first; show the user the diff
ansible-playbook playbooks/infra.yml -e cluster=<name>                  # deploy; verified, rolled back on failure
ansible-playbook playbooks/infra.yml -e cluster=<name> --tags dns|lb
ansible-playbook playbooks/infra.yml -e cluster=<name> --tags dns_forward   # only infra.dns.forward_zones blocks
ansible-playbook playbooks/infra.yml -e cluster=<name> -e infra_state=absent
```

`infra.dns.forward_zones` (`[{zone, servers, probe}]`) forwards other zones (e.g. a source vCenter's for MTV) to their
own DNS. Shared mode: one marked Corefile block per zone, verified via its `probe` name (rolled back if it doesn't
resolve), never removed on destroy (other clusters may use it). Still needs `--check --diff` and the user's go-ahead.

Access: the toolbox reaches `infra.user@infra.host` with `.state/ssh/id_ed25519` (authorized once there); that user
must be able to run `docker`.

## What it manages
Rendered from the cluster model. Never hand-edit generated files on the host: the next run overwrites them.
- **`managed` DNS**: container `<cluster>-coredns` in `<infra.base_dir>/<cluster>/coredns/`, authoritative for the
  cluster zone, forwards the rest, bound to `infra.dns.listen`.
- **`shared` DNS**: adds `db.<zone>` to `infra.dns.shared.config_dir` and a Corefile block between
  `# BEGIN ocp-upi <zone>` / `# END ocp-upi <zone>`. Optionally comments out the cluster's old records in
  `legacy_zone_file`. Restarts `infra.dns.shared.container` (`docker_container restart`) only on change.
- **`ad` DNS**: AD-integrated primary zone `<cluster>.<base_domain>` (replication `infra.dns.ad.replication`, dynamic
  updates off) on DC `infra.dns.ad.server` (inventory host `ad_dns`, WinRM, `vault_ad_user`/`vault_ad_password`), with
  every `c.dns_records` A record and, if `infra.dns.ad.reverse_zone` is set (must already exist), the nodes' PTRs.
  Nothing else on the DC is touched. `infra_state=absent` removes PTRs and zone; a node dropped from the config keeps
  its record until then. `--check` on a new zone skips the records (the zone task shows it).
- **HAProxy**: compose project `<cluster>-haproxy` in `<infra.base_dir>/<cluster>/haproxy/`, publishing 6443, 22623,
  80→8080, 443→4443 and a stats page, on both VIPs. Config validated with `haproxy -c` before it's written.
  `infra.haproxy.replace_compose_dir` stops a hand-made HAProxy once (cutover), restores it if the new one fails.
- **Verification** (toolbox): `community.general.dig` lookup on every record plus `infra.dns.verify_names`,
  `wait_for` on every VIP port, the stats page.

## Rules
- **Shared CoreDNS and AD DNS are other people's DNS.** AD: no restart, but a zone change replicates to every DC.
  Shared CoreDNS: a real run restarts it (~1 s blip for every zone) and may edit their parent zone file. Show the
  `--check --diff` output and get the user's explicit go-ahead in this conversation first; same for a HAProxy cutover.
- Before a shared-mode change, record `lookup('community.general.dig', ...)` answers for a few other zones and compare
  afterwards; the playbook's `verify_names` does this for the names listed.
- Backups: Ansible writes `<file>.<timestamp>~` next to each changed file on the Docker host.
- `--check` can't show container restarts or verification (skipped): say so when reporting a dry run.
