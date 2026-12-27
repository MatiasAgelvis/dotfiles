# External witness — design

Status: proposed (2026-12-27). Not implemented.
Companion to `docs/doctor.md`.

The doctor runs on the box it heals, so it cannot report a dead host, router,
or ISP — and when the host's network is down, neither it nor `homelab-health`
can send anything. The witness is a small observer **outside** the homelab
that answers "is it reachable from the internet?" and tells the phone when it
is not. No public dashboard or status page.

## Why

On 2026-12-27 the tunnel was down (Access-authenticated requests returned HTTP
530 / `error code: 1033`) and it was found by checking manually. A host that
is off, panicked, or cut off from its ISP looks the same from inside: nothing.
Only an outside vantage point can report that the door does not answer.

## Goals

- Detect loss of public reachability within ~5 minutes.
- Distinguish "tunnel/host unreachable" from "origin/Traefik down" where
  possible.
- Alert the phone once on failure and once on recovery; remind while down.
- Stay independent of the homelab: no homelab credentials, no code running on
  `ubuntu`.
- No public website or dashboard.

## Non-goals

- Replacing the doctor or `homelab-health`; app and container failures are
  theirs.
- Metrics, graphs, or historical dashboards.
- Automatic restart or power control (possible later; a hardware decision).
- Proving LAN/router health beyond reachability.

## What "reachable" means

A probe must get an answer from the origin through Cloudflare and the tunnel —
not from Cloudflare's Access gate.

| Signal | Proves | Misses |
|---|---|---|
| Cloudflare tunnel health / notifications (dashboard or API) | At least one `cloudflared` connector is connected | Traefik or the origin is down |
| HTTPS to a dedicated health endpoint through Tunnel → Traefik, with an Access service token → `204` | Host, WAN, tunnel, Traefik, endpoint | App-specific failures |
| Dead-man heartbeat from host to an external service | Host/OS/internet up (depends on path) | Tunnel-only failure if direct; external service outage |
| Request to an Access-protected URL without a token | Nothing | Everything: Access returns `302` to login even during a 1033 |

**Never use a plain `https://server.matiasagelvis.com/` request as the probe.**
Without auth it redirects to `cloudflareaccess.com` whether the tunnel is up or
down. A 302 is not a health signal.

## Health endpoint

Best signal: one tiny endpoint, e.g. `health.matiasagelvis.com` (or a
dedicated path), through the tunnel → Traefik → a responder that returns `204`
and nothing else.

- Independent of `oc-sandbox`, so an agent restart is not an outage. Traefik is
  enough; if Traefik is down, that is worth an alert.
- Protected by a Cloudflare Access **service token** (not SSO). The witness
  stores `CF-Access-Client-Id` / `CF-Access-Client-Secret`; the Access policy
  allows only that token.
- Response is only `204`; no version, state, or body.
- A path on an existing origin is acceptable if a separate hostname is
  undesirable, but it inherits that app's availability.

## Where it runs

It must not run on `ubuntu`. Options, in order of preference:

1. **Cloudflare's tunnel health / notifications** — zero new infrastructure;
   use first for "connector disappeared". It cannot see a connected tunnel
   with a dead origin.
2. **An external HTTP monitor** that supports custom headers and 60 s
   intervals — send the Access service-token headers, expect `204`, alert on
   non-204 or timeout. A hosted monitor or a tiny VPS works.
3. **A small script on an always-on device** (router if scriptable, Pi, VPS) —
   same check, own state and alerting, more control. The Mac is not suitable
   unless sleep is disabled (it slept Dec 26–27).
4. **Dead-man's switch** — the host sends a heartbeat every minute to an
   external service; a missing heartbeat raises the alert. A heartbeat through
   the tunnel also covers the tunnel; a direct heartbeat covers host/ISP only.

Recommended v1: **1 + 2**, optionally 4. That covers "tunnel/host gone" and
"tunnel up, origin dead" without a dashboard.

## Probe and alert policy

- Interval 60 s; timeout 5 s.
- `OK` → `SUSPECT` after one miss; `DOWN` after three consecutive misses
  (~3 min). Alert once on entering `DOWN`; remind every 30–60 min while down;
  alert once on recovery.
- Coordinate with the doctor: the doctor may restart `cloudflared` in ~3 min.
  The witness threshold should be ≥5 min, or it will buzz for blips the doctor
  already fixed. It is the alarm for "the doctor did not fix it / cannot act".
- Classify the failure in the message:

| Observation | Meaning |
|---|---|
| `1033`/`530`, connection timeout | Tunnel/host unreachable |
| `502`/`504` | Tunnel up, origin/Traefik down |
| `302`/`403`, Access login page | Access/service-token problem, not a homelab outage |
| Expected `204` | Healthy |

- State is kept by the witness. If the monitor itself is down, nobody knows —
  options 1, 2, and 4 should not all depend on the same component.
- Alert-only in v1. Smart plug/Wake-on-LAN is a later decision with approval;
  no automatic power cycle.

## Security

- The endpoint is small and locked by an Access service token; avoid an
  anonymous bypass. If bypass is unavoidable, only the exact health path, and
  it returns only `204`.
- Service-token secret lives only on the witness, never in git; rotate it and
  restrict the Access policy to that token.
- The notifier topic is a secret too; keep it in a root-only env file.
- The witness is read-only: no mutating endpoint, no homelab credentials.
- No public status page or dashboard.

## Test plan and acceptance

- Baseline: 24 h with no false alerts.
- Stop `cloudflared` for longer than the threshold (doctor in maintenance
  mode or disabled) → `DOWN` alert within threshold, class "tunnel/host
  unreachable".
- Stop Traefik → "origin down" alert while the tunnel remains connected.
- Cut router/ISP → `DOWN` alert from the external vantage point.
- An unauthenticated request to the probe URL returns `302`/`403` and is
  **never** counted as healthy.
- Recovery: one "recovered" message; no spam during the event.
- Stop the heartbeat source → dead-man alert after grace (if enabled).
- Phone notification path is exercised in the same run.

## Rollout

1. Turn on Cloudflare tunnel alerts; stop `cloudflared` for longer than the
   threshold and confirm delivery.
2. Add the `204` endpoint + Access service token; configure the external
   monitor (headers, expected `204`, 60 s); test the cases above.
3. Optionally add the dead-man heartbeat and choose the reminder cadence.

## Open questions

- Which external monitor/host: hosted with custom headers, or own VPS/Pi?
  Confirm it can send `CF-Access-Client-*` headers and treats `302` as failure.
- Dedicated `health.matiasagelvis.com`, or a path on an existing hostname?
- Service-token policy and rotation ownership; where the witness config lives.
- Alert thresholds/reminders; same ntfy topic or a separate `homelab-witness`
  topic; email fallback?
- Is the dead-man's switch still needed if Cloudflare alerts and the external
  probe are both in place?
- Is physical power control ever wanted, or alert-only forever?
