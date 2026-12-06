#!/usr/bin/env bash
# The Gate — VPS WireGuard® server + strict DNAT/MASQUERADE gateway
# (The Gate is the VPS gateway to your Compy. Paths and emit keys
# stay COMPY_* so a live install keeps working.)
#
# This VPS has no web server, no Caddy, no TLS termination, and no web UI.
# TLS stays on your Compy (the home YunoHost box). This script only:
#   - installs WireGuard and nftables
#   - creates a WG server (keys are never silently regenerated)
#   - DNATs a supplied TCP/UDP port list to the home peer's WG address
#   - MASQUERADEs outbound traffic from the tunnel subnet out the public
#     interface, so the home box can use the VPS as its default route
#   - does NOT SNAT inbound DNATed traffic (the home box sees real client
#     IPs; replies return through the tunnel because home is full-tunnel)
#   - keeps SSH and the WG UDP port open; drop-by-default for other input
#   - clamps TCP MSS and sets the WG MTU to 1420
#
# Run from the home YunoHost server, typically:
#   ssh -i KEY -p PORT -o BatchMode=yes -o StrictHostKeyChecking=yes \
#       USER@VPS 'sudo -n bash -s -- --peer-pubkey ... --ports ...' < vps_setup.sh
#
# Or copied to the VPS as /usr/local/sbin/compy-vps-setup and re-run there.
#
# Last lines of stdout are machine-readable:
#   COMPY_RESULT=ok
#   COMPY_SERVER_PUBKEY=...
#   COMPY_ENDPOINT_PORT=51820
#   COMPY_WG_SERVER_IP=10.99.0.1
#   COMPY_WG_PEER_IP=10.99.0.2
#   COMPY_WG_SUBNET=10.99.0.0/24
#   COMPY_PUBLIC_IP=...
#   COMPY_EXTRA_PEERS=10.99.0.3:KEY,10.99.0.4:KEY
#   COMPY_ALLOW_PEER_TRAFFIC=0
#   COMPY_MAIN_IP=...            (main public IP; COMPY_PUBLIC_IP is the same)
#   COMPY_HOME_PUBKEY=...
#   COMPY_PORTS=tcp:...;udp:...
#   COMPY_HOST=name=... key=... ip=... public=... tcp=... udp=...   (one per host)
#   COMPY_HOSTS_COUNT=N
#   COMPY_WARNING=...            (zero or more)
# or:
#   COMPY_RESULT=fail
#   COMPY_ERROR=...
# Nonzero exit on failure. Full log: /var/log/compy-vps-setup.log
#
# NAT policy: MASQUERADE only tunnel-originated outbound packets.
# Inbound DNATed packets keep their original source address so fail2ban
# and mail logs on YunoHost see the real client. This requires the home
# box to route its default IPv4 traffic back through the tunnel.

set -u
# set -e is applied after the fail-trap helpers are in place, via a
# controlled runner, so COMPY_RESULT=fail is always printed.

umask 077

COMPY_DIR="/etc/compy"
COMPY_LOG="/var/log/compy-vps-setup.log"
COMPY_NFT="${COMPY_DIR}/compy.nft"
COMPY_PORTS_FILE="${COMPY_DIR}/ports.list"
COMPY_EXTRA_PEERS_FILE="${COMPY_DIR}/extra-peers.list"
COMPY_HOSTS_FILE="${COMPY_DIR}/hosts.list"
COMPY_STATE="${COMPY_DIR}/state"
WG_DIR="/etc/wireguard"
WG_IF="wg0"
WG_CONF="${WG_DIR}/${WG_IF}.conf"
SERVER_KEY="${COMPY_DIR}/wg-server.key"
SERVER_PUB="${COMPY_DIR}/wg-server.pub"
SYSCTL_FILE="/etc/sysctl.d/99-compy-forward.conf"
SELF_INSTALL="/usr/local/sbin/compy-vps-setup"

# Defaults
PEER_PUBKEY=""
PORTS_ARG=""
WG_PORT="51820"
SSH_PORT="22"
WG_SUBNET="10.99.0.0/24"
PUBLIC_IF=""
UNINSTALL=0
PURGE=0
# 1 = also SNAT DNATed inbound packets (needed while the home box is still split-tunnel).
SNAT_DNAT=1
# Extra peers: --extra-peer / --clear-extra-peers replace the stored list when given;
# if omitted, /etc/compy/extra-peers.list is re-used (same idea as ports.list).
EXTRA_PEERS_PROVIDED=0
CLEAR_EXTRA_PEERS=0
EXTRA_PEER_SPECS=()
EXTRA_PEER_KEYS=()
EXTRA_PEER_IPS=()
# Empty means "not passed"; resolve_allow_peer_traffic reads /etc/compy/state, default 0.
ALLOW_PEER_TRAFFIC=""
# Additional hosts (gate3 controller mode). Each host gets its own public IP
# (e.g. an OVH additional /32 on the VPS interface), a tunnel IP, a WG peer,
# DNAT on that public IP only, and SNAT of its outbound traffic to that IP.
# --host / --clear-hosts replace the stored list; if both are omitted,
# /etc/compy/hosts.list is re-used (a plain re-run never drops hosts).
HOSTS_PROVIDED=0
CLEAR_HOSTS=0
HOST_SPECS=()
HOST_NAMES=()
HOST_KEYS=()
HOST_IPS=()
HOST_PUBS=()
HOST_TCP=()
HOST_UDP=()
# Main public IPv4 of the VPS (COMPY's DNAT matches only this address).
MAIN_IP_ARG=""
MAIN_IP=""
# Allow a different --peer-pubkey than the one saved in /etc/compy/state.
REPLACE_HOME=0
# Print the saved state (read-only) and exit.
EXPORT_STATE=0
WARNINGS=()

# Log file is created in main() once we know we are root and not just --help.

# Timestamped log, plus a copy of every line we also want on stdout later.
log() {
    local ts
    ts="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    if [[ -w "$COMPY_LOG" ]] || [[ -w "$(dirname "$COMPY_LOG")" ]]; then
        printf '%s %s\n' "$ts" "$*" >>"$COMPY_LOG" 2>/dev/null || true
    fi
}

# Human messages go to stderr (and the log) so stdout stays parseable.
msg() {
    log "$*"
    printf '%s\n' "$*" >&2
}

emit() {
    # Machine-readable line: stdout + log.
    log "$*"
    printf '%s\n' "$*"
}

fail() {
    local err="${1:-unknown error}"
    # Flatten newlines so COMPY_ERROR stays one line.
    err="${err//$'\n'/ }"
    emit "COMPY_RESULT=fail"
    emit "COMPY_ERROR=${err}"
    exit 1
}

usage() {
    cat >&2 <<'EOF'
Usage: compy-vps-setup [options]

  --peer-pubkey KEY   Home Compy (YunoHost) WireGuard public key (required except --uninstall)
  --ports LIST        tcp:25,80,443,587;udp:   (required except --uninstall;
                      on re-run, omitted LIST is re-read from /etc/compy/ports.list)
  --wg-port N         WireGuard listen port (default 51820)
  --ssh-port N        SSH port to keep open on this VPS (default 22)
  --wg-subnet CIDR    Tunnel subnet (default 10.99.0.0/24). Server = first host, peer = second.
  --public-if IFACE   Public interface (auto-detected from the IPv4 default route)
  --dnat-snat         SNAT DNATed inbound packets toward the home peer (default; safe
                      with a split-tunnel client). Hide visitor IPs from YunoHost.
  --no-dnat-snat      Do not SNAT DNATed inbound packets. Use only after the home box
                      is a verified full tunnel, so replies return through wg0 and
                      YunoHost sees real client IPs.
  --extra-peer SPEC   Extra WireGuard peer (repeatable). SPEC is a 44-character public
                      key, optionally KEY=IP (the key already ends with =, so this
                      looks like KEY==10.99.0.3). If IP is omitted, the next free
                      host after the home peer is used (.3, .4, …). If any
                      --extra-peer or --clear-extra-peers is given, this list
                      replaces the stored list; if both are omitted,
                      /etc/compy/extra-peers.list is re-used (like --ports).
  --clear-extra-peers Drop all extra peers (alone to clear, or with --extra-peer
                      to replace the list).
  --allow-peer-traffic 0|1
                      When 1, forward traffic between WireGuard peers on the
                      tunnel subnet (so e.g. a Mac at 10.99.0.3 can reach the
                      home Compy at 10.99.0.2). Default 0. If omitted on a
                      re-run, the last saved value in /etc/compy/state is kept.
  --host LINE         Additional host (repeatable). LINE is whitespace-separated
                      field=value tokens, in any order:
                        name=LABEL public=IPv4 key=WGPUBKEY [ip=TUNNEL_IP]
                        [tcp=25,80,443-445] [udp=500,4500]
                      Example:
                        --host 'name=mail2 public=203.0.113.7 key=AbC...= tcp=25,443'
                      The host's traffic leaves with source = its public IP; its
                      ports are DNATed only for that public IP. If ip= is omitted,
                      the next free tunnel address from .10 up is used. If any
                      --host or --clear-hosts is given, this list replaces the
                      stored list; if both are omitted, /etc/compy/hosts.list is
                      re-used.
  --clear-hosts       Drop all additional hosts (alone, or with --host to replace).
  --public-ip IPv4    Main public IP of this VPS (default: the source address of
                      the default route). The home Compy ports are DNATed only
                      for this address.
  --replace-home-peer Accept a --peer-pubkey different from the saved home peer
                      (takeover by a new home server). Without it, a different
                      key is refused so a second controller cannot silently
                      steal the Gate.
  --export-state      Print the saved Gate state (ports, peers, hosts, keys of
                      peers, subnet) as COMPY_* lines and exit. Changes nothing.
  --uninstall         Stop WG, remove the nftables table and boot units. Keys are kept.
  --purge             With --uninstall, also delete keys and /etc/compy
  -h, --help          Show this help
EOF
}

