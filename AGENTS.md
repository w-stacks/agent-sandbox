# AGENTS.md

This document defines architectural constraints, regression-prevention rules, and standard workflows for AI Coding Agents working in this repository (`agent-sandbox`). Follow these guidelines before modifying any Dockerfile, Docker Compose configuration, entrypoint script, or GitHub Actions workflow.

---

## 1. Project Architecture Overview

Built on **Debian 13 (`trixie-slim`)**, the project uses a decoupled **5-image self-built architecture ("Unified Agent Base + Dedicated Orchestrator Sub-images + Standalone Browser")**, paired with the external official **`ghcr.io/getpaseo/paseo-relay`** image (Debian 12 `bookworm-slim`, `linux/amd64`-only — explicit exception to the Debian 13 baseline, hardened via Compose runtime flags). All containers run as non-root from PID 1 on rootful Docker; with `docker-compose.rootless.yml` on Rootless Docker the agent services run as namespaced UID `0` (see §1.2).

### 1.1 Images and File Responsibilities

| File / Directory | Output Image | Base Image | Role & Notes |
| :--- | :--- | :--- | :--- |
| `Dockerfile.agent` | `agent` (`core` / `full` / `latest` + `core-rootless` / `full-rootless` / `rootless`) | `debian:trixie-slim` | Interactive `zsh` workstation with `mise` (on-demand runtimes) and opt-in Coding Agents; parameterized via `ARG RUNTIME_MODE=rootful\|rootless` (`base-rootful`: UID `1000` `/home/agent`, `base-rootless`: UID `0` `/root`) |
| `Dockerfile.multica` | `multica` (`latest` + `rootless`) | `BASE_IMAGE` (`agent`) | Multica edge runtime sub-image (Compose `--profile multica`); inherits active user and `APP_HOME` from `BASE_IMAGE` |
| `Dockerfile.orca` | `orca` (`latest` + `rootless`) | `BASE_IMAGE` (`agent`) | Orca Remote Server sub-image (Compose `--profile orca`); inherits active user and `APP_HOME` from `BASE_IMAGE` (`ORCA_USER_DATA_PATH="${APP_HOME}/.config/orca"`) |
| `Dockerfile.paseo` | `paseo` (`latest` + `rootless`) | `BASE_IMAGE` (`agent`) | Paseo Server + bundled Web UI sub-image with isolated Node 24 runtime (Compose `--profile paseo`); inherits active user and `APP_HOME` from `BASE_IMAGE` (`PASEO_HOME="${APP_HOME}/.paseo"`) |
| `Dockerfile.moli` | `moli` (`latest`) | `gcr.io/distroless/cc-debian13:nonroot` (build: `rust:slim-trixie`, staging: `debian:trixie-slim`) | Standalone Rust CDP / WebDriver browser (`lexmount/moli`) on Distroless: UID `65532`, no shell/`curl`, read-only root filesystem (shared by rootful and rootless stacks) |
| *(external image)* | `ghcr.io/getpaseo/paseo-relay:latest` | Upstream `debian:bookworm-slim` (`linux/amd64` only) | Official Elixir/OTP E2EE WebSocket relay (`getpaseo/paseo-relay`); hardened at Compose runtime with `user: "10001:10001"`, `HOME=/tmp`, `RELEASE_TMP=/tmp`, `RELEASE_DISTRIBUTION=none`, `ERL_CRASH_DUMP=/dev/null`, and `read_only: true` (shared by rootful and rootless stacks) |
| `docker-compose.yml` | Internal workstation stack (Rootful) | — | Orchestrates rootful `agent`, `multica-edge`, `orca-server`, `paseo-server` (`/home/agent` mounts), private `moli`, and optional local `paseo-relay` (on isolated `paseo_relay_net`) |
| `docker-compose.rootless.yml` | Internal workstation stack (Rootless, standalone) | — | Standalone stack for Rootless Docker (`RUNTIME_MODE=rootless`, `*_ROOTLESS_IMAGE` / `*:rootless-local`, `/root` mounts) so image files and bind-mount ownership both natively match UID `0` (= host user); reuses `moli` and `paseo-relay` via `extends` from `docker-compose.yml`. Never stack it with `docker-compose.yml` |
| `scripts/rootless-fix-data-ownership.sh` | — | — | One-shot migration of subordinate-UID-owned `./data` to the host user (`busybox chown -hR 0:0`); refuses on rootful Docker |
| `../moli-public/` | External DMZ stack (standalone) | Reuses `moli` image | Public-facing CDP endpoint attached only to `caddy_ext`, authenticated via `caddy-docker-proxy` |
| `examples/moli-standalone/` | Standalone `moli` stack (template) | Reuses `moli` image | Independent `moli` on dedicated `moli_net` (`172.29.0.0/24`, fixed IP `172.29.0.10`) + cross-network client example |
| `examples/moli-public/` | External DMZ stack (template) | Reuses `moli` image | Public-facing CDP endpoint attached only to `caddy_ext`, authenticated via `caddy-docker-proxy` labels (CI-tested reference for `../moli-public/` deployments) |
| `examples/paseo-relay/` | External DMZ relay stack (template) | Reuses official `ghcr.io/getpaseo/paseo-relay` | Public-facing Paseo E2EE WebSocket relay attached only to `caddy_ext`, hardened via Compose runtime flags, blocking `/metrics` (`403`) and stripping internal routing headers via `caddy-docker-proxy` |
| `.github/workflows/build-images.yml` | Multi-arch GHCR packages | — | Scheduled and manual `linux/amd64` + `linux/arm64` builds with OCI repository-link labels, gated by functional tests |
| `.github/workflows/functional-tests.yml` + `tests/run-functional-tests.sh` + `tests/run-rootless-tests.sh` + `tests/cdp_probe.py` | — (no push) | — | End-to-end functional tests (rootful job + real Rootless Docker job) on push/PR/dispatch and as Stage 0 pre-publish gate (`workflow_call`). **CI-only** scripts; key results go to the job summary; `cdp_probe.py` is a minimal CDP client (websocket-client) used to verify `--block-private-networks` |

