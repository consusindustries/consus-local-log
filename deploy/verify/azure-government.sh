#!/bin/bash
# Builds the deployment described in deploy/azure-government.html in a
# throwaway resource group, proves it works, and deletes it. It runs the same
# commands the guide prints, so a guide that has drifted from reality fails
# here before it fails for a customer.
#
#   SUBSCRIPTION=<id> bash deploy/verify/azure-government.sh up     # ~25 min
#   SUBSCRIPTION=<id> bash deploy/verify/azure-government.sh test   # ~25 min
#   SUBSCRIPTION=<id> bash deploy/verify/azure-government.sh down
#
# Everything lives in one resource group (RG, default
# rg-consus-local-log-verify), tagged temporary; "down" deletes that group
# and nothing else. Two subscription-level side effects, both standard and
# both left in place: the Microsoft.Insights and Microsoft.Storage resource
# providers are registered if they were not.
#
# The proxies point at upstream-stub.py instead of the real gateway, because
# the checks need a "model" that is slow and chatty on command. One request
# to the real gateway is still made, to prove the egress path.
#
# Needs: az (logged in to the right cloud), openssl, python3. Costs a few
# dollars a day while it is up: three small VMs, an Application Gateway, a
# NAT gateway.
set -euo pipefail

SUB="${SUBSCRIPTION:?set SUBSCRIPTION to the subscription id to build in}"
RG="${RG:-rg-consus-local-log-verify}"
LOCATION="${LOCATION:-usgovvirginia}"
# The CLI's default size is often unavailable or has zero quota in a
# government subscription; name one. Check yours with:
#   az vm list-skus -l $LOCATION --size Standard_D2 -o table
VM_SIZE="${VM_SIZE:-Standard_D2as_v6}"
VERSION="${LOCALLOG_VERSION:-v1.0.1}"
TAGS="purpose=consus-local-log-verification temporary=true safe-to-delete=yes"

HERE="$(cd "$(dirname "$0")" && pwd)"
DEPLOY="$(dirname "$HERE")"
WORK="${TMPDIR:-/tmp}/consus-local-log-verify-$RG"
mkdir -p "$WORK"

export AZURE_CORE_ONLY_SHOW_ERRORS=true
az() { command az "$@" --subscription "$SUB"; }
step() { printf '\n== %s\n' "$*"; }

# on_vm <vm> <script-file>: run a script as root on a VM with no public
# address, and print what it printed.
on_vm() {
	az vm run-command invoke -g "$RG" -n "$1" --command-id RunShellScript \
		--scripts @"$2" --query 'value[0].message' -o tsv
}

GATEWAY_IP=10.90.0.10
STUB_URL=http://10.90.2.4:4001

