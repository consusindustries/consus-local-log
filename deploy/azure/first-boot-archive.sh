# Nightly archive of closed log files to a storage account you own,
# authenticated by the VM's managed identity (no key, no secret on the host).
# Not run on its own: the Azure guide appends it to install.sh to form the
# VM's first-boot data, with LOCALLOG_ARCHIVE_URL exported above both, e.g.
#   https://YOURACCOUNT.blob.core.usgovcloudapi.net/consus-local-log
# Ubuntu 24.04 only, for the apt repository below. Safe to run again.
: "${LOCALLOG_ARCHIVE_URL:?set LOCALLOG_ARCHIVE_URL to your container URL}"

# azcopy runs as root every night, so it is installed the way the proxy is:
# a pinned version, verified before use. Here apt does the verifying, against
# Microsoft's signing key, which is itself checked against the hash below
# before apt is told to trust it. Pinned rather than latest so that a new
# azcopy is a reviewed change (10.34.0, for one, added usage telemetry).
AZCOPY_VERSION=10.31.0
KEY=/etc/apt/keyrings/microsoft-prod.asc
KEY_SHA256=2fa9c05d591a1582a9aba276272478c262e95ad00acf60eaee1644d93941e3c6
mkdir -p /etc/apt/keyrings
curl -fsSL --retry 5 --retry-delay 3 -o "$KEY.new" https://packages.microsoft.com/keys/microsoft.asc ||
	die "could not download Microsoft's package signing key"
echo "$KEY_SHA256  $KEY.new" | sha256sum -c - >/dev/null || {
	rm -f "$KEY.new"
	die "Microsoft's package signing key does not match the pinned hash; azcopy not installed"
}
mv "$KEY.new" "$KEY"
echo "deb [signed-by=$KEY] https://packages.microsoft.com/ubuntu/24.04/prod noble main" \
	>/etc/apt/sources.list.d/microsoft-prod-azcopy.list
# First boot races Ubuntu's own apt jobs for the lock; wait rather than fail.
apt-get -q -o DPkg::Lock::Timeout=300 update >/dev/null ||
	die "apt-get update failed (no route to packages.microsoft.com, or to the Ubuntu mirror on port 80?)"
apt-get -q -y -o DPkg::Lock::Timeout=300 install "azcopy=$AZCOPY_VERSION" >/dev/null ||
	die "could not install azcopy $AZCOPY_VERSION from packages.microsoft.com"
/usr/bin/azcopy --version >/dev/null || die "azcopy is installed but does not run"

# The nightly job is a script so that its result can be recorded: it prints
# azcopy's output, then logs one line to syslog facility daemon, which the
# collection rule already ships to the workspace. Tag consus-local-log-archive;
# priority info and "archive ok:" on success, err and "archive FAILED:" on
# anything else. Run it by hand as root to archive now.
#
# Each host archives under its own name. Every instance writes the same
# YYYY-MM-DD.jsonl file names, so two hosts sharing one path would overwrite
# each other's days. Today's file is still being written, so it is skipped; a
# day that gains late lines (a stream that began before midnight) is re-copied
# the next night.
#
# Compressed days are copied too, or a day that cleanup compressed while the
# archive was failing would never be archived, with every later run reporting
# success. The cost is that the archive holds most days twice, as .jsonl and
# .jsonl.gz, with the same lines in both.
ARCHIVE=/usr/local/sbin/consus-local-log-archive
{
	echo '#!/bin/sh'
	echo "# Written by consus-local-log's first-boot-archive.sh. Run nightly by"
	echo "# /etc/cron.d/consus-local-log-archive; run as root to archive now."
	echo "URL='$LOCALLOG_ARCHIVE_URL'"
	cat <<'SCRIPT_EOF'
out="$(AZCOPY_AUTO_LOGIN_TYPE=MSI /usr/bin/azcopy sync /var/log/consus "$URL/$(hostname)" --include-pattern "*.jsonl;*.jsonl.gz" --exclude-pattern "$(date -u +%F).jsonl" 2>&1)"
rc=$?
printf '%s\n' "$out"
status="$(printf '%s\n' "$out" | grep -m1 '^Final Job Status:')"
if [ "$rc" = 0 ] && [ "$status" = "Final Job Status: Completed" ]; then
	logger -t consus-local-log-archive -p daemon.info "archive ok: $status; $(printf '%s\n' "$out" | grep -m1 'Copy Transfers Completed:')"
else
	logger -t consus-local-log-archive -p daemon.err "archive FAILED: exit $rc; ${status:-no final status}; $(printf '%s\n' "$out" | grep -v -e '^[ -]*$' -e '^INFO:' | tr '\n' ' ' | cut -c1-1000)"
	[ "$rc" = 0 ] && rc=1
fi
exit "$rc"
SCRIPT_EOF
} >"$ARCHIVE.new"
chmod 0755 "$ARCHIVE.new"
mv "$ARCHIVE.new" "$ARCHIVE"

# 00:15 UTC. The date arithmetic lives in the script, not here, because cron
# would read a bare % in this line as a newline. cron also ignores a file in
# /etc/cron.d that is group- or world-writable or whose last line has no
# newline, so both are set explicitly.
echo "15 0 * * * root $ARCHIVE >/dev/null 2>&1" >/etc/cron.d/consus-local-log-archive
chmod 0644 /etc/cron.d/consus-local-log-archive
say "azcopy $AZCOPY_VERSION installed; nightly archive to $LOCALLOG_ARCHIVE_URL/$(hostname) scheduled ($ARCHIVE)"
