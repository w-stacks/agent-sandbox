#!/usr/bin/env bash
# End-to-end functional tests for agent-sandbox :rootless images under REAL Rootless Docker.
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
ROOTFUL_WARN_IMAGE="agent-workstation:rootful-warn-test"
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
    docker compose -f docker-compose.rootless.yml "$@"
}

# `docker compose run` may print build/progress lines (e.g. "#22 DONE 0.0s") to stdout before the
# container output, so never parse values with `tail -n 1`. Emit `VAL=<value>` inside the container
# and extract it with this helper instead (empty values stay distinguishable from noise).
extract_val() {
    tr -d '\r' | sed -n 's/^VAL=//p' | tail -n 1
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
    docker image rm -f "${ROOTFUL_WARN_IMAGE}" >/dev/null 2>&1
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

rc_compose config --quiet
rc_compose "${ALL_PROFILES[@]}" config --quiet

# ==============================================================================
# Phase 2: Create Host Data Dirs WITHOUT sudo chown, Build All 5 Rootless Images & Pull Official Relay
# ==============================================================================
log "Phase 2: Create Data Dirs (no sudo), Build All 5 Rootless Stack Images & Pull Official paseo-relay"

mkdir -p data/workspace data/mise data/mise-cache \
    data/state/gemini data/state/claude data/state/codex data/state/goose \
    data/state/pi data/state/agents data/state/ssh data/state/multica \
    data/state/multica-workspaces data/state/orca data/state/paseo
chmod 775 data/state/ssh

rc_compose "${ALL_PROFILES[@]}" build
rc_compose --profile paseo-relay pull paseo-relay
echo "[OK] All 5 images built (:rootless-local + moli) and official paseo-relay pulled under Rootless Docker"

# ==============================================================================
# Phase 2b: Legacy Data Migration, Rootful-Image Warning & Codex Symlink Migration
#   Reproduce the original problem (container UID 1000 -> host subuid), verify warnings,
#   verify stale /home/agent codex symlink migration to /root, and verify migration script.
# ==============================================================================
log "Phase 2b: Legacy Data Migration, Rootful-Image Warning & Codex Symlink Migration"

# Build a lightweight rootful image (reuses base-common cache) to verify the userns warning
docker build \
    --build-arg RUNTIME_MODE=rootful \
    --build-arg INSTALL_ANTIGRAVITY=false \
    -t "${ROOTFUL_WARN_IMAGE}" \
    -f Dockerfile.agent .

# Simulate legacy data previously written by container UID 1000 (host subuid) under Rootless Docker,
# plus a legacy Codex symlink and a legacy absolute-path reference pointing to the old /home/agent path
ln -s /home/agent/.local/share/codex/packages data/state/codex/packages
mkdir -p data/state/multica-workspaces/legacy-ws
echo legacy-ws-ok > data/state/multica-workspaces/legacy-ws/marker.txt
ln -s /home/agent/multica_workspaces_container/legacy-ws data/state/multica/legacy-ws-link
echo "legacy-ssh-ok" > data/state/ssh/legacy_known_hosts
echo "legacy-paseo-ok" > data/state/paseo/legacy-marker.txt
docker run --rm --network none -v "${ROOT_DIR}/data:/data" busybox:1.37 chown -hR 1000:1000 /data
LEGACY_OWNER="$(stat -c '%u' data/workspace)"
[ "${LEGACY_OWNER}" != "${HOST_UID}" ] || fail "Legacy simulation failed: data/workspace still owned by host user"
echo "Legacy data owner on host: ${LEGACY_OWNER} (host user is ${HOST_UID})"

# Running the rootful UID 1000 image under Rootless Docker must warn to use docker-compose.rootless.yml
set +e
ROOTFUL_ON_ROOTLESS_OUT="$(docker run --rm --network none \
    -v "${ROOT_DIR}/data/workspace:/workspace" \
    -v "${ROOT_DIR}/data/state/gemini:/home/agent/.gemini" \
    "${ROOTFUL_WARN_IMAGE}" sh -c '
        echo legacy > /workspace/legacy.txt
        mkdir -p "${HOME}/.gemini/legacy" && echo legacy > "${HOME}/.gemini/legacy/state.txt"
    ' 2>&1)"
ROOTFUL_ON_ROOTLESS_RC=$?
set -e
echo "${ROOTFUL_ON_ROOTLESS_OUT}"
[ "${ROOTFUL_ON_ROOTLESS_RC}" -eq 0 ] || fail "Legacy rootful-image run failed unexpectedly"
printf '%s' "${ROOTFUL_ON_ROOTLESS_OUT}" | grep -q "inside a user namespace (Rootless Docker or userns-remap)" \
    || fail "Missing-rootless-image warning was not printed under Rootless Docker"
printf '%s' "${ROOTFUL_ON_ROOTLESS_OUT}" | grep -q "docker compose -f docker-compose.rootless.yml up -d" \
    || fail "Warning did not point to standalone docker-compose.rootless.yml"
[ "$(stat -c '%u' data/workspace/legacy.txt)" != "${HOST_UID}" ] \
    || fail "Expected legacy file to be owned by a host subuid (original problem not reproduced)"
echo "[OK] Original ownership mismatch reproduced and rootful-on-rootless warning printed"

# With :rootless image before migration: UID 0 (no CAP_DAC_OVERRIDE) must warn and be unable to write legacy files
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

# Run the migration script and verify everything is owned by the host user (including symlink itself)
bash scripts/rootless-fix-data-ownership.sh
LEFTOVER="$(find data \( ! -uid "${HOST_UID}" -o ! -gid "${HOST_GID}" \) -print -quit)"
test -z "${LEFTOVER}" || fail "Files still not owned by host user after migration: ${LEFTOVER}"

POST_MIGRATE_OUT="$(rc_compose run --rm --no-deps -T agent sh -c '
    set -euo pipefail
    echo migrated >> /workspace/legacy.txt
    echo migrated >> "${HOME}/.gemini/legacy/state.txt"
    test "$(stat -c "%a" "${HOME}/.ssh")" = "700"
    test -f "${HOME}/.ssh/legacy_known_hosts"
    test "$(readlink "${HOME}/.codex/packages")" = "/root/.local/share/codex/packages"
' 2>&1)"
# Legacy absolute /home/agent/... references must still resolve inside the :rootless multica image
LEGACY_PATH_OUT="$(rc_compose --profile multica run --rm --no-deps -T --entrypoint sh multica-edge \
    -c 'echo "VAL=$(cat /root/.multica/legacy-ws-link/marker.txt 2>&1)"' 2>/dev/null | extract_val || true)"
test "${LEGACY_PATH_OUT}" = "legacy-ws-ok" \
    || fail "Legacy /home/agent absolute path did not resolve via the /home/agent -> /root compat symlink (got '${LEGACY_PATH_OUT}')"
LEGACY_PASEO_OUT="$(rc_compose --profile paseo run --rm --no-deps -T --entrypoint sh paseo-server \
    -c 'echo "VAL=$(cat /home/agent/.paseo/legacy-marker.txt 2>&1)"' 2>/dev/null | extract_val || true)"
test "${LEGACY_PASEO_OUT}" = "legacy-paseo-ok" \
    || fail "Legacy /home/agent/.paseo path did not resolve via compat symlink in :rootless paseo-server (got '${LEGACY_PASEO_OUT}')"
rm -rf data/state/multica/legacy-ws-link data/state/multica-workspaces/legacy-ws data/state/ssh/legacy_known_hosts data/state/paseo/legacy-marker.txt
echo "${POST_MIGRATE_OUT}"
if printf '%s' "${POST_MIGRATE_OUT}" | grep -q "\[agent-sandbox\] WARN"; then
    fail "Warnings still printed after migration"
fi
echo "host edit after migration" >> data/workspace/legacy.txt
grep -q "migrated" data/workspace/legacy.txt
grep -q "migrated" data/state/gemini/legacy/state.txt
rm -rf data/workspace/legacy.txt data/state/gemini/legacy
echo "[OK] Migration script restored host-user ownership and migrated stale /home/agent codex symlink to /root"

# ==============================================================================
# Phase 3: Agent (:rootless /root) + Distroless moli, Native Writeability & CLIs
# ==============================================================================
log "Phase 3: /root Native Writeability, Bidirectional Ownership, zsh & All 5 CLIs"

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

# Verify UID 0 inside user namespace, standard /root home, full native writeability under cap_drop: ALL,
# clean zsh startup without ZSH_DISABLE_COMPFIX, and all 5 Coding Agent CLIs
ZSH_OUT="$(rc_compose exec -T agent zsh -i -c '
    set -euo pipefail
    test "$(id -u)" = "0"
    test "$(id -g)" = "0"
    test "${HOME}" = "/root"
    test -z "${ZSH_DISABLE_COMPFIX:-}"
    getent passwd root | grep -q ":/root:/usr/bin/zsh$"
    cat /proc/self/uid_map

    # /home/agent compatibility symlink: legacy absolute paths resolve to the mounted /root/... dirs
    test -L /home/agent
    test "$(readlink /home/agent)" = "/root"
    test "$(cd /home/agent/.gemini && pwd -P)" = "/root/.gemini"
    test -f /home/agent/.gemini/antigravity-cli/settings.json

    # Native 0:0 ownership & full writeability of /root and ~/.local/bin under cap_drop: ALL
    for p in /root /root/.local /root/.local/bin /root/.local/share /root/.config /root/.oh-my-zsh /root/.zshrc; do
        test "$(stat -c "%u:%g" "${p}")" = "0:0"
    done
    printf "#!/bin/sh\necho custom-tool-ok\n" > /root/.local/bin/custom-tool-test
    chmod +x /root/.local/bin/custom-tool-test
    test "$(custom-tool-test)" = "custom-tool-ok"
    mkdir -p /root/.local/share/custom-service /root/.config/custom-service
    echo ok > /root/.local/share/custom-service/state.txt
    echo ok > /root/.config/custom-service/config.toml
    rm -rf /root/.local/bin/custom-tool-test /root/.local/share/custom-service /root/.config/custom-service

    touch "${HOME}/.zsh_history"
    mkdir -p "${HOME}/.local/state/mise"
    mise --version
    agy --version
    test -f "/root/.gemini/antigravity-cli/settings.json"
    claude --version
    test "$(readlink /root/.codex/packages)" = "/root/.local/share/codex/packages"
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
    fail "oh-my-zsh emitted compfix warning in :rootless image"
fi
if printf '%s' "${ZSH_OUT}" | grep -qiE "permission denied|\[agent-sandbox\] WARN"; then
    fail "zsh startup or /root writeability test emitted permission errors or ownership warnings"
fi
echo "[OK] /root native writeability, zsh (without ZSH_DISABLE_COMPFIX), mise, and all 5 CLIs verified under cap_drop: ALL"

# Claude Code under :rootless UID 0: DISABLE_AUTOUPDATER is no longer forced (since /root/.local is 0:0 writable);
# root restriction applies by default and is lifted only with the opt-in IS_SANDBOX=1.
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
    local autoupd_raw
    autoupd_raw="$(claude_run "${svc}" -- sh -c 'echo "VAL=${DISABLE_AUTOUPDATER:-}"' 2>/dev/null | tr -d '\r' || true)"
    printf '%s\n' "${autoupd_raw}" | grep -q '^VAL=' \
        || { echo "${autoupd_raw}"; fail "${svc}: could not read DISABLE_AUTOUPDATER from container"; }
    autoupd="$(printf '%s\n' "${autoupd_raw}" | extract_val)"
    test -z "${autoupd}" || fail "${svc}: DISABLE_AUTOUPDATER should not be forced in :rootless (got '${autoupd}')"

    out_default="$(claude_run "${svc}" -- sh -c 'timeout 60 claude -p ping --dangerously-skip-permissions </dev/null' 2>&1 || true)"
    echo "--- ${svc}: claude --dangerously-skip-permissions as UID 0 (default) ---"
    printf '%s\n' "${out_default}" | tail -n 5
    summary_block "${svc}: claude --dangerously-skip-permissions as UID 0 (default)" "$(printf '%s\n' "${out_default}" | tail -n 10)"
    printf '%s' "${out_default}" | grep -q "cannot be used with root/sudo privileges" \
        || fail "${svc}: expected Claude Code root restriction without IS_SANDBOX"
    echo "[OK] ${svc}: DISABLE_AUTOUPDATER not forced and root restriction active by default"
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

# Verify ~/.ssh persistence, host-user ownership, automatic permission tightening, :ro mount silence,
# and Git native identity env vars under Rootless Docker
rc_compose exec -T agent sh -c '
    set -euo pipefail
    test "$(stat -c "%a" /root/.ssh)" = "700"
    ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/rootless_test_key
    printf "Host ci-rootless\n  User git\n  IdentityFile ~/.ssh/rootless_test_key\n" > /root/.ssh/config
    echo "ci-rootless ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest" > /root/.ssh/known_hosts
    chmod 775 /root/.ssh
    chmod 664 /root/.ssh/config
    chmod 644 /root/.ssh/rootless_test_key /root/.ssh/rootless_test_key.pub /root/.ssh/known_hosts
'
OWNER_SSH="$(stat -c '%u:%g' data/state/ssh/rootless_test_key)"
test "${OWNER_SSH}" = "${HOST_UID}:${HOST_GID}" \
    || fail "Container-created SSH key owner ${OWNER_SSH} != host user ${HOST_UID}:${HOST_GID}"

rc_compose up -d --force-recreate --no-deps agent
RC_AGENT_READY=false
for _ in $(seq 1 30); do
    if rc_compose exec -T agent pgrep -x sleep >/dev/null 2>&1; then
        RC_AGENT_READY=true
        break
    fi
    sleep 1
done
test "${RC_AGENT_READY}" = "true" || fail "Recreated rootless agent did not finish entrypoint within 30s"
RC_AGENT_LOGS="$(docker logs agent-workstation 2>&1 || true)"
if printf '%s' "${RC_AGENT_LOGS}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${RC_AGENT_LOGS}"
    fail "Recreated rootless agent must not emit [agent-sandbox] WARN messages"
fi
rc_compose exec -T agent sh -c '
    set -euo pipefail
    test "$(stat -c "%a" /root/.ssh)" = "700"
    test "$(stat -c "%a" /root/.ssh/config)" = "644"
    test "$(stat -c "%a" /root/.ssh/rootless_test_key)" = "600"
    test "$(stat -c "%a" /root/.ssh/rootless_test_key.pub)" = "644"
    test "$(stat -c "%a" /root/.ssh/known_hosts)" = "644"
    test -f /home/agent/.ssh/rootless_test_key.pub
    ssh -G ci-rootless | grep -qx "user git"
'
RC_SSH_RO_OUT="$(docker run --rm --network none \
    -v "${ROOT_DIR}/data/state/ssh:/root/.ssh:ro" \
    agent-workstation:rootless-local true 2>&1)"
if printf '%s' "${RC_SSH_RO_OUT}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${RC_SSH_RO_OUT}"
    fail "Read-only /root/.ssh:ro mount must not emit [agent-sandbox] WARN messages under Rootless Docker"
fi
echo "[OK] Rootless ~/.ssh persistence, host ownership, permission tightening, and :ro mount verified"

RC_GIT_ENV_OUT="$(rc_compose run --rm --no-deps -T \
    -e GIT_AUTHOR_NAME="Rootless Bot" \
    -e GIT_AUTHOR_EMAIL="rootless-bot@example.com" \
    -e GIT_COMMITTER_NAME="Rootless Bot" \
    -e GIT_COMMITTER_EMAIL="rootless-bot@example.com" \
    agent sh -c '
        set -euo pipefail
        tmpd="$(mktemp -d)"
        trap "rm -rf \"${tmpd}\"" EXIT
        git -C "${tmpd}" init -q
        echo hi > "${tmpd}/file.txt"
        git -C "${tmpd}" add file.txt
        git -C "${tmpd}" commit -q -m "rootless env ident test"
        test "$(git -C "${tmpd}" log -1 --format="%an <%ae> / %cn <%ce>")" = "Rootless Bot <rootless-bot@example.com> / Rootless Bot <rootless-bot@example.com>"
    ' 2>&1)"
if printf '%s' "${RC_GIT_ENV_OUT}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${RC_GIT_ENV_OUT}"
    fail "Valid GIT_AUTHOR_*/GIT_COMMITTER_* must not emit [agent-sandbox] WARN under Rootless Docker"
fi
RC_GIT_EMPTY_WARN="$(rc_compose run --rm --no-deps -T -e GIT_AUTHOR_NAME="" agent true 2>&1)"
printf '%s' "${RC_GIT_EMPTY_WARN}" | grep -q "Empty Git identity env var(s) detected: GIT_AUTHOR_NAME" \
    || { echo "${RC_GIT_EMPTY_WARN}"; fail "Empty GIT_AUTHOR_NAME did not trigger expected warning under Rootless Docker"; }
RC_GIT_PARTIAL_WARN="$(rc_compose run --rm --no-deps -T \
    -e GIT_AUTHOR_NAME="Rootless Bot" -e GIT_AUTHOR_EMAIL="rootless-bot@example.com" agent true 2>&1)"
printf '%s' "${RC_GIT_PARTIAL_WARN}" | grep -q "Incomplete Git identity env vars" \
    || { echo "${RC_GIT_PARTIAL_WARN}"; fail "Partial GIT_AUTHOR_* did not trigger expected warning under Rootless Docker"; }
echo "[OK] Rootless Git native identity env vars and misconfiguration warnings verified"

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
# Phase 4: Multica Edge (:rootless) & Orca Server (:rootless) under Rootless Docker
# ==============================================================================
log "Phase 4: Multica Edge & Orca Server (:rootless) under Rootless Docker"

# Every image-installed file under /root, /usr/local and /opt must be owned by 0:0 in :rootless images.
# Root-run installers that extract tarballs keep archive UIDs (observed: /usr/local/bin/multica 1001:1001),
# which UID 0 without CAP_CHOWN/CAP_FOWNER could not update; scripts/normalize-root-ownership.sh fixes that.
assert_root_owned_image() {
    local svc="$1"
    local profile_args=() raw offenders
    case "${svc}" in
        multica-edge) profile_args=(--profile multica) ;;
        orca-server) profile_args=(--profile orca) ;;
        paseo-server) profile_args=(--profile paseo) ;;
    esac
    raw="$(rc_compose "${profile_args[@]}" run --rm --no-deps -T --entrypoint sh "${svc}" -c '
        echo "VAL=$(find /root /usr/local /opt -xdev \( ! -user 0 -o ! -group 0 \) -printf "%u:%g %p; " 2>/dev/null | head -c 2000)"
    ' 2>/dev/null | tr -d '\r' || true)"
    printf '%s\n' "${raw}" | grep -q '^VAL=' \
        || { echo "${raw}"; fail "${svc}: could not scan image file ownership"; }
    offenders="$(printf '%s\n' "${raw}" | extract_val)"
    test -z "${offenders}" || fail "${svc}: :rootless image contains files not owned by 0:0: ${offenders}"
    echo "[OK] ${svc}: all files under /root, /usr/local and /opt are owned by 0:0"
}
assert_root_owned_image agent
assert_root_owned_image multica-edge
assert_root_owned_image orca-server
assert_root_owned_image paseo-server

