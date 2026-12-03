Use **The Gate** page in the app configuration panel to give your Compy (this YunoHost server) a public IP through a cheap Debian VPS, or the Advanced interfaces page to upload ordinary WireGuard® client configs.

After The Gate is set up, this server sends all IPv4 internet traffic through the VPS except local networks (LAN, RFC1918, Starlink CGNAT). YunoHost then sees the VPS public IP: diagnosis, Let's Encrypt, nohost.me DynDNS (automatic, no manual `dyndns update --ipv4`), and outbound mail all use that address. Set a PTR/rDNS record for the VPS in the provider panel. For a custom domain, point the A record at the VPS and do not publish an AAAA record (IPv6 internet is disabled while the tunnel is up; set DNS exposure to IPv4 only).

The VPS is a single point of failure and all bandwidth counts through it (OVH US standard region is typically unmetered 500 Mbps). If the VPS dies, your Compy loses internet until the watchdog (about 3 minutes) takes the tunnel down, or you click Turn tunnel off in the panel. LAN and LAN SSH stay reachable. Setup itself is verify-then-commit: a failed tunnel is rolled back automatically.

If a button fails, the panel may only show "Failed to run action". The details are in Tools > Logs (or `yunohost log show`). If a log entry stays open, run `sudo systemctl restart yunohost-api`.


## Extra WireGuard peers

You can add other devices (for example a Mac) to the same VPS tunnel, so they can reach your Compy at its WireGuard address (default `10.99.0.2`) even when they are not on the home LAN.

1. On The Gate page, under **Step 3 — Tunnel and ports**, paste each device's WireGuard **public** key, one per line. Optionally assign an address as `KEY=IP` (the key already ends with `=`, so a line looks like `Abcd...xyz==10.99.0.3`). If you omit the IP, the VPS assigns the next free address after this Compy (`.3`, `.4`, …).
2. Turn on **Allow traffic between peers** if those devices should talk to this Compy (or to each other) through the VPS. This is off by default.
3. Click **Save**, then **Connect and set up the VPS** (or **Re-sync ports** if the tunnel is already up). After a successful run, the Extra peers field is rewritten with the assigned addresses.

If you already added a peer by hand on the VPS, paste its public key in Extra peers and Save before you Re-sync; otherwise that peer is removed so the VPS matches the panel.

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

This package is a fork of YunoHost-Apps/wireguard_client_ynh. It is not affiliated with or endorsed by YunoHost or WireGuard. WireGuard is a registered trademark of Jason A. Donenfeld.
