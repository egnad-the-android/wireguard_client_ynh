Use **The Gate** page in the app configuration panel to give your Compy (this YunoHost server) a public IP through a cheap Debian VPS, or the Advanced interfaces page to upload ordinary WireGuard® client configs.

After The Gate is set up, this server sends all IPv4 internet traffic through the VPS except local networks (LAN, RFC1918, Starlink CGNAT). YunoHost then sees the VPS public IP: diagnosis, Let's Encrypt, nohost.me DynDNS (automatic, no manual `dyndns update --ipv4`), and outbound mail all use that address. Set a PTR/rDNS record for the VPS in the provider panel. For a custom domain, point the A record at the VPS and do not publish an AAAA record (IPv6 internet is disabled while the tunnel is up; set DNS exposure to IPv4 only).

The VPS is a single point of failure and all bandwidth counts through it (OVH US standard region is typically unmetered 500 Mbps). If the VPS dies, your Compy loses internet until the watchdog (about 3 minutes) takes the tunnel down, or you click Turn tunnel off in the panel. LAN and LAN SSH stay reachable. Setup itself is verify-then-commit: a failed tunnel is rolled back automatically.

If a button fails, the panel may only show "Failed to run action". The details are in Tools > Logs (or `yunohost log show`). If a log entry stays open, run `sudo systemctl restart yunohost-api`.


## Extra WireGuard peers

You can add other devices (for example a Mac) to the same VPS tunnel, so they can reach your Compy at its WireGuard address (default `10.99.0.2`) even when they are not on the home LAN.

1. On The Gate page, under **Step 3 — Tunnel and ports**, paste each device's WireGuard **public** key, one per line. Optionally assign an address as `KEY=IP` (the key already ends with `=`, so a line looks like `Abcd...xyz==10.99.0.3`). If you omit the IP, the VPS assigns the next free address after this Compy (`.3`, `.4`, …).
2. Turn on **Allow traffic between peers** if those devices should talk to this Compy (or to each other) through the VPS. This is off by default.
3. Click **Save**, then **Connect and set up the VPS** (or **Re-sync ports** if the tunnel is already up). After a successful run, the Extra peers field is rewritten with the assigned addresses.

The VPS stores the list (`/etc/compy/extra-peers.list`) and keeps it across re-runs. An empty field clears the VPS list only after this server has synced it once (after a Connect, Re-sync or Adopt from this server); a fresh or just-upgraded controller with an empty field leaves the VPS list alone and then shows it in the field.

Example client config for a Mac (use the address the VPS assigned, the VPS public key shown after setup, and your VPS public IP and WireGuard port). `AllowedIPs` must be the **whole tunnel subnet**, not only the VPS address, so the Mac can reach this Compy. `PersistentKeepalive = 25` keeps the NAT mapping open:

```ini
[Interface]
Address = 10.99.0.3/32
PrivateKey = <mac-private-key>

[Peer]
PublicKey = <VPS-public-key>
Endpoint = <vps-public-ip>:51820
AllowedIPs = 10.99.0.0/24
PersistentKeepalive = 25
```

On macOS, `wg-quick` needs bash 4 or newer (`brew install bash`), and `sudo` should put Homebrew first on `PATH`. Do not port-forward this tunnel; treat it like a private network.

## Modes: controller and client

The **Mode of this server** setting (top of The Gate page, and an install question) decides what this server does:

- **controller** (default, and what an upgrade keeps): this server manages the VPS over SSH. Normally your Compy. Only one server should be the controller of a Gate at a time.
- **client**: this server only runs a tunnel from a config written by the controller (an *additional host*). It needs no SSH access to the VPS and never changes it.

## Additional hosts (more servers, each with its own public IP)

