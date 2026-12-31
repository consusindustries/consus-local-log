#!/bin/bash
# Builds the deployment in deploy/azure-government.html with one command, in a
# resource group and virtual network you already have. It asks a few
# questions, shows you the plan, and creates nothing until you type yes.
#
#   az cloud set --name AzureUSGovernment && az login
#   bash deploy.sh
#
# The two choices that matter:
#
#   VMS         2: an upgrade or a failed host does not stop anyone's tools.
#               1: works, and costs less, but every upgrade is an outage. Run
#               this again with VMS=2 later to add the second.
#   FRONT_DOOR  gateway: an Application Gateway, so prompts travel your
#               network over HTTPS. Needs a certificate. Recommended.
#               load-balancer: quicker and cheaper, but API keys and prompts
#               cross your network unencrypted, and tools that insist on
#               https:// will refuse the address.
#
# Every question can be answered in advance with an environment variable of
# the same name, for example VMS=2 FRONT_DOOR=gateway bash deploy.sh:
#
#   RG, VNET             your resource group and virtual network
#   VNET_RG              the network's resource group, if it is not RG
#   PROXY_SUBNET         subnet for the VMs, for nothing else. Created if it
#   PROXY_CIDR           does not exist, with this address range.
#   GATEWAY_SUBNET       (gateway) a second, separate subnet, the same way;
#   GATEWAY_CIDR         a /24 is Azure's advice
#   TLS_NAME             (gateway) the name your people will use, such as
#                        llm.internal.example.com
#   CERT_FILE            (gateway) a .pfx certificate for that name, or
#   CERT_PASSWORD        self-signed to make one for a test
#   CLIENT_CIDRS         (load-balancer) address ranges your tools call from,
#                        separated by spaces
#   WAY_OUT              nat: create a NAT gateway, which has a public address,
#                        for the VMs' outbound traffic. existing: create none;
#                        your network already gives the proxy subnet a way to
#                        the addresses in step 10 of the guide. If that takes
#                        a route table, create the subnet with it first. Not
#                        asked when the subnet has a NAT gateway or route table.
#   SHIP_LOGS            yes: also send the log to a new Log Analytics
#                        workspace, to search it and to run the alerts, which
#                        all query it. no: the log lives on the VMs and in the
#                        storage account only, and nothing can alert you
#
# Not asked, only read:
#
#   VM_SIZE              default Standard_D2as_v6
#   LOG_DISK_GB          default 256, per VM
#   LOCALLOG_RETAIN_DAYS days a VM keeps its own copy, default 90. Nothing
#                        here ever deletes from the storage account.
#   ZONES                "1 2" puts the VMs in different availability zones,
#                        where the region has them
#   YES=1                do not ask for confirmation
#
# Needs: bash, the Azure CLI signed in as someone who can create resources
# and assign roles (Owner, or Contributor plus User Access Administrator),
# and git unless this file is run from inside a checkout. Azure Cloud Shell
# has all three. Safe to run again after a failure: it keeps what exists.
#
# What it does not do: DNS, alerts, and locking the exits (steps 7, 9 and 10
# of the guide). It says so again at the end.
set -euo pipefail

VERSION="${LOCALLOG_VERSION:-v1.0.1}"
VM_SIZE="${VM_SIZE:-Standard_D2as_v6}"
LOG_DISK_GB="${LOG_DISK_GB:-256}"
RETAIN="${LOCALLOG_RETAIN_DAYS:-90}"
TAGS="purpose=consus-local-log"
export AZURE_CORE_ONLY_SHOW_ERRORS=true

step() { printf '\n== %s\n' "$*"; }
die() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
# exists <az show command>: true if Azure has it.
exists() { az "$@" -o none 2>/dev/null; }

# ask VARIABLE "question" [default]: keep a value that is already set, else
# ask, else (nobody at the keyboard) take the default or stop.
ask() {
	[ -z "${!1:-}" ] || return 0
	local answer=""
	if [ -t 0 ]; then
		read -r -p "$2${3:+ [$3]}: " answer
	elif [ -z "${3:-}" ]; then
		die "set $1 ($2)"
	fi
	answer="${answer:-${3:-}}"
	[ -n "$answer" ] || die "$1 is needed ($2)"
	printf -v "$1" '%s' "$answer"
}
one_of() { # VARIABLE allowed...
	local name="$1" ok
	shift
	for ok in "$@"; do [ "${!name}" != "$ok" ] || return 0; done
	die "$name is '${!name}'; it must be one of: $*"
}

# --- Questions -------------------------------------------------------------

