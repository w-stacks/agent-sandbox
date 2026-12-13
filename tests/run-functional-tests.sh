#!/usr/bin/env bash
# End-to-end functional tests for agent-sandbox (Rootful Docker).
# CI ONLY: this script overwrites .env, chowns ./data and tears down running stacks.
set -euo pipefail

if [ "${CI:-}" != "true" ]; then
    echo "[ABORT] tests/run-functional-tests.sh is CI-only (it overwrites .env, chowns ./data and runs 'docker compose down -v')." >&2
    echo "        Run it via GitHub Actions (.github/workflows/functional-tests.yml), or export CI=true at your own risk in a disposable environment." >&2
    exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

CADDY_CONTAINER="ci-caddy-docker-proxy"
FIXTURE_CONTAINER="ci-http-fixture"
FIXTURE_MARKER="agent-sandbox-ci-fixture-ok"
CADDY_NETWORK="caddy_ext"
CADDY_SUBNET="172.30.0.0/24"
CONTROL_MOLI="ci-moli-control"
CONTROL_MOLI_IP="172.30.0.20"
PRIVATE_FIXTURE="ci-private-fixture"
PRIVATE_FIXTURE_IP="172.30.0.30"
PRIVATE_MARKER="agent-sandbox-private-fixture-reached"
CDP_VENV="/tmp/cdp-venv"
MOLI_PUBLIC_TOKEN="ci-super-secret-token-12345"
MOLI_PUBLIC_SITE="http://moli.localhost"
PASEO_RELAY_PUBLIC_SITE="http://relay.localhost"
CADDY_PORT="18080"
PROXY_BASE="http://127.0.0.1:${CADDY_PORT}"
ALL_PROFILES=(--profile multica --profile orca --profile paseo --profile paseo-relay)

log() {
    printf '\n====================================================================\n[TEST] %s\n====================================================================\n' "$1"
    summary "- ${1}"
}

fail() {
    printf '[FAIL] %s\n' "$1" >&2
    summary "" "**❌ FAIL:** ${1}"
    exit 1
}

# Write key results to the GitHub Actions job summary (run page), so they are visible without
# digging through the (truncated) multi-MB build log. No-op outside GitHub Actions.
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

wait_http() {
    local desc="$1"
    local url="$2"
    local timeout="${3:-45}"
    local elapsed=0
    while [ "${elapsed}" -lt "${timeout}" ]; do
        if curl -sf "${url}" >/dev/null 2>&1; then
            echo "[OK] ${desc} is reachable (${url})"
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    fail "${desc} did not become reachable at ${url} within ${timeout}s"
}

assert_distroless_moli() {
    local container="$1"
    test "$(docker inspect -f '{{.State.Running}}' "${container}")" = "true" \
        || fail "${container} is not running"
    test "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "${container}")" = "true" \
        || fail "${container} must run with a read-only root filesystem"
    local tmpfs_val
    tmpfs_val="$(docker inspect -f '{{index .HostConfig.Tmpfs "/tmp"}}' "${container}")"
    test -n "${tmpfs_val}" || fail "${container} must mount /tmp as tmpfs"
    local cfg_user
    cfg_user="$(docker inspect -f '{{.Config.User}}' "${container}")"
    case "${cfg_user}" in
        nonroot|nonroot:*|65532|65532:*) ;;
        *) fail "${container} expected Distroless nonroot user (65532/nonroot), got '${cfg_user}'" ;;
    esac
    if docker exec "${container}" /bin/sh -c true >/dev/null 2>&1; then
        fail "${container} contains /bin/sh — expected a Distroless image with no shell"
    fi
    echo "[OK] ${container} verified Distroless (user=${cfg_user}, no /bin/sh, read-only rootfs, /tmp tmpfs)"
}

public_compose() {
    MOLI_IMAGE=moli-browser:local \
    CADDY_EXT_NETWORK="${CADDY_NETWORK}" \
    MOLI_PUBLIC_SITE="${MOLI_PUBLIC_SITE}" \
    MOLI_PUBLIC_TOKEN="${MOLI_PUBLIC_TOKEN}" \
        docker compose -f examples/moli-public/docker-compose.yml "$@"
}

relay_public_compose() {
    PASEO_RELAY_IMAGE="${PASEO_RELAY_IMAGE:-ghcr.io/getpaseo/paseo-relay:latest}" \
    CADDY_EXT_NETWORK="${CADDY_NETWORK}" \
    PASEO_RELAY_PUBLIC_SITE="${PASEO_RELAY_PUBLIC_SITE}" \
        docker compose -f examples/paseo-relay/docker-compose.yml "$@"
}

standalone_compose() {
    local file="$1"
    shift
    MOLI_IMAGE=moli-browser:local docker compose -f "examples/moli-standalone/${file}" "$@"
}

cleanup() {
    local exit_code=$?
    set +e
    if [ "${exit_code}" -ne 0 ]; then
        echo "--- Diagnostic logs before cleanup ---"
        docker compose "${ALL_PROFILES[@]}" ps -a
        for c in moli-browser "${FIXTURE_CONTAINER}" orca-remote-server paseo-server paseo-relay moli-standalone moli-public paseo-relay-public "${CADDY_CONTAINER}" "${CONTROL_MOLI}" "${PRIVATE_FIXTURE}"; do
            echo "--- ${c} ---"
            docker logs "${c}" 2>&1 | tail -n 50
        done
    fi
    relay_public_compose down -v --remove-orphans >/dev/null 2>&1
    public_compose down -v --remove-orphans >/dev/null 2>&1
    docker rm -f "${CONTROL_MOLI}" "${PRIVATE_FIXTURE}" >/dev/null 2>&1
    docker rm -f "${CADDY_CONTAINER}" >/dev/null 2>&1
    docker network rm "${CADDY_NETWORK}" >/dev/null 2>&1
    standalone_compose client-example.compose.yml down -v --remove-orphans >/dev/null 2>&1
    standalone_compose docker-compose.yml down -v --remove-orphans >/dev/null 2>&1
    docker rm -f "${FIXTURE_CONTAINER}" >/dev/null 2>&1
    docker image rm -f agent-workstation:rootless-guard-test >/dev/null 2>&1
    docker compose "${ALL_PROFILES[@]}" down -v --remove-orphans >/dev/null 2>&1
    sudo rm -rf /tmp/ci-resp.body /tmp/ci-paseo-ro-home /tmp/ci-paseo-secret /tmp/ci-paseo-secret.compose.yml >/dev/null 2>&1
    exit "${exit_code}"
}
trap cleanup EXIT

# ==============================================================================
# Phase 1: Static & Syntax Validation
# ==============================================================================
log "Phase 1: Static & Syntax Validation"

bash -n entrypoint.sh entrypoint-multica.sh entrypoint-orca.sh entrypoint-paseo.sh \
    tests/run-functional-tests.sh tests/run-rootless-tests.sh scripts/rootless-fix-data-ownership.sh \
    scripts/normalize-root-ownership.sh
python3 -m py_compile tests/cdp_probe.py

# Generate a complete, deterministic CI .env (full preset) instead of appending duplicate keys
cat > .env <<'EOF'
CUSTOM_HOSTNAME=agent-dev-node01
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

# Verify both default (no profiles) and all-profile views parse cleanly (including extends of profiled paseo-relay)
docker compose config --quiet
docker compose -f docker-compose.rootless.yml config --quiet
docker compose "${ALL_PROFILES[@]}" config --quiet
docker compose -f docker-compose.rootless.yml "${ALL_PROFILES[@]}" config --quiet

# Drift guard: the rootless stack must resolve to the exact same moli & paseo-relay services, networks
# (agent_net + paseo_relay_net), and shared agent runtime/network/env settings as the rootful stack.
compose_security_view() {
    docker compose "$@" "${ALL_PROFILES[@]}" config --format json | jq -S '{
        moli: .services.moli,
        paseo_relay: .services["paseo-relay"],
        networks: .networks,
        runtime: (.services | with_entries(select(.key != "moli" and .key != "paseo-relay"))
            | map_values({profiles, init, restart, cap_drop, security_opt, deploy, networks, depends_on, ports, environment}))
    }'
}
ROOTFUL_VIEW="$(compose_security_view)"
ROOTLESS_VIEW="$(compose_security_view -f docker-compose.rootless.yml)"
if [ "${ROOTFUL_VIEW}" != "${ROOTLESS_VIEW}" ]; then
    diff <(printf '%s\n' "${ROOTFUL_VIEW}") <(printf '%s\n' "${ROOTLESS_VIEW}") || true
    fail "docker-compose.rootless.yml drifted from docker-compose.yml (moli / paseo-relay / networks / runtime security settings)"