An additional host is another server (for example a second YunoHost) that leaves the internet from its **own extra public IPv4 on the VPS** (an OVH *Additional IP*) and gets its own forwarded ports. Everything stays in the same nftables table `ip compy`, the same `wg0` and the same `/etc/compy` on the VPS. Your Compy's ports are forwarded only for the **VPS main IP**; each host's ports only for **its** IP, so the same port (25, 443, …) can be used once per IP. A host's outbound traffic is SNATed to its own IP (so its mail leaves from its own address); your Compy and extra peers keep using the main IP. The Compy and the hosts can reach each other's public ports through the public IPs (for example mail between them); other traffic between them still depends on **Allow traffic between peers**.

### 1. Put the additional IP on the VPS

Order the Additional IP in the OVH panel and attach it to the VPS (set its reverse DNS there too if the host sends mail). Then, on the VPS (replace `eth0` with the interface of `ip -4 route show default` and `203.0.113.7` with your IP):

```sh
sudo ip addr add 203.0.113.7/32 dev eth0      # now, until reboot
```

Make it permanent with the method your image uses (OVH's "Configure an Additional IP as an alias" guide has the per-image details):

- ifupdown (`/etc/network/interfaces`, typical OVH Debian image): create `/etc/network/interfaces.d/51-gate-additional-ips`
  ```
  auto eth0:1
  iface eth0:1 inet static
      address 203.0.113.7
      netmask 255.255.255.255
  ```
  If cloud-init rewrites the network config, also create `/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg` with `network: {config: disabled}`.
- netplan: create `/etc/netplan/51-gate-additional-ips.yaml` (use the same interface id as in `50-cloud-init.yaml`), then `sudo netplan try`
  ```yaml
  network:
    version: 2
    ethernets:
      eth0:
        addresses:
          - 203.0.113.7/32
  ```

If an IP is missing, Connect/Re-sync still writes the rules but prints a warning with these hints in Tools > Logs.

### 2. Add the host on the controller

Under **Step 5 — Additional hosts**, one line per host, fields in any order (`#` starts a comment):

```
name=mail2 public=203.0.113.7 tcp=25,80,443,587,993
name=web3  public=203.0.113.8 key=AbC...xyz= ip=10.99.0.11 tcp=80,443 udp=51821
```

| field | meaning |
| --- | --- |
| `name` | label, required: letters, digits, `.`, `_`, `-`, up to 32 |
| `public` | the host's public IPv4 on the VPS, required |
| `key` | the host's WireGuard public key. Empty: this server generates a keypair (`/opt/yunohost/wireguard_client/hosts/NAME.key`, root only) |
| `ip` | tunnel address. Empty: the next free one from `.10` |
| `tcp`, `udp` | ports or ranges forwarded from that public IP to the host |

Save, then **Re-sync ports**. The field is rewritten with each host's key and tunnel IP. The VPS refuses the same port twice on one IP (your Compy's ports count for the main IP), the VPS SSH port and the WireGuard port. Hosts are stored on the VPS (`/etc/compy/hosts.list`) and kept across re-runs, like extra peers.

### 3. Fetch the host's config

After each Connect / Re-sync (or **Write host configs**), the controller writes `/opt/yunohost/wireguard_client/hosts/NAME.conf` (mode 600). It is a full-tunnel config: `Endpoint` = VPS main IP and WireGuard port, `AllowedIPs = 0.0.0.0/0` (wg-quick's default `Table=auto` keeps the host's connected LAN routes, as on your Compy), `PersistentKeepalive = 25`. If this server generated the key, `PrivateKey` is filled in (the file is then never printed in logs); if you gave `key=`, it holds the placeholder `<PASTE-PRIVATE-KEY-HERE>` and the receiving server fills in its own key on import.

```sh
sudo cat /opt/yunohost/wireguard_client/hosts/mail2.conf
sudo scp /opt/yunohost/wireguard_client/hosts/mail2.conf admin@second-server:/tmp/mail2.conf
```

### 4. Install The Gate on the host in client mode

