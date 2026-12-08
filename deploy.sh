#!/usr/bin/env bash
# deploy.sh — Deploy wireguard-go-vpn to a remote machine via SSH
#
# Usage:
#   ./deploy.sh [options]
#
# Options:
#   -h, --host HOST          Remote hostname or IP (required)
#   -u, --user USER          SSH user (default: root)
#   -p, --path PATH          Remote deploy path (default: /opt/wireguard-go-vpn)
#   -k, --key PATH           SSH private key path (default: ~/.ssh/id_ed25519)
#   -P, --port PORT          SSH port (default: 22)
#   -b, --branch BRANCH      Git branch to deploy (default: main)
#   --no-build               Skip docker image build (use prebuilt)
#   --dockerfile FILE        Dockerfile to use (default: Dockerfile.wireguard-go-prebuilt)
#   --dry-run                Show commands without executing
#   --help                   Show this help
#
# Environment variables (can be set in .env.deploy):
#   DEPLOY_HOST, DEPLOY_USER, DEPLOY_PATH, DEPLOY_KEY, DEPLOY_BRANCH
#
# Example:
#   ./deploy.sh -h vpn.example.com -u root
#   DEPLOY_HOST=vpn.example.com ./deploy.sh

set -euo pipefail

# ── Defaults ────────────────────────────────────────────────────────
DEPLOY_HOST="${DEPLOY_HOST:-}"
DEPLOY_USER="${DEPLOY_USER:-root}"
DEPLOY_PATH="${DEPLOY_PATH:-/opt/wireguard-go-vpn}"
DEPLOY_KEY="${DEPLOY_KEY:-$HOME/.ssh/id_ed25519}"
DEPLOY_PORT="${DEPLOY_PORT:-22}"
DEPLOY_BRANCH="${DEPLOY_BRANCH:-main}"
DOCKERFILE="${DOCKERFILE:-Dockerfile.wireguard-go-prebuilt}"
BUILD_IMAGES=true
DRY_RUN=false

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log() { echo -e "${BLUE}[deploy]${NC} $*"; }
warn() { echo -e "${YELLOW}[warn]${NC} $*"; }
error() { echo -e "${RED}[error]${NC} $*" >&2; }
success() { echo -e "${GREEN}[ok]${NC} $*"; }

# ── Help ────────────────────────────────────────────────────────────
usage() {
    grep '^#' "$0" | cut -c4-
    exit 0
}

# ── Parse args ──────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--host) DEPLOY_HOST="$2"; shift 2 ;;
        -u|--user) DEPLOY_USER="$2"; shift 2 ;;
        -p|--path) DEPLOY_PATH="$2"; shift 2 ;;
        -k|--key) DEPLOY_KEY="$2"; shift 2 ;;
        -P|--port) DEPLOY_PORT="$2"; shift 2 ;;
        -b|--branch) DEPLOY_BRANCH="$2"; shift 2 ;;
        --dockerfile) DOCKERFILE="$2"; shift 2 ;;
        --no-build) BUILD_IMAGES=false; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        --help) usage ;;
        *) error "Unknown option: $1"; usage ;;
    esac
done

# ── Load .env.deploy if exists ──────────────────────────────────────
if [[ -f .env.deploy ]]; then
    log "Loading .env.deploy"
    set -a; source .env.deploy; set +a
fi

# ── Validate ────────────────────────────────────────────────────────
if [[ -z "$DEPLOY_HOST" ]]; then
    error "DEPLOY_HOST is required. Use -h/--host or set DEPLOY_HOST in .env.deploy"
    exit 1
fi

if [[ ! -f "$DEPLOY_KEY" ]]; then
    error "SSH key not found: $DEPLOY_KEY"
    exit 1
fi