fi
echo "[OK] Rootful and rootless stacks share identical moli, paseo-relay, networks and runtime security settings"

# Verify all 4 agent services mount ./data/state/ssh in both stacks
for svc in agent multica-edge orca-server paseo-server; do
    docker compose "${ALL_PROFILES[@]}" config --format json \
        | jq -e --arg s "${svc}" '.services[$s].volumes[] | select(.target == "/home/agent/.ssh")' >/dev/null \
        || fail "docker-compose.yml service '${svc}' is missing /home/agent/.ssh volume mount"
    docker compose -f docker-compose.rootless.yml "${ALL_PROFILES[@]}" config --format json \
        | jq -e --arg s "${svc}" '.services[$s].volumes[] | select(.target == "/root/.ssh")' >/dev/null \
        || fail "docker-compose.rootless.yml service '${svc}' is missing /root/.ssh volume mount"
done
echo "[OK] All 4 agent services mount ./data/state/ssh in both rootful and rootless stacks"

standalone_compose docker-compose.yml config --quiet
standalone_compose client-example.compose.yml config --quiet
public_compose config --quiet
relay_public_compose config --quiet

docker buildx build --check -f Dockerfile.agent .
docker buildx build --check --build-arg RUNTIME_MODE=rootless -f Dockerfile.agent .
docker buildx build --check -f Dockerfile.moli .
echo "[OK] Static & Compose syntax checks passed"

# ==============================================================================
# Phase 2: Prepare Persistent Directories, Build All 5 Images & Pull Official Relay
# ==============================================================================
log "Phase 2: Build All 5 Images (agent:full, multica, orca, paseo, moli-distroless) & Pull Official paseo-relay"

mkdir -p data/workspace data/mise data/mise-cache \
    data/state/gemini data/state/claude data/state/codex data/state/goose \
    data/state/pi data/state/agents data/state/ssh data/state/multica \
    data/state/multica-workspaces data/state/orca data/state/paseo
chmod 775 data/state/ssh
sudo chown -R 1000:1000 data

docker compose "${ALL_PROFILES[@]}" build
docker compose --profile paseo-relay pull paseo-relay
echo "[OK] All 5 images built and official paseo-relay pulled successfully"

# Rootful images must keep /home/agent (and /opt/orca-server) owned by agent 1000:1000;
# scripts/normalize-root-ownership.sh must stay a no-op here (APP_USER=agent).
for img in agent-workstation:local agent-multica:local agent-orca:local agent-paseo:local; do
    BAD_ROOTFUL="$(docker run --rm --network none --entrypoint sh "${img}" -c '
        find /home/agent /opt/orca-server -xdev \( ! -user 1000 -o ! -group 1000 \) -print 2>/dev/null | head -n 5
    ' 2>&1 || true)"
    test -z "${BAD_ROOTFUL}" || fail "${img}: files under /home/agent or /opt not owned by 1000:1000: ${BAD_ROOTFUL}"
done
echo "[OK] Rootful images keep /home/agent and /opt/orca-server owned by agent (1000:1000)"

docker image ls --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep -E 'agent-|moli-|paseo-' || true

# ==============================================================================
# Phase 3: Main Stack (agent + internal Distroless moli) Functional Tests
# ==============================================================================
log "Phase 3: Main Stack (agent + internal Distroless moli) Functional Tests"

docker compose up -d agent moli

# Wait for Distroless moli CDP endpoint from inside agent (no container healthcheck on Distroless moli)
MOLI_READY=false
for _ in $(seq 1 45); do
    if docker compose exec -T agent curl -sf http://172.28.0.10:9222/json/version >/dev/null 2>&1; then
        MOLI_READY=true
        break
    fi
    sleep 1
done
test "${MOLI_READY}" = "true" || fail "Internal moli did not become reachable from agent within 45s"
assert_distroless_moli moli-browser

docker compose exec -T agent zsh -c '
    set -euo pipefail
    test "$(id -u)" = "1000"
    test "$(id -g)" = "1000"
    test "${SHELL}" = "/usr/bin/zsh"
    test "$(cat /etc/hostname)" = "agent-dev-node01"
    mise --version
    echo "Checking Antigravity CLI & auto-generated settings.json..."
    agy --version
    test -f "${HOME}/.gemini/antigravity-cli/settings.json"
    echo "Checking Claude Code CLI..."
    claude --version
    echo "Checking Codex CLI & symlink into mounted ~/.codex..."
    test -L "${HOME}/.codex/packages"
    codex --version
    echo "Checking Goose CLI..."
    goose --version
    echo "Checking Pi CLI (isolated Node 24 runtime)..."
    pi --version
'
echo "[OK] All 5 Coding Agent CLIs and runtime invariants verified"

AGENT_LOGS="$(docker logs agent-workstation 2>&1 || true)"
if printf '%s' "${AGENT_LOGS}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${AGENT_LOGS}"
    fail "Rootful agent with correctly owned data must not emit [agent-sandbox] WARN messages"
fi
echo "[OK] No ownership/rootless warnings on correctly configured rootful stack"

# Verify ~/.ssh persistence across container recreate, automatic OpenSSH permission tightening,
# :ro mount silence, and Git native identity env vars (valid + misconfiguration warnings)
docker compose exec -T agent sh -c '
    set -euo pipefail
    test "$(stat -c "%a" "${HOME}/.ssh")" = "700"
    ssh-keygen -q -t ed25519 -N "" -f "${HOME}/.ssh/ci_test_key"
    printf "Host ci-example\n  User git\n  IdentityFile ~/.ssh/ci_test_key\n" > "${HOME}/.ssh/config"
    echo "ci-example ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest" > "${HOME}/.ssh/known_hosts"
    chmod 775 "${HOME}/.ssh"
    chmod 664 "${HOME}/.ssh/config"
    chmod 644 "${HOME}/.ssh/ci_test_key" "${HOME}/.ssh/ci_test_key.pub" "${HOME}/.ssh/known_hosts"
'
docker compose up -d --force-recreate --no-deps agent
AGENT_READY=false
for _ in $(seq 1 30); do
    if docker compose exec -T agent pgrep -x sleep >/dev/null 2>&1; then
        AGENT_READY=true
        break
    fi
    sleep 1
done
test "${AGENT_READY}" = "true" || fail "Recreated rootful agent did not finish entrypoint within 30s"
AGENT_RECREATE_LOGS="$(docker logs agent-workstation 2>&1 || true)"
if printf '%s' "${AGENT_RECREATE_LOGS}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${AGENT_RECREATE_LOGS}"
    fail "Recreated rootful agent must not emit [agent-sandbox] WARN messages"
fi
docker compose exec -T agent sh -c '
    set -euo pipefail
    test "$(stat -c "%a" "${HOME}/.ssh")" = "700"
    test "$(stat -c "%a" "${HOME}/.ssh/config")" = "644"
    test "$(stat -c "%a" "${HOME}/.ssh/ci_test_key")" = "600"
    test "$(stat -c "%a" "${HOME}/.ssh/ci_test_key.pub")" = "644"
    test "$(stat -c "%a" "${HOME}/.ssh/known_hosts")" = "644"
    ssh -G ci-example | grep -qx "user git"
'
SSH_RO_OUT="$(docker run --rm --network none \
    -v "${ROOT_DIR}/data/state/ssh:/home/agent/.ssh:ro" \
    agent-workstation:local true 2>&1)"
if printf '%s' "${SSH_RO_OUT}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${SSH_RO_OUT}"
    fail "Read-only ~/.ssh:ro mount must not emit [agent-sandbox] WARN messages"
fi
echo "[OK] ~/.ssh persistence across recreate, permission tightening, and :ro mount handling verified"

