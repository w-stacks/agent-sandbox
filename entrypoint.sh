#!/usr/bin/env bash
set -euo pipefail

# 防止在普通 Rootful Docker 下误用 docker-compose.rootless.yml（容器 UID 0 映射到宿主机真实 root 0）
guard_rootless_uid0() {
    if [ "$(id -u)" -ne 0 ]; then
        return 0
    fi
    local outside_uid=""
    if [ -r /proc/self/uid_map ]; then
        while read -r in_uid out_uid _len; do
            if [ "${in_uid}" = "0" ]; then
                outside_uid="${out_uid}"
                break
            fi
        done < /proc/self/uid_map
    fi
    if [ -z "${outside_uid}" ] || [ "${outside_uid}" = "0" ]; then
        cat >&2 <<'EOF'
[agent-sandbox] ERROR: Refusing to start as UID 0 in a rootful Docker daemon (container UID 0 maps to host root 0).
Remove docker-compose.rootless.yml when running on rootful Docker; use it only under Rootless Docker where container UID 0 maps to your unprivileged host user.
EOF
        exit 1
    fi
}

guard_rootless_uid0

if command -v agy >/dev/null 2>&1; then
    AGY_SETTINGS="${HOME}/.gemini/antigravity-cli/settings.json"
    if [ ! -f "${AGY_SETTINGS}" ]; then
        mkdir -p "$(dirname "${AGY_SETTINGS}")"
        printf '{\n  "enableTerminalSandbox": true\n}\n' > "${AGY_SETTINGS}"
    fi
fi

# 将镜像内的 Codex 程序包目录安全映射到持久化状态目录
if [ -d "${HOME}/.local/share/codex/packages" ] && [ ! -e "${HOME}/.codex/packages" ]; then
    ln -s "${HOME}/.local/share/codex/packages" "${HOME}/.codex/packages"
fi

exec "$@"
