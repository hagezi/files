# Pi-hole scripts

Shell scripts for Pi-hole v6, in two groups:

- [Database scripts](#database-scripts): analyze the query database
  (`pihole-FTL.db`), e.g. failed replies, block rates and upstream reply times
- [Encrypted upstream with dnsproxy](#encrypted-upstream-with-dnsproxy): install
  AdGuard dnsproxy as a local DoH3 upstream and keep it up to date

## Installation

Download and install all scripts to `/usr/local/bin`:

```bash
URL=https://raw.githubusercontent.com/hagezi/files/refs/heads/main/pihole
for s in pihole-replycheck pihole-blockrate pihole-domainexport pihole-upstreamtime pihole-dnsproxy; do
  sudo curl -fsSL "$URL/$s.sh" -o "/usr/local/bin/$s" && sudo chmod 755 "/usr/local/bin/$s"
done
```

Or a single script, e.g. with `wget`:

```bash
sudo wget -qO /usr/local/bin/pihole-replycheck \
  https://raw.githubusercontent.com/hagezi/files/refs/heads/main/pihole/pihole-replycheck.sh
sudo chmod 755 /usr/local/bin/pihole-replycheck
```

To update, run the same commands again. Check the installed version with `-V`.

Every script has a full help with all options and examples: `-h`.

## Database scripts

Small scripts that read the Pi-hole query database. They open it read-only, so
they are safe to run on a live system.

| Script | Purpose | Documentation |
|---|---|---|
| `pihole-replycheck.sh` | Find failed replies: SERVFAIL, real "no reply" failures, REFUSED, NXDOMAIN, ... | [pihole-replycheck.md](pihole-replycheck.md) |
| `pihole-blockrate.sh` | Block rate per client, with a total over all clients | [pihole-blockrate.md](pihole-blockrate.md) |
| `pihole-domainexport.sh` | Export blocked and/or passed domains to text files | [pihole-domainexport.md](pihole-domainexport.md) |
| `pihole-upstreamtime.sh` | DNS performance: cache hit rate, errors, client latency, reply times per upstream | [pihole-upstreamtime.md](pihole-upstreamtime.md) |

Requirements:

- Pi-hole v6 (uses the `sqlite3` built into `pihole-FTL`, no extra package needed)
- bash 4+, GNU date
- Read access to the database, so usually run with `sudo`

The reply check, block rate and upstream times can also write CSV or JSON
(`-F csv`, `-F json`), e.g. for spreadsheets, Grafana or Home Assistant.

### pihole-replycheck

Shows queries with a given reply type, as a summary per day and domain or as single events.
`NOREPLY` filters out queries that dnsmasq merged into another in-flight query, so only
real failures remain (unlike "No reply received" in the query log).

```bash
sudo pihole-replycheck                          # today, SERVFAIL + NOREPLY
sudo pihole-replycheck -d 7 -n -m 3             # last 7 days, client names, max. 3 clients/upstreams per row
sudo pihole-replycheck --from 03:00 --to 03:45 -v
sudo pihole-replycheck -t REFUSED -x dnscheck.tools
sudo pihole-replycheck -H 1 -t SERVFAIL --fail-on-results   # exit 2 if found, for cron/monitoring
```

Full documentation: [pihole-replycheck.md](pihole-replycheck.md)

### pihole-blockrate

Total, blocked and passed queries plus block rate per client.

```bash
sudo pihole-blockrate                           # all data, sorted by name
sudo pihole-blockrate -s rate                   # highest block rate first
sudo pihole-blockrate -d 7 -s blocked -l 10     # top 10 by blocked queries
```

Full documentation: [pihole-blockrate.md](pihole-blockrate.md)

### pihole-domainexport

Exports domains into one file per category, merged into existing files by default
(sorted, unique, written atomically).

| Category | File |
|---|---|
| `gravity` | `blocked.gravity.txt` |
| `denylist` | `blocked.blacklist.txt` |
| `upstream` | `blocked.upstream.txt` |
| `passed` | `passed.txt` (by default only domains answered without error) |

Shortcuts: `blocked` (default) and `all`.

```bash
sudo pihole-domainexport -o ./data                       # all blocked domains
sudo pihole-domainexport -o ./data -k all                # blocked + passed
sudo pihole-domainexport -o ./data -k passed -r ERROR    # passed domains with errors
```

Hourly cron job, one hour of overlap so a failed run loses nothing:

```
5 * * * * /usr/local/bin/pihole-domainexport -o /path/to/data -s -H 2
```

> Privacy: `passed.txt` is in effect the browsing history of all clients.
> Review it before publishing it anywhere, e.g. in a public repository.

Full documentation: [pihole-domainexport.md](pihole-domainexport.md)

### pihole-upstreamtime

DNS performance indicators, for the whole time range or per day or hour:

- Overview: cache hit rate, stale answers, retries, error rate and the
  latency the clients actually experience (incl. cache and blocked queries)
- Upstreams: share, reply time in ms (avg, median, P95, max) and error rate
- Histogram (`-b`): reply times in ranges from < 10 ms to >= 500 ms
- Slowest domains (`-t N`): top N by median reply time

Unanswered queries that dnsmasq merged into another answered query are not
counted as errors.

```bash
sudo pihole-upstreamtime                        # today: overview + upstreams
sudo pihole-upstreamtime -d 7 -g day            # last 7 days, per day
sudo pihole-upstreamtime -H 24 -g hour -b       # last 24 full hours, with histogram
sudo pihole-upstreamtime -d 7 -t 20 -m 10       # 20 slowest domains, min. 10 queries
```

Full documentation: [pihole-upstreamtime.md](pihole-upstreamtime.md)

### Common options

| Option | Meaning |
|---|---|
| `-d N` / `--from`, `--to` | Time range: last N days or a custom window |
| `-H N` | Last N full hours |
| `-c CLIENT` | Only this client (IP or name), repeatable |
| `-x DOMAIN` | Exclude a domain incl. subdomains, repeatable |
| `-q TYPE` | Query types (export, block rate, upstream times) |
| `-F FORMAT` | Output as `box` (table), `csv` or `json` (reply check, block rate, upstream times) |
| `-f FILE` | Other database, e.g. a copy |
| `-h` / `-V` | Help / version |

## Encrypted upstream with dnsproxy

`pihole-dnsproxy.sh` installs [AdGuard dnsproxy](https://github.com/AdguardTeam/dnsproxy)
from the official GitHub release (SHA-256 checked) and runs it as a hardened systemd
service on `127.0.0.1#5053`. Pi-hole sends its queries there as plain DNS, and dnsproxy
passes them on encrypted.

The config it writes for Pi-hole: Cloudflare and Google via DNS-over-HTTPS over HTTP/3
in parallel, Quad9 unfiltered as fallback, 16 MB cache, no rate limit. Updates roll back
on their own if the new version doesn't start or doesn't answer.

Requirements:

- Linux with systemd, bash 4+, `curl`, root
- Optional: `dig` for the DNS test (`sudo apt install dnsutils`)

```bash
sudo pihole-dnsproxy install --auto --pihole    # install, weekly updates, set as Pi-hole upstream
sudo pihole-dnsproxy status                     # versions, service, timer, DNS test
sudo pihole-dnsproxy update                     # update by hand
sudo pihole-dnsproxy check                      # exit 2 if an update is available
```

Full documentation: [pihole-dnsproxy.md](pihole-dnsproxy.md)

## License

GPL-3.0-or-later.