### 1.2 Network and Security Boundaries (Non-Negotiable Rules)

* **Strict Dual-`moli` Isolation (Option 3):**
  * **Internal `moli`** (inside `agent-sandbox`): Attached **only** to `agent_net` (fixed subnet `172.28.0.0/24`, fixed IP `172.28.0.10:9222`). **Never** attach to `caddy_ext`, and do **not** enable `--block-private-networks`, so local agents can debug dev servers inside the workspace.
  * **External `moli-public`** (standalone Compose project, template in `examples/moli-public/`): Attached **only** to `caddy_ext`. **Never** attach to `agent_net`, `moli_net`, or `paseo_relay_net` (prevents lateral movement to internal services such as `orca-server` or `paseo-server`). Must enforce `--block-private-networks`, `--http-max-total-connections`, and `--http-max-concurrent`, with Caddy blocking all requests carrying an `Origin` header (CSWSH mitigation) and enforcing Bearer/Query Token authentication.
  * **Standalone `moli`** (`examples/moli-standalone/`): Attached only to its own `moli_net` (`172.29.0.0/24`, `--host 172.29.0.10`); other projects join via `external: true`. Keep its subnet distinct from `agent_net` and `paseo_relay_net`.
* **Strict `paseo-relay` Isolation:**
  * **Local `paseo-relay`** (`docker-compose.yml` / `docker-compose.rootless.yml` `--profile paseo-relay`): Attached **only** to `paseo_relay_net` (`172.31.0.0/24`, distinct from `agent_net` `172.28.0.0/24`, `moli_net` `172.29.0.0/24`, and CI `caddy_ext` `172.30.0.0/24`). **Never** attach to `agent_net`; only `paseo-server` bridges `agent_net` and `paseo_relay_net`.
  * **External `paseo-relay-public`** (`examples/paseo-relay/`): Attached **only** to `caddy_ext`. **Never** attach to `agent_net`, `moli_net`, or `paseo_relay_net`. Caddy must block `/metrics` (`403`) via `0_handle` and strip forged `x-paseo-rerouted` / `x-reroute-target` headers via `1_handle`; do **not** block `Origin` (browser clients require it, and payloads are E2EE with no cookie auth).
* **External Paseo Hub Policy:** Paseo Hub (`getpaseo/hub`) is intentionally kept external—do **not** add a `Dockerfile.paseo-hub` self-built image, do **not** add a `--profile paseo-hub` / PostgreSQL service to `docker-compose.yml` or `docker-compose.rootless.yml`, and do **not** host an `examples/paseo-hub/` template (keeps this repo free of stateful database control planes and external Stage 0 CI release-gate coupling). Never add `PASEO_HUB_API_KEY` to root `.env.example`, because `&common-runtime` injects root `.env` into all four agent services (`agent`, `multica-edge`, `orca-server`, `paseo-server`).
* **Zero-Privilege Baseline:** Every service runs with `init: true`, `cap_drop: [ALL]`, and `security_opt: [no-new-privileges:true]`; on rootful Docker every service is non-root (agent services UID `1000`, `moli` Distroless UID `65532`, `paseo-relay` UID `10001`). `moli` and `paseo-relay` must keep `read_only: true` with only `/tmp` mounted as `tmpfs`.
* **Rootless Exception (`docker-compose.rootless.yml` + `:rootless` images):** Only on Rootless Docker may the agent services run as UID `0` (namespaced UID `0` = the unprivileged host user, with standard `/root` home via `RUNTIME_MODE=rootless`). Keep `cap_drop: [ALL]` and `no-new-privileges` in that mode, and keep the `entrypoint.sh` `/proc/self/uid_map` guard that refuses UID `0` mapped to host root (`0 -> 0`). Never switch `docker-compose.yml` to `RUNTIME_MODE=rootless` or `user: "0:0"`.
* **Lightweight Base Policy:** `Dockerfile.agent` does not globally preinstall Node.js or Python—language runtimes are managed on demand via `mise`. Do not bundle `multica`, `orca`, or `paseo` into the base image.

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
   * **Symptom:** `whereis codex` finds `~/.local/bin/codex`, yet running `codex` fails with `command not found`, or migrating `./data/state/codex` between `/home/agent` and `/root` leaves a dangling symlink.
   * **Cause:** Codex's installer puts standalone binaries under `~/.codex/packages/standalone`, which gets masked when `./data/state/codex` is mounted to `${HOME}/.codex`.
   * **Rule:** Separate binaries from state during build using `CODEX_HOME="${APP_HOME}/.local/share/codex" CODEX_NON_INTERACTIVE=1`. At runtime, `entrypoint.sh` must symlink `${HOME}/.local/share/codex/packages` into `${HOME}/.codex/packages` when missing or when an existing symlink needs repointing (`ln -sfn`, never overwriting a real directory).

