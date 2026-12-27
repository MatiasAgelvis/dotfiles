# Server doctor — design

Status: implemented 2026-12-27 (v1). Ships observe-only: `DOCTOR_MODE=observe`,
`REBOOT=off`. See "Implementation notes" at the end for the decisions taken
where this design left defaults open.

`server-doctor` is the acting counterpart to `homelab-health`: it watches the
box's dependency layers, applies the narrowest safe fix, and escalates only as
far as needed. `homelab-health` stays alert-only.

Related: `scripts/net-check.sh` (reference probes), `scripts/health-check.sh` /
`systemd/homelab-health.*`, `docs/server.md`, `docs/todos.md`.

## Why

On 2026-12-27 the box became unreachable for ~17 minutes:

- `cloudflared` last registered at 09:31:52 UTC, then logged QUIC and DNS
  timeouts while the service stayed **active**.
- The reboot finished at 09:43:46; the tunnel was back at 09:48:54.
- No OOM, disk pressure, or kernel panic. Disk was 4% used, 14 GiB RAM free.
- Wi-Fi (`wlp2s0b1`) stayed associated and was still receiving router
  multicast, but could not resolve or reach the internet. Ethernet
  (`enp1s0f0`) had no carrier.
- A reboot restored it, but the reboot was a hammer: the fault was local
  network path/DNS, not a crashed host.

Doing nothing leaves us with blind reboots and long outages. An hourly
`if bad: reboot` cron would have been up to 60 minutes late and would reboot
during ISP/router outages where a reboot cannot help. We want the narrowest
fix at the right layer, with a recorded reason.

## Goals

- Detect a broken layer within ~3 minutes of it failing.
- Try the narrowest fix first; confirm the effect before escalating.
- Reboot only as a bounded last resort, never when it cannot help.
- Persist state across reboots; never loop.
- Leave a readable audit trail and notify on changes, not every probe.
- Stop and alert when self-healing fails.

## Non-goals

- Not a monitoring dashboard or a replacement for `homelab-health`.
- Not hardware/IPMI/power control — that is the external witness (companion,
  below).
- Not auto-remediation of application data, disk cleanup, package updates, or
  Cloudflare-side configuration.
- Not an agent/LLM. Fixed probes, fixed allowlisted actions, no dynamic
  commands.

## Design principles

1. **Diagnose bottom-up.** Ask which layer broke, in dependency order. Don't
   restart the tunnel when the internet is down.
2. **Narrowest action first.** Interface → resolver → tunnel → one container →
   network stack → Docker daemon → host. Never restart a healthy service.
3. **Time confirms.** One failed probe is noise. Act only after consecutive
   failures; confirm a fix by re-probing.
4. **One incident, one ladder.** A single incident tracks one failing layer, a
   cooldown, and bounded attempts. Don't stack restarts.
5. **Reboot is earned.** It requires a local, persistent failure after the
   lower rungs failed, and still obeys caps and post-boot grace.
6. **Circuit breakers over heroics.** If the ladder is exhausted, stop and
   alert. A reboot loop is worse than being down.
7. **Observe first.** The doctor ships in observe/dry-run mode. Actions are
   enabled only after a clean observation period.
8. **Least privilege.** It is the one intentionally root service; keep its
   code and configuration root-owned, immutable to the normal user, and free of
   any network-derived commands. See "Privileges" below.
9. **Maintenance mode.** While I am working on the box, the doctor observes and
   logs but never acts.
10. **Notify on transitions.** Entering failure, each action, recovery, and
    escalation. Not every healthy probe.

## Architecture

A oneshot process driven by a systemd timer, not a long-running daemon. Each
run reloads state from disk and re-derives everything from probes, so a crash
or reboot cannot leave a zombie state machine.

```
timer → lock → load state → probe layers → classify
      → no action | one allowlisted action → re-probe → persist → notify
```