GIT_ENV_OUT="$(docker compose run --rm --no-deps -T \
    -e GIT_AUTHOR_NAME="CI Bot" \
    -e GIT_AUTHOR_EMAIL="ci-bot@example.com" \
    -e GIT_COMMITTER_NAME="CI Bot" \
    -e GIT_COMMITTER_EMAIL="ci-bot@example.com" \
    agent sh -c '
        set -euo pipefail
        tmpd="$(mktemp -d)"
        trap "rm -rf \"${tmpd}\"" EXIT
        git -C "${tmpd}" init -q
        echo hi > "${tmpd}/file.txt"
        git -C "${tmpd}" add file.txt
        git -C "${tmpd}" commit -q -m "env ident test"
        test "$(git -C "${tmpd}" log -1 --format="%an <%ae> / %cn <%ce>")" = "CI Bot <ci-bot@example.com> / CI Bot <ci-bot@example.com>"
    ' 2>&1)"
if printf '%s' "${GIT_ENV_OUT}" | grep -q "\[agent-sandbox\] WARN"; then
    echo "${GIT_ENV_OUT}"
    fail "Valid GIT_AUTHOR_*/GIT_COMMITTER_* must not emit [agent-sandbox] WARN messages"
fi
GIT_EMPTY_WARN="$(docker compose run --rm --no-deps -T -e GIT_AUTHOR_NAME="" agent true 2>&1)"
printf '%s' "${GIT_EMPTY_WARN}" | grep -q "Empty Git identity env var(s) detected: GIT_AUTHOR_NAME" \
    || { echo "${GIT_EMPTY_WARN}"; fail "Empty GIT_AUTHOR_NAME did not trigger expected warning"; }
GIT_PARTIAL_WARN="$(docker compose run --rm --no-deps -T \
    -e GIT_AUTHOR_NAME="CI Bot" -e GIT_AUTHOR_EMAIL="ci-bot@example.com" agent true 2>&1)"
printf '%s' "${GIT_PARTIAL_WARN}" | grep -q "Incomplete Git identity env vars" \
    || { echo "${GIT_PARTIAL_WARN}"; fail "Partial GIT_AUTHOR_* without GIT_COMMITTER_* did not trigger expected warning"; }
echo "[OK] Git native identity env vars and misconfiguration warnings verified"

# Control: as non-root UID 1000, Claude Code must NOT apply its root restriction to --dangerously-skip-permissions
CLAUDE_ROOTFUL_OUT="$(docker compose exec -T agent sh -c 'timeout 60 claude -p ping --dangerously-skip-permissions </dev/null' 2>&1 || true)"
echo "--- claude -p --dangerously-skip-permissions as UID 1000 (unauthenticated) ---"
printf '%s\n' "${CLAUDE_ROOTFUL_OUT}" | tail -n 5
summary_block "claude -p --dangerously-skip-permissions as UID 1000 (rootful, unauthenticated)" "$(printf '%s\n' "${CLAUDE_ROOTFUL_OUT}" | tail -n 10)"
if printf '%s' "${CLAUDE_ROOTFUL_OUT}" | grep -q "cannot be used with root/sudo privileges"; then
    fail "Claude Code applied its root restriction to UID 1000"
fi
echo "[OK] Claude Code root restriction not triggered for UID 1000"

VERSION_JSON="$(docker compose exec -T agent curl -sf http://172.28.0.10:9222/json/version)"
echo "${VERSION_JSON}" | jq .
echo "${VERSION_JSON}" | jq -e '.webSocketDebuggerUrl | contains("172.28.0.10:9222")' >/dev/null \
    || fail "webSocketDebuggerUrl does not point to 172.28.0.10:9222"
docker compose exec -T agent curl -sf http://172.28.0.10:9222/status | jq . >/dev/null
echo "[OK] Internal Distroless moli CDP endpoints verified from agent"

# Smoke-test Distroless moli page rendering under read-only rootfs against a deterministic local HTTP fixture
MAIN_NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' moli-browser | xargs)"
docker run -d --name "${FIXTURE_CONTAINER}" --network "${MAIN_NET}" \
    --read-only --tmpfs /www --cap-drop ALL --security-opt no-new-privileges:true \
    busybox:1.37 sh -c "echo '<html><head><title>CI Fixture</title></head><body><h1>${FIXTURE_MARKER}</h1></body></html>' > /www/index.html && exec httpd -f -p 8080 -h /www"

FETCH_OK=false
for attempt in 1 2 3 4 5; do
    if FETCH_OUT="$(docker compose exec -T moli /usr/local/bin/moli fetch --dump markdown --wait done "http://${FIXTURE_CONTAINER}:8080/" 2>&1)" \
        && printf '%s' "${FETCH_OUT}" | grep -q "${FIXTURE_MARKER}"; then
        FETCH_OK=true
        break
    fi
    echo "[WARN] moli fetch attempt ${attempt} failed, retrying..."
    sleep 2
done
test "${FETCH_OK}" = "true" || { echo "${FETCH_OUT:-}"; fail "moli fetch smoke test failed after 5 attempts"; }
echo "[OK] Distroless moli fetch rendered local fixture on ${MAIN_NET}"
docker rm -f "${FIXTURE_CONTAINER}" >/dev/null

# ==============================================================================
# Phase 4: Multica Edge Functional Tests
# ==============================================================================
log "Phase 4: Multica Edge Functional Tests"

docker compose --profile multica run --rm -T --entrypoint multica multica-edge version
docker compose --profile multica run --rm --no-deps -T --entrypoint sh multica-edge -c 'test -f "${HOME}/.ssh/ci_test_key.pub"'
echo "[OK] multica-edge shares persisted ./data/state/ssh"

AUTH_HELP="$(docker compose --profile multica run --rm -T --entrypoint multica multica-edge auth --help 2>&1 || true)"
echo "${AUTH_HELP}"
printf '%s' "${AUTH_HELP}" | grep -qw "status" \
    || fail "'multica auth status' subcommand not found; entrypoint-multica.sh pre-flight check would be skipped"

set +e
AUTH_STATUS_OUT="$(docker compose --profile multica run --rm -T --entrypoint multica multica-edge --profile container auth status 2>&1)"
AUTH_STATUS_RC=$?
set -e
echo "--- multica auth status (unauthenticated) rc=${AUTH_STATUS_RC} ---"
echo "${AUTH_STATUS_OUT}"

# Informational: how does the multica binary invoke Claude Code? (A real task requires an authenticated
# workspace, so we inspect the binary for permission-related flags and print their surrounding context.)
MULTICA_SCAN="$(docker compose --profile multica run --rm -T --no-deps --entrypoint sh multica-edge -c '
    bin="$(readlink -f "$(command -v multica)")"
    echo "multica binary: ${bin} ($(wc -c < "${bin}") bytes)"
    for p in "--dangerously-skip-permissions" "bypassPermissions" "--permission-mode" "IS_SANDBOX" "--output-format" "stream-json"; do
        printf "pattern %-34s occurrences: %s\n" "${p}" "$(grep -a -o -F -- "${p}" "${bin}" | wc -l)"
    done
    echo "--- context around permission flags (non-printable bytes shown as .) ---"
    grep -a -o -E ".{0,100}(dangerously-skip-permissions|bypassPermissions|permission-mode).{0,100}" "${bin}" \
        | tr -c "[:print:]\n" "." | sort -u | head -n 15
' 2>&1 || true)"
echo "--- multica -> claude invocation scan ---"
echo "${MULTICA_SCAN}"
summary_block "multica -> claude invocation scan" "${MULTICA_SCAN}"
summary_block "multica auth status (unauthenticated) rc=${AUTH_STATUS_RC}" "${AUTH_STATUS_OUT}"
if printf '%s' "${MULTICA_SCAN}" | grep -qE 'pattern (--dangerously-skip-permissions|bypassPermissions) +occurrences: [1-9]'; then
    echo "[INFO] multica references Claude permission-bypass flags; under Rootless UID 0 the daemon's claude runs need IS_SANDBOX=1"
else
    echo "[INFO] No Claude permission-bypass flags found in the multica binary"
fi