command -v az >/dev/null || die "the Azure CLI (az) is not installed; Azure Cloud Shell has it"
SUB_NAME="$(az account show --query name -o tsv 2>/dev/null)" || die "not signed in; run: az cloud set --name AzureUSGovernment && az login"
CLOUD="$(az cloud show --query name -o tsv)"
[ "$CLOUD" = AzureUSGovernment ] || [ "${ALLOW_OTHER_CLOUD:-}" = 1 ] ||
	die "signed in to $CLOUD, not AzureUSGovernment. The log holds every prompt, so where it lives matters. To go ahead anyway: ALLOW_OTHER_CLOUD=1"

ask RG "Resource group"
exists group show -n "$RG" || die "no resource group '$RG' in subscription '$SUB_NAME'"
ask VNET "Virtual network"
VNET_RG="${VNET_RG:-$RG}"
exists network vnet show -g "$VNET_RG" -n "$VNET" ||
	die "no virtual network '$VNET' in resource group '$VNET_RG' (set VNET_RG if it lives in another group)"
# The VMs must be in the network's region, whatever the group's own region is.
LOCATION="$(az network vnet show -g "$VNET_RG" -n "$VNET" --query location -o tsv)"
VNET_ID="$(az network vnet show -g "$VNET_RG" -n "$VNET" --query id -o tsv)"

ask VMS "How many VMs, 1 or 2 (2 is recommended)" 2
one_of VMS 1 2
ask FRONT_DOOR "Front door, gateway (HTTPS, recommended) or load-balancer (no HTTPS)" gateway
one_of FRONT_DOOR gateway load-balancer

echo
echo "Network $VNET: $(az network vnet show -g "$VNET_RG" -n "$VNET" --query 'join(`, `, addressSpace.addressPrefixes)' -o tsv). Its subnets now:"
az network vnet subnet list -g "$VNET_RG" --vnet-name "$VNET" \
	--query "[].[name, addressPrefix || addressPrefixes[0]]" -o tsv | awk '{ printf "  %-20s %s\n", $1, $2 }'
echo

# free_range [TAKEN]: print the first unused address range in the network, a
# /24 if there is one, else a /26. Prints nothing if it finds neither.
to_number() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(((a << 24) + (b << 16) + (c << 8) + d)); }
free_range() {
	local spaces used size step space start end at u from to
	spaces="$(az network vnet show -g "$VNET_RG" -n "$VNET" --query 'addressSpace.addressPrefixes[]' -o tsv | grep -v : || true)"
	used="$({
		az network vnet subnet list -g "$VNET_RG" --vnet-name "$VNET" --query '[].addressPrefix' -o tsv
		az network vnet subnet list -g "$VNET_RG" --vnet-name "$VNET" --query '[].addressPrefixes[]' -o tsv
		echo "${1:-}"
	} | grep '^[0-9.]*/[0-9]*$' | sort -u || true)"
	for size in 24 26; do
		step=$((1 << (32 - size)))
		for space in $spaces; do
			[ "${space#*/}" -le "$size" ] || continue
			start="$(to_number "${space%/*}")"
			end=$((start + (1 << (32 - ${space#*/}))))
			at=$start
			while [ "$at" -lt "$end" ]; do
				for u in $used; do
					from="$(to_number "${u%/*}")"
					to=$((from + (1 << (32 - ${u#*/}))))
					# Overlaps this one: carry on from the end of it.
					if [ "$at" -lt "$to" ] && [ "$from" -lt $((at + step)) ]; then
						at=$(((to + step - 1) / step * step))
						continue 2
					fi
				done
				echo "$((at >> 24 & 255)).$((at >> 16 & 255)).$((at >> 8 & 255)).$((at & 255))/$size"
				return 0
			done
		done
	done
}

subnet() { az network vnet subnet "$1" -g "$VNET_RG" --vnet-name "$VNET" -n "$2" "${@:3}"; }
# check_subnet NAME CIDR-VARIABLE NSG: an existing subnet must be ours alone,
# because the rules set below would cut off anything else in it. For one that
# does not exist yet, find out its address range.
check_subnet() {
	local other nsg
	if ! exists network vnet subnet show -g "$VNET_RG" --vnet-name "$VNET" -n "$1"; then
		[ -n "${!2:-}" ] || ask "$2" "Subnet $1 does not exist yet. Address range to create it with" "$(free_range "${PROXY_CIDR:-}")"
		return 0
	fi
	other="$(subnet show "$1" --query 'ipConfigurations[].id' -o tsv | grep -v -i -e '/llm-proxy-[12]' -e '/llm-lb/' -e '/llm-gateway/' || true)"
	[ -z "$other" ] || die "subnet $1 already has something else in it:
$other
Name a different subnet, or a new one to have it created."
	nsg="$(subnet show "$1" --query networkSecurityGroup.id -o tsv)"
	case "$nsg" in
		"" | */"$3") ;;
		*) die "subnet $1 already has its own network security group: $nsg
