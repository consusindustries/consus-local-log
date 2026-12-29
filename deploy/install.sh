#!/bin/sh
# Installs consus-local-log on a systemd Linux host, start to finish: download
# a pinned release, verify its checksum, create the service user, optionally
# prepare a dedicated log disk, install the hardened unit, schedule cleanup of
# old log files, start the service, and confirm it answers.
#
# It is the same on every platform (a cloud VM, a Hyper-V or VMware guest, a
# bare-metal host) and it is safe to run again: every step checks before it
# acts. Run it by hand as root, or hand it to the platform as first-boot user
# data (cloud-init runs a "#!" script as root), which is what makes a
# replacement VM come up serving with no human involved.
#
#   sudo sh install.sh
#
# Settings, all optional, all environment variables:
#
#   LOCALLOG_VERSION     release tag to install                (default v1.0.1)
#   LOCALLOG_LOG_DEVICE  empty block device to dedicate to the log, e.g.
#                        /dev/disk/azure/data/by-lun/0 or /dev/nvme1n1.
#                        Formatted only if it holds no filesystem; never
#                        reformatted. Unset: the log stays on the root disk.
#   LOCALLOG_FROM        directory already holding the release binary and
#                        SHA256SUMS, for hosts with no route to GitHub. The
#                        checksum is still verified.
#   LOCALLOG_RETAIN_DAYS days to keep log files before deleting them
#                        (default 90), or off (or 0) to never delete.
#                        Closed days are gzipped either way. See step 5.
#   LOCALLOG_UPSTREAM, LOCALLOG_LISTEN, LOCALLOG_MAX_CAPTURE
#                        passed through to the service when set; see the
#                        README's Configuration table.
#
# LOCALLOG_RETAIN_DAYS and the service settings are saved: on a re-run, one
# you pass replaces its saved value and one you leave out keeps it.
#
#   sh install.sh --print-unit   prints the systemd unit and exits.
set -eu

VERSION="${LOCALLOG_VERSION:-v1.0.1}"
LOG_DIR=/var/log/consus
UNIT=/etc/systemd/system/consus-local-log.service
DROPIN="$UNIT.d/settings.conf"
CLEANUP=/etc/cron.d/consus-local-log-cleanup
RELEASES=https://github.com/consusindustries/consus-local-log/releases/download

# The unit is carried inline so that this one file is the whole install. It is
# byte-identical to deploy/systemd/consus-local-log.service; CI fails if the
# two ever differ. Both are plain ASCII on purpose: some cloud CLIs refuse
# first-boot data containing anything else.
print_unit() {
	cat <<'UNIT_EOF'
# Production systemd unit for consus-local-log.
#
# Prerequisite: a service user:
#   sudo useradd --system --shell /usr/sbin/nologin consuslog
#
# The log directory is created and owned by systemd (LogsDirectory below), so
# no manual mkdir/chown is needed. Install as
# /etc/systemd/system/consus-local-log.service, then:
#   sudo systemctl daemon-reload && sudo systemctl enable --now consus-local-log

[Unit]
Description=Consus Local Log proxy
Documentation=https://github.com/consusindustries/consus-local-log
After=network-online.target
Wants=network-online.target

[Service]
User=consuslog
Group=consuslog
ExecStart=/usr/local/bin/consus-local-log

# Creates /var/log/consus owned consuslog:consuslog at the mode the proxy
# expects. Give your SIEM shipper read access via the consuslog group.
LogsDirectory=consus
LogsDirectoryMode=0750
UMask=0027
Environment=LOCALLOG_DIR=/var/log/consus

Restart=always
RestartSec=2

# Shutdown drains in-flight streams with no deadline of its own; this is the
# real bound. Set it longer than your longest model generation: when it
# expires, systemd sends SIGKILL, which severs streams and discards up to 256
# buffered log entries. A second `systemctl stop` (or kill -TERM) terminates
# the proxy immediately if you need it down now.
KillSignal=SIGTERM
TimeoutStopSec=900

# Hardening. The proxy needs outbound sockets and its log directory; nothing
# else. Every line below removes something it never uses.
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
RestrictNamespaces=true
LockPersonality=true
MemoryDenyWriteExecute=true
SystemCallArchitectures=native
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
UNIT_EOF
}

if [ "${1:-}" = "--print-unit" ]; then
	print_unit
	exit 0
fi

say() { echo "consus-local-log install: $*"; }
die() { say "FAILED: $*" >&2; exit 1; }
# saved FILE PREFIX: the rest of the line starting PREFIX in a file an earlier
# run wrote, or nothing. Those files are where settings are remembered.
saved() { [ -f "$1" ] && sed -n "s/^$2//p" "$1" || true; }

[ "$(id -u)" = 0 ] || die "run as root (sudo sh install.sh)"
command -v systemctl >/dev/null || die "this host does not use systemd"

case "$(uname -m)" in
	x86_64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) die "unsupported CPU $(uname -m); releases cover amd64 and arm64" ;;
esac
BIN="consus-local-log_${VERSION}_linux_${ARCH}"

# Checked before anything is touched, so a typo installs nothing.
RETAIN="${LOCALLOG_RETAIN_DAYS:-$(saved "$CLEANUP" "# LOCALLOG_RETAIN_DAYS=")}"
RETAIN="${RETAIN:-90}"
case "$RETAIN" in
	off | 0) RETAIN=off ;;
	*[!0-9]* | 0*) die "LOCALLOG_RETAIN_DAYS=$RETAIN: give a number of days, or off" ;;
esac

