# Deployment reference

Deploying on a government cloud? Start with the one-page guide for your
platform — each is a single self-contained HTML file, printable, with every
command inline:

- [`aws-govcloud.html`](aws-govcloud.html)
- [`azure-government.html`](azure-government.html)
- [`gcp.html`](gcp.html)

The Azure Government guide has been executed end to end, as written, in
Azure Government, and [`verify/azure-government.sh`](verify/) rebuilds and
re-tests it on demand. The AWS and Google Cloud guides describe the same
architecture but have not yet been through that process; expect to adapt them,
and read "What a load balancer gets wrong" below before you do.

Before a release ships, the files in this directory are exercised on a real
Linux host — see [`local-vm-verification.md`](local-vm-verification.md). That
is a maintainer procedure; skip it if you are here to deploy.

Everything here is example configuration for running Local Log as a
company-wide service. The binary itself needs none of it — these files exist
so that a production deployment is a half-day of copying and reviewing, not a
design exercise. Adapt freely; nothing in this directory is executed or
required by the proxy.

## Azure, in one command

[`azure/deploy.sh`](azure/deploy.sh) builds the Azure Government guide's
deployment in a resource group and virtual network you already have. It asks
how many VMs (one or two), which front door (Application Gateway or load
balancer) and which way out to the internet, shows the plan, and creates nothing until you type `yes`. Read it
first. DNS, alerts and closing the ways around the proxy are left to you, and
it lists them when it finishes.

```sh
az cloud set --name AzureUSGovernment && az login
bash deploy/azure/deploy.sh
```

## Any Linux host: one script

[`install.sh`](install.sh) is the whole install for a systemd Linux host — a
cloud VM, a Hyper-V or VMware guest, bare metal. It downloads the pinned
release, verifies the checksum, creates the service user, optionally formats
and mounts a dedicated log disk, installs the hardened unit, schedules
cleanup of old log files, starts the service, and checks that it answers.
Read it first; it is short.

```sh
sudo LOCALLOG_LOG_DEVICE=/dev/sdb sh install.sh    # omit the variable to log to the root disk
```

It is safe to run again (that is also how you upgrade: set
`LOCALLOG_VERSION` and re-run), and it works as cloud-init first-boot data, so
a VM can install itself with no one logged in. For a host with no route to
GitHub, copy the release binary and `SHA256SUMS` over and point
`LOCALLOG_FROM` at the directory.

Log files are kept 90 days by default: a cron file compresses each closed day
and deletes it once older than `LOCALLOG_RETAIN_DAYS`. Set that to another
number of days, or to `off` if your retention policy forbids deleting (closed
days are still compressed). The settings it accepts are listed at the top of
the script; on a re-run, any you leave out keep their saved values.

Then, in order:

1. **Verify** — `curl -s localhost:4000/healthz`, send one request through,
   confirm the line lands in `/var/log/consus/`
2. **Shipper** — [`fluent-bit/`](fluent-bit/) tails the directory into your
   SIEM. Also ship the service's stderr (journald), which carries the
   why behind any logging failure.
3. **Rotation** — done if you used `install.sh`. Otherwise the cron `find`
   lines in the README's "Rotation and archival", or
   [`logrotate/consus-local-log`](logrotate/consus-local-log) if you
   standardize on logrotate.
4. **Alerts** — [`alerts.md`](alerts.md). At minimum: entries being lost, and
   the log going quiet.
5. **Enforcement** — once the pilot holds, the egress rule from the README's
   "Making it mandatory": outbound 443 to the gateway from this host only.
   Use REJECT rather than DROP so stragglers fail instantly with a clear
   error instead of hanging until their SDK times out. If you also restrict
   what the proxy host itself may reach, remember it needs more than the
   gateway: the release download at install, your archive, your log
   shipper. Step 10 of the Azure guide lists every address a tested Azure
   deployment needed.

To do it by hand instead, the steps `install.sh` performs are: create the
`consuslog` user, install a verified binary to
`/usr/local/bin/consus-local-log`, and install
[`systemd/consus-local-log.service`](systemd/consus-local-log.service). Read
that unit's `TimeoutStopSec` comment: it must be longer than your longest
model generation.

## What a load balancer gets wrong

Anything you put in front of the proxy for TLS was built for web pages, and
its defaults break model traffic in ways that look like a broken proxy. The
first three rows were measured on a default Azure Application Gateway; the
fourth is that platform's documented firewall limit. Every other load
balancer has the same settings under other names.

| Default | What your users see | Set it to |
|---|---|---|
| Backend/idle timeout of 20–60 s | A slow, non-streamed generation returns 504 | Longer than your longest generation (the guide uses 3600 s) |
| Response buffering on | A streamed answer appears all at once at the end; a stream that pauses longer than the timeout is cut off with a 200 | Off |
| Health probe of `/` | The probe is forwarded to the Consus gateway and logged several times a minute, which also hides a log that has gone quiet | `/healthz`, which the proxy answers itself and never logs |
| Web application firewall | Request bodies over its size limit (128 KB by default on Azure) are rejected, and prompts containing code can match attack rules | No WAF on this listener |

[`verify/client-tests.sh`](verify/client-tests.sh) checks all four from the
client's side of any deployment.

A plain TCP load balancer avoids all four, because it passes connections
through without reading them, and it is far quicker to build. The price is
HTTPS: keys and prompts then cross your network unencrypted between each tool
and the proxy. The Azure guide documents that option, and when it is
acceptable, under "A simpler front door, without HTTPS".

## Two instances, not one

Once the egress rule makes the proxy mandatory, one instance is a single
point of failure for every AI tool in the company, and every upgrade is an
outage: a stopping proxy finishes its in-flight streams before it exits,
which can take as long as your longest generation. Run two behind the load
balancer and upgrade one at a time. Measured with a 5-second health probe:
in-flight streams on the stopping instance all complete, and new requests see
about ten seconds of intermittent 502s, which the common SDKs retry.

Each instance writes its own directory — the single-writer guarantee is per
process — and every instance uses the same `YYYY-MM-DD.jsonl` file names. So
**archive each host under its own path** (`.../consus-local-log/$(hostname)/`);
two hosts syncing to one path overwrite each other's days. The SIEM merges
the streams.

Sizing notes:

- **Disk**: 50–100 MB per heavy user per day raw; compression recovers ~10x.
- **Memory**: worst case ≈ `2 × LOCALLOG_MAX_CAPTURE × (256 + concurrent
  requests)`. At the 10 MB default that is multiple GB for a busy shared
  instance — set the cap deliberately and size the host from it.
- **Disk, coding agents**: the figure above is for chat-style use. Agentic
  coding tools resend the whole conversation on every request, so their log
  volume grows with session length; measure it in the pilot before sizing.
- **SIEM field limits**: many SIEMs cap the size of one field (Log Analytics
  cut a long prompt at 262,144 characters in our test). Search and alert in
  the SIEM; treat the files, and your archive of them, as the complete record.
