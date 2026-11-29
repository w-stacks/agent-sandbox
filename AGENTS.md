# AGENTS.md

This document defines architectural constraints, regression-prevention rules, and standard workflows for AI Coding Agents working in this repository (`agent-sandbox`). Follow these guidelines before modifying any Dockerfile, Docker Compose configuration, entrypoint script, or GitHub Actions workflow.

---

## 1. Project Architecture Overview

Built on **Debian 13 (`trixie-slim`)**, the project uses a decoupled **4-image architecture ("Unified Agent Base + Dedicated Orchestrator Sub-images + Dual-Instance Headless Browser")**. All containers run as non-root from PID 1.

### 1.1 Images and File Responsibilities

| File / Directory | Output Image | Base Image | Role & Notes |
| :--- | :--- | :--- | :--- |
| `Dockerfile.agent` | `agent` (`core` / `full` / `latest`) | `debian:trixie-slim` | Interactive `zsh` workstation with `mise` (on-demand runtimes) and opt-in Coding Agents |
| `Dockerfile.multica` | `multica` (`latest`) | `BASE_IMAGE` (`agent`) | Multica edge runtime sub-image (Compose `--profile multica`) |
| `Dockerfile.orca` | `orca` (`latest`) | `BASE_IMAGE` (`agent`) | Orca Remote Server sub-image (Compose `--profile orca`) |
| `Dockerfile.moli` | `moli` (`latest`) | `debian:trixie-slim` | Standalone Rust CDP / WebDriver browser (`lexmount/moli`), read-only root filesystem |
| `docker-compose.yml` | Internal workstation stack | — | Orchestrates `agent`, `multica-edge`, `orca-server`, and private `moli` |
| `../moli-public/` | External DMZ stack (standalone) | Reuses `moli` image | Public-facing CDP endpoint attached only to `caddy_ext`, authenticated via `caddy-docker-proxy` |
| `.github/workflows/build-images.yml` | Multi-arch GHCR packages | — | Scheduled and manual `linux/amd64` + `linux/arm64` builds with OCI repository-link labels |

### 1.2 Network and Security Boundaries (Non-Negotiable Rules)

* **Strict Dual-`moli` Isolation (Option 3):**
  * **Internal `moli`** (inside `agent-sandbox`): Attached **only** to `agent_net` (fixed subnet `172.28.0.0/24`, fixed IP `172.28.0.10:9222`). **Never** attach to `caddy_ext`, and do **not** enable `--block-private-networks`, so local agents can debug dev servers inside the workspace.
  * **External `moli-public`** (standalone Compose project): Attached **only** to `caddy_ext`. **Never** attach to `agent_net` (prevents lateral movement to internal services such as `orca-server`). Must enforce `--block-private-networks`, `--http-max-total-connections`, and `--http-max-concurrent`, with Caddy blocking all requests carrying an `Origin` header (CSWSH mitigation) and enforcing Bearer/Query Token authentication.
* **Zero-Privilege Baseline:** Every service runs non-root with `init: true`, `cap_drop: [ALL]`, and `security_opt: [no-new-privileges:true]`. `moli` must keep `read_only: true` with only `/tmp` mounted as `tmpfs`.
* **Lightweight Base Policy:** `Dockerfile.agent` does not globally preinstall Node.js or Python—language runtimes are managed on demand via `mise`. Do not bundle `multica` or `orca` into the base image.

---

## 2. Known Build & Runtime Issues (Regression Prevention Checklist)

Every item below stems from a resolved production issue. Do not regress these fixes:

### 2.1 Dockerfile & Build-Time Issues

1. **Debian `/bin/sh` (`dash`) Corrupting JSON Strings (`Dockerfile.orca`)**
   * **Symptom:** `jq: parse error: Invalid string: control characters from U+0000 through U+001F must be escaped`.
   * **Cause:** `dash`'s built-in `echo` expands escape sequences (`\r\n`, `\"`) inside shell variables, corrupting JSON returned by the GitHub Releases API.
   * **Rule:** When parsing API JSON inside Dockerfile `RUN` instructions, **always** save to a file first (`curl -o /tmp/.../release.json`) and pass the file path directly to `jq`. Never use `echo "$JSON" | jq`, and keep `jq` filters single-line or properly backslash-escaped.

