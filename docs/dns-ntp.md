# DNS and time hygiene

Status: proposed (2026-12-27) — maintenance, not an outage.
Related: `docs/server.md`, `docs/doctor.md`, `systemd/chrony-wait-online.conf`.

DNS and time are the quiet dependencies behind everything else: `cloudflared`,
the OpenCode app path, TLS, logs, backup timestamps, and the doctor's state.
The Dec 27 network incident touched both.

## What we saw

- `systemd-resolved` repeatedly logged `Using degraded feature set UDP instead
  of TCP for DNS server 2a02:8434:b5d2:2201::1` (and the reverse), plus
  `Temporary failure resolving` for apt/ESM; `cloudflared` logged DNS timeouts
  and could not reach any edge (IPv4 or IPv6) until the reboot.
- `chrony` logged `Could not connect to [2620:...]:4460 ... No route to host`
  for IPv6 NTP servers on the previous boot.
- After the reboot, Docker reported `oc-sandbox`/`traefik` as `Up 3 months`
  while `uptime` was minutes; journal boot entries started at Sep 16. That is
  a pre-NTP clock artifact, not a real uptime.
- A reboot restored normal resolution and NTP.

The goal is not a new resolver stack: make DNS resilient to one bad resolver
and make the clock trustworthy on boot, without breaking local names or IPv6.

## Current state (verify before changing)

| Item | Value on 2026-12-27 |
|---|---|
| Link | `wlp2s0b1` Wi-Fi 192.168.1.96/24, gateway 192.168.1.1; `enp1s0f0` down (wired is a later plan) |
| Network stack | netplan (`00-installer-config.yaml`) + `netplan-wpa-wlp2s0b1` + `wpa_supplicant` + `systemd-networkd` + `systemd-resolved` |
| Resolvers | 192.168.1.1 and `2a02:8434:b5d2:2201::1`; `resolvectl` currently selects the **IPv6 router DNS as current** |
| IPv6 | Works at this check (`ping -6 2606:4700:4700::1111` replies, `curl -6` returns 301) — do not disable it blindly |
| Time | `chrony` active; synced, stratum 3, ~0.4 ms offset; current best source is Canonical NTP over IPv4 NTS; system clock synchronized |
| Boot-time NTP | `systemd/chrony-wait-online.conf` exists in the repo so chronyd starts after `network-online.target` (NTS-KE needs TCP 4460 once Wi-Fi is up) — confirm it is installed |

The Wi-Fi netplan file contains the PSK: root-only, not tracked in git, and
part of the encrypted backup set.

## DNS plan

Goal: an explicit, predictable resolver list that does not depend on a single
router-provided resolver, especially the IPv6 one.

1. **Decide whether local LAN names matter.** If yes, keep the router resolver
   for local domains and use explicit public resolvers for everything else;
   if not, use public resolvers for all queries and keep the router only as a
   fallback.
2. **Make resolvers explicit on the Wi-Fi link** in netplan:
   - stop DHCP from overwriting DNS (`dhcp4-overrides: use-dns: false`);
   - set `nameservers.addresses` to a short list, e.g. `1.1.1.1`, `9.9.9.9`,
     and optionally `192.168.1.1` last;
   - stop router-advertised IPv6 DNS from becoming the preferred server
     (IPv6 itself can stay). Prefer explicit IPv4 DNS because the current
     failures are on the router's IPv6 resolver.
   - `systemd-resolved` `FallbackDNS=` only applies when no per-link DNS is
     configured; it is not a fix for a flaky primary.
3. **Apply safely.** The netplan file contains the Wi-Fi PSK. Back it up
   root-only before editing. Use `netplan try` (auto-rolls back if not
   confirmed) from a session with console or a second access path; do not cut
   the Wi-Fi link you are connected through.
4. **Verify:**
   - `resolvectl status` shows the intended servers; the current server is not
     the IPv6 router DNS (unless intentionally last);
   - `resolvectl query cloudflare.com` and `region1.v2.argotunnel.com` resolve;
   - in a maintenance window, block the router DNS temporarily and confirm
     resolution still works without a multi-second stall;
   - `resolvectl monitor` shows no `degraded` messages during normal use;
   - `cloudflared` reconnects and the tunnel returns 200/302.
