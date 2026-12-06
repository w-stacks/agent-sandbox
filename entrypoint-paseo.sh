#!/usr/bin/env bash
set -euo pipefail

# 先执行底座守卫与基础初始化（防止 Rootful Docker 下误以 UID 0 启动、校验持久化目录属主、映射 Codex 软链）
/usr/local/bin/entrypoint.sh true

PASEO_RT="${HOME}/.local/share/paseo-runtime"
NODE_BIN="${PASEO_RT}/node-bin/node"
SERVER_ENTRY_FILE="${PASEO_RT}/server-entry"

: "${PASEO_HOME:=${HOME}/.paseo}"
: "${PASEO_LISTEN:=0.0.0.0:6767}"
: "${PASEO_WEB_UI_ENABLED:=true}"
: "${PASEO_LOG_FORMAT:=json}"
: "${PASEO_LOG_LEVEL:=info}"
# 显式默认关闭中继，避免旧版配置兼容回退悄悄外连 relay.paseo.sh
: "${PASEO_RELAY_ENABLED:=false}"

export PASEO_HOME PASEO_LISTEN PASEO_WEB_UI_ENABLED PASEO_LOG_FORMAT PASEO_LOG_LEVEL PASEO_RELAY_ENABLED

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

# 密码来源优先级：
#   1. PASEO_PASSWORD 环境变量
#   2. /run/secrets/paseo_password 密钥文件
#   3. ${PASEO_HOME}/.generated-password（自动生成 32 字节随机 base64url，权限 0600，绝不打印明文）
GENERATED_PW_FILE="${PASEO_HOME}/.generated-password"
if [ -n "${PASEO_PASSWORD:-}" ]; then
    export PASEO_PASSWORD
elif [ -r "/run/secrets/paseo_password" ]; then
    SECRET_PW="$(tr -d '\r\n' < /run/secrets/paseo_password)"
    if [ -z "${SECRET_PW}" ]; then
        echo "[paseo-server] ERROR: /run/secrets/paseo_password is empty." >&2
        exit 1
    fi
    export PASEO_PASSWORD="${SECRET_PW}"
else
    if [ -f "${GENERATED_PW_FILE}" ] && [ -s "${GENERATED_PW_FILE}" ]; then
        GENERATED_PW="$(tr -d '\r\n' < "${GENERATED_PW_FILE}")"
        if [ -z "${GENERATED_PW}" ]; then
            echo "[paseo-server] ERROR: ${GENERATED_PW_FILE} is empty; remove it or set PASEO_PASSWORD." >&2
            exit 1
        fi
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
  - Rootless Docker: use docker-compose.rootless.yml and run ./scripts/rootless-fix-data-ownership.sh
EOF
            exit 1
        fi
        export PASEO_PASSWORD="$(tr -d '\r\n' < "${GENERATED_PW_FILE}")"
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

echo "[paseo-server] starting daemon on ${PASEO_LISTEN} (web UI: ${PASEO_WEB_UI_ENABLED}, relay: ${PASEO_RELAY_ENABLED})" >&2
exec "${NODE_BIN}" "${SERVER_ENTRY}" "$@"