This script would replace it. Name a different subnet, or a new one to have it created." ;;
	esac
	printf -v "$2" '%s' "$(subnet show "$1" --query 'addressPrefix || addressPrefixes[0]' -o tsv)"
}

ask PROXY_SUBNET "Subnet for the proxy VMs (existing and empty, or a new name)" proxy
check_subnet "$PROXY_SUBNET" PROXY_CIDR proxy-nsg
if [ "$FRONT_DOOR" = gateway ]; then
	! exists network lb show -g "$RG" -n llm-lb || die "$RG already has the load balancer front door; use FRONT_DOOR=load-balancer"
	ask GATEWAY_SUBNET "Subnet for the Application Gateway (a different one)" gateway
	[ "$GATEWAY_SUBNET" != "$PROXY_SUBNET" ] || die "the gateway needs a subnet of its own"
	check_subnet "$GATEWAY_SUBNET" GATEWAY_CIDR gateway-nsg
	ask TLS_NAME "Name your people will use, such as llm.internal.example.com"
	if ! exists network application-gateway show -g "$RG" -n llm-gateway; then
		ask CERT_FILE "Certificate for $TLS_NAME: path to a .pfx file, or self-signed for a test"
		if [ "$CERT_FILE" != self-signed ]; then
			[ -f "$CERT_FILE" ] || die "no file at $CERT_FILE"
			if [ -z "${CERT_PASSWORD+set}" ]; then
				[ -t 0 ] || die "set CERT_PASSWORD"
				read -r -s -p "Password of $CERT_FILE: " CERT_PASSWORD
				echo
			fi
		fi
	fi
else
	! exists network application-gateway show -g "$RG" -n llm-gateway || die "$RG already has the Application Gateway front door; use FRONT_DOOR=gateway"
	ask CLIENT_CIDRS "Address ranges your tools call from, separated by spaces"
	read -r -a CLIENTS <<<"$CLIENT_CIDRS"
	for c in "${CLIENTS[@]}"; do
		case "$c" in
			0.0.0.0/0 | '*' | [Ii]nternet) die "CLIENT_CIDRS must name your own ranges: the proxy has no sign-in of its own" ;;
			[0-9]*.*.*.*) ;;
			*) die "'$c' is not an address range such as 10.0.0.0/16" ;;
		esac
	done
fi
ask SHIP_LOGS "Also copy the log to a Log Analytics workspace, for search and alerts (yes or no)" yes
one_of SHIP_LOGS yes no

# The front door's fixed private address: the tenth in its subnet. Azure
# keeps the first four and hands out the rest from the bottom.
FRONT_CIDR="$PROXY_CIDR"
[ "$FRONT_DOOR" = load-balancer ] || FRONT_CIDR="$GATEWAY_CIDR"
NETWORK="${FRONT_CIDR%/*}"
FRONT_IP="${FRONT_IP:-${NETWORK%.*}.$((${NETWORK##*.} + 10))}"

PROXIES="llm-proxy-1"
[ "$VMS" = 1 ] || PROXIES="llm-proxy-1 llm-proxy-2"
NEW_VMS=0
for vm in $PROXIES; do exists vm show -g "$RG" -n "$vm" || NEW_VMS=$((NEW_VMS + 1)); done

# Government subscriptions often cannot launch a given size, and Azure only
# says so minutes into the build. Ask first.
if [ "$NEW_VMS" -gt 0 ]; then
	FAMILY="$(az vm list-skus -l "$LOCATION" --size "$VM_SIZE" --query "[?name=='$VM_SIZE' && !restrictions[0]].family | [0]" -o tsv)"
	[ -n "$FAMILY" ] || die "this subscription cannot launch $VM_SIZE in $LOCATION. List the sizes it can, pick one with 2 vCPUs and 8 GB, and set VM_SIZE:
  az vm list-skus -l $LOCATION --size Standard_D2 --query \"[?!restrictions[0]].name\" -o tsv"
	FREE="$(az vm list-usage -l "$LOCATION" --query "[?name.value=='$FAMILY'].[limit, currentValue]" -o tsv | awk '{ print $1 - $2 }')"
	[ -z "$FREE" ] || [ "$FREE" -ge $((NEW_VMS * 2)) ] ||
		die "not enough quota for $NEW_VMS x $VM_SIZE in $LOCATION: $FREE vCPUs of $FAMILY left. Ask Azure for more, or set VM_SIZE to a size from another family"
