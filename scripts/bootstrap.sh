#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# Lapstack Bootstrap — Linux
#
# Checks prerequisites, generates .env, starts containers, waits for health.
#
# Usage:
#   ./scripts/bootstrap.sh              # CPU only
#   ./scripts/bootstrap.sh --gpu        # Enable GPU passthrough
#   ./scripts/bootstrap.sh --skip-start # Setup only, don't start containers
#   ./scripts/bootstrap.sh --reset      # Destroy volumes and start fresh
# ──────────────────────────────────────────────────────────────────────────────

set -euo pipefail

# ── Parse arguments ───────────────────────────────────────────────────────────
GPU_ENABLED=false
SKIP_START=false
RESET_VOLUMES=false

for arg in "$@"; do
    case "$arg" in
        --gpu)        GPU_ENABLED=true ;;
        --skip-start) SKIP_START=true ;;
        --reset)      RESET_VOLUMES=true ;;
        -h|--help)
            echo "Usage: $0 [--gpu] [--skip-start] [--reset]"
            echo "  --gpu         Enable NVIDIA GPU passthrough (Jellyfin NVENC)"
            echo "  --skip-start  Set up .env and directories but don't start containers"
            echo "  --reset       Destroy all Docker volumes and recreate (DATA LOSS!)"
            exit 0
            ;;
        *) echo "Unknown argument: $arg"; exit 1 ;;
    esac
done

# ── Resolve script directory ──────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

# ── Helpers ───────────────────────────────────────────────────────────────────
C_CYAN='\033[1;36m'
C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_RED='\033[0;31m'
C_GRAY='\033[0;37m'
C_RESET='\033[0m'

step()  { echo -e "\n${C_CYAN}=== $1 ===${C_RESET}"; }
ok()    { echo -e "  ${C_GREEN}OK${C_RESET}    $1"; }
warn()  { echo -e "  ${C_YELLOW}WARN${C_RESET}  $1"; }
err()   { echo -e "  ${C_RED}ERROR${C_RESET} $1"; }

gen_password() {
    tr -dc 'a-km-np-zA-HJ-NP-Z2-9' < /dev/urandom | head -c "${1:-16}"
}

gen_hex() {
    od -An -tx1 -N "${1:-32}" /dev/urandom | tr -d ' \n'
}

echo ""
echo -e "  ${C_CYAN}Lapstack Bootstrap${C_RESET}"
echo -e "  ${C_GRAY}GTX 1650 Mobile / i5-10300H / 32 GB${C_RESET}"
echo ""

# ── 1. Pre-flight: Docker ────────────────────────────────────────────────────
step "Checking prerequisites"

# Docker installed?
if ! command -v docker &> /dev/null; then
    err "Docker not found."
    echo ""
    echo -e "  ${C_YELLOW}Install Docker Engine:${C_RESET}"
    echo "  https://docs.docker.com/engine/install/"
    echo ""
    echo -e "  ${C_YELLOW}Quick install (Ubuntu/Debian):${C_RESET}"
    echo "  curl -fsSL https://get.docker.com | sh"
    echo "  sudo usermod -aG docker \$USER"
    echo "  # Log out and back in, then re-run this script"
    exit 1
fi
ok "Docker CLI found"

# Docker daemon running?
if ! docker info &> /dev/null; then
    err "Docker daemon is not running."
    echo -e "  ${C_YELLOW}Start it with: sudo systemctl start docker${C_RESET}"
    exit 1
fi
ok "Docker daemon is running"

# Docker Compose V2?
if ! docker compose version &> /dev/null; then
    err "Docker Compose V2 not available."
    echo -e "  ${C_YELLOW}Install it: sudo apt install docker-compose-plugin${C_RESET}"
    echo -e "  ${C_YELLOW}  or see: https://docs.docker.com/compose/install/${C_RESET}"
    exit 1
fi
COMPOSE_VER=$(docker compose version --short 2>/dev/null || echo "unknown")
ok "Docker Compose V2 available (v$COMPOSE_VER)"

# Current user in docker group?
if ! docker ps &> /dev/null 2>&1; then
    warn "You may need to run with sudo, or add your user to the docker group:"
    echo "    sudo usermod -aG docker \$USER"
fi

# ── 2. Pre-flight: NVIDIA GPU ────────────────────────────────────────────────
step "Checking GPU (optional)"

