# Agent Sandbox (Containerized Multi-Agent Workstation)

English | [简体中文](./README.zh-CN.md)

A non-root containerized AI Coding Agent workstation built on **Debian 13 (`trixie-slim`)**. It ships with `zsh` + `oh-my-zsh` (`random` theme), on-demand language runtime management via `mise`, the standalone Rust headless CDP browser [`lexmount/moli`](https://github.com/lexmount/moli), and the standalone Elixir/OTP E2EE WebSocket relay [`getpaseo/paseo-relay`](https://github.com/getpaseo/paseo-relay). Coding Agents are opt-in at build time, while **Multica Edge Runtime**, **Orca Remote Server**, and **Paseo Server** extend the base image through dedicated child images.

## Architecture Overview

The project follows a decoupled **6-image architecture ("Unified Agent Base + Dedicated Orchestrator Sub-images + Standalone Browser & Relay")**:

| Compose Service | Dockerfile | Inherits From | Description | Activation |
| :--- | :--- | :--- | :--- | :--- |
| `agent` | `Dockerfile.agent` | `debian:trixie-slim` | Interactive `zsh` workstation with `mise` and opt-in Coding Agents | Default |
| `multica-edge` | `Dockerfile.multica` | `agent` | Runs the Multica edge daemon in the foreground as PID 1 | `--profile multica` |
| `orca-server` | `Dockerfile.orca` | `agent` | Runs `orca-ide serve` in headless remote server mode | `--profile orca` |
| `paseo-server` | `Dockerfile.paseo` | `agent` | Runs the Paseo daemon & bundled Web UI (`0.0.0.0:6767`) with an isolated Node 22 runtime | `--profile paseo` |
| `moli` | `Dockerfile.moli` | `gcr.io/distroless/cc-debian13:nonroot` | Private Rust CDP / WebDriver browser on Google Distroless (UID `65532`, no shell / package manager, read-only rootfs, internal fixed IP `http://172.28.0.10:9222`) | Starts automatically |
| `paseo-relay` | `Dockerfile.paseo-relay` | `debian:trixie-slim` | Standalone Elixir/OTP E2EE WebSocket relay (UID `10001`, non-distributed, read-only rootfs, isolated `paseo_relay_net`) | `--profile paseo-relay` |

### Base Image Build Switches (`Dockerfile.agent`)

| Build Switch (`ARG` / `.env`) | Tool | CLI Command | Persistent State Dir |
| :--- | :--- | :--- | :--- |
| `INSTALL_ANTIGRAVITY` | Antigravity CLI | `agy` | `./data/state/gemini` |
| `INSTALL_CLAUDE` | Claude Code CLI | `claude` | `./data/state/claude` |
| `INSTALL_CODEX` | OpenAI Codex CLI | `codex` | `./data/state/codex` |
| `INSTALL_GOOSE` | Goose CLI (`aaif-goose/goose`) | `goose` | `./data/state/goose` |
| `INSTALL_PI` | Pi (`earendil-works/pi`, isolated Node 24) | `pi` | `./data/state/pi` |
| `INSTALL_BUILD_TOOLS` | Optional C/C++ toolchain (`build-essential`) | — | — |

> **Additional persistent directories:** Shared global agent skills (`npx skills -g`) persist in `./data/state/agents`; `multica-edge` uses `./data/state/multica` and `./data/state/multica-workspaces`; `orca-server` uses `./data/state/orca`; `paseo-server` uses `./data/state/paseo`.

---

## Quick Start

### 1. Initialize Persistent Directories and Environment Variables

```bash
cp .env.example .env

# Pre-create host directories and match ownership to PUID:PGID (default 1000:1000)
# (Rootful Docker only. On Rootless Docker, skip the chown and see "Running on Rootless Docker" below.)
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,multica,multica-workspaces,orca,paseo}
sudo chown -R 1000:1000 data
```

Edit `.env`:
- Set `CUSTOM_HOSTNAME` to customize the container OS hostname.
- Set `PUID` / `PGID` to match your host user (`id -u` / `id -g`) when building locally; keep `1000:1000` if pulling prebuilt GHCR images.
- Adjust `AGENT_CPUS` / `AGENT_MEMORY` / `MOLI_CPUS` / `MOLI_MEMORY` / `PASEO_RELAY_CPUS` / `PASEO_RELAY_MEMORY` if needed for your host capacity.
- **Local builds:** Leave `AGENT_IMAGE`, `MULTICA_IMAGE`, `ORCA_IMAGE`, `PASEO_IMAGE`, `MOLI_IMAGE`, and `PASEO_RELAY_IMAGE` commented out (defaults to `*:local`), and toggle the `INSTALL_*` flags as needed.
- **Prebuilt GHCR images:** Uncomment the 6 `*_IMAGE` variables and point them to your `ghcr.io/<owner>/<repo>/...` tags.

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
cat /etc/hostname                              # Verify custom hostname
echo $SHELL                                    # Should output /usr/bin/zsh
curl -sf http://172.28.0.10:9222/json/version | jq .  # Verify internal moli CDP endpoint
```

> **Startup ordering:** The Distroless `moli` image has no shell or `curl`, so it has no container healthcheck and dependent services use `depends_on: condition: service_started`. `moli` may need a few seconds after `up -d` before `/json/version` answers; probe that endpoint from your own monitoring if you need liveness checks.

---

## Running on Rootless Docker

On [Rootless Docker](https://docs.docker.com/engine/security/rootless/), container UID `1000` maps to a host *subordinate* UID (e.g. `100999`), so files written to `./data` are not owned by your host user and cannot be edited on the host without `sudo`. Container UID `0`, however, maps to **your own host user**. [`docker-compose.rootless.yml`](./docker-compose.rootless.yml) uses this: it runs `agent`, `multica-edge`, `orca-server`, and `paseo-server` as `user: "0:0"` (with `HOME=/home/agent`, `cap_drop: [ALL]` and `no-new-privileges` still in effect). The same images are used for rootful and rootless Docker.

### 1. Start the stack

```bash
cp .env.example .env
# No sudo chown: the directories must stay owned by your host user
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,multica,multica-workspaces,orca,paseo}