fi

# The VMs need a way out to the internet. One that is there is left alone. A
# new one is a public address in someone's network, so it is never assumed:
# there is no default, and an unattended run has to say.
MAKE_NAT=no
if ! exists network vnet subnet show -g "$VNET_RG" --vnet-name "$VNET" -n "$PROXY_SUBNET" ||
	[ -z "$(subnet show "$PROXY_SUBNET" --query '[natGateway.id, routeTable.id][?@]' -o tsv)" ]; then
	[ -n "${WAY_OUT:-}" ] || echo "
The proxies must reach Consus and a few other addresses on the internet.
  nat       create a NAT gateway with a public address, outbound only
  existing  create nothing; your network already routes this subnet out,
            for example through your own firewall"
	ask WAY_OUT "Way out, nat or existing"
	one_of WAY_OUT nat existing
	[ "$WAY_OUT" = existing ] || MAKE_NAT=yes
fi

# --- Plan ------------------------------------------------------------------

# What an earlier run already built.
KEPT=""
for vm in $PROXIES; do ! exists vm show -g "$RG" -n "$vm" || KEPT="$KEPT $vm"; done
! exists network application-gateway show -g "$RG" -n llm-gateway || KEPT="$KEPT llm-gateway"
! exists network lb show -g "$RG" -n llm-lb || KEPT="$KEPT llm-lb"

# List prices for US Gov Arizona, December 2026, in dollars a month: 127 for a
# default VM and its disks, 46 for the NAT gateway and its address, 333 for
# the Application Gateway and its address, 23 for the load balancer.
COST=""
if [ "$VM_SIZE" = Standard_D2as_v6 ] && [ "$LOG_DISK_GB" = 256 ]; then
	COST=$((VMS * 127 + 23))
	[ "$FRONT_DOOR" = load-balancer ] || COST=$((VMS * 127 + 333))
	if [ "$MAKE_NAT" = yes ] || exists network nat gateway show -g "$RG" -n llm-proxy-nat; then COST=$((COST + 46)); fi
fi

if [ -z "$KEPT" ]; then
	printf '\nThis will create, in %s:\n' "$CLOUD"
else
	printf '\nAn earlier run already built:%s. Those are kept as they are, not\ncreated twice. This will finish the setup, in %s:\n' "$KEPT" "$CLOUD"
fi
cat <<PLAN

  subscription    $SUB_NAME
  resource group  $RG ($LOCATION)
  proxies         $VMS x $VM_SIZE, Ubuntu 24.04, ${LOG_DISK_GB} GB log disk each, no public address
                  in subnet $PROXY_SUBNET ($PROXY_CIDR), consus-local-log $VERSION
  way out         $([ "$MAKE_NAT" = yes ] && echo "a new NAT gateway with one public address, outbound only" || echo "your network's own; it must reach the addresses in step 10 of the guide")
PLAN
if [ "$FRONT_DOOR" = gateway ]; then
	echo "  front door      Application Gateway, HTTPS, private address $FRONT_IP"
	echo "                  in subnet $GATEWAY_SUBNET ($GATEWAY_CIDR). Azure also gives it a public"
	echo "                  address, which is closed: nothing listens on it"
else
	echo "  front door      internal load balancer, NOT encrypted, private address $FRONT_IP"
	echo "                  open to $CLIENT_CIDRS"
fi
cat <<PLAN
  the log         each VM keeps $RETAIN days (off: forever); every night a copy goes to a
                  private storage account, which nothing here deletes from
  search          $([ "$SHIP_LOGS" = yes ] && echo "a Log Analytics workspace gets a copy; its price per GB is not in the cost below" || echo "none (SHIP_LOGS=no)")
  cost            $([ -n "$COST" ] && echo "roughly \$$COST a month at Azure's December 2026 list prices, plus storage" || echo "depends on the VM size and disk you chose;")
                  $([ -n "$COST" ] && echo "and traffic. Your prices may differ:" || echo "see") https://azure.microsoft.com/pricing/calculator
                  You pay for as long as it exists, whether or not anyone uses it.
PLAN
if [ "${YES:-}" != 1 ]; then
	[ -t 0 ] || die "nobody to confirm; set YES=1"
	read -r -p "Type yes to build it: " answer
	[ "$answer" = yes ] || die "nothing was created"
