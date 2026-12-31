#!/bin/bash
# Builds the deployment described in deploy/azure-government.html in a
# throwaway resource group, proves it works, and deletes it. It runs the same
# commands the guide prints, so a guide that has drifted from reality fails
# here before it fails for a customer.
#
#   SUBSCRIPTION=<id> bash deploy/verify/azure-government.sh up     # ~30 min
#   SUBSCRIPTION=<id> bash deploy/verify/azure-government.sh test   # ~30 min
#   SUBSCRIPTION=<id> bash deploy/verify/azure-government.sh down
#
# Everything lives in one resource group (RG, default
# rg-consus-local-log-verify), tagged temporary; "down" deletes that group
# and nothing else. "up" and "down" refuse a group that exists without this
# script's tag, so a mistyped or inherited RG cannot touch someone else's
# resources. Two subscription-level side effects, both standard and
# both left in place: the Microsoft.Insights and Microsoft.Storage resource
# providers are registered if they were not.
#
# The proxies point at upstream-stub.py instead of the real gateway, because
# the checks need a "model" that is slow and chatty on command. One request
# to the real gateway is still made, to prove the egress path.
#
# FRONT_DOOR=load-balancer builds the guide's "simpler front door" instead of
# the Application Gateway: an internal load balancer, plain HTTP, minutes
# rather than half an hour. Pass the same value to up, test and down.
#
# FIREWALL=1, on up and test, also builds the guide's "lock the exits" step
# before the proxies: an Azure Firewall with the guide's allow-list, routed
# in front of the proxy subnet. Off by default: it adds ten minutes and a
# Standard Azure Firewall's hourly charge.
#
# Needs: az (logged in to the right cloud, with the azure-firewall extension
# for FIREWALL=1), openssl, python3. Costs a few dollars a day while it is
# up: three small VMs, an Application Gateway, a NAT gateway.
set -euo pipefail

SUB="${SUBSCRIPTION:?set SUBSCRIPTION to the subscription id to build in}"
RG="${RG:-rg-consus-local-log-verify}"
LOCATION="${LOCATION:-usgovvirginia}"
# The CLI's default size is often unavailable or has zero quota in a
# government subscription; name one. Check yours with:
#   az vm list-skus -l $LOCATION --size Standard_D2 -o table
VM_SIZE="${VM_SIZE:-Standard_D2as_v6}"
VERSION="${LOCALLOG_VERSION:-v1.0.1}"
FRONT_DOOR="${FRONT_DOOR:-gateway}"
case "$FRONT_DOOR" in
	gateway | load-balancer) ;;
	*) echo "FRONT_DOOR must be gateway or load-balancer" >&2; exit 2 ;;
esac
FIREWALL="${FIREWALL:-0}"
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

# ours_or_absent: stop unless the resource group is missing or carries this
# script's tag. "down" deletes a whole group by name and "up" builds into
# one; neither should ever act on a group this script did not create.
ours_or_absent() {
	[ "$(az group exists -n "$RG")" = true ] || return 0
	purpose="$(az group show -n "$RG" --query tags.purpose -o tsv)"
	[ "$purpose" = consus-local-log-verification ] && return 0
	echo "resource group $RG exists and was not created by this script (no purpose=consus-local-log-verification tag); refusing to touch it" >&2
	exit 1
}

GATEWAY_IP=10.90.0.10
LB_IP=10.90.1.10
LB_IDLE_MINUTES="${LB_IDLE_MINUTES:-30}"
STUB_URL=http://10.90.2.4:4001
# What a client points at: the gateway's HTTPS listener, or the load
# balancer's plain-HTTP frontend.
if [ "$FRONT_DOOR" = gateway ]; then BASE_URL="https://$GATEWAY_IP"; else BASE_URL="http://$LB_IP"; fi