docker compose -f docker-compose.yml -f docker-compose.rootless.yml up -d --build
docker compose -f docker-compose.yml -f docker-compose.rootless.yml exec agent zsh

# Optional sub-images & local relay
docker compose -f docker-compose.yml -f docker-compose.rootless.yml --profile multica up -d
docker compose -f docker-compose.yml -f docker-compose.rootless.yml --profile orca up -d
docker compose -f docker-compose.yml -f docker-compose.rootless.yml --profile paseo up -d
docker compose -f docker-compose.yml -f docker-compose.rootless.yml --profile paseo-relay up -d
```

Verified in CI under a real Rootless Docker daemon: files created in the container are owned by the host user (and vice versa), the host can edit, `git status`/commit, and delete them without `sudo`, and `zsh`/`oh-my-zsh`, `mise`, all 5 Coding Agent CLIs, the Distroless `moli` and `paseo-relay` (no override needed), `orca-server`, `paseo-server` (including host-readable auto-generated `.generated-password`), and `multica-edge` (up to its login check; an authenticated daemon was not run in CI) work as namespaced UID `0`.

### 2. Migrate existing data (if you previously ran without the override)

Data written earlier by container UID `1000` is owned by a host subordinate UID and is **not writable** by the override's UID `0` (it has no `CAP_DAC_OVERRIDE`). The entrypoint detects this and prints a warning pointing to the migration script. Stop the stack and run it once:

```bash
docker compose -f docker-compose.yml -f docker-compose.rootless.yml down
./scripts/rootless-fix-data-ownership.sh        # optional argument: path to the data dir (default ./data)
```

The script runs a throwaway `busybox` container on the rootless daemon that executes `chown -hR 0:0 /data`, so every file ends up owned by your host user. It **refuses to run on rootful Docker** (where `chown 0:0` would hand files to the real root). Files owned by a UID outside the rootless mapping (e.g. `sudo chown -R 1000:1000 data` when your host UID is not `1000`) cannot be fixed this way; the script reports them and suggests `sudo chown -R $(id -u):$(id -g) data`.

### 3. Built-in safety checks

- **Rootful misuse guard:** If `docker-compose.rootless.yml` is used on a rootful daemon, `entrypoint.sh` sees that container UID `0` maps to host root (`/proc/self/uid_map`) and refuses to start `agent`, `multica-edge`, `orca-server`, and `paseo-server`. One-shot commands that override the entrypoint (`--entrypoint multica`, `--entrypoint orca-ide`, `--entrypoint paseo`) bypass this guard, so never combine them with the rootless override on a rootful daemon.
- **Missing override warning:** On Rootless Docker without the override, the container prints `[agent-sandbox] WARN: Running as UID 1000 inside a user namespace ...` with the correct command.
- **Ownership warning:** At startup, bind-mounted state directories that are not writable or contain files not owned by the current UID produce a warning with the matching fix (rootless: migration script; rootful: `sudo chown`).

### 4. Resource limits (`AGENT_CPUS` / `AGENT_MEMORY` / ...)

Rootless Docker can only enforce `deploy.resources.limits` when it runs as a **systemd user service** with cgroup v2 controllers delegated to your user. Without a user session, CI observed containers failing to start (`unable to start unit ... requires interactive authentication`). The setup used (and verified) in CI:

```bash
sudo mkdir -p /etc/systemd/system/user@.service.d
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' \
  | sudo tee /etc/systemd/system/user@.service.d/delegate.conf