fi
cat <<'WAIT'

About 30 minutes, with long quiet stretches. Do not refresh or close this
page. If it does get cut off, nothing is lost: run this script again with the
same answers and it carries on.
WAIT

# --- Build -----------------------------------------------------------------

umask 077
WORK="$(mktemp -d)"
finish() {
	local rc=$?
	rm -rf "$WORK"
	[ "$rc" = 0 ] || printf '\nNOT FINISHED. What was built is still there; fix the cause above and run this again.\n' >&2
}
trap finish EXIT

# The install files: from the checkout this script sits in, or the release.
DEPLOY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ ! -f "$DEPLOY/install.sh" ] || [ ! -f "$DEPLOY/azure/first-boot-archive.sh" ]; then
	step "install files from release $VERSION"
	git -c advice.detachedHead=false clone -q --depth 1 --branch "$VERSION" \
		https://github.com/consusindustries/consus-local-log "$WORK/release" 2>"$WORK/clone-error" ||
		die "could not fetch release $VERSION from github.com: $(cat "$WORK/clone-error")"
	DEPLOY="$WORK/release/deploy"
fi

step "resource providers"
for p in Microsoft.Compute Microsoft.Network Microsoft.Storage Microsoft.Insights; do
	az provider register -n "$p" --wait
done
[ "$SHIP_LOGS" = no ] || az provider register -n Microsoft.OperationalInsights --wait

step "network: one door in, one way out"
rule() { # NSG NAME PRIORITY ACCESS PROTOCOL PORTS SOURCE...
	az network nsg rule create -g "$RG" --nsg-name "$1" -n "$2" --priority "$3" --direction Inbound \
		--access "$4" --protocol "$5" --destination-port-ranges "$6" --source-address-prefixes "${@:7}" -o none
}
exists network nsg show -g "$RG" -n proxy-nsg ||
	az network nsg create -g "$RG" -n proxy-nsg -l "$LOCATION" --tags $TAGS -o none
if [ "$FRONT_DOOR" = gateway ]; then
	rule proxy-nsg from-gateway 100 Allow Tcp 4000 "$GATEWAY_CIDR"
else
	rule proxy-nsg from-load-balancer-probe 100 Allow Tcp 4000 AzureLoadBalancer
	rule proxy-nsg from-clients 110 Allow Tcp 4000 "${CLIENTS[@]}"
fi
rule proxy-nsg deny-rest-of-network 4000 Deny '*' '*' VirtualNetwork
exists network vnet subnet show -g "$VNET_RG" --vnet-name "$VNET" -n "$PROXY_SUBNET" ||
	subnet create "$PROXY_SUBNET" --address-prefix "$PROXY_CIDR" -o none
# Looked up on its own line so that a failed lookup stops the script here:
# an empty value in the update would take the rules off the subnet.
NSG_ID="$(az network nsg show -g "$RG" -n proxy-nsg --query id -o tsv)"
subnet update "$PROXY_SUBNET" --network-security-group "$NSG_ID" -o none
if [ "$MAKE_NAT" = yes ]; then
	exists network public-ip show -g "$RG" -n llm-proxy-nat-ip ||
		az network public-ip create -g "$RG" -n llm-proxy-nat-ip -l "$LOCATION" --sku Standard --tags $TAGS -o none
	exists network nat gateway show -g "$RG" -n llm-proxy-nat ||
		az network nat gateway create -g "$RG" -n llm-proxy-nat -l "$LOCATION" --public-ip-addresses llm-proxy-nat-ip --tags $TAGS -o none
	NAT_ID="$(az network nat gateway show -g "$RG" -n llm-proxy-nat --query id -o tsv)"
	subnet update "$PROXY_SUBNET" --nat-gateway "$NAT_ID" -o none
fi
if [ "$FRONT_DOOR" = gateway ]; then
	# Azure makes this gateway carry a public address. It gets no listener,
	# and these rules keep it dark; they go on before the gateway exists.
	exists network nsg show -g "$RG" -n gateway-nsg ||
		az network nsg create -g "$RG" -n gateway-nsg -l "$LOCATION" --tags $TAGS -o none
	rule gateway-nsg gateway-manager 100 Allow Tcp 65200-65535 GatewayManager
	exists network vnet subnet show -g "$VNET_RG" --vnet-name "$VNET" -n "$GATEWAY_SUBNET" ||
		subnet create "$GATEWAY_SUBNET" --address-prefix "$GATEWAY_CIDR" -o none
	NSG_ID="$(az network nsg show -g "$RG" -n gateway-nsg --query id -o tsv)"
	subnet update "$GATEWAY_SUBNET" --network-security-group "$NSG_ID" -o none
