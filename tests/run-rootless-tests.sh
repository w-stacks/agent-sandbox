#!/usr/bin/env bash
# End-to-end functional tests for agent-sandbox under REAL Rootless Docker.
# CI ONLY: overwrites .env and tears down stacks against the active Rootless Docker daemon.
set -euo pipefail

if [ "${CI:-}" != "true" ]; then
    echo "[ABORT] tests/run-rootless-tests.sh is CI-only (it overwrites .env and runs 'docker compose down -v')." >&2
    exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

FIXTURE_CONTAINER="ci-rootless-http-fixture"
FIXTURE_MARKER="agent-sandbox-rootless-fixture-ok"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"
ALL_PROFILES=(--profile multica --profile orca --profile paseo --profile paseo-relay)

log() {
    printf '\n====================================================================\n[ROOTLESS TEST] %s\n====================================================================\n' "$1"
    summary "- ${1}"
}

fail() {
    printf '[FAIL] %s\n' "$1" >&2
    summary "" "**❌ FAIL:** ${1}"
    exit 1
}

# Write key results to the GitHub Actions job summary (run page). No-op outside GitHub Actions.
summary() {
    [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
    printf '%s\n' "$@" >> "${GITHUB_STEP_SUMMARY}"
}

summary_block() {
    # Drop docker compose build/progress noise (compose run may re-check cached builds) from summary blocks
    local body
    body="$(printf '%s\n' "${2}" | grep -vE '^ *(Image|Container|Network|Volume) |^#[0-9]+ |^$' || true)"
    summary "" "<details open><summary>${1}</summary>" "" '```text' "${body}" '```' "</details>" ""
}

rc_compose() {
    docker compose -f docker-compose.yml -f docker-compose.rootless.yml "$@"
}

cleanup() {
    local exit_code=$?
    set +e
    if [ "${exit_code}" -ne 0 ]; then
        echo "--- Diagnostic logs before cleanup ---"
        rc_compose "${ALL_PROFILES[@]}" ps -a
        for c in agent-workstation moli-browser orca-remote-server paseo-server paseo-relay "${FIXTURE_CONTAINER}"; do
            echo "--- ${c} ---"
            docker logs "${c}" 2>&1 | tail -n 50
        done
    fi
    docker rm -f "${FIXTURE_CONTAINER}" >/dev/null 2>&1
    rc_compose "${ALL_PROFILES[@]}" down -v --remove-orphans >/dev/null 2>&1
    exit "${exit_code}"
}
trap cleanup EXIT

# ==============================================================================
# Phase 1: Confirm Real Rootless Docker Daemon
# ==============================================================================
log "Phase 1: Verify Rootless Docker Daemon"

SEC_OPTS="$(docker info --format '{{.SecurityOptions}}')"
echo "SecurityOptions: ${SEC_OPTS}"
printf '%s' "${SEC_OPTS}" | grep -q "rootless" \
    || fail "Active Docker daemon is NOT running in rootless mode (DOCKER_HOST=${DOCKER_HOST:-unset})"
echo "[OK] Confirmed Rootless Docker (host user=${HOST_UID}:${HOST_GID})"

# Generate deterministic CI .env (full preset)
cat > .env <<'EOF'
CUSTOM_HOSTNAME=agent-rootless-01
PUID=1000
PGID=1000
INSTALL_BUILD_TOOLS=false
INSTALL_ANTIGRAVITY=true
INSTALL_CLAUDE=true
INSTALL_CODEX=true
INSTALL_GOOSE=true
INSTALL_PI=true
MULTICA_SERVER_URL=https://api.multica.ai
MULTICA_WORKSPACE_SLUG=
ORCA_HOST_BIND=127.0.0.1
ORCA_PORT=6768
ORCA_PAIRING_ADDRESS=127.0.0.1
ORCA_MOBILE_PAIRING=false
PASEO_HOST_BIND=127.0.0.1
PASEO_PORT=6767
PASEO_WEB_UI_ENABLED=true
PASEO_HOSTNAMES=
PASEO_RELAY_ENABLED=false
PASEO_RELAY_ENDPOINT=
PASEO_RELAY_USE_TLS=
PASEO_RELAY_PUBLIC_ENDPOINT=
PASEO_RELAY_PUBLIC_USE_TLS=
PASEO_RELAY_HOST_BIND=127.0.0.1
PASEO_RELAY_PORT=4000
PASEO_RELAY_ACCEPTORS=10
PASEO_RELAY_CONNECTIONS_PER_ACCEPTOR=100
PASEO_RELAY_INGRESS_BUDGET_BYTES=134217728
PASEO_RELAY_CPUS=0.5
PASEO_RELAY_MEMORY=512M
AGENT_CPUS=2.0
AGENT_MEMORY=4G
MOLI_CPUS=1.0
MOLI_MEMORY=1G
CDP_URL=http://172.28.0.10:9222
EOF

rc_compose "${ALL_PROFILES[@]}" config --quiet

# ==============================================================================
# Phase 2: Create Host Data Dirs WITHOUT sudo chown & Build All 6 Images
# ==============================================================================
log "Phase 2: Create Data Dirs (no sudo) & Build All 6 Images"

mkdir -p data/workspace data/mise data/mise-cache \
    data/state/gemini data/state/claude data/state/codex data/state/goose \
    data/state/pi data/state/agents data/state/multica \
    data/state/multica-workspaces data/state/orca data/state/paseo

rc_compose "${ALL_PROFILES[@]}" build
echo "[OK] All 6 images built under Rootless Docker"

# ==============================================================================
# Phase 2b: Legacy Data Migration & Missing-Override Detection
#   Reproduce the original problem (container UID 1000 -> host subuid), verify warnings,
#   then verify scripts/rootless-fix-data-ownership.sh restores host-user ownership.
# ==============================================================================
log "Phase 2b: Legacy Data Migration & Missing-Override Detection"

# Simulate legacy data previously written by container UID 1000 (host subuid) under Rootless Docker
docker run --rm --network none -v "${ROOT_DIR}/data:/data" busybox:1.37 chown -hR 1000:1000 /data
LEGACY_OWNER="$(stat -c '%u' data/workspace)"
[ "${LEGACY_OWNER}" != "${HOST_UID}" ] || fail "Legacy simulation failed: data/workspace still owned by host user"
echo "Legacy data owner on host: ${LEGACY_OWNER} (host user is ${HOST_UID})"

# Without the override: container runs as UID 1000 -> must warn about the missing rootless override
set +e
NO_OVERRIDE_OUT="$(docker compose run --rm --no-deps -T agent sh -c '
    echo legacy > /workspace/legacy.txt
    mkdir -p "${HOME}/.gemini/legacy" && echo legacy > "${HOME}/.gemini/legacy/state.txt"
' 2>&1)"
NO_OVERRIDE_RC=$?
set -e
echo "${NO_OVERRIDE_OUT}"
[ "${NO_OVERRIDE_RC}" -eq 0 ] || fail "Legacy (no-override) run failed unexpectedly"
printf '%s' "${NO_OVERRIDE_OUT}" | grep -q "inside a user namespace (Rootless Docker or userns-remap)" \
    || fail "Missing-override warning was not printed under Rootless Docker"
[ "$(stat -c '%u' data/workspace/legacy.txt)" != "${HOST_UID}" ] \
    || fail "Expected legacy file to be owned by a host subuid (original problem not reproduced)"
echo "[OK] Original ownership mismatch reproduced and missing-override warning printed"

# With the override but before migration: UID 0 (no CAP_DAC_OVERRIDE) must warn and be unable to write legacy files
set +e
PRE_MIGRATE_OUT="$(rc_compose run --rm --no-deps -T agent sh -c 'echo new >> /workspace/legacy.txt' 2>&1)"
PRE_MIGRATE_RC=$?
set -e
echo "${PRE_MIGRATE_OUT}"
[ "${PRE_MIGRATE_RC}" -ne 0 ] || fail "UID 0 should not be able to write subuid-owned legacy files before migration"
printf '%s' "${PRE_MIGRATE_OUT}" | grep -q "Persistent mount ownership mismatch detected" \
    || fail "Ownership mismatch warning was not printed before migration"
printf '%s' "${PRE_MIGRATE_OUT}" | grep -q "scripts/rootless-fix-data-ownership.sh" \
    || fail "Ownership warning did not point to the migration script"
echo "[OK] Pre-migration ownership warning printed with migration guidance"

# Run the migration script and verify everything is owned by the host user
bash scripts/rootless-fix-data-ownership.sh
LEFTOVER="$(find data \( ! -uid "${HOST_UID}" -o ! -gid "${HOST_GID}" \) -print -quit)"
test -z "${LEFTOVER}" || fail "Files still not owned by host user after migration: ${LEFTOVER}"

POST_MIGRATE_OUT="$(rc_compose run --rm --no-deps -T agent sh -c '
    echo migrated >> /workspace/legacy.txt
    echo migrated >> "${HOME}/.gemini/legacy/state.txt"
' 2>&1)"
echo "${POST_MIGRATE_OUT}"
if printf '%s' "${POST_MIGRATE_OUT}" | grep -q "\[agent-sandbox\] WARN"; then
    fail "Warnings still printed after migration"
fi
echo "host edit after migration" >> data/workspace/legacy.txt
grep -q "migrated" data/workspace/legacy.txt
grep -q "migrated" data/state/gemini/legacy/state.txt
rm -rf data/workspace/legacy.txt data/state/gemini/legacy
echo "[OK] Migration script restored host-user ownership; container and host can both write without sudo"

# ==============================================================================
# Phase 3: Agent + Distroless moli Startup, Bidirectional File Ownership & CLIs
# ==============================================================================
log "Phase 3: Bidirectional File Ownership, zsh & All 5 CLIs under Rootless Docker"

rc_compose up -d agent moli

# Wait for Distroless moli CDP endpoint from inside agent
MOLI_READY=false
for _ in $(seq 1 45); do
    if rc_compose exec -T agent curl -sf http://172.28.0.10:9222/json/version >/dev/null 2>&1; then
        MOLI_READY=true
        break
    fi
    sleep 1
done
test "${MOLI_READY}" = "true" || fail "Distroless moli did not become reachable from agent under Rootless Docker"

# Resource limits (deploy.resources.limits) must actually be enforced under Rootless Docker
# (requires cgroup v2 controller delegation to the user session; see workflow setup step)
CG_LIMITS="$(rc_compose exec -T agent sh -c 'echo "memory.max=$(cat /sys/fs/cgroup/memory.max)"; echo "cpu.max=$(cat /sys/fs/cgroup/cpu.max)"' 2>&1 || true)"
echo "${CG_LIMITS}"
summary_block "agent cgroup limits under Rootless Docker (AGENT_MEMORY=4G, AGENT_CPUS=2.0)" "${CG_LIMITS}"
printf '%s' "${CG_LIMITS}" | grep -q "^memory.max=4294967296$" \
    || fail "AGENT_MEMORY=4G is not enforced under Rootless Docker (expected memory.max=4294967296)"
printf '%s' "${CG_LIMITS}" | grep -q "^cpu.max=200000 100000$" \
    || fail "AGENT_CPUS=2.0 is not enforced under Rootless Docker (expected cpu.max=200000 100000)"
echo "[OK] cpus/memory limits are enforced under Rootless Docker"

# Verify Distroless moli invariants
test "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' moli-browser)" = "true" \
    || fail "moli-browser must have read-only rootfs"
if docker exec moli-browser /bin/sh -c true >/dev/null 2>&1; then
    fail "moli-browser must not contain /bin/sh (Distroless)"
fi

# Verify UID 0 inside user namespace maps to host user, HOME=/home/agent, zsh + CLIs work with cap_drop: ALL
ZSH_OUT="$(rc_compose exec -T agent zsh -i -c '
    set -euo pipefail
    test "$(id -u)" = "0"
    test "$(id -g)" = "0"
    test "${HOME}" = "/home/agent"
    cat /proc/self/uid_map
    touch "${HOME}/.zsh_history"
    mkdir -p "${HOME}/.local/state/mise"
    mise --version
    agy --version
    test -f "${HOME}/.gemini/antigravity-cli/settings.json"
    claude --version
    test -L "${HOME}/.codex/packages"
    codex --version
    goose --version
    pi --version
    echo "hello from container" > /workspace/from-container.txt
    git -C /workspace init -q
    git -C /workspace config user.name "CI"
    git -C /workspace config user.email "ci@example.com"
    git -C /workspace add from-container.txt
    git -C /workspace commit -q -m "container commit"
' 2>&1)"
echo "${ZSH_OUT}"
if printf '%s' "${ZSH_OUT}" | grep -qi "Insecure completion-dependent directories"; then
    fail "oh-my-zsh emitted compfix warning under Rootless UID 0"
fi
if printf '%s' "${ZSH_OUT}" | grep -qiE "permission denied|\[agent-sandbox\] WARN"; then
    fail "zsh startup under Rootless UID 0 emitted permission errors or ownership warnings"
fi
echo "[OK] zsh, oh-my-zsh, mise, and all 5 CLIs work under Rootless UID 0 with cap_drop: ALL"

# Claude Code under Rootless UID 0: auto-updater disabled; root restriction applies by default and
# is lifted only with the opt-in IS_SANDBOX=1. Checked in agent and multica-edge (the daemon's
# claude child processes inherit the container environment).
# Usage: claude_run <service> [extra compose run args...] -- <entrypoint> [args...]
# Uses an explicit --entrypoint binary (never --entrypoint "", see AGENTS.md #12).
claude_run() {
    local svc="$1"
    shift
    local extra=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        extra+=("$1")
        shift
    done
    shift
    local ep="$1"
    shift
    local profile_args=()
    case "${svc}" in
        multica-edge) profile_args=(--profile multica) ;;
        paseo-server) profile_args=(--profile paseo) ;;
    esac
    rc_compose "${profile_args[@]}" run --rm --no-deps -T "${extra[@]}" --entrypoint "${ep}" "${svc}" "$@"
}

