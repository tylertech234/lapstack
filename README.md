# lapstack

A self-hosted media, gaming, productivity, and coding stack for a **GTX 1650 Mobile
laptop** (i5-10300H, 32 GB RAM), launched from a single `docker-compose.yml`.
Designed as the always-on lightweight companion to a beefier 4070 desktop stack.

---

## Overview

| Service | Port | Purpose |
|---|---|---|
| **Homarr** | `:7575` | Dashboard — links to every service |
| **Portainer** | `:9000` | Docker management for laptop + desktop |
| **Jellyfin** | `:8096` | Media server with NVENC hardware transcoding |
| **Immich** | `:2283` | Lightweight photo library (no ML — face detection on desktop) |
| **Syncthing** | `:8384` | Peer-to-peer file sync with desktop |
| **WireGuard** | `:51820` / `:51821` | VPN for remote access from anywhere |
| **Code-server** | `:8443` | VS Code in the browser |
| **IT Tools** | `:8083` | Developer utilities (JWT, hash, base64, UUID, regex…) |
| **Stirling PDF** | `:8084` | PDF toolkit (merge, split, OCR, convert, compress) |
| **Uptime Kuma** | `:3002` | Service monitoring for both machines |
| **EmulatorJS** | `:3001` / `:8085` | Retro gaming in the browser (NES, SNES, GBA, N64, PS1…) |
| **RomM** | `:8082` | ROM library manager with IGDB metadata + cover art |

### Supporting Services

| Service | Role |
|---|---|
| **PostgreSQL + pgvecto.rs** | Database for Immich (vector search) |
| **MariaDB 11.4** | Database for RomM (ROM metadata) |
| **Redis 7** | Cache layer for Immich |

### Runs on the Desktop (not in this stack)

| Service | Why |
|---|---|
| **n8n** | Workflow automation — single instance on the desktop, access via LAN/WireGuard |
| **Immich ML** | Face/object detection on the 4070's CUDA cores |
| **Ollama / LLMs** | Large model inference with 12 GB VRAM |
| **Stable Diffusion** | Image generation (ComfyUI / Forge) |

All laptop services share a single internal Docker network (`lapstack`). Each
exposed service binds to a configurable host port defined in `.env`.

---

## Architecture

```
┌──────────────── Laptop (GTX 1650 / i5-10300H / 32 GB) ────────────────┐
│                                                                         │
│  ┌─────────┐  ┌───────────┐  ┌──────────┐  ┌──────────┐  ┌─────────┐ │
│  │ Homarr  │  │ Portainer │  │ Jellyfin │  │  Immich  │  │Syncthing│ │
│  │ :7575   │  │ :9000     │  │ :8096    │  │  :2283   │  │ :8384   │ │
│  └─────────┘  └───────────┘  └────┬─────┘  └──┬──┬───┘  └─────────┘ │
│                                    │           │  │                    │
│                              ┌─────┘     ┌─────┘  └─────┐             │
│                              │ GPU       │ pgvecto.rs   │ Redis       │
│                              │ (NVENC)   │ (Postgres)   │             │
│                              │           └──────────────┘             │
│                                                                         │
│  ┌───────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐             │
│  │code-server│  │ IT Tools │  │ Stirling │  │  Uptime  │             │
│  │ :8443     │  │ :8083    │  │   PDF    │  │   Kuma   │             │
│  └───────────┘  └──────────┘  │ :8084    │  │  :3002   │             │
│                                └──────────┘  └────┬─────┘             │
│  ┌──────────┐  ┌───────────┐  ┌──────┐           │ monitors both     │
│  │EmulatorJS│  │   RomM    │  │  WG  │◄── phone  │ machines          │
│  │:3001/:85 │  │  :8082    │  │:51820│           │                    │
│  └──────────┘  └─────┬─────┘  └──────┘           │                    │
│                      │ MariaDB                     │                    │
└──────────────────────┼─────────────────────────────┼────────────────────┘
                       │                             │
         ──── Syncthing + LAN / WireGuard ────       │
                       │                             │
┌─────────── Desktop (RTX 4070) ─────────────────────┘────────────────────┐
│                                                                          │
│  n8n (automation)  ·  Immich ML (face detection)  ·  Ollama (LLMs)      │
│  Stable Diffusion  ·  Portainer Agent  ·  Sunshine (game streaming)     │
│                                                                          │
└──────────────────────────────────────────────────────────────────────────┘
```

