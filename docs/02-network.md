# 02 · Network: OpenWrt, VLANs, firewall, DNS

## VLAN plan

| VLAN | Subnet | Purpose | Can open connections to |
|---|---|---|---|
| 10 Trusted | 10.10.10.0/24 | Your household, main SSID | internet, the cluster's apps and DNS, IoT, Gaming, Guest, the router's admin page; with `server_admin`, also SSH and the Kubernetes API |
| 20 Servers | 10.10.20.0/24 | K3s nodes, MetalLB IPs | internet only |
| 30 IoT | 10.10.30.0/24 | 2.4 GHz SSID, isolated | internet only (DNS forced through the router) |
| 40 Gaming | 10.10.40.0/24 | Gaming PC, consoles | internet only (reachable *from* Trusted for Moonlight/Sunshine) |
| 50 Guest | 10.10.50.0/24 | 2.4 GHz SSID, isolated | internet only (DNS forced through the router) |
| 99 Mgmt | 10.10.99.0/24 | Switch admin | internet only (reachable only over NetBird) |

Addressing in every VLAN: `.1` is the router, `.2–.99` are reservations, `.100–.199` is the
DHCP pool. In the Servers VLAN, `.53` is AdGuard and `.200–.250` belong to MetalLB.

All of this lives in the `vlans:` block of `vars.yml`. Change it there, then re-render.

## 1. Render

```sh
cd ansible && ansible-playbook playbooks/openwrt.yml   # writes openwrt/{network,dhcp,firewall,dropbear} + Wi-Fi
```

### Wi-Fi: two modes

Radios are the fragile part of an OpenWrt config: they are matched by PCIe `path` (or `macaddr`),
MT7621 boards renumber those paths when a card misses a boot, OpenWrt 25.12 ignores `macaddr`,
and each release can rename them. So `wifi_radios` in `vars.yml` has two modes:

- **`wifi_radios: auto`** (default). No `config wifi-device` sections are rendered. You get
  `openwrt/wireless.sh` instead of `openwrt/wireless`: a small script you run on the router. It
  keeps the radio sections the router detected itself, finds the radio for each band with
  `uci show wireless` (`band='2g'` / `band='5g'`), deletes our managed SSID sections and the stock
  open `OpenWrt` ones, re-creates them on the right radio, sets `wifi_country` and turns the radios
  on. It is idempotent: run it again after any upgrade or radio renumbering. Channels stay as the
  router picked them (change them in LuCI if you want). If one card is missing (say a dead
  2.4 GHz card), Trusted goes on the band that is left and IoT + guest fall back to 5 GHz with a
  warning: 2.4 GHz-only devices can't join until the card is back. It stops only if there is no
  radio at all.
- **Explicit**: `wifi_radios` is a dict of radios with `band`, `channel`, `htmode` and `path` (or
  `macaddr`), copied from your router's stock `/etc/config/wireless` (see the comment in
  `vars.yml.example`). You get a full `openwrt/wireless` file. Full control, but you re-check the
  paths after every release change.

### Wi-Fi on a separate access point (`wifi_ap: true`)

When the router's radios are dead, weak or in the wrong room, let a second OpenWrt device
broadcast every network and keep the router wired-only. Any OpenWrt-supported router works as the
AP; its CPU only bridges, so an old or cheap one is fine.

1. Flash OpenWrt on it. Set `wifi_ap: true` and `wifi_radios: auto`, add one more port to
   `router_trunk_ports`, and a `dhcp_reservations` entry with the AP's LAN MAC on Mgmt
   (e.g. `10.10.99.3`). Render, and apply the router's `network` and `dhcp` (section 2).
2. Plug the AP's **LAN** port into the router's new trunk port. The router can reach the AP's
   stock `192.168.1.1` from there only if that port is not yet a trunk, so do steps 3-4 with your
   laptop on the AP directly, or before you apply the router's new `network`.
3. Give the AP your SSH key (`/etc/dropbear/authorized_keys`): `ap.sh` turns passwords off.
4. Run, in this order:
   ```sh
   ssh root@192.168.1.1 sh -s < openwrt/wireless.sh
   ssh root@192.168.1.1 sh -s < openwrt/ap.sh && ssh root@192.168.1.1 reboot
   ```
   Every AP port becomes a trunk (Mgmt untagged when `trunk_untagged: mgmt`, the Wi-Fi VLANs
   tagged), and the AP stops doing DHCP, DNS and firewalling. It comes back on its Mgmt address.
5. Turn the router's own radios off:
   `ssh root@10.10.10.1 'for r in $(uci show wireless | sed -n "s/^wireless\.\([^.]*\)=wifi-device$/\1/p"); do uci set wireless.$r.disabled=1; done; uci commit wireless; wifi reload'`

Later Wi-Fi changes (SSIDs, keys): re-render and run `wireless.sh` on the AP
(`ssh -J root@10.10.10.1 root@10.10.99.3 sh -s < openwrt/wireless.sh`).

The same run writes `openwrt/wifi-cards.html`: a printable card with a QR code per network in
`wifi_qr` (phone cameras join by scanning it). It contains the passphrases, like the UCI files, so
it stays in the gitignored `openwrt/` folder: print it, don't commit or share it. Needs `qrencode`
(`brew install qrencode` / `apt install qrencode`).

## 2. Apply (carefully: you can lock yourself out)

> **Only `/etc/config` files are portable across OpenWrt releases.** Never restore a full
> `sysupgrade -b` backup taken on an older release onto a newer one: it also restores
> files outside `/etc/config` (init links, package files) that belong to the old release, and
> can hang the router at boot. To migrate, copy individual `/etc/config/*` files (or re-render
> these) and re-apply them.

