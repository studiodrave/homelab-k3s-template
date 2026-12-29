#!/bin/bash
# Renders the OpenWrt config for different routers and checks it inside an OpenWrt container:
# the router's network for a DSA and a swconfig board (uci must parse it), and openwrt/ap.sh run
# against stock swconfig (Archer C7 v5) and DSA configs. Needs ansible's inventory in place.
# Usage: tests/openwrt.sh [image]
set -euo pipefail
cd "$(dirname "$0")/.."
IMAGE=${1:-openwrt/rootfs:x86-64-25.12.6}
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
render() { mkdir -p "$OUT/$1"; (cd ansible && ansible-playbook playbooks/openwrt.yml -e out_dir="$OUT/$1" -e "$2" >/dev/null); }
expect() { grep -qF -- "$2" <<< "$1" || { echo "FAIL ($3): missing $2"; echo "$1"; exit 1; }; }
# uci show of a network file, parsed by the real uci
parse() { docker run --rm -i "$IMAGE" sh -c 'cat > /etc/config/network && uci show network' < "$1"; }

render dsa '{"router_switch": "dsa", "router_wan_port": "eth1", "router_trunk_ports": ["lan1"], "router_access_ports": {"trusted": ["lan2"]}, "trunk_untagged": "mgmt"}'
out=$(parse "$OUT/dsa/network")
expect "$out" "network.wan.device='eth1'" router-dsa
expect "$out" "'lan1:u*'" router-dsa
expect "$out" "network.trusted.device='br-lan.10'" router-dsa
echo "ok: router, DSA"

# PPPoE: the modem's admin page in its own zone, reached from router_admin VLANs only (not guest).
render fw '{"wan_proto": "pppoe"}'   # the inventory's VLANs: trusted is router_admin, guest is not
out=$(docker run --rm -i "$IMAGE" sh -c 'cat > /etc/config/firewall && uci show firewall' < "$OUT/fw/firewall")
expect "$out" "name='modem'" router-firewall
fw=$(awk -F"'" '/@forwarding\[[0-9]+\]\.src=/ {s = $2} /@forwarding\[[0-9]+\]\.dest=/ {print " " s " " $2}' <<< "$out")
expect "$fw" " trusted modem" router-firewall
! grep -q " guest modem" <<< "$fw" || { echo "FAIL (router-firewall): guest reaches the modem"; exit 1; }
echo "ok: router, firewall (modem zone)"

# DNS: dnsmasq has AdGuard alone (no strictorder), dns-failover swaps in upstream_dns.
servers=$(grep -c "list server" "$OUT/fw/dhcp")
[ "$servers" = 1 ] || { echo "FAIL (router-dns): $servers dnsmasq servers, expected 1 (AdGuard)"; exit 1; }
! grep -q "strictorder '1'" "$OUT/fw/dhcp" || { echo "FAIL (router-dns): strictorder still on"; exit 1; }
sh -n "$OUT/fw/dns-failover.sh" || { echo "FAIL (router-dns): dns-failover.sh is not valid sh"; exit 1; }
grep -q "^ADGUARD=" "$OUT/fw/dns-failover.sh" || { echo "FAIL (router-dns): dns-failover.sh misses AdGuard"; exit 1; }
grep -q "^FALLBACK=\"[0-9]" "$OUT/fw/dns-failover.sh" || { echo "FAIL (router-dns): dns-failover.sh misses the fallback"; exit 1; }
echo "ok: router, DNS failover"

render sw '{"router_switch": "swconfig", "router_swconfig": {"name": "switch0", "device": "eth0", "cpu_port": 0, "wan_port": 1}, "router_wan_port": "eth0.2", "router_trunk_ports": [2], "router_access_ports": {"trusted": [3, 4], "gaming": [5]}, "trunk_untagged": "mgmt"}'
out=$(parse "$OUT/sw/network")
expect "$out" "network.wan.device='eth0.2'" router-swconfig
expect "$out" "vid='2'" router-swconfig
expect "$out" "ports='1 0t'" router-swconfig
expect "$out" "ports='0t 2t 3 4'" router-swconfig     # trusted: trunk tagged, access untagged
expect "$out" "ports='0t 2'" router-swconfig          # mgmt untagged on the trunk
expect "$out" "ports='0t 2t 5'" router-swconfig       # gaming
expect "$out" "network.trusted.device='br-trusted'" router-swconfig
! grep -q "br-lan" <<< "$out" || { echo "FAIL (router-swconfig): br-lan left over"; exit 1; }
echo "ok: router, swconfig"

render ap '{"wifi_ap": true, "trunk_untagged": "mgmt"}'
AP=$OUT/ap/ap.sh

swconfig="config device
	option name 'br-lan'
	option type 'bridge'
	list ports 'eth0.1'
config interface 'lan'
	option device 'br-lan'
	option proto 'static'
config interface 'wan'
	option device 'eth0.2'
	option proto 'dhcp'
config switch
	option name 'switch0'
	option enable_vlan '1'
config switch_vlan
	option device 'switch0'
	option vlan '1'
	option ports '2 3 4 5 0t'
config switch_vlan
	option device 'switch0'
	option vlan '2'
	option ports '1 0t'"
dsa="config device
	option name 'br-lan'
	option type 'bridge'
	list ports 'lan1'
	list ports 'lan2'
config interface 'lan'
	option device 'br-lan'
	option proto 'static'
config interface 'wan'
	option device 'wan'
	option proto 'dhcp'"

run() {
	docker run --rm -i -v "$AP:/ap.sh:ro" "$IMAGE" sh -c '
		cat > /etc/config/network
		for c in system dropbear; do [ -s /etc/config/$c ] || { touch /etc/config/$c; uci add $c $c >/dev/null; }; done
		sh /ap.sh >/dev/null && uci show network' <<< "$1"
}

out=$(run "$swconfig")
expect "$out" "network.mgmt.device='eth0.99'" swconfig
expect "$out" "ports='0t 1 2 3 4 5'" swconfig        # Mgmt untagged on every port, WAN port too
expect "$out" "ports='0t 1t 2t 3t 4t 5t'" swconfig   # Wi-Fi VLANs tagged
expect "$out" "network.br_trusted.ports='eth0.10'" swconfig
! grep -q "network.lan=" <<< "$out" || { echo "FAIL (swconfig): lan still there"; exit 1; }
echo "ok: access point, swconfig"

# Two CPU ports (e.g. Archer C7 v2: '0t' on LAN, '6t' on WAN) and a LAN MAC override on br-lan.
out=$(run "$(sed -e "s/'1 0t'/'1 6t'/" -e "/list ports 'eth0.1'/a\\
	option macaddr 'aa:bb:cc:00:00:01'" <<< "$swconfig")")
expect "$out" "ports='0t 1 2 3 4 5'" swconfig-2cpu
! grep -q "6t" <<< "$out" || { echo "FAIL (swconfig-2cpu): second CPU port in a trunk"; echo "$out"; exit 1; }
expect "$out" "network.mgmt.macaddr='aa:bb:cc:00:00:01'" swconfig-2cpu
expect "$out" "network.br_guest.ipv6='0'" swconfig-2cpu
echo "ok: access point, swconfig, two CPU ports"

out=$(run "$dsa")
expect "$out" "network.mgmt.device='br-lan.99'" dsa
expect "$out" "'lan1:u*' 'lan2:u*' 'wan:u*'" dsa
expect "$out" "'lan1:t' 'lan2:t' 'wan:t'" dsa
expect "$out" "network.br_guest.ports='br-lan.50'" dsa
echo "ok: access point, DSA"