GPU_AVAILABLE=false
if command -v nvidia-smi &> /dev/null; then
    NVIDIA_OUT=$(nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader 2>&1) || true
    if [ $? -eq 0 ] && [ -n "$NVIDIA_OUT" ]; then
        GPU_AVAILABLE=true
        ok "NVIDIA GPU detected: $NVIDIA_OUT"

        # Check NVIDIA Container Toolkit
        if docker info 2>&1 | grep -qi nvidia; then
            ok "NVIDIA Container Toolkit available"
        else
            warn "NVIDIA runtime not detected in Docker"
            echo -e "    ${C_GRAY}Install: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html${C_RESET}"
            echo -e "    ${C_GRAY}Quick (Ubuntu/Debian):${C_RESET}"
            echo -e "    ${C_GRAY}  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg${C_RESET}"
            echo -e "    ${C_GRAY}  curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \\${C_RESET}"
            echo -e "    ${C_GRAY}    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \\${C_RESET}"
            echo -e "    ${C_GRAY}    sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list${C_RESET}"
            echo -e "    ${C_GRAY}  sudo apt update && sudo apt install -y nvidia-container-toolkit${C_RESET}"
            echo -e "    ${C_GRAY}  sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker${C_RESET}"
        fi
    else
        warn "nvidia-smi found but failed — GPU may not be available"
    fi
else
    warn "nvidia-smi not found — GPU passthrough will be skipped"
    echo -e "    ${C_GRAY}Jellyfin will use CPU transcoding. This is fine.${C_RESET}"
fi

if $GPU_ENABLED && ! $GPU_AVAILABLE; then
    warn "--gpu specified but no GPU detected — will attempt anyway"
fi

if $GPU_AVAILABLE && ! $GPU_ENABLED; then
    echo -e "  ${C_GRAY}TIP: GPU detected. Use --gpu to enable NVENC acceleration.${C_RESET}"
fi

# ── 3. Pre-flight: Repository ────────────────────────────────────────────────
step "Checking repository"

if [ ! -f "docker-compose.yml" ]; then
    err "docker-compose.yml not found. Run this script from the lapstack repo root."
    exit 1
fi
ok "Found docker-compose.yml"

if [ ! -f ".env.example" ]; then
    err ".env.example not found."
    exit 1
fi
ok "Found .env.example"

if $GPU_ENABLED && [ ! -f "docker-compose.gpu.yml" ]; then
    err "docker-compose.gpu.yml not found but --gpu was specified."
    exit 1
fi

# ── 4. Pre-flight: Disk space ────────────────────────────────────────────────
FREE_KB=$(df -k . | tail -1 | awk '{print $4}')
FREE_GB=$(( FREE_KB / 1024 / 1024 ))
if [ "$FREE_GB" -lt 30 ]; then
    warn "Only ${FREE_GB} GB free — recommend at least 50 GB"
else
    ok "${FREE_GB} GB free disk space"
fi

# ── 5. Pre-flight: Ports ─────────────────────────────────────────────────────
step "Checking port availability"

PORTS_TO_CHECK=(7575 9000 8096 2283 8384 22000 51820 51821 8443 8083 8084 3002 3001 8085 8082)
PORT_NAMES=("Homarr" "Portainer" "Jellyfin" "Immich" "Syncthing GUI" "Syncthing Sync" "WireGuard" "WireGuard UI" "Code-server" "IT Tools" "Stirling PDF" "Uptime Kuma" "EmulatorJS Mgmt" "EmulatorJS Play" "RomM")
CONFLICTS=0

for i in "${!PORTS_TO_CHECK[@]}"; do
    port=${PORTS_TO_CHECK[$i]}
    name=${PORT_NAMES[$i]}
    if ss -tlnp 2>/dev/null | grep -q ":${port} " || ss -ulnp 2>/dev/null | grep -q ":${port} "; then
        warn "$name port $port is already in use"
        CONFLICTS=$((CONFLICTS + 1))
    fi
done

if [ "$CONFLICTS" -eq 0 ]; then
    ok "All ports available"
else
    echo -e "    ${C_GRAY}Edit port numbers in .env to resolve conflicts.${C_RESET}"
fi

# ── 6. Generate .env ─────────────────────────────────────────────────────────
step "Environment file"

if [ -f ".env" ]; then
    warn ".env already exists — keeping it. Delete .env and re-run to regenerate."
