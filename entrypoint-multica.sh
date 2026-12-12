#!/usr/bin/env bash
set -euo pipefail

# 先执行底座守卫与基础初始化（防止 Rootful Docker 下误以 UID 0 启动 multica）
/usr/local/bin/entrypoint.sh true

MULTICA_PROFILE=(--profile container)

print_login_guidance() {
    # entrypoint.sh 已在 Rootful Docker 下拒绝 UID 0，因此此处 UID 0 必然是 Rootless Docker + :rootless 镜像，
    # 提示命令必须指向 docker-compose.rootless.yml，否则用户会在 Rootless 守护进程上误起 UID 1000 镜像并以 subuid 写入凭据
    local compose="docker compose"
    if [ "$(id -u)" -eq 0 ]; then
        compose="docker compose -f docker-compose.rootless.yml"
    fi
    cat >&2 <<EOF
[multica-edge] ERROR: Multica CLI is not authenticated (profile: container).
The daemon cannot start until you log in. Choose one of the following options:

  Option 1 (One-shot token login, recommended):
    ${compose} --profile multica run --rm --entrypoint multica multica-edge \\
      --profile container login --token
    ${compose} --profile multica run --rm --entrypoint multica multica-edge \\
      --profile container workspace switch <workspace-slug>
    ${compose} --profile multica up -d multica-edge

  Option 2 (Automated headless login via secret file):
    Mount your Personal Access Token file to /run/secrets/multica_pat (read-only),
    set MULTICA_WORKSPACE_SLUG in .env, and recreate the container.
EOF
}

# 检测登录状态：0=已登录，1=未登录，2=当前 CLI 版本不支持 `auth status`（无法判断）
# 注意：`multica auth status` 在未登录时也可能返回退出码 0，因此必须同时检查输出文本
check_auth() {
    local out rc=0
    out="$(multica "${MULTICA_PROFILE[@]}" auth status 2>&1)" || rc=$?
    if printf '%s' "${out}" | grep -qiE 'unknown (command|subcommand)|no such (command|subcommand)|unrecognized (command|subcommand)|invalid choice'; then
        return 2
    fi
    if [ "${rc}" -ne 0 ] || printf '%s' "${out}" | grep -qiE 'not (authenticated|logged in|signed in)|unauthenticated|no (credentials|token)'; then
        return 1
    fi
    return 0
}

AUTH_RC=0
check_auth || AUTH_RC=$?

# 若挂载了 PAT 密钥文件且确认未登录，自动完成无头初始化
if [ "${AUTH_RC}" -eq 1 ] && [ -f "/run/secrets/multica_pat" ]; then
    multica "${MULTICA_PROFILE[@]}" login --token < /run/secrets/multica_pat
    if [ -n "${MULTICA_WORKSPACE_SLUG:-}" ]; then
        multica "${MULTICA_PROFILE[@]}" workspace switch "${MULTICA_WORKSPACE_SLUG}"
    fi
    AUTH_RC=0
    check_auth || AUTH_RC=$?
fi

case "${AUTH_RC}" in
    0) ;;
    1)
        # 未登录：输出可操作的解决步骤并以非零状态退出
        print_login_guidance
        exit 1
        ;;
    2)
        # CLI 不支持 `auth status`：不阻断启动，交由守护进程自身报错，避免误伤已登录用户
        echo "[multica-edge] WARN: 'multica auth status' is unsupported by this CLI version; skipping pre-flight auth check." >&2
        ;;
esac

# 底座初始化（守卫与目录检查）已在脚本开头执行过，此处直接以前台 PID 1 启动 Multica 边缘运行时，避免重复告警
exec multica "${MULTICA_PROFILE[@]}" daemon start --foreground --no-auto-update "$@"