up() {
	step "resource group $RG in $LOCATION"
	az provider register -n Microsoft.Insights --wait
	az provider register -n Microsoft.Storage --wait
	az group create -n "$RG" -l "$LOCATION" --tags $TAGS -o none

	step "network: gateway, proxy and test subnets; NAT for egress; one door each way"
	az network vnet create -g "$RG" -n corp-vnet --address-prefix 10.90.0.0/16 \
		--subnet-name gateway --subnet-prefix 10.90.0.0/24 --tags $TAGS -o none
	az network vnet subnet create -g "$RG" --vnet-name corp-vnet -n proxy --address-prefix 10.90.1.0/24 -o none
	az network vnet subnet create -g "$RG" --vnet-name corp-vnet -n test --address-prefix 10.90.2.0/24 -o none
	az network public-ip create -g "$RG" -n nat-ip --sku Standard --tags $TAGS -o none
	az network nat gateway create -g "$RG" -n corp-nat --public-ip-addresses nat-ip --tags $TAGS -o none
	for s in proxy test; do
		az network vnet subnet update -g "$RG" --vnet-name corp-vnet -n "$s" --nat-gateway corp-nat -o none
	done
	# Gateway subnet: the platform's management range is the only thing let in
	# from outside the network. The default rules already allow the virtual
	# network and deny the internet, so the public address the v2 gateway is
	# made to carry never answers.
	az network nsg create -g "$RG" -n gateway-nsg --tags $TAGS -o none
	az network nsg rule create -g "$RG" --nsg-name gateway-nsg -n gateway-manager --priority 100 \
		--direction Inbound --access Allow --protocol Tcp \
		--source-address-prefixes GatewayManager --destination-port-ranges 65200-65535 -o none
	az network vnet subnet update -g "$RG" --vnet-name corp-vnet -n gateway --network-security-group gateway-nsg -o none
	# Proxy subnet: port 4000 from the gateway subnet, nothing else.
	az network nsg create -g "$RG" -n proxy-nsg --tags $TAGS -o none
	az network nsg rule create -g "$RG" --nsg-name proxy-nsg -n from-gateway --priority 100 \
		--direction Inbound --access Allow --protocol Tcp \
		--source-address-prefixes 10.90.0.0/24 --destination-port-ranges 4000 -o none
	az network nsg rule create -g "$RG" --nsg-name proxy-nsg -n deny-rest-of-network --priority 4000 \
		--direction Inbound --access Deny --protocol '*' \
		--source-address-prefixes VirtualNetwork --destination-port-ranges '*' -o none
	az network vnet subnet update -g "$RG" --vnet-name corp-vnet -n proxy --network-security-group proxy-nsg -o none

	# VMs are reached through run-command only; this key exists because the
	# platform insists on one, and is deleted with the work directory.
	[ -f "$WORK/ssh" ] || ssh-keygen -q -t rsa -b 4096 -N "" -f "$WORK/ssh"

	step "archive storage account"
	if [ ! -f "$WORK/storage-name" ]; then echo "locallog$(openssl rand -hex 5)" >"$WORK/storage-name"; fi
	STORAGE="$(cat "$WORK/storage-name")"
	az storage account create -g "$RG" -n "$STORAGE" --sku Standard_LRS \
		--allow-blob-public-access false --min-tls-version TLS1_2 --tags $TAGS -o none
	az storage container-rm create -g "$RG" --storage-account "$STORAGE" -n consus-local-log -o none
	BLOB="$(az storage account show -g "$RG" -n "$STORAGE" --query primaryEndpoints.blob -o tsv)"

	step "test VM: the stand-in upstream, and the client the checks run from"
	{
		echo '#!/bin/sh'
		echo "cat >/opt/upstream-stub.py <<'STUB_EOF'"
		cat "$HERE/upstream-stub.py"
		echo 'STUB_EOF'
		echo "cat >/opt/client-tests.sh <<'TESTS_EOF'"
		cat "$HERE/client-tests.sh"
		echo 'TESTS_EOF'
		echo "printf '[Service]\nExecStart=/usr/bin/python3 /opt/upstream-stub.py\nRestart=always\n[Install]\nWantedBy=multi-user.target\n' >/etc/systemd/system/upstream-stub.service"
		echo 'systemctl daemon-reload && systemctl enable --now upstream-stub'
	} >"$WORK/test-vm-data.sh"
	az vm create -g "$RG" -n test-vm --image Ubuntu2404 --size "$VM_SIZE" \
		--vnet-name corp-vnet --subnet test --private-ip-address 10.90.2.4 \
		--public-ip-address "" --nsg "" --admin-username azureuser --ssh-key-values "$WORK/ssh.pub" \
		--custom-data "$WORK/test-vm-data.sh" --tags $TAGS -o none

	step "two proxy VMs, installed entirely by first-boot data"
	# First-boot data is the settings, then install.sh, then the archive step.
	{
		echo '#!/bin/sh'
		echo "export LOCALLOG_VERSION=$VERSION"
		echo 'export LOCALLOG_LOG_DEVICE=/dev/disk/azure/data/by-lun/0'
		echo "export LOCALLOG_UPSTREAM=$STUB_URL"
		echo "export LOCALLOG_ARCHIVE_URL=${BLOB}consus-local-log"
		cat "$DEPLOY/install.sh" "$DEPLOY/azure/first-boot-archive.sh"
	} >"$WORK/first-boot.sh"
	for vm in llm-proxy-1 llm-proxy-2; do
		az vm create -g "$RG" -n "$vm" --image Ubuntu2404 --size "$VM_SIZE" \
			--vnet-name corp-vnet --subnet proxy --public-ip-address "" --nsg "" \
			--data-disk-sizes-gb 64 --assign-identity '[system]' \
			--admin-username azureuser --ssh-key-values "$WORK/ssh.pub" \
			--custom-data "$WORK/first-boot.sh" --tags $TAGS -o none
		az role assignment create --role "Storage Blob Data Contributor" \
			--assignee-object-id "$(az vm show -g "$RG" -n "$vm" --query identity.principalId -o tsv)" \
			--assignee-principal-type ServicePrincipal \
			--scope "$(az storage account show -g "$RG" -n "$STORAGE" --query id -o tsv)" -o none
	done
	IP1="$(az vm show -g "$RG" -n llm-proxy-1 -d --query privateIps -o tsv)"
	IP2="$(az vm show -g "$RG" -n llm-proxy-2 -d --query privateIps -o tsv)"

	step "log shipping: workspace, table, collection rule, agent on each VM"
	az monitor log-analytics workspace create -g "$RG" -n llm-logs --tags $TAGS -o none
	WORKSPACE="$(az monitor log-analytics workspace show -g "$RG" -n llm-logs --query id -o tsv)"
	az rest --method put --url "$WORKSPACE/tables/ConsusLocalLog_CL?api-version=2022-10-01" \
		--body @"$DEPLOY/azure/log-table.json" -o none
	sed -e "s|__WORKSPACE_ID__|$WORKSPACE|" -e "s|__LOCATION__|$LOCATION|" \
		"$DEPLOY/azure/collection-rule.json" >"$WORK/collection-rule.json"
	RULE="/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.Insights/dataCollectionRules/consus-local-log"
	# A just-registered provider can answer 500 for a minute; retry.
	for try in 1 2 3 4 5; do
		az rest --method put --url "$RULE?api-version=2023-03-11" --body @"$WORK/collection-rule.json" -o none && break
		sleep 30
	done
	for vm in llm-proxy-1 llm-proxy-2; do
		az vm extension set -g "$RG" --vm-name "$vm" --name AzureMonitorLinuxAgent \
			--publisher Microsoft.Azure.Monitor --enable-auto-upgrade true -o none
		az rest --method put -o none \
			--url "$(az vm show -g "$RG" -n "$vm" --query id -o tsv)/providers/Microsoft.Insights/dataCollectionRuleAssociations/consus-local-log?api-version=2023-03-11" \
			--body "{\"properties\":{\"dataCollectionRuleId\":\"$RULE\"}}"
	done

	step "Application Gateway (slow: about ten minutes)"
	openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=llm.internal.example.com" \
		-keyout "$WORK/tls.key" -out "$WORK/tls.crt" 2>/dev/null
	openssl pkcs12 -export -inkey "$WORK/tls.key" -in "$WORK/tls.crt" -out "$WORK/tls.pfx" -passout pass:verify-only
	az network public-ip create -g "$RG" -n llm-gateway-ip --sku Standard --tags $TAGS -o none
	az network application-gateway create -g "$RG" -n llm-gateway --sku Standard_v2 --capacity 2 \
		--vnet-name corp-vnet --subnet gateway \
		--public-ip-address llm-gateway-ip --private-ip-address "$GATEWAY_IP" \
		--frontend-port 443 --cert-file "$WORK/tls.pfx" --cert-password verify-only \
		--http-settings-port 4000 --http-settings-protocol Http \
		--servers "$IP1" "$IP2" --priority 100 --tags $TAGS -o none

	step "the four gateway settings that defaults get wrong"
	# 1. The listener the CLI creates sits on the PUBLIC address. Move it.
	az network application-gateway http-listener update -g "$RG" --gateway-name llm-gateway \
		-n appGatewayHttpListener --frontend-ip appGatewayPrivateFrontendIP -o none
	# 2. Probe /healthz. The default probe requests "/" THROUGH the proxy, so
	#    it is forwarded upstream and logged, several times a minute.
	az network application-gateway probe create -g "$RG" --gateway-name llm-gateway -n healthz \
		--protocol Http --host 127.0.0.1 --path /healthz --interval 5 --timeout 5 --threshold 2 -o none
	# 3. Backend timeout: the default 20-30 s kills any slower generation.
	az network application-gateway http-settings update -g "$RG" --gateway-name llm-gateway \
		-n appGatewayBackendHttpSettings --timeout 3600 --probe healthz -o none
	# 4. Buffering off, or streamed responses arrive all at once at the end.
	az network application-gateway update -g "$RG" -n llm-gateway -o none \
		--set 'globalConfiguration={"enableRequestBuffering":false,"enableResponseBuffering":false}'

	step "up. Next: SUBSCRIPTION=$SUB bash $0 test"
}