fi

step "storage account for the nightly archive"
# Its name must be unique across Azure, so it is random; the tag is how a
# second run finds it again.
STORAGE="$(az storage account list -g "$RG" --query "[?tags.purpose=='consus-local-log'].name | [0]" -o tsv)"
if [ -z "$STORAGE" ]; then
	STORAGE="locallog$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')"
	az storage account create -g "$RG" -n "$STORAGE" -l "$LOCATION" --sku Standard_GRS \
		--allow-blob-public-access false --min-tls-version TLS1_2 --tags $TAGS -o none
fi
exists storage container-rm show -g "$RG" --storage-account "$STORAGE" -n consus-local-log ||
	az storage container-rm create -g "$RG" --storage-account "$STORAGE" -n consus-local-log -o none
BLOB="$(az storage account show -g "$RG" -n "$STORAGE" --query primaryEndpoints.blob -o tsv)"
STORAGE_ID="$(az storage account show -g "$RG" -n "$STORAGE" --query id -o tsv)"
echo "$STORAGE"

step "proxies: each installs itself on first boot"
{
	echo '#!/bin/sh'
	echo "export LOCALLOG_VERSION='$VERSION'"
	echo 'export LOCALLOG_LOG_DEVICE=/dev/disk/azure/data/by-lun/0'
	echo "export LOCALLOG_RETAIN_DAYS='$RETAIN'"
	echo "export LOCALLOG_ARCHIVE_URL='${BLOB}consus-local-log'"
	cat "$DEPLOY/install.sh" "$DEPLOY/azure/first-boot-archive.sh"
} >"$WORK/first-boot.sh"
SUBNET_ID="$(subnet show "$PROXY_SUBNET" --query id -o tsv)"
set -- ${ZONES:-}
for vm in $PROXIES; do
	if ! exists vm show -g "$RG" -n "$vm"; then
		echo "$vm: creating"
		az vm create -g "$RG" -n "$vm" -l "$LOCATION" --image Ubuntu2404 --size "$VM_SIZE" ${1:+--zone "$1"} \
			--subnet "$SUBNET_ID" --public-ip-address "" --nsg "" \
			--data-disk-sizes-gb "$LOG_DISK_GB" --assign-identity '[system]' \
			--admin-username azureuser --generate-ssh-keys \
			--custom-data "$WORK/first-boot.sh" --tags $TAGS -o none
	fi
	[ $# = 0 ] || shift
	az role assignment create --role "Storage Blob Data Contributor" \
		--assignee-object-id "$(az vm show -g "$RG" -n "$vm" --query identity.principalId -o tsv)" \
		--assignee-principal-type ServicePrincipal --scope "$STORAGE_ID" -o none ||
		die "$vm is built but may not write to the archive: you need the right to assign roles (Owner or User Access Administrator) on $RG. Get it, then run this again."
done

# Asked of the VM itself: is the service up, can it reach Consus, and did
# the archive step, the last thing first boot does, finish?
cat >"$WORK/check.sh" <<'CHECK_EOF'
cloud-init status --wait >/dev/null 2>&1
for i in $(seq 30); do
	curl -s -m 5 http://127.0.0.1:4000/healthz | grep '"upstream_ok":true' && break
	sleep 2
done
[ -f /etc/cron.d/consus-local-log-archive ] && echo archive-scheduled
grep 'consus-local-log install:' /var/log/cloud-init-output.log | tail -n 3
CHECK_EOF
IPS=""
for vm in $PROXIES; do
	echo "$vm: waiting for its install to finish"
	out="$(az vm run-command invoke -g "$RG" -n "$vm" --command-id RunShellScript \
		--scripts @"$WORK/check.sh" --query 'value[0].message' -o tsv)"
	case "$out" in
		*'"upstream_ok":true'*archive-scheduled*) echo "$vm: serving, reaches Consus, archive scheduled" ;;
		*) die "$vm did not come up cleanly. It said:
$out
The usual cause is no route out from subnet $PROXY_SUBNET to the addresses in step 10 of the guide. An install that failed is not retried by running this again: delete $vm and its disks first." ;;
	esac
	IPS="$IPS $(az vm show -g "$RG" -n "$vm" -d --query privateIps -o tsv)"
done

