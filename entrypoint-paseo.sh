#!/usr/bin/env bash
set -euo pipefail

# 先执行底座守卫与基础初始化（防止 Rootful Docker 下误以 UID 0 启动、校验持久化目录属主、收敛 ~/.ssh 权限、映射 Codex 软链）
/usr/local/bin/entrypoint.sh true

PASEO_RT="${HOME}/.local/share/paseo-runtime"
NODE_BIN="${PASEO_RT}/node-bin/node"
SERVER_ENTRY_FILE="${PASEO_RT}/server-entry"

: "${PASEO_HOME:=${HOME}/.paseo}"
# 显式指向调用私有 Node 24 的包装脚本，避免 Paseo 终端与 Agent Hooks 回退解析到带 #!/usr/bin/env -S node 的原始脚本
: "${PASEO_CLI:=${HOME}/.local/bin/paseo}"
: "${PASEO_LISTEN:=0.0.0.0:6767}"
: "${PASEO_WEB_UI_ENABLED:=true}"
: "${PASEO_LOG_FORMAT:=json}"
: "${PASEO_LOG_LEVEL:=info}"
# 显式默认关闭中继，避免旧版配置兼容回退悄悄外连 relay.paseo.sh
: "${PASEO_RELAY_ENABLED:=false}"

export PASEO_HOME PASEO_CLI PASEO_LISTEN PASEO_WEB_UI_ENABLED PASEO_LOG_FORMAT PASEO_LOG_LEVEL PASEO_RELAY_ENABLED

# 清理 Compose 透传的空字符串可选变量，避免覆盖上游配置解析逻辑
for optional_var in \
    PASEO_HOSTNAMES \
    PASEO_RELAY_ENDPOINT \
    PASEO_RELAY_PUBLIC_ENDPOINT \
    PASEO_RELAY_USE_TLS \
    PASEO_RELAY_PUBLIC_USE_TLS; do
    if [ -z "${!optional_var:-}" ]; then
        unset "${optional_var}"
    fi
done

# 计算字符串 UTF-8 字节长度（纯 Bash 内置，不派生子进程、不在命令行暴露密码）
utf8_byte_len() {
    local LC_ALL=C
    printf '%s' "${#1}"
}

# 校验密码非纯空白（上游 config.js 会执行 .trim()，纯空白字符串会被静默当成无密码启动）且不超过 bcrypt 72 字节上限
validate_paseo_password() {
    local src="$1"
    local val="$2"
    local byte_len
    if [[ ! "${val}" =~ [^[:space:]] ]]; then
        echo "[paseo-server] ERROR: ${src} cannot be empty or whitespace-only." >&2
        exit 1
    fi
    byte_len="$(utf8_byte_len "${val}")"
    if [ "${byte_len}" -gt 72 ]; then
        echo "[paseo-server] ERROR: ${src} exceeds Paseo's 72-byte bcrypt limit (${byte_len} UTF-8 bytes)." >&2
        exit 1
    fi
}

# 密码来源优先级（全部经 validate_paseo_password 严格校验，绝不回退为无密码模式）：
#   1. PASEO_PASSWORD 环境变量
#   2. /run/secrets/paseo_password 密钥文件
#   3. ${PASEO_HOME}/.generated-password（自动生成 32 字节随机 base64url = 43 字节，权限 0600，绝不打印明文）
GENERATED_PW_FILE="${PASEO_HOME}/.generated-password"
if [ -n "${PASEO_PASSWORD:-}" ]; then
    validate_paseo_password "PASEO_PASSWORD" "${PASEO_PASSWORD}"
    export PASEO_PASSWORD
elif [ -e "/run/secrets/paseo_password" ]; then
    if [ ! -r "/run/secrets/paseo_password" ]; then
        echo "[paseo-server] ERROR: /run/secrets/paseo_password exists but is not readable by UID $(id -u)." >&2
        exit 1
    fi
    SECRET_PW="$(tr -d '\r\n' < /run/secrets/paseo_password)"
    validate_paseo_password "/run/secrets/paseo_password" "${SECRET_PW}"
    export PASEO_PASSWORD="${SECRET_PW}"