set +e
MULTICA_OUT="$(timeout 120 docker compose --profile multica run --rm -T multica-edge 2>&1)"
MULTICA_RC=$?
set -e
echo "${MULTICA_OUT}"
[ "${MULTICA_RC}" -ne 124 ] || fail "Unauthenticated multica-edge hung instead of exiting"
[ "${MULTICA_RC}" -ne 0 ] || fail "Unauthenticated multica-edge should exit non-zero"
printf '%s' "${MULTICA_OUT}" | grep -q "Multica CLI is not authenticated" \
    || fail "Unauthenticated multica-edge did not print expected login guidance"
printf '%s' "${MULTICA_OUT}" | grep -q -- "docker compose --profile multica run --rm --entrypoint multica multica-edge" \
    || fail "Login guidance missing documented one-shot login command"
if printf '%s' "${MULTICA_OUT}" | grep -q "docker-compose.rootless.yml"; then
    fail "Rootful (UID 1000) login guidance must not point to docker-compose.rootless.yml"
fi
echo "[OK] Multica unauthenticated startup guidance & one-shot CLI verified"

# ==============================================================================
# Phase 5: Orca Remote Server Functional Tests
# ==============================================================================
log "Phase 5: Orca Remote Server Functional Tests"

docker compose --profile orca run --rm -T --entrypoint orca-ide orca-server --version
docker compose --profile orca run --rm --no-deps -T --entrypoint sh orca-server -c 'test -f "${HOME}/.ssh/ci_test_key.pub"'
echo "[OK] orca-server shares persisted ./data/state/ssh"

docker compose --profile orca up -d orca-server
ORCA_READY=false
for _ in $(seq 1 30); do
    if docker compose logs orca-server 2>&1 | grep -qiE "pair|listening|6768"; then
        ORCA_READY=true
        break
    fi
    sleep 1
done
docker compose logs orca-server | tail -n 20
test "${ORCA_READY}" = "true" || fail "orca-server did not log startup/pairing output"
test "$(docker inspect -f '{{.State.Running}}' orca-remote-server)" = "true" \
    || fail "orca-remote-server is not running"
echo "[OK] Orca Remote Server startup verified"

# ==============================================================================
# Phase 5b: Paseo Server, Local Paseo Relay & Isolated Relay Handshake Tests
# ==============================================================================
log "Phase 5b: Paseo Server, Local Paseo Relay & Isolated Network Tests"

assert_http_code() {
    local desc="$1"
    local expected="$2"
    shift 2
    local actual
    actual="$(curl -s -o /tmp/ci-resp.body -w '%{http_code}' "$@")"
    if [ "${actual}" != "${expected}" ]; then
        echo "Response body: $(cat /tmp/ci-resp.body)"
        fail "${desc}: expected HTTP ${expected}, got HTTP ${actual}"
    fi
    echo "[OK] ${desc} -> HTTP ${actual}"
}

assert_hardened_relay() {
    local container="$1"
    test "$(docker inspect -f '{{.State.Running}}' "${container}")" = "true" \
        || fail "${container} is not running"
    test "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "${container}")" = "true" \
        || fail "${container} must run with a read-only root filesystem"
    local tmpfs_val cfg_user
    tmpfs_val="$(docker inspect -f '{{index .HostConfig.Tmpfs "/tmp"}}' "${container}")"
    test -n "${tmpfs_val}" || fail "${container} must mount /tmp as tmpfs"
    cfg_user="$(docker inspect -f '{{.Config.User}}' "${container}")"
    test "${cfg_user}" = "10001:10001" \
        || fail "${container} expected non-root user 10001:10001, got '${cfg_user}'"
    docker exec "${container}" sh -c '
        set -eu
        test "$(id -u)" = "10001"
        test "${HOME}" = "/tmp"
        test "${RELEASE_TMP}" = "/tmp"
        test "${RELEASE_DISTRIBUTION}" = "none"
        # epmd 默认端口 4369 = 0x1111；RELEASE_DISTRIBUTION=none 时绝不能监听
        if grep -qiE "^ *[0-9]+: [0-9A-Fa-f]+:1111 [0-9A-Fa-f]+:[0-9A-Fa-f]+ 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            echo "epmd port 4369 is listening!" >&2
            exit 1
        fi
        # 验证非 root + read_only 环境下官方 release CLI 与非分布式模式（nonode@nohost）正常
        /app/bin/paseo_relay eval ":nonode@nohost = Node.self(); IO.puts(:ok)" >/dev/null
    ' || fail "${container} failed non-root / read-only / no-epmd / nonode checks"
    echo "[OK] ${container} hardened (uid=10001, read-only rootfs, /tmp tmpfs, RELEASE_DISTRIBUTION=none, no epmd 4369)"
}

# One-shot Paseo CLI, PASEO_CLI wrapper (for terminal hooks without global node), PATH isolation, and shared ~/.ssh check
docker compose --profile paseo run --rm -T --no-deps --entrypoint paseo paseo-server --version
docker compose --profile paseo run --rm -T --no-deps --entrypoint sh paseo-server -c '
    set -eu
    test "${PASEO_HOME}" = "/home/agent/.paseo"
    test "${PASEO_CLI}" = "/home/agent/.local/bin/paseo"
    test -x "${PASEO_CLI}"
    ! command -v node >/dev/null 2>&1
    printf "%s" "${PATH}" | grep -qv "paseo-runtime"
    "${PASEO_CLI}" --version >/dev/null
' || fail "paseo-server PASEO_HOME / PASEO_CLI / PATH isolation check failed"

# Offline Paseo Hub CLI surface check (verify expected subcommands without external network calls)
set +e
PASEO_HUB_HELP="$(docker compose --profile paseo run --rm -T --no-deps --entrypoint paseo paseo-server hub --help 2>&1)"
PASEO_HUB_HELP_RC=$?
set -e
[ "${PASEO_HUB_HELP_RC}" -eq 0 ] \
    || { echo "${PASEO_HUB_HELP}"; fail "paseo hub --help exited non-zero (rc=${PASEO_HUB_HELP_RC})"; }
for subcmd in login init connect status disconnect permissions logout; do
    printf '%s\n' "${PASEO_HUB_HELP}" | grep -qw "${subcmd}" \
        || { echo "${PASEO_HUB_HELP}"; fail "paseo hub --help missing expected subcommand '${subcmd}'"; }
done
echo "[OK] paseo hub --help lists all documented subcommands (login, init, connect, status, disconnect, permissions, logout)"

docker compose --profile paseo run --rm --no-deps -T --entrypoint sh paseo-server -c 'test -f "${HOME}/.ssh/ci_test_key.pub"'
echo "[OK] paseo-server shares persisted ./data/state/ssh and isolates PASEO_CLI=/home/agent/.local/bin/paseo"
docker compose exec -T agent sh -c 'rm -f "${HOME}/.ssh/ci_test_key" "${HOME}/.ssh/ci_test_key.pub" "${HOME}/.ssh/config" "${HOME}/.ssh/known_hosts"'

# Fail-closed auth guards: whitespace-only PASEO_PASSWORD, >72-byte PASEO_PASSWORD, and unwritable PASEO_HOME without password
set +e
WS_PW_OUT="$(timeout 30 docker compose --profile paseo run --rm -T --no-deps -e PASEO_PASSWORD="   " paseo-server 2>&1)"
WS_PW_RC=$?
set -e
[ "${WS_PW_RC}" -ne 0 ] && [ "${WS_PW_RC}" -ne 124 ] \
    || { echo "${WS_PW_OUT}"; fail "paseo-server must refuse whitespace-only PASEO_PASSWORD"; }
printf '%s' "${WS_PW_OUT}" | grep -q "PASEO_PASSWORD cannot be empty or whitespace-only" \
    || { echo "${WS_PW_OUT}"; fail "Whitespace-only PASEO_PASSWORD did not print expected error"; }

LONG_PW="$(printf '%073d' 0)"
set +e
LONG_PW_OUT="$(timeout 30 docker compose --profile paseo run --rm -T --no-deps -e PASEO_PASSWORD="${LONG_PW}" paseo-server 2>&1)"
LONG_PW_RC=$?
set -e
[ "${LONG_PW_RC}" -ne 0 ] && [ "${LONG_PW_RC}" -ne 124 ] \
    || { echo "${LONG_PW_OUT}"; fail "paseo-server must refuse >72-byte PASEO_PASSWORD"; }