up() {
	step "resource group $RG in $LOCATION"
	ours_or_absent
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
	# Proxy subnet: port 4000 from the front door, nothing else.
	az network nsg create -g "$RG" -n proxy-nsg --tags $TAGS -o none
	if [ "$FRONT_DOOR" = gateway ]; then
		az network nsg rule create -g "$RG" --nsg-name proxy-nsg -n from-gateway --priority 100 \
			--direction Inbound --access Allow --protocol Tcp \
			--source-address-prefixes 10.90.0.0/24 --destination-port-ranges 4000 -o none
	else
		# A load balancer does not sit in the path the way a gateway does: the
		# proxy sees the client's own address, and the health probe arrives
		# from the platform. So the rules name the clients (here, the test
		# subnet) and the probe, and the deny below needs both exceptions.
		az network nsg rule create -g "$RG" --nsg-name proxy-nsg -n from-load-balancer-probe --priority 100 \
			--direction Inbound --access Allow --protocol Tcp \
			--source-address-prefixes AzureLoadBalancer --destination-port-ranges 4000 -o none
		az network nsg rule create -g "$RG" --nsg-name proxy-nsg -n from-clients --priority 110 \
			--direction Inbound --access Allow --protocol Tcp \
			--source-address-prefixes 10.90.2.0/24 --destination-port-ranges 4000 -o none
	fi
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
	# Created here rather than with the rest of log shipping because the
	# firewall, if built, logs to it from before the proxies' first boot.
	az monitor log-analytics workspace create -g "$RG" -n llm-logs --tags $TAGS -o none
	WORKSPACE="$(az monitor log-analytics workspace show -g "$RG" -n llm-logs --query id -o tsv)"
	WSID="$(az monitor log-analytics workspace show -g "$RG" -n llm-logs --query customerId -o tsv)"

	if [ "$FIREWALL" = 1 ]; then
		step "firewall: the proxy subnet's internet traffic through an allow-list (about ten minutes)"
		# The guide's "lock the exits" step, with its allow-list exactly: the
		# "always" rule is used every day, "install" and "ubuntu" at install and
		# upgrade. Built before the proxies so that their first boot, not just
		# their steady state, crosses it.
		az network vnet subnet create -g "$RG" --vnet-name corp-vnet -n AzureFirewallSubnet --address-prefix 10.90.3.0/26 -o none
		az network public-ip create -g "$RG" -n firewall-ip --sku Standard --tags $TAGS -o none
		az network firewall policy create -g "$RG" -n egress-policy --sku Standard --tags $TAGS -o none
		az network firewall policy rule-collection-group create -g "$RG" --policy-name egress-policy \
			-n egress --priority 100 -o none
		az network firewall policy rule-collection-group collection add-filter-collection -g "$RG" \
			--policy-name egress-policy --rcg-name egress -n proxies --collection-priority 100 --action Allow \
			--rule-type ApplicationRule --rule-name always --source-addresses 10.90.1.0/24 --protocols Https=443 \
			--target-fqdns api.consus.io "$STORAGE.blob.core.usgovcloudapi.net" global.handler.control.monitor.azure.us \
			"$WSID.ods.opinsights.azure.us" "$LOCATION.prod.la.ingest.monitor.core.usgovcloudapi.net" -o none
		az network firewall policy rule-collection-group collection rule add -g "$RG" \
			--policy-name egress-policy --rcg-name egress --collection-name proxies \
			--rule-type ApplicationRule --name install --source-addresses 10.90.1.0/24 --protocols Https=443 \
			--target-fqdns github.com release-assets.githubusercontent.com packages.microsoft.com -o none
		az network firewall policy rule-collection-group collection rule add -g "$RG" \
			--policy-name egress-policy --rcg-name egress --collection-name proxies \
			--rule-type ApplicationRule --name ubuntu --source-addresses 10.90.1.0/24 --protocols Http=80 \
			--target-fqdns azure.archive.ubuntu.com -o none
		az network firewall create -g "$RG" -n egress-firewall --sku AZFW_VNet --tier Standard \
			--firewall-policy egress-policy --vnet-name corp-vnet --conf-name ipconfig --public-ip firewall-ip \
			--tags $TAGS -o none
		FIREWALL_IP="$(az network firewall show -g "$RG" -n egress-firewall --query 'ipConfigurations[0].privateIPAddress' -o tsv)"
		az monitor diagnostic-settings create -n to-workspace --workspace "$WORKSPACE" --export-to-resource-specific true \
			--resource "$(az network firewall show -g "$RG" -n egress-firewall --query id -o tsv)" \
			--logs '[{"category":"AZFWApplicationRule","enabled":true},{"category":"AZFWNetworkRule","enabled":true}]' -o none
		# The route replaces the NAT gateway for this subnet: a route to an
		# appliance wins over the NAT gateway's default path.
		az network route-table create -g "$RG" -n proxy-routes --tags $TAGS -o none
		az network route-table route create -g "$RG" --route-table-name proxy-routes -n internet-via-firewall \
			--address-prefix 0.0.0.0/0 --next-hop-type VirtualAppliance --next-hop-ip-address "$FIREWALL_IP" -o none
		az network vnet subnet update -g "$RG" --vnet-name corp-vnet -n proxy --route-table proxy-routes -o none
	fi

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

	step "log shipping: table, collection rule, agent on each VM"
	az rest --method put --url "$WORKSPACE/tables/ConsusLocalLog_CL?api-version=2022-10-01" \
		--body @"$DEPLOY/azure/log-table.json" -o none
	sed -e "s|__WORKSPACE_ID__|$WORKSPACE|" -e "s|__LOCATION__|$LOCATION|" \
		"$DEPLOY/azure/collection-rule.json" >"$WORK/collection-rule.json"
	RULE="/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.Insights/dataCollectionRules/consus-local-log"
	# The rule names the table, and is rejected until the table has finished
	# provisioning; wait for it rather than race it.
	for try in $(seq 1 30); do
		state="$(az rest --method get --url "$WORKSPACE/tables/ConsusLocalLog_CL?api-version=2022-10-01" \
			--query properties.provisioningState -o tsv 2>/dev/null || true)"
		[ "$state" = Succeeded ] && break
		sleep 10
	done
	# Backstop: a just-registered provider can also answer 500 for a minute.
	# Only the last attempt's error is worth showing.
	for try in 1 2 3 4 5; do
		az rest --method put --url "$RULE?api-version=2023-03-11" --body @"$WORK/collection-rule.json" \
			-o none 2>"$WORK/rule-error" && break
		if [ "$try" = 5 ]; then cat "$WORK/rule-error" >&2; exit 1; fi
		sleep 30
	done
	for vm in llm-proxy-1 llm-proxy-2; do
		# Not "az vm extension set": a current CLI makes it ask for an API
		# version that Azure Government does not have yet, and it fails.
		az rest --method put -o none \
			--url "$(az vm show -g "$RG" -n "$vm" --query id -o tsv)/extensions/AzureMonitorLinuxAgent?api-version=2024-07-01" \
			--body "{\"location\":\"$LOCATION\",\"properties\":{\"publisher\":\"Microsoft.Azure.Monitor\",\"type\":\"AzureMonitorLinuxAgent\",\"typeHandlerVersion\":\"1.21\",\"autoUpgradeMinorVersion\":true,\"enableAutomaticUpgrade\":true}}"
		az rest --method put -o none \
			--url "$(az vm show -g "$RG" -n "$vm" --query id -o tsv)/providers/Microsoft.Insights/dataCollectionRuleAssociations/consus-local-log?api-version=2023-03-11" \
			--body "{\"properties\":{\"dataCollectionRuleId\":\"$RULE\"}}"
	done

	if [ "$FRONT_DOOR" = gateway ]; then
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
	else
		step "internal load balancer (plain HTTP; about two minutes)"
		az network lb create -g "$RG" -n llm-lb --sku Standard --vnet-name corp-vnet --subnet proxy \
			--frontend-ip-name front --private-ip-address "$LB_IP" --backend-pool-name proxies --tags $TAGS -o none
		# /healthz is answered by the proxy itself and never logged.
		az network lb probe create -g "$RG" --lb-name llm-lb -n healthz \
			--protocol Http --port 4000 --path /healthz --interval 5 --probe-threshold 2 -o none
		# Idle timeout at its maximum, and a reset rather than silence when it does
		# fire, so a client learns at once instead of hanging.
		az network lb rule create -g "$RG" --lb-name llm-lb -n http --protocol Tcp \
			--frontend-ip-name front --frontend-port 80 --backend-pool-name proxies --backend-port 4000 \
			--probe-name healthz --idle-timeout "$LB_IDLE_MINUTES" --enable-tcp-reset true -o none
		az network lb address-pool address add -g "$RG" --lb-name llm-lb --pool-name proxies \
			-n llm-proxy-1 --vnet corp-vnet --ip-address "$IP1" -o none
		az network lb address-pool address add -g "$RG" --lb-name llm-lb --pool-name proxies \
			-n llm-proxy-2 --vnet corp-vnet --ip-address "$IP2" -o none
	fi

	step "up. Next: SUBSCRIPTION=$SUB FRONT_DOOR=$FRONT_DOOR FIREWALL=$FIREWALL bash $0 test"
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
grep -q -- '-mtime +90 -delete' /etc/cron.d/consus-local-log-cleanup && echo cleanup-90-days
/usr/bin/azcopy --version | grep -q 'version 10.31.0$' && echo azcopy-pinned
EOF
	for vm in llm-proxy-1 llm-proxy-2; do
		out="$(on_vm "$vm" "$WORK/check-install.sh")"
		for want in active xfs consuslog cron-present cleanup-90-days azcopy-pinned; do
			grep -qx "$want" <<<"$out" && pass "$vm: $want" || fail "$vm: expected '$want'"
		done
	done

	if [ "$FRONT_DOOR" = gateway ]; then
		step "gateway: the public address must not answer"
		PUBLIC="$(az network public-ip show -g "$RG" -n llm-gateway-ip --query ipAddress -o tsv)"
		code="$(curl -sk -m 8 -o /dev/null -w '%{http_code}' "https://$PUBLIC/healthz" || true)"
		[ "$code" = 000 ] && pass "public address is closed" || fail "public address answered HTTP $code"
	fi

	step "client checks through the $FRONT_DOOR (about 3 minutes; LONG=1 adds 5)"
	echo "LONG=${LONG:-0} sh /opt/client-tests.sh $BASE_URL" >"$WORK/run-client.sh"
	out="$(on_vm test-vm "$WORK/run-client.sh")"
	grep -E '^(PASS|FAIL)' <<<"$out" || true
	grep -q '^FAIL' <<<"$out" && FAILED=1
	grep -q '^PASS' <<<"$out" || fail "client checks produced no result"

	IP1="$(az vm show -g "$RG" -n llm-proxy-1 -d --query privateIps -o tsv)"
	echo "curl -s -m 5 -o /dev/null -w '%{http_code}' http://$IP1:4000/healthz || true" >"$WORK/direct.sh"
	if [ "$FRONT_DOOR" = gateway ]; then
		step "proxy subnet accepts port 4000 from the gateway only"
		out="$(on_vm test-vm "$WORK/direct.sh")"
		grep -q 000 <<<"$out" && pass "direct access from another subnet is refused" || fail "proxy reachable around the gateway"
	else
		# With a load balancer the allowed clients can also reach a proxy
		# directly; what the rules must still stop is everyone else. The other
		# proxy is the nearest machine that is not an allowed client.
		step "proxy subnet accepts port 4000 from the named client range only"
		out="$(on_vm llm-proxy-2 "$WORK/direct.sh")"
		grep -q 000 <<<"$out" && pass "a machine outside the client range is refused" || fail "proxy reachable from outside the client range"
	fi

	step "each proxy stops in turn, mid-traffic (what an upgrade does)"
	# Both, one after the other, because a front door does not promise that any
	# particular proxy is holding a stream at a given moment: a load balancer
	# sends connections opened in the same instant to the same backend. Each
	# proxy records how long its stop took; a stop that took seconds waited for
	# streams, and that is the drain being exercised rather than assumed.
	#
	# All three machines act at set wall-clock times counted from START,
	# because a run-command can take anything from seconds to minutes to
	# begin. Calendar timers, not countdowns: a countdown timer on a proxy
	# was seen to fire over ten minutes late.
	START=$(($(date +%s) + 240))
	stop_later() { # <seconds after START to stop> <seconds after START to start>
		cat <<EOF
rm -f /tmp/drain-seconds
when() { date -u -d @\$(($START + \$1)) '+%F %T UTC'; }
systemd-run --on-calendar="\$(when $1)" --timer-property=AccuracySec=1s /bin/sh -c 'S=\$(date +%s); systemctl stop consus-local-log; echo \$(( \$(date +%s) - S )) >/tmp/drain-seconds'
systemd-run --on-calendar="\$(when $2)" --timer-property=AccuracySec=1s systemctl start consus-local-log
EOF
	}
	# Traffic begins at START with eight streams of 100 s. Proxy 1 stops 50 s
	# in. Eight more streams begin about 105 s in, while proxy 1 is down, so
	# every one of them goes to proxy 2, which stops 65 s later.
	stop_later 50 140 >"$WORK/stop-1.sh"
	stop_later 170 260 >"$WORK/stop-2.sh"
	on_vm llm-proxy-1 "$WORK/stop-1.sh" >/dev/null &
	on_vm llm-proxy-2 "$WORK/stop-2.sh" >/dev/null &
	cat >"$WORK/traffic.sh" <<EOF
sleep \$(($START - \$(date +%s)))
G=$BASE_URL
streams() { for i in 1 2 3 4 5 6 7 8; do ( curl -sk -N -m 200 "\$G/v1/sse?n=50&gap=2" | grep -c '^data:' >/tmp/stream\$1\$i ) & done; }
streams a
bad=0
for s in \$(seq 1 320); do
	[ "\$s" = 105 ] && streams b
	c=\$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "\$G/v1/echo" -d '{"model":"fabricated-model"}')
	[ "\$c" = 200 ] || bad=\$((bad + 1))
	sleep 1
