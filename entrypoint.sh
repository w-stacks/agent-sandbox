#!/usr/bin/env bash
set -euo pipefail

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