# wireguard-go-vpn

**Pure userspace WireGuard VPN in a container** — no kernel module required on the host. Built with `wireguard-go`, managed via SSH.

## Features

- 🚀 **Pure userspace** — runs on any VPS/container host (no kernel module, no DKMS, no `/lib/modules`)
- 🔀 **Split tunneling by default** — clients keep their own internet, only VPN traffic routes through tunnel
- 🎯 **Per-client override** — give specific clients full tunnel (`0.0.0.0/0`) when needed
- 📱 **QR codes** — scan with WireGuard mobile app for instant setup
- 🔐 **SSH management** — `add-client`, `remove-client`, `list-clients`, `show-client`
- 💾 **Persistent configs** — keys and peer configs survive container restarts
- 🐳 **Minimal privileges** — only `NET_ADMIN` + `/dev/net/tun` (no `SYS_MODULE`)

## Quick Start

```bash
# 1. Clone and configure
git clone <this-repo> wireguard-go-vpn
cd wireguard-go-vpn
cp .env.example .env
# Edit .env if needed (WG_ENDPOINT=your-domain.com)

# 2. Build and start
docker compose up -d --build

# 3. Add your first client
docker exec wireguard-go-vpn add-client phone

# 4. Scan the QR code with WireGuard app → Connected!
```

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                    HOST (any Linux VPS)                     │
│  ┌─────────────────────────────────────────────────────┐   │
│  │  Docker Container (wireguard-go-vpn)                │   │
│  │  ┌─────────────┐  ┌─────────────┐  ┌────────────┐  │   │
│  │  │ wg0 (TUN)   │  │ wireguard-go│  │ Management │  │   │
│  │  │ interface   │◄─│ (userspace) │  │ CLI        │  │   │
│  │  └─────────────┘  └─────────────┘  └────────────┘  │   │
│  └─────────────────────────────────────────────────────┘   │
│         ▲                    ▲                    ▲         │
│         │                    │                    │         │
│    ┌────┴────┐         ┌────┴────┐         ┌────┴────┐     │
│    │ Volumes │         │  Ports  │         │  SSH    │     │
│    │./config │         │51820/udp│         │  mgmt   │     │
│    └─────────┘         └─────────┘         └─────────┘     │
└─────────────────────────────────────────────────────────────┘
```

## Requirements

- Docker + Docker Compose
- Linux host with `/dev/net/tun` (standard on all VPS)
- UDP port 51820 open in firewall

## Configuration

### Environment Variables (`.env`)

| Variable | Default | Description |
|----------|---------|-------------|
| `WG_ENDPOINT` | `auto` | Server public domain/IP. `auto` = detect via ifconfig.me |
| `WG_SUBNET` | `10.13.13.0/24` | VPN subnet CIDR |
| `WG_SERVER_IP` | `10.13.13.1` | Server IP in VPN subnet |
| `WG_PORT` | `51820` | UDP listen port |
| `WG_DNS` | `1.1.1.1,8.8.8.8` | DNS servers for clients |
| `WG_ALLOWED_IPS` | `10.13.13.0/24` | **Default client routing** — split tunnel |
| `WG_KEEPALIVE` | `25` | Persistent keepalive (seconds) |
| `WG_CLIENT_ALLOWED_IPS_<NAME>` | — | Per-client override (e.g. `WG_CLIENT_ALLOWED_IPS_LAPTOP=0.0.0.0/0`) |

### Split vs Full Tunnel

| Mode | `WG_ALLOWED_IPS` | Client `AllowedIPs` | Use Case |
|------|------------------|---------------------|----------|
| **Split (default)** | `10.13.13.0/24` | `10.13.13.0/24` | Access VPN peers only, keep local internet |
| **Full** | `0.0.0.0/0` | `0.0.0.0/0` | Route all traffic through VPN |

**Per-client override** (in `.env` or docker-compose.yml):
```yaml
environment:
  - WG_ALLOWED_IPS=10.13.13.0/24           # Default: split
  - WG_CLIENT_ALLOWED_IPS_LAPTOP=0.0.0.0/0  # Laptop gets full tunnel
  - WG_CLIENT_ALLOWED_IPS_WORKPC=0.0.0.0/0  # Work PC gets full tunnel
```

## Management Commands

All commands run **inside the container** via `docker exec`:

```bash
# Add client (split tunnel by default)
docker exec wireguard-go-vpn add-client phone

# Add client with full tunnel (one-time override)
WG_CLIENT_ALLOWED_IPS_WORKPC=0.0.0.0/0 docker exec wireguard-go-vpn add-client workpc

# List all clients + active connections
docker exec wireguard-go-vpn list-clients

# Show client config + QR code
docker exec wireguard-go-vpn show-client phone

# Remove client
docker exec wireguard-go-vpn remove-client old-device
```

### Output Example

```bash
$ docker exec wireguard-go-vpn add-client iphone
[14:32:15] Added client: iphone (10.13.13.2) — AllowedIPs: 10.13.13.0/24