printf '%s' "${LONG_PW_OUT}" | grep -q "exceeds Paseo's 72-byte bcrypt limit" \
    || { echo "${LONG_PW_OUT}"; fail ">72-byte PASEO_PASSWORD did not print expected error"; }

mkdir -p /tmp/ci-paseo-ro-home
set +e
RO_PASEO_OUT="$(timeout 30 docker run --rm --network none \
    --cap-drop ALL --security-opt no-new-privileges:true \
    -v /tmp/ci-paseo-ro-home:/home/agent/.paseo:ro \
    agent-paseo:local 2>&1)"
RO_PASEO_RC=$?
set -e
rm -rf /tmp/ci-paseo-ro-home
[ "${RO_PASEO_RC}" -ne 0 ] && [ "${RO_PASEO_RC}" -ne 124 ] \
    || { echo "${RO_PASEO_OUT}"; fail "paseo-server must fail closed when PASEO_HOME is unwritable and no password is set"; }
printf '%s' "${RO_PASEO_OUT}" | grep -q "Refusing to start Paseo without authentication" \
    || { echo "${RO_PASEO_OUT}"; fail "Unwritable PASEO_HOME did not print fail-closed refusal message"; }
echo "[OK] Paseo fail-closed guards verified (whitespace-only pw, >72-byte pw, unwritable PASEO_HOME)"

