# The Gate

The Gate is the gateway to your Compy — a Personal Keepsake Cloud running [YunoHost](https://yunohost.org). It gives a home server that has no public IP (for example behind Starlink CGNAT) a public IPv4 address, by running a full [WireGuard®](https://www.wireguard.com/) tunnel to a cheap Debian VPS.

This package is a fork of [YunoHost-Apps/wireguard_client_ynh](https://github.com/YunoHost-Apps/wireguard_client_ynh). It is **not affiliated with or endorsed by YunoHost or WireGuard**. The YunoHost app id remains `wireguard_client`, so an existing install upgrades in place and the live tunnel keeps working:

```
sudo yunohost app upgrade wireguard_client -u https://github.com/egnad-the-android/wireguard_client_ynh
```

A fresh install:

```
sudo yunohost app install https://github.com/egnad-the-android/wireguard_client_ynh
```

## What The Gate does

The Gate turns a minimal Debian VPS into a public doorway for your Compy (this YunoHost server). The VPS runs only WireGuard® and NAT; all HTTPS certificates stay on your Compy.

After setup, **all IPv4 internet traffic from your Compy goes through the VPS**, except local networks (LAN, RFC1918, and Starlink CGNAT `100.64.0.0/10`). YunoHost then sees the VPS public IP, so diagnosis, Let's Encrypt, nohost.me DynDNS (automatic via ip.yunohost.org — no manual `yunohost dyndns update --ipv4`), and outbound mail all use that address. Set a PTR/rDNS record for the VPS in the provider panel (for example the US OVH VPS panel). For a custom domain, point the A record at the VPS IPv4 and do not publish an AAAA record (IPv6 internet is disabled while the tunnel is up).

The VPS is a **single point of failure** and all bandwidth counts through it (OVH US standard region is typically unmetered 500 Mbps). If the VPS dies, your Compy loses internet until a watchdog (about 3 minutes without a handshake) takes the tunnel down, or you click **Turn tunnel off**. LAN and LAN SSH stay reachable. Setup is verify-then-commit: the tunnel is kept only if handshake, a tunnel ping, and `https://ip.yunohost.org` returning the VPS IP all succeed; otherwise it is rolled back.

This works behind carrier-grade NAT, including Starlink: the underlay CGNAT/LAN routes stay outside the tunnel.

The Advanced interfaces page from upstream is still there, for uploading ordinary WireGuard® client configs.

## User flow

1. Install this app (or upgrade an existing `wireguard_client` install from this tree).
2. Open the app configuration panel, **The Gate** page, and copy the SSH public key shown there.
3. In the OVH (or other) panel, create a minimal Debian VPS and add that public key for the SSH user (often `debian` on OVH Debian images).
4. Back in YunoHost, enter the VPS IP address or hostname (and the SSH user or port if they are not the defaults). Click **Test connection**, compare the fingerprint with the provider console, then click **Pin host key**.
5. Review the port list (pre-filled from the YunoHost firewall) and the networks that stay outside the tunnel. Optionally paste extra WireGuard® public keys (for example a Mac) and turn on **Allow traffic between peers** if those devices should reach this Compy through the VPS. Then press **Connect and set up the VPS**.
6. For nohost.me, wait for DynDNS to pick up the VPS IP. For a custom domain, point the DNS A record at the VPS IPv4 address. Do not publish an AAAA record in this version. Set PTR/rDNS on the VPS if you send mail.

### More servers and recovery (gate3)

- **Additional hosts**: the controller (your Compy) can give other servers their own extra public IPv4 on the same VPS (for example OVH Additional IPs), each with its own forwarded ports and outbound address, and makes a drop-in WireGuard® config for each. **Download** it from the controller's page (Step 5) and upload it on the other server in the official YunoHost *WireGuard client* app (add a tag, choose the file, Save). That server then needs no shell work and does not need this app.
- **Client mode** (alternative): on another YunoHost server, install this app in client mode and import that config (file path or paste). It sets up the same verified full tunnel as your Compy, with a watchdog, with no SSH to the VPS and no change on the VPS.
- **Recovery**: the VPS keeps the full state in `/etc/compy`. Any YunoHost server with this app can **Adopt existing Gate** (read-only), keep managing it, and optionally take over as home peer.

Details, the host line format, the VPS IP configuration and the command line are in [doc/ADMIN.md](doc/ADMIN.md).

If a button fails, the panel may only show "Failed to run action". The details are in **Tools > Logs** (or `yunohost log show`). If a log entry stays open and later admin tasks appear under it, run `sudo systemctl restart yunohost-api`.

Removing the app does not uninstall the VPS side. To tear The Gate down later, run the setup script on the VPS with `--uninstall` while you still have SSH access.

## Changelog

### 1.0.20210914+gate3~ynh3

Fixes a bug where **Write host configs** (and the Download link) could write a file whose `PrivateKey` was the placeholder `<PASTE-PRIVATE-KEY-HERE>`, so the official WireGuard client app rejected it with `Key is not the correct length or format`. This happened when the host line already had a tunnel IP (`ip=...`) but no `key=`: Write ran before a keypair existed and treated that as a user-supplied key. After this version, a missing `key=` makes the controller generate (or reuse) a keypair under `/opt/yunohost/wireguard_client/hosts/NAME.key`, fill it in the file, and write `key=<pubkey>` back into the panel. After Re-sync the line shows `key=<pubkey>` and that still counts as a generated key, not a foreign one. A truly foreign `key=` is no longer offered as an official-app Download (a warning explains how to rotate: remove `key=`, Save, Re-sync, download again). Upgrade, then on COMPY either reload Step 5 and download again, or if the warning is still there remove `key=` for that host, Save, Re-sync, and download. On the other server, only re-upload the new file.

### 1.0.20210914+gate3~ynh2

Fixes the `KeyError: 'compy_mode'` (HTTP 500) that every Controller/Client button raised in the admin on gate3~ynh1, including **Write host configs**: section-level visibility expressions referenced `compy_mode`, which YunoHost does not load when it runs a single action. The panel no longer uses any visibility expression, `compy_mode` is a normal option that always has a value (an upgrade also repairs an empty or invalid one), and the section called `actions` (a name reserved by YunoHost) is now `setup` (`compy.setup.compy_setup_vps` and so on). **Write host configs** creates the hosts folder itself. New: **Download NAME.conf** links in Step 5, and host configs that work as is in the official YunoHost WireGuard client app (bypass routes, reply rules and IPv6 blackhole inside the file, no DNS line). The VPS address is no longer a required field, so a client-mode server can Save the page. See [doc/ADMIN.md](doc/ADMIN.md). Upgrade with `sudo yunohost app upgrade wireguard_client -u https://github.com/egnad-the-android/wireguard_client_ynh/tree/gate3-controller`. The upgrade rewrites existing host configs in the new format (reload the page to download them again).

### 1.0.20210914+gate3~ynh1

Controller mode with **Additional hosts** (one extra public IP per host on the same VPS, DNAT only for that IP, outbound SNAT to that IP, collision checks per IP), drop-in client configs per host, a **client import mode** for other YunoHost servers, and **Adopt existing Gate** for recovery. Your Compy's ports are now forwarded only for the VPS main IP (detected from the default route, or `--public-ip`). An empty Extra peers / Additional hosts field no longer wipes the VPS list unless this server synced it first. The VPS refuses a different home peer key unless **Replace home peer** is on. After upgrading, click **Re-sync ports** once. Also fixes port ranges (such as `8000-8100`) in the VPS script and an IFS leak in the panel rebuild that broke upgrades with extra Advanced interfaces.

### 1.0.20210914+gate2~ynh1

You can add extra WireGuard® peers (for example a Mac) on The Gate page and optionally allow traffic between peers, so those devices can reach your Compy on the tunnel (default 10.99.0.2). The VPS stores the extra peers and the option, and reapplies them when you Connect or Re-sync; they are no longer wiped by a re-run. After upgrading, enter any extra keys, Save, and click **Re-sync ports**. If you already added a peer by hand on the VPS, paste its public key first, or that peer will be removed. A Mac client example is in [doc/ADMIN.md](doc/ADMIN.md) (`AllowedIPs` must be the tunnel subnet, `PersistentKeepalive = 25`).

### 1.0.20210914+gate1~ynh1

The public-access feature (previously called Compy) is now named **The Gate**. The app id, the tunnel interface name `compy`, setting keys, and install paths are unchanged, so a live install upgrades in place.

Fixes in this version:

- Every SSH and network call has a timeout, and SSH probes do not read stdin. A stalled "Test public ports" action can no longer leave a YunoHost operation log open (which then collected every later admin task). If that ever happens again, `sudo systemctl restart yunohost-api` clears it.
- The VPS firewall allows ICMP echo-request on the WireGuard® interface, so a ping to the tunnel gateway (for example 10.99.0.1) works. After upgrading, click **Re-sync ports** on The Gate page so the VPS applies the new rule. Re-running setup is also safe and idempotent.
- Status no longer shows "Interface state: unknown" (normal for a WireGuard® interface). It reports whether the tunnel is up or down from the link flags and the handshake.
- Clearer error messages on failure. Details are in Tools > Logs.
- Cleanup of stale comments and leftover labels (for example "Re-sync ports (v1.1)").

## License, trademark, and credit

This software is released under the MIT License. See [LICENSE](LICENSE).

This project is a fork of [YunoHost-Apps/wireguard_client_ynh](https://github.com/YunoHost-Apps/wireguard_client_ynh) (upstream maintainer: tituspijean) and is not affiliated with or endorsed by the YunoHost project.

WireGuard is a registered trademark of Jason A. Donenfeld. This project uses WireGuard® only as a descriptive reference to the protocol it employs, never as part of the product name. It is not affiliated with or endorsed by Jason A. Donenfeld or the WireGuard project.

Upstream copyright is held by YunoHost contributors. The Gate fork is Copyright (c) 2026 Egnad the Android and contributors.