check_claude_root_mode() {
    local svc="$1"
    local out_default autoupd
    autoupd="$(claude_run "${svc}" -- printenv DISABLE_AUTOUPDATER 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
    test "${autoupd}" = "1" || fail "${svc}: DISABLE_AUTOUPDATER should be 1 under docker-compose.rootless.yml (got '${autoupd}')"

    out_default="$(claude_run "${svc}" -- sh -c 'timeout 60 claude -p ping --dangerously-skip-permissions </dev/null' 2>&1 || true)"
    echo "--- ${svc}: claude --dangerously-skip-permissions as UID 0 (default) ---"
    printf '%s\n' "${out_default}" | tail -n 5
    summary_block "${svc}: claude --dangerously-skip-permissions as UID 0 (default)" "$(printf '%s\n' "${out_default}" | tail -n 10)"
    printf '%s' "${out_default}" | grep -q "cannot be used with root/sudo privileges" \
        || fail "${svc}: expected Claude Code root restriction without IS_SANDBOX"
    echo "[OK] ${svc}: auto-updater disabled and root restriction active by default"
}

check_claude_sandbox_optin() {
    local svc="$1"
    local out
    out="$(claude_run "${svc}" -e IS_SANDBOX=1 -- sh -c 'timeout 60 claude -p ping --dangerously-skip-permissions </dev/null' 2>&1 || true)"
    echo "--- ${svc}: claude --dangerously-skip-permissions as UID 0 with IS_SANDBOX=1 ---"
    printf '%s\n' "${out}" | tail -n 5
    summary_block "${svc}: claude --dangerously-skip-permissions as UID 0 with IS_SANDBOX=1" "$(printf '%s\n' "${out}" | tail -n 10)"
    if printf '%s' "${out}" | grep -q "cannot be used with root/sudo privileges"; then
        fail "${svc}: IS_SANDBOX=1 did not lift the Claude Code root restriction"
    fi
    echo "[OK] ${svc}: IS_SANDBOX=1 lifts the root restriction"
}