# SSH options
SSH_OPTS=(-i "$DEPLOY_KEY" -p "$DEPLOY_PORT" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
RSYNC_OPTS=(-az --delete --exclude '.git' --exclude 'config/' --exclude '.env' --exclude '.env.*' --exclude '*.log')

# Remote commands runner
run_remote() {
    local cmd="$1"
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY RUN: ssh ${SSH_OPTS[*]} ${DEPLOY_USER}@${DEPLOY_HOST} \"$cmd\""
    else
        ssh "${SSH_OPTS[@]}" "${DEPLOY_USER}@${DEPLOY_HOST}" "$cmd"
    fi
}

run_remote_sudo() {
    local cmd="$1"
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY RUN: ssh ${SSH_OPTS[*]} ${DEPLOY_USER}@${DEPLOY_HOST} \"sudo $cmd\""
    else
        ssh "${SSH_OPTS[@]}" "${DEPLOY_USER}@${DEPLOY_HOST}" "sudo $cmd"
    fi
}

# Test SSH connectivity
test_ssh() {
    log "Testing SSH connection to ${DEPLOY_USER}@${DEPLOY_HOST}:${DEPLOY_PORT}..."
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY RUN: ssh -o ConnectTimeout=10 -o BatchMode=yes ${SSH_OPTS[*]} ${DEPLOY_USER}@${DEPLOY_HOST} 'echo ok'"
        return 0
    fi
    if ssh -o ConnectTimeout=10 -o BatchMode=yes "${SSH_OPTS[@]}" "${DEPLOY_USER}@${DEPLOY_HOST}" 'echo ok' >/dev/null 2>&1; then
        success "SSH connection OK"
        return 0
    else
        error "SSH connection failed. Check:"
        error "  - Host/IP: ${DEPLOY_HOST}"
        error "  - Port: ${DEPLOY_PORT} (use -P/--port if not 22)"
        error "  - User: ${DEPLOY_USER}"
        error "  - Key: ${DEPLOY_KEY} (must be in remote ~/.ssh/authorized_keys)"
        error "  - Firewall: port ${DEPLOY_PORT} open?"
        return 1
    fi
}

# Sync with rsync, fallback to scp
sync_repo() {
    log "Syncing repository..."
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY RUN: rsync ${RSYNC_OPTS[*]} -e \"ssh ${SSH_OPTS[*]}\" ./ ${DEPLOY_USER}@${DEPLOY_HOST}:${DEPLOY_PATH}/"
        return 0
    fi

    if rsync "${RSYNC_OPTS[@]}" -e "ssh ${SSH_OPTS[*]}" "./" "${DEPLOY_USER}@${DEPLOY_HOST}:${DEPLOY_PATH}/"; then
        success "Synced via rsync"
    else
        warn "rsync failed, falling back to scp..."
        # Create remote dir first
        run_remote "mkdir -p ${DEPLOY_PATH}"
        # Use scp with tar to preserve structure
        tar cz --exclude='.git' --exclude='config/' --exclude='.env*' --exclude='*.log' -C "$(dirname "$PWD")" "$(basename "$PWD")" \
            | ssh "${SSH_OPTS[@]}" "${DEPLOY_USER}@${DEPLOY_HOST}" "tar xz -C ${DEPLOY_PATH} --strip-components=1"
        success "Synced via scp+tar"
    fi
}

# ── Main deployment ─────────────────────────────────────────────────
main() {
    log "Deploying wireguard-go-vpn to ${DEPLOY_USER}@${DEPLOY_HOST}:${DEPLOY_PATH}"
    log "Branch: ${DEPLOY_BRANCH} | Dockerfile: ${DOCKERFILE} | Build: ${BUILD_IMAGES}"

    # 0. Test SSH connectivity
    test_ssh || exit 1

    # 1. Ensure remote directory exists
    log "Creating remote directory..."
    run_remote "mkdir -p ${DEPLOY_PATH}"

    # 2. Sync repo (rsync with scp fallback)
    sync_repo

    # 3. Install dependencies on remote
    log "Installing dependencies on remote..."
    run_remote_sudo "
        # Update package list
        apt-get update -qq

        # Install docker if not present
        if ! command -v docker &>/dev/null; then
            echo 'Installing Docker...'
            curl -fsSL https://get.docker.com | sh
            systemctl enable --now docker
        else
            echo 'Docker already installed'
        fi

        # Install docker compose plugin if not present
        if ! docker compose version &>/dev/null; then
            echo 'Installing Docker Compose plugin...'
            apt-get install -y -qq docker-compose-plugin
        else
            echo 'Docker Compose already installed'
        fi

        # Ensure user is in docker group
        usermod -aG docker ${DEPLOY_USER} 2>/dev/null || true

        # Install rsync if needed (for future syncs)
        apt-get install -y -qq rsync curl
    "

    # 4. Set up environment file on remote
    log "Setting up environment..."
    run_remote "
        cd ${DEPLOY_PATH}
        if [[ ! -f .env ]]; then
            if [[ -f .env.example ]]; then
                cp .env.example .env
                echo 'Created .env from .env.example — please edit with your values'
            else
                cat > .env <<'EOF'
WG_ENDPOINT=auto
WG_SUBNET=10.13.13.0/24
WG_SERVER_IP=10.13.13.1
WG_PORT=51820
WG_DNS=1.1.1.1,8.8.8.8
WG_ALLOWED_IPS=10.13.13.0/24
WG_KEEPALIVE=25
EOF
                echo 'Created default .env'
            fi
        else
            echo '.env already exists'
        fi
    "

    # 5. Update docker-compose.yml to use selected Dockerfile
    if [[ "$DOCKERFILE" != "Dockerfile.wireguard-go-prebuilt" ]]; then
        log "Updating docker-compose.yml to use ${DOCKERFILE}..."
        run_remote "
            cd ${DEPLOY_PATH}
            sed -i 's|dockerfile: Dockerfile.wireguard-go-prebuilt|dockerfile: ${DOCKERFILE}|' docker-compose.yml
        "
    fi

    # 6. Build and start
    if [[ "$BUILD_IMAGES" == true ]]; then
        log "Building Docker images..."
        run_remote "cd ${DEPLOY_PATH} && docker compose build --pull"
    else
        log "Skipping build (using prebuilt images)..."
        run_remote "cd ${DEPLOY_PATH} && docker compose pull"
    fi

    log "Starting services..."
    run_remote "cd ${DEPLOY_PATH} && docker compose up -d"

    # 7. Health check
    log "Waiting for health check..."
    run_remote "
        cd ${DEPLOY_PATH}
        for i in {1..30}; do
            if docker compose ps --format json | grep -q '\"Health\":\"healthy\"'; then
                echo 'Service healthy'
                break
            fi
            sleep 2
        done
        docker compose ps
        docker compose logs --tail=20
    "

    success "Deployment complete!"
    log "Manage with: ssh ${DEPLOY_USER}@${DEPLOY_HOST} 'cd ${DEPLOY_PATH} && docker compose <cmd>'"
    log "Add client:  ssh ${DEPLOY_USER}@${DEPLOY_HOST} 'docker exec wireguard-go-vpn add-client <name>'"
}

main "$@"