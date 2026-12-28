# Nightly archive of closed log files to a storage account you own,
# authenticated by the VM's managed identity (no key, no secret on the host).
# Not run on its own: the Azure guide appends it to install.sh to form the
# VM's first-boot data, with LOCALLOG_ARCHIVE_URL exported above both, e.g.
#   https://YOURACCOUNT.blob.core.usgovcloudapi.net/consus-local-log
#
# Each host archives under its own name. Every instance writes the same
# YYYY-MM-DD.jsonl file names, so two hosts sharing one path would overwrite
# each other's days.
: "${LOCALLOG_ARCHIVE_URL:?set LOCALLOG_ARCHIVE_URL to your container URL}"

case "$(uname -m)" in
	x86_64) AZCOPY_URL=https://aka.ms/downloadazcopy-v10-linux ;;
	*) AZCOPY_URL=https://aka.ms/downloadazcopy-v10-linux-arm64 ;;
esac
curl -fsSL --retry 5 --retry-delay 3 -o /tmp/azcopy.tgz "$AZCOPY_URL"
tar -xzf /tmp/azcopy.tgz -C /tmp --strip-components=1 --wildcards '*/azcopy'
install -m 0755 /tmp/azcopy /usr/local/bin/azcopy
rm -f /tmp/azcopy /tmp/azcopy.tgz

# 00:15 UTC: copy every closed day; skip the file still being written. A day
# that gains late lines (a stream that began before midnight) is re-copied the
# next night. "\%" is cron's escape for a literal percent sign.
cat >/etc/cron.d/consus-local-log-archive <<CRON_EOF
15 0 * * * root AZCOPY_AUTO_LOGIN_TYPE=MSI /usr/local/bin/azcopy sync /var/log/consus "$LOCALLOG_ARCHIVE_URL/\$(hostname)" --include-pattern "*.jsonl" --exclude-pattern "\$(date -u +\\%F).jsonl" >/dev/null 2>&1
CRON_EOF
say "nightly archive to $LOCALLOG_ARCHIVE_URL/$(hostname) scheduled"