| Part | Role | Planned location |
|---|---|---|
| Scheduler | Run every 60 s; first run 2 min after boot | `server-doctor.timer` |
| Probes | Layered health checks; same layer order as `net-check.sh` | inside `doctor.sh` |
| State | Phase, boot ID, failing layer, attempts, reboot history, last diagnosis | `/var/lib/server-doctor/state` |
| Policy | Thresholds, mode, allowlist, interface preference, required stacks | `/etc/server-doctor/env` |
| Executor | Performs only the actions selected by policy; blocked by dry-run/maintenance | `doctor.sh` |
| Notifier | ntfy; reuse existing topic | `/etc/homelab-health/env` |
| Lock | One instance per run | `/run/server-doctor.lock` |
| External witness | Sees dead host, dead router, dead ISP | separate, not v1 |

## Health layers

Probes run bottom-up. A failure at a lower layer ends the diagnosis there:
"WAN down" is not reported as "tunnel broken".

| # | Layer | Probe (concept) | Failure means | Narrowest cure | Reboot? |
|---|---|---|---|---|---|
| 1 | Link | Wired: carrier. Wireless: associated with expected SSID. | Cable/NIC or Wi-Fi association lost | Wired: alert only. Wireless: reassociate / bounce the interface. | No |
| 2 | Address + route | Global IPv4 on a physical interface; default route via it | DHCP or networkd stuck | Renew DHCP; restart networkd; L2 if persistent | Only if local and persistent |
| 3 | LAN | Default gateway answers | Router unreachable / stale Wi-Fi path | Wireless: reassociate then L2. Wired: cable/switch/router — alert only. | Only if wireless and L2 failed |
| 4 | WAN | Internet IP reachable (ICMP + TCP 443) and an HTTPS connection succeeds | ISP or router uplink down | **No local cure.** Alert and wait. | **Never** |
| 5 | DNS | System resolver resolves two known names | Resolver broken | Restart resolved; use configured fallback resolver | No |
| 6 | Tunnel | `cloudflared` active **and actually connected** (readiness/metrics, not just unit state) | Tunnel process/credentials | Restart `cloudflared` | No |
| 7 | Proxy / apps | Traefik `/ping`; required containers healthy; Docker responds | One app/container or Docker daemon | Restart only the broken container/stack; then Docker daemon if unresponsive | Only as last rung, if local |
| — | Host sanity (side checks) | Disk/inode use, free memory/OOM history, clock sync | Resource/time problem | Alert; optionally prune only with an explicit separate policy | No |

Notes:

- `cloudflared.service` being **active** did not mean connected during the
  Dec 27 incident. Use its readiness/metrics endpoint if enabled; otherwise
  treat a recent successful connection as weaker evidence and prefer the
  readiness signal.
- Never use an Access-protected hostname (`server.matiasagelvis.com`) as a
  tunnel health probe: Cloudflare Access returns 302 before the tunnel, even
  during a 1033 outage. Use cloudflared readiness and Traefik `/ping`.
- `homelab-health` remains the alert-only periodic check (15 min); the doctor
  runs every 60 s for detection and does not replace its disk/backup checks.

## State machine

```
HEALTHY
  └─ 1 failed probe ──────────────▶ SUSPECT
       ├─ next probe passes ───────▶ HEALTHY (no action, no alert)
       └─ consecutive threshold ───▶ HEALING: one action for the failing layer
                                        ├─ next pass ────────▶ HEALTHY (notify recovered)
                                        ├─ still failing ────▶ next rung (subject to cooldown)
                                        └─ exhausted ────────▶ ESCALATED (alert; stop acting)

HEALING: reboot allowed & conditions met
  └─ reboot + new boot ID ─────────▶ POST_BOOT_GRACE (10 min, observe only)
                                        ├─ healthy after grace ─▶ HEALTHY
                                        └─ still failing ────────▶ ESCALATED (counts as an attempt)

MAINTENANCE (flag present) ── observe/log only; no transitions to HEALING
```

Persistent state includes: boot ID, phase, failing layer, consecutive failure
count, rung, per-target attempt timestamps, reboot timestamps, incident start,
last diagnosis. A new boot ID switches to `POST_BOOT_GRACE`; counters and
reboot history survive the reboot. When healthy for 30 minutes, the incident
closes and per-incident attempts reset (reboot history stays in its 24-hour
window).