done
wait
echo "failed=\$bad"
echo "complete=\$(cat /tmp/streama? /tmp/streamb? | grep -cx 50)"
EOF
	out="$(on_vm test-vm "$WORK/traffic.sh")"
	wait
	bad="$(sed -n 's/^failed=//p' <<<"$out")"
	complete="$(sed -n 's/^complete=//p' <<<"$out")"
	[ "$complete" = 16 ] && pass "all 16 streams finished across both stops" ||
		fail "streams were cut: only ${complete:-0} of 16 finished"
	echo 'cat /tmp/drain-seconds 2>/dev/null || echo none' >"$WORK/drain.sh"
	d1="$(on_vm llm-proxy-1 "$WORK/drain.sh" | grep -oE '^[0-9]+$' | tail -1 || true)"
	d2="$(on_vm llm-proxy-2 "$WORK/drain.sh" | grep -oE '^[0-9]+$' | tail -1 || true)"
	if [ "${d1:-0}" -ge 5 ] || [ "${d2:-0}" -ge 5 ]; then
		pass "a stopping proxy waited for its streams (stops took ${d1:-?} s and ${d2:-?} s)"
	else
		fail "neither stop had streams to wait for (${d1:-?} s, ${d2:-?} s); the drain was not exercised"
	fi
	# One request a second; a stopped backend takes new requests until the
	# health probe ejects it, a few seconds each time.
	[ "${bad:-999}" -le 30 ] && pass "$bad of 320 new requests failed while the $FRONT_DOOR noticed" ||
		fail "$bad of 320 new requests failed; the health probe is not ejecting a stopped backend"
	sleep 30 # let the second proxy come back before the next checks

	step "log shipping: lines and the service's own log reach the workspace"
	WSID="$(az monitor log-analytics workspace show -g "$RG" -n llm-logs --query customerId -o tsv)"
	MARK="verify-$(date +%s)"
	cat >"$WORK/mark.sh" <<EOF
