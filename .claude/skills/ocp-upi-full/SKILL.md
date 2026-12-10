---
name: ocp-upi-full
description: End-to-end runbook for a cluster of this project, from nothing to fully configured (install phases, DNS/HAProxy, users, PX-CSI storage on FlashArray, day-2 operators, Portworx Backup, migration) in order, running only what the cluster config enables, with every gate, timing and owning skill. Entry point for short or spoken (dictated) requests. Use whenever the user wants to deploy, rebuild, redeploy, resume or continue "the cluster", "OpenShift", "everything" or "from scratch", or asks where a deployment stands or what comes next. A project built on the cluster (sibling checkout with its own CLAUDE.md, e.g. RHOSO in ../rhoso) has its own runbook, which calls this one.
when_to_use: Spoken prompts such as "deploy OCP", "deploy the cluster", "rebuild OpenShift", "continue the install", "where are we". Dictation may write OCP as "O C P", OpenShift as "open shift", Portworx as "port works", FlashArray as "flash array".
---

# A cluster, start to finish

Read `CLAUDE.md` first. Each step names its owning skill; follow it.

## 1. Pin down the target before anything runs
- **Cluster**: the only `clusters/*.yaml` that isn't an example. Several: ask, never guess. Say it back in the first
  line ("Cluster X: ...").
- **Rebuild or resume?** A running cluster of that name is never torn down on the strength of "deploy" or
  "rebuild". Teardown =
  `ocp-upi-teardown`, own explicit yes.
- **Where are we**: `ocp-upi-status` (read-only) + newest `.state/*.log`. First phase not done = start.
- Then a one-line plan: steps, rough time, which steps stop for a yes.

## 2. Steps
Gate = show the `--check --diff` result, stop until the user says yes in a reply (a voice prompt asking for the
deployment is not that yes). "if" rows run only when the config enables them.

| # | Step | How | Time | Gate |
|---|------|-----|------|------|
| 0 | Jump box (if none yet) | `ocp-upi-jumpbox`: `tools/jumpbox.ps1` / `tools/jumpbox.sh` from the workstation (creates the VM, builds the toolbox, so step 1 is done) | 20-30 min | vCenter apply |
| 1 | Toolbox image | `docker buildx bake -f compose.yaml --allow=network.host toolbox` on the jump box (CLAUDE.md "Docker DNS": host networking, lab DNS can sit in docker0's 172.17.0.0/16); only if `docker/` changed or no image | 5-10 min | - |
| 2 | DNS + HAProxy | `ocp-upi-infra`: `infra.yml` (also `deploy.yml --tags infra`) | 1 min | shared CoreDNS / AD DNS |
| 3 | Install | `ocp-upi-deploy`: `deploy.yml` (tools, preflight, ignition, isos, vms, baremetal, bootstrap, workers, complete); physical workers (`machine: baremetal`): `ocp-upi-baremetal` | ~45 min | bare-metal install: the user names each server (`bm_install`) |
| 4 | Users (if `identity.htpasswd.enabled`) | `ocp-upi-deploy` "Changes after install": `users.yml` | 2 min | removing kubeadmin |
| 5 | Storage (if `storage.portworx.enabled`) | `ocp-upi-storage`: `storage.yml --tags nics`, `network`, `node`, `flasharray`, `portworx`, `smoke` | ~1 h (`node` reboots each node) | FlashArray |
| 6 | Operators (if `addons:`) | `addons.yml` (each pinned CSV, Manual approval) | 10-20 min | - |
| 7 | Backup (if `backup:`) | `backup.yml`; CLAUDE.md "Portworx Backup" | 10 min | - |
| 8 | Migration (if asked) | `ocp-upi-migration`: `migration.yml --tags array,vsphere,mtv`; a demo run: `ocp-upi-migration-demo` (`--tags run -e plan_name=<plan>`) | 20 min (+5-15 per run) | FlashArray, vCenter; a reset deletes the migrated VM |

Step 3 ignition is valid 24 h. Never resume a bootstrap from older ignition: the isos phase refuses it, then
ignition, isos and vms rerun.

## 3. Running it
- `bash tools/sync.sh` first; every command through the toolbox on the jump box, always `-e cluster=<name>`.
- Long steps (3, storage `nics`/`node`): background, output to `.state/<name>-<step>.log`; read with
  `grep -E "fatal|PLAY RECAP" -A8`.
- After each step, a one-line status: done, `changed`/`failed` counts, next step. A phase rerun must be `changed=0`.
- Failure: stop, read the log and the owning skill's troubleshooting table, fix the cause, rerun only that phase.
- When done, run `ocp-upi-status` and report in plain words. If a project built on the cluster is next (e.g.
  `../rhoso`), return to its runbook (`../rhoso/.claude/skills/rhoso-lab/SKILL.md`) rather than ending.