## Remediation ladder

| Rung | When | Actions | Limits |
|---|---|---|---|
| **L1 — narrow** | 3 consecutive failed probes (~3 min) | Reassociate Wi-Fi or bounce interface; restart resolved; restart `cloudflared`; restart one unhealthy container or its compose stack | 5 min cooldown per target; ≤2 per target per hour |
| **L2 — subsystem** | L1 failed and problem persists (~10 min) | Restart the networking stack / renew DHCP; restart Docker daemon if unresponsive | ≤1 per 30 min; never for a WAN-only failure |
| **L3 — host** | L1 and L2 exhausted (~25–30 min), local-only failure, reboot enabled | Reboot | See policy below |
| **L4 — stop** | Anything unresolved | Alert; take no further action until healthy or manually reset | Terminal for this incident |

### Reboot policy

- Only when the failure is local and persistent: no usable LAN path after
  L1/L2. **Never** for WAN-only (gateway OK, internet down), tunnel-only,
  single-container, disk/memory/clock, maintenance, or dry-run.
- `REBOOT=on` is an explicit opt-in; ship with it off.
- At most **1 reboot per 60 minutes** and **2 per 24 hours**, persisted.
- **10-minute grace after boot** before judging again. On 2026-12-27 boot→tunnel
  took ~5 minutes (09:43:46 → 09:48:54), so a short grace would have re-rebooted
  while the network was still coming back.
- A reboot that does not fix the problem is followed by ESCALATED, not another
  immediate reboot.
- Every reboot records its reason and full state; notification is mandatory.

## Privileges and files

The doctor needs root to reassociate the network, restart services/Docker, and
reboot. This is a deliberate trust increase for a box whose normal user is
carefully kept out of the `docker` group.

- The repo is user-writable, so **never run the repo copy as root**. The
  installer copies the script to a root-owned path; only root can change it.
- Config and state are root-owned. Only declarative values in config; no
  command strings, no `eval`, nothing derived from logs or network responses.
- Actions are a fixed allowlist selected by fixed rules. The script is small
  and readable.
- The notifier reuses the existing ntfy topic; no new secret.

| Path | Purpose | Mode |
|---|---|---|
| `scripts/doctor.sh` | Source; installed as `/usr/local/bin/server-doctor` | 0755 root |
| `scripts/install-doctor.sh` | Idempotent installer (like the other install scripts) | — |
| `systemd/server-doctor.service` | Oneshot run as root | 0644 |
| `systemd/server-doctor.timer` | `OnBootSec=2min`, `OnUnitActiveSec=1min`, `AccuracySec=5s` | 0644 |
| `/etc/server-doctor/env` | Mode, thresholds, reboot opt-in, interface preference, required stacks | 0600 root |
| `/var/lib/server-doctor/` | State directory — `0755` so the normal user can traverse it | 0755 root |
| `/var/lib/server-doctor/state` | Persistent state, boot ID, counters, last diagnosis | 0600 root |
| `/var/lib/server-doctor/journal` | Ring-buffer journal read by `--history` | 0644 root |
| `/var/lib/server-doctor/status.txt` | Human/agent status block | 0644 root |
| `/etc/server-doctor/maintenance` | Presence = observe-only (root-owned flag, manual/CLI) | 0600 root |

Planned CLI (design intent): default timed run; `--explain` prints the current
layer diagnosis; `--history` prints the recent diagnosis journal; `--dry-run`
obeys no actions; `--maintenance on|off`; `--reset` clears counters after a
human fix. Exit 0 = healthy/healed, 1 = unresolved (alerted), 2 =
configuration error.

## Integration with existing pieces

- **`homelab-health`** stays alert-only every 15 min. The doctor notifies on
  transitions (failure, action, recovery, escalation). Duplicate alerts in v1
  are acceptable; dedupe can share the state file later.
- **`net-check.sh`** is the human-facing reference for the same layers; keep
  the probe definitions in sync. If the doctor duplicates one, factor it out
  later rather than creating two truths.