for i in 1 2 3 4 5 6; do
	python3 -c "print('{\"model\":\"fabricated-model\",\"marker\":\"$MARK\",\"p\":\"' + 'x' * 300000 + '\"}')" |
		curl -sk -m 30 -o /dev/null $BASE_URL/v1/echo --data-binary @-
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

	step "archive: the nightly job, run now; its result reaches the workspace"
	# The two archive alerts, read from alerts.md so that the queries tested are
	# the queries published. The absence alert looks back 26 hours; with its
	# windows moved to the start of this step, it must list both proxies
	# before the runs below and neither after.
	kusto() { awk -v want="$1" '/^## /{on=/^## 5\./} on&&/^```kusto/{n++;p=(n==want);next} /^```/{p=0} p' "$DEPLOY/alerts.md"; }
	rows() { az monitor log-analytics query -w "$WSID" --analytics-query "$1" --query 'length(@)' -o tsv 2>/dev/null || echo error; }
	FAILURE_ALERT="$(kusto 1)"
	ABSENCE_ALERT="$(kusto 2)"
	SINCE="datetime($(date -u +%FT%TZ))" # so that a second test of one build sees only its own runs
	ABSENCE_NOW="$(sed "s/ago(26h)/$SINCE/g" <<<"$ABSENCE_ALERT")"
	[ "$(rows "$ABSENCE_ALERT")" = 0 ] && pass "the no-success alert query runs as published" || fail "the no-success alert query does not run"
	n="$(rows "$ABSENCE_NOW")"
	[ "$n" = 2 ] && pass "before any archive run, the no-success alert lists both proxies (agent heartbeat present)" ||
		fail "before any archive run, the no-success alert lists $n hosts, not 2"
	cat >"$WORK/archive.sh" <<'EOF'