check_claude_root_mode agent
check_claude_sandbox_optin agent
check_claude_root_mode multica-edge
check_claude_sandbox_optin multica-edge
check_claude_root_mode paseo-server
check_claude_sandbox_optin paseo-server

# Through the real entrypoint, the opt-in must be announced
NOTICE_OUT="$(rc_compose run --rm --no-deps -T -e IS_SANDBOX=1 agent true 2>&1 || true)"
printf '%s' "${NOTICE_OUT}" | grep -q "IS_SANDBOX=1 is set" \
    || { echo "${NOTICE_OUT}"; fail "entrypoint did not print the IS_SANDBOX notice under Rootless UID 0"; }
echo "[OK] entrypoint announces IS_SANDBOX=1 opt-in"

# Verify exact host ownership & direct host operations WITHOUT sudo
OWNER_WS="$(stat -c '%u:%g' data/workspace/from-container.txt)"
test "${OWNER_WS}" = "${HOST_UID}:${HOST_GID}" \
    || fail "Container-created workspace file owner ${OWNER_WS} != host user ${HOST_UID}:${HOST_GID}"

OWNER_AGY="$(stat -c '%u:%g' data/state/gemini/antigravity-cli/settings.json)"
test "${OWNER_AGY}" = "${HOST_UID}:${HOST_GID}" \
    || fail "Container-created state file owner ${OWNER_AGY} != host user ${HOST_UID}:${HOST_GID}"