5. **Rollback:** restore the netplan backup, `netplan apply`, flush caches.
   Keep the old file in the encrypted backup set as well as on the box.

Avoid: hard-coding resolvers in several places; running an unneeded local
recursive resolver; changing DNS and Wi-Fi on the same attempt.

## Time plan

Goal: the clock is correct as early as possible, sources are clean, and early
boot artifacts are understood.

1. **Keep what works:** `chrony` + NTS is synced and accurate today. Keep
   `systemd/chrony-wait-online.conf` installed (it exists because this box uses
   `systemd-networkd`, not NetworkManager; without it NTS-KE at boot can fail
   while Wi-Fi is still associating).
2. **Clean up IPv6 NTP noise if it persists:** the previous boot could not
   reach IPv6 NTP servers over NTS (`No route to host`), while IPv6 works now.
   Watch `chronyc sources -v` and the journal for a day. If IPv6 NTP keeps
   failing while IPv4 is solid, select IPv4-only NTP sources (or constrain
   chrony to IPv4) instead of disabling IPv6 for everything.
3. **Fix a stale RTC fast:** confirm `makestep` is allowed for the first few
   updates so a badly-off RTC is stepped, not slowly slewed. Check whether the
   RTC holds time across a normal reboot; if not, it is a coin-cell/CMOS
   question, not a service outage. If boot-time timestamps matter, consider
   ordering dependent services after time sync, but avoid slowing boot for it.
4. **Verify after a reboot:** `timedatectl` says `System clock synchronized:
   yes`; `chronyc tracking` shows small offset and normal stratum;
   `chronyc sources -v` has only healthy sources; container "Up" times and
   journal timestamps are sane.
5. **Rollback:** restore the chrony drop-in/config and restart chrony; it will
   resync.

## Maintenance window checklist

- [ ] Read-only audit: `resolvectl status`, `chronyc tracking`,
      `chronyc sources -v`, journal warnings, `ping -6` / `curl -6` to confirm
      IPv6 status.
- [ ] Back up the netplan file (root-only; encrypted) and `/etc/chrony`.
- [ ] Decide: local names needed? public resolvers to use? IPv6 DNS/NTP kept?
- [ ] Edit netplan; `netplan generate`; apply with `netplan try`; confirm only
      after DNS and the tunnel are checked.
- [ ] Install/confirm `chrony-wait-online.conf`; confirm `makestep`; adjust NTP
      sources if IPv6 errors persist.
- [ ] Reboot in the window; verify time, DNS, tunnel, and the doctor's DNS/clock
      layers.
- [ ] Update this doc with the chosen list and the date.

## Acceptance

- DNS resolves when the router's DNS is unreachable; normal queries are fast;
  `resolvectl status` shows the intended resolvers; no degraded-resolver noise.
- Time is synced shortly after boot; `chronyc` clean; no "Up 3 months"
  container artifacts or misdated logs.
- Cloudflare Tunnel reconnects after the change, and the OpenCode app reaches
  the server.
- Local names (if needed) and IPv6 still work.
- Every change is reversible from the saved backups; Wi-Fi access is not lost.

## Open questions

- Do we need LAN name resolution through the router? Decides public-only vs
  split DNS.
- Is IPv6 actually stable over days, or was Dec 27 an intermittent IPv6 path?
  Test before deciding IPv4-only DNS/NTP.
- Preferred public resolvers (Cloudflare/Quad9/other) and any privacy
  preference; DoH not required.
- Is the RTC/CMOS cell healthy? The post-reboot pre-NTP artifact remains to be
  explained.
- Netplan has the Wi-Fi PSK, so it stays out of git; chrony drop-ins can live in
  `systemd/`. Confirm `chrony-wait-online.conf` is installed on the host.
- Should `server-status` show resolver and clock sync state, or is layer
  pass/fail enough?
