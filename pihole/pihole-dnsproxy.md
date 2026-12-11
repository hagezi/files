# pihole-dnsproxy

Installs [AdGuard dnsproxy](https://github.com/AdguardTeam/dnsproxy) as a local,
encrypted upstream for Pi-hole and keeps it up to date.

Pi-hole talks plain DNS to dnsproxy on `127.0.0.1#5053`, and dnsproxy sends the
queries on via DNS-over-HTTPS over HTTP/3 (or DoT, DoQ, DNSCrypt, whatever you put
in the config). So your ISP only sees encrypted traffic to Cloudflare and Google.

## What it does

- Downloads the official release binary straight from GitHub, picks the right
  one for your CPU (`arm64`, `arm7`, `amd64`, ...)
- Checks the SHA-256 against the digest GitHub publishes for that release
  asset. If it doesn't match, nothing gets installed.
- Runs dnsproxy as a hardened systemd service with a throwaway user
  (`DynamicUser`), read-only system, no home access
- Writes a ready-to-use config for Pi-hole, once. Updates never touch it.
- Updates swap the binary atomically, restart the service and run a real DNS
  query. If the new version doesn't start or doesn't answer, the old binary
  goes back in place automatically.
- Optional: a systemd timer that checks for updates once a week

> The Debian/Ubuntu package called `dnsproxy` is a different, much older
> program. Don't `apt install dnsproxy`, use this script.

## Requirements

- Linux with systemd (Raspberry Pi OS, Debian, Ubuntu, ...)
- bash 4+, `curl`, `tar`, `sha256sum`, `flock` (all there by default)
- root
- Optional: `dig` for the DNS test (`sudo apt install dnsutils`). Without it
  the test is skipped and only the service state is checked.

## Installation

```bash
sudo curl -fsSL https://raw.githubusercontent.com/hagezi/files/refs/heads/main/pihole/pihole-dnsproxy.sh \
  -o /usr/local/bin/pihole-dnsproxy && sudo chmod 755 /usr/local/bin/pihole-dnsproxy
```

Install the script to `/usr/local/bin` before you turn on automatic updates,
because the timer calls the script from where it is.

Then, in one go: install dnsproxy, turn on weekly updates and make it the
Pi-hole upstream:

```bash
sudo pihole-dnsproxy install --auto --pihole
```

Or step by step:

```bash
sudo pihole-dnsproxy install        # install, start, test
sudo pihole-dnsproxy pihole         # make it the only Pi-hole upstream
sudo pihole-dnsproxy auto-update on # weekly updates
```

`pihole` only switches if dnsproxy is running and answers, and it prints your
old upstreams first, so you can switch back. You can also
do it by hand: Pi-hole web interface, Settings > DNS, untick all upstreams and
add `127.0.0.1#5053` as custom upstream.

## Commands

| Command | What it does |
|---|---|
| `install` | Download, verify, write config (if none yet) and service, start, test |
| `update` | Update if there is a newer release, roll back if it fails |
| `check` | Only check. Exit 0 = up to date, 2 = update available |
| `status` | Installed and latest version, service, timer, Pi-hole, DNS test |
| `auto-update on\|off` | Weekly automatic update via systemd timer (Monday, 05:00 to 05:30) |
| `pihole` | Set dnsproxy as the only Pi-hole upstream |
| `uninstall` | Remove binary, service and timer. Config stays, `--purge` removes it. |

## Options

| Option | Meaning |
|---|---|
| `-l ADDR` | Listen address for a new config. Default: `127.0.0.1` |
| `-p PORT` | Listen port for a new config. Default: `5053` |
| `-r TAG` | Use this release instead of the latest, e.g. `v0.85.0` (also to go back) |
| `-a ARCH` | `amd64`, `386`, `arm64`, `arm7`, `arm6`, `arm5`. Default: detected |
| `--auto` | With `install`: turn on automatic updates too |
| `--pihole` | With `install`: run `pihole` too |
| `-f` | `install`: reinstall and rewrite the service. `update`: reinstall the same version. `uninstall`: even if Pi-hole still uses dnsproxy. |
| `--no-verify` | Install even if GitHub publishes no checksum |
| `--purge` | With `uninstall`: also remove `/etc/dnsproxy` |
| `-t DOMAIN` | Domain for the DNS test. Default: `example.com` |
| `-q` | Quiet: only changes, warnings and errors |
| `-h` / `-V` | Help / version |

## Examples

```bash
sudo pihole-dnsproxy status
sudo pihole-dnsproxy update
sudo pihole-dnsproxy update -r v0.85.0       # go back to an older release
sudo pihole-dnsproxy install -p 5054         # other port, if 5053 is taken
journalctl -u dnsproxy -u dnsproxy-update --since today
```

If you'd rather update by hand, let cron tell you once a week when there is
something new:

```
0 8 * * 1 /usr/local/bin/pihole-dnsproxy check -q
```

cron mails the output, and with `-q` there is only output when an update is
available.

## The config

`/etc/dnsproxy/config.yaml`, written once on the first install:

- Listens on `127.0.0.1:5053`, only reachable from the Pi itself
- Upstreams: Cloudflare and Google via DNS-over-HTTPS over HTTP/3 (`h3://`).
  `h3://` means HTTP/3 only, no fallback to HTTP/2, so UDP 443 has to get
  through. If it doesn't, switch to `https://`.
- `parallel` mode: both get every query, the first answer wins
- Bootstrap: `8.8.8.8` and `1.1.1.1`, only to look up the DoH host names
- Fallback: Quad9 unfiltered via normal DoH, only if both upstreams fail.
  It runs over HTTP/2, so it still works if HTTP/3 is blocked.
- Cache: 16 MB, TTLs as sent by the upstream (`cache-min-ttl` and
  `cache-max-ttl` are 0), no optimistic cache
- Rate limit off. All queries come from Pi-hole on one address, so a rate
  limit would only slow Pi-hole down.

Change whatever you like, then `sudo systemctl restart dnsproxy`. Updates
never overwrite the file. Every option: `dnsproxy --help`.

dnsproxy does not validate DNSSEC, it only passes the DNSSEC data on.
Cloudflare and Google validate on their side, and you can also turn on
validation in Pi-hole.

## How updates work

1. Ask the GitHub API for the latest release (or the one from `-r`)
2. Nothing to do if the installed version is the same or newer
3. Download the archive for your architecture, check the SHA-256
4. Run the new binary once with `--version`, catches a wrong architecture
5. Keep the current binary as `/usr/local/bin/dnsproxy.old`, swap in the new one
6. Restart the service, run a DNS query
7. Didn't start or doesn't answer? Put `dnsproxy.old` back, restart, exit 1

A lock makes sure the timer and a manual update never run at the same time.
The timer runs every Monday between 05:00 and 05:30 (random start in that
window) and catches up if the Pi was off at that time. An update restarts
dnsproxy, which takes a second or two.

Want another time? `sudo systemctl edit dnsproxy-update.timer` and add:

```ini
[Timer]
OnCalendar=
OnCalendar=Sun *-*-* 06:00
```

## Files

| Path | What |
|---|---|
| `/usr/local/bin/dnsproxy` | the binary |
| `/usr/local/bin/dnsproxy.old` | the previous binary, for rollback |
| `/etc/dnsproxy/config.yaml` | the config |
| `/etc/systemd/system/dnsproxy.service` | the service |
| `/etc/systemd/system/dnsproxy-update.timer` and `.service` | the auto update |

## Good to know

- The GitHub API allows 60 requests per hour without a token. That's way more
  than this needs, but if you run into it, pass a token:
  `sudo GITHUB_TOKEN=... pihole-dnsproxy update`
- `pihole` changes the Pi-hole v6 setting `dns.upstreams`. `uninstall`
  refuses to run while Pi-hole still points at dnsproxy, so you don't end up
  without DNS.
- Port `5053` is taken? Use `-p` on the first install, or edit the config.

> Config keys are not checked: a typo like `cache-ttl-min` (instead of
> `cache-min-ttl`) is silently ignored. If a setting seems to do nothing,
> check the spelling against `dnsproxy --help`.

## Exit status

| Code | Meaning |
|---|---|
| 0 | success, or already up to date |
| 1 | error. Nothing changed, or the previous version was restored. |
| 2 | `check`: update available |

## License

GPL-3.0-or-later. dnsproxy itself is Apache-2.0, by AdGuard.