# Direct host edit, git status (no dubious ownership), host create, container edit, host delete — ZERO sudo
echo "appended from host" >> data/workspace/from-container.txt
git -C data/workspace status --short
echo "hello from host" > data/workspace/from-host.txt

rc_compose exec -T agent sh -c '
    set -euo pipefail
    grep -q "appended from host" /workspace/from-container.txt
    grep -q "hello from host" /workspace/from-host.txt
    echo "appended from container" >> /workspace/from-host.txt
'

grep -q "appended from container" data/workspace/from-host.txt
rm -f data/workspace/from-container.txt data/workspace/from-host.txt
rm -rf data/workspace/.git
echo "[OK] Bidirectional host <-> container file read/write/git/delete succeeded with identical ownership (${HOST_UID}:${HOST_GID})"

# Verify Distroless moli fetch under Rootless Docker
MAIN_NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' moli-browser | xargs)"
docker run -d --name "${FIXTURE_CONTAINER}" --network "${MAIN_NET}" \
    --read-only --tmpfs /www --cap-drop ALL --security-opt no-new-privileges:true \
    busybox:1.37 sh -c "echo '<html><body><h1>${FIXTURE_MARKER}</h1></body></html>' > /www/index.html && exec httpd -f -p 8080 -h /www"

FETCH_OK=false
for _ in 1 2 3 4 5; do
    if FETCH_OUT="$(rc_compose exec -T moli /usr/local/bin/moli fetch --dump markdown --wait done "http://${FIXTURE_CONTAINER}:8080/" 2>&1)" \
        && printf '%s' "${FETCH_OUT}" | grep -q "${FIXTURE_MARKER}"; then
        FETCH_OK=true
        break
    fi
    sleep 2
