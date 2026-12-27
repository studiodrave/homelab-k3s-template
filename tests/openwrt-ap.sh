#!/bin/bash
# Runs the rendered openwrt/ap.sh in an OpenWrt container against stock swconfig (Archer C7 v5)
# and DSA configs, and checks the trunk it builds. Usage: tests/openwrt-ap.sh [image]
set -euo pipefail
cd "$(dirname "$0")/.."
IMAGE=${1:-openwrt/rootfs:x86-64-25.12.6}
AP=$PWD/openwrt/ap.sh
[ -f "$AP" ] || { echo "render first: ansible-playbook playbooks/openwrt.yml -e wifi_ap=true"; exit 1; }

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
expect() { grep -qF -- "$2" <<< "$1" || { echo "FAIL ($3): missing $2"; echo "$1"; exit 1; }; }

out=$(run "$swconfig")
expect "$out" "network.mgmt.device='eth0.99'" swconfig
expect "$out" "ports='0t 1 2 3 4 5'" swconfig        # Mgmt untagged on every port, WAN port too
expect "$out" "ports='0t 1t 2t 3t 4t 5t'" swconfig   # Wi-Fi VLANs tagged
expect "$out" "network.br_trusted.ports='eth0.10'" swconfig
! grep -q "network.lan=" <<< "$out" || { echo "FAIL (swconfig): lan still there"; exit 1; }
echo "ok: swconfig"

out=$(run "$dsa")
expect "$out" "network.mgmt.device='br-lan.99'" dsa
expect "$out" "'lan1:u*' 'lan2:u*' 'wan:u*'" dsa
expect "$out" "'lan1:t' 'lan2:t' 'wan:t'" dsa
expect "$out" "network.br_guest.ports='br-lan.50'" dsa
echo "ok: dsa"