test_all() {
	FAILED=0
	pass() { echo "PASS  $*"; }
	fail() { echo "FAIL  $*"; FAILED=1; }

	step "install: both proxies came up by themselves"
	cat >"$WORK/check-install.sh" <<'EOF'
systemctl is-active consus-local-log
findmnt -no FSTYPE /var/log/consus
stat -c %U /var/log/consus
test -f /etc/cron.d/consus-local-log-archive && echo cron-present
EOF
	for vm in llm-proxy-1 llm-proxy-2; do
		out="$(on_vm "$vm" "$WORK/check-install.sh")"
		for want in active xfs consuslog cron-present; do
			grep -qx "$want" <<<"$out" && pass "$vm: $want" || fail "$vm: expected '$want'"
		done
	done

	step "gateway: the public address must not answer"
	PUBLIC="$(az network public-ip show -g "$RG" -n llm-gateway-ip --query ipAddress -o tsv)"
	code="$(curl -sk -m 8 -o /dev/null -w '%{http_code}' "https://$PUBLIC/healthz" || true)"
	[ "$code" = 000 ] && pass "public address is closed" || fail "public address answered HTTP $code"

	step "client checks through the gateway (about 3 minutes; LONG=1 adds 5)"
	echo "LONG=${LONG:-0} sh /opt/client-tests.sh https://$GATEWAY_IP" >"$WORK/run-client.sh"
	out="$(on_vm test-vm "$WORK/run-client.sh")"
	grep -E '^(PASS|FAIL)' <<<"$out" || true
	grep -q '^FAIL' <<<"$out" && FAILED=1
	grep -q '^PASS' <<<"$out" || fail "client checks produced no result"

	step "proxy subnet accepts port 4000 from the gateway only"
	IP1="$(az vm show -g "$RG" -n llm-proxy-1 -d --query privateIps -o tsv)"
	echo "curl -s -m 5 -o /dev/null -w '%{http_code}' http://$IP1:4000/healthz || true" >"$WORK/direct.sh"
	out="$(on_vm test-vm "$WORK/direct.sh")"
	grep -q 000 <<<"$out" && pass "direct access from another subnet is refused" || fail "proxy reachable around the gateway"

	step "one proxy stops mid-traffic (what an upgrade does)"
	cat >"$WORK/stop-later.sh" <<'EOF'
systemd-run --on-active=60 --timer-property=AccuracySec=1s systemctl stop consus-local-log
systemd-run --on-active=150 --timer-property=AccuracySec=1s systemctl start consus-local-log
EOF
	on_vm llm-proxy-1 "$WORK/stop-later.sh" >/dev/null
	cat >"$WORK/traffic.sh" <<EOF
G=https://$GATEWAY_IP
for i in 1 2 3 4; do ( curl -sk -N -m 200 "\$G/v1/sse?n=40&gap=2" | grep -c '^data:' >/tmp/stream\$i ) & done
bad=0
for s in \$(seq 1 120); do
	c=\$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "\$G/v1/echo" -d '{"model":"fabricated-model"}')
	[ "\$c" = 200 ] || bad=\$((bad + 1))
	sleep 1