# ---------------------------- argument parsing ----------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
        --peer-pubkey)
            [[ $# -ge 2 ]] || fail "missing value for --peer-pubkey"
            PEER_PUBKEY="$2"; shift 2 ;;
        --ports)
            [[ $# -ge 2 ]] || fail "missing value for --ports"
            PORTS_ARG="$2"; shift 2 ;;
        --wg-port)
            [[ $# -ge 2 ]] || fail "missing value for --wg-port"
            WG_PORT="$2"; shift 2 ;;
        --ssh-port)
            [[ $# -ge 2 ]] || fail "missing value for --ssh-port"
            SSH_PORT="$2"; shift 2 ;;
        --wg-subnet)
            [[ $# -ge 2 ]] || fail "missing value for --wg-subnet"
            WG_SUBNET="$2"; shift 2 ;;
        --public-if)
            [[ $# -ge 2 ]] || fail "missing value for --public-if"
            PUBLIC_IF="$2"; shift 2 ;;
        --dnat-snat)    SNAT_DNAT=1; shift ;;
        --no-dnat-snat) SNAT_DNAT=0; shift ;;
        --extra-peer)
            [[ $# -ge 2 ]] || fail "missing value for --extra-peer"
            EXTRA_PEERS_PROVIDED=1
            EXTRA_PEER_SPECS+=("$2"); shift 2 ;;
        --clear-extra-peers)
            EXTRA_PEERS_PROVIDED=1
            CLEAR_EXTRA_PEERS=1
            shift ;;
        --allow-peer-traffic)
            [[ $# -ge 2 ]] || fail "missing value for --allow-peer-traffic"
            ALLOW_PEER_TRAFFIC="$2"; shift 2 ;;
        --host)
            [[ $# -ge 2 ]] || fail "missing value for --host"
            HOSTS_PROVIDED=1
            HOST_SPECS+=("$2"); shift 2 ;;
        --clear-hosts)
            HOSTS_PROVIDED=1
            CLEAR_HOSTS=1
            shift ;;
        --public-ip)
            [[ $# -ge 2 ]] || fail "missing value for --public-ip"
            MAIN_IP_ARG="$2"; shift 2 ;;
        --replace-home-peer) REPLACE_HOME=1; shift ;;
        --export-state)      EXPORT_STATE=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        --purge)     PURGE=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           fail "unknown argument: $1" ;;
    esac
done

# ---------------------------- helpers ----------------------------

is_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && ((p >= 1 && p <= 65535))
}

is_port_or_range() {
    local p="$1"
    if [[ "$p" =~ ^[0-9]+$ ]]; then
        is_port "$p"
        return
    fi
    if [[ "$p" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        # Copy the captures first: is_port runs its own =~ and resets BASH_REMATCH.
        local lo="${BASH_REMATCH[1]}" hi="${BASH_REMATCH[2]}"
        is_port "$lo" && is_port "$hi" && ((10#$lo <= 10#$hi))
        return
    fi
    return 1
}

# Return 0 if a single port or any port in a range equals $2.
port_covers() {
    local token="$1" target="$2"
    if [[ "$token" =~ ^[0-9]+$ ]]; then
        [[ "$token" == "$target" ]]
        return
    fi
    if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        ((target >= BASH_REMATCH[1] && target <= BASH_REMATCH[2]))
        return
    fi
    return 1
}

# Parse "tcp:25,80,443-445;udp:500" into global arrays TCP_PORTS and UDP_PORTS.
# Accepts also "25,80/tcp" leftovers? No, stick to the documented format.
# Spaces are ignored. Empty proto lists are allowed.
parse_ports() {
    local raw="${1// /}"
    TCP_PORTS=()
    UDP_PORTS=()
    [[ -n "$raw" ]] || return 0

    local -a chunks=()
    IFS=';' read -r -a chunks <<<"$raw"
    local chunk proto list item
    for chunk in "${chunks[@]}"; do
        [[ -n "$chunk" ]] || continue
        if [[ "$chunk" != *:* ]]; then
            fail "port list item '$chunk' must look like tcp:80,443 or udp:500"
        fi
        proto="${chunk%%:*}"
        list="${chunk#*:}"
        proto="${proto,,}"
        [[ "$proto" == "tcp" || "$proto" == "udp" ]] || fail "unknown protocol '$proto' (use tcp or udp)"
        [[ -n "$list" ]] || continue
        local -a items=()
        IFS=',' read -r -a items <<<"$list"
        for item in "${items[@]}"; do
            [[ -n "$item" ]] || continue
            is_port_or_range "$item" || fail "invalid port or range '$item'"
            if [[ "$proto" == "tcp" ]]; then
                TCP_PORTS+=("$item")
            else
                UDP_PORTS+=("$item")
            fi
        done
    done
}

ports_to_canonical() {
    local out=""
    if ((${#TCP_PORTS[@]})); then
        local IFS=','
        out="tcp:${TCP_PORTS[*]}"
    else
        out="tcp:"
    fi
    if ((${#UDP_PORTS[@]})); then
        local IFS=','
        out="${out};udp:${UDP_PORTS[*]}"
    else
        out="${out};udp:"
    fi
    printf '%s' "$out"
}

# IPv4 dotted-quad <-> unsigned int
ip_to_int() {
    local -a o=()
    IFS=. read -r -a o <<<"$1"
    ((${#o[@]} == 4)) || return 1
    local i
    for i in "${o[@]}"; do
        [[ "$i" =~ ^[0-9]+$ ]] && ((i >= 0 && i <= 255)) || return 1
    done
    printf '%u' $(( (o[0] << 24) + (o[1] << 16) + (o[2] << 8) + o[3] ))
}

int_to_ip() {
    local n="$1"
    printf '%d.%d.%d.%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 ))
}

# Normalize --wg-subnet (network or address + prefix) into:
#   SUBNET_CIDR, SERVER_IP, PEER_IP, PREFIXLEN
parse_subnet() {
    local spec="$1"
    [[ "$spec" =~ ^([0-9.]+)/([0-9]+)$ ]] || fail "invalid --wg-subnet '$spec' (expected CIDR like 10.99.0.0/24)"
    local addr="${BASH_REMATCH[1]}"
    PREFIXLEN="${BASH_REMATCH[2]}"
    if [[ ! "$PREFIXLEN" =~ ^[0-9]+$ ]] || ((PREFIXLEN < 16 || PREFIXLEN > 30)); then
        fail "--wg-subnet prefix must be between /16 and /30 (got /$PREFIXLEN)"
    fi
    local addr_int mask net
    addr_int="$(ip_to_int "$addr")" || fail "invalid IPv4 address in --wg-subnet: $addr"
    mask=$(( (0xFFFFFFFF << (32 - PREFIXLEN)) & 0xFFFFFFFF ))
    # bash arithmetic on 32-bit may sign-extend; mask with 2^32-1 via printf
    net=$(( addr_int & mask ))
    # Force unsigned
    net="$(printf '%u' $(( net & 0xFFFFFFFF )) )"
    local bcast=$(( net | (0xFFFFFFFF ^ mask) ))
    local first=$(( net + 1 ))
    local second=$(( net + 2 ))
    (( second < bcast )) || fail "--wg-subnet $spec has fewer than two host addresses"
    SERVER_IP="$(int_to_ip "$first")"
    PEER_IP="$(int_to_ip "$second")"
    SUBNET_CIDR="$(int_to_ip "$net")/${PREFIXLEN}"
    NET_INT="$net"
    BCAST_INT="$(printf '%u' $(( bcast & 0xFFFFFFFF )) )"
}

is_wg_key() {
    # Standard WireGuard keys are 32 bytes base64 (44 chars, ending with =).
    [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

# Trim leading/trailing whitespace (including CR from a Windows textarea).
_trim() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Parse "KEY", "KEY=IP", or "KEY IP" into _ep_key and _ep_ip (ip may be empty).
# A WireGuard key already ends with =, so KEY=IP looks like Abcd...xyz==10.99.0.3.
parse_extra_peer_spec() {
    local spec
    spec="$(_trim "$1")"
    _ep_key=""
    _ep_ip=""
    if is_wg_key "$spec"; then
        _ep_key="$spec"
        return 0
    fi
    if [[ "$spec" =~ ^([A-Za-z0-9+/]{43}=)[=[:space:]]+([0-9]{1,3}(\.[0-9]{1,3}){3})$ ]]; then
        _ep_key="${BASH_REMATCH[1]}"
        _ep_ip="${BASH_REMATCH[2]}"
        is_wg_key "$_ep_key" || return 1
        return 0
    fi
    return 1
}

ip_is_tunnel_host() {
    local ip="$1" n
    n="$(ip_to_int "$ip")" || return 1
    (( n > NET_INT && n < BCAST_INT ))
}

_next_free_host() {
    # Requires used IPs in the USED_IPS array. Prints the first free host or returns 1.
    # Optional $1: offset from the network address to start at (default 1).
    local n start end cand ipu taken
    start=$(( NET_INT + ${1:-1} ))
    end=$(( BCAST_INT - 1 ))
    for ((n=start; n<=end; n++)); do
        cand="$(int_to_ip "$n")"
        taken=0
        for ipu in "${USED_IPS[@]}"; do
            if [[ "$ipu" == "$cand" ]]; then
                taken=1
                break
            fi
        done
        if [[ $taken -eq 0 ]]; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

load_extra_peer_specs_from_file() {
    EXTRA_PEER_SPECS=()
    local f="$COMPY_EXTRA_PEERS_FILE" line
    [[ -f "$f" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(_trim "$line")"
        [[ -n "$line" && "$line" != \#* ]] || continue
        EXTRA_PEER_SPECS+=("$line")
    done <"$f"
}

# Fill EXTRA_PEER_KEYS / EXTRA_PEER_IPS from --extra-peer/--clear-extra-peers,
# or from /etc/compy/extra-peers.list when those args were omitted.
# Requires PEER_PUBKEY, SERVER_IP, PEER_IP, NET_INT, BCAST_INT, SUBNET_CIDR.
# SERVER_PUBKEY is checked later if it is not set yet.
resolve_extra_peers() {
    EXTRA_PEER_KEYS=()
    EXTRA_PEER_IPS=()

    if [[ "${EXTRA_PEERS_PROVIDED:-0}" -eq 0 ]]; then
        if [[ -f "$COMPY_EXTRA_PEERS_FILE" ]]; then
            load_extra_peer_specs_from_file
            msg "Re-using extra peers from $COMPY_EXTRA_PEERS_FILE"
        fi
    elif [[ "${CLEAR_EXTRA_PEERS:-0}" -eq 1 && ${#EXTRA_PEER_SPECS[@]} -eq 0 ]]; then
        msg "Clearing all extra peers (--clear-extra-peers)"
    fi

    local spec key ip i j
    local -a keys=() ips=()
    for spec in "${EXTRA_PEER_SPECS[@]+"${EXTRA_PEER_SPECS[@]}"}"; do
        parse_extra_peer_spec "$spec" || fail "invalid --extra-peer '$spec' (expected a 44-character WireGuard public key, optionally KEY=IP)"
        key="$_ep_key"
        ip="$_ep_ip"
        if [[ "$key" == "$PEER_PUBKEY" ]]; then
            if [[ "${REPLACE_HOME:-0}" -eq 1 ]]; then
                msg "Dropping extra peer ${key:0:8}…: that key is now the home peer (--replace-home-peer)"
                continue
            fi
            fail "extra peer key matches the home Compy --peer-pubkey; the home peer is already in the tunnel"
        fi
        for ((i=0; i<${#HOST_KEYS[@]}; i++)); do
            if [[ "${HOST_KEYS[$i]}" == "$key" ]]; then
                fail "extra peer key ${key:0:8}… is also used by host ${HOST_NAMES[$i]}"
            fi
        done
        if [[ -n "${SERVER_PUBKEY:-}" && "$key" == "$SERVER_PUBKEY" ]]; then
            fail "extra peer key matches the VPS server public key"
        fi
        for ((i=0; i<${#keys[@]}; i++)); do
            if [[ "${keys[$i]}" == "$key" ]]; then
                fail "duplicate extra peer public key: $key"
            fi
        done
        if [[ -n "$ip" ]]; then
            ip_is_tunnel_host "$ip" || fail "extra peer IP '$ip' is not a usable host address in $SUBNET_CIDR"
            if [[ "$ip" == "$SERVER_IP" ]]; then
                fail "extra peer IP $ip is the VPS tunnel address"
            fi
            if [[ "$ip" == "$PEER_IP" ]]; then
                fail "extra peer IP $ip is the home Compy tunnel address"
            fi
            for ((i=0; i<${#HOST_IPS[@]}; i++)); do
                if [[ "${HOST_IPS[$i]}" == "$ip" ]]; then
                    fail "extra peer IP $ip is also used by host ${HOST_NAMES[$i]}"
                fi
            done
            for ((i=0; i<${#ips[@]}; i++)); do
                if [[ -n "${ips[$i]}" && "${ips[$i]}" == "$ip" ]]; then
                    fail "duplicate extra peer IP: $ip"
                fi
            done
        fi
        keys+=("$key")
        ips+=("$ip")
    done

    USED_IPS=("$SERVER_IP" "$PEER_IP")
    for ((i=0; i<${#HOST_IPS[@]}; i++)); do
        if [[ -n "${HOST_IPS[$i]}" ]]; then
            USED_IPS+=("${HOST_IPS[i]}")
        fi
    done
    for ((i=0; i<${#ips[@]}; i++)); do
        if [[ -n "${ips[$i]}" ]]; then
            USED_IPS+=("${ips[i]}")
        fi
    done

    for ((i=0; i<${#keys[@]}; i++)); do
        if [[ -z "${ips[$i]}" ]]; then
            ips[i]="$(_next_free_host)" || fail "no free tunnel address left in $SUBNET_CIDR for extra peers"
            USED_IPS+=("${ips[i]}")
        fi
        EXTRA_PEER_KEYS+=("${keys[$i]}")
        EXTRA_PEER_IPS+=("${ips[$i]}")
    done

    if ((${#EXTRA_PEER_KEYS[@]} > 0)); then
        local list=""
        for ((j=0; j<${#EXTRA_PEER_KEYS[@]}; j++)); do
            list+="${EXTRA_PEER_IPS[$j]} "
        done
        msg "Extra peers: ${#EXTRA_PEER_KEYS[@]} (${list% })"
    else
        msg "Extra peers: none"
    fi
}

reject_extra_peer_server_key() {
    local i
    for ((i=0; i<${#EXTRA_PEER_KEYS[@]}; i++)); do
        if [[ "${EXTRA_PEER_KEYS[$i]}" == "$SERVER_PUBKEY" ]]; then
            fail "extra peer key matches the VPS server public key"
        fi
    done
    for ((i=0; i<${#HOST_KEYS[@]}; i++)); do
        if [[ "${HOST_KEYS[$i]}" == "$SERVER_PUBKEY" ]]; then
            fail "host ${HOST_NAMES[$i]} key matches the VPS server public key"
        fi
    done
}

# If --allow-peer-traffic was omitted, re-read the last value from /etc/compy/state (default 0).
resolve_allow_peer_traffic() {
    if [[ -n "${ALLOW_PEER_TRAFFIC}" ]]; then
        [[ "$ALLOW_PEER_TRAFFIC" == "0" || "$ALLOW_PEER_TRAFFIC" == "1" ]]             || fail "--allow-peer-traffic must be 0 or 1 (got '$ALLOW_PEER_TRAFFIC')"
        return 0
    fi
    if [[ -f "$COMPY_STATE" ]]; then
        ALLOW_PEER_TRAFFIC="$(awk -F= '$1=="ALLOW_PEER_TRAFFIC" {sub(/^[^=]+=/,""); print; exit}' "$COMPY_STATE")"
        if [[ -n "$ALLOW_PEER_TRAFFIC" ]]; then
            msg "Re-using --allow-peer-traffic=$ALLOW_PEER_TRAFFIC from $COMPY_STATE"
        fi
    fi
    ALLOW_PEER_TRAFFIC="${ALLOW_PEER_TRAFFIC:-0}"
    [[ "$ALLOW_PEER_TRAFFIC" == "0" || "$ALLOW_PEER_TRAFFIC" == "1" ]]         || fail "invalid ALLOW_PEER_TRAFFIC in $COMPY_STATE (expected 0 or 1)"
}

save_extra_peers_file() {
    local j
    mkdir -p "$COMPY_DIR"
    {
        printf '%s\n' "# Generated by The Gate (compy-vps-setup). One peer per line: PUBLICKEY=IP"
        for ((j=0; j<${#EXTRA_PEER_KEYS[@]}; j++)); do
            printf '%s=%s\n' "${EXTRA_PEER_KEYS[$j]}" "${EXTRA_PEER_IPS[$j]}"
        done
    } >"$COMPY_EXTRA_PEERS_FILE"
    chmod 600 "$COMPY_EXTRA_PEERS_FILE"
}

extra_peers_emit_value() {
    local out="" j
    for ((j=0; j<${#EXTRA_PEER_KEYS[@]}; j++)); do
        [[ -n "$out" ]] && out+=","
        out+="${EXTRA_PEER_IPS[$j]}:${EXTRA_PEER_KEYS[$j]}"
    done
    printf '%s' "$out"
}


# ---------------------------- additional hosts (gate3) ----------------------------

warn() {
    msg "WARNING: $*"
    WARNINGS+=("$*")
}

# Read KEY from /etc/compy/state without sourcing it.
state_get() {
    [[ -f "$COMPY_STATE" ]] || return 0
    awk -v k="$1" 'index($0, k "=") == 1 {print substr($0, length(k) + 2); exit}' "$COMPY_STATE"
}

is_ipv4() {
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && ip_to_int "$1" >/dev/null
}

# A usable public unicast IPv4 (not 0/8, 127/8, multicast or reserved).
is_public_unicast() {
    is_ipv4 "$1" || return 1
    local first="${1%%.*}"
    ((first >= 1 && first <= 223 && first != 127))
}

# Validate a comma list of ports/ranges. Sets _canon (spaces removed).
# $2 is a label for the error message.
canon_port_csv() {
    local raw="${1// /}" label="$2" item
    _canon=""
    [[ -n "$raw" ]] || return 0
    local -a items=()
    IFS=',' read -r -a items <<<"$raw"
    for item in "${items[@]}"; do
        [[ -n "$item" ]] || continue
        is_port_or_range "$item" || fail "$label: invalid port or range '$item'"
        [[ -n "$_canon" ]] && _canon+=","
        _canon+="$item"
    done
}

# Parse one host line into _h_name _h_key _h_ip _h_pub _h_tcp _h_udp.
# Returns 1 for an empty/comment-only line; calls fail on a bad line.
# Each token is split on the FIRST "=", so key=Abc...= keeps its trailing "=".
parse_host_spec() {
    local orig="$1" line tok field value seen=" "
    line="${orig%%#*}"
    line="${line//$'\r'/ }"
    _h_name="" _h_key="" _h_ip="" _h_pub="" _h_tcp="" _h_udp=""
    local -a toks=()
    read -r -a toks <<<"$line"
    ((${#toks[@]})) || return 1
    for tok in "${toks[@]}"; do
        [[ "$tok" == *=* ]] || fail "host line '$orig': token '$tok' must look like field=value"
        field="${tok%%=*}"
        value="${tok#*=}"
        field="${field,,}"
        case "$field" in
            pubkey) field="key" ;;
            tunnel) field="ip" ;;
            public_ip) field="public" ;;
        esac
        case "$seen" in
            *" $field "*) fail "host line '$orig': field '$field' is given twice" ;;
        esac
        seen+="$field "
        case "$field" in
            name)   _h_name="$value" ;;
            key)    _h_key="$value" ;;
            ip)     _h_ip="$value" ;;
            public) _h_pub="$value" ;;
            tcp)    _h_tcp="$value" ;;
            udp)    _h_udp="$value" ;;
            *) fail "host line '$orig': unknown field '$field' (use name, key, ip, public, tcp, udp)" ;;
        esac
    done
    [[ "$_h_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] \
        || fail "host line '$orig': name= is required (1-32 characters: letters, digits, . _ -)"
    [[ -n "$_h_pub" ]] || fail "host $_h_name: public= (the host's public IPv4 on this VPS) is required"
    is_public_unicast "$_h_pub" || fail "host $_h_name: public=$_h_pub is not a public IPv4 address"
    if [[ -n "${NET_INT:-}" ]]; then
        local pn
        pn="$(ip_to_int "$_h_pub")"
        if ((pn >= NET_INT && pn <= BCAST_INT)); then
            fail "host $_h_name: public=$_h_pub is inside the tunnel subnet $SUBNET_CIDR"
        fi
    fi
    if [[ -n "$_h_key" ]]; then
        is_wg_key "$_h_key" || fail "host $_h_name: key= is not a 44-character WireGuard public key"
    fi
    if [[ -n "$_h_ip" ]]; then
        is_ipv4 "$_h_ip" || fail "host $_h_name: ip=$_h_ip is not an IPv4 address"
        if [[ -n "${NET_INT:-}" ]]; then
            ip_is_tunnel_host "$_h_ip" || fail "host $_h_name: ip=$_h_ip is not a usable host address in $SUBNET_CIDR"
        fi
    fi
    canon_port_csv "$_h_tcp" "host $_h_name tcp="
    _h_tcp="$_canon"
    canon_port_csv "$_h_udp" "host $_h_name udp="
    _h_udp="$_canon"
    return 0
}

host_canonical_line() {
    local i="$1"
    printf 'name=%s key=%s ip=%s public=%s tcp=%s udp=%s' \
        "${HOST_NAMES[$i]}" "${HOST_KEYS[$i]}" "${HOST_IPS[$i]}" "${HOST_PUBS[$i]}" "${HOST_TCP[$i]}" "${HOST_UDP[$i]}"
}

load_host_specs_from_file() {
    HOST_SPECS=()
    local line
    [[ -f "$COMPY_HOSTS_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(_trim "$line")"
        [[ -n "$line" && "$line" != \#* ]] || continue
        HOST_SPECS+=("$line")
    done <"$COMPY_HOSTS_FILE"
}

# Parse hosts from --host/--clear-hosts or /etc/compy/hosts.list.
# Fills HOST_* arrays; HOST_IPS entries may stay empty until assign_host_ips.
# Requires parse_subnet and PEER_PUBKEY.
resolve_hosts() {
    HOST_NAMES=() HOST_KEYS=() HOST_IPS=() HOST_PUBS=() HOST_TCP=() HOST_UDP=()
    if [[ "${HOSTS_PROVIDED:-0}" -eq 0 ]]; then
        if [[ -f "$COMPY_HOSTS_FILE" ]]; then
            load_host_specs_from_file
            msg "Re-using additional hosts from $COMPY_HOSTS_FILE"
        fi
    elif [[ "${CLEAR_HOSTS:-0}" -eq 1 && ${#HOST_SPECS[@]} -eq 0 ]]; then
        msg "Clearing all additional hosts (--clear-hosts)"
    fi
    local spec i
    for spec in "${HOST_SPECS[@]+"${HOST_SPECS[@]}"}"; do
        parse_host_spec "$spec" || continue
        [[ -n "$_h_key" ]] || fail "host $_h_name has no key= (the YunoHost controller fills it in, generating a keypair when the panel leaves it empty)"
        if [[ "$_h_key" == "$PEER_PUBKEY" ]]; then
            if [[ "${REPLACE_HOME:-0}" -eq 1 ]]; then
                msg "Dropping host $_h_name: its key is now the home peer (--replace-home-peer)"
                continue
            fi
            fail "host $_h_name uses the home Compy key; the home peer is already in the tunnel"
        fi
        if [[ -n "$_h_ip" && ( "$_h_ip" == "$SERVER_IP" || "$_h_ip" == "$PEER_IP" ) ]]; then
            fail "host $_h_name: ip=$_h_ip is reserved (VPS $SERVER_IP, home Compy $PEER_IP)"
        fi
        for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
            [[ "${HOST_NAMES[$i],,}" != "${_h_name,,}" ]] || fail "duplicate host name: $_h_name"
            [[ "${HOST_KEYS[$i]}" != "$_h_key" ]] || fail "hosts ${HOST_NAMES[$i]} and $_h_name use the same key"
            if [[ -n "$_h_ip" && "${HOST_IPS[$i]}" == "$_h_ip" ]]; then
                fail "hosts ${HOST_NAMES[$i]} and $_h_name use the same tunnel IP $_h_ip"
            fi
        done
        HOST_NAMES+=("$_h_name")
        HOST_KEYS+=("$_h_key")
        HOST_IPS+=("$_h_ip")
        HOST_PUBS+=("$_h_pub")
        HOST_TCP+=("$_h_tcp")
        HOST_UDP+=("$_h_udp")
    done
}

# Give hosts without ip= the next free tunnel address from .10 up
# (after extra peers have been resolved, so nothing is taken twice).
assign_host_ips() {
    local i ip
    USED_IPS=("$SERVER_IP" "$PEER_IP")
    for ((i=0; i<${#EXTRA_PEER_IPS[@]}; i++)); do
        USED_IPS+=("${EXTRA_PEER_IPS[$i]}")
    done
    for ((i=0; i<${#HOST_IPS[@]}; i++)); do
        [[ -z "${HOST_IPS[$i]}" ]] || USED_IPS+=("${HOST_IPS[$i]}")
    done
    for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
        [[ -z "${HOST_IPS[$i]}" ]] || continue
        ip="$(_next_free_host 10)" || ip="$(_next_free_host 1)" \
            || fail "no free tunnel address left in $SUBNET_CIDR for host ${HOST_NAMES[$i]}"
        HOST_IPS[i]="$ip"
        USED_IPS+=("$ip")
    done
    if ((${#HOST_NAMES[@]} > 0)); then
        local list=""
        for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
            list+="${HOST_NAMES[$i]}=${HOST_IPS[$i]}->${HOST_PUBS[$i]} "
        done
        msg "Additional hosts: ${#HOST_NAMES[@]} (${list% })"
    else
        msg "Additional hosts: none"
    fi
}

# Lowest and highest port of a token ("80" or "1000-2000") into _lo/_hi.
_port_bounds() {
    if [[ "$1" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        _lo="${BASH_REMATCH[1]}"
        _hi="${BASH_REMATCH[2]}"
    else
        _lo="$1"
        _hi="$1"
    fi
}

# Refuse the same port on the same public IP for two owners (home Compy on
# MAIN_IP, or hosts). Different public IPs may reuse ports. SSH and WG ports
# are refused for every host on every IP.
check_port_collisions() {
    local -a e_ip=() e_proto=() e_owner=() e_tok=()
    local t i j proto
    for t in "${TCP_PORTS[@]+"${TCP_PORTS[@]}"}"; do
        e_ip+=("$MAIN_IP"); e_proto+=("tcp"); e_owner+=("home Compy"); e_tok+=("$t")
    done
    for t in "${UDP_PORTS[@]+"${UDP_PORTS[@]}"}"; do
        e_ip+=("$MAIN_IP"); e_proto+=("udp"); e_owner+=("home Compy"); e_tok+=("$t")
    done
    for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
        for proto in tcp udp; do
            local csv
            if [[ "$proto" == "tcp" ]]; then csv="${HOST_TCP[$i]}"; else csv="${HOST_UDP[$i]}"; fi
            [[ -n "$csv" ]] || continue
            local -a toks=()
            IFS=',' read -r -a toks <<<"$csv"
            for t in "${toks[@]}"; do
                if port_covers "$t" "$SSH_PORT"; then
                    fail "host ${HOST_NAMES[$i]}: refusing to DNAT $proto port $SSH_PORT (SSH port of this VPS)"
                fi
                if port_covers "$t" "$WG_PORT"; then
                    fail "host ${HOST_NAMES[$i]}: refusing to DNAT $proto port $WG_PORT (WireGuard listen port)"
                fi
                e_ip+=("${HOST_PUBS[$i]}"); e_proto+=("$proto"); e_owner+=("host ${HOST_NAMES[$i]}"); e_tok+=("$t")
            done
        done
    done
    local alo ahi
    for ((i=0; i<${#e_tok[@]}; i++)); do
        _port_bounds "${e_tok[$i]}"; alo="$_lo"; ahi="$_hi"
        for ((j=i+1; j<${#e_tok[@]}; j++)); do
            [[ "${e_ip[$i]}" == "${e_ip[$j]}" && "${e_proto[$i]}" == "${e_proto[$j]}" ]] || continue
            [[ "${e_owner[$i]}" != "${e_owner[$j]}" ]] || continue
            _port_bounds "${e_tok[$j]}"
            if ((alo <= _hi && _lo <= ahi)); then
                fail "port collision on ${e_ip[$i]} ${e_proto[$i]}: ${e_owner[$i]} (${e_tok[$i]}) and ${e_owner[$j]} (${e_tok[$j]}). Use another public IP or drop the port from one of them."
            fi
        done
    done
}

# Warn (do not fail) if a host public IP is not configured on PUBLIC_IF.
check_host_public_ips() {
    local addrs i pub seen=" "
    addrs="$(ip -4 -o addr show dev "$PUBLIC_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"
    for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
        pub="${HOST_PUBS[$i]}"
        case "$seen" in *" $pub "*) continue ;; esac
        seen+="$pub "
        if ! grep -qxF "$pub" <<<"$addrs"; then
            warn "public IP $pub (host ${HOST_NAMES[$i]}) is not configured on $PUBLIC_IF; the rules are written anyway but traffic to it will not arrive. Add it now with: ip addr add $pub/32 dev $PUBLIC_IF ; make it permanent with netplan (add $pub/32 under addresses: for $PUBLIC_IF in /etc/netplan/*.yaml, then netplan apply) or ifupdown (up ip addr add $pub/32 dev $PUBLIC_IF in /etc/network/interfaces)."
        fi
    done
}

save_hosts_file() {
    local i
    mkdir -p "$COMPY_DIR"
    {
        printf '%s\n' "# Generated by The Gate (compy-vps-setup). One host per line: name= key= ip= public= tcp= udp="
        for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
            host_canonical_line "$i"
            printf '\n'
        done
    } >"$COMPY_HOSTS_FILE"
    chmod 600 "$COMPY_HOSTS_FILE"
}

# Main public IP: --public-ip, else the source address of the default route
# (if it is on PUBLIC_IF), else the first primary global address on
# PUBLIC_IF that is not a host public IP, else the saved MAIN_IP.
resolve_main_ip() {
    if [[ -n "$MAIN_IP_ARG" ]]; then
        is_public_unicast "$MAIN_IP_ARG" || fail "--public-ip $MAIN_IP_ARG is not a public IPv4 address"
        MAIN_IP="$MAIN_IP_ARG"
    else
        MAIN_IP="$(detect_public_ip || true)"
    fi
    local saved
    saved="$(state_get MAIN_IP)"
    if [[ -z "$MAIN_IP" && -n "$saved" ]]; then
        MAIN_IP="$saved"
        msg "Could not detect the main public IP; re-using MAIN_IP=$saved from $COMPY_STATE"
    elif [[ -n "$saved" && "$saved" != "$MAIN_IP" ]]; then
        msg "Note: main public IP is now $MAIN_IP (saved state had $saved)"
    fi
    [[ -n "$MAIN_IP" ]] || fail "could not detect the main public IPv4 of this VPS; pass --public-ip"
    msg "Main public IP: $MAIN_IP"
}

# Home peer guard: refuse to swap the home peer unless --replace-home-peer.
check_home_peer_change() {
    local old
    old="$(state_get PEER_PUBKEY)"
    [[ -n "$old" && "$old" != "$PEER_PUBKEY" ]] || return 0
    if [[ "${REPLACE_HOME:-0}" -eq 1 ]]; then
        msg "Replacing the home peer ${old:0:8}… with ${PEER_PUBKEY:0:8}… (--replace-home-peer)"
        return 0
    fi
    fail "this VPS already has a different home peer (${old:0:8}…). To manage the Gate from another server without moving the home role, use 'Adopt existing Gate' and then Re-sync; to make this server the home peer, turn on 'Replace home peer' (--replace-home-peer)."
}

# Read-only: print the saved state as COMPY_* lines.
do_export_state() {
    [[ -f "$COMPY_STATE" ]] || fail "no Gate state in $COMPY_STATE on this VPS (nothing to adopt)"
    local spk="" line main pif
    if [[ -f "$SERVER_PUB" ]]; then
        spk="$(tr -d '\n' <"$SERVER_PUB")"
    elif [[ -f "$SERVER_KEY" ]] && command -v wg >/dev/null 2>&1; then
        spk="$(wg pubkey <"$SERVER_KEY")"
    fi
    main="$(state_get MAIN_IP)"
    if [[ -z "$main" ]]; then
        pif="$(state_get PUBLIC_IF)"
        PUBLIC_IF="${PUBLIC_IF:-$pif}"
        if [[ -n "$PUBLIC_IF" ]]; then
            main="$(detect_public_ip || true)"
        fi
    fi
    local peers="" key ip
    if [[ -f "$COMPY_EXTRA_PEERS_FILE" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="$(_trim "$line")"
            [[ -n "$line" && "$line" != \#* ]] || continue
            parse_extra_peer_spec "$line" || continue
            key="$_ep_key"; ip="$_ep_ip"
            [[ -n "$peers" ]] && peers+=","
            peers+="${ip}:${key}"
        done <"$COMPY_EXTRA_PEERS_FILE"
    fi
    emit "COMPY_RESULT=ok"
    emit "COMPY_STATE_FOUND=1"
    emit "COMPY_SERVER_PUBKEY=${spk}"
    emit "COMPY_ENDPOINT_PORT=$(state_get WG_PORT)"
    emit "COMPY_SSH_PORT=$(state_get SSH_PORT)"
    emit "COMPY_WG_SERVER_IP=$(state_get SERVER_IP)"
    emit "COMPY_WG_PEER_IP=$(state_get PEER_IP)"
    emit "COMPY_WG_SUBNET=$(state_get WG_SUBNET)"
    emit "COMPY_HOME_PUBKEY=$(state_get PEER_PUBKEY)"
    emit "COMPY_SNAT_DNAT=$(state_get SNAT_DNAT)"
    emit "COMPY_ALLOW_PEER_TRAFFIC=$(state_get ALLOW_PEER_TRAFFIC)"
    emit "COMPY_MAIN_IP=${main}"
    emit "COMPY_PUBLIC_IP=${main}"
    if [[ -f "$COMPY_PORTS_FILE" ]]; then
        emit "COMPY_PORTS=$(tr -d '\n' <"$COMPY_PORTS_FILE")"
    else
        emit "COMPY_PORTS="
    fi
    emit "COMPY_EXTRA_PEERS=${peers}"
    local n=0
    if [[ -f "$COMPY_HOSTS_FILE" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="$(_trim "$line")"
            [[ -n "$line" && "$line" != \#* ]] || continue
            emit "COMPY_HOST=${line}"
            n=$((n + 1))
        done <"$COMPY_HOSTS_FILE"
    fi
    emit "COMPY_HOSTS_COUNT=${n}"
    exit 0
}

need_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        return 0
    fi
    fail "this script must run as root (try: sudo -n bash -s -- ...)"
}

detect_public_if() {
    local iface
    iface="$(ip -4 route show default 2>/dev/null | awk '/default/ {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
    [[ -n "$iface" ]] || fail "could not auto-detect the public interface (pass --public-if)"
    printf '%s' "$iface"
}

detect_public_ip() {
    # Main public IPv4 of this VPS. Additional IPs (e.g. OVH /32s for hosts)
    # may sit on the same interface, so "first address" is not good enough:
    #   1. the source address the kernel picks for the default route (no
    #      packet is sent), if it is a global address on PUBLIC_IF;
    #   2. else the first primary (non-secondary) global address on
    #      PUBLIC_IF that is not a host public IP;
    #   3. else the first global address on PUBLIC_IF that is not a host IP.
    local ip addrs line cand pass h skip
    addrs="$(ip -4 -o addr show dev "$PUBLIC_IF" scope global 2>/dev/null)"
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
    if [[ -n "$ip" ]] && awk '{print $4}' <<<"$addrs" | cut -d/ -f1 | grep -qxF "$ip"; then
        printf '%s' "$ip"
        return 0
    fi
    for pass in primary any; do
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            if [[ "$pass" == "primary" && " $line " == *" secondary "* ]]; then
                continue
            fi
            cand="$(awk '{print $4}' <<<"$line" | cut -d/ -f1)"
            skip=0
            for h in "${HOST_PUBS[@]+"${HOST_PUBS[@]}"}"; do
                [[ "$h" != "$cand" ]] || skip=1
            done
            if [[ -n "$cand" && $skip -eq 0 ]]; then
                printf '%s' "$cand"
                return 0
            fi
        done <<<"$addrs"
    done
    return 1
}

check_debian() {
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
    else
        fail "cannot read /etc/os-release"
    fi
    case "${ID:-}" in
        debian)
            case "${VERSION_ID:-}" in
                11|12|13|14) msg "Detected Debian ${VERSION_ID}" ;;
                *) msg "WARNING: Debian ${VERSION_ID:-unknown} is not in the tested list (11-14). Continuing." ;;
            esac
            ;;
        ubuntu)
            msg "WARNING: this script is written for Debian. Ubuntu ${VERSION_ID:-?} may work but is untested."
            ;;
        *)
            fail "unsupported OS '${ID:-unknown}'. This script expects plain Debian."
            ;;
    esac
}

# Refuse to DNAT the VPS SSH port or the WG listen port (would black-hole admin access).
validate_ports_against_reserved() {
    local token
    for token in "${TCP_PORTS[@]}"; do
        if port_covers "$token" "$SSH_PORT"; then
            fail "refusing to DNAT TCP port $SSH_PORT: that is the SSH port of this VPS (pass a different --ssh-port or remove it from --ports)"
        fi
        if port_covers "$token" "$WG_PORT"; then
            fail "refusing to DNAT TCP port $WG_PORT: that is the WireGuard listen port"
        fi
    done
    for token in "${UDP_PORTS[@]}"; do
        if port_covers "$token" "$WG_PORT"; then
            fail "refusing to DNAT UDP port $WG_PORT: that is the WireGuard listen port"
        fi
        if port_covers "$token" "$SSH_PORT"; then
            # Unusual, but possible if someone listed the SSH port under udp.
            fail "refusing to DNAT UDP port $SSH_PORT: that matches --ssh-port"
        fi
    done
}

# If we were launched over SSH, the server-side port should match --ssh-port.
warn_or_fail_ssh_session_port() {
    local sess="${SSH_CONNECTION:-}"
    [[ -n "$sess" ]] || return 0
    local dest_port
    dest_port="$(awk '{print $4}' <<<"$sess")"
    if [[ -n "$dest_port" && "$dest_port" != "$SSH_PORT" ]]; then
        fail "this SSH session is on port $dest_port but --ssh-port is $SSH_PORT; refusing to install a drop-by-default input chain that would lock you out"
    fi
}

nft_list_csv() {
    # Join port tokens for an nftables set/range list: { 80, 443, 1000-2000 }
    local -a items=("$@")
    ((${#items[@]})) || { printf ''; return 0; }
    local IFS=', '
    printf '%s' "${items[*]}"
}

# Per-host nft lines: host_fwd, host_dnat, host_snat (built before the heredoc).
build_host_nft_lines() {
    local i line tcsv ucsv
    host_fwd="" host_dnat="" host_snat=""
    for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
        tcsv="${HOST_TCP[$i]//,/, }"
        ucsv="${HOST_UDP[$i]//,/, }"
        printf -v line '        # host %s: public %s <-> tunnel %s\n' "${HOST_NAMES[$i]}" "${HOST_PUBS[$i]}" "${HOST_IPS[$i]}"
        host_fwd+="$line"
        host_dnat+="$line"
        host_snat+="$line"
        if [[ -n "$tcsv" ]]; then
            printf -v line '        iifname "%s" oifname "%s" ip daddr %s tcp dport { %s } accept\n' "$PUBLIC_IF" "$WG_IF" "${HOST_IPS[$i]}" "$tcsv"
            host_fwd+="$line"
            printf -v line '        iifname { "%s", "%s" } ip daddr %s tcp dport { %s } dnat to %s\n' "$PUBLIC_IF" "$WG_IF" "${HOST_PUBS[$i]}" "$tcsv" "${HOST_IPS[$i]}"
            host_dnat+="$line"
        fi
        if [[ -n "$ucsv" ]]; then
            printf -v line '        iifname "%s" oifname "%s" ip daddr %s udp dport { %s } accept\n' "$PUBLIC_IF" "$WG_IF" "${HOST_IPS[$i]}" "$ucsv"
            host_fwd+="$line"
            printf -v line '        iifname { "%s", "%s" } ip daddr %s udp dport { %s } dnat to %s\n' "$PUBLIC_IF" "$WG_IF" "${HOST_PUBS[$i]}" "$ucsv" "${HOST_IPS[$i]}"
            host_dnat+="$line"
        fi
        printf -v line '        oifname "%s" ip saddr %s snat to %s\n' "$PUBLIC_IF" "${HOST_IPS[$i]}" "${HOST_PUBS[$i]}"
        host_snat+="$line"
    done
}

write_nft_rules() {
    local tcp_csv udp_csv host_fwd host_dnat host_snat
    tcp_csv="$(nft_list_csv "${TCP_PORTS[@]+"${TCP_PORTS[@]}"}")"
    udp_csv="$(nft_list_csv "${UDP_PORTS[@]+"${UDP_PORTS[@]}"}")"
    build_host_nft_lines

    mkdir -p "$COMPY_DIR"
    # The file must not "flush ruleset". It only (re)defines table ip compy.
    cat >"$COMPY_NFT" <<EOF
# Generated by The Gate (compy-vps-setup). Do not edit; re-run the script.
# table ip = IPv4 only. IPv6 is out of scope for this version.
# Home is a full-tunnel client: replies to DNATed visitors, and all
# outbound internet from home, return through ${WG_IF}. Inbound SNAT
# of DNATed traffic is intentionally omitted so YunoHost sees real
# client IPs. Outbound MASQUERADE is required so those packets source
# from this VPS's public address.

table ip compy {
    chain input {
        type filter hook input priority filter; policy drop;
        ct state established,related accept
        iifname "lo" accept
        tcp dport ${SSH_PORT} accept
        udp dport ${WG_PORT} accept
        # ICMP: allow echo-request on the public interface (provider probes)
        # and on the WireGuard interface (your Compy pings the gateway, e.g.
        # 10.99.0.1). Also allow destination-unreachable and time-exceeded
        # on the tunnel for path-MTU and traceroute. Re-running this script
        # rewrites the table, so these rules are applied idempotently.
        iifname "${PUBLIC_IF}" icmp type echo-request accept
        iifname "${WG_IF}" icmp type { echo-request, destination-unreachable, time-exceeded } accept
        # DHCP client renewals on the public interface (OVH may use DHCP).
        udp sport 67 udp dport 68 accept
        counter drop
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
        # MTU 1420 → IPv4 TCP MSS 1380 (20+20 byte headers).
        tcp flags syn tcp option maxseg size set 1380
        ct state established,related accept
$(if [[ -n "$tcp_csv" ]]; then
    printf '        iifname "%s" oifname "%s" ip daddr %s tcp dport { %s } accept\n' "$PUBLIC_IF" "$WG_IF" "$PEER_IP" "$tcp_csv"
fi)
$(if [[ -n "$udp_csv" ]]; then
    printf '        iifname "%s" oifname "%s" ip daddr %s udp dport { %s } accept\n' "$PUBLIC_IF" "$WG_IF" "$PEER_IP" "$udp_csv"
fi)
${host_fwd}        # Hairpin: a tunnel member reaching another member's public ports
        # through a public IP (DNATed above). Only DNATed flows, so this does
        # not open peer-to-peer traffic (see --allow-peer-traffic for that).
        iifname "${WG_IF}" oifname "${WG_IF}" ct status dnat accept
        # Outbound internet from the home peer, extra peers and hosts.
        iifname "${WG_IF}" oifname "${PUBLIC_IF}" ip saddr ${SUBNET_CIDR} accept
$(if [[ "${ALLOW_PEER_TRAFFIC}" == "1" ]]; then
    printf '        # Optional: allow WireGuard peers to reach each other (e.g. a Mac and the home Compy).\n'
    printf '        iifname "%s" oifname "%s" ip saddr %s ip daddr %s accept\n' "$WG_IF" "$WG_IF" "$SUBNET_CIDR" "$SUBNET_CIDR"
fi)
        counter drop
    }

    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        # Home Compy: only the main public IP ${MAIN_IP}. Packets from ${WG_IF}
        # are matched too (hairpin), so tunnel members can reach each other's
        # PUBLIC ports through the public IPs (e.g. mail between two hosts).
$(if [[ -n "$tcp_csv" ]]; then
    printf '        iifname { "%s", "%s" } ip daddr %s tcp dport { %s } dnat to %s\n' "$PUBLIC_IF" "$WG_IF" "$MAIN_IP" "$tcp_csv" "$PEER_IP"
fi)
$(if [[ -n "$udp_csv" ]]; then
    printf '        iifname { "%s", "%s" } ip daddr %s udp dport { %s } dnat to %s\n' "$PUBLIC_IF" "$WG_IF" "$MAIN_IP" "$udp_csv" "$PEER_IP"
fi)
${host_dnat}    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        # Additional hosts leave with their own public IP (before the masquerade).
${host_snat}        # Always masquerade other tunnel-originated outbound internet.
        oifname "${PUBLIC_IF}" ip saddr ${SUBNET_CIDR} masquerade
$(if [[ "${SNAT_DNAT}" == "1" ]]; then
    printf '        # Temporary / split-tunnel compatibility: SNAT DNATed inbound so replies return through %s even if home is not full-tunnel yet.\n' "$WG_IF"
    printf '        oifname "%s" ip daddr %s ct status dnat snat to %s\n' "$WG_IF" "$PEER_IP" "$SERVER_IP"
else
    printf '        # No inbound SNAT: the home box is a full-tunnel client, so replies to visitors return through %s and YunoHost sees real client IPs.\n' "$WG_IF"
fi)
    }
}
EOF
    chmod 600 "$COMPY_NFT"
}

apply_nft_rules() {
    write_nft_rules
    if nft list table ip compy >/dev/null 2>&1; then
        nft delete table ip compy || fail "failed to delete the previous nftables table ip compy"
    fi
    nft -f "$COMPY_NFT" || fail "nft -f $COMPY_NFT failed; see $COMPY_LOG and the file contents"

    # Persist across reboot. Debian's /etc/nftables.conf starts with "flush ruleset".
    ensure_nftables_include
    systemctl enable nftables.service >/dev/null 2>&1 || true
    # Do not systemctl restart nftables here: that flushes the live ruleset and
    # would drop this SSH session if anything goes wrong mid-reload. enable is
    # enough; our table is already live. On boot, nftables.service loads the include.
}

ensure_nftables_include() {
    local nft_conf="/etc/nftables.conf"
    local include_line='include "/etc/compy/compy.nft"'
    if [[ ! -f "$nft_conf" ]]; then
        cat >"$nft_conf" <<EOF
#!/usr/sbin/nft -f
flush ruleset
${include_line}
EOF
        return 0
    fi
    if grep -qF "$include_line" "$nft_conf"; then
        return 0
    fi
    cp -a "$nft_conf" "${nft_conf}.compy-bak"
    printf '\n# The Gate persistence\n%s\n' "$include_line" >>"$nft_conf"
}

ensure_ip_forward() {
    cat >"$SYSCTL_FILE" <<'EOF'
# The Gate: required for DNAT of public ports and for masquerading
# outbound internet from the home WireGuard peer.
net.ipv4.ip_forward=1
EOF
    chmod 644 "$SYSCTL_FILE"
    sysctl -p "$SYSCTL_FILE" >/dev/null || fail "failed to enable net.ipv4.ip_forward"
}

install_packages() {
    export DEBIAN_FRONTEND=noninteractive
    msg "Installing wireguard and nftables (apt)..."
    apt-get update -y >>"$COMPY_LOG" 2>&1 || fail "apt-get update failed (see $COMPY_LOG)"
    apt-get install -y wireguard wireguard-tools nftables >>"$COMPY_LOG" 2>&1 \
        || fail "apt-get install wireguard nftables failed (see $COMPY_LOG)"
}

ensure_wg_module() {
    if [[ -d /sys/module/wireguard ]]; then
        return 0
    fi
    if modprobe wireguard >>"$COMPY_LOG" 2>&1; then
        return 0
    fi
    fail "the wireguard kernel module is not available (modprobe failed). Use a Debian kernel 5.6 or later, or install wireguard-dkms and headers."
}

ensure_server_keys() {
    mkdir -p "$COMPY_DIR" "$WG_DIR"
    chmod 700 "$COMPY_DIR" "$WG_DIR"
    if [[ -f "$SERVER_KEY" ]]; then
        msg "Reusing existing WireGuard server key in $SERVER_KEY (never silently regenerated)."
    else
        msg "Generating a new WireGuard server keypair."
        wg genkey >"$SERVER_KEY"
        chmod 600 "$SERVER_KEY"
    fi
    wg pubkey <"$SERVER_KEY" >"$SERVER_PUB"
    chmod 644 "$SERVER_PUB"
    SERVER_PUBKEY="$(tr -d '\n' <"$SERVER_PUB")"
    is_wg_key "$SERVER_PUBKEY" || fail "generated/existing server public key looks invalid"
}

write_wg_conf() {
    local key i
    key="$(tr -d '\n' <"$SERVER_KEY")"
    # Do not put PostUp/PostDown here: nftables is managed separately so
    # port re-sync does not require bouncing the tunnel.
    {
        cat <<EOF
[Interface]
Address = ${SERVER_IP}/${PREFIXLEN}
ListenPort = ${WG_PORT}
PrivateKey = ${key}
MTU = 1420

[Peer]
PublicKey = ${PEER_PUBKEY}
AllowedIPs = ${PEER_IP}/32
EOF
        for ((i=0; i<${#EXTRA_PEER_KEYS[@]}; i++)); do
            cat <<EOF

[Peer]
PublicKey = ${EXTRA_PEER_KEYS[$i]}
AllowedIPs = ${EXTRA_PEER_IPS[$i]}/32
EOF
        done
        for ((i=0; i<${#HOST_NAMES[@]}; i++)); do
            cat <<EOF

[Peer]
# host: ${HOST_NAMES[$i]} (public ${HOST_PUBS[$i]})
PublicKey = ${HOST_KEYS[$i]}
AllowedIPs = ${HOST_IPS[$i]}/32
EOF
        done
    } >"$WG_CONF"
    chmod 600 "$WG_CONF"
}

start_wg() {
    systemctl enable "wg-quick@${WG_IF}" >>"$COMPY_LOG" 2>&1 || fail "systemctl enable wg-quick@${WG_IF} failed"
    # If already running, reload the conf (peer key / port / address may have changed).
    if systemctl is-active --quiet "wg-quick@${WG_IF}"; then
        # wg syncconf cannot change Address/ListenPort in all cases; bounce safely.
        # The SSH session is on the public interface, not wg0, so this is OK.
        systemctl restart "wg-quick@${WG_IF}" >>"$COMPY_LOG" 2>&1 || fail "failed to restart wg-quick@${WG_IF} (see $COMPY_LOG)"
    else
        systemctl start "wg-quick@${WG_IF}" >>"$COMPY_LOG" 2>&1 || fail "failed to start wg-quick@${WG_IF} (see $COMPY_LOG)"
    fi
}

install_self() {
    # Keep a copy on the VPS so re-sync / uninstall can run without a stdin upload,
    # and so a later command=-restricted SSH key can call a fixed path.
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        cp -f "${BASH_SOURCE[0]}" "$SELF_INSTALL" 2>/dev/null || true
    fi
    # When launched via `bash -s`, BASH_SOURCE may be empty or /dev/fd — skip quietly.
    if [[ -x "$SELF_INSTALL" || -f "$SELF_INSTALL" ]]; then
        chmod 700 "$SELF_INSTALL" || true
    fi
}

save_state() {
    cat >"$COMPY_STATE" <<EOF
WG_PORT=${WG_PORT}
SSH_PORT=${SSH_PORT}
WG_SUBNET=${SUBNET_CIDR}
PUBLIC_IF=${PUBLIC_IF}
SNAT_DNAT=${SNAT_DNAT}
ALLOW_PEER_TRAFFIC=${ALLOW_PEER_TRAFFIC}
SERVER_IP=${SERVER_IP}
PEER_IP=${PEER_IP}
PEER_PUBKEY=${PEER_PUBKEY}
MAIN_IP=${MAIN_IP}
HOSTS_COUNT=${#HOST_NAMES[@]}
EOF
    chmod 600 "$COMPY_STATE"
    ports_to_canonical >"$COMPY_PORTS_FILE"
    chmod 600 "$COMPY_PORTS_FILE"
    save_extra_peers_file
    save_hosts_file
}

do_uninstall() {
    msg "Uninstalling The Gate (WG + nftables table). uninstall=$UNINSTALL purge=$PURGE"
    systemctl disable --now "wg-quick@${WG_IF}" >>"$COMPY_LOG" 2>&1 || true
    if nft list table ip compy >/dev/null 2>&1; then
        nft delete table ip compy || msg "WARNING: could not delete table ip compy"
    fi
    if [[ -f /etc/nftables.conf ]]; then
        # Leave the include line if the file still exists; remove the include if purging.
        if [[ "$PURGE" -eq 1 ]]; then
            sed -i '/# Compy Level 2 persistence/d;/# The Gate persistence/d;/include "\/etc\/compy\/compy.nft"/d' /etc/nftables.conf || true
        fi
    fi
    rm -f "$WG_CONF"
    if [[ "$PURGE" -eq 1 ]]; then
        rm -rf "$COMPY_DIR" "$SELF_INSTALL" "$SYSCTL_FILE"
        msg "Purged keys and $COMPY_DIR."
    else
        msg "Left keys and $COMPY_DIR in place (pass --purge to delete them)."
    fi
    emit "COMPY_RESULT=ok"
    emit "COMPY_SERVER_PUBKEY="
    emit "COMPY_ENDPOINT_PORT="
    emit "COMPY_WG_SERVER_IP="
    exit 0
}

# ---------------------------- main ----------------------------

main() {
    need_root
    mkdir -p "$(dirname "$COMPY_LOG")"
    touch "$COMPY_LOG"
    chmod 600 "$COMPY_LOG"
    # Do not use `exec 2> >(tee ...)`: that process substitution can outlive
    # the script, keep the SSH session open, and leave a YunoHost action
    # log stuck. msg() and the explicit redirects on apt/nft already log.

    msg "=== The Gate VPS setup starting (pid=$$) ==="
    if [[ "$EXPORT_STATE" -eq 1 ]]; then
        do_export_state
    fi
    check_debian

    is_port "$WG_PORT"  || fail "invalid --wg-port '$WG_PORT'"
    is_port "$SSH_PORT" || fail "invalid --ssh-port '$SSH_PORT'"
    warn_or_fail_ssh_session_port

    if [[ "$UNINSTALL" -eq 1 ]]; then
        do_uninstall
    fi

    parse_subnet "$WG_SUBNET"
    msg "Tunnel subnet ${SUBNET_CIDR}; server ${SERVER_IP}; home peer ${PEER_IP}"

    if [[ -z "$PUBLIC_IF" ]]; then
        PUBLIC_IF="$(detect_public_if)"
    fi
    ip link show "$PUBLIC_IF" >/dev/null 2>&1 || fail "public interface '$PUBLIC_IF' does not exist"
    msg "Public interface: $PUBLIC_IF"

    if [[ -z "$PEER_PUBKEY" ]]; then
        fail "--peer-pubkey is required"
    fi
    is_wg_key "$PEER_PUBKEY" || fail "invalid --peer-pubkey (expected a 44-character base64 WireGuard key)"
    check_home_peer_change

    if [[ -z "$PORTS_ARG" ]]; then
        if [[ -f "$COMPY_PORTS_FILE" ]]; then
            PORTS_ARG="$(tr -d '\n' <"$COMPY_PORTS_FILE")"
            msg "Re-using ports from $COMPY_PORTS_FILE: $PORTS_ARG"
        else
            fail "--ports is required on the first run"
        fi
    fi
    parse_ports "$PORTS_ARG"
    validate_ports_against_reserved
    msg "Port list: $(ports_to_canonical)"

    resolve_allow_peer_traffic
    resolve_hosts
    resolve_extra_peers
    assign_host_ips
    resolve_main_ip
    check_port_collisions
    check_host_public_ips
    msg "Allow traffic between peers: ${ALLOW_PEER_TRAFFIC}"

    install_packages
    ensure_wg_module
    ensure_ip_forward
    ensure_server_keys
    reject_extra_peer_server_key
    write_wg_conf
    start_wg
    apply_nft_rules
    save_state
    install_self

    # Best-effort handshake wait is done on the home side; the home peer
    # may not be up yet when this script finishes.
    PUBLIC_IP="$MAIN_IP"
    emit "COMPY_RESULT=ok"
    emit "COMPY_SERVER_PUBKEY=${SERVER_PUBKEY}"
    emit "COMPY_ENDPOINT_PORT=${WG_PORT}"
    emit "COMPY_WG_SERVER_IP=${SERVER_IP}"
    emit "COMPY_WG_PEER_IP=${PEER_IP}"
    emit "COMPY_WG_SUBNET=${SUBNET_CIDR}"
    emit "COMPY_PUBLIC_IP=${PUBLIC_IP}"
    emit "COMPY_EXTRA_PEERS=$(extra_peers_emit_value)"
    emit "COMPY_ALLOW_PEER_TRAFFIC=${ALLOW_PEER_TRAFFIC}"
    emit "COMPY_MAIN_IP=${MAIN_IP}"
    emit "COMPY_HOME_PUBKEY=${PEER_PUBKEY}"
    emit "COMPY_SNAT_DNAT=${SNAT_DNAT}"
    emit "COMPY_PORTS=$(ports_to_canonical)"
    local hi w
    for ((hi=0; hi<${#HOST_NAMES[@]}; hi++)); do
        emit "COMPY_HOST=$(host_canonical_line "$hi")"
    done
    emit "COMPY_HOSTS_COUNT=${#HOST_NAMES[@]}"
    for w in "${WARNINGS[@]+"${WARNINGS[@]}"}"; do
        emit "COMPY_WARNING=${w//$'\n'/ }"
    done
    msg "=== The Gate VPS setup finished successfully ==="
}

main "$@"