cp "/var/log/consus/$(date -u +%F).jsonl" /var/log/consus/2000-01-01.jsonl   # a fabricated closed day
gzip -c /var/log/consus/2000-01-01.jsonl >/var/log/consus/2000-01-02.jsonl.gz   # and one already compressed
out="$(/usr/local/sbin/consus-local-log-archive)"
echo "exit=$?"
printf '%s\n' "$out" | grep -E 'Final Job Status|Copy Transfers Completed'
rm -f /var/log/consus/2000-01-01.jsonl /var/log/consus/2000-01-02.jsonl.gz
EOF
	for vm in llm-proxy-1 llm-proxy-2; do
		out="$(on_vm "$vm" "$WORK/archive.sh")"
		grep -q 'Final Job Status: Completed$' <<<"$out" && grep -q 'Copy Transfers Completed: 2$' <<<"$out" &&
			grep -qx 'exit=0' <<<"$out" && pass "$vm archived a closed day and a compressed one, skipped today's file, exited 0" ||
			fail "$vm archive: $(tr '\n' ' ' <<<"$out" | tail -c 400)"
	done
	# A failure must be as visible as a success. A copy of the job pointed at
	# a storage account that does not exist; the real job is left alone.
	cat >"$WORK/archive-fail.sh" <<'EOF'
