# Agent Sandbox (Containerized Multi-Agent Workstation)

A non-root containerized AI Coding Agent workstation built on **Debian 13 (`trixie-slim`)**. It ships with `zsh` + `oh-my-zsh` (`random` theme), on-demand language runtime management via `mise`, and the standalone Rust headless CDP browser [`lexmount/moli`](https://github.com/lexmount/moli). Coding Agents are opt-in at build time, while **Multica Edge Runtime** and **Orca Remote Server** extend the base image through dedicated child images.

## Architecture Overview

The project follows a decoupled **4-image architecture ("Unified Agent Base + Dedicated Orchestrator Sub-images + Standalone Browser")**:

| Compose Service | Dockerfile | Inherits From | Description | Activation |
| :--- | :--- | :--- | :--- | :--- |
| `agent` | `Dockerfile.agent` | `debian:trixie-slim` | Interactive `zsh` workstation with `mise` and opt-in Coding Agents | Default |
| `multica-edge` | `Dockerfile.multica` | `agent` | Runs the Multica edge daemon in the foreground as PID 1 | `--profile multica` |
| `orca-server` | `Dockerfile.orca` | `agent` | Runs `orca-ide serve` in headless remote server mode | `--profile orca` |
| `moli` | `Dockerfile.moli` | `debian:trixie-slim` | Private Rust CDP / WebDriver browser (read-only rootfs, internal fixed IP `http://172.28.0.10:9222`) | Starts automatically |

### Base Image Build Switches (`Dockerfile.agent`)

| Build Switch (`ARG` / `.env`) | Tool | CLI Command | Persistent State Dir |
| :--- | :--- | :--- | :--- |
| `INSTALL_ANTIGRAVITY` | Antigravity CLI | `agy` | `./data/state/gemini` |
| `INSTALL_CLAUDE` | Claude Code CLI | `claude` | `./data/state/claude` |
| `INSTALL_CODEX` | OpenAI Codex CLI | `codex` | `./data/state/codex` |
| `INSTALL_GOOSE` | Goose CLI (`aaif-goose/goose`) | `goose` | `./data/state/goose` |
| `INSTALL_PI` | Pi (`earendil-works/pi`, isolated Node 24) | `pi` | `./data/state/pi` |
| `INSTALL_BUILD_TOOLS` | Optional C/C++ toolchain (`build-essential`) | — | — |

> **Additional persistent directories:** Shared global agent skills (`npx skills -g`) persist in `./data/state/agents`; `multica-edge` uses `./data/state/multica` and `./data/state/multica-workspaces`; `orca-server` uses `./data/state/orca`.

---

## Quick Start

### 1. Initialize Persistent Directories and Environment Variables

```bash
cp .env.example .env

# Pre-create host directories and match ownership to PUID:PGID (default 1000:1000)
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,multica,multica-workspaces,orca}
sudo chown -R 1000:1000 data
```

Edit `.env`:
- Set `CUSTOM_HOSTNAME` to customize the container OS hostname.
- Set `PUID` / `PGID` to match your host user (`id -u` / `id -g`) when building locally; keep `1000:1000` if pulling prebuilt GHCR images.
- Adjust `AGENT_CPUS` / `AGENT_MEMORY` / `MOLI_CPUS` / `MOLI_MEMORY` if needed for your host capacity.
- **Local builds:** Leave `AGENT_IMAGE`, `MULTICA_IMAGE`, `ORCA_IMAGE`, and `MOLI_IMAGE` commented out (defaults to `*:local`), and toggle the `INSTALL_*` flags as needed.
- **Prebuilt GHCR images:** Uncomment the 4 `*_IMAGE` variables and point them to your `ghcr.io/<owner>/<repo>/...` tags.

### 2. Start the Default Workstation

**Option A: Local on-demand build**
```bash
docker compose up -d --build
```

**Option B: Pull prebuilt GHCR images**
```bash
# Run `docker login ghcr.io` first if your GHCR packages are still private
docker compose pull
docker compose up -d --no-build
```

### 3. Enter the Interactive `zsh` Shell and Verify

```bash
docker compose exec agent zsh
```

```bash
hostname                                       # Verify custom hostname
echo $SHELL                                    # Should output /usr/bin/zsh
curl -sf [http://172.28.0.10:9222/json/version](http://172.28.0.10:9222/json/version) | jq .  # Verify internal moli CDP endpoint
```

---

## Daily Usage Guide

### 1. On-Demand Language Runtimes with `mise`

The base image includes `mise` without globally preinstalling Node.js or Python, and `/workspace` is pre-trusted:

```bash
# Automatically install runtimes declared in .mise.toml / .nvmrc / .python-version
cd /workspace/my-project && mise install

# Pin and install specific versions for the current project
mise use node@22 python@3.12

# Install a global default tool inside the container
mise use -g uv@latest
```

All installed toolchains and caches persist in `./data/mise` and `./data/mise-cache`.

If you install shared global skills via `npx skills add -g`, they persist in `./data/state/agents` (`/home/agent/.agents`). To let Antigravity CLI (`agy`) automatically pick up those skills, link them once inside the container:

```bash
mkdir -p ~/.gemini/config && ln -sfn ~/.agents/skills ~/.gemini/config/skills
```

### 2. First-Time Coding Agent Authentication

Log in once per CLI; credentials persist in `./data/state/*` across container recreations and image upgrades:

```bash
agy                        # Antigravity CLI (paste OAuth code in headless environments)
claude                     # Claude Code CLI
codex login --device-auth  # OpenAI Codex CLI (headless device flow)
goose configure            # Goose CLI model provider setup
pi                         # Pi Coding Agent (run /login inside the session)
```

### 3. Running Multica Edge Runtime (Sub-image)

1. Configure `MULTICA_SERVER_URL` and `MULTICA_WORKSPACE_SLUG` in `.env`.
2. Build or pull and start the service:
   ```bash
   # Local build (Compose automatically builds the agent base first via additional_contexts)
   docker compose --profile multica up -d --build

   # Or start only multica-edge without keeping an idle agent container running:
   docker compose --profile multica build agent multica-edge
   docker compose --profile multica up -d multica-edge
   ```
3. Authenticate (Personal Access Token recommended for headless containers):
   ```bash
   docker compose exec multica-edge multica --profile container login --token
   docker compose exec multica-edge multica --profile container workspace switch <workspace-slug>
   docker compose restart multica-edge
   docker compose logs -f multica-edge
   ```

> **Note:** `./data/state/multica` stores `daemon.id` and access tokens. Do not wipe it unless you intend to register a brand-new runtime node.

### 4. Running Orca Remote Server (Sub-image)

1. Configure bind and pairing settings in `.env` (bind to a **Tailscale IP** or `127.0.0.1` over an SSH tunnel—never expose directly to the public internet):
   ```dotenv
   ORCA_HOST_BIND=100.x.y.z
   ORCA_PORT=6768
   ORCA_PAIRING_ADDRESS=100.x.y.z
   ORCA_MOBILE_PAIRING=false
   ```
2. Start the server and retrieve the pairing URL from logs:
   ```bash
   docker compose --profile orca up -d --build
   docker compose logs -f orca-server
   ```
3. Paste the pairing link into Orca Desktop (`Settings -> Remote Orca Servers -> Add server`).

### 5. Using `moli` Headless Browser

* **Internal Dev Access:** All containers in the stack reach `moli` via `$CDP_URL` (`http://172.28.0.10:9222`) for CDP, WebDriver Classic, and WebDriver BiDi. A fixed internal IP is used so `moli v1.1.28+` passes `Host` header validation and advertises a reachable `webSocketDebuggerUrl` across containers.
* **Full Layout / Screenshots:** To enable real layout rendering and asset fetching, update the `moli` command in `docker-compose.yml`:
  ```yaml
  command: ["serve", "--host", "172.28.0.10", "--port", "9222", "--layout", "--resource"]
  ```
* **Public / External CDP Access (Isolated DMZ Pattern):** Do **not** expose the internal `moli` container directly to a reverse proxy network. Instead, deploy a separate `moli-public` Compose stack reusing the same `moli` image, attached exclusively to your `caddy-docker-proxy` network, with `--block-private-networks`, connection caps, `Origin`-header blocking, and Bearer Token authentication enforced at Caddy.

---

## GitHub Actions Automated & Manual Builds

The workflow at `.github/workflows/build-images.yml` builds multi-architecture (`linux/amd64`, `linux/arm64`) images and publishes them to GHCR with OCI repository-link labels.

### 1. Scheduled Refreshes
Every two days at `02:00 UTC`, a `no-cache` build publishes fresh rolling tags alongside dated tags (`YYYYMMDD-<run>`):
- `ghcr.io/<owner>/<repo>/agent:core` (Antigravity + Claude + Codex)
- `ghcr.io/<owner>/<repo>/agent:full` & `ghcr.io/<owner>/<repo>/agent:latest` (all 5 Coding Agents)
- `ghcr.io/<owner>/<repo>/multica:latest` (inherits from `agent:full`)
- `ghcr.io/<owner>/<repo>/orca:latest` (inherits from `agent:full`)
- `ghcr.io/<owner>/<repo>/moli:latest` (latest Rust headless browser)

### 2. Manual On-Demand Builds
Navigate to **Actions -> Build & Publish Agent Images -> Run workflow**:
- **`mode: presets`**: Refreshes the preset matrix; optionally toggle `build_moli`, `build_multica`, and `build_orca`.
- **`mode: custom`**: Pick any combination of Coding Agents and specify `custom_tag`; enabled `multica` / `orca` jobs automatically inherit `agent:<custom_tag>` and publish matching `<custom_tag>` and `<custom_tag>-YYYYMMDD-<run>` tags.

> **First-Run Visibility Note:** Newly pushed GHCR packages default to **Private**. Internal CI Stage 2 pulls work automatically via OCI `source` labels; if you want unauthenticated local `docker compose pull`, change package visibility to **Public** under **Packages -> Package settings**.

---

## Security Recommendations

- **Zero-Privilege Runtime:** All 4 containers run non-root from PID 1 with `no-new-privileges:true` and `cap_drop: [ALL]`.
- **Keep Internal Ports Private:** Never publish the internal `moli` port (`9222`) to the host; expose `orca-server` only over Tailscale, WireGuard, a trusted LAN, or an SSH tunnel.
- **Minimal Host Mounts:** Mount only the dedicated `./data/workspace` folder—never bind-mount your host `$HOME` or `~/.ssh`.
- **Commit Early and Often:** Coding Agents have read/write access to `/workspace` and shell execution privileges; keep active work tracked in Git.