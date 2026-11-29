#!/usr/bin/env bash
set -euo pipefail

# 若挂载了 PAT 密钥文件且尚未登录，自动完成无头初始化
if [ -f "/run/secrets/multica_pat" ] && ! multica --profile container auth status >/dev/null 2>&1; then
    multica --profile container login --token < /run/secrets/multica_pat
    if [ -n "${MULTICA_WORKSPACE_SLUG:-}" ]; then
        multica --profile container workspace switch "${MULTICA_WORKSPACE_SLUG}"
    fi
fi

# 复用底座初始化脚本后，前台 PID 1 启动 Multica 边缘运行时
exec /usr/local/bin/entrypoint.sh \
    multica --profile container daemon start --foreground --no-auto-update "$@"