if [ "$FRONT_DOOR" = gateway ]; then
	if ! exists network application-gateway show -g "$RG" -n llm-gateway; then
		step "Application Gateway (about ten minutes)"
		if [ "$CERT_FILE" = self-signed ]; then
			CERT_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
			CERT_FILE="$WORK/tls.pfx"
			openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj "/CN=$TLS_NAME" \
				-addext "subjectAltName=DNS:$TLS_NAME" -keyout "$WORK/tls.key" -out "$WORK/tls.crt" 2>/dev/null
			openssl pkcs12 -export -inkey "$WORK/tls.key" -in "$WORK/tls.crt" -out "$CERT_FILE" -passout "pass:$CERT_PASSWORD"
			cp "$WORK/tls.crt" ./consus-local-log-test.crt
			SELF_SIGNED=1
		fi
		exists network public-ip show -g "$RG" -n llm-gateway-ip ||
			az network public-ip create -g "$RG" -n llm-gateway-ip -l "$LOCATION" --sku Standard --tags $TAGS -o none
		az network application-gateway create -g "$RG" -n llm-gateway -l "$LOCATION" --sku Standard_v2 --capacity 2 \
			--subnet "$(subnet show "$GATEWAY_SUBNET" --query id -o tsv)" \
			--public-ip-address llm-gateway-ip --private-ip-address "$FRONT_IP" \
			--frontend-port 443 --cert-file "$CERT_FILE" --cert-password "$CERT_PASSWORD" \
			--http-settings-port 4000 --http-settings-protocol Http \
			--servers $IPS --priority 100 --tags $TAGS -o none
	fi
	step "Application Gateway: the settings its defaults get wrong"
	# Always applied, so that a run interrupted here is finished by the next.
	# In order: off the public address; a health check the proxy answers
	# itself; no 504 for a slow answer; streams delivered as they are written.
	az network application-gateway http-listener update -g "$RG" --gateway-name llm-gateway \
		-n appGatewayHttpListener --frontend-ip appGatewayPrivateFrontendIP -o none
	az network application-gateway probe create -g "$RG" --gateway-name llm-gateway -n healthz \
		--protocol Http --host 127.0.0.1 --path /healthz --interval 5 --timeout 5 --threshold 2 -o none
	az network application-gateway http-settings update -g "$RG" --gateway-name llm-gateway \
		-n appGatewayBackendHttpSettings --timeout 3600 --probe healthz -o none
	az network application-gateway update -g "$RG" -n llm-gateway -o none \
		--set 'globalConfiguration={"enableRequestBuffering":false,"enableResponseBuffering":false}'
	az network application-gateway address-pool update -g "$RG" --gateway-name llm-gateway \
		-n appGatewayBackendPool --servers $IPS -o none
	FRONT_IP="$(az network application-gateway show -g "$RG" -n llm-gateway \
		--query "frontendIPConfigurations[?name=='appGatewayPrivateFrontendIP'].privateIPAddress | [0]" -o tsv)"
	ADDRESS="https://$TLS_NAME"
else
	step "internal load balancer"
	exists network lb show -g "$RG" -n llm-lb ||
		az network lb create -g "$RG" -n llm-lb -l "$LOCATION" --sku Standard --subnet "$SUBNET_ID" \
			--frontend-ip-name front --private-ip-address "$FRONT_IP" --backend-pool-name proxies --tags $TAGS -o none
	az network lb probe create -g "$RG" --lb-name llm-lb -n healthz \
		--protocol Http --port 4000 --path /healthz --interval 5 --probe-threshold 2 -o none
	az network lb rule create -g "$RG" --lb-name llm-lb -n http --protocol Tcp \
		--frontend-ip-name front --frontend-port 80 --backend-pool-name proxies --backend-port 4000 \
		--probe-name healthz --idle-timeout 30 --enable-tcp-reset true -o none
	set -- $IPS
	for vm in $PROXIES; do
		az network lb address-pool address add -g "$RG" --lb-name llm-lb --pool-name proxies \
			-n "$vm" --vnet "$VNET_ID" --ip-address "$1" -o none
		shift
	done
	FRONT_IP="$(az network lb show -g "$RG" -n llm-lb --query 'frontendIPConfigurations[0].privateIPAddress' -o tsv)"
	ADDRESS="http://$FRONT_IP"
fi