Either way the tunnel is verified (handshake, tunnel ping, `ip.yunohost.org` returns the host's public IP) and rolled back if that fails. No SSH to the VPS is needed.

- **One shot** (the controller generated the key): copy the conf to the host, then
  ```sh
  sudo yunohost app install https://github.com/egnad-the-android/wireguard_client_ynh -a "compy_mode=client&compy_client_conf_path=/root/mail2.conf"
  sudo rm /root/mail2.conf
  ```
- **No private key ever travels**: install in client mode first, copy the WireGuard public key shown on its The Gate page (also printed by the install) into `key=` on the controller, Re-sync, copy the placeholder conf over, then on the host enter its path (or paste it) and click **Import and start the tunnel**, or:
  ```sh
  sudo yunohost app config set wireguard_client compy.client.compy_client_conf_path -v /root/mail2.conf
  sudo yunohost app action run wireguard_client compy.clientbtn.compy_import_conf
  ```

On import, DNS/Table/PreUp/PostUp/PreDown/PostDown lines from the file are dropped and The Gate's own bypass routes and IPv6 blackhole are added. A pasted config is kept only as a root-only file and deleted after a successful import. Point the host's domains at its public IP (A record, no AAAA).

## Recovery: take over an existing Gate

All Gate state lives on the VPS (`/etc/compy`: ports, extra peers, hosts, keys of peers, subnet, home peer key, main IP), so any YunoHost server with this app can take over if the controller disappears:

1. Install The Gate (or set **Mode** to controller on an existing client host).
2. Add this server's SSH public key (Step 1) to the VPS user, for example from the provider console.
3. Enter the VPS address, **Test connection**, compare the fingerprint, **Pin host key**.
4. Click **Adopt existing Gate**. It reads the VPS state (read-only, nothing is wiped) and fills ports, subnet, extra peers and hosts into this page.
5. Then either:
   - **keep the old home peer**: use Re-sync as usual; the VPS keeps its home peer key, or
   - **become the home peer**: turn on **Replace home peer**, Save, click **Connect and set up the VPS**. This server then receives the main IP's ports and the old home server loses its tunnel. If this server was an additional host, its host entry is dropped automatically.

Without Replace home peer, the VPS refuses a different home key, so a second controller cannot take over by accident. After a takeover, stop using the old controller for VPS changes (its Re-sync is refused by that same guard once the home peer changed). Keys that the old controller generated for hosts are not on the VPS: those hosts keep working, but configs re-written by the new controller carry a placeholder unless you re-import them.

## Command line

Buttons: `sudo yunohost app action run wireguard_client compy.<section>.<button>`; settings: `sudo yunohost app config set wireguard_client compy.<section>.<setting> -v <value>`.

| what | command |
| --- | --- |
| Re-sync | `sudo yunohost app action run wireguard_client compy.actions.compy_resync_ports` |
| Connect and set up | `sudo yunohost app action run wireguard_client compy.actions.compy_setup_vps` |
| set hosts | `sudo yunohost app config set wireguard_client compy.hosts.compy_hosts -v "name=mail2 public=203.0.113.7 tcp=25,443"` |
| write host configs | `sudo yunohost app action run wireguard_client compy.hostsbtn.compy_gen_host_confs` |
| adopt | `sudo yunohost app action run wireguard_client compy.recoverybtn.compy_adopt` |
| replace home peer | `sudo yunohost app config set wireguard_client compy.recovery.compy_replace_home -v 1` |
| mode | `sudo yunohost app config set wireguard_client compy.mode.compy_mode -v client` |
| import (client) | `sudo yunohost app action run wireguard_client compy.clientbtn.compy_import_conf` |
| tunnel off / on | `... compy.tunnelctl.compy_tunnel_off` / `... compy.tunnelctl.compy_tunnel_on` |

On the VPS, `sudo /usr/local/sbin/compy-vps-setup --export-state` prints the saved state without changing anything.

This package is a fork of YunoHost-Apps/wireguard_client_ynh. It is not affiliated with or endorsed by YunoHost or WireGuard. WireGuard is a registered trademark of Jason A. Donenfeld.