1. Connect your laptop to a port listed in **`router_access_ports.trusted`**. It stays a Trusted
   access port, so you keep access after the switch to VLANs.
2. Give the router your SSH key first, and check you can log in with it: in LuCI, **System →
   Administration → SSH-Keys**, paste your public key (`~/.ssh/id_ed25519.pub`). The rendered
   `dropbear` turns password logins off, so the key is your way in (LuCI keeps the root password).
3. Back up first, and keep the backup **for this release only** (see above):
   `ssh root@192.168.1.1 sysupgrade -b /tmp/backup.tar.gz`, then `scp -O` it off the router.
4. Copy the files over and reboot:
   ```sh
   scp -O openwrt/{network,dhcp,firewall,dropbear} root@192.168.1.1:/etc/config/
   scp -O openwrt/wireless root@192.168.1.1:/etc/config/   # explicit mode only
   # with port_forwards: the firewall includes it, so copy it with the firewall file
   scp -O openwrt/port-forward-limits.nft root@192.168.1.1:/etc/
   # ...and keep it in backups and sysupgrades (only /etc/config is kept by default)
   ssh root@192.168.1.1 'grep -qx /etc/port-forward-limits.nft /etc/sysupgrade.conf || echo /etc/port-forward-limits.nft >> /etc/sysupgrade.conf'
   # DNS failover (AdGuard or upstream_dns), every minute from cron, kept across sysupgrades
   scp -O openwrt/dns-failover.sh root@192.168.1.1:/usr/sbin/dns-failover
   ssh root@192.168.1.1 'chmod 755 /usr/sbin/dns-failover; echo "* * * * * /usr/sbin/dns-failover" >> /etc/crontabs/root; /etc/init.d/cron enable; echo /usr/sbin/dns-failover >> /etc/sysupgrade.conf'
   ssh root@192.168.1.1 reboot
   ```
5. Reconnect: the router is now `10.10.10.1`. Check you can log in and reach the internet.
6. Wi-Fi last, once the wired side works (`auto` mode):
   ```sh
   ssh root@10.10.10.1 sh -s < openwrt/wireless.sh
   ```
   It prints which radio got which SSIDs. Wi-Fi drops for a few seconds while it reloads.
7. If something goes wrong, use OpenWrt failsafe mode (hold reset during boot) and restore the
   backup you took in step 3 (same release), or reflash and copy the `/etc/config` files back,
   with `port-forward-limits.nft` to `/etc/` (the firewall includes it).

## 3. Managed switch (manual, in the switch web UI)

| Port | Mode | VLANs |
|---|---|---|
| 1 (to router lan1) | Trunk | the VLANs that have a port on this switch, tagged (e.g. 20, 40, 99) |
| 2–5 (nodes) | Access | 20 untagged (PVID 20) |
| 6 (gaming PC) | Access | 40 untagged (PVID 40) |
| 7–8 | spare | an unused VLAN (e.g. 999 "parking"), or 10 untagged for a wired Trusted port |

Carry IoT (30) or Guest (50) on the trunk only if the switch has ports for them (a wired IoT
hub, say). Easy Smart switches answer their admin page on every VLAN they carry, so each one
added is one more network that can reach it: leave out the ones you don't use.

Give the switch's management interface **VLAN 99** with a reservation at `10.10.99.2`,
then remove it from VLAN 1.

**Easy Smart switches (TL-SG108E and friends)** have no Management VLAN setting: their admin page
answers on *every* VLAN, and with DHCP on it takes whichever VLAN's answer comes first (often
Servers). So give it a **static** address in Mgmt (System → IP Setting: DHCP off, `10.10.99.2`,
gateway `10.10.99.1`), and set `trunk_untagged: mgmt` so Mgmt reaches it on port 1's VLAN 1.
Other VLANs then only reach it through the router, which blocks them. The limit: root on a host in
another VLAN could still talk to it directly with a `10.10.99.x` alias, so give it a long random
password. Leave every port but the trunk out of VLAN 1.

**Disable every port you don't use** (Port Setting → Status: Disable), and keep the router's
Trusted access ports to the one you need (`router_access_ports`): otherwise anyone who plugs a
cable into a spare port lands on Trusted without the Wi-Fi password.

## DNS flow

```
every VLAN ──► router dnsmasq ──► AdGuard 10.10.20.53
                                   └─(AdGuard down, within a minute)─► 1.1.1.1 / 9.9.9.9
```

- Clients only ever get the router as DNS. The router forwards to AdGuard alone while it
  answers; `/usr/sbin/dns-failover` (cron, every minute) swaps in `upstream_dns` when AdGuard
  stops answering and back when it returns, logged as `dns-failover`. If the cluster is down,
  DNS keeps working; ads leak through until it's back. (dnsmasq's `strictorder` with AdGuard
  first did not fall back: lookups waited on the dead server. Nor do clients given AdGuard
  directly, with the router as a second server: many wait on the first one every time.)
  Test it: scale AdGuard to 0, check `uci get dhcp.@dnsmasq[0].server` switches, scale back.
- `rebind_domain` lets `*.your-domain` resolve to private IPs.
- In AdGuard, add one **DNS rewrite**: `*.your-domain → 10.10.20.200` (Traefik). That makes
  every service reachable by name on the LAN.
- **Names hosted elsewhere** (a GitHub Pages site such as `me.your-domain`, a public website, mail):
  the wildcard would send them to Traefik too. Add one rewrite per name with the answer `A`
  (and one with `AAAA`): AdGuard then keeps the real records from upstream for that name.

## Optional

- **UPnP for consoles (Gaming VLAN):** install `luci-app-upnp` and restrict it to the `gaming` interface.
- **IPv6** is out of scope for v1: the WAN runs IPv4 only.
