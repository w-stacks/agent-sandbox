# Agent Sandbox (Containerized Multi-Agent Workstation)

English | [简体中文](./README.zh-CN.md)

A non-root containerized AI Coding Agent workstation built on **Debian 13 (`trixie-slim`)**. It ships with `zsh` + `oh-my-zsh` (`random` theme), on-demand language runtime management via `mise`, the standalone Rust headless CDP browser [`lexmount/moli`](https://github.com/lexmount/moli), and the standalone Elixir/OTP E2EE WebSocket relay [`getpaseo/paseo-relay`](https://github.com/getpaseo/paseo-relay). Coding Agents are opt-in at build time, while **Multica Edge Runtime**, **Orca Remote Server**, and **Paseo Server** extend the base image through dedicated child images.

## Architecture Overview

The project follows a decoupled **5-image self-built architecture ("Unified Agent Base + Dedicated Orchestrator Sub-images + Standalone Browser")**, paired with the official upstream [`ghcr.io/getpaseo/paseo-relay`](https://github.com/getpaseo/paseo-relay) image:

| Compose Service | Source / Dockerfile | Base Image | Description | Activation |
| :--- | :--- | :--- | :--- | :--- |
| `agent` | `Dockerfile.agent` | `debian:trixie-slim` | Interactive `zsh` workstation with `mise` and opt-in Coding Agents | Default |
| `multica-edge` | `Dockerfile.multica` | `agent` | Runs the Multica edge daemon in the foreground as PID 1 | `--profile multica` |
| `orca-server` | `Dockerfile.orca` | `agent` | Runs `orca-ide serve` in headless remote server mode | `--profile orca` |
| `paseo-server` | `Dockerfile.paseo` | `agent` | Runs the Paseo daemon & bundled Web UI (`0.0.0.0:6767`) with an isolated Node 24 runtime | `--profile paseo` |
| `moli` | `Dockerfile.moli` | `gcr.io/distroless/cc-debian13:nonroot` | Private Rust CDP / WebDriver browser on Google Distroless (UID `65532`, no shell / package manager, read-only rootfs, internal fixed IP `http://172.28.0.10:9222`) | Starts automatically |
| `paseo-relay` | Official `ghcr.io/getpaseo/paseo-relay:latest` | `debian:bookworm-slim` (`linux/amd64` only) | Upstream Elixir/OTP E2EE WebSocket relay, hardened at Compose runtime (UID `10001`, `RELEASE_DISTRIBUTION=none`, read-only rootfs, isolated `paseo_relay_net`) | `--profile paseo-relay` |

### Base Image Build Switches (`Dockerfile.agent`)

| Build Switch (`ARG` / `.env`) | Tool | CLI Command | Persistent State Dir |
| :--- | :--- | :--- | :--- |
| `INSTALL_ANTIGRAVITY` | Antigravity CLI | `agy` | `./data/state/gemini` |
| `INSTALL_CLAUDE` | Claude Code CLI | `claude` | `./data/state/claude` |
| `INSTALL_CODEX` | OpenAI Codex CLI | `codex` | `./data/state/codex` |
| `INSTALL_GOOSE` | Goose CLI (`aaif-goose/goose`) | `goose` | `./data/state/goose` |
| `INSTALL_PI` | Pi (`earendil-works/pi`, isolated Node 24) | `pi` | `./data/state/pi` |
| `INSTALL_BUILD_TOOLS` | Optional C/C++ toolchain (`build-essential`) | — | — |

> **Additional persistent directories:** Shared global agent skills (`npx skills -g`) persist in `./data/state/agents`; sandbox-isolated SSH keys, `config`, and `known_hosts` persist in `./data/state/ssh` (shared across `agent`, `multica-edge`, `orca-server`, and `paseo-server`); `multica-edge` uses `./data/state/multica` and `./data/state/multica-workspaces`; `orca-server` uses `./data/state/orca`; `paseo-server` uses `./data/state/paseo`.

---

## Quick Start

### 1. Initialize Persistent Directories and Environment Variables

```bash
cp .env.example .env

# Pre-create host directories and match ownership to PUID:PGID (default 1000:1000)
# (Rootful Docker only. On Rootless Docker, skip the chown and see "Running on Rootless Docker" below.)
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,ssh,multica,multica-workspaces,orca,paseo}
sudo chown -R 1000:1000 data
```

Edit `.env`:
- Set `CUSTOM_HOSTNAME` to customize the container OS hostname.
- Optionally uncomment all four `GIT_AUTHOR_NAME` / `GIT_AUTHOR_EMAIL` / `GIT_COMMITTER_NAME` / `GIT_COMMITTER_EMAIL` variables to persist Git commit identity across image upgrades (see [Git Identity & SSH Keys](#3-git-identity--ssh-keys)).
- Set `PUID` / `PGID` to match your host user (`id -u` / `id -g`) when building locally; keep `1000:1000` if pulling prebuilt GHCR images.
- Adjust `AGENT_CPUS` / `AGENT_MEMORY` / `MOLI_CPUS` / `MOLI_MEMORY` / `PASEO_RELAY_CPUS` / `PASEO_RELAY_MEMORY` if needed for your host capacity.
- **Local builds:** Leave all `*_IMAGE` variables commented out (defaults to `*:local` for rootful, `*:rootless-local` for rootless), and toggle the `INSTALL_*` flags as needed.
- **Prebuilt GHCR images:** Uncomment the `*_IMAGE` variables (`AGENT_IMAGE` / `MULTICA_IMAGE` / `ORCA_IMAGE` / `PASEO_IMAGE` for rootful, or `AGENT_ROOTLESS_IMAGE` / `MULTICA_ROOTLESS_IMAGE` / `ORCA_ROOTLESS_IMAGE` / `PASEO_ROOTLESS_IMAGE` for rootless, plus shared `MOLI_IMAGE`) and point them to your `ghcr.io/<owner>/<repo>/...` tags. `paseo-relay` always pulls upstream `ghcr.io/getpaseo/paseo-relay:latest` by default (pin `PASEO_RELAY_IMAGE` to `@sha256:<digest>` for production).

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

On [Rootless Docker](https://docs.docker.com/engine/security/rootless/), container UID `1000` maps to a host *subordinate* UID (e.g. `100999`), so files written to `./data` are not owned by your host user and cannot be edited on the host without `sudo`. Container UID `0`, however, maps to **your own host user**.

To avoid permission conflicts between UID `0` (with `cap_drop: [ALL]`) and UID `1000`-owned image files under `/home/agent`, this repository provides a **dedicated `:rootless` image variant** (`RUNTIME_MODE=rootless`) together with a **standalone [`docker-compose.rootless.yml`](./docker-compose.rootless.yml)**. The `:rootless` images (`agent`, `multica`, `orca`, `paseo`) are built and run natively as UID `0:0` with standard home directory `/root` (`cap_drop: [ALL]` and `no-new-privileges` still in effect), so `/root`, `/root/.local/bin`, preinstalled CLIs, runtime-installed tools, and `./data/*` bind mounts are all owned by `0:0` (= your host user) and fully writable. `moli` (Distroless UID `65532`) and `paseo-relay` (UID `10001`) have no host bind mounts and run read-only, so both stacks share the same `moli` and `paseo-relay` images via `extends`.

### 1. Start the stack

> [!WARNING]
> **Breaking change:** `docker-compose.rootless.yml` is now a **standalone** file. Do **not** stack it with `docker-compose.yml` anymore (`-f docker-compose.yml -f docker-compose.rootless.yml`); that merges into a broken mix of the rootless image with both `/home/agent` and `/root` mounts. Always use `docker compose -f docker-compose.rootless.yml ...` alone. Note that `docker-compose.override.yml` is **not** auto-loaded when `-f` is given; pass it explicitly (`-f docker-compose.rootless.yml -f docker-compose.override.yml`).

```bash
cp .env.example .env
# No sudo chown: the directories must stay owned by your host user
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,ssh,multica,multica-workspaces,orca,paseo}

# Local on-demand build (uses *:rootless-local tags; no -f docker-compose.yml stacking needed)
docker compose -f docker-compose.rootless.yml up -d --build
docker compose -f docker-compose.rootless.yml exec agent zsh

# Optional sub-images & local relay
docker compose -f docker-compose.rootless.yml --profile multica up -d --build
docker compose -f docker-compose.rootless.yml --profile orca up -d --build
docker compose -f docker-compose.rootless.yml --profile paseo up -d --build
docker compose -f docker-compose.rootless.yml --profile paseo-relay up -d
```

To pull prebuilt GHCR `:rootless` images instead of building locally, uncomment `AGENT_ROOTLESS_IMAGE`, `MULTICA_ROOTLESS_IMAGE`, `ORCA_ROOTLESS_IMAGE`, `PASEO_ROOTLESS_IMAGE`, and `MOLI_IMAGE` in `.env` (and optionally pin `PASEO_RELAY_IMAGE`), then run:

```bash
docker compose -f docker-compose.rootless.yml pull
docker compose -f docker-compose.rootless.yml up -d --no-build
```

Verified in CI under a real Rootless Docker daemon: `/root` and `/root/.local/bin` are natively owned by `0:0` and writable under `cap_drop: [ALL]` (supporting runtime installs under `/root/.local` and `/root/.config`), files created in the container are owned by the host user (and vice versa), the host can edit, `git status`/commit, and delete them without `sudo`, and `zsh`/`oh-my-zsh` (without `ZSH_DISABLE_COMPFIX`), `mise`, all 5 Coding Agent CLIs, the Distroless `moli`, `paseo-relay` (reused via `extends`), `orca-server` (`ORCA_USER_DATA_PATH=/root/.config/orca`), `paseo-server` (`PASEO_HOME=/root/.paseo`, host-readable `.generated-password`, and live WebSocket handshake with `paseo-relay`), and `multica-edge` (up to its login check; an authenticated daemon was not run in CI) work as namespaced UID `0`.

### 2. Migrate existing data (if you previously ran a non-root UID 1000 image)

Data written earlier by container UID `1000` is owned by a host subordinate UID and is **not writable** by the `:rootless` image's UID `0` (it has no `CAP_DAC_OVERRIDE`). The entrypoint detects this and prints a warning pointing to the migration script. Stop the stack and run it once:

```bash
docker compose -f docker-compose.rootless.yml down
./scripts/rootless-fix-data-ownership.sh        # optional argument: path to the data dir (default ./data)
```

The script runs a throwaway `busybox` container on the rootless daemon that executes `chown -hR 0:0 /data`, so every file ends up owned by your host user. It **refuses to run on rootful Docker** (where `chown 0:0` would hand files to the real root). Files owned by a UID outside the rootless mapping (e.g. `sudo chown -R 1000:1000 data` when your host UID is not `1000`) cannot be fixed this way; the script reports them and suggests `sudo chown -R $(id -u):$(id -g) data`. If `./data/state/codex/packages` still holds a legacy symlink pointing to `/home/agent/.local/share/codex/packages`, `entrypoint.sh` automatically repoints it to `/root/.local/share/codex/packages` on startup. Other absolute `/home/agent/...` paths stored in `./data` (e.g. multica workspace paths, CLI configs) keep working because the `:rootless` images ship a compatibility symlink `/home/agent -> /root`, so they resolve to the same mounted directories.

### 3. Built-in safety checks

- **Rootful misuse guard:** If a `:rootless` image or `docker-compose.rootless.yml` is run on a rootful daemon, `entrypoint.sh` sees that container UID `0` maps to host root (`/proc/self/uid_map`) and refuses to start `agent`, `multica-edge`, `orca-server`, and `paseo-server`. One-shot commands that override the entrypoint (`--entrypoint multica`, `--entrypoint orca-ide`, `--entrypoint paseo`) bypass this guard, so never combine them with `:rootless` images on a rootful daemon.
- **Rootful-image-on-rootless warning:** If you run the standard UID `1000` image under Rootless Docker, the container prints `[agent-sandbox] WARN: Running as UID 1000 inside a user namespace ...` pointing to `docker compose -f docker-compose.rootless.yml up -d`.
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
- **`multica-edge` needs `IS_SANDBOX=1` on Rootless Docker** to run Claude Code tasks: the `multica` binary contains the `bypassPermissions` / `--dangerously-skip-permissions` flags and its own hint `Claude Code refuses bypassPermissions under root/sudo privileges ... or set IS_SANDBOX=1`. (This comes from inspecting the binary; a real task was not run in CI. To see the actual arguments, run `docker compose -f docker-compose.rootless.yml exec multica-edge ps -eo args | grep claude` while a task is running.)
- Because `/root/.local` is natively owned by `0:0` in `:rootless` images, `DISABLE_AUTOUPDATER` is no longer forced (matching the rootful image).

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

If you install shared global skills via `npx skills add -g`, they persist in `./data/state/agents` (`~/.agents`, i.e. `/home/agent/.agents` in rootful images and `/root/.agents` in `:rootless` images). To let Antigravity CLI (`agy`) automatically pick up those skills, link them once inside the container:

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

### 3. Git Identity & SSH Keys

#### 3.1 Git Author & Committer Identity via `.env`

To keep Git commit author/committer identity across image upgrades and container recreations without mounting a separate global `.gitconfig` directory, uncomment **all four** native Git environment variables in `.env` (injected into `agent`, `multica-edge`, `orca-server`, and `paseo-server` via `env_file`):

```dotenv
GIT_AUTHOR_NAME=Your Name
GIT_AUTHOR_EMAIL=you@example.com
GIT_COMMITTER_NAME=Your Name
GIT_COMMITTER_EMAIL=you@example.com
```

> **Important notes:**
> - **Uncomment all four together:** Setting only `GIT_AUTHOR_*` without a `~/.gitconfig` causes `git commit` to fail with `Committer identity unknown`.
> - **Never leave empty values:** When unused, keep these lines commented out with `#`. Setting `GIT_AUTHOR_NAME=` (empty string) causes `git commit` to fail with `fatal: empty ident name`. `entrypoint.sh` emits a non-fatal `[agent-sandbox] WARN` at startup if empty or incomplete variables are detected.
> - **Precedence:** Git's native `GIT_AUTHOR_*` / `GIT_COMMITTER_*` environment variables override per-repository `.git/config` `user.name` and `user.email`.

#### 3.2 Sandbox-Isolated `.ssh` Persistence (Default)

`./data/state/ssh` is bind-mounted to `~/.ssh` (`/home/agent/.ssh` on rootful, `/root/.ssh` on rootless) across `agent`, `multica-edge`, `orca-server`, and `paseo-server`. Keys generated inside the container (`ssh-keygen`), `~/.ssh/config`, and `known_hosts` persist across image upgrades while staying isolated from your host's personal SSH keys.

At container startup, `entrypoint.sh` checks ownership and automatically converges permissions on writable `~/.ssh` mounts for OpenSSH strict-mode compatibility (`chmod 700 ~/.ssh`, strips group/other write bits on `~/.ssh/config`, and tightens files whose first line matches `-----BEGIN *PRIVATE KEY-----` to `600`, leaving `.pub` and `known_hosts` untouched). Explicit `:ro` mounts are skipped without false warnings.

#### 3.3 Optional: Reusing Host `~/.ssh` or `~/.gitconfig` via `docker-compose.override.yml`

If you deliberately prefer sharing your host's `~/.ssh` or `~/.gitconfig` with the container (note the security trade-off: agents in the container will be able to read your mounted host keys), add a `docker-compose.override.yml`:

```yaml
# Rootful example (for Rootless, replace /home/agent with /root)
services:
  agent:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
  multica-edge:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
  orca-server:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
  paseo-server:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
```

- **Read-only (`:ro`) caveats:** Mounting `:ro` prevents `ssh` from appending new hosts to `known_hosts` and prevents `git config --global` from writing to `~/.gitconfig`. `entrypoint.sh` detects `:ro` mounts in `/proc/self/mountinfo` and skips write probes and `chmod`.
- **Rootful UID alignment:** OpenSSH requires mounted keys/`config` to be readable by container `PUID:PGID` (`1000:1000` for prebuilt images) with strict permissions (`700`/`600`). If your host UID differs from `1000`, use the default isolated `./data/state/ssh` or build locally with matching `PUID`/`PGID`.
- **Rootless Docker:** Replace `/home/agent` with `/root` (container UID `0` maps directly to your host user, so host `700`/`600` permissions match natively) and pass the override file explicitly: `docker compose -f docker-compose.rootless.yml -f docker-compose.override.yml up -d`.

### 4. Running Multica Edge Runtime (Sub-image)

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
   Ensure `chmod 600 ./secrets/multica_pat` (readable by `PUID:PGID`; on Rootless Docker with `docker-compose.rootless.yml`, keep it owned by your host user), set `MULTICA_WORKSPACE_SLUG` in `.env`, then run `docker compose --profile multica up -d multica-edge` (Rootless Docker: `docker compose -f docker-compose.rootless.yml -f docker-compose.override.yml --profile multica up -d multica-edge`).

> **Note:** `./data/state/multica` stores `daemon.id` and access tokens. Do not wipe it unless you intend to register a brand-new runtime node.

> **Rootless Docker:** Prefix every `docker compose` command in this section with `-f docker-compose.rootless.yml` (e.g. `docker compose -f docker-compose.rootless.yml --profile multica run --rm --entrypoint multica multica-edge --profile container login --token`). Running the commands without it on a Rootless daemon starts the UID `1000` image and writes credentials into `./data/state/multica` as a subordinate UID. Under the `:rootless` image, the login guidance printed by `entrypoint-multica.sh` already includes `-f docker-compose.rootless.yml`. Multica also runs Claude Code with `bypassPermissions`, which Claude Code refuses as UID `0`, so set `IS_SANDBOX=1` in `.env` (see [Claude Code as namespaced UID 0](#5-claude-code-as-namespaced-uid-0)).

### 5. Running Orca Remote Server (Sub-image)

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

   # Rootless Docker
   docker compose -f docker-compose.rootless.yml --profile orca up -d --build
   docker compose -f docker-compose.rootless.yml logs -f orca-server
   ```
3. Paste the pairing link into Orca Desktop (`Settings -> Remote Orca Servers -> Add server`).

### 6. Running Paseo Server, Relay & Hub

| Component | Role | Statefulness | Where It Runs in `agent-sandbox` | Depends On |
| :--- | :--- | :--- | :--- | :--- |
| **Paseo Server** | Local daemon that executes coding agents inside `/workspace` and serves local Web UI | Stateful (`./data/state/paseo`) | Main stack (`--profile paseo`, Rootful & Rootless) | None (built on `agent`) |
| **Paseo Relay** | Optional E2EE WebSocket relay for mobile/desktop/web clients behind NAT/firewalls | Stateless (`read_only: true`) | Local `--profile paseo-relay` or `examples/paseo-relay/` | Optional for `paseo-server` |
| **Paseo Hub** | Multi-machine control plane for webhooks, schedules, and shared team run history | Stateful (PostgreSQL + auth/secrets) | **External** (deploy from [`getpaseo/hub`](https://github.com/getpaseo/hub); not bundled here) | Independent of Relay; `paseo-server` connects outbound over HTTPS/WSS |

#### 6.1 Paseo Server (`--profile paseo`)

`paseo-server` inherits from `agent` and installs `@getpaseo/cli` (default `latest`, overridable via the `PASEO_VERSION` build arg; bundles `@getpaseo/server`, prebuilt `node-pty`, and the self-hosted Web UI) into an isolated Node 24 runtime under `~/.local/share/paseo-runtime`, leaving your workspace `PATH` and `mise` shims untouched.

1. Start `paseo-server` (bound to `127.0.0.1:6767` by default; `PASEO_RELAY_ENABLED=false` by default so it does not silently connect to `relay.paseo.sh`):
   ```bash
   docker compose --profile paseo up -d --build

   # Rootless Docker
   docker compose -f docker-compose.rootless.yml --profile paseo up -d --build
   ```
2. **Authentication (fail-closed by default):**
   - Password precedence: `PASEO_PASSWORD` in `.env` → `/run/secrets/paseo_password` → auto-generated 32-byte random base64url password persisted to `./data/state/paseo/.generated-password` (mode `0600`, logging only the file path and never plaintext). Passwords must not be whitespace-only and must not exceed 72 UTF-8 bytes (bcrypt limit); `entrypoint-paseo.sh` refuses to start if validation fails or `./data/state/paseo` is unwritable.
   - Because `entrypoint-paseo.sh` exports `PASEO_PASSWORD` and `PASEO_RELAY_ENABLED` as environment overrides, Paseo marks both settings as environment-managed (`passwordManagedByEnv: true`): update them via `.env` (or `/run/secrets/paseo_password`) and recreate the container rather than using `paseo daemon set-password` or the Web UI toggle.
   - Access the bundled Web UI at `http://127.0.0.1:6767` (or over an SSH tunnel / Tailscale IP) and verify with `curl -sf http://127.0.0.1:6767/api/health`.
   - One-shot CLI example: `docker compose --profile paseo run --rm --no-deps --entrypoint paseo paseo-server --version` (prefix `-f docker-compose.rootless.yml` on Rootless Docker). `PASEO_CLI` points to `~/.local/bin/paseo` so Paseo-spawned terminals and agent hooks use the isolated Node 24 wrapper without requiring global `node` in `PATH`.

> **Rootless Docker:** Paseo invokes Claude Code via `@anthropic-ai/claude-agent-sdk`, so if you run Claude agents in bypass-permissions mode under `docker-compose.rootless.yml`, set `IS_SANDBOX=1` in `.env`.

#### 6.2 Local / Intranet Paseo Relay (`--profile paseo-relay`)

For local/LAN testing, `docker-compose.yml` (and `docker-compose.rootless.yml` via `extends`) provides an optional `paseo-relay` service using the official upstream `ghcr.io/getpaseo/paseo-relay:latest` image on its own isolated bridge network (`paseo_relay_net`, `172.31.0.0/24` — never attached to `agent_net`). Compose hardens the official image at runtime with non-root `user: "10001:10001"`, `read_only: true`, `/tmp` `tmpfs`, `HOME=/tmp`, `RELEASE_TMP=/tmp`, `ERL_CRASH_DUMP=/dev/null`, and `RELEASE_DISTRIBUTION=none` (disabling `epmd` on port `4369`).

> **Upstream image notes:**
> - **Architecture:** `ghcr.io/getpaseo/paseo-relay` currently publishes `linux/amd64` only. On ARM64 hosts running under QEMU/Rosetta emulation, Erlang/OTP 29's JIT requires `ERL_FLAGS="+JMsingle true"` to avoid dual-mapping segfaults.
> - **Versioning & Cookie:** Upstream `:latest` tracks `main` (based on `debian:bookworm-slim`); for production, pin `PASEO_RELAY_IMAGE` to an immutable `@sha256:<digest>` or `:sha-<commit>`. The official image includes a baked-in world-readable `/app/releases/COOKIE`, which is unused while `RELEASE_DISTRIBUTION=none`; if you ever enable multi-node clustering (`RELEASE_DISTRIBUTION=name|sname`), you **must** set a high-entropy `RELEASE_COOKIE`.

```bash
# Start local relay (pulls official image, bound to 127.0.0.1:4000; add -f docker-compose.rootless.yml on Rootless Docker)
docker compose --profile paseo-relay up -d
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

#### 6.3 Public Paseo Relay via `caddy-docker-proxy` (Isolated DMZ Pattern)

For public internet remote access, deploy [`examples/paseo-relay/`](./examples/paseo-relay/) as a standalone Compose stack attached **only** to `caddy_ext` (never `agent_net`, `moli_net`, or `paseo_relay_net`):
- Caddy's `0_handle` blocks `/metrics` (`HTTP 403`) so operational telemetry is not exposed.
- Caddy's `1_handle` proxies `/ws`, `/health`, and `/ready` over HTTPS/WSS while stripping client-supplied `x-paseo-rerouted` and `x-reroute-target` headers (`Origin` is allowed because browser Web clients require it and payloads are E2EE).
- `paseo-relay` does not authenticate callers; rely on container CPU/memory limits and `PASEO_RELAY_ACCEPTORS` / `PASEO_RELAY_CONNECTIONS_PER_ACCEPTOR` / `PASEO_RELAY_INGRESS_BUDGET_BYTES` to cap resource use.

#### 6.4 Connecting Paseo Server to an External Paseo Hub

[Paseo Hub](https://github.com/getpaseo/hub) is a stateful, PostgreSQL-backed control plane for triggering coding agents across multiple machines from external events, recurring schedules, and webhooks (GitHub, Linear, Slack, Discord) with shared team run history. To keep `agent-sandbox` focused on developer workstations and stateless edge companions, Paseo Hub is intentionally kept external (not self-built and not bundled in `docker-compose*.yml` or `examples/`). `paseo-server` connects outbound directly to Hub over HTTPS/WSS while keeping `PASEO_RELAY_ENABLED=false`.

1. **Unique hostname per machine (multi-machine setups):** Both Compose files default to `hostname: ${CUSTOM_HOSTNAME:-agent-dev-node01}-paseo`. Set a unique `CUSTOM_HOSTNAME` in `.env` on each workstation and recreate `paseo-server` (`up -d --force-recreate paseo-server`) before enrolling so Hub daemon slugs do not collide.
2. **Enroll the running daemon (headless, shell-history-safe):** Use `docker compose exec` against the running `paseo-server` container (unlike offline `run --rm --no-deps --entrypoint paseo ... --version`, Hub enrollment targets the live daemon and authenticates automatically via `${PASEO_HOME}/local-credential` across all three password tiers). Pass `PASEO_HUB_API_KEY` ephemerally without inline `=value` so it is never saved in shell history or root `.env`:
   ```bash
   # Read the organization API key silently and pass only the variable name into exec
   read -rs -p "PASEO_HUB_API_KEY: " PASEO_HUB_API_KEY && echo
   export PASEO_HUB_API_KEY

   # Rootful Docker
   docker compose --profile paseo exec -e PASEO_HUB_API_KEY paseo-server \
     paseo hub connect https://hub.example.com

   # Rootless Docker
   docker compose -f docker-compose.rootless.yml --profile paseo exec -e PASEO_HUB_API_KEY paseo-server \
     paseo hub connect https://hub.example.com

   unset PASEO_HUB_API_KEY
   ```
   The daemon exchanges the API key for a single-use enrollment token and persists only its own revocable relationship credential under `./data/state/paseo/hub-relationship.json` (surviving container recreation).
3. **Grant remote execution permission, verify, and disconnect:** `paseo hub connect` registers daemon identity only (`hub.execute` defaults to `no`). Grant execution authority before Hub webhooks or schedules can launch agents (or pass `--permission hub.execute` directly to `connect`):
   ```bash
   # Prefix `-f docker-compose.rootless.yml` on Rootless Docker for every command below
   docker compose --profile paseo exec paseo-server paseo hub permissions grant hub.execute
   docker compose --profile paseo exec paseo-server paseo hub status

   # Revoke execution permission or disconnect later
   docker compose --profile paseo exec paseo-server paseo hub permissions revoke hub.execute
   docker compose --profile paseo exec paseo-server paseo hub disconnect   # add --force if Hub is unreachable
   ```

> **Security & Operations Notes:**
> - **Secret isolation:** Never place `PASEO_HUB_API_KEY` in shared root `.env` (`&common-runtime` injects root `.env` into `agent`, `multica-edge`, `orca-server`, and `paseo-server`).
> - **Rootless unattended Claude runs:** Set `IS_SANDBOX=1` in `.env` under `docker-compose.rootless.yml` so Hub-triggered Claude Code runs are not blocked by Claude's UID 0 restriction.
> - **Self-hosting upstream Hub:** Do not expose upstream [`getpaseo/hub`](https://github.com/getpaseo/hub)'s sample `compose.yml` directly to the internet with its default `POSTGRES_PASSWORD=paseo`, bare port `3000` binding, or open user registration; terminate HTTPS behind a reverse proxy, isolate PostgreSQL on an internal network, set strong credentials, and restrict registration.

### 7. Using `moli` Headless Browser

#### 7.1 Built-in Internal Dev Access (Default Stack)

All containers in the default stack reach `moli` via `$CDP_URL` (`http://172.28.0.10:9222`) for CDP, WebDriver Classic, and WebDriver BiDi. A fixed internal IP is used so `moli v1.1.28+` passes `Host` header validation and advertises a reachable `webSocketDebuggerUrl` across containers.

The `moli` image is built on `gcr.io/distroless/cc-debian13:nonroot`: it runs as UID `65532`, contains no `/bin/sh`, `curl`, or package manager, and keeps a read-only root filesystem with only `/tmp` as `tmpfs`. Use the binary directly for one-off commands, e.g. `docker compose exec moli moli fetch --dump markdown --wait done <url>`.

To enable full layout rendering and asset fetching (e.g. screenshots), update the `moli` command in `docker-compose.yml`:
```yaml
command: ["serve", "--host", "172.28.0.10", "--port", "9222", "--layout", "--resource"]
```

#### 7.2 Standalone `moli` Deployment & Dedicated Network (Cross-Project Container Access)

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

#### 7.3 Public / External CDP Exposure via `caddy-docker-proxy` with Authentication (Isolated DMZ Pattern)

Do **not** attach the internal `moli` container to a reverse-proxy network. Instead, deploy a separate `moli-public` Compose stack reusing the same `moli` image, attached **only** to your external `caddy_ext` network. Full runnable templates live in [`examples/moli-public/`](./examples/moli-public/).

Security controls enforced in [`examples/moli-public/docker-compose.yml`](./examples/moli-public/docker-compose.yml):
- **Strict network isolation:** Attached only to `caddy_ext` (never `agent_net`, `moli_net`, or `paseo_relay_net`).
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

Triggered automatically on every `push` to `main`, `pull_request`, manual `workflow_dispatch`, and as a **pre-publish gate** in `build-images.yml`. It runs two jobs on `linux/amd64` (both build all 5 self-built images with the `full` agent preset and pull official `ghcr.io/getpaseo/paseo-relay:latest`); key results are also written to each job's **Summary** page. Both scripts are **CI-only** (they refuse to run unless `CI=true`, because they overwrite `.env`, chown `./data`, and run `docker compose down -v`).

**Rootful job** — [`tests/run-functional-tests.sh`](./tests/run-functional-tests.sh) verifies:
- Shell/Python syntax, Compose config validation (`docker-compose.yml`, standalone `docker-compose.rootless.yml`, `examples/moli-standalone`, `examples/moli-public`, `examples/paseo-relay`), a drift guard asserting both stacks resolve to identical `moli` & `paseo-relay` services, `agent_net` & `paseo_relay_net` networks, and agent runtime/network/env settings (`profiles`, `init`, `restart`, `cap_drop`, `security_opt`, `deploy`, `networks`, `depends_on`, `ports`, `environment`), verification that all 4 agent services mount `./data/state/ssh` in both stacks, rootful image ownership (`1000:1000` across `agent`, `multica`, `orca`, `paseo`), and Dockerfile Buildx checks (`Dockerfile.agent` rootful/rootless, `Dockerfile.moli`).
- `agent` container: non-root `1000:1000`, `zsh`, `mise`, all 5 Coding Agent CLIs (`agy`, `claude`, `codex` symlink, `goose`, `pi` isolated Node 24), auto-generated `agy` `settings.json`, no `[agent-sandbox] WARN` messages, Claude Code's root restriction not triggered for UID `1000`, `~/.ssh` persistence across `--force-recreate` with automatic OpenSSH permission tightening (`700` dir, `go-w` on `config`, `600` on PEM private keys while keeping `.pub`/`known_hosts` intact) and silent `:ro` mount handling, plus `GIT_AUTHOR_*`/`GIT_COMMITTER_*` commits and empty/incomplete env warnings.
- Internal Distroless `moli`: UID `65532`/`nonroot`, no `/bin/sh`, read-only rootfs with `/tmp` tmpfs, `/json/version` (`172.28.0.10:9222`), `/status`, and `moli fetch` rendering of a local HTTP fixture on `agent_net` (no external site dependency).
- `multica-edge`: one-shot `docker compose run --entrypoint multica` CLI invocation, shared `./data/state/ssh` mount, presence of the `auth status` subcommand, unauthenticated startup printing login guidance (without `docker-compose.rootless.yml`) with a non-zero exit, and an informational scan of the `multica` binary for Claude permission flags.
- `orca-server`: `orca-ide --version`, shared `./data/state/ssh` mount, and live startup/pairing output.
- `paseo-server` & local `paseo-relay`: one-shot `paseo --version`, offline `paseo hub --help` (exit `0` with `login`, `init`, `connect`, `status`, `disconnect`, `permissions`, `logout`), `PASEO_HOME=/home/agent/.paseo`, `PASEO_CLI=/home/agent/.local/bin/paseo` wrapper execution without global `node` in `PATH`, private Node `PATH` isolation, shared `./data/state/ssh` mount, fail-closed refusal on whitespace-only / >72-byte `PASEO_PASSWORD` or unwritable `PASEO_HOME`, recovery from a stale PID-1 `paseo.pid` stamped with the host `boot_id`, `/api/health`, Web UI HTML, auto-generated `0600` `.generated-password` (never logged in plaintext), `/api/status` `401` vs `200` Bearer auth across all 3 precedence tiers (`PASEO_PASSWORD` > `/run/secrets/paseo_password` > `.generated-password`), local-daemon `exec ... paseo hub status` (`not_connected` via `local-credential` under both `.generated-password` and `/run/secrets/paseo_password`; live enrollment against an external Paseo Hub is not exercised in CI), `PASEO_RELAY_ENABLED=false` default, official `paseo-relay` runtime hardening (non-root UID `10001`, read-only rootfs, `/tmp` `tmpfs`, `HOME=/tmp`, `RELEASE_TMP=/tmp`, `RELEASE_DISTRIBUTION=none` / `:nonode@nohost`, no `epmd` port `4369`, `/health` & `/ready` & `/metrics`), strict `paseo_relay_net` isolation (cannot reach `172.28.0.10:9222`, unresolvable from `agent`), and a live `paseo-server` → `paseo-relay` WebSocket handshake (`paseo_relay_active_websockets >= 1`).
- Standalone `moli`: `examples/moli-standalone/` dedicated `moli_net` + cross-network client access (Distroless checks as above).
- Public `moli-public`: `examples/moli-public/` behind a live `lucaslorentz/caddy-docker-proxy` instance verifying read-only rootfs, strict `caddy_ext`-only network isolation, HTTP `401` (missing/wrong Bearer or Query token), `403` (`Origin` header with a valid token), `200` (valid Bearer & Query tokens), and WebSocket upgrades through Caddy (`101` with `?token=`, `403` with `Origin`, `401` without token).
- Public `paseo-relay-public`: `examples/paseo-relay/` behind the same live `caddy-docker-proxy` verifying strict `caddy_ext`-only network isolation, `/metrics` blocked with `403`, `/health` & `/ready` returning `200`, WebSocket `/ws` upgrade returning `101` even with a browser `Origin` header, and Caddy stripping `x-paseo-rerouted` / `x-reroute-target`.
- `--block-private-networks` enforcement: [`tests/cdp_probe.py`](./tests/cdp_probe.py) drives real CDP navigation (`Target.createTarget` → `Page.navigate` → `Runtime.evaluate`) against a control `moli` without the flag and against `moli-public` through Caddy. The control must render an RFC1918 fixture and reach `169.254.169.254` (so the check is never vacuous); `moli-public` must fail all of: RFC1918 fixture, its own loopback CDP endpoint, and the cloud metadata endpoint.
- Rootful misuse guard: a built `:rootless` image as well as `agent`, `multica-edge`, `orca-server`, and `paseo-server` invoked with `--user 0:0` all refuse to start on a rootful daemon, and `scripts/rootless-fix-data-ownership.sh` refuses without touching `./data`.

**Rootless job** — the workflow stops the rootful daemon, delegates cgroup v2 controllers to the runner user, enables linger, installs Rootless Docker as a systemd user service with `dockerd-rootless-setuptool.sh`, and runs [`tests/run-rootless-tests.sh`](./tests/run-rootless-tests.sh) against standalone `docker-compose.rootless.yml` (`:rootless` images), which verifies:
- The active daemon reports `name=rootless`.
- Legacy data & symlink migration: reproduces subordinate-UID-owned data (including `./data/state/ssh` and `./data/state/paseo`) and a stale `/home/agent/.local/share/codex/packages` symlink, checks the rootful-image-on-rootless and ownership warnings, confirms UID `0` cannot write legacy files before migration, runs `scripts/rootless-fix-data-ownership.sh`, and confirms host and container can both write afterwards without `sudo` with `/root/.ssh` tightened to `700`, `/root/.codex/packages` automatically repointed to `/root/.local/share/codex/packages`, and legacy absolute `/home/agent/...` paths (multica workspace symlink & `/home/agent/.paseo`) still resolving via the `/home/agent -> /root` compat symlink.
- Native `/root` writeability & bidirectional ownership: `HOME=/root`, `/etc/passwd` matches `:/root:/usr/bin/zsh`, `/home/agent` is a symlink to `/root`, `/root` and `/root/.local/bin` are owned by `0:0` and writable under `cap_drop: [ALL]` (creating and executing custom tools under `/root/.local/bin` and writing under `/root/.local/share` & `/root/.config`), container ↔ host edit/`git`/delete, `/root/.ssh` persistence across recreate with host-user ownership, automatic permission tightening and silent `:ro` mount handling, `GIT_AUTHOR_*`/`GIT_COMMITTER_*` commits and misconfiguration warnings, `zsh` startup without `ZSH_DISABLE_COMPFIX` or warnings, all 5 Coding Agent CLIs, and Distroless `moli` fetch.
- `AGENT_MEMORY=4G` / `AGENT_CPUS=2.0` enforced (`memory.max` / `cpu.max` inside the container).
- Claude Code in `agent`, `multica-edge`, and `paseo-server`: `DISABLE_AUTOUPDATER` not forced, root restriction active by default, lifted with `IS_SANDBOX=1`, and the entrypoint `NOTICE`.
- Image ownership (`0:0` under `/root`, `/usr/local`, `/opt`) across all 4 `:rootless` images (`agent`, `multica-edge`, `orca-server`, `paseo-server`), `multica-edge` (`:rootless`, owned by `0:0` outside `/home/agent`, sharing `./data/state/ssh`) passing the `uid_map` guard and printing login guidance that includes `-f docker-compose.rootless.yml`, `orca-server` (`ORCA_USER_DATA_PATH=/root/.config/orca`, sharing `./data/state/ssh`) starting with host-owned state files, `paseo-server` (`PASEO_HOME=/root/.paseo`, `PASEO_CLI=/root/.local/bin/paseo`, offline `paseo hub --help`, local-daemon `exec ... paseo hub status` reporting `not_connected` via `local-credential` without external Hub calls, sharing `./data/state/ssh`, host-owned `.generated-password` and state files), `paseo-relay` (reused via `extends`, UID `10001`, read-only rootfs), and a live `paseo-server` ↔ `paseo-relay` WebSocket handshake over `paseo_relay_net` under Rootless Docker.

### 2. Automated & Manual Multi-Arch Builds (`.github/workflows/build-images.yml`)

Before publishing multi-architecture (`linux/amd64`, `linux/arm64`) images to GHCR with OCI repository-link labels, the workflow runs `functional-tests.yml` (both the rootful and rootless jobs) as Stage 0 (any test failure blocks publication; an emergency `skip_tests` manual toggle is available for `workflow_dispatch`).

**Scheduled Refreshes:** Every two days at `02:00 UTC`, a `no-cache` build publishes fresh rolling tags alongside dated tags (`YYYYMMDD-<run>`) for both rootful and `:rootless` variants:
- Rootful:
  - `ghcr.io/<owner>/<repo>/agent:core` (Antigravity + Claude + Codex)
  - `ghcr.io/<owner>/<repo>/agent:full` & `ghcr.io/<owner>/<repo>/agent:latest` (all 5 Coding Agents)
  - `ghcr.io/<owner>/<repo>/multica:latest` (inherits from `agent:full`)
  - `ghcr.io/<owner>/<repo>/orca:latest` (inherits from `agent:full`)
  - `ghcr.io/<owner>/<repo>/paseo:latest` (inherits from `agent:full`)
- Rootless (`RUNTIME_MODE=rootless`, UID `0` / `/root`):
  - `ghcr.io/<owner>/<repo>/agent:core-rootless` (Antigravity + Claude + Codex)
  - `ghcr.io/<owner>/<repo>/agent:full-rootless` & `ghcr.io/<owner>/<repo>/agent:rootless` (all 5 Coding Agents)
  - `ghcr.io/<owner>/<repo>/multica:rootless` (inherits from `agent:full-rootless`)
  - `ghcr.io/<owner>/<repo>/orca:rootless` (inherits from `agent:full-rootless`)
  - `ghcr.io/<owner>/<repo>/paseo:rootless` (inherits from `agent:full-rootless`)
- Shared:
  - `ghcr.io/<owner>/<repo>/moli:latest` (latest Rust headless browser)

**Manual On-Demand Builds:** Navigate to **Actions -> Build & Publish Agent Images -> Run workflow**:
- **`mode: presets`**: Refreshes the preset matrix; optionally toggle `build_rootless` (default `true`), `build_moli`, `build_multica`, `build_orca`, and `build_paseo`.
- **`mode: custom`**: Pick `runtime_mode` (`rootful` or `rootless`), any combination of Coding Agents, and specify `custom_tag`; enabled `multica` / `orca` / `paseo` jobs automatically inherit `agent:<custom_tag>` and publish matching `<custom_tag>` and `<custom_tag>-YYYYMMDD-<run>` tags.

> **First-Run Visibility Note:** Newly pushed GHCR packages default to **Private**. Internal CI Stage 2 pulls work automatically via OCI `source` labels; if you want unauthenticated local `docker compose pull`, change package visibility to **Public** under **Packages -> Package settings**.

---

## Security Recommendations

- **Zero-Privilege Runtime:** All containers run with `no-new-privileges:true` and `cap_drop: [ALL]`. On rootful Docker, `agent` / `multica-edge` / `orca-server` / `paseo-server` run as UID `1000`, `moli` as Distroless UID `65532`, and `paseo-relay` as UID `10001`. With `docker-compose.rootless.yml`, the agent services run as namespaced UID `0` (= your host user); see the security trade-off in [Running on Rootless Docker](#running-on-rootless-docker).
- **Keep Internal Ports Private:** Never publish the internal `moli` port (`9222`) to the host; expose `orca-server` and `paseo-server` only over Tailscale, WireGuard, a trusted LAN, or an SSH tunnel (for public remote access to Paseo, use the isolated `examples/paseo-relay/` DMZ stack).
- **Minimal Host Mounts:** By default, mount only the dedicated `./data/workspace` and `./data/state/*` (including isolated `./data/state/ssh`) directories. Avoid bind-mounting your host `$HOME` or personal `~/.ssh` unless you deliberately accept exposing host keys to in-container agents via an opt-in override.
- **Commit Early and Often:** Coding Agents have read/write access to `/workspace` and shell execution privileges; keep active work tracked in Git.
- **Scope Service-Specific Credentials:** Never place organization-scoped tokens (such as `PASEO_HUB_API_KEY`) in the shared root `.env` file, which is injected into all four agent services via `&common-runtime`; pass one-time enrollment keys ephemerally via `exec -e <VAR>` (without inline values) or scope persistent secrets to a single service override.
