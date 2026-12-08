#!/bin/bash
# WireGuard-Go Container Entrypoint — with Split Tunneling Support

set -eu

CONFIG_DIR="/config"
WG_CONF="${CONFIG_DIR}/wg0.conf"
KEYS_DIR="${CONFIG_DIR}/keys"
PEERS_DIR="${CONFIG_DIR}/peers"
INTERFACE="wg0"
PORT="${WG_PORT:-51820}"
SUBNET="${WG_SUBNET:-10.13.13.0/24}"
SERVER_IP="${WG_SERVER_IP:-10.13.13.1}"
DNS="${WG_DNS:-1.1.1.1}"
# DEFAULT: split tunnel (VPN subnet only)
# Override with WG_ALLOWED_IPS=0.0.0.0/0 for full tunnel
ALLOWED_IPS="${WG_ALLOWED_IPS:-10.13.13.0/24}"
KEEPALIVE="${WG_KEEPALIVE:-25}"
ENDPOINT="${WG_ENDPOINT:-auto}"

# Per-client override: WG_CLIENT_ALLOWED_IPS_<NAME>=0.0.0.0/0
# Example: WG_CLIENT_ALLOWED_IPS_IPHONE=0.0.0.0/0

log() { echo "[$(date '+%H:%M:%S')] $*"; }

# ── Setup TUN device ──────────────────────────────────────────
mkdir -p /dev/net
[[ -c /dev/net/tun ]] || mknod /dev/net/tun c 10 200
chmod 600 /dev/net/tun

# ── IP forwarding is set via docker-compose sysctls at container startup ─────
# sysctl -w net.ipv4.ip_forward=1 >/dev/null
# sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null

# ── Generate server keys if needed ────────────────────────────
mkdir -p "${KEYS_DIR}" "${PEERS_DIR}"
if [[ ! -f "${KEYS_DIR}/server_private.key" ]]; then
    log "Generating server keypair..."
    wg genkey | tee "${KEYS_DIR}/server_private.key" | wg pubkey > "${KEYS_DIR}/server_public.key"
    chmod 600 "${KEYS_DIR}/server_private.key"
fi

SERVER_PRIV=$(cat "${KEYS_DIR}/server_private.key")
SERVER_PUB=$(cat "${KEYS_DIR}/server_public.key")

# ── Detect public endpoint ────────────────────────────────────
if [[ "${ENDPOINT}" = "auto" ]]; then
    ENDPOINT=$(curl -s --max-time 5 ifconfig.me || curl -s --max-time 5 icanhazip.com || echo "YOUR_SERVER_IP")
    log "Auto-detected endpoint: ${ENDPOINT}"
fi

# ── Get per-client AllowedIPs (override) ──────────────────────
get_client_allowed_ips() {
    local name="$1"
    local var_name="WG_CLIENT_ALLOWED_IPS_$(echo "$name" | tr 'a-z-' 'A-Z_')"
    # Indirect expansion
    eval "value=\${${var_name}:-}"
    if [[ -n "$value" ]]; then
        echo "$value"
    else
        echo "${ALLOWED_IPS}"
    fi
}

