# Changelog

Notable changes to consus-local-log. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
follows [semantic versioning](https://semver.org/spec/v2.0.0.html) once it
reaches 1.0.0.

The log schema is the public interface most consumers depend on. Any change to
a field's name, type, or meaning will appear here first.

## [Unreleased]

No change to the proxy or the log schema.

### Added

- `deploy/azure/deploy.sh`: builds the Azure Government guide's deployment
  in a resource group and virtual network you already have. It asks for the
  choices that matter (one or two VMs, Application Gateway or load balancer),
  shows the plan with a rough monthly cost, and creates nothing until you
  confirm. Safe to run again after an interruption. Run in Azure Government
  with two VMs and the Application Gateway, and with one VM, the load
  balancer and Log Analytics.

### Fixed

- The Azure Government guide's log-agent step. The current Azure CLI makes
  `az vm extension set` ask for an API version Azure Government does not
  support, and it fails. The guide, `deploy.sh` and the verify script now
  install the agent with `az rest` and a pinned API version.
- The nightly Azure archive could lose a day. It copied only `*.jsonl`, so a
  day compressed while the archive was failing (about three nights in a row)
  was never copied, and later runs still reported success. It now copies
  `*.jsonl.gz` too, and catches up by itself. The archive holds most days in
  both forms. To get this on an existing VM, run the new first-boot file on
  it, as in the guide's "Upgrading".
- The Azure Government guide's last step said it made the proxy mandatory but
  limited only the proxies. It now says to block `api.consus.io` from
  everywhere else, and how to check.

## [1.0.1] - 2026-12-29

No change to the proxy or the log schema. Everything here is under `deploy/`,
and comes from building the Azure Government guide for real and fixing what
broke.

### Added

- `deploy/install.sh`: the whole install for any systemd Linux host in one
  readable script — verified download, service user, optional dedicated log
  disk, hardened unit, start, health check. Safe to re-run, which is also the
  upgrade path (settings from the last run are kept), and usable as
  cloud-init first-boot data so a VM installs itself.
- `deploy/verify/`: a script that builds the Azure Government guide's
  deployment in a throwaway resource group, tests it, and deletes it, plus the
  client-side checks it uses, which run against any deployment.
- `deploy/azure/`: the Log Analytics table, the data collection rule, and the
  nightly-archive step the Azure guide refers to.
- A second, simpler front door in the Azure Government guide: an internal
  load balancer in place of the Application Gateway. Much faster to build and
  nothing to tune, at the stated cost of HTTPS between tools and the proxy.
  `deploy/verify/azure-government.sh` builds and tests either with
  `FRONT_DOOR`.
- The Azure Government guide now says how to reach the gateway from outside
  the network for a test, from one source address only, what that costs
  while it is open, and how to undo it.
- `deploy/install.sh` schedules cleanup of old log files, so the log disk no
  longer fills up: a nightly cron job compresses closed days and deletes them
  after 90 days. `LOCALLOG_RETAIN_DAYS` changes the number of days, or with
  `off` keeps everything (still compressed).
- `deploy/README.md`: "What a load balancer gets wrong" — the four defaults
  that make a working proxy look broken — and guidance on running two
  instances.
- The nightly archive reports its result and installs azcopy verified.
  Each run logs `archive ok` or `archive FAILED`, with azcopy's own status,
  to syslog under the tag `consus-local-log-archive`, so it reaches the
  workspace through the existing collection rule; `deploy/alerts.md` gives
  the queries for a failed run and for no successful run in 26 hours. azcopy
  now comes from Microsoft's signed apt repository at a pinned version, with
  the signing key checked against a recorded hash, in place of an unchecked
  "latest" download.
- The Azure Government guide's "lock the exits" step is now a tested
  Azure Firewall build with an exact allow-list: every address the VMs
  needed, each with its reason, split into always and install-and-upgrade
  only, found by building it and reading what the firewall refused.
  `deploy/verify/azure-government.sh` builds it with `FIREWALL=1` and runs
  every check through it.
- `deploy/verify/azure-government.sh test` now also runs the nightly archive
  job and a deliberately failing copy of it, checks both results reach the
  workspace and that the two archive alerts from `deploy/alerts.md` find
  them, checks the 90-day cleanup, and re-runs the install with a custom
  port and retention and then with only a version.

### Fixed

- The Azure Government guide, which could not be followed as written. Among
  the corrections: the first command failed outright; a default Application
  Gateway returned 504 for any generation slower than its 20–30 s timeout,
  delivered streamed responses all at once, and put its listener on a public
  address; the default health probe was forwarded upstream and logged; the
  log-shipping step named the wrong source type; and both alert queries were
  invalid KQL. The guide now uses two self-installing VMs rather than a
  scale set of one, whose replacement instance would have started with an
  empty log disk.
- Archive commands now write each host's files under its own path. Every
  instance uses the same daily file names, so two hosts sharing a path
  overwrote each other.
- The systemd unit's comments are plain ASCII, so the file survives cloud
  CLIs that reject anything else in first-boot data.
- The Azure Government guide no longer suggests Azure Bastion: its own
  network rule refuses SSH from inside the network, and Bastion was never
  tested. Host access is `az vm run-command`. It also no longer calls
  `api.consus.io` the only egress; it lists everything the VMs reach.

## [1.0.0] - 2026-08-19

### Added

- `consus_key_id` log field: the gateway's `x-consus-key-id` response header,
  joining each line to its owner on the Consus portal's API Keys page. Empty
  only when the gateway never answered; those lines still carry `key_sha256`.
- `consus_key_label` log field: the gateway's `x-consus-key-label` response
  header — the key's cosmetic, owner-chosen label. Display only: it is
  user-controlled text, so attribution stays on `consus_key_id`.
- `dropped` log field: entries lost since the previous line was written,
  whether from a full queue or a write failure. The log now carries durable
  evidence of its own gaps; `/healthz`'s `log_misses` counter resets on
  restart, this does not.
- `deploy/`: reference deployment assets — a hardened systemd unit, a Fluent
  Bit shipper configuration, a logrotate file, and the alert definitions
  (starting with the one that fires when logging itself stops).
- Per-cloud deployment guides: single-file, self-contained HTML one-pagers
  for AWS GovCloud, Azure Government, and Google Cloud, following the same
  ten steps on each platform.
- Reproducible releases: pushed tags build byte-for-byte rebuildable binaries
  for five platforms with published SHA256 checksums, gated on the race
  suite. The README documents how customers verify or reproduce a release.
- A contributions policy: the source is public for audit and reproduction;
  pull requests are not accepted and close automatically with an explanation.
- The proxy itself: forwards any path to `LOCALLOG_UPSTREAM` with headers
  copied verbatim, relays responses with a flush after every chunk so SSE
  streams in real time, and appends one JSON line per request to
  `LOCALLOG_DIR/YYYY-MM-DD.jsonl`.
- `/healthz`, reporting cached upstream reachability, dropped log entries, and
  uptime.
- Configuration through `LOCALLOG_LISTEN`, `LOCALLOG_UPSTREAM`, `LOCALLOG_DIR`,
  and `LOCALLOG_MAX_CAPTURE`.
- Graceful shutdown on SIGINT/SIGTERM: in-flight streams finish, buffered log
  entries are flushed, and a second signal terminates immediately.
- A startup check that reports an unwritable log directory rather than
  proxying silently without logging.
- Captures that are not valid UTF-8, such as gzip-encoded response bodies, are
  base64-encoded behind a `base64:` prefix so they stay recoverable.
- Two-stage `Dockerfile` producing a `FROM scratch` image that runs as UID
  65532 and logs with no host setup.
- Tests in four files: unit, the nine acceptance criteria from the spec,
  regressions, and end-to-end runs of the real binary. CI runs them on Linux
  and Windows under the race detector, and checks that the built image logs.

### Changed

- `key_sha256` (log schema) now fingerprints whichever credential header the
  client sent: the `Authorization` value when present, otherwise `x-api-key`.
  Previously only `Authorization` was hashed, which left the field empty for
  Anthropic-style clients. When both headers are present, `Authorization` is
  the one fingerprinted; `consus_key_id` remains the authoritative
  attribution.

### Notes

- `truncated` means the logged capture is smaller than what crossed the wire,
  whether because the capture cap was reached or because the upstream answered
  without reading the whole request body.
- Entries are filed under the UTC day the request *started*, so a stream that
  runs past midnight stays with the day it began.
