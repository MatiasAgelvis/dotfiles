# Pinned image updater — design

Status: implemented 2026-12-28 (v1). Ships `POLICY=pin` (helper-only) with the
timer enabled; patches are a policy change after the rehearsal. See
"Implementation notes" at the end for open questions that were decided and
those still needing verification on the box.

A reusable updater for a containerized app whose code lives in a pinned image and
whose state lives outside the container. It should feel close to `brew upgrade`
from the operator's side, while protecting the one thing `brew` does not have:
a database that migrations can move forward but not back.

Related: `docs/backups.md`, `docs/doctor.md`, `docs/witness.md`,
`docs/server.md`.

## The image *is* the app

For `/opt/oc-agent` the update path is an image swap, not an in-container
install:

- `ghcr.io/anomalyco/opencode:2.2.5` is an Alpine base plus the OpenCode binary
  (`ENTRYPOINT ["opencode"]`, binary at `/usr/local/bin/opencode`). There is no
  Dockerfile on the host; `compose.yaml` references the published image
  directly. The 2.2.5 image uses Alpine 3.24.3; 2.6.7 uses Alpine 3.25.1.
- State is in bind mounts (`/opt/oc-agent/{data,work,inbox}`), and the
  container has `read_only: true` with `OPENCODE_DISABLE_AUTOUPDATE=1`, so
  OpenCode cannot replace itself.
- The tunnel is independent (`opentunnel-default.service`, a `matias` user
  unit) and keeps running across a recreate. Only `127.0.0.1:4096` drops for a
  few seconds.
- GHCR publishes exact version tags and `latest`; it does **not** publish a
  minor-stream tag (`2.6` → 404, confirmed). A "patch stream" therefore has to
  be computed from the tag list, not pulled from a floating tag.

Migration risk is the reason the updater can't be a bare `pull && up`:
a newer image may migrate the SQLite schema on first boot, and reverting the
tag alone does not undo that.

## Simplicity ladder

| Level | Mechanism | Effort / risk | Rollback |
|---|---|---|---|
| **0 — Manual pin** | Edit the tag, `compose pull`, `compose up -d --wait`, verify | 1 minute; low drama; you choose when | Manual, with DB backup |
| **1 — Manual helper** | One command: check idle → backup → pull → up → verify → rollback on failure | One command; no scheduler | Built in |
| **2 — Scheduled patch-only** | Level 1 + a root systemd timer; same-minor patch releases only; minor/major notify only | Set and forget for patches; occasional manual bump | Built in |
| **3 — Track `latest`** | `image: …:latest` + pull/recreate on a timer or Watchtower | Least code, but auto-applies minors/majors; no idle check, backup or rollback unless wrapped | None unless wrapped |

Recommendation: start at **manual pin/helper** for the 2.2.5 → 2.2.7 → 2.6.7
moves, then run **level 2** once a minor line is current (e.g. 2.6.x). Level 3
is the literal brew analogue but unsafe for a stateful database without a
backup wrapper; if used, it should still be level 1's helper, just with
`POLICY=latest`.

## Goals and non-goals

**Goals**

- Safely update a pinned image with a single command, or unattended on a
  schedule for patch releases.
- Never lose the database, even when the new image fails during migration.
- Never interrupt active user work (OpenCode sessions/jobs) for an unattended
  update.
- Work for another compose app by changing config and a small root-owned
  adapter, not the core script.
- Tell the operator what happened (ntfy) and record why (journal + state).

**Non-goals**

- Updating non-containerized software (do that with the OS/package manager).
- Zero-downtime / blue-green deployment. Two processes must not share a
  SQLite database while a migration runs; a few seconds of downtime is the
  right trade for a single-user app.
- Auto-applying minor or major version bumps.
- Replacing restic/off-box backups; the pre-update backup is for fast rollback.
- Arbitrary hooks supplied by the environment. Adapters are root-owned paths,
  not command strings from a config file.

## Architecture

One generic root-owned program, one root-owned config/adapter set per app, and
one systemd timer per app.