- **Stacks**: restart the affected container/stack via the dotfiles deploy
  path (`server/deploy.sh`) when possible, not by restarting all of Docker.
  Current required containers: `traefik`, `oc-sandbox` (config-driven list, not
  hard-coded). No Coolify dependency.
- **ntfy**: reuse `/etc/homelab-health/env`'s topic/URL.

## Local evidence — no dashboard

Grafana/Prometheus are deliberately out of scope for this box: a single-user
server does not need a dashboard stack to keep healthy and patched, and no
monitoring website should have to be published. The useful part of
observability is the history the doctor already sees.

Each run appends one compact record to a bounded local journal (e.g. 7 days,
ring buffer): timestamp, boot ID, per-layer pass/fail, preferred interface,
Wi-Fi signal/bitrate, gateway/WAN latency, cloudflared readiness, Docker
health, and any action taken. `server-doctor --history` prints the last
incident's timeline; full actions and transitions are already in journald and
the state file.

That answers "which layer failed first at 09:32?" without a metrics server. If
graphs are ever wanted, the same state can be exported later; it must not be a
requirement for healing.

## Text status — "all good?"

`server-doctor` also writes a single human-readable block to
`/var/lib/server-doctor/status.txt` after each run:

```
OK · ubuntu · 10:52 UTC
path=ethernet · gw=ok · wan=ok · dns=ok · tunnel=connected · traefik=ok · oc-sandbox=healthy · disk=4% · doctor_age=34s
```

- `OK` only when every layer passes and the file is fresh (< 5 min).
- A fresh failure is `DEGRADED` with the failing layer and since when, plus the
  doctor's disposition (waiting / action taken / escalated).
- Stale or missing → `UNKNOWN`; say so, never default to OK.

Two consumers, one truth:

- **OpenCode app:** mount `status.txt` read-only into `oc-sandbox` and add an
  instruction: read it and answer "all good?" with the verdict + line; if it
  is missing/stale, say the doctor is not reporting; don't probe or guess. No
  host shell in the agent, no new service.
- **SSH / Termius:** `server-status` prints the same block. Useful when the
  app container is the broken part. If the host or tunnel is down, neither can
  answer; that is the external witness's job.

## External witness (companion, not in v1)

The in-host doctor cannot see or fix a dead PSU, kernel hang, unplugged cable,
dead router, or ISP outage. A second, independent observer is required for
full coverage:

- Monitor the tunnel from outside (Cloudflare's own tunnel health
  notifications, or a dedicated health path on a hostname with Access bypass).
  Do **not** use the Access-protected hostname: it returns 302 even when the
  tunnel is down.
- Alert to the phone (same ntfy topic).
- Optional physical remediation: smart plug power-cycle or Wake-on-LAN, ideally
  requiring human confirmation. Start with alert-only.
- Candidate hosts: the Mac, the router if programmable, or a small always-on
  Pi. Decide later; keep it separate from the doctor so one failure can't take
  out both.

## Scenarios

| Situation | Doctor behavior |
|---|---|
| Wi-Fi association lost or stale; gateway fails | 3 min → reassociate/bounce interface; if still failing → network stack; only then (local, persistent) reboot rung |
| Ethernet link down / gateway unreachable | Alert (cable/router); **no reboot** — it cannot fix a cable/switch |
| Gateway OK, internet unreachable (ISP/router WAN) | Alert and wait; **no reboot** |
| Internet OK, DNS broken | Restart resolver after threshold; verify resolution; no reboot |
| Network OK, tunnel not connected | Restart `cloudflared`; after repeated failure alert (credentials/edge config); no network churn |
| Traefik or one container unhealthy | Restart only that container/stack; no Docker/network restart |
| Docker daemon unresponsive while host/network OK | L2 restart Docker; alert; no reboot unless local failure persists |
| Disk nearly full / clock unsynced | Alert only; no automatic destructive cleanup or reboot |
| Host dead / power loss | Outside the doctor — external witness; on-host state resumes post-boot |
| Reboot didn't fix it | Post-boot grace → ESCALATED; no immediate second reboot |
| Maintenance flag set | Observe and log only; no actions |

## Test plan and acceptance