done
wait
echo "failed=\$bad"
echo "streams=\$(cat /tmp/stream1 /tmp/stream2 /tmp/stream3 /tmp/stream4 | tr '\n' ' ')"
EOF
	out="$(on_vm test-vm "$WORK/traffic.sh")"
	bad="$(sed -n 's/^failed=//p' <<<"$out")"
	streams="$(sed -n 's/^streams=//p' <<<"$out")"
	[ "$streams" = "40 40 40 40 " ] && pass "all four in-flight streams finished (drain works)" ||
		fail "in-flight streams were cut: $streams"
	# One request a second for two minutes; the probe ejects a dead backend in
	# about ten seconds, during which half of new requests fail.
	[ "${bad:-999}" -le 15 ] && pass "$bad of 120 new requests failed while the gateway noticed" ||
		fail "$bad of 120 new requests failed; the health probe is not ejecting the stopped backend"
	sleep 45 # let the stopped proxy come back before the next checks

	step "log shipping: lines and the service's own log reach the workspace"
	WSID="$(az monitor log-analytics workspace show -g "$RG" -n llm-logs --query customerId -o tsv)"
	MARK="verify-$(date +%s)"
	cat >"$WORK/mark.sh" <<EOF
for i in 1 2 3 4 5 6; do
	python3 -c "print('{\"model\":\"fabricated-model\",\"marker\":\"$MARK\",\"p\":\"' + 'x' * 300000 + '\"}')" |
		curl -sk -m 30 -o /dev/null https://$GATEWAY_IP/v1/echo --data-binary @-