── Client Config ────────────────────────────────────────
[Interface]
PrivateKey = xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
Address = 10.13.13.2/24
DNS = 1.1.1.1

[Peer]
PublicKey = yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy
Endpoint = vpn.example.com:51820
AllowedIPs = 10.13.13.0/24
PersistentKeepalive = 25

── QR Code ──────────────────────────────────────────────
████████████████████████████████████████
█ ▄▄▄▄▄ █▀▄ █ ▀▀▀ █ ▄▄▄▄▄ █
█ █   █ █ ▀▄█ ▀▄▄ █ █   █ █
█ █▄▄▄█ █ ▄▀▄ ▄▄▄ █ █▄▄▄█ █
█▄▄▄▄▄▄▄█ █▄▀ ▀▀▀ █▄▄▄▄▄▄▄█
████████████████████████████████████████
```

## Remote SSH Management

### Setup SSH alias (`~/.ssh/config`)

```ssh
Host vpn
    HostName your-server.com
    User youruser
    # IdentityFile ~/.ssh/vpn_key
```

### Daily operations from anywhere

```bash
# Add client
ssh vpn 'docker exec wireguard-go-vpn add-client newphone'

# Remove client
ssh vpn 'docker exec wireguard-go-vpn remove-client old-laptop'

# List clients
ssh vpn 'docker exec wireguard-go-vpn list-clients'

# Get config file for desktop
scp vpn:~/wireguard-go-vpn/config/peers/laptop_client.conf ~/laptop.conf

# Check status
ssh vpn 'docker exec wireguard-go-vpn wg show wg0'
```

## Client Configuration

### Mobile (iOS/Android)

1. Install **WireGuard** app
2. Tap `+` → `Create from QR code`
3. Scan QR from `show-client` output
4. Toggle on → Connected!

### Desktop (Linux/macOS/Windows)

```bash
# Option 1: Import config file
# Linux (NetworkManager)
nmcli connection import type wireguard file laptop_client.conf

# macOS (WireGuard app)
# File → Import Tunnel(s) from File → select laptop_client.conf

# Windows (WireGuard app)
# Import tunnel(s) from file → select laptop_client.conf
```

### Generated Client Config (Split Tunnel)

```ini
[Interface]
PrivateKey = <client-private-key>
Address = 10.13.13.2/24
DNS = 1.1.1.1

[Peer]
PublicKey = <server-public-key>
Endpoint = vpn.example.com:51820
AllowedIPs = 10.13.13.0/24        # ONLY VPN subnet
PersistentKeepalive = 25
```

## Firewall & Security

### Host Firewall (UFW)

```bash
sudo ufw allow 22/tcp          # SSH
sudo ufw allow 51820/udp       # WireGuard
sudo ufw enable
```

### Fail2Ban for SSH (recommended)

```bash
sudo apt install fail2ban
sudo tee /etc/fail2ban/jail.local <<'EOF'
[sshd]
enabled = true
port = ssh
filter = sshd
logpath = /var/log/auth.log
maxretry = 3
bantime = 1h
findtime = 10m
EOF
sudo systemctl restart fail2ban
```

## Backup & Restore

```bash
# Backup (run on server)
tar -czf wg-backup-$(date +%F).tar.gz config/

# Restore
tar -xzf wg-backup-2026-01-15.tar.gz
docker compose restart wireguard-go
```

## Troubleshooting

| Issue | Solution |
|-------|----------|
| Clients can't connect | Check UDP 51820 open; verify `WG_ENDPOINT` in `.env` |
| No internet through VPN | Expected for split tunnel! Use full tunnel override if needed |
| Config not persisting | Verify `./config:/config` volume mount |
| `wireguard-go` not found | Rebuild: `docker compose up -d --build` |
| Permission denied on `/dev/net/tun` | Ensure `cap_add: NET_ADMIN` and `devices: /dev/net/tun` |
| `sysctl: error setting key 'net.ipv4.ip_forward': Read-only file system` | Already fixed — IP forwarding is set via `sysctls:` in `docker-compose.yml` at container startup. If using `docker run`, add `--sysctl net.ipv4.ip_forward=1 --sysctl net.ipv6.conf.all.forwarding=1` |

## Performance

| Implementation | Throughput (typical) | Latency |
|----------------|---------------------|---------|
| Kernel module | 10+ Gbps | Lowest |
| **wireguard-go (this)** | **1-3 Gbps** | Low |

More than sufficient for personal VPN use (streaming, browsing, remote access).

## License

MIT — Use freely for personal or commercial projects.

## Credits

- [wireguard-go](https://git.zx2c4.com/wireguard-go/) — Userspace WireGuard implementation
- [WireGuard](https://www.wireguard.com/) — The VPN protocol
- Alpine Linux — Base image