sudo systemctl daemon-reload
sudo loginctl enable-linger "$(id -un)"
sudo systemctl restart "user@$(id -u).service"   # or log out and back in, so delegation takes effect
dockerd-rootless-setuptool.sh install            # CI adds --force because a stopped rootful daemon is still installed
```

With this setup CI reads `memory.max=4294967296` and `cpu.max=200000 100000` inside the `agent` container for `AGENT_MEMORY=4G` / `AGENT_CPUS=2.0`.

### 5. Claude Code as namespaced UID 0

- Claude Code refuses `--dangerously-skip-permissions` / `bypassPermissions` when running as UID `0` (`cannot be used with root/sudo privileges`), even though UID `0` here is your unprivileged host user. Interactive use with per-action permission prompts is unaffected.
- Setting `IS_SANDBOX=1` in `.env` (commented out by default in [`.env.example`](./.env.example)) lifts this restriction; CI verifies both behaviors in `agent`, `multica-edge`, and `paseo-server`. This is not an officially documented Claude Code switch and may stop working in future releases. When enabled, agents act on `/workspace` and `./data/state/*` without per-action confirmation; the entrypoint prints an `[agent-sandbox] NOTICE` when it is active.
- **`multica-edge` needs `IS_SANDBOX=1` on Rootless Docker** to run Claude Code tasks: the `multica` binary contains the `bypassPermissions` / `--dangerously-skip-permissions` flags and its own hint `Claude Code refuses bypassPermissions under root/sudo privileges ... or set IS_SANDBOX=1`. (This comes from inspecting the binary; a real task was not run in CI. To see the actual arguments, run `docker compose exec multica-edge ps -eo args | grep claude` while a task is running.)
- The override sets `DISABLE_AUTOUPDATER=1`: Claude Code lives under image paths owned by UID `1000` that UID `0` cannot write, so upgrade it by pulling/rebuilding the image.

> **Security trade-off:** In rootless mode the container's UID `0` *is* your host user. A container escape therefore yields your user's privileges, whereas a rootless container running as UID `1000` would only yield an unused subordinate UID. `cap_drop: [ALL]` and `no-new-privileges` remain in place.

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
2. Build or pull the image:
   ```bash
   # Local build (Compose automatically builds the agent base first via additional_contexts)
   docker compose --profile multica build agent multica-edge

   # Or pull prebuilt GHCR images
   docker compose --profile multica pull
   ```
3. **First-time authentication (required before starting the daemon):**

   > **Why first-time `up -d` fails:** `entrypoint-multica.sh` checks `multica --profile container auth status` before starting the foreground daemon. On a fresh `./data/state/multica` directory without credentials, the container prints login guidance, exits non-zero, and is restarted by `restart: unless-stopped`, so `docker compose exec multica-edge ...` cannot attach. Use one of the two methods below to authenticate first (use `--entrypoint multica` rather than `--entrypoint ""`, which some Compose versions treat as "unset" and fall back to the daemon entrypoint):

   **Option A: One-shot login via `docker compose run` (Recommended)**
   ```bash
   # 1. Authenticate with a Personal Access Token (overrides the daemon entrypoint with the multica binary)
   docker compose --profile multica run --rm --entrypoint multica multica-edge \
     --profile container login --token

   # 2. Select your target workspace
   docker compose --profile multica run --rm --entrypoint multica multica-edge \
     --profile container workspace switch <workspace-slug>

   # 3. Start the daemon in the background and check logs
   docker compose --profile multica up -d multica-edge
   docker compose logs -f multica-edge
   ```

   **Option B: Automated headless login via `/run/secrets/multica_pat`**

   `entrypoint-multica.sh` automatically logs in and switches to `MULTICA_WORKSPACE_SLUG` if a Personal Access Token file is mounted at `/run/secrets/multica_pat` (read-only). For example, add a `docker-compose.override.yml`:
   ```yaml
   services:
     multica-edge:
       volumes:
         - ./secrets/multica_pat:/run/secrets/multica_pat:ro
   ```
   Ensure `chmod 600 ./secrets/multica_pat` (readable by `PUID:PGID`; on Rootless Docker with the override, keep it owned by your host user), set `MULTICA_WORKSPACE_SLUG` in `.env`, then run `docker compose --profile multica up -d multica-edge`.

> **Note:** `./data/state/multica` stores `daemon.id` and access tokens. Do not wipe it unless you intend to register a brand-new runtime node.

> **Rootless Docker:** Multica runs Claude Code with `bypassPermissions`, which Claude Code refuses as UID `0`. Set `IS_SANDBOX=1` in `.env` when running `multica-edge` with `docker-compose.rootless.yml` (see [Claude Code as namespaced UID 0](#5-claude-code-as-namespaced-uid-0)).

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

### 5. Running Paseo Server & Paseo Relay

#### 5.1 Paseo Server (`--profile paseo`)

`paseo-server` inherits from `agent` and installs a pinned npm release of `@getpaseo/cli` (which bundles `@getpaseo/server`, prebuilt `node-pty`, and the self-hosted Web UI) into an isolated Node 22 runtime under `~/.local/share/paseo-runtime`, leaving your workspace `PATH` and `mise` shims untouched.

1. Start `paseo-server` (bound to `127.0.0.1:6767` by default; `PASEO_RELAY_ENABLED=false` by default so it does not silently connect to `relay.paseo.sh`):
   ```bash
   docker compose --profile paseo up -d --build
   ```
2. **Authentication (fail-closed by default):**
   - If you set `PASEO_PASSWORD` in `.env` or mount `/run/secrets/paseo_password`, that password is used.
   - If neither is provided, `entrypoint-paseo.sh` generates a 32-byte random base64url password on first boot, persists it to `./data/state/paseo/.generated-password` (mode `0600`), and logs only the file path (never the plaintext password).
   - Access the bundled Web UI at `http://127.0.0.1:6767` (or over an SSH tunnel / Tailscale IP) and verify with `curl -sf http://127.0.0.1:6767/api/health`.
   - One-shot CLI example: `docker compose --profile paseo run --rm --no-deps --entrypoint paseo paseo-server --version`.

> **Rootless Docker:** Paseo invokes Claude Code via `@anthropic-ai/claude-agent-sdk`, so if you run Claude agents in bypass-permissions mode under `docker-compose.rootless.yml`, set `IS_SANDBOX=1` in `.env`.

#### 5.2 Local / Intranet Paseo Relay (`--profile paseo-relay`)

For local/LAN testing, `docker-compose.yml` provides an optional `paseo-relay` service on its own isolated bridge network (`paseo_relay_net`, `172.31.0.0/24` — never attached to `agent_net`). It runs as non-root UID `10001` with `read_only: true`, `/tmp` `tmpfs`, `RELEASE_DISTRIBUTION=none` (no `epmd` port `4369`), and no `COOKIE` file in the image.

```bash
# Start local relay (bound to 127.0.0.1:4000)
docker compose --profile paseo-relay up -d --build
curl -sf http://127.0.0.1:4000/health   # {"status":"ok"}
curl -sf http://127.0.0.1:4000/ready    # {"status":"ready"}
```

To connect `paseo-server` to the local relay, set in `.env`:
```dotenv
PASEO_RELAY_ENABLED=true
PASEO_RELAY_ENDPOINT=paseo-relay:4000
PASEO_RELAY_USE_TLS=false
# Set PASEO_RELAY_PUBLIC_ENDPOINT to the address your mobile/desktop clients reach (embedded in pairing QR codes)
```

#### 5.3 Public Paseo Relay via `caddy-docker-proxy` (Isolated DMZ Pattern)

For public internet remote access, deploy [`examples/paseo-relay/`](./examples/paseo-relay/) as a standalone Compose stack attached **only** to `caddy_ext` (never `agent_net`, `moli_net`, or `paseo_relay_net`):
- Caddy's `0_handle` blocks `/metrics` (`HTTP 403`) so operational telemetry is not exposed.
- Caddy's `1_handle` proxies `/ws`, `/health`, and `/ready` over HTTPS/WSS while stripping client-supplied `x-paseo-rerouted` and `x-reroute-target` headers (`Origin` is allowed because browser Web clients require it and payloads are E2EE).
- `paseo-relay` does not authenticate callers; rely on container CPU/memory limits and `PASEO_RELAY_ACCEPTORS` / `PASEO_RELAY_CONNECTIONS_PER_ACCEPTOR` / `PASEO_RELAY_INGRESS_BUDGET_BYTES` to cap resource use.

### 6. Using `moli` Headless Browser

#### 5.1 Built-in Internal Dev Access (Default Stack)

All containers in the default stack reach `moli` via `$CDP_URL` (`http://172.28.0.10:9222`) for CDP, WebDriver Classic, and WebDriver BiDi. A fixed internal IP is used so `moli v1.1.28+` passes `Host` header validation and advertises a reachable `webSocketDebuggerUrl` across containers.

The `moli` image is built on `gcr.io/distroless/cc-debian13:nonroot`: it runs as UID `65532`, contains no `/bin/sh`, `curl`, or package manager, and keeps a read-only root filesystem with only `/tmp` as `tmpfs`. Use the binary directly for one-off commands, e.g. `docker compose exec moli moli fetch --dump markdown --wait done <url>`.

To enable full layout rendering and asset fetching (e.g. screenshots), update the `moli` command in `docker-compose.yml`:
```yaml
command: ["serve", "--host", "172.28.0.10", "--port", "9222", "--layout", "--resource"]
```

#### 5.2 Standalone `moli` Deployment & Dedicated Network (Cross-Project Container Access)

You can deploy `moli` as an independent Compose stack on its own dedicated bridge network (`moli_net`, fixed subnet `172.29.0.0/24`, fixed IP `172.29.0.10`) so containers from other Compose projects can share it without joining `agent_net`. Full runnable templates live in [`examples/moli-standalone/`](./examples/moli-standalone/).

**1. Standalone `moli` (`examples/moli-standalone/docker-compose.yml`):**
```yaml
services:
  moli:
    image: ${MOLI_IMAGE:-moli-browser:local}
    container_name: moli-standalone
    restart: unless-stopped
    init: true
    command: ["serve", "--host", "172.29.0.10", "--port", "9222"]
    networks:
      moli_net:
        ipv4_address: 172.29.0.10
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    read_only: true
    tmpfs:
      - /tmp:size=256m,noexec,nosuid
    shm_size: "512m"
    # Distroless image: no shell/curl, so no container healthcheck

networks:
  moli_net:
    name: moli_net
    driver: bridge
    ipam:
      config:
        - subnet: 172.29.0.0/24
```

**2. Connecting a container from another network (`examples/moli-standalone/client-example.compose.yml`):**
Attach the client service to both its own network (`app_net`) and the external `moli_net`, then connect via `http://172.29.0.10:9222`:
```yaml
services:
  my-app:
    image: curlimages/curl:8.12.1
    command: ["sh", "-c", "curl -sf http://172.29.0.10:9222/json/version"]
    environment:
      CDP_URL: "http://172.29.0.10:9222"
    networks:
      - app_net
      - moli_net

networks:
  app_net:
    driver: bridge
  moli_net:
    name: moli_net
    external: true
```

#### 5.3 Public / External CDP Exposure via `caddy-docker-proxy` with Authentication (Isolated DMZ Pattern)

Do **not** attach the internal `moli` container to a reverse-proxy network. Instead, deploy a separate `moli-public` Compose stack reusing the same `moli` image, attached **only** to your external `caddy_ext` network. Full runnable templates live in [`examples/moli-public/`](./examples/moli-public/).

Security controls enforced in [`examples/moli-public/docker-compose.yml`](./examples/moli-public/docker-compose.yml):
- **Strict network isolation:** Attached only to `caddy_ext` (never `agent_net` or `moli_net`).
- **SSRF & DoS protection:** Runs `moli serve` with `--block-private-networks`, `--http-max-total-connections`, and `--http-max-concurrent`. CI verifies via real CDP navigation that private-network blocking rejects RFC1918 addresses, loopback (`127.0.0.1`), and the link-local cloud metadata endpoint (`169.254.169.254`) with `net::ERR_FAILED`, while an otherwise identical control `moli` without the flag can reach them. The connection caps are configured but not load-tested.
- **CSWSH mitigation:** Caddy rejects any request carrying an `Origin` header with `HTTP 403`.
- **Token authentication:** Caddy requires either `Authorization: Bearer <token>` or `?token=<token>` (for CDP WebSocket clients that cannot set custom headers), returning `HTTP 401` otherwise.
- **`moli v1.1.28+` Host header compatibility:** Caddy rewrites `header_up Host 127.0.0.1:9222` dynamically without hardcoding WebSocket UUIDs.

> **Label ordering matters:** Caddy executes `handle` blocks before a top-level `respond`, so the `Origin` block must be the **first** `handle` (`0_handle`); otherwise authenticated requests are proxied before the `Origin` check runs. The snippet below is abbreviated from [`examples/moli-public/docker-compose.yml`](./examples/moli-public/docker-compose.yml), which is the authoritative, CI-tested version.

```yaml
services:
  moli-public:
    image: ${MOLI_IMAGE:-moli-browser:local}
    container_name: moli-public
    restart: unless-stopped
    init: true
    command:
      - serve
      - --host
      - 0.0.0.0
      - --port
      - "9222"
      - --block-private-networks
      - --http-max-total-connections
      - "${MOLI_MAX_TOTAL_CONN:-64}"
      - --http-max-concurrent
      - "${MOLI_MAX_CONCURRENT:-16}"
    networks:
      - caddy_ext
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    read_only: true
    tmpfs:
      - /tmp:size=256m,noexec,nosuid
    shm_size: "512m"
    # Distroless image: no shell/curl, so no container healthcheck
    labels:
      caddy: "${MOLI_PUBLIC_SITE:-moli.example.com}"
      caddy.@has_origin.header: "Origin *"
      caddy.@bearer_ok.header: 'Authorization "Bearer ${MOLI_PUBLIC_TOKEN:?MOLI_PUBLIC_TOKEN must be set}"'
      caddy.@query_ok.query: "token=${MOLI_PUBLIC_TOKEN:?MOLI_PUBLIC_TOKEN must be set}"
      caddy.0_handle: "@has_origin"
      caddy.0_handle.respond: '"Forbidden: Origin header is not allowed" 403'
      caddy.1_handle: "@bearer_ok"
      caddy.1_handle.reverse_proxy: "{{upstreams 9222}}"
      caddy.1_handle.reverse_proxy.header_up: "Host 127.0.0.1:9222"
      caddy.2_handle: "@query_ok"
      caddy.2_handle.reverse_proxy: "{{upstreams 9222}}"
      caddy.2_handle.reverse_proxy.header_up: "Host 127.0.0.1:9222"
      caddy.3_handle.respond: '"Unauthorized" 401'

networks:
  caddy_ext:
    name: ${CADDY_EXT_NETWORK:-caddy_ext}
    external: true
```

Quick verification after starting `examples/moli-public`:
```bash
# Bearer token authentication (expected: HTTP 200 JSON)
curl -sf -H "Authorization: Bearer <your-token>" https://moli.example.com/json/version | jq .

# Query token authentication (for WebSocket / CDP clients)
curl -sf "https://moli.example.com/json/version?token=<your-token>" | jq .

# Requests without token -> HTTP 401; requests with Origin header -> HTTP 403
```

**Connecting CDP clients:** `moli-public` binds to `0.0.0.0`, so the `webSocketDebuggerUrl` returned by `/json/version` is `ws://0.0.0.0:9222/devtools/browser/<uuid>` (observed in CI), which is not reachable from outside. Auto-discovery (Puppeteer `browserURL`, Playwright `connectOverCDP("https://...")`) therefore will not work. Instead, take the path from that URL and build the public endpoint yourself, then pass it as `browserWSEndpoint`:
```bash
WS_PATH=$(curl -sf -H "Authorization: Bearer <your-token>" https://moli.example.com/json/version \
  | jq -r '.webSocketDebuggerUrl' | sed -E 's#^ws://[^/]+##')
echo "wss://moli.example.com${WS_PATH}?token=<your-token>"
```
> **Token hygiene:** `?token=` values appear in Caddy access logs and are forwarded upstream. Use a dedicated random token (`openssl rand -hex 32`) and never reuse credentials from other systems.

---

## GitHub Actions Automated Testing & Image Builds

### 1. End-to-End Functional Test Workflow (`.github/workflows/functional-tests.yml`)

Triggered automatically on every `push` to `main`, `pull_request`, manual `workflow_dispatch`, and as a **pre-publish gate** in `build-images.yml`. It runs two jobs on `linux/amd64` (both build all 6 images with the `full` agent preset); key results are also written to each job's **Summary** page. Both scripts are **CI-only** (they refuse to run unless `CI=true`, because they overwrite `.env`, chown `./data`, and run `docker compose down -v`).

**Rootful job** — [`tests/run-functional-tests.sh`](./tests/run-functional-tests.sh) verifies:
- Shell/Python syntax, Compose config validation (root, root + `docker-compose.rootless.yml`, `examples/moli-standalone`, `examples/moli-public`, `examples/paseo-relay`), and Dockerfile Buildx checks.
- The rootless permission-fix image layers stay small (< 50 MB, no `~/.local` copy-up) across `agent`, `multica`, and `paseo`.
- `agent` container: non-root `1000:1000`, `zsh`, `mise`, all 5 Coding Agent CLIs (`agy`, `claude`, `codex` symlink, `goose`, `pi` isolated Node 24), auto-generated `agy` `settings.json`, no `[agent-sandbox] WARN` messages, and Claude Code's root restriction not triggered for UID `1000`.
- Internal Distroless `moli`: UID `65532`/`nonroot`, no `/bin/sh`, read-only rootfs with `/tmp` tmpfs, `/json/version` (`172.28.0.10:9222`), `/status`, and `moli fetch` rendering of a local HTTP fixture on `agent_net` (no external site dependency).
- `multica-edge`: one-shot `docker compose run --entrypoint multica` CLI invocation, presence of the `auth status` subcommand, unauthenticated startup printing login guidance with a non-zero exit, and an informational scan of the `multica` binary for Claude permission flags.
- `orca-server`: `orca-ide --version` and live startup/pairing output.
- `paseo-server` & local `paseo-relay`: one-shot `paseo --version`, private Node `PATH` isolation, `/api/health`, Web UI HTML, auto-generated `0600` `.generated-password` (never logged in plaintext), `/api/status` `401` vs `200` Bearer auth and `PASEO_PASSWORD` override precedence, `PASEO_RELAY_ENABLED=false` default, `paseo-relay` non-root UID `10001` / read-only rootfs / no `COOKIE` / no `epmd` port `4369` / `/health` & `/ready` & `/metrics`, strict `paseo_relay_net` isolation (cannot reach `172.28.0.10:9222`, unresolvable from `agent`), and a live `paseo-server` → `paseo-relay` WebSocket handshake (`paseo_relay_active_websockets >= 1`).
- Standalone `moli`: `examples/moli-standalone/` dedicated `moli_net` + cross-network client access (Distroless checks as above).
- Public `moli-public`: `examples/moli-public/` behind a live `lucaslorentz/caddy-docker-proxy` instance verifying read-only rootfs, strict `caddy_ext`-only network isolation, HTTP `401` (missing/wrong Bearer or Query token), `403` (`Origin` header with a valid token), `200` (valid Bearer & Query tokens), and WebSocket upgrades through Caddy (`101` with `?token=`, `403` with `Origin`, `401` without token).
- Public `paseo-relay-public`: `examples/paseo-relay/` behind the same live `caddy-docker-proxy` verifying strict `caddy_ext`-only network isolation, `/metrics` blocked with `403`, `/health` & `/ready` returning `200`, WebSocket `/ws` upgrade returning `101` even with a browser `Origin` header, and Caddy stripping `x-paseo-rerouted` / `x-reroute-target`.
- `--block-private-networks` enforcement: [`tests/cdp_probe.py`](./tests/cdp_probe.py) drives real CDP navigation (`Target.createTarget` → `Page.navigate` → `Runtime.evaluate`) against a control `moli` without the flag and against `moli-public` through Caddy. The control must render an RFC1918 fixture and reach `169.254.169.254` (so the check is never vacuous); `moli-public` must fail all of: RFC1918 fixture, its own loopback CDP endpoint, and the cloud metadata endpoint.
- Rootful misuse guard: with `docker-compose.rootless.yml` on a rootful daemon, `agent`, `multica-edge`, `orca-server`, and `paseo-server` refuse to start, and `scripts/rootless-fix-data-ownership.sh` refuses without touching `./data`.

**Rootless job** — the workflow stops the rootful daemon, delegates cgroup v2 controllers to the runner user, enables linger, installs Rootless Docker as a systemd user service with `dockerd-rootless-setuptool.sh`, and runs [`tests/run-rootless-tests.sh`](./tests/run-rootless-tests.sh), which verifies:
- The active daemon reports `name=rootless`.
- Legacy data migration: reproduces subordinate-UID-owned data, checks the missing-override and ownership warnings, confirms UID `0` cannot write legacy files before migration, runs `scripts/rootless-fix-data-ownership.sh`, and confirms host and container can both write afterwards without `sudo`.
- Bidirectional ownership (container ↔ host edit, `git`, delete), `zsh` startup without permission errors or compfix warnings, all 5 Coding Agent CLIs, and Distroless `moli` fetch.
- `AGENT_MEMORY=4G` / `AGENT_CPUS=2.0` enforced (`memory.max` / `cpu.max` inside the container).
- Claude Code in `agent`, `multica-edge`, and `paseo-server`: `DISABLE_AUTOUPDATER=1`, root restriction active by default, lifted with `IS_SANDBOX=1`, and the entrypoint `NOTICE`.
- `multica-edge` passes the `uid_map` guard and prints login guidance; `orca-server` and `paseo-server` start with all state files (including `.generated-password`) owned by the host user; `paseo-relay` runs with read-only rootfs without needing any UID `0` override.

### 2. Automated & Manual Multi-Arch Builds (`.github/workflows/build-images.yml`)

Before publishing multi-architecture (`linux/amd64`, `linux/arm64`) images to GHCR with OCI repository-link labels, a `resolve-versions` pre-stage resolves the target `@getpaseo/cli` npm version (latest on schedule; Dockerfile default or manual `paseo_version` override on dispatch) and the `paseo-relay` `main` commit SHA, then passes them to Stage 0 `functional-tests.yml` (both rootful and rootless jobs; any failure blocks publication; an emergency `skip_tests` manual toggle is available for `workflow_dispatch`).

**Scheduled Refreshes:** Every two days at `02:00 UTC`, a `no-cache` build publishes fresh rolling tags alongside dated/version tags:
- `ghcr.io/<owner>/<repo>/agent:core` (Antigravity + Claude + Codex)
- `ghcr.io/<owner>/<repo>/agent:full` & `ghcr.io/<owner>/<repo>/agent:latest` (all 5 Coding Agents)
- `ghcr.io/<owner>/<repo>/multica:latest` (inherits from `agent:full`)
- `ghcr.io/<owner>/<repo>/orca:latest` (inherits from `agent:full`)
- `ghcr.io/<owner>/<repo>/paseo:latest` & `paseo:<version>` (inherits from `agent:full`)
- `ghcr.io/<owner>/<repo>/moli:latest` (latest Rust headless browser)
- `ghcr.io/<owner>/<repo>/paseo-relay:latest` & `paseo-relay:sha-<short>` (latest Elixir/OTP relay commit)

**Manual On-Demand Builds:** Navigate to **Actions -> Build & Publish Agent Images -> Run workflow**:
- **`mode: presets`**: Refreshes the preset matrix; optionally toggle `build_moli`, `build_multica`, `build_orca`, `build_paseo`, `build_paseo_relay`, and optionally override `paseo_version`.
- **`mode: custom`**: Pick any combination of Coding Agents and specify `custom_tag`; enabled `multica` / `orca` / `paseo` jobs automatically inherit `agent:<custom_tag>` and publish matching `<custom_tag>` and `<custom_tag>-YYYYMMDD-<run>` tags.

> **First-Run Visibility Note:** Newly pushed GHCR packages default to **Private**. Internal CI Stage 2 pulls work automatically via OCI `source` labels; if you want unauthenticated local `docker compose pull`, change package visibility to **Public** under **Packages -> Package settings**.

---

## Security Recommendations

- **Zero-Privilege Runtime:** All containers run with `no-new-privileges:true` and `cap_drop: [ALL]`. On rootful Docker, `agent` / `multica-edge` / `orca-server` / `paseo-server` run as UID `1000`, `moli` as Distroless UID `65532`, and `paseo-relay` as UID `10001`. With `docker-compose.rootless.yml`, the agent services run as namespaced UID `0` (= your host user); see the security trade-off in [Running on Rootless Docker](#running-on-rootless-docker).
- **Keep Internal Ports Private:** Never publish the internal `moli` port (`9222`) to the host; expose `orca-server` and `paseo-server` only over Tailscale, WireGuard, a trusted LAN, or an SSH tunnel (for public remote access to Paseo, use the isolated `examples/paseo-relay/` DMZ stack).
- **Minimal Host Mounts:** Mount only the dedicated `./data/workspace` folder—never bind-mount your host `$HOME` or `~/.ssh`.
- **Commit Early and Often:** Coding Agents have read/write access to `/workspace` and shell execution privileges; keep active work tracked in Git.