else
    cp .env.example .env

    IMMICH_DB_PW=$(gen_password 16)
    ROMM_DB_ROOT_PW=$(gen_password 16)
    ROMM_DB_PW=$(gen_password 16)
    ROMM_AUTH=$(gen_hex 32)
    CODE_SERVER_PW=$(gen_password 16)
    CODE_SERVER_SUDO_PW=$(gen_password 16)

    sed -i "s|IMMICH_DB_PASSWORD=changeme_immich_db|IMMICH_DB_PASSWORD=${IMMICH_DB_PW}|" .env
    sed -i "s|ROMM_DB_ROOT_PASSWORD=changeme_romm_root|ROMM_DB_ROOT_PASSWORD=${ROMM_DB_ROOT_PW}|" .env
    sed -i "s|ROMM_DB_PASSWORD=changeme_romm_db|ROMM_DB_PASSWORD=${ROMM_DB_PW}|" .env
    sed -i "s|ROMM_AUTH_SECRET=changeme_romm_auth_secret|ROMM_AUTH_SECRET=${ROMM_AUTH}|" .env
    sed -i "s|CODE_SERVER_PASSWORD=changeme_code_server|CODE_SERVER_PASSWORD=${CODE_SERVER_PW}|" .env
    sed -i "s|CODE_SERVER_SUDO_PASSWORD=changeme_code_sudo|CODE_SERVER_SUDO_PASSWORD=${CODE_SERVER_SUDO_PW}|" .env

    # Detect LAN IP
    LAN_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "")
    if [ -n "$LAN_IP" ] && [ "$LAN_IP" != "127.0.0.1" ]; then
        sed -i "s|JELLYFIN_URL=http://localhost:8096|JELLYFIN_URL=http://${LAN_IP}:8096|" .env
        ok "Detected LAN IP: $LAN_IP (set in JELLYFIN_URL)"
    else
        warn "Could not detect LAN IP — edit JELLYFIN_URL in .env manually"
    fi

    ok "Generated .env with secure random passwords"
fi

# ── 7. Create host-mount directories ─────────────────────────────────────────
step "Creating data directories"

for d in media photos sync roms romm-library projects; do
    if [ ! -d "$d" ]; then
        mkdir -p "$d"
        ok "Created $d/"
    else
        ok "$d/ already exists"
    fi
done

# ── 8. Optional volume reset ─────────────────────────────────────────────────
if $RESET_VOLUMES; then
    step "Resetting volumes"
    warn "This will destroy ALL container data (databases, configs, uploads)."
    read -rp "  Type 'yes' to confirm: " confirm
    if [ "$confirm" = "yes" ]; then
        docker compose down -v 2>&1 || true
        ok "Volumes removed"
    else
        warn "Volume reset cancelled"
    fi
fi

if $SKIP_START; then
    step "Setup complete (--skip-start)"
    echo ""
    echo -e "  ${C_GRAY}To start the stack:${C_RESET}"
    echo "    docker compose up -d"
    echo "    docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d  # with GPU"
    exit 0
fi

# ── 9. Pull and start containers ─────────────────────────────────────────────
step "Starting containers"

if $GPU_ENABLED && $GPU_AVAILABLE; then
    echo -e "  ${C_GRAY}Starting with GPU acceleration (Jellyfin NVENC)${C_RESET}"
    docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d 2>&1 | sed 's/^/  /'
elif $GPU_ENABLED; then
    echo -e "  ${C_YELLOW}GPU requested but not confirmed available — attempting GPU compose anyway${C_RESET}"
    docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d 2>&1 | sed 's/^/  /'
else
    echo -e "  ${C_GRAY}Starting without GPU (CPU-only mode)${C_RESET}"
    docker compose up -d 2>&1 | sed 's/^/  /'
fi

# ── 10. Wait for healthchecks ────────────────────────────────────────────────
step "Waiting for services to become healthy"