4. **`moli` Installer Path, Shared Libraries & Distroless Runtime (`Dockerfile.moli`)**
   * **Symptom:** `chmod: cannot access '/out/moli'`, or runtime failure `libfontconfig.so.1: cannot open shared object file`.
   * **Rule:** `moli-installer.sh` ignores `CARGO_DIST_FORCE_INSTALL_DIR` and installs to `/root/.local/bin/moli`; dynamically locate the binary with `command -v moli` and move it to `/out/moli`. The `deps` stage (`debian:trixie-slim`) installs `fontconfig` + `fonts-dejavu-core`, pre-generates font caches (`fc-cache`) for read-only compatibility, and copies `/etc/fonts`, `/usr/share/fonts`, `/var/cache/fontconfig` plus every non-core library reported by `ldd` into `/rootfs`. The final stage is `gcr.io/distroless/cc-debian13:nonroot`; verify dynamic linking with exec-form `RUN ["/usr/local/bin/moli", "--help"]` (there is no shell). Never reintroduce `sh`/`curl` into the runtime image.

5a. **Rootless UID 0 Write Failures Against UID 1000 Image Paths (`Dockerfile.agent` / `Dockerfile.multica` / `Dockerfile.orca` / `Dockerfile.paseo`)**
   * **Symptom:** Running a UID `1000` image as `user: "0:0"` with `cap_drop: [ALL]` causes `Permission denied` when services or runtime-installed tools write into `/home/agent/.local/bin` or other UID `1000`-owned subdirectories (because UID `0` without `CAP_DAC_OVERRIDE` is treated as `other`), and recursive `chmod -R` bloats image layers via overlay copy-up.
   * **Rule:** Use dedicated `:rootless` image variants built via `ARG RUNTIME_MODE=rootless` (`base-rootless` stage: `APP_USER=root`, `APP_HOME=/root`, `USER root`, plus a `/home/agent -> /root` compatibility symlink so absolute `/home/agent/...` paths persisted in `./data` keep resolving) alongside standalone `docker-compose.rootless.yml` mounting `./data/*` into `/root/...`. Do not overlay `user: "0:0"` onto rootful UID `1000` images or add recursive `chmod` layers. Keep `Dockerfile.multica`, `Dockerfile.orca`, and `Dockerfile.paseo` inheriting `${APP_USER}` and `${APP_HOME}` from `BASE_IMAGE`.
   * **Gotcha (root-run installers):** As root, tarball-based installers keep archive owners (observed in CI: `/usr/local/bin/multica` owned by `1001:1001`), which namespaced UID `0` without `CAP_CHOWN`/`CAP_FOWNER` cannot update. End every install `RUN` (base `mise`, Coding Agents, `multica`, `orca`, `paseo`) with `normalize-root-ownership` (`scripts/normalize-root-ownership.sh`) in the **same** layer. It only acts when building as root **and** `APP_USER=root`, so rootful images (including `Dockerfile.orca`'s temporary `USER root` step) keep `/home/agent` and `/opt/orca-server` owned by `1000:1000`. CI asserts no non-`0:0` files under `/root`, `/usr/local`, `/opt` in `:rootless` images and no non-`1000:1000` files under `/home/agent`, `/opt/orca-server` in rootful images.

5b. **GitHub API Rate Limit During Builds (`Dockerfile.orca`)**
   * **Symptom:** `curl: (22) The requested URL returned error: 403` from `api.github.com` (anonymous limit of 60 requests/hour on shared runner IPs).
   * **Rule:** Download release assets via `https://github.com/<owner>/<repo>/releases/latest/download/<asset>` first (not subject to the API limit), fall back to the Releases API only if needed (still saving JSON to a file for `jq`, see #1), and use `curl --retry 5 --retry-delay 5 --retry-all-errors`.

### 2.2 Docker Compose & Runtime Issues

5. **Compose v5+ `pids_limit` Conflict**
   * **Symptom:** `can't set distinct values on 'pids_limit' and 'deploy.resources.limits.pids'`.
   * **Rule:** When `deploy.resources.limits` is present, **never** set top-level `pids_limit`. Define process limits exclusively under `deploy.resources.limits.pids`.

6. **Host CPU Core Limit Errors**
   * **Symptom:** `range of CPUs is from 0.01 to 2.00, as there are only 2 CPUs available`.
   * **Rule:** Always parameterize CPU and memory limits via `.env` with conservative defaults (`AGENT_CPUS:-2.0`, `MOLI_CPUS:-1.0`).

7. **Non-Root Volume Mount `Permission denied`**
   * **Symptom:** Startup fails with `mkdir: cannot create directory '/home/agent/.gemini/antigravity-cli': Permission denied`.
   * **Rule:** Pre-create all bind-mounted host directories with `mkdir -p` and set ownership via `chown -R <PUID>:<PGID> data` (GHCR prebuilt images use `1000:1000`) before starting containers so Docker does not auto-create them as `root:root`. **Rootless Docker:** do not `sudo chown` to `1000:1000`; keep the directories owned by the host user and use `docker-compose.rootless.yml` (see #15).

8. **Host Directory Relocation / Recreation Triggering `runc` Protection**
   * **Symptom:** `OCI runtime exec failed ... current working directory is outside of container mount namespace root`.
   * **Rule:** Deleting/recreating `./data/workspace` or moving the project folder invalidates container mount inodes. `docker compose restart` will not fix this—run `docker compose up -d --force-recreate`. When clearing workspace files, delete contents inside `./data/workspace/` rather than the directory itself.

9. **`moli v1.1.28+` Strict `Host` Header Validation & Dynamic UUID (`GHSA-f8v6-r4j4-f7r7`)**
   * **Symptom:** Requests to `http://moli:9222/json/version` return HTTP 4xx (silently swallowed by `curl -sf`); `webSocketDebuggerUrl` contains a per-boot random UUID and hardcodes the `--host` bind address.
   * **Rule:**
     * Internal `moli` must bind to fixed IP `--host 172.28.0.10`, with `CDP_URL` (and any readiness probes) pointing to `http://172.28.0.10:9222`.
     * External `moli-public` Caddy reverse proxy must pass `header_up Host 127.0.0.1:9222` and **must not** hardcode static WebSocket UUIDs in `/json/version`.

10. **Global `npx skills` Lost After Image Updates**
    * **Cause:** `npx skills add -g` stores skill sources and `.skill-lock.json` under `~/.agents/`.
    * **Rule:** Keep `./data/state/agents` mounted at `${HOME}/.agents` across all agent services (`/home/agent/.agents` in `docker-compose.yml`, `/root/.agents` in `docker-compose.rootless.yml`), and pre-create `${APP_HOME}/.agents` in `Dockerfile.agent`.

11. **Caddy `Origin` Block Bypassed by Directive Ordering (`examples/moli-public/`)**
    * **Symptom:** Requests with a valid token **and** an `Origin` header return HTTP 200 instead of 403.
    * **Cause:** Caddyfile executes `handle` before a top-level `respond`, so a `caddy.respond: '@has_origin ... 403'` label never runs for authenticated requests.
    * **Rule:** The `Origin` block must be the **first** `handle` (`caddy.0_handle: "@has_origin"` + `caddy.0_handle.respond`), followed by Bearer/Query `handle` blocks and a final unmatched `handle` returning 401. Never use a top-level `respond` for security checks alongside `handle` blocks.

12. **`docker compose run --entrypoint ""` Falling Back to the Image Entrypoint (`multica-edge` / `orca-server`)**
    * **Symptom:** One-shot commands such as `login --token` are passed as arguments to `daemon start` (or `orca-ide serve`) and fail.
    * **Cause:** Some Compose v2 versions treat an empty `--entrypoint` as "unset".
    * **Rule:** Always override with the target binary itself: `docker compose --profile multica run --rm --entrypoint multica multica-edge --profile container login --token`; `--entrypoint orca-ide orca-server --version`. Keep docs, `entrypoint-multica.sh` guidance text, and tests consistent.

13. **Multica First Start Fails Without Login (`entrypoint-multica.sh`)**
    * **Symptom:** Fresh `./data/state/multica` → `multica-edge` exits non-zero and restart-loops; `docker compose exec` cannot attach.
    * **Gotcha:** `multica auth status` may exit `0` even when unauthenticated (observed in CI: the daemon then fails with `not authenticated: run 'multica login --profile container' first`). Never rely on its exit code alone—also match the output text (`not authenticated` etc.).
    * **Rule:** `entrypoint-multica.sh` runs a pre-flight `multica --profile container auth status`: authenticated → start daemon; unauthenticated → auto-login via `/run/secrets/multica_pat` if mounted, otherwise print login guidance and `exit 1`; subcommand unsupported (`unknown command`) → warn and start the daemon anyway (never block already-authenticated users). CI must assert that `multica auth --help` lists `status`.

14. **Functional Test Scripts Are Destructive Outside CI (`tests/run-functional-tests.sh`, `tests/run-rootless-tests.sh`)**
    * **Cause:** They overwrite `.env`, chown `./data` (rootful: `sudo chown -R 1000:1000`; rootless: legacy-data simulation + migration), and run `docker compose down -v` on all stacks.
    * **Rule:** Keep the `CI=true` guard at the top of both. Never run them on a developer workstation; trigger `.github/workflows/functional-tests.yml` instead. Do not run local tests without explicit user permission. `timeout` cannot execute shell functions (e.g. `rc_compose`), so call `docker compose ...` directly under `timeout`.

15. **Rootless Docker Bind-Mount Ownership Mismatch (`docker-compose.rootless.yml`, `entrypoint.sh`)**
    * **Symptom:** On Rootless Docker, files written by container UID `1000` are owned by a host subordinate UID (e.g. `100999`) and cannot be edited on the host without `sudo`.
    * **Rule:** Use standalone `docker-compose.rootless.yml` with `:rootless` images (`RUNTIME_MODE=rootless`, UID `0:0`, `HOME=/root`). `entrypoint.sh` must (a) refuse UID `0` when `/proc/self/uid_map` maps it to host root, (b) warn when running as non-zero UID inside a user namespace (pointing to `docker compose -f docker-compose.rootless.yml up -d`), (c) warn about unwritable or foreign-owned bind mounts (detected via `/proc/self/mountinfo`) with the matching fix, and (d) keep agy/codex init non-fatal (using `ln -sfn` when repointing a stale codex symlink). `entrypoint-multica.sh` runs `entrypoint.sh true` first and then `exec multica` directly (no duplicate warnings); its login guidance must include `-f docker-compose.rootless.yml` when running as UID `0` (otherwise rootless users start the UID `1000` image and write credentials as a subordinate UID). Existing subordinate-UID data is migrated with `scripts/rootless-fix-data-ownership.sh` (`chown -hR` so the codex `packages` symlink is not dereferenced); it must keep refusing on rootful Docker. One-shot `--entrypoint multica` / `--entrypoint orca-ide` commands bypass the guard—document this, never rely on it.

16. **Distroless `moli` Has No Container Healthcheck**
    * **Cause:** The Distroless runtime contains no shell or `curl`.
    * **Rule:** Never add `curl`/shell-based healthchecks to `moli` services; dependents use `depends_on: condition: service_started`. Tests wait for readiness by probing `/json/version` from the `agent` container or the runner host. Run one-off commands with the binary directly (`docker compose exec moli moli fetch ...`).

17. **Rootless Docker Resource Limits & CI Daemon Setup (`.github/workflows/functional-tests.yml`)**
    * **Symptom:** `unable to start unit "docker-<id>.scope" ... requires interactive authentication` when rootless `dockerd` runs outside a systemd user session; `dockerd-rootless-setuptool.sh: ${BIN}/docker: not found` with the static rootless-extras tarball.
    * **Rule:** Run rootless `dockerd` as a systemd user service: delegate `cpu cpuset io memory pids` via `/etc/systemd/system/user@.service.d/delegate.conf`, `loginctl enable-linger`, restart `user@<uid>.service`, then `dockerd-rootless-setuptool.sh install --force` (link the system `docker` CLI next to the setuptool when it is missing). With this setup `deploy.resources.limits` is enforced; CI asserts `memory.max` / `cpu.max` inside `agent`.

18. **Claude Code Root Restriction Under Rootless UID 0**
    * **Symptom:** `--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons` (also affects `multica-edge`, whose binary runs Claude with `bypassPermissions` and itself suggests `IS_SANDBOX=1`, and `paseo-server`, which invokes Claude via `@anthropic-ai/claude-agent-sdk`).
    * **Rule:** `IS_SANDBOX=1` stays **opt-in** (commented out in `.env.example`, injected via `env_file`); the entrypoint prints an `[agent-sandbox] NOTICE` when it is active as UID `0`. In `:rootless` images `/root/.local` is natively owned by `0:0`, so `DISABLE_AUTOUPDATER` is no longer forced. CI asserts: `DISABLE_AUTOUPDATER` unset by default, restriction active by default, lifted with `IS_SANDBOX=1`, not triggered for rootful UID `1000`.

19. **Rootful / Rootless Compose Drift (`docker-compose.yml` vs `docker-compose.rootless.yml`)**
    * **Cause:** The standalone rootless stack must mirror the rootful stack's `moli`, `paseo-relay`, `agent_net`, `paseo_relay_net`, and runtime security settings; hand-maintained copies drift silently and can violate §1.2.
    * **Rule:** Reuse `moli` and `paseo-relay` via `extends: { file: docker-compose.yml, service: ... }` (never copy them), keep `agent_net` and `paseo_relay_net` identical, and keep the CI drift guard in `tests/run-functional-tests.sh` (compares `docker compose config --format json` views of `moli`, `paseo-relay`, `networks`, and `profiles`/`init`/`restart`/`cap_drop`/`security_opt`/`deploy`/`networks`/`depends_on`/`ports`/`environment` of the agent services). Never stack the two files.

20. **Persisted `~/.ssh` OpenSSH Strict Permissions & Git Identity Env Vars (`entrypoint.sh`, `.env.example`)**
    * **Cause:** Host `mkdir -p data/state/ssh` typically creates `0755`/`0775` under default umask, and copied `config` / private keys with group/world permissions are rejected by OpenSSH; conversely, read-only override mounts (`~/.ssh:ro`) would trigger false-positive write warnings if `check_mount_ownership()` probes them. For Git identity via native env vars (`GIT_AUTHOR_*`/`GIT_COMMITTER_*`), passing empty strings (e.g. `GIT_AUTHOR_NAME=` or `${GIT_AUTHOR_NAME:-}` in Compose `environment:`) breaks `git commit` with `fatal: empty ident name`, and setting only `GIT_AUTHOR_*` without `GIT_COMMITTER_*` fails when `~/.gitconfig` is absent.
    * **Rule:** Pre-create `${APP_HOME}/.ssh` with mode `700` in `Dockerfile.agent` and mount `./data/state/ssh` across all 4 agent services in both stacks. In `entrypoint.sh`, inspect `/proc/self/mountinfo` options to skip `:ro` mounts during ownership/write probes and permission tightening; on writable `~/.ssh`, non-fatally tighten dir to `700`, `config` with `chmod go-w`, and PEM private keys (matching `-----BEGIN *PRIVATE KEY-----`) to `600` without touching `.pub`/`known_hosts`. Keep `GIT_AUTHOR_*`/`GIT_COMMITTER_*` commented out in `.env.example` (never default them to empty strings in Compose `environment:`) and warn at startup if empty or partially set.

21. **Paseo Runtime Isolation, `PASEO_CLI` Hook Resolution, Fail-Closed Password & Stale PID Cleanup (`Dockerfile.paseo`, `entrypoint-paseo.sh`)**
    * **Cause:** `@getpaseo/cli` bundles `@getpaseo/server` (prebuilt N-API `node-pty` and `dist/server/web-ui/`); without `PASEO_CLI`, Paseo terminals and agent hooks resolve `@getpaseo/cli/bin/paseo` (`#!/usr/bin/env -S node`) and fail when global `node` is absent; starting Paseo without `PASEO_PASSWORD` (or with whitespace-only `PASEO_PASSWORD`, which upstream `.trim()` treats as empty) exposes unauthenticated daemon control; omitting `PASEO_RELAY_ENABLED` falls back to connecting to `relay.paseo.sh`; hardcoding `PASEO_HOME=/home/agent/.paseo` breaks `:rootless` `/root` conventions; a stale `paseo.pid` with `"pid": 1` from a `SIGKILL`ed no-`--init` run collides with `docker-init` under `init: true`.
    * **Rule:** Set `PASEO_HOME="${APP_HOME}/.paseo"` (pre-created mode `700`) and `PASEO_CLI="${APP_HOME}/.local/bin/paseo"`, install `@getpaseo/cli@${PASEO_VERSION:-latest}` (with defensive `ONNXRUNTIME_NODE_INSTALL=skip`) into `${APP_HOME}/.local/share/paseo-runtime` using an isolated `mise` Node 24 runtime, invoke the private `node` binary directly without prepending it to `PATH`, and call `normalize-root-ownership` in the same `RUN` layer. At runtime, resolve password via `PASEO_PASSWORD` → `/run/secrets/paseo_password` → auto-generated `0600` `${PASEO_HOME}/.generated-password` (reject empty/whitespace-only, unreadable secret, unwritable dir, or >72 UTF-8 bytes; never log plaintext), explicitly default `PASEO_RELAY_ENABLED=false`, and remove any stale `${PASEO_HOME}/paseo.pid` when no private `node` process is running in the container PID namespace. Outbound Paseo Hub connections operate independently of `PASEO_RELAY_ENABLED=false`, authenticate local `docker compose exec` CLI commands via `${PASEO_HOME}/local-credential` across all three password tiers, require `paseo hub permissions grant hub.execute` for remote runs, and are checked in CI via offline `paseo hub --help` and local-daemon `paseo hub status`.

22. **Official `paseo-relay` Runtime Hardening, Baked-In `COOKIE`, `amd64`-Only Caveat, Resource Bounds & Caddy Readiness (`docker-compose.yml`, `examples/paseo-relay/`)**
    * **Cause:** The upstream official `ghcr.io/getpaseo/paseo-relay` image runs as `root` with `HOME=/app` (fails under `read_only: true` because `config/runtime.exs` writes `*.runtime.sys.config` into `$RELEASE_TMP`, defaulting to `/app/tmp`), enables Erlang distribution (`epmd` on port `4369`) by default, ships a world-readable static `/app/releases/COOKIE` (`0644 root:root`) inside the public image (so switching to distributed mode without a custom `RELEASE_COOKIE` is a remote BEAM RCE hazard; we intentionally do not add a Compose entrypoint wrapper guard and instead rely on `RELEASE_DISTRIBUTION=none` + documentation), currently publishes `linux/amd64` only (ARM64 emulation via QEMU hits OTP 29 JIT dual-mapping segfaults without `ERL_FLAGS="+JMsingle true"`), and defaults to `50,000` WebSockets / `512 MiB` ingress budget.
    * **Rule:** Always harden `paseo-relay` and `paseo-relay-public` in Compose with `user: "10001:10001"`, `read_only: true`, `/tmp` `tmpfs` (`noexec,nosuid`), `HOME=/tmp`, `RELEASE_TMP=/tmp`, `RELEASE_DISTRIBUTION=none`, `ERL_CRASH_DUMP=/dev/null`, and bounded `PASEO_RELAY_ACCEPTORS`, `PASEO_RELAY_CONNECTIONS_PER_ACCEPTOR`, and `PASEO_RELAY_INGRESS_BUDGET_BYTES` (`>= 134217728` = `32 MiB * 4`). Do not override `RELEASE_COOKIE` with a static placeholder; document that enabling clustering (`RELEASE_DISTRIBUTION=name|sname`) requires setting a high-entropy `RELEASE_COOKIE`, and that production deployments should pin `PASEO_RELAY_IMAGE` to `@sha256:<digest>`. In `examples/paseo-relay/`, block `/metrics` (`403`) in `0_handle` and strip `x-paseo-rerouted` / `x-reroute-target` in `1_handle`; when polling readiness through a shared `caddy-docker-proxy` `:80` listener in CI, always verify the `/ready` JSON body (`{"status":"ready"}`) rather than HTTP `200` status alone (Caddy returns an empty-body `200` for unmatched `Host` headers before reloading new site labels, while BEAM is still booting on port `4000`).

---

## 3. Common Development, Build & Verification Commands

### 3.1 Local Initialization & Startup

```bash
# 1. Initialize .env (leave all *_IMAGE vars commented out for local builds to use *:local)
cp .env.example .env

# 2. Pre-create persistent host directories and align ownership with PUID:PGID (rootful Docker)
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,ssh,multica,multica-workspaces,orca,paseo}
sudo chown -R 1000:1000 data

# 3. Validate syntax, build, and start
docker compose config --quiet
docker compose up -d --build

# Optional: build and start orchestrator sub-images / local relay (chained via additional_contexts)
docker compose --profile multica up -d --build
docker compose --profile orca up -d --build
docker compose --profile paseo up -d --build
docker compose --profile paseo-relay up -d

# Rootless Docker: skip the chown above and use standalone docker-compose.rootless.yml
docker compose -f docker-compose.rootless.yml up -d --build
./scripts/rootless-fix-data-ownership.sh   # only if ./data was previously written by container UID 1000 (stop the stack first)
```

### 3.2 Switching to Prebuilt GHCR Images

Uncomment and set `AGENT_IMAGE`, `MULTICA_IMAGE`, `ORCA_IMAGE`, `PASEO_IMAGE`, and `MOLI_IMAGE` (or `AGENT_ROOTLESS_IMAGE`, `MULTICA_ROOTLESS_IMAGE`, `ORCA_ROOTLESS_IMAGE`, `PASEO_ROOTLESS_IMAGE`, and `MOLI_IMAGE` for Rootless Docker) in `.env` — and optionally pin `PASEO_RELAY_IMAGE` to an immutable upstream `ghcr.io/getpaseo/paseo-relay@sha256:<digest>` — then run:

```bash
docker compose pull
docker compose up -d --no-build
# Rootless Docker:
docker compose -f docker-compose.rootless.yml pull
docker compose -f docker-compose.rootless.yml up -d --no-build
```

### 3.3 Post-Change Verification Checklist

```bash
# 1. Validate Compose and Dockerfile syntax
docker compose --profile multica --profile orca --profile paseo --profile paseo-relay config --quiet
docker compose -f docker-compose.rootless.yml --profile multica --profile orca --profile paseo --profile paseo-relay config --quiet
docker buildx build --check -f Dockerfile.agent .
docker buildx build --check --build-arg RUNTIME_MODE=rootless -f Dockerfile.agent .
docker buildx build --check -f Dockerfile.moli .

# 2. Check container status and CLI binaries (ensure no broken symlinks or permission errors)
docker compose ps
docker compose exec agent zsh -c 'agy --version; claude --version; codex --version; mise --version'

# 3. Zero-dependency internal moli CDP check (webSocketDebuggerUrl should point to 172.28.0.10)
docker compose exec agent curl -sf http://172.28.0.10:9222/json/version | jq .
docker compose exec agent curl -sf http://172.28.0.10:9222/status | jq .

# 4. Smoke-test moli page rendering (write outputs only to /tmp or stdout under read-only rootfs)
docker compose exec moli moli fetch --dump markdown --wait done https://example.com

# 5. Verify read-only rootfs and Distroless user via inspect (moli has no shell; a `touch /` test is impossible and meaningless)
docker inspect -f '{{.HostConfig.ReadonlyRootfs}} {{.Config.User}}' moli-browser   # expect: true 65532 (or nonroot)

# 6. Multica & Paseo one-shot CLI (explicit entrypoint, never --entrypoint "")
docker compose --profile multica run --rm --entrypoint multica multica-edge version
docker compose --profile paseo run --rm --no-deps --entrypoint paseo paseo-server --version
```

> Full end-to-end coverage (all 5 self-built images + official `ghcr.io/getpaseo/paseo-relay`, `examples/moli-standalone`, `examples/moli-public` and `examples/paseo-relay` behind a real `caddy-docker-proxy`, `--block-private-networks` enforcement against RFC1918 / loopback / `169.254.169.254` compared to a control `moli`, offline `paseo hub --help` and local-daemon `paseo hub status` checks [live external Paseo Hub enrollment is out of CI scope], live `paseo-server` ↔ `paseo-relay` handshake, and a separate real Rootless Docker job covering ownership, migration, resource limits, Claude/`IS_SANDBOX`, offline `paseo hub` checks, and live rootless `paseo-server` ↔ `paseo-relay` handshake) runs in GitHub Actions via `.github/workflows/functional-tests.yml`. When changing any Dockerfile, entrypoint, Compose file, script, or example, update `tests/run-functional-tests.sh` / `tests/run-rootless-tests.sh` and the README(s) (`README.md` + `README.zh-CN.md`) together, and only document behavior that the test suite verifies.

---

## 4. CI/CD Maintenance Standards (`.github/workflows/`)

* **Action Versions:** Pin to current major releases (`actions/checkout@v7`, `docker/setup-qemu-action@v4`, `docker/setup-buildx-action@v4`, `docker/login-action@v4`, `docker/build-push-action@v7`).
* **Pre-Publish Test Gate:** `build-images.yml` calls `functional-tests.yml` as Stage 0 (`workflow_call`); every Stage 1 job `needs: [functional-tests]` and proceeds only on `success` or `skipped` (manual `skip_tests` emergency toggle). Do not remove this gate.
* **Concurrency Groups:** `functional-tests.yml` must use `${{ github.workflow }}-functional-tests-${{ github.ref }}` so the push-triggered run and the `workflow_call` gate (where `github.workflow` is the caller's name) never cancel each other.
* **Functional Test Runner:** Use the default Docker driver (no `setup-buildx-action`) so Compose-built images land in the local image store; keep `timeout-minutes` ≥ 75 to tolerate a `moli` source-build fallback. `functional-tests.yml` has two jobs (`e2e-tests` rootful, `rootless-tests`); both gate publishing. Write key results to `$GITHUB_STEP_SUMMARY` (filtering Compose build noise) because the web log viewer truncates multi-MB build output.
* **GHCR Repository Association:** Every `build-push-action` job must include `org.opencontainers.image.source` and `org.opencontainers.image.revision` labels so Stage 2 jobs (`multica`, `orca`, `paseo`) can pull the Stage 1 `agent` base image using `GITHUB_TOKEN` even in private repositories.
* **Tagging Convention:**
  * `agent`: `core`, `full`, `latest` (alias of `full`), `core-rootless`, `full-rootless`, `rootless` (alias of `full-rootless`), and `<tag>-YYYYMMDD-<run>`.
  * `multica` / `orca` / `paseo`: `latest`, `YYYYMMDD-<run>`, `rootless`, `rootless-YYYYMMDD-<run>` (`custom` mode tags `<custom_tag>` and `<custom_tag>-YYYYMMDD-<run>`).
  * `moli`: `latest` and `YYYYMMDD-<run>` (shared across rootful and rootless; `paseo-relay` is pulled directly from upstream `ghcr.io/getpaseo/paseo-relay`).

---

## 5. In-Container Runtime Conventions (For Agents Operating Inside the Sandbox)

* **Workspace:** Project source lives under `/workspace` (host `./data/workspace`) and is pre-trusted by `mise`.
* **Language Runtimes:** Install Node.js, Python, Go, etc. on demand via `mise use <tool>@<ver>` or `mise install`. Runtimes persist in `${HOME}/.local/share/mise` (`/home/agent/.local/share/mise` in rootful, `/root/.local/share/mise` in rootless).
* **Browser Automation:** Prefer connecting to `$CDP_URL` (default `http://172.28.0.10:9222`) using CDP, WebDriver Classic, or WebDriver BiDi against the built-in `moli` service rather than downloading heavy Chromium binaries inside the agent container.
* **Persistent State Directories:** `${HOME}/{.gemini,.claude,.codex,.config/goose,.pi,.agents,.ssh,.multica,.config/orca,.paseo}` are bind-mounted to the host. Never install upgradeable application binaries inside these state directories. Git commit identity is configured via optional native env vars (`GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME`, `GIT_COMMITTER_EMAIL`) in `.env`.
* **Rootless Mode:** Under `docker-compose.rootless.yml` (`:rootless` images) you run as UID `0` with `HOME=/root` and without capabilities (`cap_drop: [ALL]`); `/root` and `/root/.local/bin` are natively owned by `0:0` and writable, while Claude Code still refuses `--dangerously-skip-permissions` unless `IS_SANDBOX=1` is set.