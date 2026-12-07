#!/usr/bin/env bash
set -euo pipefail

# ─── Configuration ───────────────────────────────────────────────────────────
SERVICE_NAME="pihole"
CONTAINER_NAME="pihole"
REQUIRED_RAM_MB=256
REQUIRED_DISK_GB=1
DEFAULT_PORT="8110"
RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/10-no-stub-listener.conf"

# ─── Colors ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; PURPLE='\033[0;35m'; NC='\033[0m'

print_status()  { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

# ─── Helpers ─────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Use sudo for docker only when the current user can't reach the daemon.
DOCKER="docker"
docker info &>/dev/null || DOCKER="sudo docker"

get_host_ip() { ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}'; }
web_port() { echo "${PIHOLE_WEB_PORT:-$DEFAULT_PORT}"; }

load_env() {
    # shellcheck disable=SC1091
    [[ -f .env ]] && { set -a; source .env; set +a; }
    return 0
}

check_docker() {
    if ! command -v docker &>/dev/null; then print_error "Docker is not installed"; exit 1; fi
    if ! $DOCKER info &>/dev/null; then print_error "Docker is not running"; exit 1; fi
    if ! $DOCKER compose version &>/dev/null; then print_error "Docker Compose V2 is required"; exit 1; fi
    print_success "Docker is running"
}

check_system() {
    local total_ram; total_ram=$(free -m | awk 'NR==2{print $2}')
    if (( total_ram < REQUIRED_RAM_MB )); then
        print_warning "Low memory: ${total_ram}MB, ${REQUIRED_RAM_MB}MB recommended"
    else
        print_success "Memory check passed (${total_ram}MB)"
    fi
    local available_disk; available_disk=$(df -BG . | awk 'NR==2{print int($4)}')
    if (( available_disk < REQUIRED_DISK_GB )); then
        print_warning "Low disk space: ${available_disk}GB available, ${REQUIRED_DISK_GB}GB recommended"
    else
        print_success "Disk space check passed (${available_disk}GB available)"
    fi
}

setup_env() {
    if [[ ! -f .env ]]; then
        cp .env.example .env
        print_success "Created .env from .env.example"
    else
        print_status "Using existing .env file"
    fi
    if ! grep -qE '^PIHOLE_PASSWORD=.+' .env; then
        local pw; pw=$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)
        sed -i "s|^PIHOLE_PASSWORD=.*|PIHOLE_PASSWORD=${pw}|" .env
        print_success "Generated an admin password (stored in .env)"
    fi
    chmod 600 .env
    load_env
}

# Port 53 must be free on all addresses. On Ubuntu/Debian, systemd-resolved's
# stub listener holds 127.0.0.53:53, which blocks Docker from publishing 53.
# Turn off only the stub: resolved keeps resolving for the host, and
# /etc/resolv.conf points straight at the upstream servers it learned.
free_port_53() {
    local holders; holders=$(sudo ss -Hlntup 'sport = :53' 2>/dev/null | grep -v '"docker-proxy"' || true)
    [[ -z "$holders" ]] && { print_success "Port 53 is free"; return 0; }

    if echo "$holders" | grep -q '"systemd-resolve"' && ! echo "$holders" | grep -vq '"systemd-resolve"'; then
        print_status "Turning off the systemd-resolved stub listener to free port 53..."
        sudo mkdir -p "$(dirname "$RESOLVED_DROPIN")"
        printf '[Resolve]\nDNSStubListener=no\n' | sudo tee "$RESOLVED_DROPIN" >/dev/null
        if [[ "$(readlink -f /etc/resolv.conf)" != "/run/systemd/resolve/resolv.conf" ]]; then
            sudo cp -P /etc/resolv.conf /etc/resolv.conf.pre-pihole
            sudo ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
        fi
        sudo systemctl restart systemd-resolved
        print_success "Port 53 freed (drop-in: ${RESOLVED_DROPIN})"
    else
        print_error "Something else is listening on port 53:"; echo "$holders"; exit 1
    fi
}

wait_for_service() {
    local host_ip; host_ip=$(get_host_ip)
    print_status "Waiting for ${SERVICE_NAME} to start..."
    for _ in $(seq 1 45); do
        local code; code=$(curl -s -o /dev/null -w "%{http_code}" "http://${host_ip}:$(web_port)/admin/" 2>/dev/null || true)
        if [[ "$code" == "200" || "$code" == "302" ]]; then
            echo; print_success "${SERVICE_NAME} is ready!"; return 0
        fi
        echo -n "."; sleep 2
    done
    echo; print_warning "${SERVICE_NAME} may still be starting. Check: ./setup.sh logs"; return 1
}