SERVICES=(
    homarr portainer jellyfin
    immich-db immich-redis immich-server
    syncthing
    wireguard
    code-server it-tools stirling-pdf uptime-kuma
    emulatorjs
    romm-db romm
)
MAX_WAIT=180
START_TIME=$(date +%s)
TOTAL=${#SERVICES[@]}

while true; do
    NOW=$(date +%s)
    ELAPSED=$(( NOW - START_TIME ))

    if [ "$ELAPSED" -gt "$MAX_WAIT" ]; then
        err "Timed out after ${MAX_WAIT}s. Some services may still be starting."
        echo ""
        docker compose ps 2>&1 | sed 's/^/  /'
        echo ""
        echo -e "  ${C_YELLOW}Check logs: docker compose logs -f <service>${C_RESET}"
        exit 1
    fi

    HEALTHY=0
    for svc in "${SERVICES[@]}"; do
        health=$(docker inspect --format '{{.State.Health.Status}}' "$svc" 2>/dev/null || echo "unknown")
        if [ "$health" = "healthy" ]; then
            HEALTHY=$(( HEALTHY + 1 ))
        fi
    done

    if [ "$HEALTHY" -eq "$TOTAL" ]; then
        ok "All $TOTAL services healthy"
        break
    fi

    PCT=$(( ELAPSED * 100 / MAX_WAIT ))
    [ "$PCT" -gt 100 ] && PCT=100
    echo -e "  ${C_GRAY}[${PCT}%] ${HEALTHY}/${TOTAL} healthy (${ELAPSED}s elapsed)...${C_RESET}"
    sleep 10
done

# ── 11. Print summary ────────────────────────────────────────────────────────
step "Lapstack is running!"

# Try to read the IP from .env
HOST_IP="localhost"
if grep -q 'JELLYFIN_URL=http://' .env 2>/dev/null; then
    DETECTED=$(grep 'JELLYFIN_URL' .env | sed 's|.*://\([^:]*\):.*|\1|')
    [ -n "$DETECTED" ] && [ "$DETECTED" != "localhost" ] && HOST_IP="$DETECTED"
fi

get_port() {
    local key=$1 default=$2
    local val
    val=$(grep "^${key}=" .env 2>/dev/null | cut -d= -f2 | tr -d ' ')
    echo "${val:-$default}"
}

echo ""
echo -e "  ${C_GREEN}Service URLs:${C_RESET}"
echo -e "  ${C_GRAY}─────────────────────────────────────────────${C_RESET}"
echo -e "  ${C_GREEN}Homarr (Dashboard)    http://${HOST_IP}:$(get_port HOMARR_PORT 7575)${C_RESET}"
echo -e "  ${C_GREEN}Portainer (Docker)    http://${HOST_IP}:$(get_port PORTAINER_PORT 9000)${C_RESET}"
echo -e "  ${C_GREEN}Jellyfin (Media)      http://${HOST_IP}:$(get_port JELLYFIN_PORT 8096)${C_RESET}"
echo -e "  ${C_GREEN}Immich (Photos)       http://${HOST_IP}:$(get_port IMMICH_PORT 2283)${C_RESET}"
echo -e "  ${C_GREEN}Syncthing             http://${HOST_IP}:$(get_port SYNCTHING_GUI_PORT 8384)${C_RESET}"
echo -e "  ${C_GREEN}WireGuard Admin       http://${HOST_IP}:$(get_port WG_UI_PORT 51821)${C_RESET}"
echo -e "  ${C_GREEN}Code-server (VS Code) http://${HOST_IP}:$(get_port CODE_SERVER_PORT 8443)${C_RESET}"
echo -e "  ${C_GREEN}IT Tools              http://${HOST_IP}:$(get_port IT_TOOLS_PORT 8083)${C_RESET}"
echo -e "  ${C_GREEN}Stirling PDF          http://${HOST_IP}:$(get_port STIRLING_PDF_PORT 8084)${C_RESET}"
echo -e "  ${C_GREEN}Uptime Kuma           http://${HOST_IP}:$(get_port UPTIME_KUMA_PORT 3002)${C_RESET}"
echo -e "  ${C_GREEN}EmulatorJS (Manage)   http://${HOST_IP}:$(get_port EMULATORJS_MANAGE_PORT 3001)${C_RESET}"
echo -e "  ${C_GREEN}EmulatorJS (Play)     http://${HOST_IP}:$(get_port EMULATORJS_PLAY_PORT 8085)${C_RESET}"
echo -e "  ${C_GREEN}RomM (ROM Library)    http://${HOST_IP}:$(get_port ROMM_PORT 8082)${C_RESET}"
echo ""
echo -e "  ${C_RESET}Next steps:${C_RESET}"
echo -e "  ${C_GRAY}1. Open Homarr and add service tiles${C_RESET}"
echo -e "  ${C_GRAY}2. Run Jellyfin setup wizard and enable NVENC transcoding${C_RESET}"
echo -e "  ${C_GRAY}3. Create Immich admin account and install mobile app${C_RESET}"
echo -e "  ${C_GRAY}4. Connect Syncthing to your desktop${C_RESET}"
echo -e "  ${C_GRAY}5. Add your desktop Docker endpoint in Portainer${C_RESET}"
echo -e "  ${C_GRAY}6. Open code-server and install your extensions${C_RESET}"
echo -e "  ${C_GRAY}7. Configure WireGuard (set WG_HOST, forward port 51820/udp)${C_RESET}"
echo -e "  ${C_GRAY}8. Add monitors in Uptime Kuma for all services${C_RESET}"
echo -e "  ${C_GRAY}9. Drop ROMs into ./roms/ and scan in EmulatorJS${C_RESET}"
echo ""