---

## Prerequisites

### Windows (Docker Desktop + WSL 2)

1. **Enable virtualisation in BIOS** — VT-x / AMD-V must be active.
2. **Enable Windows features** (elevated PowerShell):

   ```powershell
   dism.exe /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
   dism.exe /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
   ```

3. **Install WSL 2**:

   ```powershell
   wsl --install --no-distribution
   ```

4. **Install [Docker Desktop](https://www.docker.com/products/docker-desktop/)** ≥ 4.25
   with the WSL 2 backend enabled.

5. *(Optional)* For GPU passthrough: install the latest
   [NVIDIA drivers](https://www.nvidia.com/Download/index.aspx) — Docker Desktop
   on Windows handles the NVIDIA Container Toolkit via WSL 2 automatically.

### Linux (Docker Engine + Compose V2)

- Docker Engine ≥ 24 with the Compose V2 plugin (`docker compose`).
- *(Optional)* [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
  for GPU passthrough.

### Hardware

| Component | Minimum | Recommended (this laptop) |
|---|---|---|
| CPU | 4 cores | i5-10300H (4C/8T) |
| RAM | 16 GB | 32 GB |
| Disk | 50 GB free | 200 GB+ (media + photos + ROMs) |
| GPU | — | GTX 1650 Mobile 4 GB (NVENC transcoding) |

---

## Quick Start

### Automated (recommended)

**Windows:**
```powershell
git clone <repo-url> lapstack
cd lapstack
.\scripts\bootstrap.ps1
```

**Linux:**
```bash
git clone <repo-url> lapstack
cd lapstack
./scripts/bootstrap.sh
```

Both scripts will:
- Check that Docker is installed and running
- Check for NVIDIA GPU / drivers (optional)
- Generate `.env` from `.env.example` with secure random passwords
- Create host-mount directories
- Pull and start all containers
- Wait for all healthchecks to pass
- Print the service URLs

### Manual

```bash
cp .env.example .env
# Edit .env — fill in passwords, paths, and WireGuard host
docker compose up -d

# With GPU acceleration (Jellyfin NVENC):
docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d
```

---

## Post-Launch Setup

### 1. Homarr Dashboard

Open `http://localhost:7575` and add service tiles. Homarr auto-discovers
containers via the Docker socket mount.

### 2. Portainer (Docker Management)

Open `http://localhost:9000` and create your admin account. To manage the
desktop from here too, install the Portainer Agent on the desktop:

```bash
docker run -d -p 9001:9001 --name portainer_agent --restart=always \
  -v /var/run/docker.sock:/var/run/docker.sock \
  portainer/agent:latest
```

Then in Portainer → Environments → Add → Agent → enter `<desktop-ip>:9001`.

### 3. Jellyfin

Open `http://localhost:8096` and run the setup wizard. Point library paths at
`/media/movies`, `/media/shows`, `/media/music`, etc. Enable NVENC hardware
transcoding under Dashboard → Playback → Transcoding.

### 4. Immich (Lightweight Photo Library)

Open `http://localhost:2283` and create your admin account. This instance runs
**without the ML worker** — face detection and object tagging happen on the
desktop's 4070. Use this for:
- Mobile phone photo uploads when away from home (via WireGuard)
- Browsing a curated subset of photos synced from the desktop via Syncthing

Point `IMMICH_EXTERNAL_PATH` at the Syncthing-synced `./photos` folder to
auto-import select albums.

### 5. Syncthing

Open `http://localhost:8384`. On the desktop, install Syncthing and add the
laptop as a remote device (exchange device IDs). Share folders between them:
- Photos (desktop → laptop, for Immich external library)
- Code projects (bidirectional, for code-server)
- ROMs (desktop → laptop)

### 6. n8n (Desktop Instance)

n8n runs on the desktop — **not in this stack**. Access it from the laptop via:
- LAN: `http://<desktop-ip>:5678`
- WireGuard: same URL, works from anywhere

Add the laptop's Immich, Jellyfin, and other services as webhook targets in
your desktop n8n workflows.

### 7. WireGuard VPN

Open `http://localhost:51821` to access the wg-easy admin UI.
Create client configs for your phone/tablet. Requires:
- `WG_HOST` set to your public IP or a DDNS hostname
- Port `51820/udp` forwarded on your router
- Password hash generated (see `.env.example` for instructions)

### 8. Code-server (VS Code in Browser)

Open `http://localhost:8443`. Password is in `.env` (`CODE_SERVER_PASSWORD`).
Mount your code projects by editing `CODE_SERVER_PROJECTS_PATH` in `.env`.
Install extensions, terminals, and language servers just like regular VS Code.

### 9. IT Tools

Open `http://localhost:8083`. No setup needed — 80+ developer utilities ready
to use: JWT decoder, hash generators, UUID, cron expression parser, regex
tester, base64, color converter, YAML/JSON converter, and more.

### 10. Stirling PDF

Open `http://localhost:8084`. No setup needed — merge, split, compress, OCR,
convert, watermark, sign, and manipulate PDFs entirely in the browser.

### 11. Uptime Kuma (Monitoring)

Open `http://localhost:3002` and create your admin account. Add monitors for:
- Every service in this stack (use the container ports via Docker network)
- Desktop services (n8n, Ollama, Immich ML, etc.) via LAN IPs
- External URLs you care about

Supports notifications via Discord, Telegram, email, ntfy, and more.

### 12. EmulatorJS (Retro Gaming)

1. Open `http://localhost:3001` — this is the **management UI**
2. Drop ROMs into `./roms/{system}/` (e.g. `./roms/gba/`, `./roms/snes/`)
3. In the management UI, scan for ROMs and configure controllers
4. Play at `http://localhost:8085` — works on any device with a browser

Supported systems include: NES, SNES, Game Boy, GBA, N64, Sega Genesis,
PlayStation, Atari, Neo Geo, and [many more](https://emulatorjs.org/).

### 13. RomM (ROM Library)

1. Open `http://localhost:8082` and create your admin account
2. Organize ROMs in `./romm-library/{platform}/` (e.g. `gba/`, `snes/`)
3. *(Optional)* Add IGDB API credentials in `.env` for cover art and metadata
4. Trigger a library scan from the web UI

---

## GPU Passthrough

The GTX 1650 Mobile has 4 GB VRAM. The GPU override enables:

- **Jellyfin NVENC** — hardware transcoding uses ~200–500 MB VRAM

```bash
docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d
```

Immich ML runs on the desktop's 4070, so the laptop GPU is free for Jellyfin.

---

## Directory Structure

```
lapstack/
├── docker-compose.yml          # Main stack definition (14 services)
├── docker-compose.gpu.yml      # NVIDIA GPU override (Jellyfin NVENC)
├── .env.example                # Documented config template
├── .env                        # Live config (git-ignored)
├── .gitignore
├── .gitattributes              # Line ending rules (LF for .sh, CRLF for .ps1)
├── scripts/
│   ├── bootstrap.ps1           # Windows quickstart
│   └── bootstrap.sh            # Linux quickstart
├── media/                      # Jellyfin media library (git-ignored)
├── photos/                     # Immich external import (git-ignored)
├── sync/                       # Syncthing shared folder (git-ignored)
├── projects/                   # Code-server workspace (git-ignored)
├── roms/                       # EmulatorJS ROMs by system (git-ignored)
│   ├── gba/
│   ├── snes/
│   ├── n64/
│   └── ...
└── romm-library/               # RomM library by platform (git-ignored)
    ├── gba/
    ├── snes/
    └── ...
```

---

## Useful Commands

```bash
# Start the stack
docker compose up -d

# Start with GPU acceleration
docker compose -f docker-compose.yml -f docker-compose.gpu.yml up -d

# Stop everything
docker compose down

# View logs for a specific service
docker compose logs -f jellyfin

# Restart a single service
docker compose restart immich-server

# Check service health
docker compose ps

# Update all images
docker compose pull && docker compose up -d

# Nuclear reset (removes all data volumes)
docker compose down -v
```

---

## Companion Desktop Stack

This laptop stack handles always-on lightweight services. The desktop (RTX 4070)
handles:

| Service | Why desktop |
|---|---|
| **n8n** | Single automation hub — connect to Gmail, Calendar, webhooks |
| **Immich ML** | Face/object detection with CUDA on 12 GB VRAM |
| **Ollama** | Large LLMs (13B+) |
| **Stable Diffusion** | Image generation (ComfyUI / Forge) |
| **Sunshine** | Game streaming to laptop/phone via Moonlight |

Use **Syncthing** to keep files in sync, **Portainer** to manage both Docker
hosts from one UI, **Uptime Kuma** to monitor everything, and **WireGuard** to
access it all from anywhere.
