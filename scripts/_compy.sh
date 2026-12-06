#!/bin/bash
# The Gate helpers for this fork of wireguard_client_ynh.
# Sourced from scripts/config, scripts/install, and scripts/upgrade.
#
# Product name: The Gate (the VPS gateway to your Compy).
# The app id, interface name (`compy`), setting keys, and install paths
# are kept so a live install upgrades in place.
#
# Paths (all under the app install dir, already backed up by scripts/backup):
#   $install_dir/ssh/id_ed25519          client SSH key (root 600)
#   $install_dir/ssh/id_ed25519.pub
#   $install_dir/ssh/known_hosts         pinned VPS host keys
#   $install_dir/ssh/keyscan.pending     last ssh-keyscan result
#   $install_dir/keys/wg_client          WG private key (root 600)
#   $install_dir/keys/wg_client.pub
#   $install_dir/compy.conf              wg-quick client conf (root 600)
#   $install_dir/vps_setup.sh            copy of the VPS script (from conf/)
#   $install_dir/ports_from_yunohost.sh  copy of the firewall extractor
#   $install_dir/hosts/NAME.key|.pub     keypairs generated for additional hosts
#                                        (controller mode, root 600, dir 700)
#   $install_dir/hosts/NAME.conf         drop-in client conf for each host (600)
#   $install_dir/import/pasted.conf      conf pasted in client mode (600; deleted
#                                        after a successful import)
#
# Modes (setting compy_mode):
#   controller  this server manages the VPS over SSH (home Compy, or a new
#               server that adopted an existing Gate)
#   client      this server only runs a tunnel from an imported conf; it never
#               touches the VPS

# The interface name is fixed. Do not add it to the `interfaces` tags list
# (that would also generate an upload widget for it).
COMPY_IF="compy"
COMPY_DIAGNOSIS_SERVER="${COMPY_DIAGNOSIS_SERVER:-diagnosis.yunohost.org}"

# Provided by scripts/config (or install) before these functions run.
install_dir="${install_dir:-}"
app="${app:-wireguard_client}"

_compy_paths() {
    COMPY_SSH_DIR="$install_dir/ssh"
    COMPY_SSH_KEY="$COMPY_SSH_DIR/id_ed25519"
    COMPY_SSH_PUB="$COMPY_SSH_DIR/id_ed25519.pub"
    COMPY_KNOWN_HOSTS="$COMPY_SSH_DIR/known_hosts"
    COMPY_KEYSCAN_PENDING="$COMPY_SSH_DIR/keyscan.pending"
    COMPY_WG_DIR="$install_dir/keys"
    COMPY_WG_KEY="$COMPY_WG_DIR/wg_client"
    COMPY_WG_PUB="$COMPY_WG_DIR/wg_client.pub"
    COMPY_CONF="$install_dir/${COMPY_IF}.conf"
    COMPY_HOSTS_DIR="$install_dir/hosts"
    COMPY_IMPORT_DIR="$install_dir/import"
    COMPY_IMPORT_PASTED="$COMPY_IMPORT_DIR/pasted.conf"
    # Prefer the copy shipped in the installed package; fall back to install_dir.
    if [[ -n "${YNH_APP_BASEDIR:-}" && -f "$YNH_APP_BASEDIR/conf/vps_setup.sh" ]]; then
        COMPY_VPS_SCRIPT="$YNH_APP_BASEDIR/conf/vps_setup.sh"
    else
        COMPY_VPS_SCRIPT="$install_dir/vps_setup.sh"
    fi
}

_compy_setting() {
    ynh_app_setting_get --key="$1"
}

_compy_set() {
    ynh_app_setting_set --key="$1" --value="$2"
}