# ── Build Server Config ───────────────────────────────────────
build_server_config() {
    cat > "${WG_CONF}" <<EOF
[Interface]
PrivateKey = ${SERVER_PRIV}
ListenPort = ${PORT}

EOF

    for peer_conf in "${PEERS_DIR}"/*.conf; do
        [[ -f "$peer_conf" ]] || continue
        [[ "$peer_conf" == *_client.conf ]] && continue  # Skip client configs

        PEER_NAME=$(basename "$peer_conf" .conf)
        # Use awk to extract value after first "=" (handles base64 keys with "=" padding)
        PEER_PUB=$(awk -F' = ' '/^PublicKey/ {print $2}' "$peer_conf")
        PEER_IP=$(awk -F' = ' '/^Address/ {print $2}' "$peer_conf" | cut -d'/' -f1)
        PEER_KA=$(awk -F' = ' '/^PersistentKeepalive/ {print $2}' "$peer_conf" || echo "${KEEPALIVE}")

        # Server side: only allow this peer's IP (single host)
        # This is the key for split tunnel — server only routes VPN subnet to peer
        cat >> "${WG_CONF}" <<EOF
[Peer]
# ${PEER_NAME}
PublicKey = ${PEER_PUB}
AllowedIPs = ${PEER_IP}/32
PersistentKeepalive = ${PEER_KA}
EOF
    done
}

# ── Start wireguard-go ────────────────────────────────────────
start_wireguard() {
    log "Starting wireguard-go on ${INTERFACE}:${PORT}..."
    log "Mode: $( [[ "${ALLOWED_IPS}" = "0.0.0.0/0" ]] && echo "FULL TUNNEL" || echo "SPLIT TUNNEL" )"

    # wireguard-go listens on all interfaces and accepts only the TUN name.
    # WG_PROCESS_FOREGROUND=1 suppresses kernel WireGuard detection warning
    # and prevents wireguard-go from exiting when kernel module is present.
    WG_PROCESS_FOREGROUND=1 wireguard-go "${INTERFACE}" &
    WG_GO_PID=$!

    for i in {1..10}; do
        ip link show "${INTERFACE}" >/dev/null 2>&1 && break
        sleep 0.5
    done

    ip address add "${SERVER_IP}/24" dev "${INTERFACE}"
    ip link set up dev "${INTERFACE}"

    wg setconf "${INTERFACE}" "${WG_CONF}"

    # ── FIREWALL RULES ────────────────────────────────────────
    # Only allow forwarding BETWEEN VPN peers (no internet)
    iptables -A FORWARD -i "${INTERFACE}" -o "${INTERFACE}" -j ACCEPT

    # NO MASQUERADE for internet — split tunnel!
    # NO FORWARD to/from physical interfaces

    # Allow established/related (for return traffic within VPN)
    iptables -A FORWARD -i "${INTERFACE}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    iptables -A FORWARD -o "${INTERFACE}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    log "WireGuard server running (split tunnel: peer-to-peer only)"
    log "Server Public Key: ${SERVER_PUB}"
    log "Endpoint: ${ENDPOINT}:${PORT}"
    log "VPN Subnet: ${SUBNET}"

    trap 'log "Shutting down..."; kill ${WG_GO_PID} 2>/dev/null; exit 0' TERM INT
    wait ${WG_GO_PID}
}

# ── Client Management ─────────────────────────────────────────
cmd_add_client() {
    local name="$1"
    local keepalive="${2:-${KEEPALIVE}}"

    [[ -z "$name" ]] && { echo "Usage: $0 add-client <name> [keepalive]"; exit 1; }
    [[ "$name" =~ ^[a-zA-Z0-9_-]+$ ]] || { echo "Invalid name"; exit 1; }
    [[ -f "${KEYS_DIR}/${name}_private.key" ]] && { echo "Client exists"; exit 1; }

    # Load server public key
    SERVER_PUB=$(cat "${KEYS_DIR}/server_public.key")

    # Generate keys
    wg genkey | tee "${KEYS_DIR}/${name}_private.key" | wg pubkey > "${KEYS_DIR}/${name}_public.key"
    chmod 600 "${KEYS_DIR}/${name}_private.key"

    CLIENT_PUB=$(cat "${KEYS_DIR}/${name}_public.key")
    CLIENT_PRIV=$(cat "${KEYS_DIR}/${name}_private.key")
    CLIENT_IP=$(find_next_ip)

    # Per-client allowed IPs (for client config)
    CLIENT_ALLOWED_IPS=$(get_client_allowed_ips "$name")

    # Server-side peer config (only this client's IP)
    cat > "${PEERS_DIR}/${name}.conf" <<EOF
PublicKey = ${CLIENT_PUB}
Address = ${CLIENT_IP}
PersistentKeepalive = ${keepalive}
EOF

    # Hot-add to running wireguard
    wg set "${INTERFACE}" peer "${CLIENT_PUB}" allowed-ips "${CLIENT_IP}/32" 2>/dev/null || true

    # Rebuild server config
    build_server_config
    wg setconf "${INTERFACE}" "${WG_CONF}"

    # ── Generate CLIENT CONFIG ────────────────────────────────
    # Client's AllowedIPs determines what routes through VPN
    # Split tunnel: 10.13.13.0/24 (only VPN subnet)
    # Full tunnel:  0.0.0.0/0 (everything)
    cat > "${PEERS_DIR}/${name}_client.conf" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${CLIENT_IP}/24
DNS = ${DNS}

[Peer]
PublicKey = ${SERVER_PUB}
Endpoint = ${ENDPOINT}:${PORT}
AllowedIPs = ${CLIENT_ALLOWED_IPS}
PersistentKeepalive = ${keepalive}
EOF
    chmod 600 "${PEERS_DIR}/${name}_client.conf"

    log "Added client: ${name} (${CLIENT_IP}) — AllowedIPs: ${CLIENT_ALLOWED_IPS}"
    echo ""
    echo "── Client Config ────────────────────────────────────────"
    cat "${PEERS_DIR}/${name}_client.conf"
}

cmd_remove_client() {
    local name="$1"
    [[ -z "$name" ]] && { echo "Usage: $0 remove-client <name>"; exit 1; }
    [[ -f "${PEERS_DIR}/${name}.conf" ]] || { echo "Client not found"; exit 1; }

    PEER_PUB=$(awk -F' = ' '/^PublicKey/ {print $2}' "${PEERS_DIR}/${name}.conf")
    wg set "${INTERFACE}" peer "${PEER_PUB}" remove 2>/dev/null || true

    rm -f "${KEYS_DIR}/${name}_private.key" "${KEYS_DIR}/${name}_public.key"
    rm -f "${PEERS_DIR}/${name}.conf" "${PEERS_DIR}/${name}_client.conf"

    build_server_config
    wg setconf "${INTERFACE}" "${WG_CONF}"

    log "Removed client: ${name}"
}

cmd_list_clients() {
    echo "Configured Clients:"
    for f in "${PEERS_DIR}"/*_client.conf; do
        [[ -f "$f" ]] || continue
        name=$(basename "$f" _client.conf)
        ip=$(awk -F' = ' '/^Address/ {print $2}' "$f" | cut -d'/' -f1)
        allowed=$(awk -F' = ' '/^AllowedIPs/ {print $2}' "$f")
        mode="split"
        [[ "$allowed" = "0.0.0.0/0" ]] && mode="full"
        printf "  %-20s %-15s [%s tunnel]\n" "$name" "$ip" "$mode"
    done
    echo ""
    echo "Active Connections:"
    wg show "${INTERFACE}" endpoints 2>/dev/null | while read pub endpoint; do
        name="(unknown)"
        for f in "${PEERS_DIR}"/*.conf; do
            [[ -f "$f" ]] || continue
            [[ "$f" == *_client.conf ]] && continue
            peer_pub=$(awk -F' = ' '/^PublicKey/ {print $2}' "$f")
            [[ "$peer_pub" = "$pub" ]] && name=$(basename "$f" .conf) && break
        done
        printf "  %-20s %s\n" "$name" "$endpoint"
    done
}

cmd_show_client() {
    local name="$1"
    [[ -z "$name" ]] && { echo "Usage: $0 show-client <name>"; exit 1; }
    [[ -f "${PEERS_DIR}/${name}_client.conf" ]] || { echo "Client not found"; exit 1; }
    cat "${PEERS_DIR}/${name}_client.conf"
}

find_next_ip() {
    local used=()
    for f in "${PEERS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        [[ "$f" == *_client.conf ]] && continue
        if grep -q '^Address' "$f"; then
            ip=$(grep '^Address' "$f" | cut -d'=' -f2 | tr -d ' ' | cut -d'/' -f1)
            [[ $ip =~ 10\.13\.13\.([0-9]+) ]] && used+=("${BASH_REMATCH[1]}")
        fi
    done
    for i in {2..254}; do
        [[ ! " ${used[*]} " =~ " ${i} " ]] && { echo "10.13.13.${i}"; return; }
    done
    echo "No available IPs" >&2; exit 1
}

# ── Main ──────────────────────────────────────────────────────
case "${1:-server}" in
    server)
        build_server_config
        start_wireguard
        ;;
    add-client)
        shift; cmd_add_client "$@"
        ;;
    remove-client)
        shift; cmd_remove_client "$@"
        ;;
    list-clients)
        cmd_list_clients
        ;;
    show-client)
        shift; cmd_show_client "$@"
        ;;
    *)
        echo "Usage: $0 {server|add-client|remove-client|list-clients|show-client}"
        exit 1
        ;;
esac