# 1. Fetch and verify. Nothing is installed until the checksum passes.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
if [ -n "${LOCALLOG_FROM:-}" ]; then
	cp "$LOCALLOG_FROM/$BIN" "$LOCALLOG_FROM/SHA256SUMS" "$WORK/" ||
		die "$LOCALLOG_FROM must hold $BIN and SHA256SUMS"
else
	for f in "$BIN" SHA256SUMS; do
		# --retry rides out the transient 5xx a release CDN occasionally
		# returns; a first-boot install has nobody watching to try again.
		curl -fsSL --retry 5 --retry-delay 3 -o "$WORK/$f" "$RELEASES/$VERSION/$f" ||
			die "could not download $f for $VERSION (no route to github.com? see LOCALLOG_FROM)"
	done
fi
(cd "$WORK" && sha256sum -c SHA256SUMS --ignore-missing) ||
	die "checksum mismatch for $BIN; nothing was installed"

# 2. Service user.
id consuslog >/dev/null 2>&1 || useradd --system --shell /usr/sbin/nologin consuslog

# 3. Optional dedicated log disk. The one destructive act here is mkfs, so it
# is fenced twice: only a device the operator named, and only if blkid finds
# no filesystem on it. A disk that already carries one (a reattached log
# disk, say) is mounted as it is, with its contents.
if [ -n "${LOCALLOG_LOG_DEVICE:-}" ]; then
	DEV="$LOCALLOG_LOG_DEVICE"
	# A freshly attached cloud disk can lag first boot by a few seconds.
	n=0
	while [ ! -b "$DEV" ] && [ "$n" -lt 60 ]; do sleep 2; n=$((n + 1)); done
	[ -b "$DEV" ] || die "LOCALLOG_LOG_DEVICE=$DEV is not a block device"
	if ! mountpoint -q "$LOG_DIR"; then
		if [ -z "$(blkid -s TYPE -o value "$DEV" || true)" ]; then
			if command -v mkfs.xfs >/dev/null; then mkfs.xfs -q "$DEV"; else mkfs.ext4 -q "$DEV"; fi
			say "formatted $DEV"
		fi
		UUID="$(blkid -s UUID -o value "$DEV")"
		FSTYPE="$(blkid -s TYPE -o value "$DEV")"
		mkdir -p "$LOG_DIR"
		# nofail: a missing log disk must not stop the host from booting.
		grep -q "$UUID" /etc/fstab ||
			echo "UUID=$UUID $LOG_DIR $FSTYPE defaults,noatime,nofail 0 2" >>/etc/fstab
		mount "$LOG_DIR"
		say "mounted $DEV at $LOG_DIR"
	fi
fi

# 4. Binary, unit, and settings: each one passed in, else the value the
# drop-in already holds from an earlier run.
install -m 0755 "$WORK/$BIN" /usr/local/bin/consus-local-log
print_unit >"$UNIT"
SETTINGS=""
for v in LOCALLOG_UPSTREAM LOCALLOG_LISTEN LOCALLOG_MAX_CAPTURE; do
	eval "val=\${$v:-}"
	[ -n "$val" ] || val="$(saved "$DROPIN" "Environment=$v=")"
	[ -n "$val" ] && SETTINGS="${SETTINGS}Environment=$v=$val
"
done
if [ -n "$SETTINGS" ]; then
	mkdir -p "$UNIT.d"
	printf '[Service]\n%s' "$SETTINGS" >"$DROPIN"
fi

# 5. Log cleanup. The proxy writes one file per UTC day and never removes
# one, so cron does: gzip closed days, then delete compressed days older than
# LOCALLOG_RETAIN_DAYS. Nothing is deleted now; cron's first run is at 01:30.
#
# A day is gzipped only once untouched for two full days (-mtime +1). The
# nightly archive (00:15, if installed) copies only *.jsonl, so this margin
# means it has copied each day at least once, normally twice, before the day
# becomes .gz; 01:30 keeps this run after the archive's. The active day is
# also excluded by name. "\%" is cron's escape for a literal percent sign.
mkdir -p /etc/cron.d
cat >"$CLEANUP" <<CRON_EOF
# LOCALLOG_RETAIN_DAYS=$RETAIN
# Written by consus-local-log's install.sh; re-run it to change.
30 1 * * * root find $LOG_DIR -name '*.jsonl' ! -name "\$(date -u +\\%F).jsonl" -mtime +1 -exec gzip {} +
CRON_EOF
if [ "$RETAIN" = off ]; then
	say "log cleanup: closed days gzipped, never deleted"
else
	echo "30 1 * * * root find $LOG_DIR -name '*.jsonl.gz' -mtime +$RETAIN -delete" >>"$CLEANUP"
	say "log cleanup: closed days gzipped, deleted after $RETAIN days"
fi
command -v cron >/dev/null || command -v crond >/dev/null ||
	say "WARNING: no cron on this host, so $CLEANUP will not run until one is installed"

# 6. Start, and prove it. restart rather than start so that a re-run after an
# upgrade picks up the new binary. The port probed is the one in the
# drop-in, which is what the service was just started with.
systemctl daemon-reload
systemctl enable consus-local-log >/dev/null 2>&1
systemctl restart consus-local-log

PORT="$(saved "$DROPIN" Environment=LOCALLOG_LISTEN=)"
PORT="${PORT:-:4000}"
PORT="${PORT##*:}"
n=0
until curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 30 ] || die "service did not answer on :$PORT; see: journalctl -u consus-local-log"
	sleep 1
done
say "$VERSION is running; $(curl -fsS "http://127.0.0.1:$PORT/healthz")"
say "logs: $LOG_DIR   service log: journalctl -u consus-local-log"