2. **Pi Failing Without Node.js or Shadowed by Mounted Volumes (`Dockerfile.agent`)**
   * **Symptom:** Preset `agent:full` build fails while installing `pi`, or the installed binary disappears when empty host volumes are mounted.
   * **Rule:** Only when `INSTALL_PI=true`, install an isolated private Node.js 24 runtime via `MISE_DATA_DIR="${APP_HOME}/.local/share/pi-runtime/mise"`, install `@earendil-works/pi-coding-agent` with `--ignore-scripts`, and create a wrapper script at `~/.local/bin/pi`. Never write into `~/.local/share/mise` or `~/.pi`.

3. **Codex Symlink Shadowed by Mounted State Volume (`Dockerfile.agent` & `entrypoint.sh`)**
   * **Symptom:** `whereis codex` finds `/home/agent/.local/bin/codex`, yet running `codex` fails with `command not found`.
   * **Cause:** Codex's installer puts standalone binaries under `~/.codex/packages/standalone`, which gets masked when `./data/state/codex` is mounted to `/home/agent/.codex`.
   * **Rule:** Separate binaries from state during build using `CODEX_HOME="${APP_HOME}/.local/share/codex" CODEX_NON_INTERACTIVE=1`. At runtime, `entrypoint.sh` must symlink `~/.local/share/codex/packages` into `~/.codex/packages` if missing.

4. **`moli` Installer Path & Missing Shared Libraries (`Dockerfile.moli`)**
   * **Symptom:** `chmod: cannot access '/out/moli'`, or runtime failure `libfontconfig.so.1: cannot open shared object file`.
   * **Rule:** `moli-installer.sh` ignores `CARGO_DIST_FORCE_INSTALL_DIR` and installs to `/root/.local/bin/moli`; dynamically locate the binary with `command -v moli` and move it to `/out/moli`. The final runtime stage must install `fontconfig` and `fonts-dejavu-core` (pre-generating font caches for read-only compatibility) and run `moli --help >/dev/null` in Stage 2 to verify dynamic linking.

### 2.2 Docker Compose & Runtime Issues

5. **Compose v5+ `pids_limit` Conflict**
   * **Symptom:** `can't set distinct values on 'pids_limit' and 'deploy.resources.limits.pids'`.
   * **Rule:** When `deploy.resources.limits` is present, **never** set top-level `pids_limit`. Define process limits exclusively under `deploy.resources.limits.pids`.

6. **Host CPU Core Limit Errors**
   * **Symptom:** `range of CPUs is from 0.01 to 2.00, as there are only 2 CPUs available`.
   * **Rule:** Always parameterize CPU and memory limits via `.env` with conservative defaults (`AGENT_CPUS:-2.0`, `MOLI_CPUS:-1.0`).

7. **Non-Root Volume Mount `Permission denied`**
   * **Symptom:** Startup fails with `mkdir: cannot create directory '/home/agent/.gemini/antigravity-cli': Permission denied`.
   * **Rule:** Pre-create all bind-mounted host directories with `mkdir -p` and set ownership via `chown -R <PUID>:<PGID> data` (GHCR prebuilt images use `1000:1000`) before starting containers so Docker does not auto-create them as `root:root`.

8. **Host Directory Relocation / Recreation Triggering `runc` Protection**
   * **Symptom:** `OCI runtime exec failed ... current working directory is outside of container mount namespace root`.
   * **Rule:** Deleting/recreating `./data/workspace` or moving the project folder invalidates container mount inodes. `docker compose restart` will not fix this—run `docker compose up -d --force-recreate`. When clearing workspace files, delete contents inside `./data/workspace/` rather than the directory itself.

9. **`moli v1.1.28+` Strict `Host` Header Validation & Dynamic UUID (`GHSA-f8v6-r4j4-f7r7`)**
   * **Symptom:** Requests to `http://moli:9222/json/version` return HTTP 4xx (silently swallowed by `curl -sf`); `webSocketDebuggerUrl` contains a per-boot random UUID and hardcodes the `--host` bind address.
   * **Rule:**
     * Internal `moli` must bind to fixed IP `--host 172.28.0.10`, with healthchecks and `CDP_URL` pointing to `http://172.28.0.10:9222`.
     * External `moli-public` Caddy reverse proxy must pass `header_up Host 127.0.0.1:9222` and **must not** hardcode static WebSocket UUIDs in `/json/version`.