sed "s|^URL=.*|URL='https://nosuchaccount$(date +%s).blob.core.usgovcloudapi.net/x'|" /usr/local/sbin/consus-local-log-archive >/tmp/archive-fail
sh /tmp/archive-fail >/dev/null
echo "exit=$?"
rm -f /tmp/archive-fail
EOF
	out="$(on_vm llm-proxy-1 "$WORK/archive-fail.sh")"
	grep -q '^exit=[1-9]' <<<"$out" && pass "an archive run that cannot reach storage exits non-zero" || fail "failed archive run: $out"
	n=0
	for try in $(seq 1 20); do # syslog lines take a few minutes to arrive
		sleep 30
		n="$(query "Syslog | where TimeGenerated > $SINCE | where ProcessName == 'consus-local-log-archive' and SeverityLevel == 'info' and SyslogMessage startswith 'archive ok: Final Job Status: Completed' | summarize n=dcount(Computer)")"
		f="$(rows "$FAILURE_ALERT | where TimeGenerated > $SINCE")"
		[ "${n:-0}" = 2 ] && [ "${f:-0}" != error ] && [ "${f:-0}" -gt 0 ] && break
	done
	[ "${n:-0}" = 2 ] && pass "both proxies' 'archive ok' lines reached Syslog (info, tag consus-local-log-archive)" ||
		fail "'archive ok' lines from $n of 2 proxies in Syslog"
	[ "${f:-0}" != error ] && [ "${f:-0}" -gt 0 ] && pass "the failure alert query finds the failed run ($f row)" ||
		fail "the failure alert query found ${f:-nothing}"
	n="$(rows "$ABSENCE_NOW")"
	[ "$n" = 0 ] && pass "after the runs, the no-success alert lists no host (Heartbeat and Syslog agree on Computer)" ||
		fail "after the runs, the no-success alert still lists $n hosts"

	step "a re-run keeps saved settings: custom port and retention, then an upgrade that passes only the version"
	# The guide's way to set non-default values: exports above install.sh in
	# the first-boot file. Then an upgrade as the guide describes it, then the
	# defaults put back. While the port is moved, the front door routes around
	# this proxy.
	{
		echo '#!/bin/sh'
		echo 'export LOCALLOG_RETAIN_DAYS=30 LOCALLOG_LISTEN=:4002'
		cat "$WORK/first-boot.sh"
		echo "grep -q -- '-mtime +30 -delete' /etc/cron.d/consus-local-log-cleanup && echo retain-30"
	} >"$WORK/rerun-custom.sh"
	{
		echo '#!/bin/sh'
		echo "export LOCALLOG_VERSION=$VERSION"
		cat "$DEPLOY/install.sh"
		echo "grep -q -- '-mtime +30 -delete' /etc/cron.d/consus-local-log-cleanup && echo retain-30"
		echo "grep -q 'LOCALLOG_UPSTREAM=$STUB_URL' /etc/systemd/system/consus-local-log.service.d/settings.conf && echo upstream-kept"
	} >"$WORK/rerun-upgrade.sh"
	{
		echo '#!/bin/sh'
		echo 'export LOCALLOG_RETAIN_DAYS=90 LOCALLOG_LISTEN=:4000'
		cat "$WORK/first-boot.sh"
		echo "grep -q -- '-mtime +90 -delete' /etc/cron.d/consus-local-log-cleanup && echo retain-90"
	} >"$WORK/rerun-defaults.sh"
	out="$(on_vm llm-proxy-1 "$WORK/rerun-custom.sh")"
	grep -q "$VERSION is running" <<<"$out" && grep -qx retain-30 <<<"$out" &&
		pass "first-boot file with LOCALLOG_LISTEN=:4002 and LOCALLOG_RETAIN_DAYS=30: serving on 4002, 30-day cleanup" ||
		fail "custom settings: $(tr '\n' ' ' <<<"$out" | tail -c 400)"
	out="$(on_vm llm-proxy-1 "$WORK/rerun-upgrade.sh")"
	grep -q "$VERSION is running" <<<"$out" && grep -qx retain-30 <<<"$out" && grep -qx upstream-kept <<<"$out" &&
		pass "upgrade passing only LOCALLOG_VERSION: health check found port 4002; retention and upstream kept" ||
		fail "upgrade with only the version: $(tr '\n' ' ' <<<"$out" | tail -c 400)"
	out="$(on_vm llm-proxy-1 "$WORK/rerun-defaults.sh")"
	grep -q "$VERSION is running" <<<"$out" && grep -qx retain-90 <<<"$out" &&
		pass "defaults restored: port 4000, 90-day cleanup" || fail "restoring defaults: $(tr '\n' ' ' <<<"$out" | tail -c 400)"

	step "egress: one request to the real gateway"
	cat >"$WORK/real.sh" <<'EOF'
