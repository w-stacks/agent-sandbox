#!/usr/bin/env bash
set -euo pipefail

# 读取 /proc/self/uid_map 中容器 UID 0 对应的宿主机 UID（读取失败时输出空串）
outside_uid_of_root() {
    local in_uid out_uid _len
    if [ -r /proc/self/uid_map ]; then
        while read -r in_uid out_uid _len; do
            if [ "${in_uid}" = "0" ]; then
                printf '%s' "${out_uid}"
                return 0
            fi
        done < /proc/self/uid_map
    fi
}

ROOT_OUTSIDE_UID="$(outside_uid_of_root)"
CURRENT_UID="$(id -u)"
CURRENT_GID="$(id -g)"

# 是否运行在用户命名空间内（Rootless Docker / userns-remap：容器 UID 0 映射到宿主机非 0 UID）
in_user_namespace() {
    [ -n "${ROOT_OUTSIDE_UID}" ] && [ "${ROOT_OUTSIDE_UID}" != "0" ]
}

# 1. 防止在普通 Rootful Docker 下误用 :rootless 镜像或 docker-compose.rootless.yml（容器 UID 0 映射到宿主机真实 root 0）
if [ "${CURRENT_UID}" -eq 0 ] && ! in_user_namespace; then
    cat >&2 <<'EOF'
[agent-sandbox] ERROR: Refusing to start as UID 0 in a rootful Docker daemon (container UID 0 maps to host root 0).
Use the standard non-root images with docker-compose.yml on rootful Docker; use :rootless images and docker-compose.rootless.yml only under Rootless Docker where container UID 0 maps to your unprivileged host user.
EOF
    exit 1
fi

# 2. Rootless Docker 下使用了普通非 root 镜像：非 0 UID 在宿主机上会落到 subuid，挂载目录属主将与宿主机不一致
if [ "${CURRENT_UID}" -ne 0 ] && in_user_namespace; then
    cat >&2 <<EOF
[agent-sandbox] WARN: Running as UID ${CURRENT_UID} inside a user namespace (Rootless Docker or userns-remap).
Files written to bind mounts will be owned by a subordinate UID on the host, not by your host user.
On Rootless Docker, use the dedicated :rootless image variant with: docker compose -f docker-compose.rootless.yml up -d
EOF
fi

# 3. 检查已挂载的持久化目录是否可写、属主是否与当前 UID 一致（仅告警，不阻断启动）
check_mount_ownership() {
    local dirs=(
        /workspace
        "${HOME}/.gemini" "${HOME}/.claude" "${HOME}/.codex" "${HOME}/.config/goose"
        "${HOME}/.pi" "${HOME}/.agents" "${HOME}/.local/share/mise" "${HOME}/.cache/mise"
        "${HOME}/.multica" "${HOME}/multica_workspaces_container" "${HOME}/.config/orca"
    )
    local problems=()
    local d probe foreign
    [ -r /proc/self/mountinfo ] || return 0
    for d in "${dirs[@]}"; do
        [ -d "${d}" ] || continue
        # 仅检查实际的挂载点（mountinfo 第 5 列为挂载点路径），不依赖 util-linux 的 mountpoint
        awk -v d="${d}" '$5 == d { found = 1 } END { exit !found }' /proc/self/mountinfo || continue
        probe="${d}/.agent-sandbox-write-test.$$"
        if ( : > "${probe}" ) 2>/dev/null; then
            rm -f "${probe}"
        else
            problems+=("${d}: not writable by UID ${CURRENT_UID}")
            continue
        fi
        foreign="$(find "${d}" -xdev -maxdepth 3 ! -uid "${CURRENT_UID}" -print -quit 2>/dev/null || true)"
        if [ -n "${foreign}" ]; then
            problems+=("${d}: contains files not owned by UID ${CURRENT_UID} (e.g. ${foreign})")
        fi
    done
    [ "${#problems[@]}" -eq 0 ] && return 0

    {
        echo "[agent-sandbox] WARN: Persistent mount ownership mismatch detected:"
        printf '  - %s\n' "${problems[@]}"
        if [ "${CURRENT_UID}" -eq 0 ] && in_user_namespace; then
            echo "Rootless Docker fix: stop the stack, then run on the host: ./scripts/rootless-fix-data-ownership.sh"
        elif in_user_namespace; then
            echo "Rootless Docker fix: switch to docker-compose.rootless.yml (:rootless images), stop the stack, then run on the host: ./scripts/rootless-fix-data-ownership.sh"
        else
            echo "Rootful Docker fix: run on the host: sudo chown -R ${CURRENT_UID}:${CURRENT_GID} data"
        fi
    } >&2
}

check_mount_ownership

# 4. 提示已显式开启 Claude Code 的 root 限制豁免（仅 Rootless UID 0 下有意义）
if [ "${IS_SANDBOX:-}" = "1" ] && [ "${CURRENT_UID}" -eq 0 ]; then
    echo "[agent-sandbox] NOTICE: IS_SANDBOX=1 is set; Claude Code will allow --dangerously-skip-permissions as (namespaced) UID 0." >&2
fi

if command -v agy >/dev/null 2>&1; then
    AGY_SETTINGS="${HOME}/.gemini/antigravity-cli/settings.json"
    if [ ! -f "${AGY_SETTINGS}" ]; then
        if ! { mkdir -p "$(dirname "${AGY_SETTINGS}")" \
            && printf '{\n  "enableTerminalSandbox": true\n}\n' > "${AGY_SETTINGS}"; } 2>/dev/null; then
            echo "[agent-sandbox] WARN: could not create ${AGY_SETTINGS} (permission denied)" >&2
        fi
    fi
fi

# 将镜像内的 Codex 程序包目录安全映射到持久化状态目录
# 若目标缺失或为旧软链（例如从 /home/agent 迁移到 /root），安全更新指向；不覆盖真实目录
if [ -d "${HOME}/.local/share/codex/packages" ]; then
    if [ ! -e "${HOME}/.codex/packages" ] || [ -L "${HOME}/.codex/packages" ]; then
        ln -sfn "${HOME}/.local/share/codex/packages" "${HOME}/.codex/packages" 2>/dev/null \
            || echo "[agent-sandbox] WARN: could not link ${HOME}/.codex/packages (permission denied)" >&2
    fi
fi

exec "$@"