_compy_is_wg_key() {
    [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

# ---------------------------- key generation ----------------------------

compy_ensure_ssh_key() {
    _compy_paths
    mkdir -p "$COMPY_SSH_DIR"
    chmod 700 "$COMPY_SSH_DIR"
    chown root:root "$COMPY_SSH_DIR"
    if [[ ! -f "$COMPY_SSH_KEY" ]]; then
        ssh-keygen -t ed25519 -N "" -f "$COMPY_SSH_KEY" -C "compy@${app:-wireguard_client}" >/dev/null
        ynh_print_info "Created a new ed25519 SSH key at $COMPY_SSH_KEY"
    fi
    chmod 600 "$COMPY_SSH_KEY"
    chmod 644 "$COMPY_SSH_PUB"
    chown root:root "$COMPY_SSH_KEY" "$COMPY_SSH_PUB"
    [[ -f "$COMPY_KNOWN_HOSTS" ]] || touch "$COMPY_KNOWN_HOSTS"
    chmod 600 "$COMPY_KNOWN_HOSTS"
}

compy_ensure_wg_keys() {
    _compy_paths
    mkdir -p "$COMPY_WG_DIR"
    chmod 700 "$COMPY_WG_DIR"
    if [[ ! -f "$COMPY_WG_KEY" ]]; then
        wg genkey >"$COMPY_WG_KEY"
        ynh_print_info "Created a new WireGuard client key at $COMPY_WG_KEY"
    fi
    wg pubkey <"$COMPY_WG_KEY" >"$COMPY_WG_PUB"
    chmod 600 "$COMPY_WG_KEY"
    chmod 644 "$COMPY_WG_PUB"
    chown root:root "$COMPY_WG_KEY" "$COMPY_WG_PUB"
}

# ---------------------------- port list ----------------------------

compy_default_ports() {
    # Source the extractor if needed. Packaged path first.
    if ! declare -F compy_ports_from_yunohost >/dev/null; then
        local helper=""
        if [[ -n "${YNH_APP_BASEDIR:-}" && -f "$YNH_APP_BASEDIR/scripts/ports_from_yunohost.sh" ]]; then
            helper="$YNH_APP_BASEDIR/scripts/ports_from_yunohost.sh"
        elif [[ -f "$(dirname "${BASH_SOURCE[0]}")/ports_from_yunohost.sh" ]]; then
            helper="$(dirname "${BASH_SOURCE[0]}")/ports_from_yunohost.sh"
        elif [[ -n "${install_dir:-}" && -f "$install_dir/ports_from_yunohost.sh" ]]; then
            helper="$install_dir/ports_from_yunohost.sh"
        fi
        if [[ -n "$helper" ]]; then
            # shellcheck disable=SC1090
            source "$helper"
        else
            echo "tcp:25,80,443,587,993;udp:"
            return 0
        fi
    fi
    compy_ports_from_yunohost
}

# ---------------------------- SSH helpers ----------------------------

_compy_require_host() {
    local host user sport
    _compy_require_controller
    host="$(_compy_setting compy_vps_host)"
    user="$(_compy_setting compy_ssh_user)"
    sport="$(_compy_setting compy_ssh_port)"
    [[ -n "$host" ]] || ynh_die --message="Enter the VPS IP address or hostname first, then Save, then run this action."
    [[ -n "$user" ]] || ynh_die --message="Enter the SSH user first (often debian on OVH)."
    if [[ ! "$sport" =~ ^[0-9]+$ ]] || ((sport < 1 || sport > 65535)); then
        ynh_die --message="SSH port must be a number between 1 and 65535."
    fi
    COMPY_HOST="$host"
    COMPY_USER="$user"
    COMPY_SPORT="$sport"
}

compy_ssh_base_opts() {
    # Common options. Host-key checking is added by the caller.
    _compy_paths
    COMPY_SSH_OPTS=(
        -i "$COMPY_SSH_KEY"
        -p "$COMPY_SPORT"
        -o "IdentitiesOnly=yes"
        -o "BatchMode=yes"
        -o "PreferredAuthentications=publickey"
        -o "ConnectTimeout=15"
        -o "ServerAliveInterval=5"
        -o "ServerAliveCountMax=12"
        -o "ExitOnForwardFailure=yes"
        -o "RequestTTY=no"
        -o "KbdInteractiveAuthentication=no"
        -o "UserKnownHostsFile=$COMPY_KNOWN_HOSTS"
    )
}

# ssh-keyscan the host, save pending keys, print SHA256 fingerprints.
compy_keyscan() {
    _compy_paths
    _compy_require_host
    mkdir -p "$COMPY_SSH_DIR"
    local tmp
    tmp="$(mktemp)"
    # -H hashes hostnames; we want the raw line so we can pin exactly.
    # IPv4 first: -4. Timeout 10s. Types: ed25519, rsa, ecdsa.
    # -T 10 is ssh-keyscan's own timeout; the outer timeout is a hard cap
    # so a stuck keyscan cannot leave a YunoHost action log open.
    if ! timeout --signal=TERM --kill-after=5 20 \
            ssh-keyscan -4 -T 10 -p "$COMPY_SPORT" -t "ed25519,rsa,ecdsa" "$COMPY_HOST" \
            >"$tmp" 2>/dev/null </dev/null; then
        rm -f "$tmp"
        ynh_die --message="Could not reach ${COMPY_HOST} port ${COMPY_SPORT} with ssh-keyscan. Check the IP, the SSH port, and the OVH (or other) firewall. If a log entry stays open, see Tools > Logs or run: sudo systemctl restart yunohost-api"
    fi
    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        ynh_die --message="ssh-keyscan returned no host keys for ${COMPY_HOST}. The VPS may still be booting, or port ${COMPY_SPORT} is not SSH."
    fi
    mv "$tmp" "$COMPY_KEYSCAN_PENDING"
    chmod 600 "$COMPY_KEYSCAN_PENDING"
}

compy_fingerprint_text() {
    _compy_paths
    if [[ ! -s "$COMPY_KEYSCAN_PENDING" ]]; then
        printf '%s\n' "No fingerprint cached. Click Test connection."
        return 0
    fi
    # ssh-keygen -lf prints "256 SHA256:... host (ED25519)"
    ssh-keygen -lf "$COMPY_KEYSCAN_PENDING" 2>/dev/null || cat "$COMPY_KEYSCAN_PENDING"
}

compy_host_is_pinned() {
    # Quiet: return 1 if not pinned or if host is not configured yet.
    # Do not ynh_die — this is also called from getters.
    _compy_paths
    local host sport
    host="$(ynh_app_setting_get --key=compy_vps_host 2>/dev/null || true)"
    sport="$(ynh_app_setting_get --key=compy_ssh_port 2>/dev/null || true)"
    sport="${sport:-22}"
    [[ -n "$host" && -s "$COMPY_KNOWN_HOSTS" ]] || return 1
    ssh-keygen -F "[${host}]:${sport}" -f "$COMPY_KNOWN_HOSTS" >/dev/null 2>&1 \
        || ssh-keygen -F "$host" -f "$COMPY_KNOWN_HOSTS" >/dev/null 2>&1
}

compy_pin_pending_host() {
    _compy_paths
    _compy_require_host
    [[ -s "$COMPY_KEYSCAN_PENDING" ]] \
        || ynh_die --message="Click Test connection first, compare the fingerprint, then pin the host key."
    mkdir -p "$COMPY_SSH_DIR"
    touch "$COMPY_KNOWN_HOSTS"
    # Drop any previous key for this host (rotation / typo) then append.
    ssh-keygen -R "[${COMPY_HOST}]:${COMPY_SPORT}" -f "$COMPY_KNOWN_HOSTS" >/dev/null 2>&1 || true
    ssh-keygen -R "$COMPY_HOST" -f "$COMPY_KNOWN_HOSTS" >/dev/null 2>&1 || true
    cat "$COMPY_KEYSCAN_PENDING" >>"$COMPY_KNOWN_HOSTS"
    chmod 600 "$COMPY_KNOWN_HOSTS"
    rm -f "${COMPY_KNOWN_HOSTS}.old" 2>/dev/null || true
    _compy_set compy_host_pinned "1"
    ynh_print_info "Pinned the SSH host key for ${COMPY_HOST}:${COMPY_SPORT}. Future connections will refuse a different key (good: that would be a warning sign)."
}

# Run a remote command as the configured user, with sudo -n when not root.
# Host key must already be pinned (StrictHostKeyChecking=yes).
# The command is always run under `bash -c` so callers can pass shell
# constructs (pipes, if/then). stdin is not forwarded (ssh -n and
# </dev/null): a YunoHost action's stdin can stay open and would
# otherwise hang the SSH session and leave an operation log stuck.
# A hard `timeout` is a last resort if the VPS stops responding.
# Set COMPY_SSH_TIMEOUT (seconds) to override the default (90).
# Returns 124 on timeout. Callers should treat that as a failure and
# use ynh_die with a plain message; details are in Tools > Logs.
compy_ssh() {
    _compy_paths
    _compy_require_host
    compy_ensure_ssh_key
    compy_ssh_base_opts
    compy_host_is_pinned || ynh_die --message="The VPS SSH host key is not pinned yet. Click Test connection, check the fingerprint against the provider console, then click Pin host key. If a log entry stays open, see Tools > Logs or run: sudo systemctl restart yunohost-api"
    local remote_cmd="$1"
    local timeout_s="${COMPY_SSH_TIMEOUT:-90}"
    local remote
    # printf %q so quotes and semicolons in the command stay one argv.
    if [[ "$COMPY_USER" == "root" ]]; then
        remote="bash -c $(printf '%q' "$remote_cmd")"
    else
        # -n: never prompt for a password. Fail clearly if sudo is not passwordless.
        remote="sudo -n -- bash -c $(printf '%q' "$remote_cmd")"
    fi
    local rc=0
    timeout --signal=TERM --kill-after=10 "$timeout_s" \
        ssh -n "${COMPY_SSH_OPTS[@]}" \
        -o "StrictHostKeyChecking=yes" \
        "${COMPY_USER}@${COMPY_HOST}" \
        "$remote" \
        </dev/null || rc=$?
    if [[ $rc -eq 124 || $rc -eq 137 ]]; then
        ynh_print_err "SSH to ${COMPY_USER}@${COMPY_HOST} timed out after ${timeout_s}s. See Tools > Logs for details. If a log entry stays open, run: sudo systemctl restart yunohost-api"
        return 124
    fi
    return "$rc"
}

compy_ssh_script() {
    # Usage: compy_ssh_script ARG...
    # Feeds the VPS setup script on stdin: `bash -s -- args`.
    _compy_paths
    _compy_require_host
    compy_ensure_ssh_key
    compy_ssh_base_opts
    compy_host_is_pinned || ynh_die --message="The VPS SSH host key is not pinned yet. Click Test connection, check the fingerprint, then click Pin host key. If a log entry stays open, see Tools > Logs or run: sudo systemctl restart yunohost-api"
    [[ -f "$COMPY_VPS_SCRIPT" ]] || ynh_die --message="The VPS setup script was not found at $COMPY_VPS_SCRIPT. Reinstall or upgrade the app so conf/vps_setup.sh is shipped. See Tools > Logs for details."
    # ssh(1) joins the remote command into a string that the remote shell
    # evaluates. A port list contains ";" and would otherwise be split.
    local quoted="" arg
    for arg in "$@"; do
        quoted+=" $(printf '%q' "$arg")"
    done
    local remote
    if [[ "$COMPY_USER" == "root" ]]; then
        remote="bash -s --${quoted}"
    else
        remote="sudo -n -- bash -s --${quoted}"
    fi
    # apt on a fresh VPS can take several minutes. 600s is the hard cap
    # so a stalled install cannot leave a YunoHost action log open.
    # stdin is the setup script (do not use ssh -n here).
    local timeout_s="${COMPY_SSH_SCRIPT_TIMEOUT:-600}"
    local rc=0
    timeout --signal=TERM --kill-after=15 "$timeout_s" \
        ssh "${COMPY_SSH_OPTS[@]}" \
        -o "StrictHostKeyChecking=yes" \
        "${COMPY_USER}@${COMPY_HOST}" \
        "$remote" \
        <"$COMPY_VPS_SCRIPT" || rc=$?
    if [[ $rc -eq 124 || $rc -eq 137 ]]; then
        ynh_print_err "The VPS setup script timed out after ${timeout_s}s. See Tools > Logs for details. If a log entry stays open, run: sudo systemctl restart yunohost-api"
        return 124
    fi
    return "$rc"
}

# ---------------------------- WG client conf ----------------------------

COMPY_MTU="${COMPY_MTU:-1420}"
COMPY_IP_CHECK_URL="${COMPY_IP_CHECK_URL:-https://ip.yunohost.org}"
COMPY_VERIFY_HANDSHAKE_TRIES="${COMPY_VERIFY_HANDSHAKE_TRIES:-15}"

_compy_second_host() {
    # Given a CIDR (10.99.0.0/24) print the second host (10.99.0.2) and the
    # first host (10.99.0.1) as: first second prefix. Uses python3.
    python3 -c '
import sys, ipaddress
net = ipaddress.ip_network(sys.argv[1], strict=False)
hosts = list(net.hosts())
if len(hosts) < 2:
    sys.exit("subnet too small")
print(hosts[0], hosts[1], net.prefixlen, net.with_prefixlen)
' "$1"
}

# Auto list: connected IPv4 subnets plus RFC1918, link-local, and CGNAT
# (100.64.0.0/10, used as the WAN on Starlink). These stay in the main
# routing table so LAN / underlay access is never swallowed by 0.0.0.0/0.
compy_default_bypass_nets() {
    python3 -c '
import subprocess, ipaddress, sys

defaults = [
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("169.254.0.0/16"),
    ipaddress.ip_network("100.64.0.0/10"),
]
seen = list(defaults)
try:
    out = subprocess.check_output(["ip", "-4", "-o", "route", "show", "table", "main"], text=True)
except Exception:
    out = ""
for line in out.splitlines():
    parts = line.split()
    if not parts or parts[0] in ("default", "unicast"):
        continue
    # "default" already skipped; a line starts with the prefix or "nexthop"
    prefix = parts[0]
    dev = ""
    if "dev" in parts:
        dev = parts[parts.index("dev") + 1]
    if dev in ("lo", "compy", "wg0"):
        continue
    try:
        net = ipaddress.ip_network(prefix, strict=False)
    except Exception:
        continue
    if net.version != 4 or net.prefixlen == 0 or net.is_multicast or net.is_unspecified:
        continue
    if any(net == x for x in seen):
        continue
    seen.append(net)
print(", ".join(str(n) for n in seen))
'
}

compy_current_bypass_nets() {
    local saved
    saved="$(_compy_setting compy_bypass_nets || true)"
    if [[ -z "$saved" ]]; then
        saved="$(compy_default_bypass_nets)"
    fi
    printf '%s' "$saved"
}

compy_resolve_ipv4() {
    # Resolve a host or pass through an IPv4 address. Empty on failure.
    # getaddrinfo has no native timeout; wrap the process so DNS cannot hang
    # a getter or an action (and leave a YunoHost log open).
    timeout --signal=TERM --kill-after=2 10 python3 -c '
import socket, sys
host = (sys.argv[1] or "").strip()
if not host:
    sys.exit(0)
try:
    print(socket.getaddrinfo(host, None, socket.AF_INET)[0][4][0])
except Exception:
    sys.exit(0)
' "$1" || true
}

compy_save_underlay_and_endpoint() {
    # Must be called BEFORE wg-quick up, while the home WAN default is active.
    _compy_paths
    local line via dev underlay
    line="$(ip -4 route show default table main 2>/dev/null | awk '
        /^default/ {
            via=""; dev=""; metric=0+0;
            for (i=1;i<=NF;i++) {
                if ($i=="via") via=$(i+1);
                if ($i=="dev") dev=$(i+1);
                if ($i=="metric") metric=$(i+1);
            }
            if (dev != "" && dev != "compy" && dev != "wg0") {
                printf "%s\t%s\t%s\n", metric, via, dev;
            }
        }' | sort -n | head -1)"
    via="$(printf '%s' "$line" | cut -f2)"
    dev="$(printf '%s' "$line" | cut -f3)"
    underlay=""
    if [[ -n "$dev" && -n "$via" ]]; then
        underlay="via ${via} dev ${dev}"
    elif [[ -n "$dev" ]]; then
        underlay="dev ${dev}"
    fi
    if [[ -n "$underlay" ]]; then
        printf '%s\n' "$underlay" >"$install_dir/compy_underlay.route"
        chmod 600 "$install_dir/compy_underlay.route"
    else
        rm -f "$install_dir/compy_underlay.route"
        ynh_print_err "Could not detect the current IPv4 default route; LAN connected routes will still be kept by wg-quick, but extra bypass routes may be skipped."
    fi

    local host ep
    # Prefer the Endpoint written in the tunnel conf (client mode has no
    # compy_vps_host); fall back to the VPS host setting.
    host="$(compy_conf_endpoint_host "$COMPY_CONF")"
    [[ -n "$host" ]] || host="$(_compy_setting compy_vps_host || true)"
    ep="$(compy_resolve_ipv4 "$host")"
    if [[ -n "$ep" ]]; then
        printf '%s\n' "$ep" >"$install_dir/compy_endpoint"
        chmod 600 "$install_dir/compy_endpoint"
    else
        rm -f "$install_dir/compy_endpoint"
    fi

    printf '%s\n' "$(compy_current_bypass_nets)" >"$install_dir/compy_bypass_nets"
    chmod 600 "$install_dir/compy_bypass_nets"
}

# Host part of "Endpoint = host:port" in a wg-quick conf (IPv4 or name).
compy_conf_endpoint_host() {
    local conf="$1" v
    [[ -f "$conf" ]] || return 0
    v="$(awk -F= 'tolower($1) ~ /^[[:space:]]*endpoint[[:space:]]*$/ {sub(/^[^=]*=/, ""); gsub(/[[:space:]]/, ""); print; exit}' "$conf")"
    v="${v%:*}"
    v="${v#[}"
    v="${v%]}"
    printf '%s' "$v"
}

compy_write_client_conf() {
    # Args: server_pubkey endpoint_host endpoint_port server_ip peer_ip prefixlen subnet
    # Full-tunnel IPv4: AllowedIPs=0.0.0.0/0 and Table=auto (wg-quick default).
    # wg-quick then installs an fwmark and `ip rule ... suppress_prefixlength 0`,
    # so more-specific routes in table main (connected LAN, Starlink CGNAT
    # underlay, static routes) keep working, and WireGuard's own packets
    # (fwmarked) still use the home WAN to reach the endpoint.
    # A computed AllowedIPs list that "subtracts" RFC1918/CGNAT is more
    # brittle: it can miss a connected subnet or the Starlink underlay and
    # cut off LAN/SSH. We still install extra main-table routes for the
    # panel bypass list and the endpoint /32 (PostUp) as belt and braces.
    # IPv6 is not tunnelled; PostUp blackholes the IPv6 default route.
    # Do not set DNS= (YunoHost's local resolver must keep running).
    _compy_paths
    compy_ensure_wg_keys
    local server_pub="$1" endpoint_host="$2" endpoint_port="$3"
    local server_ip="$4" peer_ip="$5" prefixlen="$6" subnet="$7"
    local priv
    _compy_is_wg_key "$server_pub" || ynh_die --message="The VPS returned an invalid server public key."
    if [[ -f "$COMPY_CONF" ]]; then
        cp -a "$COMPY_CONF" "${COMPY_CONF}.bak"
    fi
    umask 077
    # Keep the private key out of the YunoHost debug log (scripts run with xtrace).
    _compy_xtrace_off
    priv="$(tr -d '\n' <"$COMPY_WG_KEY")"
    cat >"$COMPY_CONF" <<EOF
[Interface]
# Generated by The Gate (full-tunnel IPv4). Do not set DNS= or Table=off.
# AllowedIPs 0.0.0.0/0 + wg-quick Table=auto keeps connected LAN/underlay
# routes via suppress_prefixlength 0. PostUp adds the bypass-list routes
# and blackholes IPv6 default egress. Tunnel subnet is ${subnet}.
Address = ${peer_ip}/${prefixlen}
PrivateKey = ${priv}
MTU = ${COMPY_MTU}
PostUp = ${install_dir}/compy_route_up.sh %i
PostDown = ${install_dir}/compy_route_down.sh %i

[Peer]
PublicKey = ${server_pub}
Endpoint = ${endpoint_host}:${endpoint_port}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    priv=""
    _compy_xtrace_restore
    chown root:root "$COMPY_CONF"
    chmod 600 "$COMPY_CONF"
}

compy_install_watchdog_units() {
    local pkg dest_svc dest_tmr
    pkg="$(compy_pkg_dir)"
    dest_svc="/etc/systemd/system/compy-watchdog.service"
    dest_tmr="/etc/systemd/system/compy-watchdog.timer"
    [[ -n "${install_dir:-}" ]] || return 0
    if [[ -f "$pkg/conf/compy-watchdog.service" ]]; then
        sed "s|__INSTALL_DIR__|${install_dir}|g" "$pkg/conf/compy-watchdog.service" >"$dest_svc"
        chmod 644 "$dest_svc"
    fi
    if [[ -f "$pkg/conf/compy-watchdog.timer" ]]; then
        cp "$pkg/conf/compy-watchdog.timer" "$dest_tmr"
        chmod 644 "$dest_tmr"
    fi
    systemctl daemon-reload || true
}

compy_enable_watchdog() {
    compy_install_watchdog_units
    systemctl enable --now compy-watchdog.timer >/dev/null 2>&1 || true
}

compy_disable_watchdog() {
    systemctl disable --now compy-watchdog.timer >/dev/null 2>&1 || true
}

compy_stop_tunnel() {
    _compy_paths
    systemctl stop "wireguard_client@${COMPY_IF}.service" 2>/dev/null || true
    if ip link show dev "$COMPY_IF" >/dev/null 2>&1; then
        wg-quick down "$COMPY_CONF" 2>/dev/null || true
    fi
}

compy_bring_up_tunnel() {
    _compy_paths
    [[ -f "$COMPY_CONF" ]] || ynh_die --message="Missing $COMPY_CONF"
    [[ -x "$install_dir/compy_route_up.sh" ]] || ynh_die --message="Missing $install_dir/compy_route_up.sh. Upgrade or reinstall the app so the route helpers are shipped."
    compy_save_underlay_and_endpoint
    # Always stop first: systemctl start on a RemainAfterExit oneshot is a
    # no-op if the unit is already active, and a half-up interface must not
    # be left in place.
    compy_stop_tunnel
    # Do not enable at boot until verify-then-commit succeeds.
    if ! systemctl start "wireguard_client@${COMPY_IF}.service"; then
        ynh_print_err "Failed to start wireguard_client@${COMPY_IF}. The default route was not committed. Check journalctl -u wireguard_client@${COMPY_IF}."
        return 1
    fi
    return 0
}

compy_commit_tunnel() {
    _compy_paths
    ynh_app_setting_set --key="${COMPY_IF}_atboot" --value=1
    ynh_app_setting_set --key="compy_full_tunnel" --value=1
    systemctl enable --quiet "wireguard_client@${COMPY_IF}.service" || true
    yunohost service add "wireguard_client@${COMPY_IF}" \
        --description="The Gate tunnel (WireGuard client ${COMPY_IF}, full tunnel)" \
        --test_status="wg | grep \"interface: ${COMPY_IF}\" -q" 2>/dev/null || true
    rm -f "$install_dir/compy_watchdog_tripped" "${COMPY_CONF}.bak"
    compy_enable_watchdog
}

compy_rollback_tunnel() {
    # Take the new tunnel down, restore the previous conf if any, and try to
    # bring the previous (usually split-tunnel) conf back so the box is no
    # worse than before. Never enable-at-boot here.
    local reason="${1:-verification failed}"
    _compy_paths
    ynh_print_err "Rolling back the full-tunnel config: $reason"
    compy_stop_tunnel
    systemctl disable --quiet "wireguard_client@${COMPY_IF}.service" 2>/dev/null || true
    ynh_app_setting_set --key="${COMPY_IF}_atboot" --value=0
    ynh_app_setting_set --key="compy_full_tunnel" --value=0
    if [[ -f "${COMPY_CONF}.bak" ]]; then
        mv -f "${COMPY_CONF}.bak" "$COMPY_CONF"
        ynh_print_info "Restored the previous WireGuard client config."
        systemctl start "wireguard_client@${COMPY_IF}.service" 2>/dev/null || true
    else
        rm -f "$COMPY_CONF"
    fi
}

compy_verify_full_tunnel() {
    # Handshake + ping the VPS tunnel IP + confirm ip.yunohost.org sees the
    # VPS public IPv4. Any failure should be followed by a rollback.
    local server_ip="$1"
    local expect_ip="${2:-}"
    local handshake _try seen
    for ((_try=1; _try<=COMPY_VERIFY_HANDSHAKE_TRIES; _try++)); do
        handshake="$(wg show "$COMPY_IF" latest-handshakes 2>/dev/null | awk '{print $2; exit}')"
        if [[ "$handshake" =~ ^[0-9]+$ ]] && ((handshake > 0)); then
            ynh_print_info "WireGuard handshake is up (latest-handshakes=$handshake)."
            break
        fi
        sleep 2
        handshake=""
    done
    if [[ ! "$handshake" =~ ^[0-9]+$ ]] || ((handshake == 0)); then
        printf '%s' "No WireGuard handshake with the VPS after $((COMPY_VERIFY_HANDSHAKE_TRIES * 2)) seconds. Check the provider firewall (allow UDP $(_compy_setting compy_wg_port)) and journalctl -u wireguard_client@${COMPY_IF}."
        return 1
    fi
    if ! ping -c 3 -W 3 "$server_ip" >/dev/null 2>&1; then
        printf '%s' "Handshake is up but ping to ${server_ip} (VPS tunnel address) failed."
        return 1
    fi
    ynh_print_info "Ping to ${server_ip} (VPS tunnel address) succeeded."

    if [[ -z "$expect_ip" ]]; then
        expect_ip="$(_compy_setting compy_public_ip || true)"
    fi
    if [[ -z "$expect_ip" ]]; then
        expect_ip="$(compy_resolve_ipv4 "$(_compy_setting compy_vps_host || true)")"
    fi

    local seen_ip=""
    if command -v curl >/dev/null 2>&1; then
        seen_ip="$(curl -4 -fsS --max-time 15 "$COMPY_IP_CHECK_URL" 2>/dev/null | tr -d '[:space:]' || true)"
    else
        seen_ip="$(python3 -c '
import sys, urllib.request
url = sys.argv[1]
try:
    print(urllib.request.urlopen(url, timeout=15).read().decode().strip())
except Exception:
    sys.exit(0)
' "$COMPY_IP_CHECK_URL" || true)"
    fi
    if [[ ! "$seen_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '%s' "Could not read a public IPv4 from ${COMPY_IP_CHECK_URL} through the tunnel (got '${seen_ip:-empty}'). Outbound MASQUERADE on the VPS may have failed."
        return 1
    fi
    ynh_print_info "${COMPY_IP_CHECK_URL} returned ${seen_ip}."
    if [[ -n "$expect_ip" && "$seen_ip" != "$expect_ip" ]]; then
        printf '%s' "Public IPv4 through the tunnel is ${seen_ip}, but the VPS is ${expect_ip}. The default route is not going through the VPS as expected."
        return 1
    fi
    if [[ -z "$expect_ip" ]]; then
        ynh_print_err "Could not determine the VPS public IP to compare against; accepting ${seen_ip} from ${COMPY_IP_CHECK_URL}."
    fi
    _compy_set compy_public_ip "$seen_ip"
    return 0
}

compy_start_and_verify() {
    local server_ip="$1"
    local expect_ip="${2:-}"
    local reason=""
    if ! compy_bring_up_tunnel; then
        reason="Failed to start wireguard_client@${COMPY_IF}. The default route was not committed. Check journalctl -u wireguard_client@${COMPY_IF}."
        _compy_set compy_last_result "fail: $reason"
        compy_rollback_tunnel "$reason"
        COMPY_VERIFY_FAIL_REASON="$reason"
        return 1
    fi
    set +e
    reason="$(compy_verify_full_tunnel "$server_ip" "$expect_ip")"
    local rc=$?
    set -e
    if [[ $rc -ne 0 ]]; then
        _compy_set compy_last_result "fail: $reason"
        compy_rollback_tunnel "$reason"
        ynh_print_err "Full-tunnel verification failed and the change was rolled back (your Compy should be using the home internet path again; LAN was not moved). ${reason}"
        COMPY_VERIFY_FAIL_REASON="$reason"
        return 1
    fi
    compy_commit_tunnel
    return 0
}

# ---------------------------- result parsing ----------------------------

compy_parse_result() {
    # Reads a captured script output file, sets COMPY_RESULT_* globals.
    local out_file="$1"
    COMPY_RESULT_STATUS="$(awk -F= '/^COMPY_RESULT=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_ERROR="$(awk -F= '/^COMPY_ERROR=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_PUBKEY="$(awk -F= '/^COMPY_SERVER_PUBKEY=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_WG_PORT="$(awk -F= '/^COMPY_ENDPOINT_PORT=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_SERVER_IP="$(awk -F= '/^COMPY_WG_SERVER_IP=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_PEER_IP="$(awk -F= '/^COMPY_WG_PEER_IP=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_SUBNET="$(awk -F= '/^COMPY_WG_SUBNET=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_PUBLIC_IP="$(awk -F= '/^COMPY_PUBLIC_IP=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_EXTRA_PEERS="$(awk -F= '/^COMPY_EXTRA_PEERS=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_ALLOW_PEER_TRAFFIC="$(awk -F= '/^COMPY_ALLOW_PEER_TRAFFIC=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    # gate3 keys (empty when an older VPS script answered).
    COMPY_RESULT_MAIN_IP="$(awk -F= '/^COMPY_MAIN_IP=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_HOME_PUBKEY="$(awk -F= '/^COMPY_HOME_PUBKEY=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_SNAT_DNAT="$(awk -F= '/^COMPY_SNAT_DNAT=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_PORTS="$(awk -F= '/^COMPY_PORTS=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_HOSTS_COUNT="$(awk -F= '/^COMPY_HOSTS_COUNT=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_STATE_FOUND="$(awk -F= '/^COMPY_STATE_FOUND=/{sub(/^[^=]+=/,""); print}' "$out_file" | tail -1)"
    COMPY_RESULT_HOSTS="$(awk '/^COMPY_HOST=/{sub(/^COMPY_HOST=/,""); print}' "$out_file")"
    COMPY_RESULT_WARNINGS="$(awk '/^COMPY_WARNING=/{sub(/^COMPY_WARNING=/,""); print}' "$out_file")"
}

# Append --allow-peer-traffic, --extra-peer / --clear-extra-peers and
# --host / --clear-hosts to the nameref array given as $1, from the saved
# config-panel settings.
# An empty list is only sent as --clear-* once this server has synced that
# list with the VPS (compy_*_synced=1). Otherwise the args are omitted and
# the VPS keeps its saved list, so a fresh or upgraded controller never
# wipes peers/hosts it does not know about.
compy_append_vps_peer_args() {
    local -n _compy_peer_args=$1
    local allow raw line count=0
    allow="$(_compy_setting compy_allow_peer_traffic || true)"
    [[ "$allow" == "1" ]] || allow=0
    _compy_peer_args+=(--allow-peer-traffic "$allow")
    raw="$(_compy_setting compy_extra_peers || true)"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -n "$line" && "$line" != \#* ]] || continue
        _compy_peer_args+=(--extra-peer "$line")
        count=$((count + 1))
    done <<<"$raw"
    if [[ $count -eq 0 ]]; then
        if [[ "$(_compy_setting compy_peers_synced || true)" == "1" ]]; then
            _compy_peer_args+=(--clear-extra-peers)
        else
            ynh_print_info "Extra peers list is empty and was never synced from this server: the VPS keeps its saved extra peers."
        fi
    fi
    compy_append_vps_host_args "$1"
}

# After a successful VPS run, rewrite the panel field as KEY=IP lines so the
# assigned addresses are visible, and keep the allow-peer-traffic flag in sync.
_compy_store_extra_peers_from_result() {
    local allow="${COMPY_RESULT_ALLOW_PEER_TRAFFIC:-}"
    if [[ "$allow" == "0" || "$allow" == "1" ]]; then
        _compy_set compy_allow_peer_traffic "$allow"
    fi
    local raw="${COMPY_RESULT_EXTRA_PEERS:-}"
    if [[ -z "$raw" ]]; then
        _compy_set compy_extra_peers ""
        return 0
    fi
    local out="" item ip key
    local -a items=()
    # Split on commas without changing IFS: a changed IFS would leak into the
    # YunoHost helper called below and break its argument parsing.
    IFS=',' read -r -a items <<<"$raw"
    for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [[ -n "$item" ]] || continue
        ip="${item%%:*}"
        key="${item#*:}"
        if [[ -n "$out" ]]; then
            out+=$'\n'
        fi
        out+="${key}=${ip}"
    done
    _compy_set compy_extra_peers "$out"
}

# Store the VPS's canonical host list (with keys and tunnel IPs) in the panel.
_compy_store_hosts_from_result() {
    # An older VPS script does not print COMPY_HOSTS_COUNT: leave the panel alone.
    [[ -n "${COMPY_RESULT_HOSTS_COUNT:-}" ]] || return 0
    _compy_set compy_hosts "${COMPY_RESULT_HOSTS:-}"
    _compy_set compy_hosts_synced 1
}

compy_run_vps_setup() {
    compy_run_vps_setup_raw "$@"
    compy_store_vps_result
}

# Run the VPS script over SSH and parse its result; die on failure.
# Stores nothing except compy_last_result on failure.
compy_run_vps_setup_raw() {
    local extra_args=("$@")
    local out rc=0
    out="$(mktemp)"
    set +e
    compy_ssh_script "${extra_args[@]}" >"$out" 2>"${out}.err"
    rc=$?
    set -e
    if [[ -s "${out}.err" ]]; then
        ynh_print_info "VPS script messages:"
        # Trim to a reasonable size for the admin UI.
        tail -n 80 "${out}.err" | while IFS= read -r line; do
            ynh_print_info "  $line"
        done
    fi
    if ! grep -q '^COMPY_RESULT=' "$out"; then
        _compy_set compy_last_result "fail: no COMPY_RESULT in script output (ssh rc=$rc)"
        tail -n 20 "$out" "${out}.err" >/tmp/compy-setup-tail 2>/dev/null || true
        local hint="The VPS may have refused sudo, apt may have failed, or the SSH connection dropped."
        if [[ $rc -eq 124 || $rc -eq 137 ]]; then
            hint="The SSH session timed out. See Tools > Logs. If a log entry stays open, run: sudo systemctl restart yunohost-api"
        fi
        ynh_die --message="The VPS script did not return a COMPY_RESULT line (ssh exit $rc). $hint"
    fi
    compy_parse_result "$out"
    rm -f "$out" "${out}.err"
    if [[ "$COMPY_RESULT_STATUS" != "ok" || "$rc" -ne 0 ]]; then
        _compy_set compy_last_result "fail: ${COMPY_RESULT_ERROR:-unknown} (rc=$rc)"
        ynh_die --message="VPS setup failed: ${COMPY_RESULT_ERROR:-unknown error (exit $rc)}. See Tools > Logs for details."
    fi
    local w
    while IFS= read -r w; do
        [[ -n "$w" ]] || continue
        ynh_print_warn "VPS warning: $w"
    done <<<"${COMPY_RESULT_WARNINGS:-}"
}

# Save a successful setup/re-sync result in the app settings and refresh
# the generated host confs.
compy_store_vps_result() {
    _compy_paths
    _compy_set compy_last_result "ok"
    _compy_set compy_server_pubkey "$COMPY_RESULT_PUBKEY"
    _compy_set compy_server_ip "$COMPY_RESULT_SERVER_IP"
    if [[ -n "${COMPY_RESULT_MAIN_IP:-}" ]]; then
        _compy_set compy_main_ip "$COMPY_RESULT_MAIN_IP"
    fi
    # compy_peer_ip / compy_public_ip describe THIS server's own tunnel. Only
    # take them from the VPS when this server is the home peer (not when it
    # manages a Gate whose home peer is another box).
    local own_pub=""
    [[ -f "$COMPY_WG_PUB" ]] && own_pub="$(tr -d '\n' <"$COMPY_WG_PUB")"
    if [[ -z "${COMPY_RESULT_HOME_PUBKEY:-}" || "$COMPY_RESULT_HOME_PUBKEY" == "$own_pub" ]]; then
        _compy_set compy_peer_ip "${COMPY_RESULT_PEER_IP:-}"
        if [[ -n "${COMPY_RESULT_PUBLIC_IP:-}" ]]; then
            _compy_set compy_public_ip "$COMPY_RESULT_PUBLIC_IP"
        fi
    fi
    _compy_store_extra_peers_from_result
    _compy_set compy_peers_synced 1
    _compy_store_hosts_from_result
    compy_write_host_confs || ynh_print_warn "Could not write the host client configs; use 'Write host configs' later."
}

# ---------------------------- getters ----------------------------

# Custom getters are captured by ynh_app_config_show as YAML under
# "<option>:". A raw line such as "tcp:25,80,443;udp:" is parsed as a
# mapping (the trailing colon) and YunoHost then does setattr(option, key, ...)
# which raises: TextOption object has no field "tcp:25,80...;udp".
# Always return a quoted `value:` so the core treats it as the option value.
_compy_return_value() {
    python3 -c 'import json,sys; sys.stdout.write("value: " + json.dumps(sys.argv[1]) + "\n")' "$1"
}


get__compy_ssh_pubkey() {
    compy_ensure_ssh_key
    _compy_return_value "$(tr -d '\n' <"$COMPY_SSH_PUB")"
}

get__compy_host_fingerprint() {
    _compy_paths
    local body style
    if compy_host_is_pinned 2>/dev/null; then
        style="success"
        body="The SSH host key is pinned for $(_compy_setting compy_vps_host):$(_compy_setting compy_ssh_port). A later change of this fingerprint will be refused."
        if [[ -s "$COMPY_KNOWN_HOSTS" ]]; then
            body="${body}

$(ssh-keygen -lf "$COMPY_KNOWN_HOSTS" 2>/dev/null | sed 's/^/  /' || true)"
        fi
    elif [[ -s "$COMPY_KEYSCAN_PENDING" ]]; then
        style="warning"
        body="Last Test connection fingerprints (NOT pinned yet). Compare these with the provider console, then click Pin host key.

$(compy_fingerprint_text | sed 's/^/  /')"
    else
        style="warning"
        body="SSH host key is not pinned yet. Click Test connection."
    fi
    cat <<EOF
style: ${style}
ask:
  en: |
$(printf '%s\n' "$body" | sed 's/^/    /')
EOF
}

get__compy_ports() {
    local saved
    saved="$(_compy_setting compy_ports || true)"
    if [[ -z "$saved" ]]; then
        saved="$(compy_default_ports)"
        _compy_set compy_ports "$saved"
    fi
    _compy_return_value "$saved"
}

get__compy_ports_preview() {
    local ports
    ports="$(_compy_setting compy_ports || true)"
    [[ -n "$ports" ]] || ports="$(compy_default_ports)"
    cat <<EOF
style: info
ask:
  en: |
    Will be forwarded from the VPS public IP to your Compy's WireGuard address:
    \`${ports}\`

    The VPS SSH port and the WireGuard UDP port are never forwarded. The home SSH port is left out of the default list on purpose.
EOF
}

get__compy_bypass_nets() {
    local saved
    saved="$(_compy_setting compy_bypass_nets || true)"
    if [[ -z "$saved" ]]; then
        saved="$(compy_default_bypass_nets)"
        _compy_set compy_bypass_nets "$saved"
    fi
    _compy_return_value "$saved"
}

# WireGuard's operstate is often "unknown"; use the ip-link flags instead.
_compy_link_is_up() {
    local ifname="${1:-$COMPY_IF}"
    local flags
    flags="$(ip -o link show dev "$ifname" 2>/dev/null || true)"
    [[ -n "$flags" ]] || return 1
    # Flags look like: 4: compy: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1420 ...
    [[ "$flags" == *"<UP,"* || "$flags" == *",UP,"* || "$flags" == *",UP>"* || "$flags" == *"<UP>"* ]]
}

get__compy_status() {
    _compy_paths
    local style="info"
    local body="The Gate tunnel has not been set up yet."
    local last handshake ping_s="" mode_s="" ip_s="" wd_s=""
    last="$(_compy_setting compy_last_result || true)"
    local server_ip public_ip
    server_ip="$(_compy_setting compy_server_ip || true)"
    public_ip="$(_compy_setting compy_public_ip || true)"

    if [[ -f "$COMPY_CONF" ]]; then
        if grep -q '^AllowedIPs *= *0\.0\.0\.0/0' "$COMPY_CONF"; then
            mode_s=" This is a full-tunnel config: all IPv4 internet should leave through the VPS. LAN, RFC1918, and CGNAT/Starlink subnets stay on the home network."
        else
            mode_s=" The current config is still split-tunnel (only the WireGuard subnet). Re-run Connect and set up the VPS to switch to full tunnel; that step verifies connectivity and rolls back if it fails."
        fi
    fi

    if [[ -f "$install_dir/compy_watchdog_tripped" ]]; then
        style="warning"
        wd_s=" The watchdog stopped The Gate tunnel ($(tr -d '\n' <"$install_dir/compy_watchdog_tripped")). Internet should be back on the home WAN. Start the tunnel again after the VPS is healthy."
    fi

    if [[ -f "$COMPY_CONF" ]] && wg show "$COMPY_IF" >/dev/null 2>&1; then
        handshake="$(wg show "$COMPY_IF" latest-handshakes 2>/dev/null | awk '{print $2; exit}')"
        local link_s="down"
        if _compy_link_is_up "$COMPY_IF"; then
            link_s="up"
        fi
        if [[ "$handshake" =~ ^[0-9]+$ ]] && ((handshake > 0)); then
            local ago=$(( $(date +%s) - handshake ))
            if ((ago < 180)); then
                style="success"
                body="The Gate tunnel (${COMPY_IF}) is ${link_s}. Last handshake ${ago}s ago."
            else
                style="warning"
                body="The Gate tunnel (${COMPY_IF}) is ${link_s}, but the last handshake was ${ago}s ago (WireGuard usually refreshes every ~25s with PersistentKeepalive). The VPS may be unreachable; if this lasts a few minutes the watchdog will take the tunnel down to restore home internet."
            fi
        elif [[ "$link_s" == "up" ]]; then
            style="warning"
            body="The Gate tunnel (${COMPY_IF}) is up, but there is no handshake yet."
        else
            style="warning"
            body="The Gate tunnel (${COMPY_IF}) is configured but the interface is down."
        fi
        if [[ -n "$server_ip" ]] && ping -c 1 -W 2 "$server_ip" >/dev/null 2>&1; then
            ping_s=" Ping to ${server_ip} succeeded."
        elif [[ -n "$server_ip" ]]; then
            ping_s=" Ping to ${server_ip} failed."
        fi
        body="${body}${ping_s}${mode_s}"
        if [[ -n "$public_ip" ]]; then
            ip_s=" Last confirmed public IPv4 (ip.yunohost.org): ${public_ip}."
            body="${body}${ip_s}"
        fi
    else
        body="The Gate tunnel has not been set up yet, or it is stopped.${mode_s}${wd_s}"
    fi
    local extra_s allow_s extra_n
    extra_s="$(_compy_setting compy_extra_peers || true)"
    allow_s="$(_compy_setting compy_allow_peer_traffic || true)"
    if [[ -n "$extra_s" ]]; then
        extra_n="$(printf '%s\n' "$extra_s" | awk 'NF && $1 !~ /^#/' | wc -l | tr -d ' ')"
        body="${body} Extra peers configured: ${extra_n}."
    fi
    if [[ "$allow_s" == "1" ]]; then
        body="${body} Traffic between peers is allowed on the VPS."
    fi
    local hosts_s hosts_n override_s
    if [[ "$(compy_mode)" == "client" ]]; then
        body="Mode: client (imported config; this server never changes the VPS). ${body}"
    else
        hosts_s="$(_compy_setting compy_hosts || true)"
        if [[ -n "$hosts_s" ]]; then
            hosts_n="$(printf '%s\n' "$hosts_s" | awk 'NF && $1 !~ /^#/' | wc -l | tr -d ' ')"
            body="${body} Additional hosts: ${hosts_n} (client configs in ${install_dir}/hosts/)."
        fi
        override_s="$(_compy_setting compy_home_pubkey_override || true)"
        if [[ -n "$override_s" ]]; then
            body="${body} Adopted Gate: the VPS home peer stays ${override_s:0:8}… (another server); Re-sync keeps it."
        fi
    fi

    if [[ -n "$last" ]]; then
        body="${body}

Last setup result: ${last}"
    fi
    cat <<EOF
style: ${style}
ask:
  en: |
$(printf '%s\n' "$body" | sed 's/^/    /')
EOF
}

# ---------------------------- actions ----------------------------

run__compy_regen_ssh_key() {
    _compy_paths
    mkdir -p "$COMPY_SSH_DIR"
    chmod 700 "$COMPY_SSH_DIR"
    rm -f "$COMPY_SSH_KEY" "$COMPY_SSH_PUB"
    compy_ensure_ssh_key
    ynh_print_info "A new SSH key was created. Copy the new public key into the VPS provider panel and remove the old one. The host key pin is unchanged."
}

run__compy_test_ssh() {
    _compy_require_host
    # Persist the form values: the core usually already saved settings for
    # non-null binds when the action runs, but Save is not always clicked.
    # The action section may not include the host fields (they live in
    # [compy.vps]); we rely on saved settings. Ask the admin to Save first
    # if the setting is empty — already handled by _compy_require_host.
    compy_ensure_ssh_key
    compy_keyscan
    ynh_print_info "SSH host fingerprints for ${COMPY_HOST}:${COMPY_SPORT}:"
    local line
    while IFS= read -r line; do
        ynh_print_info "  $line"
    done < <(compy_fingerprint_text)
    ynh_print_info "Compare these with the fingerprint shown in the OVH (or other) console, then click Pin host key."

    if compy_host_is_pinned; then
        ynh_print_info "This host is already pinned. Trying a non-interactive login..."
        # compy_ssh already wraps this in `sudo -n bash -c` (or bash -c as root).
        local probe="id -u && . /etc/os-release && echo COMPY_OS=\$ID \$VERSION_ID"
        local output rc=0
        output="$(compy_ssh "$probe")" || rc=$?
        if [[ $rc -eq 124 ]]; then
            ynh_die --message="SSH to the VPS timed out. See Tools > Logs for details. If a log entry stays open, run: sudo systemctl restart yunohost-api"
        elif [[ $rc -ne 0 ]]; then
            ynh_die --message="Host key is pinned but login or passwordless sudo failed. On OVH Debian, the user is often 'debian' and must have sudo NOPASSWD (cloud-init usually sets this when you install the SSH key). Root login may be disabled. See Tools > Logs for details."
        fi
        ynh_print_info "Login and sudo succeeded. Remote: $output"
    fi
}

run__compy_pin_host() {
    compy_pin_pending_host
}

run__compy_reload_ports() {
    local ports
    ports="$(compy_default_ports)"
    _compy_set compy_ports "$ports"
    ynh_print_info "Reloaded the port list from the YunoHost firewall (safe default, SSH and local-only UDP ports excluded): $ports"
}

run__compy_setup_vps() {
    _compy_require_host
    compy_ensure_ssh_key
    compy_ensure_wg_keys
    compy_host_is_pinned || ynh_die --message="Pin the VPS SSH host key first (Test connection, compare the fingerprint, Pin host key)."

    local ports wg_port wg_subnet peer_pub parsed
    ports="$(_compy_setting compy_ports)"
    wg_port="$(_compy_setting compy_wg_port)"
    wg_subnet="$(_compy_setting compy_wg_subnet)"
    [[ -n "$ports" ]] || ports="$(compy_default_ports)"
    [[ "$wg_port" =~ ^[0-9]+$ ]] || ynh_die --message="WireGuard port is not set."
    [[ -n "$wg_subnet" ]] || ynh_die --message="WireGuard subnet is not set."

    _compy_paths
    peer_pub="$(tr -d '\n' <"$COMPY_WG_PUB")"
    _compy_is_wg_key "$peer_pub" || ynh_die --message="Local WireGuard public key is missing or invalid."
    local replace_home replace_flag=()
    replace_home="$(_compy_setting compy_replace_home || true)"
    if [[ "$replace_home" == "1" ]]; then
        replace_flag=(--replace-home-peer)
        ynh_print_info "Replace home peer is on: this server becomes the home peer of the Gate (the previous home server loses its tunnel and its forwarded ports)."
    elif [[ -n "$(_compy_setting compy_home_pubkey_override || true)" ]]; then
        ynh_die --message="This server adopted a Gate whose home peer is another server. Use Re-sync to manage ports, peers and hosts without moving the home role, or turn on 'Replace home peer', Save, and run this action again to take over."
    fi

    ynh_print_info "Connecting to ${COMPY_USER}@${COMPY_HOST}:${COMPY_SPORT} and running The Gate setup script on the VPS. This can take a few minutes on a fresh Debian image."
    local setup_args=(
        --peer-pubkey "$peer_pub"
        --ports "$ports"
        --wg-port "$wg_port"
        --ssh-port "$COMPY_SPORT"
        --wg-subnet "$wg_subnet"
        "${replace_flag[@]+"${replace_flag[@]}"}"
    )
    compy_append_vps_peer_args setup_args
    compy_run_vps_setup "${setup_args[@]}"
    if [[ "$replace_home" == "1" ]]; then
        # The VPS now has this server as home peer: later runs need no flag.
        _compy_set compy_home_pubkey_override ""
        _compy_set compy_replace_home 0
        replace_flag=()
    fi

    local prefixlen
    parsed="$(_compy_second_host "${COMPY_RESULT_SUBNET:-$wg_subnet}")" \
        || ynh_die --message="Could not parse subnet ${COMPY_RESULT_SUBNET:-$wg_subnet}"
    # parsed: first second prefixlen subnet
    local first second
    read -r first second prefixlen _ <<<"$parsed"
    local peer_ip="${COMPY_RESULT_PEER_IP:-$second}"
    local server_ip="${COMPY_RESULT_SERVER_IP:-$first}"
    local subnet="${COMPY_RESULT_SUBNET:-$wg_subnet}"
    local ep_port="${COMPY_RESULT_WG_PORT:-$wg_port}"

    local public_ip="${COMPY_RESULT_PUBLIC_IP:-}"
    ynh_print_info "VPS is ready. Server public key: ${COMPY_RESULT_PUBKEY}. Writing the full-tunnel client config, bringing it up, and verifying that ip.yunohost.org sees the VPS. If that fails, the change is rolled back."
    compy_write_client_conf "$COMPY_RESULT_PUBKEY" "$COMPY_HOST" "$ep_port" "$server_ip" "$peer_ip" "$prefixlen" "$subnet"
    if ! compy_start_and_verify "$server_ip" "$public_ip"; then
        ynh_die --message="Full-tunnel verification failed and the change was rolled back (your Compy should be using the home internet path again; LAN was not moved). The VPS still SNATs inbound DNATed traffic, so an older split-tunnel config keeps working. ${COMPY_VERIFY_FAIL_REASON:-unknown reason} See Tools > Logs for details."
    fi
    # Home is now a verified full tunnel: drop inbound SNAT so YunoHost sees real client IPs.
    ynh_print_info "Tunnel verified. Updating the VPS firewall so visitors' real IPs are visible on your Compy..."
    local snat_args=(
        --peer-pubkey "$peer_pub"
        --ports "$ports"
        --wg-port "$wg_port"
        --ssh-port "$COMPY_SPORT"
        --wg-subnet "$wg_subnet"
        --no-dnat-snat
    )
    compy_append_vps_peer_args snat_args
    if ! compy_run_vps_setup "${snat_args[@]}"; then
        ynh_print_err "The Gate tunnel is up, but the VPS could not drop inbound SNAT. Visitor IPs may still appear as the gateway address. You can retry Re-sync ports later. See Tools > Logs for details."
    fi
    _compy_set compy_last_result "ok: full tunnel, public IP $(_compy_setting compy_public_ip || true)"
    ynh_print_info "Done. All IPv4 internet from your Compy now leaves through ${COMPY_HOST}. nohost.me DynDNS will auto-detect the VPS IP (no manual dyndns update, no removecron). For a custom domain, point the A record at ${COMPY_HOST} and do not publish an AAAA record. Set a PTR/rDNS record for the VPS in the OVH panel so outbound mail is accepted. If the VPS dies, your Compy loses internet until the watchdog (about 3 minutes) takes the tunnel down or you click Turn tunnel off; LAN and LAN SSH stay reachable."
}

run__compy_resync_ports() {
    _compy_require_host
    compy_host_is_pinned || ynh_die --message="The VPS is not pinned yet. Run the full setup first."
    _compy_paths
    local ports wg_port wg_subnet peer_pub
    ports="$(_compy_setting compy_ports)"
    wg_port="$(_compy_setting compy_wg_port)"
    wg_subnet="$(_compy_setting compy_wg_subnet)"
    compy_ensure_wg_keys
    peer_pub="$(compy_home_peer_pubkey)"
    [[ -n "$ports" ]] || ynh_die --message="The port list is empty."
    local snat_flag="--dnat-snat"
    if [[ -n "$(_compy_setting compy_home_pubkey_override || true)" ]]; then
        # Adopted Gate: the home peer is another server; keep its saved SNAT mode.
        if [[ "$(_compy_setting compy_adopted_snat_dnat || true)" == "0" ]]; then
            snat_flag="--no-dnat-snat"
        fi
        ynh_print_info "Adopted Gate: keeping the existing home peer ${peer_pub:0:8}… on the VPS."
    elif [[ "$(_compy_setting compy_full_tunnel || true)" == "1" ]] && grep -q '^AllowedIPs *= *0\.0\.0\.0/0' "$COMPY_CONF" 2>/dev/null; then
        snat_flag="--no-dnat-snat"
    fi
    ynh_print_info "Re-syncing ports on ${COMPY_HOST}: $ports (${snat_flag})"
    local resync_args=(
        --peer-pubkey "$peer_pub"
        --ports "$ports"
        --wg-port "$wg_port"
        --ssh-port "$COMPY_SPORT"
        --wg-subnet "$wg_subnet"
        "$snat_flag"
    )
    compy_append_vps_peer_args resync_args
    compy_run_vps_setup "${resync_args[@]}"
    ynh_print_info "Port list, extra peers and additional hosts re-applied on the VPS."
}

run__compy_test_ports() {
    _compy_require_host
    _compy_paths
    local server_ip ports
    server_ip="$(_compy_setting compy_server_ip || true)"
    ports="$(_compy_setting compy_ports)"

    if [[ -n "$server_ip" ]]; then
        if ping -c 3 -W 3 "$server_ip" >/dev/null 2>&1; then
            ynh_print_info "Tunnel ping to ${server_ip} succeeded."
        else
            ynh_print_err "Tunnel ping to ${server_ip} failed."
        fi
    fi
    if wg show "$COMPY_IF" latest-handshakes >/dev/null 2>&1; then
        ynh_print_info "wg show ${COMPY_IF} latest-handshakes:"
        ynh_print_info "  $(wg show "$COMPY_IF" latest-handshakes 2>/dev/null)"
    fi

    # diagnosis.yunohost.org probes the SOURCE IP of the request. With the
    # full tunnel up that is the VPS public IP, so official
    # `yunohost diagnosis run ports` from this box should work. We still
    # also POST the check from the VPS so the probe works even if the
    # tunnel is down (DNAT on the VPS remains).
    local tcp_list
    tcp_list="$(printf '%s' "$ports" | awk -F';' '{
        for (i=1;i<=NF;i++) if ($i ~ /^tcp:/) { sub(/^tcp:/, "", $i); print $i }
    }')"
    # The official checker is TCP-only (issue #1914). Expand ranges in python.
    local json_ports
    json_ports="$(python3 -c '
import sys
raw = sys.argv[1].strip()
ports = []
for tok in raw.split(","):
    tok = tok.strip()
    if not tok:
        continue
    if "-" in tok:
        a, b = tok.split("-", 1)
        for p in range(int(a), int(b)+1):
            ports.append(p)
    else:
        ports.append(int(tok))
# Cap the request size; the public checker may refuse huge lists.
ports = ports[:40]
print("[" + ",".join(str(p) for p in ports) + "]")
' "$tcp_list")"

    if [[ "$json_ports" == "[]" ]]; then
        ynh_print_info "No TCP ports to probe."
        return 0
    fi

    ynh_print_info "Asking https://${COMPY_DIAGNOSIS_SERVER}/check-ports to probe the VPS (request sent from the VPS) for TCP $json_ports ..."
    local remote_py
    remote_py=$(cat <<EOF
python3 -c 'import json,sys,urllib.request
req=urllib.request.Request("https://${COMPY_DIAGNOSIS_SERVER}/check-ports", data=json.dumps({"ports": ${json_ports}}).encode(), headers={"Content-Type":"application/json"}, method="POST")
try:
    with urllib.request.urlopen(req, timeout=45) as r:
        sys.stdout.write(r.read().decode())
except Exception as e:
    sys.stderr.write("check-ports failed: %s\n" % e)
    sys.exit(2)
'
EOF
)
    # python3 may not be installed on a minimal Debian VPS. Install it on
    # demand (slow but rare) or use curl. Prefer curl if present.
    local probe_cmd
    probe_cmd="if command -v curl >/dev/null; then curl -fsS --max-time 45 -X POST https://${COMPY_DIAGNOSIS_SERVER}/check-ports -H 'Content-Type: application/json' -d '{\"ports\": ${json_ports}}'; elif command -v python3 >/dev/null; then ${remote_py}; else echo 'COMPY_PROBE_MISSING=1' >&2; exit 3; fi"
    local result rc=0
    result="$(compy_ssh "$probe_cmd")" || rc=$?
    if [[ $rc -eq 124 ]]; then
        ynh_die --message="The public port probe on the VPS timed out. See Tools > Logs for details. If a log entry stays open, run: sudo systemctl restart yunohost-api"
    elif [[ $rc -ne 0 ]]; then
        ynh_die --message="Could not run the public port probe from the VPS. Install curl or python3 on the VPS, or check SSH/sudo. See Tools > Logs for details. You can also run: yunohost diagnosis run web --force after pointing DNS at the VPS (the web diagnoser looks up the domain name, unlike the ports diagnoser)."
    fi
    ynh_print_info "Raw probe result: $result"
    python3 -c '
import json, sys
raw = sys.argv[1]
try:
    data = json.loads(raw)
except Exception:
    print("Could not parse JSON from the diagnosis server.")
    sys.exit(0)
ports = data.get("ports") or data
if not isinstance(ports, dict):
    print("Unexpected response: %s" % raw)
    sys.exit(0)
ok = [p for p, v in ports.items() if v is True]
bad = [p for p, v in ports.items() if v is not True]
if ok:
    print("Reachable: " + ", ".join(str(p) for p in ok))
if bad:
    print("NOT reachable: " + ", ".join(str(p) for p in bad))
    print("If the tunnel is up, check the VPS provider firewall (those TCP ports must be allowed to the VPS), and that YunoHost is listening on them at home.")
' "$result" | while IFS= read -r line; do
        ynh_print_info "$line"
    done

    # With the full tunnel, a request from this box to diagnosis.yunohost.org
    # should now come from the VPS public IP, so official
    # `yunohost diagnosis run ports` is meaningful. Still also probe from the
    # VPS above in case the tunnel is down.
    local seen=""
    if command -v curl >/dev/null 2>&1; then
        seen="$(curl -4 -fsS --max-time 10 https://ip.yunohost.org 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [[ -n "$seen" ]]; then
        ynh_print_info "This box's public IPv4 (https://ip.yunohost.org) is currently ${seen}."
    fi
    ynh_print_info "With the full tunnel up, official 'yunohost diagnosis run ports' and 'yunohost diagnosis run web --force' from this box should see the VPS IP (this button does not start those itself). nohost.me DynDNS auto-detects that address. For a custom domain, point the A record at the VPS (no AAAA)."
}

# Optional validators (echo a message to fail; echo nothing to pass).
validate__compy_wg_subnet() {
    python3 -c '
import sys, ipaddress
try:
    n = ipaddress.ip_network(sys.argv[1], strict=False)
except Exception:
    print("Not a valid IPv4 CIDR")
    sys.exit(0)
if n.version != 4:
    print("Only IPv4 subnets are supported in this version")
elif not (16 <= n.prefixlen <= 30):
    print("Prefix must be between /16 and /30")
' "${compy_wg_subnet:-}"
}

validate__compy_ports() {
    python3 -c '
import re, sys
raw = (sys.argv[1] or "").replace(" ", "")
if not raw:
    print("Port list is empty")
    sys.exit(0)
for chunk in raw.split(";"):
    if not chunk:
        continue
    if ":" not in chunk:
        print("Each part must look like tcp:80,443 or udp:500")
        sys.exit(0)
    proto, lst = chunk.split(":", 1)
    if proto not in ("tcp", "udp"):
        print("Protocol must be tcp or udp")
        sys.exit(0)
    if not lst:
        continue
    for tok in lst.split(","):
        if not tok:
            continue
        if not re.match(r"^[0-9]+(-[0-9]+)?$", tok):
            print("Invalid port or range: %s" % tok)
            sys.exit(0)
' "${compy_ports:-}"
}

validate__compy_extra_peers() {
    python3 -c '
import re, sys, ipaddress
raw = sys.argv[1] or ""
subnet = sys.argv[2] or ""
key_re = re.compile(r"^[A-Za-z0-9+/]{43}=$")
spec_re = re.compile(r"^([A-Za-z0-9+/]{43}=)[=\s]+([0-9]{1,3}(?:\.[0-9]{1,3}){3})$")
seen = set()
reserved = set()
if subnet:
    try:
        net = ipaddress.ip_network(subnet, strict=False)
        hosts = list(net.hosts())
        if len(hosts) >= 2:
            reserved.add(str(hosts[0]))
            reserved.add(str(hosts[1]))
    except Exception:
        pass
for line in raw.replace("\r", "").splitlines():
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    key = None
    ip = None
    if key_re.match(line):
        key = line
    else:
        m = spec_re.match(line)
        if not m:
            print("Each line must be a WireGuard public key, optionally KEY=IP (the key already ends with =, so it looks like KEY==10.99.0.3)")
            sys.exit(0)
        key, ip = m.group(1), m.group(2)
    if key in seen:
        print("Duplicate extra peer public key")
        sys.exit(0)
    seen.add(key)
    if ip:
        try:
            addr = ipaddress.ip_address(ip)
        except Exception:
            print("Not a valid IPv4 address: %s" % ip)
            sys.exit(0)
        if addr.version != 4:
            print("Only IPv4 addresses are supported: %s" % ip)
            sys.exit(0)
        if subnet:
            try:
                net = ipaddress.ip_network(subnet, strict=False)
            except Exception:
                net = None
            if net is not None:
                if addr not in net or addr in (net.network_address, net.broadcast_address):
                    print("IP %s is not a usable host in %s" % (ip, subnet))
                    sys.exit(0)
        if ip in reserved:
            print("IP %s is reserved for the VPS or this Compy" % ip)
            sys.exit(0)
' "${compy_extra_peers:-}" "${compy_wg_subnet:-}"
}

validate__compy_bypass_nets() {
    python3 -c '
import sys, ipaddress
raw = sys.argv[1] or ""
if not raw.strip():
    print("Enter at least one IPv4 CIDR, or reload the default list")
    sys.exit(0)
for tok in raw.replace(";", ",").split(","):
    tok = tok.strip()
    if not tok or tok.startswith("#"):
        continue
    try:
        net = ipaddress.ip_network(tok, strict=False)
    except Exception:
        print("Not a valid IPv4 CIDR: %s" % tok)
        sys.exit(0)
    if net.version != 4:
        print("Only IPv4 CIDRs are supported in this version: %s" % tok)
        sys.exit(0)
    if net.prefixlen == 0:
        print("0.0.0.0/0 cannot be excluded: that would disable the tunnel default route")
        sys.exit(0)
' "${compy_bypass_nets:-}"
}

run__compy_tunnel_off() {
    _compy_paths
    ynh_print_info "Stopping The Gate tunnel. IPv4 internet will use the home WAN again. LAN access is unchanged. The VPS is left running; public access through it will stop until you start the tunnel again."
    compy_disable_watchdog
    compy_stop_tunnel
    systemctl disable --quiet "wireguard_client@${COMPY_IF}.service" 2>/dev/null || true
    ynh_app_setting_set --key="${COMPY_IF}_atboot" --value=0
    _compy_set compy_last_result "tunnel stopped by emergency off"
    ynh_print_info "The Gate tunnel is stopped. Use Start the tunnel when you want to go back through the VPS (that step is verified and rolled back on failure)."
}

run__compy_tunnel_on() {
    _compy_paths
    [[ -f "$COMPY_CONF" ]] || ynh_die --message="The Gate tunnel has no saved config yet. Run Connect and set up the VPS first."
    local server_ip public_ip
    server_ip="$(_compy_setting compy_server_ip || true)"
    public_ip="$(_compy_setting compy_public_ip || true)"
    [[ -n "$server_ip" ]] || ynh_die --message="The VPS tunnel address is not stored yet. Run Connect and set up the VPS first."
    ynh_print_info "Starting The Gate tunnel and verifying that your Compy's public IPv4 becomes the VPS address."
    if ! compy_start_and_verify "$server_ip" "$public_ip"; then
        ynh_die --message="Full-tunnel verification failed and the change was rolled back (your Compy should be using the home internet path again; LAN was not moved). ${COMPY_VERIFY_FAIL_REASON:-unknown reason} See Tools > Logs for details."
    fi
    _compy_set compy_last_result "ok: tunnel started, public IP $(_compy_setting compy_public_ip || true)"
    ynh_print_info "The Gate tunnel is up and verified."
}

# ============================ gate3: modes, hosts, import, adopt ============================

compy_mode() {
    local m
    m="$(_compy_setting compy_mode 2>/dev/null || true)"
    if [[ "$m" == "client" ]]; then
        printf 'client'
    else
        printf 'controller'
    fi
}

_compy_require_controller() {
    if [[ "$(compy_mode)" == "client" ]]; then
        ynh_die --message="This server is in client (import) mode: it never connects to the VPS. Switch Mode to controller and Save first, but only on the one server that should manage the Gate."
    fi
}

# YunoHost runs app scripts with xtrace into the debug log. Wrap any code
# that holds a private key in these two calls.
_compy_xtrace_off() {
    COMPY_XTRACE_STATE="$(set +o | grep xtrace)"
    set +o xtrace
}

_compy_xtrace_restore() {
    eval "${COMPY_XTRACE_STATE:-set +o xtrace}"
}

# The home peer key sent to the VPS on Re-sync: the adopted key when this
# server manages a Gate whose home peer is another box, else our own key.
compy_home_peer_pubkey() {
    _compy_paths
    local override
    override="$(_compy_setting compy_home_pubkey_override || true)"
    if [[ -n "$override" ]] && _compy_is_wg_key "$override"; then
        printf '%s' "$override"
    else
        tr -d '\n' <"$COMPY_WG_PUB"
    fi
}

# Python helper for the "Additional hosts" field. Modes:
#   validate RAW SUBNET   print an error message, or nothing when valid
#   normalize RAW SUBNET  print one "name= key= ip= public= tcp= udp=" line per
#                         host (key/ip may be empty); exit 1 + message if invalid
# Format: one host per line, whitespace-separated field=value tokens in any
# order, "#" starts a comment. Fields: name (required, 1-32 of A-Z a-z 0-9 . _ -),
# public (required IPv4 on the VPS), key (WG public key, optional), ip (tunnel
# IP, optional), tcp / udp (comma lists of ports and ranges, optional).
_compy_hosts_py() {
    python3 - "$@" <<'PY'
import ipaddress, re, sys
mode = sys.argv[1]
raw = sys.argv[2] if len(sys.argv) > 2 else ""
subnet = sys.argv[3] if len(sys.argv) > 3 else ""
ALIASES = {"pubkey": "key", "tunnel": "ip", "public_ip": "public"}
FIELDS = ("name", "key", "ip", "public", "tcp", "udp")
KEY_RE = re.compile(r"^[A-Za-z0-9+/]{43}=$")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$")
PORT_RE = re.compile(r"^([0-9]+)(?:-([0-9]+))?$")
BAD_NETS = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
    "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/3")]


class Bad(Exception):
    pass


def ports(value, label):
    out = []
    for tok in value.replace(" ", "").split(","):
        if not tok:
            continue
        m = PORT_RE.match(tok)
        if not m:
            raise Bad("%s: invalid port or range %s" % (label, tok))
        lo = int(m.group(1))
        hi = int(m.group(2) or lo)
        if not (1 <= lo <= 65535 and 1 <= hi <= 65535 and lo <= hi):
            raise Bad("%s: invalid port or range %s" % (label, tok))
        out.append((tok, lo, hi))
    return out


def parse(raw, subnet):
    net = None
    reserved = set()
    if subnet:
        try:
            net = ipaddress.ip_network(subnet, strict=False)
            hosts = list(net.hosts())
            reserved = {str(h) for h in hosts[:2]}
        except Exception:
            net = None
    result = []
    names, keys, ips = set(), set(), set()
    for n, line in enumerate(raw.replace("\r", "").splitlines(), 1):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        h = {}
        for tok in line.split():
            if "=" not in tok:
                raise Bad("line %d: %s must look like field=value" % (n, tok))
            f, v = tok.split("=", 1)
            f = ALIASES.get(f.lower(), f.lower())
            if f not in FIELDS:
                raise Bad("line %d: unknown field %s (use name, key, ip, public, tcp, udp)" % (n, f))
            if f in h:
                raise Bad("line %d: field %s is given twice" % (n, f))
            h[f] = v
        name = h.get("name", "")
        if not NAME_RE.match(name):
            raise Bad("line %d: name= is required (1-32 characters: letters, digits, dot, dash, underscore)" % n)
        if name.lower() in names:
            raise Bad("duplicate host name %s" % name)
        names.add(name.lower())
        pub = h.get("public", "")
        if not pub:
            raise Bad("host %s: public= (its public IPv4 on the VPS) is required" % name)
        try:
            pa = ipaddress.IPv4Address(pub)
        except Exception:
            raise Bad("host %s: public=%s is not an IPv4 address" % (name, pub))
        if any(pa in b for b in BAD_NETS):
            raise Bad("host %s: public=%s is not a public IPv4 address" % (name, pub))
        if net is not None and pa in net:
            raise Bad("host %s: public=%s is inside the tunnel subnet" % (name, pub))
        key = h.get("key", "")
        if key:
            if not KEY_RE.match(key):
                raise Bad("host %s: key= is not a 44-character WireGuard public key" % name)
            if key in keys:
                raise Bad("hosts share the same key (host %s)" % name)
            keys.add(key)
        ip = h.get("ip", "")
        if ip:
            try:
                ia = ipaddress.IPv4Address(ip)
            except Exception:
                raise Bad("host %s: ip=%s is not an IPv4 address" % (name, ip))
            if net is not None and (ia not in net or ia in (net.network_address, net.broadcast_address)):
                raise Bad("host %s: ip=%s is not a usable address in %s" % (name, ip, subnet))
            if ip in reserved:
                raise Bad("host %s: ip=%s is reserved for the VPS or the home Compy" % (name, ip))
            if ip in ips:
                raise Bad("host %s: tunnel ip %s is used twice" % (name, ip))
            ips.add(ip)
        tcp = ports(h.get("tcp", ""), "host %s tcp" % name)
        udp = ports(h.get("udp", ""), "host %s udp" % name)
        result.append({"name": name, "key": key, "ip": ip, "public": pub, "tcp": tcp, "udp": udp})
    # Same port on the same public IP for two hosts.
    for i, a in enumerate(result):
        for b in result[i + 1:]:
            if a["public"] != b["public"]:
                continue
            for proto in ("tcp", "udp"):
                for ta, alo, ahi in a[proto]:
                    for tb, blo, bhi in b[proto]:
                        if alo <= bhi and blo <= ahi:
                            raise Bad("port collision on %s %s: hosts %s (%s) and %s (%s)" % (
                                a["public"], proto, a["name"], ta, b["name"], tb))
    return result


try:
    hosts = parse(raw, subnet)
except Bad as e:
    msg = str(e).replace('"', "'")
    if mode == "validate":
        print(msg)
        sys.exit(0)
    print(msg)
    sys.exit(1)
if mode == "normalize":
    for h in hosts:
        print("name=%s key=%s ip=%s public=%s tcp=%s udp=%s" % (
            h["name"], h["key"], h["ip"], h["public"],
            ",".join(t for t, _, _ in h["tcp"]), ",".join(t for t, _, _ in h["udp"])))
PY
}

validate__compy_hosts() {
    _compy_hosts_py validate "${compy_hosts:-}" "${compy_wg_subnet:-}"
}

# Value of FIELD in a normalized host line (empty if absent).
_compy_host_field() {
    local line="$1" want="$2" tok
    local -a toks=()
    read -r -a toks <<<"$line"
    for tok in "${toks[@]}"; do
        if [[ "${tok%%=*}" == "$want" ]]; then
            printf '%s' "${tok#*=}"
            return 0
        fi
    done
    return 0
}

# The folder of per-host client configs and keys: root only. Created on
# demand so Write host configs works on installs that never had it.
_compy_ensure_hosts_dir() {
    _compy_paths
    mkdir -p "$COMPY_HOSTS_DIR"
    chmod 700 "$COMPY_HOSTS_DIR"
    chown root:root "$COMPY_HOSTS_DIR" 2>/dev/null || true
}

# Write (or refresh) the .pub file for NAME from its .key; print the pubkey.
# The private key is never printed. Returns 1 if there is no key file.
_compy_host_pubkey() {
    _compy_ensure_hosts_dir
    local name="$1" key pub
    key="$COMPY_HOSTS_DIR/$name.key"
    pub="$COMPY_HOSTS_DIR/$name.pub"
    [[ -s "$key" ]] || return 1
    chmod 600 "$key"
    wg pubkey <"$key" >"$pub"
    chmod 644 "$pub"
    chown root:root "$key" "$pub" 2>/dev/null || true
    tr -d '\n' <"$pub"
}

# Always generate a new keypair for NAME (overwrites an existing one). Print pubkey.
# Used when the host line has no key= and we are talking to the VPS (Re-sync /
# Connect): clearing key= is how an admin rotates a key the controller no longer
# has. The private key stays in $install_dir/hosts/NAME.key (600, root only).
compy_host_generate_key() {
    _compy_ensure_hosts_dir
    local name="$1" key
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || return 1
    key="$COMPY_HOSTS_DIR/$name.key"
    (umask 077 && wg genkey >"$key")
    chmod 600 "$key"
    ynh_print_info "Generated a WireGuard keypair for host $name (the private key stays in $key and is only written into $COMPY_HOSTS_DIR/$name.conf)."
    _compy_host_pubkey "$name"
}

# Reuse the stored keypair if it exists, otherwise generate one. Print pubkey.
# Used by Write host configs when the line has no key= so a first Write (before
# Re-sync) produces a working conf, and a later Re-sync can see that pubkey.
compy_host_ensure_key() {
    _compy_paths
    local name="$1"
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || return 1
    if _compy_host_pubkey "$name" >/dev/null; then
        _compy_host_pubkey "$name"
        return 0
    fi
    compy_host_generate_key "$name"
}

# Append --host / --clear-hosts to the nameref array $1.
compy_append_vps_host_args() {
    local -n _compy_host_args=$1
    local raw lines line name key count=0
    raw="$(_compy_setting compy_hosts || true)"
    if ! lines="$(_compy_hosts_py normalize "$raw" "$(_compy_setting compy_wg_subnet || true)")"; then
        ynh_die --message="The Additional hosts list is invalid: $lines"
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        name="$(_compy_host_field "$line" name)"
        key="$(_compy_host_field "$line" key)"
        # No key= means "this controller owns the key": generate a fresh
        # keypair (a rotation if one already existed) and put the new pubkey
        # on the line sent to the VPS. After success the panel is rewritten
        # with key=<pubkey>, so a later Re-sync without a change keeps it.
        if [[ -z "$key" ]]; then
            key="$(compy_host_generate_key "$name")" || ynh_die --message="Could not create a WireGuard key for host $name"
            _compy_is_wg_key "$key" || ynh_die --message="Generated key for host $name looks invalid"
            line="${line/ key= / key=${key} }"
        fi
        _compy_host_args+=(--host "$line")
        count=$((count + 1))
    done <<<"$lines"
    if [[ $count -eq 0 ]]; then
        if [[ "$(_compy_setting compy_hosts_synced || true)" == "1" ]]; then
            _compy_host_args+=(--clear-hosts)
        else
            ynh_print_info "Additional hosts list is empty and was never synced from this server: the VPS keeps its saved hosts."
        fi
    fi
}

# Fill in key= on a normalized host line (the line always has " key= ").
_compy_line_set_key() {
    local line="$1" key="$2"
    printf '%s' "${line/ key= / key=${key} }"
}

# If a host line has no key=, persist a keypair and write key=<pubkey> back
# into the panel: reuse a stored key if we have one (so Write before Re-sync
# and Re-sync itself agree), otherwise generate. Does not rotate: rotation
# is Re-sync/Connect when the admin has cleared key=.
_compy_prepare_generated_host_keys() {
    local raw lines line name key pub out="" changed=0
    raw="$(_compy_setting compy_hosts || true)"
    [[ -n "$raw" ]] || return 0
    if ! lines="$(_compy_hosts_py normalize "$raw" "$(_compy_setting compy_wg_subnet || true)")"; then
        return 0
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        name="$(_compy_host_field "$line" name)"
        key="$(_compy_host_field "$line" key)"
        if [[ -z "$key" ]]; then
            key="$(compy_host_ensure_key "$name")" || {
                ynh_print_warn "Could not create a WireGuard key for host $name"
                out+="$line"$'
'
                continue
            }
            _compy_is_wg_key "$key" || {
                ynh_print_warn "Generated key for host $name looks invalid"
                out+="$line"$'
'
                continue
            }
            line="$(_compy_line_set_key "$line" "$key")"
            changed=1
        fi
        out+="$line"$'
'
    done <<<"$lines"
    if [[ "$changed" -eq 1 ]]; then
        out="${out%$'
'}"
        _compy_set compy_hosts "$out"
    fi
}

# Write $install_dir/hosts/NAME.conf (600) for every host in compy_hosts.
# PrivateKey is filled when this server has a stored keypair whose pubkey
# matches key= (including after Re-sync rewrites the line with that pubkey),
# or when key= is empty and we just generated or reused a stored key.
# Only a key= that is not this server's stored key gets a placeholder.
# Prints nothing secret. Removes confs of hosts that are no longer listed
# (key files are kept so a re-added host keeps its key).
compy_write_host_confs() {
    _compy_paths
    _compy_ensure_hosts_dir
    _compy_prepare_generated_host_keys
    # Refresh .pub from each .key so the writer can match key= without
    # depending on a leftover or missing .pub file.
    local _hk
    for _hk in "$COMPY_HOSTS_DIR"/*.key; do
        [[ -f "$_hk" ]] || continue
        _compy_host_pubkey "$(basename "$_hk" .key)" >/dev/null || true
    done
    local lines server_pub main port server_ip subnet
    lines="$(_compy_setting compy_hosts || true)"
    server_pub="$(_compy_setting compy_server_pubkey || true)"
    main="$(_compy_setting compy_main_ip || true)"
    [[ -n "$main" ]] || main="$(compy_resolve_ipv4 "$(_compy_setting compy_vps_host || true)")"
    port="$(_compy_setting compy_wg_port || true)"
    server_ip="$(_compy_setting compy_server_ip || true)"
    subnet="$(_compy_setting compy_wg_subnet || true)"
    if [[ -z "$lines" ]]; then
        if [[ -d "$COMPY_HOSTS_DIR" ]]; then
            find "$COMPY_HOSTS_DIR" -maxdepth 1 -name '*.conf' -type f -delete 2>/dev/null || true
        fi
        return 0
    fi
    if [[ -z "$server_pub" || -z "$main" || -z "$port" || -z "$subnet" ]]; then
        ynh_print_warn "Host configs not written yet: run Connect and set up (or Re-sync, or Adopt) first so the VPS key and address are known."
        return 0
    fi
    local report line
    report="$(python3 - "$COMPY_HOSTS_DIR" "$server_pub" "$main" "$port" "$server_ip" "$subnet" "$lines" <<'PY'
import ipaddress, os, sys
hdir, server_pub, main, port, server_ip, subnet, lines = sys.argv[1:8]
net = ipaddress.ip_network(subnet, strict=False)
if not server_ip:
    server_ip = str(next(net.hosts()))
PLACEHOLDER = "<PASTE-PRIVATE-KEY-HERE>"
# wg-quick runs each PostUp/PostDown line with `eval` (after replacing %i by
# the interface name) and treats a # as a comment start, so these lines use
# neither. Routes this config adds carry `proto 98` and rules priority 9800,
# so PostDown removes only what PostUp added.
BYPASS = "10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10"
HOOKS = r"""PostUp = set -- $(ip -4 route show table main default | awk '$1=="default"{v="";d="";for(i=2;i<=NF;i++){if($i=="via")v=$(i+1);if($i=="dev")d=$(i+1)};if(d!=""&&d!="%i"){if(v=="")v="-";print v,d;exit}}'); if [ -n "$2" ]; then U="dev $2"; [ "$1" = - ] || U="via $1 dev $2"; for n in @@EP@@/32 @@NETS@@; do [ -n "$(ip -4 route show table main exact $n)" ] || ip -4 route add $n $U table main proto 98 || true; done; for a in $(ip -4 -o addr show dev $2 scope global | awk '{split($4,x,"/");print x[1]}'); do [ -n "$(ip -4 rule show | grep "^9800:.*from $a lookup main")" ] || ip -4 rule add from $a/32 lookup main priority 9800 || true; done; fi; ip -6 route replace blackhole default metric 8192 || true; true
PostDown = ip -4 route show table main proto 98 | awk '{print $1}' | while read -r n; do ip -4 route del $n table main proto 98 || true; done; while ip -4 rule del priority 9800 2>/dev/null; do :; done; ip -6 route del blackhole default metric 8192 2>/dev/null || true; true
"""
keep = set()
for line in lines.replace("\r", "").splitlines():
    line = line.split("#", 1)[0].strip()
    if not line:
        continue
    h = dict(t.split("=", 1) for t in line.split() if "=" in t)
    name, key, ip, pub = h.get("name", ""), h.get("key", ""), h.get("ip", ""), h.get("public", "")
    if not name or not ip or "/" in name or name.startswith("."):
        print("SKIP %s (no tunnel IP yet: run Re-sync)" % (name or "?"))
        continue
    keep.add(name + ".conf")
    priv = PLACEHOLDER
    kfile = os.path.join(hdir, name + ".key")
    pfile = os.path.join(hdir, name + ".pub")
    stored_pub = ""
    try:
        stored_priv = open(kfile).read().strip()
        if stored_priv:
            try:
                stored_pub = open(pfile).read().strip()
            except OSError:
                stored_pub = ""
            # A stored private key wins when the line has no key= or when
            # key= is exactly that key's pubkey (the usual post-Re-sync
            # rewrite). A different key= is a foreign pubkey.
            if (not key) or (stored_pub and stored_pub == key):
                priv = stored_priv
    except OSError:
        pass
    filled = priv != PLACEHOLDER
    body = """# The Gate: client config for host "{name}" (written by the controller).
# Gate-Host: {name}
# Gate-Public-IP: {pub}
# Gate-Server-IP: {server_ip}
# Gate-Subnet: {subnet}
# Gate-Host-Public-Key: {key}
#
# Full tunnel (IPv4): all internet traffic of this host leaves the VPS from
# {pub}; ports listed for this host on the controller are forwarded to it.
# Works as is in the official YunoHost WireGuard client app (upload it there
# after adding a tag) and in wg-quick. The PostUp/PostDown lines keep LAN,
# private and CGNAT networks, the VPS endpoint and replies to connections
# arriving on this host's own public IP outside the tunnel. No DNS= line on
# purpose (it needs resolvconf and would replace the YunoHost resolver).
{hint}[Interface]
Address = {ip}/{prefix}
PrivateKey = {priv}
MTU = 1420
{hooks}
[Peer]
PublicKey = {server_pub}
Endpoint = {main}:{port}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
""".format(name=name, pub=pub, server_ip=server_ip, subnet=str(net), key=key,
           ip=ip, prefix=net.prefixlen, priv=priv, server_pub=server_pub,
           main=main, port=port,
           hooks=HOOKS.replace("@@EP@@", main).replace("@@NETS@@", BYPASS),
           hint="" if filled else "# PrivateKey: PLACEHOLDER — this file has no private key and will be rejected\n# by wg-quick and by the official YunoHost WireGuard client app. This server\n# does not have a stored keypair that matches key= on this host's line. To\n# have the controller generate one: remove key= from the line, Save, click\n# Re-sync ports, reload this page and download again. Or import this file\n# with The Gate app in client mode on the host that already has this public key.\n")
    path = os.path.join(hdir, name + ".conf")
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(body)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    print("WROTE %s %s %s" % (name, path, "private-key-included" if filled else "placeholder"))
for f in os.listdir(hdir):
    if f.endswith(".conf") and f not in keep:
        os.remove(os.path.join(hdir, f))
        print("REMOVED %s" % os.path.join(hdir, f))
PY
)" || { ynh_print_warn "Writing the host configs failed."; return 1; }
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        ynh_print_info "Host config: $line"
    done <<<"$report"
    COMPY_HOST_CONF_REPORT="$report"
}

run__compy_gen_host_confs() {
    _compy_require_controller
    _compy_paths
    _compy_ensure_hosts_dir
    [[ -n "$(_compy_setting compy_hosts || true)" ]] || ynh_die --message="No additional hosts are configured."
    COMPY_HOST_CONF_REPORT=""
    compy_write_host_confs
    local line name path kind
    while IFS= read -r line; do
        [[ "$line" == WROTE\ * ]] || continue
        read -r _ name path kind <<<"$line"
        if [[ "$kind" == "placeholder" ]]; then
            # No secret inside: safe to show in the log.
            ynh_print_warn "Host $name: $path has no private key (placeholder). The official WireGuard client app will reject it. To have this controller generate a key: remove key= from that host's line, Save, click Re-sync ports, then reload the page and download."
            ynh_print_info "----- $path (no private key inside; only for The Gate in client mode on host $name) -----"
            while IFS= read -r l; do
                ynh_print_info "$l"
            done <"$path"
        else
            ynh_print_info "$path written for host $name (it contains the private key generated for it; not printed here)."
        fi
    done <<<"${COMPY_HOST_CONF_REPORT:-}"
    ynh_print_info "Reload this page: the Download link of each host is in Step 5. Upload that file on the other server in the official YunoHost WireGuard client app (or import it with this app in client mode). Delete your copy afterwards."
}

# Download links for the per-host configs (Step 5). The alert text is
# markdown rendered by the admin page; each host gets an <a download> link
# with the config as a data: URL (no extra web path, no public file), plus the
# same text in a collapsible block as a fallback. The page is only served to a
# logged-in admin. The files hold private keys: nothing here is logged.
get__compy_host_downloads() {
    _compy_paths
    _compy_xtrace_off
    local lines
    lines="$(_compy_setting compy_hosts || true)"
    python3 - "$COMPY_HOSTS_DIR" "$lines" <<'PY'
import base64, html, os, re, sys
hdir, lines = sys.argv[1], sys.argv[2]
NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$")
PLACEHOLDER = "<PASTE-PRIVATE-KEY-HERE>"
style = "info"
out = []
hosts = []
for line in lines.replace("\r", "").splitlines():
    line = line.split("#", 1)[0].strip()
    if not line:
        continue
    h = dict(t.split("=", 1) for t in line.split() if "=" in t)
    hosts.append(h)
if not hosts:
    out.append("No additional host yet. Add a line above, Save, then click Re-sync ports. A download link for each host appears here once it has a tunnel IP.")
else:
    out.append("**Download the config of a host, then upload it on that server** in the official YunoHost WireGuard client app: Apps > WireGuard client > Configuration, add a tag (letters, digits and `_`, at most 15, for example the one shown below), Save, choose the downloaded file, Save. The file contains a private key: keep it private and delete your copy afterwards.")
    for h in hosts:
        name, ip, pub = h.get("name", ""), h.get("ip", ""), h.get("public", "")
        if not NAME.match(name):
            out.append("### (invalid host name)\nThis line has no valid `name=`.")
            style = "warning"
            continue
        tag = re.sub(r"[^A-Za-z0-9_]", "_", name)[:15]
        out.append("### %s" % html.escape(name))
        if not ip:
            out.append("Waiting for a tunnel IP: click Save, then Re-sync ports in Step 4.")
            continue
        path = os.path.join(hdir, name + ".conf")
        try:
            text = open(path, encoding="utf-8").read()
        except OSError:
            out.append("Public IP %s, tunnel IP %s. The config file is not written yet: click Write host configs (just below), then reload this page." % (html.escape(pub), html.escape(ip)))
            continue
        if not re.search(r"^Address *= *%s/" % re.escape(ip), text, re.M):
            out.append("The saved config does not match this line any more (tunnel IP changed). Click Write host configs, then reload this page.")
            style = "warning"
            continue
        placeholder = PLACEHOLDER in text
        b64 = "" if placeholder else base64.b64encode(text.encode("utf-8")).decode("ascii")
        if placeholder:
            style = "warning"
            out.append("Public IP %s, tunnel IP %s." % (html.escape(pub), html.escape(ip)))
            out.append("**This config has no private key and cannot be used in the official YunoHost WireGuard client app.** wg-quick would reject it with: Key is not the correct length or format: <PASTE-PRIVATE-KEY-HERE>. There is no Download link for that reason.")
            out.append("If you wanted this controller to generate the key (the usual case: the host line has no `key=`, or you want to replace a key this server no longer has): delete the `key=...` token from this host's line if it is there, click Save, click **Re-sync ports**, then reload this page. A Download link with a working private key will appear. Re-upload that file on the other server.")
            out.append("If this `key=` is really the other server's own WireGuard public key, do not download this file for the official app: install The Gate there in client mode and import the text below.")
            out.append("<details><summary>Show the incomplete config as text (not for the official app)</summary>\n<pre>%s</pre>\n</details>" % html.escape(text))
        else:
            out.append("Public IP %s, tunnel IP %s. Tag to use on the other server: `%s`." % (html.escape(pub), html.escape(ip), tag))
            out.append('<a download="%s.conf" href="data:text/plain;charset=utf-8;base64,%s">Download %s.conf</a>' % (name, b64, html.escape(name)))
            out.append("<details><summary>Show the config as text</summary>\n<pre>%s</pre>\n</details>" % html.escape(text))
body = "\n\n".join(out)
sys.stdout.write("style: %s\nask:\n  en: |\n" % style)
for l in body.split("\n"):
    sys.stdout.write("    %s\n" % l)
PY
    _compy_xtrace_restore
}

# ---------------------------- client (import) mode ----------------------------

get__compy_wg_pubkey() {
    compy_ensure_wg_keys
    _compy_return_value "$(tr -d '\n' <"$COMPY_WG_PUB")"
}

# The pasted config is never stored in settings.yml or shown back.
get__compy_client_conf_secret() {
    _compy_return_value ""
}

set__compy_client_conf_secret() {
    _compy_paths
    [[ -n "${compy_client_conf_secret:-}" ]] || return 0
    mkdir -p "$COMPY_IMPORT_DIR"
    chmod 700 "$COMPY_IMPORT_DIR"
    _compy_xtrace_off
    (umask 077 && printf '%s\n' "$compy_client_conf_secret" >"$COMPY_IMPORT_PASTED")
    _compy_xtrace_restore
    chmod 600 "$COMPY_IMPORT_PASTED"
    chown root:root "$COMPY_IMPORT_PASTED" 2>/dev/null || true
    ynh_print_info "Saved the pasted config to $COMPY_IMPORT_PASTED (root only). Now click Import and start the tunnel."
}

validate__compy_client_conf_path() {
    local p="${compy_client_conf_path:-}"
    [[ -n "$p" ]] || return 0
    if [[ "$p" != /* ]]; then
        echo "Use an absolute path, for example /root/mail2.conf"
    elif [[ ! -f "$p" ]]; then
        echo "File not found on this server: $p"
    fi
}

# Validate an imported conf and write $COMPY_CONF.new with our PostUp/PostDown.
# Prints KEY=VALUE metadata lines (never the private key).
_compy_import_py() {
    python3 - "$@" <<'PY'
import ipaddress, os, re, subprocess, sys
src, out, own_key_file, own_pub_file, install_dir = sys.argv[1:6]
KEY_RE = re.compile(r"^[A-Za-z0-9+/]{43}=$")


def die(msg):
    print("ERROR=" + msg.replace("\n", " "))
    sys.exit(1)


try:
    text = open(src, encoding="utf-8", errors="replace").read()
except OSError as e:
    die("cannot read %s: %s" % (src, e))
meta = {}
sections = []
cur = None
for raw in text.replace("\r", "").splitlines():
    line = raw.strip()
    if not line:
        continue
    if line.startswith("#"):
        m = re.match(r"#\s*Gate-([A-Za-z-]+)\s*:\s*(\S*)", line)
        if m:
            meta[m.group(1).lower()] = m.group(2)
        continue
    m = re.match(r"^\[(\w+)\]$", line)
    if m:
        cur = {"_name": m.group(1).lower(), "_items": []}
        sections.append(cur)
        continue
    if cur is None or "=" not in line:
        die("this does not look like a WireGuard config (line: %s)" % line[:40])
    k, v = line.split("=", 1)
    cur["_items"].append((k.strip().lower(), v.strip()))
ifaces = [s for s in sections if s["_name"] == "interface"]
peers = [s for s in sections if s["_name"] == "peer"]
if len(ifaces) != 1:
    die("the config needs exactly one [Interface] section")
if len(peers) != 1:
    die("the config needs exactly one [Peer] section (the VPS)")


def get(sec, key):
    vals = [v for k, v in sec["_items"] if k == key]
    return vals[0] if vals else ""


iface, peer = ifaces[0], peers[0]
addr4 = None
for k, v in iface["_items"]:
    if k == "address":
        for a in v.split(","):
            a = a.strip()
            try:
                itf = ipaddress.ip_interface(a)
            except ValueError:
                continue
            if itf.version == 4 and addr4 is None:
                addr4 = itf
if addr4 is None:
    die("Address = must contain an IPv4 tunnel address with a prefix, like 10.99.0.10/24")
if addr4.network.prefixlen == 32:
    addr4 = ipaddress.ip_interface("%s/24" % addr4.ip)
own_pub = open(own_pub_file).read().strip()
priv = get(iface, "privatekey")
filled_local = False
if not KEY_RE.match(priv):
    priv = open(own_key_file).read().strip()
    filled_local = True
    expect = meta.get("host-public-key", "")
    if expect and expect != own_pub:
        die("this config was made for WireGuard key %s..., but this server's key is %s.... "
            "On the controller, put key=%s on this host's line, Save, Re-sync, and fetch the config again "
            "(or ask for the config with its private key filled in)." % (expect[:8], own_pub[:8], own_pub))
else:
    try:
        derived = subprocess.run(["wg", "pubkey"], input=priv + "\n", capture_output=True,
                                 text=True, check=True).stdout.strip()
    except Exception:
        derived = ""
    expect = meta.get("host-public-key", "")
    if derived and expect and derived != expect:
        die("the PrivateKey in this config does not match its Gate-Host-Public-Key")
server_pub = get(peer, "publickey")
if not KEY_RE.match(server_pub):
    die("[Peer] PublicKey is missing or not a WireGuard key")
endpoint = get(peer, "endpoint")
m = re.match(r"^\[?([^\]]+?)\]?:(\d+)$", endpoint)
if not m or not (1 <= int(m.group(2)) <= 65535):
    die("[Peer] Endpoint must look like VPS_IP:51820")
ep_host, ep_port = m.group(1), m.group(2)
allowed = [a.strip() for a in get(peer, "allowedips").split(",") if a.strip()]
if "0.0.0.0/0" not in allowed:
    die("[Peer] AllowedIPs must contain 0.0.0.0/0 (a full-tunnel config from The Gate controller)")
psk = get(peer, "presharedkey")
keepalive = get(peer, "persistentkeepalive") or "25"
if not keepalive.isdigit():
    keepalive = "25"
mtu = get(iface, "mtu") or "1420"
if not mtu.isdigit():
    mtu = "1420"
server_ip = meta.get("server-ip", "")
try:
    ipaddress.IPv4Address(server_ip)
except ValueError:
    server_ip = str(next(addr4.network.hosts()))
public_ip = meta.get("public-ip", "")
try:
    ipaddress.IPv4Address(public_ip)
except ValueError:
    public_ip = ""
body = """[Interface]
# Imported by The Gate (client mode) for host {name}. Full tunnel IPv4.
# AllowedIPs 0.0.0.0/0 + wg-quick Table=auto keeps connected LAN routes;
# PostUp adds the bypass-list routes and blackholes IPv6 default egress.
# DNS/Table/PreUp/PostUp/PreDown/PostDown/SaveConfig from the source are dropped.
# Gate-Host: {name}
# Gate-Public-IP: {public_ip}
# Gate-Server-IP: {server_ip}
Address = {addr}
PrivateKey = {priv}
MTU = {mtu}
PostUp = {d}/compy_route_up.sh %i
PostDown = {d}/compy_route_down.sh %i

[Peer]
PublicKey = {server_pub}
{psk}Endpoint = {endpoint}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = {ka}
""".format(name=meta.get("host", "?"), public_ip=public_ip, server_ip=server_ip,
           addr=str(addr4), priv=priv, mtu=mtu, d=install_dir, server_pub=server_pub,
           psk=("PresharedKey = %s\n" % psk) if psk else "", endpoint=endpoint, ka=keepalive)
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write(body)
os.chmod(out, 0o600)
print("HOST=" + meta.get("host", ""))
print("ADDRESS=" + str(addr4))
print("SERVER_IP=" + server_ip)
print("PUBLIC_IP=" + public_ip)
print("ENDPOINT_HOST=" + ep_host)
print("ENDPOINT_PORT=" + ep_port)
print("FILLED_LOCAL_KEY=" + ("1" if filled_local else "0"))
PY
}

# Import a host conf in client mode and bring the tunnel up with
# verify-then-commit. Never connects to the VPS over SSH.
compy_import_client_conf() {
    local src="$1" meta rc=0
    _compy_paths
    [[ "$(compy_mode)" == "client" ]] || ynh_die --message="Importing replaces this server's tunnel. Set Mode to client and Save first (a controller keeps its own home tunnel)."
    [[ -f "$src" ]] || ynh_die --message="Config file not found: $src"
    compy_ensure_wg_keys
    _compy_xtrace_off
    meta="$(_compy_import_py "$src" "${COMPY_CONF}.new" "$COMPY_WG_KEY" "$COMPY_WG_PUB" "$install_dir")" || rc=$?
    _compy_xtrace_restore
    local line k v host="" address="" server_ip="" public_ip="" ep_host="" ep_port="" filled="" err=""
    while IFS= read -r line; do
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
            HOST) host="$v" ;;
            ADDRESS) address="$v" ;;
            SERVER_IP) server_ip="$v" ;;
            PUBLIC_IP) public_ip="$v" ;;
            ENDPOINT_HOST) ep_host="$v" ;;
            ENDPOINT_PORT) ep_port="$v" ;;
            FILLED_LOCAL_KEY) filled="$v" ;;
            ERROR) err="$v" ;;
        esac
    done <<<"$meta"
    if [[ $rc -ne 0 || -n "$err" ]]; then
        rm -f "${COMPY_CONF}.new"
        ynh_die --message="Cannot import this config: ${err:-parse error}"
    fi
    ynh_print_info "Imported config for host ${host:-?}: tunnel address ${address}, VPS ${ep_host}:${ep_port}, expected public IP ${public_ip:-unknown}."
    if [[ "$filled" == "1" ]]; then
        ynh_print_info "The config had no private key; this server's own WireGuard key was used (public key $(tr -d '\n' <"$COMPY_WG_PUB"))."
    fi
    if [[ -f "$COMPY_CONF" ]]; then
        cp -a "$COMPY_CONF" "${COMPY_CONF}.bak"
    fi
    mv -f "${COMPY_CONF}.new" "$COMPY_CONF"
    chown root:root "$COMPY_CONF"
    chmod 600 "$COMPY_CONF"
    _compy_set compy_server_ip "$server_ip"
    _compy_set compy_public_ip "$public_ip"
    _compy_set compy_wg_port "$ep_port"
    _compy_set compy_client_endpoint "${ep_host}:${ep_port}"
    if ! compy_start_and_verify "$server_ip" "$public_ip"; then
        ynh_die --message="The imported tunnel did not verify and was rolled back (internet is back on the home WAN). ${COMPY_VERIFY_FAIL_REASON:-unknown reason} Check that the controller ran Re-sync after adding this host, that this server's public key matches the host line, and that the VPS has ${public_ip:-the host IP} configured."
    fi
    rm -f "$COMPY_IMPORT_PASTED"
    if [[ "$src" != "$COMPY_IMPORT_PASTED" ]]; then
        ynh_print_warn "The tunnel is up. Delete the source file now if it holds a private key: rm $src"
    fi
    _compy_set compy_last_result "ok: client mode, host ${host:-?}, public IP $(_compy_setting compy_public_ip || true)"
    ynh_print_info "Done. All IPv4 internet from this server now leaves the VPS as ${public_ip:-the host public IP}. Point this server's domains at that IP (A record, no AAAA) and set its rDNS/PTR at the VPS provider."
}

run__compy_import_conf() {
    _compy_paths
    local path src=""
    path="$(_compy_setting compy_client_conf_path || true)"
    if [[ -n "$path" ]]; then
        [[ -f "$path" ]] || ynh_die --message="Config file not found: $path"
        src="$path"
    elif [[ -s "$COMPY_IMPORT_PASTED" ]]; then
        src="$COMPY_IMPORT_PASTED"
    else
        ynh_die --message="Paste the config (or give the path of the .conf file on this server), Save, then click Import."
    fi
    compy_import_client_conf "$src"
}

# ---------------------------- adopt an existing Gate ----------------------------

run__compy_adopt() {
    _compy_require_host
    compy_ensure_ssh_key
    compy_ensure_wg_keys
    compy_host_is_pinned || ynh_die --message="Pin the VPS SSH host key first (Test connection, compare the fingerprint, Pin host key)."
    _compy_paths
    ynh_print_info "Reading the existing Gate state from ${COMPY_HOST} (read-only, nothing is changed on the VPS)..."
    compy_run_vps_setup_raw --export-state
    [[ "${COMPY_RESULT_STATE_FOUND:-}" == "1" ]] || ynh_die --message="The VPS did not report a saved Gate state."
    local own_pub home="${COMPY_RESULT_HOME_PUBKEY:-}"
    own_pub="$(tr -d '\n' <"$COMPY_WG_PUB")"
    [[ -n "${COMPY_RESULT_PORTS:-}" ]] && _compy_set compy_ports "$COMPY_RESULT_PORTS"
    [[ -n "${COMPY_RESULT_WG_PORT:-}" ]] && _compy_set compy_wg_port "$COMPY_RESULT_WG_PORT"
    [[ -n "${COMPY_RESULT_SUBNET:-}" ]] && _compy_set compy_wg_subnet "$COMPY_RESULT_SUBNET"
    [[ -n "${COMPY_RESULT_PUBKEY:-}" ]] && _compy_set compy_server_pubkey "$COMPY_RESULT_PUBKEY"
    [[ -n "${COMPY_RESULT_SERVER_IP:-}" ]] && _compy_set compy_server_ip "$COMPY_RESULT_SERVER_IP"
    [[ -n "${COMPY_RESULT_MAIN_IP:-}" ]] && _compy_set compy_main_ip "$COMPY_RESULT_MAIN_IP"
    _compy_store_extra_peers_from_result
    _compy_set compy_peers_synced 1
    _compy_set compy_hosts "${COMPY_RESULT_HOSTS:-}"
    _compy_set compy_hosts_synced 1
    _compy_set compy_replace_home 0
    if [[ -z "$home" || "$home" == "$own_pub" ]]; then
        _compy_set compy_home_pubkey_override ""
        ynh_print_info "This server already is the home peer of this Gate."
    else
        _compy_set compy_home_pubkey_override "$home"
        _compy_set compy_adopted_snat_dnat "${COMPY_RESULT_SNAT_DNAT:-1}"
        ynh_print_info "The home peer stays ${home:0:8}… (another server). Re-sync from here keeps it and manages ports, extra peers and hosts. To make THIS server the home peer instead, turn on 'Replace home peer', Save, and run Connect and set up the VPS."
    fi
    if printf '%s\n' "${COMPY_RESULT_HOSTS:-}" | grep -qF "key=${own_pub} "; then
        ynh_print_info "This server is listed as an additional host of the Gate; its own tunnel is left as it is."
    fi
    local nh np
    nh="$(printf '%s\n' "${COMPY_RESULT_HOSTS:-}" | awk 'NF' | wc -l | tr -d ' ')"
    np="$(printf '%s\n' "${COMPY_RESULT_EXTRA_PEERS:-}" | tr ',' '\n' | awk 'NF' | wc -l | tr -d ' ')"
    compy_write_host_confs || true
    _compy_set compy_last_result "ok: adopted existing Gate (${nh} hosts, ${np} extra peers)"
    ynh_print_info "Adopted: ports ${COMPY_RESULT_PORTS:-?}, ${np} extra peers, ${nh} additional hosts are now in this panel. Host configs written here carry a placeholder private key unless this server generated the key (keys generated on the old controller are not on the VPS). Stop using the old controller for VPS changes."
}