curl -s -m 15 -o /dev/null -w '%{http_code}' https://api.consus.io/ || true
EOF
	code="$(on_vm llm-proxy-2 "$WORK/real.sh" | grep -oE '[0-9]{3}' | tail -1)"
	[ "${code:-000}" != 000 ] && pass "api.consus.io answers from the proxy subnet (HTTP $code)" || fail "no route to api.consus.io"

	if [ "$FIREWALL" = 1 ]; then
		# Everything above already crossed the firewall: first boot, log
		# shipping, the archive, the upstream. What is left is the refusal.
		step "firewall: a host not on the allow-list is refused, and the refusal is logged"
		echo "curl -s -m 30 -o /dev/null -w '%{http_code} %{time_total}' https://example.com/ || true" >"$WORK/denied.sh"
		out="$(on_vm llm-proxy-2 "$WORK/denied.sh" | grep -E '^[0-9]{3} ' | tail -1)"
		[ "${out%% *}" = 000 ] && pass "example.com is refused from the proxy subnet, in ${out#* } s" ||
			fail "example.com through the firewall: ${out:-no answer}"
		n=0
		for try in $(seq 1 20); do
			sleep 30
			n="$(query "AZFWApplicationRule | where Action == 'Deny' and Fqdn == 'example.com' | summarize n=count()")"
			[ "${n:-0}" -gt 0 ] && break
		done
		[ "${n:-0}" -gt 0 ] && pass "the firewall logged the refusal" || fail "no deny for example.com in AZFWApplicationRule"
		# Not checks, a record: everything the proxies tried that the list did
		# not allow. The guide's list is everything needed, not everything tried.
		echo "INFO  refused, as far back as this workspace's firewall log goes (application rules):"
		az monitor log-analytics query -w "$WSID" -o tsv --query '[].[Fqdn, n]' --analytics-query \
			"AZFWApplicationRule | where Action == 'Deny' | summarize n=count() by Fqdn | order by n desc" 2>/dev/null | sed 's/^/        /' || true
		echo "INFO  refused (network rules: anything not HTTP or HTTPS):"
		az monitor log-analytics query -w "$WSID" -o tsv --query '[].[Protocol, DestinationIp, DestinationPort, n]' --analytics-query \
			"AZFWNetworkRule | where Action == 'Deny' | summarize n=count() by Protocol, DestinationIp, DestinationPort | order by n desc" 2>/dev/null | sed 's/^/        /' || true
	fi

	echo
	[ "$FAILED" = 0 ] && echo "ALL CHECKS PASSED" || echo "SOME CHECKS FAILED"
	return "$FAILED"
}

down() {
	step "deleting resource group $RG"
	ours_or_absent
	if [ "$(az group exists -n "$RG")" != true ]; then echo "already gone"; rm -rf "$WORK"; return 0; fi
	az group delete -n "$RG" --yes
	rm -rf "$WORK"
}

case "${1:-}" in
	up) up ;;
	test) test_all ;;
	down) down ;;
	*) sed -n '2,34p' "$0"; exit 2 ;;
esac