done
test "${FETCH_OK}" = "true" || { echo "${FETCH_OUT:-}"; fail "Distroless moli fetch failed under Rootless Docker"; }
docker rm -f "${FIXTURE_CONTAINER}" >/dev/null
echo "[OK] Distroless moli fetch verified under Rootless Docker"

# ==============================================================================
# Phase 4: Multica Edge & Orca Server under Rootless Docker
# ==============================================================================
log "Phase 4: Multica Edge & Orca Server under Rootless Docker"

rc_compose --profile multica run --rm -T --entrypoint multica multica-edge version

set +e
# NOTE: `timeout` cannot execute shell functions (rc_compose), so call the docker binary directly
MULTICA_OUT="$(timeout 120 docker compose -f docker-compose.yml -f docker-compose.rootless.yml \
    --profile multica run --rm -T multica-edge 2>&1)"
MULTICA_RC=$?
set -e
echo "${MULTICA_OUT}"
summary_block "multica-edge unauthenticated startup under Rootless Docker (rc=${MULTICA_RC})" "${MULTICA_OUT}"
[ "${MULTICA_RC}" -ne 124 ] || fail "Unauthenticated multica-edge hung instead of exiting under Rootless Docker"
[ "${MULTICA_RC}" -ne 127 ] || fail "multica-edge test command not found (rc=127); test harness error"
[ "${MULTICA_RC}" -ne 0 ] || fail "Unauthenticated multica-edge should exit non-zero"
printf '%s' "${MULTICA_OUT}" | grep -q "Multica CLI is not authenticated" \
    || fail "Unauthenticated multica-edge under Rootless Docker did not print login guidance (may have been blocked by uid_map guard)"
if printf '%s' "${MULTICA_OUT}" | grep -q "Refusing to start as UID 0"; then
    fail "uid_map guard wrongly refused multica-edge under Rootless Docker"