10. **Global `npx skills` Lost After Image Updates**
    * **Cause:** `npx skills add -g` stores skill sources and `.skill-lock.json` under `~/.agents/`.
    * **Rule:** Keep `./data/state/agents:/home/agent/.agents` mounted across all agent services, and pre-create `${APP_HOME}/.agents` in `Dockerfile.agent`.

---

## 3. Common Development, Build & Verification Commands

### 3.1 Local Initialization & Startup

```bash
# 1. Initialize .env (leave all *_IMAGE vars commented out for local builds to use *:local)
cp .env.example .env

# 2. Pre-create persistent host directories and align ownership with PUID:PGID
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,multica,multica-workspaces,orca}
sudo chown -R 1000:1000 data

# 3. Validate syntax, build, and start
docker compose config --quiet
docker compose up -d --build

# Optional: build and start orchestrator sub-images (chained via additional_contexts)
docker compose --profile multica up -d --build
docker compose --profile orca up -d --build
```

### 3.2 Switching to Prebuilt GHCR Images

Uncomment and set `AGENT_IMAGE`, `MULTICA_IMAGE`, `ORCA_IMAGE`, and `MOLI_IMAGE` in `.env`, then run:

```bash
docker compose pull
docker compose up -d --no-build
```

### 3.3 Post-Change Verification Checklist

```bash
# 1. Validate Compose and Dockerfile syntax
docker compose config --quiet
docker buildx build --check -f Dockerfile.agent .
docker buildx build --check -f Dockerfile.orca .

# 2. Check container status and CLI binaries (ensure no broken symlinks or permission errors)
docker compose ps
docker compose exec agent zsh -c 'agy --version; claude --version; codex --version; mise --version'

# 3. Zero-dependency internal moli CDP check (webSocketDebuggerUrl should point to 172.28.0.10)
docker compose exec agent curl -sf [http://172.28.0.10:9222/json/version](http://172.28.0.10:9222/json/version) | jq .
docker compose exec agent curl -sf [http://172.28.0.10:9222/status](http://172.28.0.10:9222/status) | jq .

# 4. Smoke-test moli page rendering (write outputs only to /tmp or stdout under read-only rootfs)
docker compose exec moli moli fetch --dump markdown --wait done [https://example.com](https://example.com)
```

---

## 4. CI/CD Maintenance Standards (`.github/workflows/build-images.yml`)

* **Action Versions:** Pin to current major releases (`actions/checkout@v7`, `docker/setup-qemu-action@v4`, `docker/setup-buildx-action@v4`, `docker/login-action@v4`, `docker/build-push-action@v7`).
* **GHCR Repository Association:** Every `build-push-action` job must include `org.opencontainers.image.source` and `org.opencontainers.image.revision` labels so Stage 2 jobs (`multica`, `orca`) can pull the Stage 1 `agent` base image using `GITHUB_TOKEN` even in private repositories.
* **Tagging Convention:**
  * `agent`: `core`, `full`, `latest` (alias of `full`), and `<preset>-YYYYMMDD-<run>`.
  * `multica` / `orca` / `moli`: `latest` and `YYYYMMDD-<run>` (`custom` mode tags `<custom_tag>` and `<custom_tag>-YYYYMMDD-<run>`).

---

## 5. In-Container Runtime Conventions (For Agents Operating Inside the Sandbox)

* **Workspace:** Project source lives under `/workspace` (host `./data/workspace`) and is pre-trusted by `mise`.
* **Language Runtimes:** Install Node.js, Python, Go, etc. on demand via `mise use <tool>@<ver>` or `mise install`. Runtimes persist in `/home/agent/.local/share/mise`.
* **Browser Automation:** Prefer connecting to `$CDP_URL` (default `http://172.28.0.10:9222`) using CDP, WebDriver Classic, or WebDriver BiDi against the built-in `moli` service rather than downloading heavy Chromium binaries inside the agent container.
* **Persistent State Directories:** `/home/agent/{.gemini,.claude,.codex,.config/goose,.pi,.agents,.multica,.config/orca}` are bind-mounted to the host. Never install upgradeable application binaries inside these state directories.