1. **Observe-only** (default) for at least 7 days: confirm logs are readable,
   the diagnosis matches reality, and no false transitions occur.
2. **Fault injection**, one at a time, before the reboot rung is enabled:
   - stop `cloudflared` → restarted within ~4 min, tunnel recovers;
   - stop or mark a container unhealthy → only that stack restarts;
   - break DNS resolution → resolver restarts and resolution works;
   - disconnect Wi-Fi → reassociation succeeds (or explain why it couldn't);
   - block WAN while gateway stays reachable → alert, **zero reboots**;
   - maintenance/dry-run → no actions taken;
   - kill the doctor mid-run → no duplicate action (lock) and state intact.
3. **Controlled reboot-rung test** in a maintenance window only: verify
   post-boot grace, persisted counters, caps, and that a second failure
   escalates instead of looping.
4. **Acceptance:** on a healthy host, seven days with zero actions; each fault
   heals at the intended rung; no reboot for WAN-only, tunnel-only, container,
   or resource failures; every action/transition appears in the journal and
   ntfy; state survives reboot.

## Rollout

- **Prerequisite:** wire Ethernet (`enp1s0f0`) if possible; it had no carrier on
  Dec 27 while Wi-Fi was the only path. Also add a public DNS fallback.
- **Phase 0 — observe:** install timer/service in dry-run, no actions. Review
  a week of logs.
- **Phase 1 — narrow restarts:** enable L1 (tunnel, resolver, Wi-Fi
  reassociation, single container). Reboot off.
- **Phase 2 — subsystem + guarded reboot:** enable L2 and, after review,
  `REBOOT=on` with caps. Then the controlled reboot test.
- **Phase 3 — external witness:** add outside monitoring/alerting and decide on
  any physical power control.

## Open questions

- Confirm cadence/thresholds: 60 s probes, 3 failures for L1, L2 ~10 min,
  L3 ~25–30 min, 10 min post-boot grace, 1 reboot/hour, 2/day.
- Which readiness signal does `cloudflared` actually expose on this host? **Confirmed
  2026-12-27:** metrics on `127.0.0.1:20241`, `/ready` answers when the tunnel is
  up. Installer default is now `CLOUDFLARED_METRICS_URL=http://127.0.0.1:20241/ready`.
- Confirm required containers/stacks and their compose paths. **Confirmed
  2026-12-27:** `traefik`, `oc-sandbox` (now the installer default). Still open:
  should the doctor restart `oc-sandbox` automatically (kills active agent
  sessions) or require a longer threshold? Config per stack.
- Network preference: is `enp1s0f0` becoming permanent? Static IP
  (`docs/server.md` says 192.168.2.3) or DHCP? Wi-Fi becomes fallback only.
- External witness host and method; alert-only vs smart plug/Wake-on-LAN.
- Accept duplicate alerts with `homelab-health` in v1, or dedupe from day one?
- Is automatic reboot acceptable at all, even capped? Default remains off.

## Implementation notes (v1)

Files: `scripts/doctor.sh` (installed as `/usr/local/bin/server-doctor`,
plus the `server-status` symlink), `scripts/install-doctor.sh`,
`systemd/server-doctor.{service,timer}`, `scripts/doctor-selftest.sh`.

The self-test drives the script with fake probes, a fake clock and a fake boot
ID (`./scripts/doctor-selftest.sh`, 105 assertions). It covers: transient blips,
L1 cooldown and hourly cap, WAN-only (zero actions), the Wi-Fi ladder through
L2 and L3, post-boot grace and post-reboot escalation, container-scoped
restart vs Docker daemon restart, maintenance mode, dry-run, status freshness,
a fully disassociated Wi-Fi interface, the tunnel journal fallback, file modes
for the non-root reader, CLI edge cases and the allowlisted config parser.

Decisions where the design left room:

- **Observe mode is a dry-run.** Transitions, journal, `status.txt` and ntfy
  transitions all run; the ladder computes the action it *would* take and logs
  `observe (would run L1: ...)`. Attempts are not recorded, so the reboot rung
  can never be reached while observe-only.
- **WAN probe**: ICMP *or* TCP 443 to `WAN_PING_TARGET`, then an HTTPS 2xx from
  `WAN_HTTPS_URL`. Requiring ICMP strictly would false-fail on ISPs that drop
  it; TCP 443 is the gate.
- **Tunnel readiness**: `CLOUDFLARED_METRICS_URL` when set (expected 2xx).
  The installer sets it to `http://127.0.0.1:20241/ready` (confirmed on the box).
  When empty, the weaker fallback applies: unit active, a `Registered tunnel
  connection` line in the last 200 journal lines, and no warnings in the last
  `TUNNEL_ERROR_WINDOW_MIN` (6) minutes.
- **No action, escalate immediately**: WAN, wired link/gateway failures, and
  tunnel after its L1 budget — these are external or credential problems.
  They get one alert and are then observed until recovery.
- **L3 reboot is allowed only** for the Wi-Fi path (link/address/LAN) and for a
  Docker daemon that stays unresponsive after L2, subject to `REBOOT=on`, the
  hourly/daily caps and the L3 age window. A single broken container never
  reboots the host.
- **A transient failure does not notify.** `SUSPECT → HEALTHY` is silent; the
  first alert is when the threshold is reached (`SUSPECT → HEALING`), matching
  the "no action, no alert" line in the state machine. A human reboot
  mid-incident resumes the ladder after the grace period with the same caps.
- **Status fields**: `proxy=ok|fail|skip` for the Traefik `/ping` check, each
  required container as `name=healthy|unhealthy|skip`, and a third `updated=<epoch>`
  line so consumers can judge freshness (`--status` / `server-status` turns a
  file older than 5 minutes into `UNKNOWN`). Containers without a Docker
  healthcheck count as `healthy` while running.
- **Host sanity** (disk, free memory, clock) is alert-only: it flips the
  verdict to `DEGRADED` and exits 1, but never starts a ladder or a reboot.
- **Fully disassociated Wi-Fi still heals.** `define_ladder` falls back to the
  Wi-Fi ladder for `link`/`addr`/`lan` when no path was found and `WIFI_IFACE`
  is configured (and wireless where sysfs exists). The probe still fails, and
  `path=none` is reported; previously this fell through to the wired
  "alert only" branch. If the Wi-Fi path came from `NET_PREFER` while
  `WIFI_IFACE` is unset, the ladder acts on `PATH_IFACE` instead of an empty
  interface.
- **Interface's own wpa_supplicant.** `netstack_restart` restarts
  `netplan-wpa-<WIFI_IFACE>.service` (falling back to `wpa_supplicant.service`),
  not the generic `-u -s` instance. `wifi_reassociate` tries `wpa_cli` with
  `WPA_CTRL_INTERFACE_DIR` (default `/run/wpa_supplicant`) before the plain
  default and the link-bounce fallback.
- **Journal fallback without pipefail traps.** `probe_tunnel` captures journal
  output into variables before matching (`journalctl | grep -q` under pipefail
  can SIGPIPE journalctl and flip both checks).
- **Readable without sudo.** The state dir is `0755`; `status.txt` and the
  journal are `0644`, while `state` stays `0600 root`. `--history` and
  `server-status` work as the normal user.
- **Mutating CLI checks its writes.** `--maintenance` and `--reset` return
  non-zero (with a "run with sudo?" hint) when they cannot write; `--reset`
  also clears the side-check state. `--dry-run` may appear before or after the
  command.
- **Action timeouts** match the unit: `restart_unit`/`netstack_restart`/`docker
  restart` are capped (`timeout 60`/`90`) so `TimeoutStartSec=120` does not kill
  a run mid-action.
- **Defaults**: `REQUIRED_STACKS=traefik,oc-sandbox`,
  `CLOUDFLARED_METRICS_URL=http://127.0.0.1:20241/ready` (both confirmed on the
  box), `REBOOT=off`, `DOCTOR_MODE=observe`. The script itself still defaults
  the URL to empty so the journal fallback works on a host without metrics.
  Enabling phases means editing `/etc/server-doctor/env`.