| Part | Purpose | Suggested location |
|---|---|---|
| `image-updater` | The engine: policy, lock, state machine, compose operations, notify | `/usr/local/sbin/image-updater` (root:root 0755) |
| Config | Declarative values only | `/etc/image-updater/<app>.env` (root, 0600) |
| Adapter | Optional root-owned hooks for idle/backup/restore/verify | `/usr/local/libexec/image-updater/<app>/` |
| State | Phase, previous/current tag, backup path, last result, hold-until | `/var/lib/image-updater/<app>/state` (0600) |
| Backups | Pre-update snapshots | `/var/backups/image-updater/<app>/` (0700, files 0600) |
| Lock | One run per app; no overlap with manual runs | `/run/image-updater/<app>.lock` |
| Hold / maintenance | Human switch to suppress automatic updates | `/etc/image-updater/<app>.hold` (root) |
| Scheduler | Oneshot + timer | `image-updater@<app>.service` / `image-updater@<app>.timer` |
| Notification | ntfy, reusing the existing topic | `/etc/homelab-health/env` |

The engine is a oneshot process run by systemd (or manually with
`sudo image-updater <app>`), not a daemon. State is persisted before every
destructive step so a crash or kill mid-update can be completed or rolled back
on the next run.

## Configuration

Values are declarative; the engine validates them before doing anything.
Example for OpenCode:

| Key | Example / meaning |
|---|---|
| `APP` | `oc-agent` |
| `PROJECT_DIR` | `/opt/oc-agent` (compose project dir, root-owned once migrated) |
| `COMPOSE_FILE` | `/opt/oc-agent/compose.yaml` |
| `SERVICE` | `opencode` |
| `CONTAINER` | `oc-sandbox` |
| `IMAGE_REPO` | `ghcr.io/anomalyco/opencode` |
| `TAG_SOURCE` | `env` — tag lives in a root-only env var read by compose (`image: ${IMAGE_REPO}:${IMAGE_TAG}`) |
| `TAG_VARIABLE` | `IMAGE_TAG` in `/etc/image-updater/oc-agent.env` or a root-only compose env file |
| `POLICY` | `pin` \| `patch` \| `latest` |
| `ALLOW_PRERELEASE` | `false` |
| `WAIT_TIMEOUT` | `90` seconds for `docker compose up -d --wait` |
| `BACKUP_KEEP` | `5` snapshots |
| `HOLD_AFTER_FAILURE` | `24h` |
| `SCHEDULE` | timer-side; not in the env file |
| `ADAPTER_DIR` | `/usr/local/libexec/image-updater/oc-agent` |
| `NTFY_ENV_FILE` | `/etc/homelab-health/env` |
| `VERIFY_HOOK`, `IDLE_HOOK`, `BACKUP_HOOK`, `RESTORE_HOOK` | fixed root-owned executable paths; empty = generic default |

Policy semantics:

- **`pin`** — current tag only; `--check` tells you if a newer version exists.
- **`patch`** — same `MAJOR.MINOR` as the tag in use; pick the highest stable
  `MAJOR.MINOR.PATCH` tag. A newer minor/major is notified, never applied.
- **`latest`** — follow the registry's `latest` tag; still runs the same
  backup/verify/rollback flow. Intended for stateless or easily-restored apps.
- Any policy can be bypassed for one run with an explicit
  `sudo image-updater <app> --to <tag>`, e.g. the manual move from 2.2.7 to
  2.6.7. The target must match the repo's allowed tag pattern.

## Update flow

The engine writes one state phase before changing anything. On a crash or
timeout, the next run sees an unfinished phase and either completes
verification or rolls back — never leaves a half-applied update silently.

```
LOCK → CHECK → IDLE? → BACKUP → PULL → SWITCH → RECREATE → VERIFY
                                             ├─ ok  → DONE  (notify)
                                             └─ bad → ROLLBACK → ok  → HELD (notify)
                                                                 └─ bad → FAILED (urgent notify, stop)
```

1. **Lock and load.** Acquire the per-app `flock`; load and validate config.
   Exit quietly if the hold file exists (report the hold reason if manual).