fi
echo "[OK] multica-edge passed uid_map guard and printed login guidance under Rootless Docker"

rc_compose --profile orca run --rm -T --entrypoint orca-ide orca-server --version
rc_compose --profile orca up -d orca-server
ORCA_READY=false
for _ in $(seq 1 30); do
    if rc_compose logs orca-server 2>&1 | grep -qiE "pair|listening|6768"; then
        ORCA_READY=true
        break
    fi
    sleep 1
done
rc_compose logs orca-server | tail -n 20
test "${ORCA_READY}" = "true" || fail "orca-server did not log startup/pairing output under Rootless Docker"

# Verify any files written by orca-server under ./data/state/orca belong to host user (no sudo needed to read/delete)
BAD_OWNERS="$(find data/state/orca -mindepth 1 \( ! -uid "${HOST_UID}" -o ! -gid "${HOST_GID}" \) 2>/dev/null || true)"
test -z "${BAD_OWNERS}" || fail "Found orca state files not owned by host user ${HOST_UID}:${HOST_GID}: ${BAD_OWNERS}"
echo "[OK] orca-server verified under Rootless Docker with matching host ownership"

# ==============================================================================
# Phase 5: Paseo Server & Paseo Relay under Rootless Docker
# ==============================================================================
log "Phase 5: Paseo Server & Paseo Relay under Rootless Docker"

rc_compose --profile paseo run --rm -T --no-deps --entrypoint paseo paseo-server --version
rc_compose --profile paseo up -d paseo-server

PASEO_READY=false
for _ in $(seq 1 45); do
    if curl -sf http://127.0.0.1:6767/api/health >/dev/null 2>&1; then
        PASEO_READY=true
        break
    fi
    sleep 1
done
test "${PASEO_READY}" = "true" || fail "paseo-server did not become healthy under Rootless Docker"

GEN_PW_FILE="data/state/paseo/.generated-password"
test -f "${GEN_PW_FILE}" || fail "paseo-server did not create ${GEN_PW_FILE} under Rootless Docker"
test "$(stat -c '%a' "${GEN_PW_FILE}")" = "600" \
    || fail "${GEN_PW_FILE} mode expected 600 under Rootless Docker"
test "$(stat -c '%u:%g' "${GEN_PW_FILE}")" = "${HOST_UID}:${HOST_GID}" \
    || fail "${GEN_PW_FILE} owner does not match host user ${HOST_UID}:${HOST_GID}"

GEN_PW="$(tr -d '\r\n' < "${GEN_PW_FILE}")"
test -n "${GEN_PW}" || fail "${GEN_PW_FILE} is empty"
curl -sf -H "Authorization: Bearer ${GEN_PW}" http://127.0.0.1:6767/api/status \
    | jq -e '.passwordConfigured == true' >/dev/null \
    || fail "paseo-server /api/status auth failed with host-read generated password under Rootless Docker"

BAD_PASEO_OWNERS="$(find data/state/paseo -mindepth 1 \( ! -uid "${HOST_UID}" -o ! -gid "${HOST_GID}" \) 2>/dev/null || true)"
test -z "${BAD_PASEO_OWNERS}" \
    || fail "Found paseo state files not owned by host user ${HOST_UID}:${HOST_GID}: ${BAD_PASEO_OWNERS}"
echo "[OK] paseo-server verified under Rootless Docker with matching host ownership"

# Verify paseo-relay runs cleanly under Rootless Docker without needing any UID 0 override
rc_compose --profile paseo-relay up -d paseo-relay
RELAY_READY=false
for _ in $(seq 1 45); do
    if [ "$(curl -sf http://127.0.0.1:4000/health 2>/dev/null || true)" = '{"status":"ok"}' ]; then
        RELAY_READY=true
        break
    fi
    sleep 1
done
test "${RELAY_READY}" = "true" || fail "paseo-relay did not become healthy under Rootless Docker"
test "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' paseo-relay)" = "true" \
    || fail "paseo-relay must have read-only rootfs under Rootless Docker"
echo "[OK] paseo-relay verified under Rootless Docker (read-only rootfs, no UID 0 override needed)"

log "ALL ROOTLESS DOCKER FUNCTIONAL TESTS PASSED!"