MULTICA_PATH="$(rc_compose --profile multica run --rm --no-deps -T --entrypoint sh multica-edge -c 'echo "VAL=$(command -v multica)"' 2>/dev/null | extract_val || true)"
test -n "${MULTICA_PATH}" || fail "multica binary not found in PATH"
case "${MULTICA_PATH}" in
    /home/agent/*) fail "Expected multica outside /home/agent in :rootless image, got '${MULTICA_PATH}'" ;;
esac
MULTICA_OWNER="$(rc_compose --profile multica run --rm --no-deps -T --entrypoint sh multica-edge -c 'echo "VAL=$(stat -c "%u:%g" "$(command -v multica)")"' 2>/dev/null | extract_val || true)"
test "${MULTICA_OWNER}" = "0:0" || fail "Expected multica owned by 0:0 in :rootless image, got '${MULTICA_OWNER}' (${MULTICA_PATH})"
rc_compose --profile multica run --rm -T --entrypoint multica multica-edge version
rc_compose --profile multica run --rm --no-deps -T --entrypoint sh multica-edge -c 'test -f /root/.ssh/rootless_test_key.pub'
echo "[OK] multica-edge (:rootless) shares persisted ./data/state/ssh"

set +e
# NOTE: `timeout` cannot execute shell functions (rc_compose), so call the docker binary directly
MULTICA_OUT="$(timeout 120 docker compose -f docker-compose.rootless.yml \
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
printf '%s' "${MULTICA_OUT}" | grep -q -- "docker compose -f docker-compose.rootless.yml --profile multica run --rm --entrypoint multica multica-edge" \
    || fail "Rootless login guidance must point to docker-compose.rootless.yml (otherwise users start the UID 1000 image)"
if printf '%s' "${MULTICA_OUT}" | grep -q "Refusing to start as UID 0"; then
    fail "uid_map guard wrongly refused multica-edge under Rootless Docker"
fi
echo "[OK] multica-edge (:rootless) passed uid_map guard and printed login guidance under Rootless Docker"

ORCA_DATA_PATH="$(rc_compose --profile orca run --rm --no-deps -T --entrypoint sh orca-server -c 'echo "VAL=${ORCA_USER_DATA_PATH:-}"' 2>/dev/null | extract_val || true)"
test "${ORCA_DATA_PATH}" = "/root/.config/orca" \
    || fail "Expected ORCA_USER_DATA_PATH=/root/.config/orca in :rootless image, got '${ORCA_DATA_PATH}'"
rc_compose --profile orca run --rm -T --entrypoint orca-ide orca-server --version
rc_compose --profile orca run --rm --no-deps -T --entrypoint sh orca-server -c 'test -f /root/.ssh/rootless_test_key.pub'
echo "[OK] orca-server (:rootless) shares persisted ./data/state/ssh"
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
echo "[OK] orca-server (:rootless) verified under Rootless Docker with matching host ownership"

# ==============================================================================
# Phase 5: Paseo Server (:rootless), Paseo Relay & Live Handshake under Rootless Docker
# ==============================================================================
log "Phase 5: Paseo Server (:rootless), Paseo Relay & Live Handshake under Rootless Docker"

PASEO_HOME_VAL="$(rc_compose --profile paseo run --rm --no-deps -T --entrypoint sh paseo-server -c 'echo "VAL=${PASEO_HOME:-}"' 2>/dev/null | extract_val || true)"
test "${PASEO_HOME_VAL}" = "/root/.paseo" \
    || fail "Expected PASEO_HOME=/root/.paseo in :rootless image, got '${PASEO_HOME_VAL}'"
PASEO_CLI_VAL="$(rc_compose --profile paseo run --rm --no-deps -T --entrypoint sh paseo-server -c 'echo "VAL=${PASEO_CLI:-}"' 2>/dev/null | extract_val || true)"
test "${PASEO_CLI_VAL}" = "/root/.local/bin/paseo" \
    || fail "Expected PASEO_CLI=/root/.local/bin/paseo in :rootless image, got '${PASEO_CLI_VAL}'"
rc_compose --profile paseo run --rm -T --no-deps --entrypoint paseo paseo-server --version
set +e
PASEO_HUB_HELP="$(rc_compose --profile paseo run --rm -T --no-deps --entrypoint paseo paseo-server hub --help 2>&1)"
PASEO_HUB_HELP_RC=$?
set -e
[ "${PASEO_HUB_HELP_RC}" -eq 0 ] \
    || { echo "${PASEO_HUB_HELP}"; fail "paseo hub --help exited non-zero under Rootless Docker (rc=${PASEO_HUB_HELP_RC})"; }
for subcmd in login init connect status disconnect permissions logout; do
    printf '%s\n' "${PASEO_HUB_HELP}" | grep -qw "${subcmd}" \
        || { echo "${PASEO_HUB_HELP}"; fail "paseo hub --help missing expected subcommand '${subcmd}' under Rootless Docker"; }
done
echo "[OK] paseo-server (:rootless) paseo hub --help lists all documented subcommands"
rc_compose --profile paseo run --rm --no-deps -T --entrypoint sh paseo-server -c 'test -x "${PASEO_CLI}" && test -f /root/.ssh/rootless_test_key.pub'
echo "[OK] paseo-server (:rootless) shares persisted ./data/state/ssh and uses PASEO_HOME=/root/.paseo & PASEO_CLI=/root/.local/bin/paseo"
rm -f data/state/ssh/rootless_test_key data/state/ssh/rootless_test_key.pub data/state/ssh/config data/state/ssh/known_hosts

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

# Local-daemon paseo hub status via exec under Rootless Docker (call docker compose directly under timeout, never rc_compose; AGENTS.md #14)
set +e
RC_PASEO_HUB_STATUS_OUT="$(timeout 30 docker compose -f docker-compose.rootless.yml --profile paseo exec -T paseo-server paseo hub status 2>&1)"
RC_PASEO_HUB_STATUS_RC=$?
set -e
summary_block "rootless paseo-server offline paseo hub status" "${RC_PASEO_HUB_STATUS_OUT}"
[ "${RC_PASEO_HUB_STATUS_RC}" -eq 0 ] \
    || { echo "${RC_PASEO_HUB_STATUS_OUT}"; fail "paseo hub status failed under Rootless Docker (rc=${RC_PASEO_HUB_STATUS_RC})"; }
printf '%s\n' "${RC_PASEO_HUB_STATUS_OUT}" | grep -q "not_connected" \
    || { echo "${RC_PASEO_HUB_STATUS_OUT}"; fail "paseo hub status did not report not_connected under Rootless Docker"; }
if printf '%s\n' "${RC_PASEO_HUB_STATUS_OUT}" | grep -qE "AUTH_REQUIRED|AUTH_FAILED|DAEMON_UNREACHABLE|Error:"; then
    echo "${RC_PASEO_HUB_STATUS_OUT}"
    fail "paseo hub status emitted auth/daemon error under Rootless Docker"
fi
echo "[OK] paseo-server (:rootless) exec paseo hub status verified (not_connected via local-credential)"

BAD_PASEO_OWNERS="$(find data/state/paseo -mindepth 1 \( ! -uid "${HOST_UID}" -o ! -gid "${HOST_GID}" \) 2>/dev/null || true)"
test -z "${BAD_PASEO_OWNERS}" \
    || fail "Found paseo state files not owned by host user ${HOST_UID}:${HOST_GID}: ${BAD_PASEO_OWNERS}"
echo "[OK] paseo-server (:rootless) verified under Rootless Docker with matching host ownership"

# Verify paseo-relay runs cleanly under Rootless Docker (reused via extends, no UID 0 override needed)
rc_compose --profile paseo-relay up -d paseo-relay
RELAY_READY=false
for _ in $(seq 1 45); do
    if [ "$(curl -sf http://127.0.0.1:4000/ready 2>/dev/null || true)" = '{"status":"ready"}' ]; then
        RELAY_READY=true
        break
    fi
    sleep 1
done
test "${RELAY_READY}" = "true" || fail "paseo-relay did not become ready under Rootless Docker"
test "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' paseo-relay)" = "true" \
    || fail "paseo-relay must have read-only rootfs under Rootless Docker"
test "$(docker inspect -f '{{.Config.User}}' paseo-relay)" = "10001:10001" \
    || fail "paseo-relay expected user 10001:10001 under Rootless Docker"
docker exec paseo-relay sh -c 'test "$(id -u)" = "10001" && test "${RELEASE_DISTRIBUTION}" = "none"' \
    || fail "paseo-relay runtime UID/RELEASE_DISTRIBUTION check failed under Rootless Docker"
echo "[OK] paseo-relay verified under Rootless Docker (official image, read-only rootfs, uid=10001, reused via extends)"

# Live handshake under Rootless Docker: verify dual-bridge (agent_net + paseo_relay_net) connectivity
PASEO_RELAY_ENABLED=true \
PASEO_RELAY_ENDPOINT=paseo-relay:4000 \
PASEO_RELAY_USE_TLS=false \
    rc_compose --profile paseo up -d --force-recreate paseo-server

PASEO_RELAY_READY=false
for _ in $(seq 1 45); do
    if curl -sf http://127.0.0.1:6767/api/health >/dev/null 2>&1; then
        PASEO_RELAY_READY=true
        break
    fi
    sleep 1
done
test "${PASEO_RELAY_READY}" = "true" || fail "paseo-server (with local relay) did not become healthy under Rootless Docker"

RC_RELAY_CONNECTED=false
RC_RELAY_WS_METRIC=""
for _ in $(seq 1 30); do
    RC_RELAY_WS_METRIC="$(curl -sf http://127.0.0.1:4000/metrics | grep -E '^paseo_relay_active_(websockets|sessions) ' || true)"
    RC_WS_COUNT="$(printf '%s\n' "${RC_RELAY_WS_METRIC}" | awk '/^paseo_relay_active_websockets /{print $2}')"
    if [ -n "${RC_WS_COUNT}" ] && awk -v n="${RC_WS_COUNT}" 'BEGIN { exit !(n >= 1) }'; then
        RC_RELAY_CONNECTED=true
        break
    fi
    sleep 1
done
echo "${RC_RELAY_WS_METRIC}"
summary_block "rootless paseo-server -> local paseo-relay live handshake metrics" "${RC_RELAY_WS_METRIC}"
test "${RC_RELAY_CONNECTED}" = "true" \
    || fail "paseo-server did not establish an active WebSocket on local paseo-relay under Rootless Docker within 30s"
echo "[OK] Rootless paseo-server <-> paseo-relay live WebSocket handshake verified (active_websockets >= 1)"

log "ALL ROOTLESS DOCKER FUNCTIONAL TESTS PASSED!"