2. **Resolve.** Read the current tag from the compose env; list eligible
   registry tags; compute the target. `--check` stops here (no writes).
3. **Idle gate.** Call the idle hook (OpenCode: a read-only API query for
   active sessions and background jobs). If busy, record `deferred`, notify at
   most once per day, and exit without changing anything.
4. **Backup.** Run the backup hook while the app is still serving. For SQLite,
   use the online backup API (`sqlite3 .backup`), never `cp` (the WAL makes a
   plain copy inconsistent). Integrity-check the backup. Include any
   non-database state that migrations could touch (for OpenCode, check whether
   `auth.json` or other files in `data/` need saving alongside the DB). Record
   old tag, old image digest, tag env value and backup path in state.
5. **Pull.** `docker compose pull <service>` while the old container keeps
   serving. Abort cleanly if the pull fails or the tag does not exist — no
   downtime, no state change.
6. **Switch and recreate.** Atomically write the new tag to the root-only tag
   env (temp file + rename; keep the previous value). Run
   `docker compose up -d --wait --wait-timeout "$WAIT_TIMEOUT"` under a timeout.
   Compose recreates only the changed service.
7. **Verify.** Health status is `healthy`; the app-specific verify hook passes;
   the running version equals the target (OpenCode: `GET /api/info` reports
   version X, Basic auth; also run the root verification script). Check logs
   for startup/migration errors.
8. **Success.** Record `DONE`, keep the previous image and backups, prune only
   older backups, notify old → new with backup path and duration. Keep the last
   image for manual rollback.
9. **Failure.** Roll back automatically (below). If rollback succeeds, record
   `ROLLED_BACK` and set a hold for `HOLD_AFTER_FAILURE` so the timer doesn't
   retry the same broken release every day. If rollback fails, record
   `FAILED`, notify urgently and stop touching the app.

Rollback rules:

- Stop the new container first; never copy a DB under a live writer.
- Remove SQLite `-wal` and `-shm` files, restore the DB backup, restore the
  previous tag (and env), `docker compose up -d --wait`, verify the old version
  and health. Restore file ownership (`uid 1000` for OpenCode's data).
- A failed rollback is a human page, not a retry loop.
- After any rollback, do not auto-apply that target again until it has a newer
  patch tag or a human clears the hold.

## Adapter contract

The engine handles compose, registry tags, locks, state, ntfy and the generic
health check. App-specific knowledge lives in four root-owned executables:

| Hook | Input | Required behavior |
|---|---|---|
| `idle` | none | Exit 0 when safe to recreate; 1 when work is active. Read-only. |
| `backup` | destination directory | Create a consistent snapshot, verify it, print its path. No secrets on stdout. |
| `restore` | backup path | Restore while the container is stopped; fix ownership. Exit non-zero on failure. |
| `verify` | expected tag/version | Exit 0 only if the new version is actually serving the app correctly. |

Defaults for simple stateless apps: no idle hook (always idle), tar the data
directory after stopping, HTTP health check. For OpenCode, `verify` checks
health + `/api/info` version + `verify.sh`; `backup` does the SQLite online
backup; `idle` checks active sessions/jobs. A multi-service compose stack can
use the same engine: lock per project, recreate only the target service, and
let the adapter judge whether other services must restart.

## OpenCode reference notes

- Current reference state (2026-12-27): image `ghcr.io/anomalyco/opencode:2.2.5`,
  service `opencode`, container `oc-sandbox`, data under
  `/opt/oc-agent/data`, DB
  `data/.local/share/opencode/opencode.db` plus WAL/SHM. App is normally idle
  at night; the 2026-12-27 win was a clean manual update window.
- Upstream tags include `2.2.6`, `2.2.7`, `2.6.0`–`2.6.7`, and `latest`; there
  is no `2.6` minor tag. A `patch` policy on 2.2.5 would select 2.2.7, not
  2.6.7 — the minor move is a deliberate `--to 2.6.7` (or `--to latest`) after
  reading release notes.
- Suggested rehearsal: backup → `--to 2.2.7` → check phone reconnects and DB is
  fine → backup → `--to 2.6.7` → check again. Then switch policy to `patch`
  for 2.6.x. This proves backup/verify/rollback before crossing four minors.
- The phone app compatibility across 2.2.5 → 2.6.7 is not proven by the
  server-side checks; test it manually during the rehearsal. Pairing and the
  OpenTunnel hostname are untouched by the recreate.
- Keep `OPENCODE_DISABLE_AUTOUPDATE=1` and `read_only: true`; the image must
  remain the source of the binary.

## Security and ownership

The updater necessarily runs as root (compose/Docker). Its trust boundary is
the same as the doctor's and stricter in one way: it modifies what root will
run at the next boot.

- **Fix the current layout first.** `/opt/oc-agent` is `matias:matias 0700`,
  `compose.yaml` is matias-writable, and `oc-agent.service` runs as root with
  `WorkingDirectory=/opt/oc-agent`. Any `matias` process can change compose and
  obtain root on the next boot. Before installing this updater, make the
  compose file, tag env, config and root-run scripts root-owned; keep
  `data/`, `work/`, `inbox/` owned by uid 1000. Keep the updater and adapters
  outside `/opt/oc-agent`.
- Root-owned config contains declarative values only; adapters are fixed
  paths, not command strings from an untrusted source. Never `eval` registry
  data or log content.
- Pin the repo to `ghcr.io/anomalyco/opencode` (or configured repo) and accept
  only stable semver tags by strict regex; ignore `latest` under `patch`.
  Pull over HTTPS; optionally record the image digest in state and verify it
  after pull.
- Backups are root-only (`0700` dir, `0600` files) because they contain session
  content. The ntfy topic is a secret too. Do not print `OPENCODE_PASSWORD`
  or tokens in logs or notifications.
- Keep the old image and DB backup until at least the next successful update;
  don't run a broad `docker image prune` blindly.
- No Watchtower for stateful apps: it needs Docker socket access, has no app
  idle check, no backup/rollback, and cannot restrict itself to patch releases.

## Scheduling

- A oneshot systemd unit and timer per app; e.g. daily at 04:00 UTC with
  `RandomizedDelaySec` (the server is UTC). `cloudflared-update.timer` is a
  precedent for a daily update job, though it only restarts a self-updating
  binary.
- The timer only triggers a run. The engine's `flock` prevents overlap with a
  manual run; a manual `--to` run locks out the timer for the same app.
- Respect the hold file and a maintenance window; if the idle check says busy,
  skip until the next run and notify at most once a day.
- After a failed update/rollback, the hold suppresses automatic retries; the
  next patch release (or a human clearing the hold) resumes updates.
- Journald is the log; state file is the machine-readable status. Keep the
  last result visible with `image-updater <app> --status`.

## Test plan and acceptance

- `--check` reports current tag, policy target, and whether a minor/major is
  available; changes nothing.
- Invalid target/tag rejected before any write; wrong repo rejected.
- Pull failure leaves the old container serving and no backup deleted.
- Idle hook returning busy defers with no writes and at most one notification.
- Backup integrity check passes; restoring the backup to a scratch DB passes
  `PRAGMA integrity_check` and has the expected schema/data.
- Rehearsal update 2.2.5 → 2.2.7 succeeds: health, `/api/info` version, phone
  reconnect, no re-pair, measured downtime is seconds.
- Rehearsal update 2.2.7 → 2.6.7 succeeds; logs show no migration errors;
  sessions/credentials survive; old image/backups are retained.
- Controlled failure (forced verify failure or bad target in a test copy)
  triggers rollback, restores the old version and DB, and sets the hold.
- Crash/kill mid-update: next run completes or rolls back from persisted state;
  no silent half-update.
- Timer run on a healthy, current app makes no changes and sends no alert.
- Notifications contain old→new, backup path, result; no secrets. Logs contain
  no secrets.
- On a non-OpenCode compose app: only config + adapter scripts change; engine
  and timer are unchanged.

## Rollout for `/opt/oc-agent`

1. **Ownership fix** (before installing any root updater): root-own compose,
   tag env, config and root-run scripts; keep data/work/inbox uid 1000; move
   the updater source/adapters outside the matias-writable tree.
2. **Helper only, no timer.** Make compose use a root-only `IMAGE_TAG`; install
   the engine + OpenCode adapter; run `--check`.
3. **Rehearse:** backup → 2.2.7 → verify phone; backup → 2.6.7 → verify phone.
   Test restore on a copy. No timer yet.
4. **Timer, dry-run** for a week: check target resolution and notifications;
   no updates applied (or use `POLICY=pin` + `--check`).
5. **Enable `POLICY=patch`** on the 2.6.x line; minor/major notifications stay
   manual.
6. Apply the same engine/config/adapters to other pinned compose apps.

## Open questions

- Default policy: `patch` (recommended) vs `latest`; the OpenCode 2.6.x line
  should probably be patch-only after the manual jump.
- What exactly counts as "active" for OpenCode: `/api/session/active` only, or
  also background jobs (`/api/experimental/job`) and a grace period?
- Backup scope: DB only, or DB + `auth.json` + other `data/` files; retention
  and whether pre-update backups should also be pushed to the existing restic
  repository before the container is recreated.
- Schedule/timezone and randomized delay; 04:00 UTC daily vs a quieter weekly
  schedule. Keep in sync with the app's usage.
- Which compose apps get adapters first; how to handle apps with Postgres or
  multi-service stacks.
- How to represent the tag in compose for each app (env var preferred over
  rewriting `image:` lines).
- Where verification and status surfaces live (standalone `image-updater
  --status`, and/or a line in `server-doctor`'s status block).
- Hold clearing: automatic when a newer patch arrives, or always manual after
  a failed update?

  ## Implementation notes (v1)

  Files: `scripts/image-updater.sh` (installed as `/usr/local/sbin/image-updater`),
  `scripts/install-updater.sh`, `systemd/image-updater@.{service,timer}`,
  `updater/oc-agent.env` (config template), `updater/oc-agent/{idle,backup,restore,verify}`
  (adapters), `scripts/image-updater-selftest.sh` (93 assertions, fake registry +
  fake docker + fake hooks).

  Config keys beyond the table above: `TAG_FILE` (root-only compose env file
  holding `TAG_VARIABLE`, passed to compose as `--env-file`), `APP_ENV_FILE`
  (root-only app env the hooks read for credentials), `DATA_DIR`/`DATA_UID`
  (generic fallback backup/restore), `VERIFY_RETRIES`/`VERIFY_DELAY` (health
  retry), `BACKUP_DIR`. All are allowlisted; the parser never executes anything.

  **`TAG_FILE` must be the compose project's own `.env`** (`/opt/oc-agent/.env`
  for oc-agent), not a separate file: `--env-file` *replaces* compose's default
  `.env` lookup, so a separate tag file drops `OPENCODE_PASSWORD` and compose
  fails to interpolate. Keep `IMAGE_REPO`, `IMAGE_TAG` and the app's own
  variables together in that one root-only file (0600). The template and the
  bring-up notes were corrected after this showed up on the box.

  Decisions on the open questions:

  - **Default policy is `pin`.** The installed timer therefore runs `--check`
    semantics: it resolves nothing to apply, makes no changes, and sends no alert.
    Switch to `patch` after the 2.2.x -> 2.6.x rehearsal (rollout step 5).
  - **Idle definition** lives in the `idle` adapter and is deliberately
    conservative: it queries `OC_ACTIVE_PATH` (default `/api/session/active`) and
    `OC_JOBS_PATH` (default `/api/experimental/job`) with Basic auth from
    `OPENCODE_PASSWORD` in `APP_ENV_FILE`. Only a clearly empty answer counts as
    idle: `[]`, `{}`, `null`, `{"data":{}}` / `{"data":[]}` / `{"data":null}`,
    or `"count":0`. An absent job endpoint (404/empty) counts as idle because
    the response is empty. Any error, 401, unexpected shape or missing password
    returns busy, so the update defers instead of interrupting work.
    Verified on the box 2026-12-27: `/api/session/active` returns `{"data":{}}`
    while idle, `/api/experimental/job` is absent, and `/api/info` returns
    `{"version":"2.2.5",...}` — the `verify` hook matches that version.
  - **Backup scope**: SQLite online backup (`.backup` + `PRAGMA integrity_check`)
    plus any `auth.json`/`config.json` found under the data dir (relative layout
    kept). `restore` deletes stale `-wal`/`-shm`, restores both, chowns to
    `DATA_UID` and re-checks integrity. Pre-update snapshots are kept local under
    `/var/backups/image-updater/<app>/` (root 0700) and are **not** pushed to
    restic in v1.
  - **Schedule**: `OnCalendar=*-*-* 04:00:00` with `RandomizedDelaySec=30m`,
    `Persistent=true`, in the server's UTC. Per-app override via a timer drop-in.
  - **Hold semantics**: the manual hold file blocks automatic runs (and is
    bypassed by an explicit `--to`); the automatic hold after a failed rollback
    stores `HOLD_TAG` + `HOLD_UNTIL=now+HOLD_AFTER`, blocks only that tag while the
    window runs, is cleared when a newer tag appears, and expires on its own.
    `image-updater <app> --hold on|off` toggles the manual hold.
  - **Tracking releases**: under `POLICY=patch`, every run with nothing to
    apply checks for a newer minor/major and notifies **once per newly seen tag**
    (stored as `NEWER_TAG`, shown by `--status` as `newer_tag=`); it is never
    applied. `--check` reports the same value on demand, in any policy. That is
    the automatic signal; upstream release notes (the repo behind the image)
    remain the manual source before a `--to` jump.
  - **Status surface**: `image-updater <app> --status` prints state as `key=value`
    lines; not wired into `server-doctor`'s status block yet.

  Implementation details worth knowing:

  - **Verify** = container healthy (or running without a healthcheck) + running
    image reference ends with `:<expected>` + `VERIFY_HOOK` exit 0. The OpenCode
    `verify` hook additionally checks `GET /api/info` contains the expected
    version **when** `OPENCODE_PASSWORD` is available; without it, the health +
    image-tag check is the only gate (documented limitation).
  - **`policy=latest`** cannot compare tags, so it pulls `IMAGE_REPO:latest`
    first and only proceeds if the local image ID changed (or the tag file is not
    `latest`). Pull failures are a no-op.
  - **Pull failure** after a successful backup leaves the tag and container
    untouched, records `RESULT=pull failed` and keeps the backup; no alert.
  - **Crash recovery**: on start, phases `BACKED_UP`/`PULLED`/`SWITCHED` are
    resolved from persisted state: if the target already verifies the update is
    marked `DONE`, otherwise it rolls back. A rollback failure records `FAILED`
    and stops retrying until a human acts.
  - **Lock**: `flock` on `/run/image-updater/<app>.lock`; a contended run logs
    and exits 0. The CLI exits 1 for failed/rolled-back updates so the systemd
    unit shows failed; 2 is a config error.
  - **Output**: every step logs one line to stderr — resolved
    policy/current/target, idle result, backup path, pull, tag switch, recreate,
    verify, each rollback step, prune, and the final result. Tags, paths and
    actions only; never secrets.
  - **Adapter paths are validated**: executable, and root-owned when the engine
    runs as root. `compose` is always called with `--project-directory`, `-f` and
    `--env-file TAG_FILE`; `timeout(1)` is only applied to external binaries,
    never to shell functions (compose's own `--wait-timeout` + the unit's
    `TimeoutStartSec=900` bound the run).
  - **Still to verify on the box**: that `compose.yaml` uses
    `${IMAGE_REPO}:${IMAGE_TAG}` (and resolves with `--env-file .env`), and
    rollout step 1 (root-owning `/opt/oc-agent` compose and `.env` before
    enabling any updater action). The installer deliberately does not touch
    `/opt/oc-agent`.