# ─── Commands ────────────────────────────────────────────────────────────────
cmd_setup() {
    echo -e "${PURPLE}================================${NC}"
    echo -e "${PURPLE}   ${SERVICE_NAME} Setup${NC}"
    echo -e "${PURPLE}================================${NC}"
    echo

    check_docker
    check_system
    setup_env
    free_port_53

    mkdir -p etc-pihole
    print_status "Starting ${SERVICE_NAME}..."
    $DOCKER compose up -d
    wait_for_service || true

    local host_ip; host_ip=$(get_host_ip)
    echo
    print_success "Setup complete!"
    echo
    echo -e "${BLUE}Access Information:${NC}"
    echo "  Admin UI:   http://${host_ip}:$(web_port)/admin/"
    echo "  Password:   PIHOLE_PASSWORD in ${SCRIPT_DIR}/.env"
    echo "  DNS server: ${host_ip}:53"
    echo
    echo -e "${BLUE}Next steps:${NC}"
    echo "  1. ./setup.sh test"
    echo "  2. Add blocklists in the UI (Lists), then Tools → Update Gravity"
    echo "  3. Set ${host_ip} as the DNS server in your router's DHCP settings"
}

cmd_start()   { load_env; $DOCKER compose up -d; print_success "${SERVICE_NAME} started at http://$(get_host_ip):$(web_port)/admin/"; }
cmd_stop()    { $DOCKER compose down; print_success "${SERVICE_NAME} stopped"; }
cmd_restart() { $DOCKER compose restart; print_success "${SERVICE_NAME} restarted"; }
cmd_logs()    { $DOCKER compose logs -f; }
cmd_shell()   { $DOCKER exec -it "$CONTAINER_NAME" bash; }
cmd_gravity() { $DOCKER exec "$CONTAINER_NAME" pihole -g; }

cmd_test() {
    load_env
    local host_ip; host_ip=$(get_host_ip)
    echo -e "${BLUE}=== DNS Resolution Test (${host_ip}) ===${NC}"

    echo -n "  Resolves (example.com):    "
    if [[ -n "$(dig "@${host_ip}" example.com +short +time=3 2>/dev/null)" ]]; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${RED}FAILED${NC}"
    fi

    echo -n "  Blocks (doubleclick.net):  "
    local blocked; blocked=$(dig "@${host_ip}" doubleclick.net +short +time=3 2>/dev/null | head -1)
    if [[ "$blocked" == "0.0.0.0" ]]; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${YELLOW}NOT BLOCKED (got '${blocked}' — are blocklists loaded?)${NC}"
    fi

    echo -n "  Web interface:             "
    local code; code=$(curl -s -o /dev/null -w "%{http_code}" "http://${host_ip}:$(web_port)/admin/" 2>/dev/null || true)
    if [[ "$code" == "200" || "$code" == "302" ]]; then
        echo -e "${GREEN}OK${NC}"
    else
        echo -e "${RED}FAILED (HTTP ${code})${NC}"
    fi
}

cmd_status() {
    echo -e "${BLUE}=== ${SERVICE_NAME} Status ===${NC}"
    $DOCKER compose ps
}

cmd_update() {
    load_env
    $DOCKER compose pull
    $DOCKER compose up -d
    print_success "${SERVICE_NAME} updated"
}

show_usage() {
    echo "${SERVICE_NAME} Management Script"
    echo
    echo "Usage: ./setup.sh [command]"
    echo
    echo "Commands:"
    echo "  setup     Free port 53, create .env, start (default)"
    echo "  start     Start the service"
    echo "  stop      Stop the service"
    echo "  restart   Restart the service"
    echo "  logs      Follow logs"
    echo "  shell     Open a shell in the container"
    echo "  gravity   Re-download blocklists"
    echo "  test      Test resolution, blocking and the web UI"
    echo "  status    Show service status"
    echo "  update    Pull the pinned image and recreate"
    echo "  help      Show this help message"
}

# ─── Main ────────────────────────────────────────────────────────────────────
case "${1:-setup}" in
    setup)    cmd_setup ;;
    start)    cmd_start ;;
    stop)     cmd_stop ;;
    restart)  cmd_restart ;;
    logs)     cmd_logs ;;
    shell)    cmd_shell ;;
    gravity)  cmd_gravity ;;
    test)     cmd_test ;;
    status)   cmd_status ;;
    update)   cmd_update ;;
    help|--help|-h) show_usage ;;
    *)  print_error "Unknown command: $1"; echo; show_usage; exit 1 ;;
esac