else
    if [ -e "${GENERATED_PW_FILE}" ]; then
        if [ ! -r "${GENERATED_PW_FILE}" ]; then
            echo "[paseo-server] ERROR: ${GENERATED_PW_FILE} exists but is not readable by UID $(id -u)." >&2
            exit 1
        fi
        GENERATED_PW="$(tr -d '\r\n' < "${GENERATED_PW_FILE}")"
        validate_paseo_password "${GENERATED_PW_FILE} (remove it or set PASEO_PASSWORD)" "${GENERATED_PW}"
        export PASEO_PASSWORD="${GENERATED_PW}"
    else
        if ! (
            umask 077
            mkdir -p "${PASEO_HOME}"
            tmp_pw="${GENERATED_PW_FILE}.tmp.$$"
            "${NODE_BIN}" -e 'process.stdout.write(require("node:crypto").randomBytes(32).toString("base64url") + "\n")' > "${tmp_pw}"
            chmod 600 "${tmp_pw}"
            mv -f "${tmp_pw}" "${GENERATED_PW_FILE}"
        ); then
            cat >&2 <<EOF
[paseo-server] ERROR: Failed to persist generated password to ${GENERATED_PW_FILE}.
Refusing to start Paseo without authentication. Check directory ownership of ./data/state/paseo:
  - Rootful Docker: sudo chown -R 1000:1000 data
  - Rootless Docker: use docker-compose.rootless.yml (:rootless images) and run ./scripts/rootless-fix-data-ownership.sh
EOF
            exit 1
        fi
        GENERATED_PW="$(tr -d '\r\n' < "${GENERATED_PW_FILE}")"
        validate_paseo_password "${GENERATED_PW_FILE}" "${GENERATED_PW}"
        export PASEO_PASSWORD="${GENERATED_PW}"
        echo "[paseo-server] NOTICE: generated password stored at ${GENERATED_PW_FILE} (mode 0600)." >&2
    fi
fi

if [ ! -f "${SERVER_ENTRY_FILE}" ]; then
    echo "[paseo-server] ERROR: ${SERVER_ENTRY_FILE} is missing." >&2
    exit 1
fi

SERVER_ENTRY="$(cat "${SERVER_ENTRY_FILE}")"
if [ ! -f "${SERVER_ENTRY}" ]; then
    echo "[paseo-server] ERROR: Paseo server entrypoint not found: ${SERVER_ENTRY}" >&2
    exit 1
fi

# 检查当前容器 PID 命名空间内是否已有私有 Node 进程在运行（通过 /proc/*/exe 解析真实二进制，不受 Node 修改 process.title 影响）
has_running_paseo_node() {
    local exe target_node
    target_node="$(readlink -f "${NODE_BIN}" 2>/dev/null || printf '%s' "${NODE_BIN}")"
    for exe in /proc/[0-9]*/exe; do
        if [ "$(readlink -f "${exe}" 2>/dev/null || true)" = "${target_node}" ]; then
            return 0
        fi
    done
    return 1
}

# 容器异常强杀（SIGKILL）后若遗留陈旧 paseo.pid（例如曾无 --init 以 PID 1 运行，切回 init: true 后 PID 1 为 docker-init），
# 在确认当前 PID 命名空间内无运行中的 Paseo Node 进程时安全清理，同时确保 Rootful <-> Rootless 切换后重写最新 uid / hostname
if [ -e "${PASEO_HOME}/paseo.pid" ] && ! has_running_paseo_node; then
    rm -f "${PASEO_HOME}/paseo.pid" 2>/dev/null || true
fi

echo "[paseo-server] starting daemon on ${PASEO_LISTEN} (web UI: ${PASEO_WEB_UI_ENABLED}, relay: ${PASEO_RELAY_ENABLED})" >&2
exec "${NODE_BIN}" "${SERVER_ENTRY}" "$@"