done
EOF
	query() { az monitor log-analytics query -w "$WSID" --analytics-query "$1" --query '[0].n' -o tsv 2>/dev/null || echo 0; }
	n=0
	for try in $(seq 1 30); do # the agent starts tailing ~10 min after it is associated
		on_vm test-vm "$WORK/mark.sh" >/dev/null
		sleep 45
		n="$(query "ConsusLocalLog_CL | where request has '$MARK' | summarize n=count()")"
		[ "${n:-0}" -gt 0 ] && break
	done
	[ "${n:-0}" -gt 0 ] && pass "log lines arrive in ConsusLocalLog_CL ($n so far)" || fail "no log lines in the workspace after 30 tries"
	big="$(query "ConsusLocalLog_CL | where request has '$MARK' | summarize n=max(strlen(request))")"
	echo "INFO  a 300,000-character request is stored as ${big:-?} characters (the workspace truncates long fields; the archive is the complete copy)"
	n="$(query "ConsusLocalLog_CL | where dropped > 0 | summarize n=count()")"
	[ "${n:-1}" = 0 ] && pass "no dropped entries (the alert query runs)" || fail "dropped > 0 on $n lines"
	n="$(query "Syslog | where ProcessName == 'consus-local-log' | summarize n=count()")"
	[ "${n:-0}" -gt 0 ] && pass "the service's own log reaches the Syslog table" || fail "service log not found in Syslog"

	step "archive: run the nightly cron line now"
	cat >"$WORK/archive.sh" <<'EOF'
cp "/var/log/consus/$(date -u +%F).jsonl" /var/log/consus/2000-01-01.jsonl   # a fabricated closed day
sed -n 's/^15 0 \* \* \* root //p' /etc/cron.d/consus-local-log-archive | sed -e 's/\\%/%/g' -e 's/ >\/dev\/null 2>&1$//' >/tmp/archive-now.sh
sh /tmp/archive-now.sh | grep -E 'Final Job Status|Copy Transfers Completed'
rm -f /var/log/consus/2000-01-01.jsonl
EOF
	for vm in llm-proxy-1 llm-proxy-2; do
		out="$(on_vm "$vm" "$WORK/archive.sh")"
		grep -q 'Copy Transfers Completed: 1' <<<"$out" && pass "$vm archived its closed day and skipped today's file" ||
			fail "$vm archive: $(tr '\n' ' ' <<<"$out" | cut -c1-200)"
	done

	step "egress: one request to the real gateway"
	cat >"$WORK/real.sh" <<'EOF'
curl -s -m 15 -o /dev/null -w '%{http_code}' https://api.consus.io/ || true
EOF
	code="$(on_vm llm-proxy-2 "$WORK/real.sh" | grep -oE '[0-9]{3}' | tail -1)"
	[ "${code:-000}" != 000 ] && pass "api.consus.io answers from the proxy subnet (HTTP $code)" || fail "no route to api.consus.io"

	echo
	[ "$FAILED" = 0 ] && echo "ALL CHECKS PASSED" || echo "SOME CHECKS FAILED"
	return "$FAILED"
}

down() {
	step "deleting resource group $RG"
	az group delete -n "$RG" --yes
	rm -rf "$WORK"
}

case "${1:-}" in
	up) up ;;
	test) test_all ;;
	down) down ;;
	*) sed -n '2,24p' "$0"; exit 2 ;;
esac