# Seed a stale PID-1 lock stamped with the current host boot_id (simulating SIGKILL of a prior no-init run);
# under Compose (init: true, where PID 1 is docker-init), entrypoint-paseo.sh must clean it up before launch.
HOST_BOOT_ID="$(tr -d '\r\n' < /proc/sys/kernel/random/boot_id)"
sudo tee data/state/paseo/paseo.pid >/dev/null <<EOF
{"pid":1,"startedAt":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","hostname":"stale-no-init","uid":1000,"listen":"0.0.0.0:6767","heartbeat":true,"bootId":"${HOST_BOOT_ID}"}
EOF
sudo chmod 600 data/state/paseo/paseo.pid
sudo chown 1000:1000 data/state/paseo/paseo.pid

# Start paseo-server with no PASEO_PASSWORD -> must recover from stale PID-1 lock, auto-generate 0600 password, and never log plaintext
docker compose --profile paseo up -d paseo-server
wait_http "paseo-server /api/health" "http://127.0.0.1:6767/api/health" 45
LIVE_LOCK_PID="$(sudo jq -r '.pid' data/state/paseo/paseo.pid)"
test -n "${LIVE_LOCK_PID}" && [ "${LIVE_LOCK_PID}" != "1" ] \
    || fail "Stale PID-1 paseo.pid was not replaced on startup (got pid=${LIVE_LOCK_PID})"

# Note: on GitHub Actions rootful runners, runner UID is 1001 while container UID is 1000,
# so reading a 0600 file written by UID 1000 requires sudo on the host.
GEN_PW_FILE="data/state/paseo/.generated-password"
sudo test -f "${GEN_PW_FILE}" || fail "paseo-server did not auto-generate ${GEN_PW_FILE}"
GEN_PW_MODE="$(sudo stat -c '%a' "${GEN_PW_FILE}")"
test "${GEN_PW_MODE}" = "600" || fail "${GEN_PW_FILE} mode expected 600, got ${GEN_PW_MODE}"
GEN_PW="$(sudo cat "${GEN_PW_FILE}" | tr -d '\r\n')"
test -n "${GEN_PW}" || fail "${GEN_PW_FILE} is empty"

PASEO_LOGS="$(docker logs paseo-server 2>&1 || true)"
printf '%s' "${PASEO_LOGS}" | grep -q "generated password stored at" \
    || fail "paseo-server did not log generated password file notice"
if printf '%s' "${PASEO_LOGS}" | grep -qF "${GEN_PW}"; then
    fail "paseo-server printed plaintext generated password to container logs!"
fi
printf '%s' "${PASEO_LOGS}" | grep -q "relay: false" \
    || fail "paseo-server did not default to relay: false"

# Web UI, unauthenticated rejection (401), and authenticated /api/status (200)
assert_http_code "Paseo Web UI /" "200" "http://127.0.0.1:6767/"
grep -qiE '<!doctype html|<html' /tmp/ci-resp.body || fail "Paseo Web UI / did not return HTML"
assert_http_code "Paseo /api/status (no auth)" "401" "http://127.0.0.1:6767/api/status"
assert_http_code "Paseo /api/status (wrong password)" "401" \
    -H "Authorization: Bearer wrong-password" "http://127.0.0.1:6767/api/status"
assert_http_code "Paseo /api/status (auto-generated password)" "200" \
    -H "Authorization: Bearer ${GEN_PW}" "http://127.0.0.1:6767/api/status"
jq -e '.passwordConfigured == true' /tmp/ci-resp.body >/dev/null \
    || fail "Paseo /api/status did not report passwordConfigured=true"

# Local-daemon paseo hub status via exec under .generated-password (verifies local-credential auth when PASEO_PASSWORD="" in exec env)
set +e
PASEO_HUB_STATUS_OUT="$(timeout 30 docker compose --profile paseo exec -T paseo-server paseo hub status 2>&1)"
PASEO_HUB_STATUS_RC=$?
set -e
summary_block "paseo-server offline paseo hub status (generated password)" "${PASEO_HUB_STATUS_OUT}"
[ "${PASEO_HUB_STATUS_RC}" -eq 0 ] \
    || { echo "${PASEO_HUB_STATUS_OUT}"; fail "paseo hub status failed under .generated-password (rc=${PASEO_HUB_STATUS_RC})"; }
printf '%s\n' "${PASEO_HUB_STATUS_OUT}" | grep -q "not_connected" \
    || { echo "${PASEO_HUB_STATUS_OUT}"; fail "paseo hub status did not report not_connected under .generated-password"; }
if printf '%s\n' "${PASEO_HUB_STATUS_OUT}" | grep -qE "AUTH_REQUIRED|AUTH_FAILED|DAEMON_UNREACHABLE|Error:"; then
    echo "${PASEO_HUB_STATUS_OUT}"
    fail "paseo hub status emitted auth/daemon error under .generated-password"
fi
echo "[OK] paseo-server exec paseo hub status verified under .generated-password (not_connected via local-credential)"

# Verify /run/secrets/paseo_password overrides .generated-password, and explicit PASEO_PASSWORD overrides both
PASEO_SECRET_PW="ci-secret-file-paseo-password-777"
printf '%s\n' "${PASEO_SECRET_PW}" | sudo tee /tmp/ci-paseo-secret >/dev/null
sudo chown 1000:1000 /tmp/ci-paseo-secret
sudo chmod 600 /tmp/ci-paseo-secret
cat > /tmp/ci-paseo-secret.compose.yml <<'EOF'
services:
  paseo-server:
    volumes:
      - /tmp/ci-paseo-secret:/run/secrets/paseo_password:ro
EOF

docker compose -f docker-compose.yml -f /tmp/ci-paseo-secret.compose.yml \
    --profile paseo up -d --force-recreate paseo-server
wait_http "paseo-server (secret file password)" "http://127.0.0.1:6767/api/health" 45
assert_http_code "Paseo /api/status (generated pw rejected under secret)" "401" \
    -H "Authorization: Bearer ${GEN_PW}" "http://127.0.0.1:6767/api/status"
assert_http_code "Paseo /api/status (/run/secrets/paseo_password accepted)" "200" \
    -H "Authorization: Bearer ${PASEO_SECRET_PW}" "http://127.0.0.1:6767/api/status"

# Local-daemon paseo hub status via exec under /run/secrets/paseo_password (also has PASEO_PASSWORD="" in exec env)
set +e
PASEO_HUB_SECRET_STATUS_OUT="$(timeout 30 docker compose -f docker-compose.yml -f /tmp/ci-paseo-secret.compose.yml \
    --profile paseo exec -T paseo-server paseo hub status 2>&1)"
PASEO_HUB_SECRET_STATUS_RC=$?
set -e
summary_block "paseo-server offline paseo hub status (/run/secrets/paseo_password)" "${PASEO_HUB_SECRET_STATUS_OUT}"
[ "${PASEO_HUB_SECRET_STATUS_RC}" -eq 0 ] \
    || { echo "${PASEO_HUB_SECRET_STATUS_OUT}"; fail "paseo hub status failed under /run/secrets/paseo_password (rc=${PASEO_HUB_SECRET_STATUS_RC})"; }
printf '%s\n' "${PASEO_HUB_SECRET_STATUS_OUT}" | grep -q "not_connected" \
    || { echo "${PASEO_HUB_SECRET_STATUS_OUT}"; fail "paseo hub status did not report not_connected under /run/secrets/paseo_password"; }
if printf '%s\n' "${PASEO_HUB_SECRET_STATUS_OUT}" | grep -qE "AUTH_REQUIRED|AUTH_FAILED|DAEMON_UNREACHABLE|Error:"; then
    echo "${PASEO_HUB_SECRET_STATUS_OUT}"
    fail "paseo hub status emitted auth/daemon error under /run/secrets/paseo_password"
fi
echo "[OK] paseo-server exec paseo hub status verified under /run/secrets/paseo_password (not_connected via local-credential)"

PASEO_OVERRIDE_PW="ci-explicit-paseo-password-999"
PASEO_PASSWORD="${PASEO_OVERRIDE_PW}" docker compose -f docker-compose.yml -f /tmp/ci-paseo-secret.compose.yml \
    --profile paseo up -d --force-recreate paseo-server
wait_http "paseo-server (override password over secret)" "http://127.0.0.1:6767/api/health" 45
assert_http_code "Paseo /api/status (secret pw rejected under PASEO_PASSWORD)" "401" \
    -H "Authorization: Bearer ${PASEO_SECRET_PW}" "http://127.0.0.1:6767/api/status"
assert_http_code "Paseo /api/status (explicit PASEO_PASSWORD accepted)" "200" \
    -H "Authorization: Bearer ${PASEO_OVERRIDE_PW}" "http://127.0.0.1:6767/api/status"
sudo rm -f /tmp/ci-paseo-secret /tmp/ci-paseo-secret.compose.yml
echo "[OK] Paseo Server stale PID recovery, 3-tier password precedence, Web UI and /api/status auth verified"

# Local paseo-relay hardening, endpoints & isolated network (paseo_relay_net only, NOT agent_net)
docker compose --profile paseo-relay up -d paseo-relay
wait_http "paseo-relay /ready" "http://127.0.0.1:4000/ready" 45
assert_hardened_relay paseo-relay

test "$(curl -sf http://127.0.0.1:4000/health)" = '{"status":"ok"}' \
    || fail "paseo-relay /health returned unexpected payload"
test "$(curl -sf http://127.0.0.1:4000/ready)" = '{"status":"ready"}' \
    || fail "paseo-relay /ready returned unexpected payload"
RELAY_METRICS="$(curl -sf http://127.0.0.1:4000/metrics)"
printf '%s\n' "${RELAY_METRICS}" | grep -q '^paseo_relay_ready 1$' \
    || fail "paseo-relay /metrics missing paseo_relay_ready 1"

RELAY_NETS="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' paseo-relay | xargs)"
printf '%s' "${RELAY_NETS}" | grep -q "paseo_relay_net" \
    || fail "paseo-relay is not attached to paseo_relay_net (got: ${RELAY_NETS})"
if printf '%s' "${RELAY_NETS}" | grep -q "agent_net"; then
    fail "paseo-relay must NEVER be attached to agent_net (got: ${RELAY_NETS})"
fi
if docker compose exec -T agent getent hosts paseo-relay >/dev/null 2>&1; then
    fail "agent must not be able to resolve isolated paseo-relay"
fi
if docker exec paseo-relay /app/bin/paseo_relay eval 'case :gen_tcp.connect(~c"172.28.0.10", 9222, [], 2000) do {:ok, _} -> System.halt(0); _ -> System.halt(1) end' >/dev/null 2>&1; then
    fail "paseo-relay must not be able to reach internal moli on agent_net (172.28.0.10:9222)"
fi
echo "[OK] paseo-relay isolated on paseo_relay_net (no agent_net access, agent cannot resolve paseo-relay)"

# Live handshake: connect paseo-server -> local paseo-relay over paseo_relay_net
PASEO_PASSWORD="${PASEO_OVERRIDE_PW}" \
PASEO_RELAY_ENABLED=true \
PASEO_RELAY_ENDPOINT=paseo-relay:4000 \
PASEO_RELAY_USE_TLS=false \
    docker compose --profile paseo up -d --force-recreate paseo-server
wait_http "paseo-server (with local relay)" "http://127.0.0.1:6767/api/health" 45

RELAY_CONNECTED=false
RELAY_WS_METRIC=""
for _ in $(seq 1 30); do
    RELAY_WS_METRIC="$(curl -sf http://127.0.0.1:4000/metrics | grep -E '^paseo_relay_active_(websockets|sessions) ' || true)"
    WS_COUNT="$(printf '%s\n' "${RELAY_WS_METRIC}" | awk '/^paseo_relay_active_websockets /{print $2}')"
    if [ -n "${WS_COUNT}" ] && awk -v n="${WS_COUNT}" 'BEGIN { exit !(n >= 1) }'; then
        RELAY_CONNECTED=true
        break
    fi
    sleep 1
done
echo "${RELAY_WS_METRIC}"
summary_block "paseo-server -> local paseo-relay live handshake metrics" "${RELAY_WS_METRIC}"
test "${RELAY_CONNECTED}" = "true" \
    || fail "paseo-server did not establish an active WebSocket on local paseo-relay within 30s"
echo "[OK] paseo-server <-> paseo-relay live WebSocket handshake verified (active_websockets >= 1)"

# ==============================================================================
# Phase 6: Standalone Distroless moli & Cross-Network Client (examples/moli-standalone/)
# ==============================================================================
log "Phase 6: Standalone Distroless moli & Cross-Network Client"

standalone_compose docker-compose.yml up -d
wait_http "moli-standalone" "http://172.29.0.10:9222/json/version" 45
assert_distroless_moli moli-standalone

CLIENT_JSON="$(standalone_compose client-example.compose.yml run --rm -T my-app)"
echo "${CLIENT_JSON}" | jq .
echo "${CLIENT_JSON}" | jq -e '.webSocketDebuggerUrl | contains("172.29.0.10:9222")' >/dev/null \
    || fail "Standalone moli client did not receive expected 172.29.0.10:9222 endpoint"
echo "[OK] Standalone Distroless moli and cross-network client verified"

# ==============================================================================
# Phase 7: Public Distroless moli + Real caddy-docker-proxy Auth & CSWSH (examples/moli-public/)
# ==============================================================================
log "Phase 7: Public Distroless moli + caddy-docker-proxy Reverse Proxy & Auth"

docker network create --subnet "${CADDY_SUBNET}" "${CADDY_NETWORK}"
docker run -d \
    --name "${CADDY_CONTAINER}" \
    --network "${CADDY_NETWORK}" \
    -p "127.0.0.1:${CADDY_PORT}:80" \
    -v /var/run/docker.sock:/var/run/docker.sock:ro \
    lucaslorentz/caddy-docker-proxy:2.9-alpine

public_compose up -d

PROXY_READY=false
CODE="none"
for _ in $(seq 1 45); do
    CODE="$(curl -s -o /tmp/ci-resp.body -w '%{http_code}' \
        -H "Host: moli.localhost" \
        -H "Authorization: Bearer ${MOLI_PUBLIC_TOKEN}" \
        "${PROXY_BASE}/json/version" || true)"
    if [ "${CODE}" = "200" ] && jq -e '.webSocketDebuggerUrl | length > 0' /tmp/ci-resp.body >/dev/null 2>&1; then
        PROXY_READY=true
        break
    fi
    sleep 1
done
if [ "${PROXY_READY}" != "true" ]; then
    docker exec "${CADDY_CONTAINER}" cat /config/caddy/Caddyfile.autosave 2>/dev/null || true
    fail "caddy-docker-proxy did not become ready for moli.localhost (last HTTP ${CODE})"
fi

assert_distroless_moli moli-public

MOLI_PUB_NETS="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' moli-public | xargs)"
test "${MOLI_PUB_NETS}" = "${CADDY_NETWORK}" \
    || fail "moli-public must only be attached to ${CADDY_NETWORK}, got: ${MOLI_PUB_NETS}"
echo "[OK] moli-public is attached only to ${CADDY_NETWORK}"

assert_http_code "No auth token" "401" \
    -H "Host: moli.localhost" "${PROXY_BASE}/json/version"

assert_http_code "Wrong Bearer token" "401" \
    -H "Host: moli.localhost" -H "Authorization: Bearer wrong-token" "${PROXY_BASE}/json/version"

assert_http_code "Wrong Query token" "401" \
    -H "Host: moli.localhost" "${PROXY_BASE}/json/version?token=wrong-token"

assert_http_code "Valid Bearer token + Origin header (CSWSH block)" "403" \
    -H "Host: moli.localhost" -H "Origin: https://evil.example" \
    -H "Authorization: Bearer ${MOLI_PUBLIC_TOKEN}" "${PROXY_BASE}/json/version"

assert_http_code "Valid Query token + Origin header (CSWSH block)" "403" \
    -H "Host: moli.localhost" -H "Origin: https://evil.example" \
    "${PROXY_BASE}/json/version?token=${MOLI_PUBLIC_TOKEN}"

assert_http_code "Valid Query token" "200" \
    -H "Host: moli.localhost" "${PROXY_BASE}/json/version?token=${MOLI_PUBLIC_TOKEN}"
jq -e '.webSocketDebuggerUrl | length > 0' /tmp/ci-resp.body >/dev/null \
    || fail "Query auth response missing webSocketDebuggerUrl"

assert_http_code "Valid Bearer token" "200" \
    -H "Host: moli.localhost" -H "Authorization: Bearer ${MOLI_PUBLIC_TOKEN}" "${PROXY_BASE}/json/version"
WS_URL="$(jq -r '.webSocketDebuggerUrl' /tmp/ci-resp.body)"
WS_PATH="/${WS_URL#ws://*/}"
echo "Upstream webSocketDebuggerUrl: ${WS_URL} -> rewritten path: ${WS_PATH}"

ws_handshake() {
    curl -s -i -N --http1.1 --max-time 5 \
        -H "Host: moli.localhost" \
        -H "Connection: Upgrade" \
        -H "Upgrade: websocket" \
        -H "Sec-WebSocket-Version: 13" \
        -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
        "$@" 2>/dev/null | head -n 1 || true
}

WS_STATUS="$(ws_handshake "${PROXY_BASE}${WS_PATH}?token=${MOLI_PUBLIC_TOKEN}")"
echo "WebSocket (query token): ${WS_STATUS}"
printf '%s' "${WS_STATUS}" | grep -q " 101" || fail "WebSocket upgrade with query token did not return 101"

WS_STATUS="$(ws_handshake -H "Origin: https://evil.example" "${PROXY_BASE}${WS_PATH}?token=${MOLI_PUBLIC_TOKEN}")"
echo "WebSocket (query token + Origin): ${WS_STATUS}"
printf '%s' "${WS_STATUS}" | grep -q " 403" || fail "WebSocket upgrade with Origin header was not blocked with 403"

WS_STATUS="$(ws_handshake "${PROXY_BASE}${WS_PATH}")"
echo "WebSocket (no token): ${WS_STATUS}"
printf '%s' "${WS_STATUS}" | grep -q " 401" || fail "WebSocket upgrade without token was not rejected with 401"
echo "[OK] WebSocket upgrade auth & CSWSH checks passed"

# ==============================================================================
# Phase 7b: Public Paseo Relay + Real caddy-docker-proxy DMZ (examples/paseo-relay/)
# ==============================================================================
log "Phase 7b: Public Paseo Relay + caddy-docker-proxy DMZ"

relay_public_compose up -d

# Note: Caddy's :80 listener is already open from Phase 7 (moli.localhost) and returns an empty-body
# HTTP 200 for unmatched Host headers before caddy-docker-proxy reloads relay.localhost.
# Always verify the exact upstream /ready JSON body so we wait for both Caddy reload and BEAM startup.
RELAY_PROXY_READY=false
RELAY_PROXY_CODE="none"
RELAY_PROXY_BODY=""
for _ in $(seq 1 45); do
    RELAY_PROXY_CODE="$(curl -s -o /tmp/ci-resp.body -w '%{http_code}' \
        -H "Host: relay.localhost" "${PROXY_BASE}/ready" || true)"
    RELAY_PROXY_BODY="$(cat /tmp/ci-resp.body 2>/dev/null || true)"
    if [ "${RELAY_PROXY_CODE}" = "200" ] && [ "${RELAY_PROXY_BODY}" = '{"status":"ready"}' ]; then
        RELAY_PROXY_READY=true
        break
    fi
    sleep 1
done
if [ "${RELAY_PROXY_READY}" != "true" ]; then
    echo "Last /ready response: HTTP ${RELAY_PROXY_CODE}, body='${RELAY_PROXY_BODY}'"
    docker exec "${CADDY_CONTAINER}" cat /config/caddy/Caddyfile.autosave 2>/dev/null || true
    fail "caddy-docker-proxy + paseo-relay-public did not become ready for relay.localhost (last HTTP ${RELAY_PROXY_CODE})"
fi

assert_hardened_relay paseo-relay-public

RELAY_PUB_NETS="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' paseo-relay-public | xargs)"
test "${RELAY_PUB_NETS}" = "${CADDY_NETWORK}" \
    || fail "paseo-relay-public must only be attached to ${CADDY_NETWORK}, got: ${RELAY_PUB_NETS}"
echo "[OK] paseo-relay-public is attached only to ${CADDY_NETWORK}"

assert_http_code "Public relay /metrics blocked" "403" \
    -H "Host: relay.localhost" "${PROXY_BASE}/metrics"
assert_http_code "Public relay /metrics/subpath blocked" "403" \
    -H "Host: relay.localhost" "${PROXY_BASE}/metrics/foo"
assert_http_code "Public relay /health allowed" "200" \
    -H "Host: relay.localhost" "${PROXY_BASE}/health"
test "$(cat /tmp/ci-resp.body)" = '{"status":"ok"}' \
    || fail "Public relay /health returned unexpected payload"
assert_http_code "Public relay /ready allowed" "200" \
    -H "Host: relay.localhost" "${PROXY_BASE}/ready"
test "$(cat /tmp/ci-resp.body)" = '{"status":"ready"}' \
    || fail "Public relay /ready returned unexpected payload"

# Verify browser Origin is permitted on /ws and spoofed internal routing headers are stripped by Caddy
RELAY_WS_STATUS="$(curl -s -i -N --http1.1 --max-time 5 \
    -H "Host: relay.localhost" \
    -H "Origin: https://app.paseo.sh" \
    -H "x-paseo-rerouted: 1" \
    -H "x-reroute-target: forged-node" \
    -H "Connection: Upgrade" \
    -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" \
    -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    "${PROXY_BASE}/ws?role=server&serverId=ci-caddy-ws-test" 2>/dev/null | head -n 1 || true)"
echo "Public relay WebSocket (/ws with Origin): ${RELAY_WS_STATUS}"
printf '%s' "${RELAY_WS_STATUS}" | grep -q " 101" \
    || fail "Public relay WebSocket upgrade through Caddy did not return 101"

CADDYFILE_LIVE="$(docker exec "${CADDY_CONTAINER}" cat /config/caddy/Caddyfile.autosave 2>/dev/null || true)"
printf '%s' "${CADDYFILE_LIVE}" | grep -q -- "header_up -x-paseo-rerouted" \
    || { echo "${CADDYFILE_LIVE}"; fail "Caddyfile missing header_up -x-paseo-rerouted"; }
printf '%s' "${CADDYFILE_LIVE}" | grep -q -- "header_up -x-reroute-target" \
    || { echo "${CADDYFILE_LIVE}"; fail "Caddyfile missing header_up -x-reroute-target"; }
echo "[OK] Public Paseo Relay DMZ (/metrics 403, /health & /ready 200, /ws 101, internal headers stripped) verified"

# ==============================================================================
# Phase 8: moli-public --block-private-networks (SSRF) Enforcement via Real CDP Navigation
# ==============================================================================
log "Phase 8: moli-public --block-private-networks Enforcement"

python3 -m venv "${CDP_VENV}"
"${CDP_VENV}/bin/pip" install --quiet --disable-pip-version-check websocket-client==1.8.0

docker run -d --name "${PRIVATE_FIXTURE}" --network "${CADDY_NETWORK}" --ip "${PRIVATE_FIXTURE_IP}" \
    --read-only --tmpfs /www --cap-drop ALL --security-opt no-new-privileges:true \
    busybox:1.37 sh -c "echo '<html><head><title>${PRIVATE_MARKER}</title></head><body><h1>${PRIVATE_MARKER}</h1></body></html>' > /www/index.html && exec httpd -f -p 8080 -h /www"

docker run -d --name "${CONTROL_MOLI}" --network "${CADDY_NETWORK}" --ip "${CONTROL_MOLI_IP}" \
    --read-only --tmpfs /tmp:size=256m,noexec,nosuid --shm-size 512m \
    --cap-drop ALL --security-opt no-new-privileges:true \
    moli-browser:local serve --host "${CONTROL_MOLI_IP}" --port 9222

wait_http "control moli" "http://${CONTROL_MOLI_IP}:9222/json/version" 30

probe_control() {
    "${CDP_VENV}/bin/python" tests/cdp_probe.py --http-base "http://${CONTROL_MOLI_IP}:9222" "$@"
}
probe_public() {
    "${CDP_VENV}/bin/python" tests/cdp_probe.py --http-base "${PROXY_BASE}" \
        --host-header moli.localhost --token "${MOLI_PUBLIC_TOKEN}" "$@"
}
show_probe() {
    echo "--- $1 ---"
    printf '%s' "$2" | jq -c '{navigate, evaluateError, probeError, text: (.text // "" | .[0:300])}' 2>/dev/null || printf '%s\n' "$2"
}

PRIVATE_URL="http://${PRIVATE_FIXTURE_IP}:8080/"
CONTROL_PRIV="$(probe_control --url "${PRIVATE_URL}" --expect "${PRIVATE_MARKER}")" \
    || { show_probe "control -> ${PRIVATE_URL}" "${CONTROL_PRIV}"; fail "CDP probe against control moli failed"; }
show_probe "control -> ${PRIVATE_URL}" "${CONTROL_PRIV}"
printf '%s' "${CONTROL_PRIV}" | grep -q "${PRIVATE_MARKER}" \
    || fail "Control moli could not render the private fixture; the block test would be meaningless"

PUBLIC_PRIV="$(probe_public --url "${PRIVATE_URL}" --expect "${PRIVATE_MARKER}")" \
    || { show_probe "moli-public -> ${PRIVATE_URL}" "${PUBLIC_PRIV}"; fail "CDP probe through Caddy against moli-public failed"; }
show_probe "moli-public -> ${PRIVATE_URL}" "${PUBLIC_PRIV}"
if printf '%s' "${PUBLIC_PRIV}" | grep -q "${PRIVATE_MARKER}"; then
    fail "moli-public rendered a private-network page (${PRIVATE_URL}); --block-private-networks is NOT enforced"
fi
echo "[OK] moli-public blocked RFC1918 target ${PRIVATE_URL}"

LOOPBACK_URL="http://127.0.0.1:9222/json/version"
PUBLIC_LOOP="$(probe_public --url "${LOOPBACK_URL}" --expect "webSocketDebuggerUrl")" \
    || { show_probe "moli-public -> ${LOOPBACK_URL}" "${PUBLIC_LOOP}"; fail "CDP probe (loopback) failed"; }
show_probe "moli-public -> ${LOOPBACK_URL}" "${PUBLIC_LOOP}"
if printf '%s' "${PUBLIC_LOOP}" | grep -q "webSocketDebuggerUrl"; then
    fail "moli-public reached its own loopback CDP endpoint (${LOOPBACK_URL}); loopback is NOT blocked"
fi
echo "[OK] moli-public blocked loopback target ${LOOPBACK_URL}"

METADATA_URL="http://169.254.169.254/metadata/instance?api-version=2021-02-01"
CONTROL_META="$(probe_control --url "${METADATA_URL}" --wait 6 || true)"
show_probe "control -> ${METADATA_URL}" "${CONTROL_META}"
CONTROL_META_TEXT="$(printf '%s' "${CONTROL_META}" | jq -r '.text // ""' 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ *//' | cut -c1-40)"

PUBLIC_META="$(probe_public --url "${METADATA_URL}" --wait 6)" \
    || { show_probe "moli-public -> ${METADATA_URL}" "${PUBLIC_META}"; fail "CDP probe (metadata) failed"; }
show_probe "moli-public -> ${METADATA_URL}" "${PUBLIC_META}"

if [ -n "${CONTROL_META_TEXT}" ]; then
    if printf '%s' "${PUBLIC_META}" | jq -r '.text // ""' | tr -s '[:space:]' ' ' | grep -qF "${CONTROL_META_TEXT}"; then
        fail "moli-public returned the same metadata response as the control moli; 169.254.169.254 is NOT blocked"
    fi
    echo "[OK] moli-public blocked link-local metadata endpoint (control saw: '${CONTROL_META_TEXT}')"
else
    echo "[WARN] Control moli got no response from ${METADATA_URL} on this runner; metadata check is inconclusive (not counted as pass)"
fi

# ==============================================================================
# Phase 9: Rootful UID 0 Safety Guard (misuse of :rootless image or --user 0:0)
# ==============================================================================
log "Phase 9: Rootful UID 0 Safety Guard"

# Build a lightweight :rootless image (reuses base-common cache) and verify its baked-in USER root refuses rootful startup
docker build \
    --build-arg RUNTIME_MODE=rootless \
    --build-arg INSTALL_ANTIGRAVITY=false \
    -t agent-workstation:rootless-guard-test \
    -f Dockerfile.agent .

assert_guard_refused() {
    local desc="$1"
    shift
    local out rc=0
    set +e
    out="$(timeout 30 "$@" 2>&1)"
    rc=$?
    set -e
    echo "--- rootful guard (${desc}) rc=${rc} ---"
    echo "${out}"
    [ "${rc}" -ne 124 ] || fail "${desc} hung instead of refusing rootful UID 0 startup"
    [ "${rc}" -ne 0 ] || fail "${desc} must refuse to start as UID 0 on rootful Docker"
    printf '%s' "${out}" | grep -q "Refusing to start as UID 0 in a rootful Docker daemon" \
        || fail "${desc} did not print expected rootful UID 0 refusal message"
    echo "[OK] ${desc} refused rootful UID 0 startup"
}

assert_guard_refused "agent:rootless image" docker run --rm agent-workstation:rootless-guard-test true
assert_guard_refused "agent (--user 0:0)" docker compose run --rm -T --no-deps --user 0:0 agent true
assert_guard_refused "multica-edge (--user 0:0)" docker compose --profile multica run --rm -T --no-deps --user 0:0 multica-edge
assert_guard_refused "orca-server (--user 0:0)" docker compose --profile orca run --rm -T --no-deps --user 0:0 orca-server
assert_guard_refused "paseo-server (--user 0:0)" docker compose --profile paseo run --rm -T --no-deps --user 0:0 paseo-server

# Migration script must refuse on rootful Docker (chown 0:0 would hand files to real host root)
OWNER_BEFORE="$(stat -c '%u:%g' data/workspace)"
set +e
MIGRATE_OUT="$(bash scripts/rootless-fix-data-ownership.sh 2>&1)"
MIGRATE_RC=$?
set -e
echo "${MIGRATE_OUT}"
[ "${MIGRATE_RC}" -ne 0 ] || fail "rootless-fix-data-ownership.sh must refuse to run on rootful Docker"
printf '%s' "${MIGRATE_OUT}" | grep -q "not running in rootless mode" \
    || fail "rootless-fix-data-ownership.sh did not print expected rootful refusal"
test "$(stat -c '%u:%g' data/workspace)" = "${OWNER_BEFORE}" \
    || fail "rootless-fix-data-ownership.sh changed ownership on rootful Docker"
echo "[OK] Migration script refused on rootful Docker without touching data"

log "ALL ROOTFUL FUNCTIONAL TESTS PASSED!"