if [ "$SHIP_LOGS" = yes ]; then
	step "log search: workspace, table, collection rule, an agent on each VM"
	exists monitor log-analytics workspace show -g "$RG" -n llm-logs ||
		az monitor log-analytics workspace create -g "$RG" -n llm-logs -l "$LOCATION" --tags $TAGS -o none
	WORKSPACE="$(az monitor log-analytics workspace show -g "$RG" -n llm-logs --query id -o tsv)"
	TABLE="$WORKSPACE/tables/ConsusLocalLog_CL?api-version=2022-10-01"
	az rest --method put --url "$TABLE" --body @"$DEPLOY/azure/log-table.json" -o none
	# The rule is refused until the table has finished being created.
	for try in $(seq 30); do
		[ "$(az rest --method get --url "$TABLE" --query properties.provisioningState -o tsv 2>/dev/null || true)" != Succeeded ] || break
		sleep 10
	done
	sed -e "s|__WORKSPACE_ID__|$WORKSPACE|" -e "s|__LOCATION__|$LOCATION|" \
		"$DEPLOY/azure/collection-rule.json" >"$WORK/collection-rule.json"
	RULE="$(az group show -n "$RG" --query id -o tsv)/providers/Microsoft.Insights/dataCollectionRules/consus-local-log"
	for try in 1 2 3 4 5; do
		az rest --method put --url "$RULE?api-version=2023-03-11" --body @"$WORK/collection-rule.json" -o none 2>"$WORK/rule-error" && break
		[ "$try" != 5 ] || die "the collection rule was refused: $(cat "$WORK/rule-error")"
		sleep 30
	done
	for vm in $PROXIES; do
		VM_ID="$(az vm show -g "$RG" -n "$vm" --query id -o tsv)"
		# Not "az vm extension set": a current CLI makes it ask for an API
		# version that Azure Government does not have yet, and it fails.
		AGENT="$VM_ID/extensions/AzureMonitorLinuxAgent?api-version=2024-07-01"
		az rest --method put --url "$AGENT" -o none --body "{\"location\":\"$LOCATION\",\"properties\":{\"publisher\":\"Microsoft.Azure.Monitor\",\"type\":\"AzureMonitorLinuxAgent\",\"typeHandlerVersion\":\"1.21\",\"autoUpgradeMinorVersion\":true,\"enableAutomaticUpgrade\":true}}"
		echo "$vm: installing the log agent"
		state=""
		for try in $(seq 60); do
			state="$(az rest --method get --url "$AGENT" --query properties.provisioningState -o tsv 2>/dev/null || true)"
			case "$state" in Succeeded | Failed) break ;; esac
			sleep 10
		done
		[ "$state" = Succeeded ] || die "the log agent did not install on $vm (state: ${state:-unknown}). The proxy itself is working and logging."
		az rest --method put -o none --body "{\"properties\":{\"dataCollectionRuleId\":\"$RULE\"}}" \
			--url "$VM_ID/providers/Microsoft.Insights/dataCollectionRuleAssociations/consus-local-log?api-version=2023-03-11"
	done
fi

# --- What is left ----------------------------------------------------------

cat <<DONE

== Built.

  Address for your tools   $ADDRESS
  Its private IP           $FRONT_IP
  Archive                  storage account $STORAGE, container consus-local-log

Left for you, in this order:

DONE
if [ "$FRONT_DOOR" = gateway ]; then
	echo "  1. DNS: point $TLS_NAME at $FRONT_IP, wherever your people's machines look names up."
	[ -z "${SELF_SIGNED:-}" ] || echo "     The certificate is self-signed: machines must trust ./consus-local-log-test.crt, or every tool will refuse it. Replace it before real use."
else
	echo "  1. Nothing is encrypted between your tools and $FRONT_IP. Check that is acceptable."
fi
cat <<DONE
  2. Reach: the address is private. Your people's machines need a route into $VNET
     (VPN, ExpressRoute or peering). From one of them:
       curl $ADDRESS/healthz
     A good answer contains "upstream_ok":true and "log_misses":0
  3. Point your tools at $ADDRESS instead of https://api.consus.io
  4. See a request in the log:
       az vm run-command invoke -g $RG -n llm-proxy-1 --command-id RunShellScript \\
         --scripts 'tail -qn1 /var/log/consus/*.jsonl | cut -c1-300' --query 'value[0].message' -o tsv
  5. Alerts: $([ "$SHIP_LOGS" = yes ] && echo "step 9 of deploy/azure-government.html. Until they are set, nothing tells
     you that logging or the nightly archive has stopped." || echo "none are possible yet. They all search Log Analytics, so nothing tells you
     that logging or the nightly archive has stopped. To fix that, run this again
     with SHIP_LOGS=yes, then do step 9 of deploy/azure-government.html.")
  6. Close the ways around the proxy: step 10 of the same guide. Until your network blocks api.consus.io from
     everywhere except subnet $PROXY_SUBNET, a tool set up differently goes unlogged.
DONE
