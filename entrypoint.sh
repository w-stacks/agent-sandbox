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

# 返回路径在 /proc/self/mountinfo 中的挂载模式（rw / ro / 空串表示未挂载）
mount_mode() {
    local target="$1"
    [ -r /proc/self/mountinfo ] || return 0
    awk -v d="${target}" '
        $5 == d {
            mode = "rw"
            n = split($6, opts, ",")
            for (i = 1; i <= n; i++) {
                if (opts[i] == "ro") mode = "ro"
            }
            for (i = 7; i <= NF; i++) {
                if ($i == "-") {
                    if (i + 3 <= NF) {
                        m = split($(i + 3), sopts, ",")
                        for (j = 1; j <= m; j++) {
                            if (sopts[j] == "ro") mode = "ro"
                        }
                    }
                    break
                }
            }
        }
        END { if (mode != "") print mode }
    ' /proc/self/mountinfo
}

# 3. 检查已挂载的持久化目录是否可写、属主是否与当前 UID 一致（仅告警，不阻断启动；跳过显式 :ro 挂载）
check_mount_ownership() {
    local dirs=(
        /workspace
        "${HOME}/.gemini" "${HOME}/.claude" "${HOME}/.codex" "${HOME}/.config/goose"
        "${HOME}/.pi" "${HOME}/.agents" "${HOME}/.ssh" "${HOME}/.local/share/mise" "${HOME}/.cache/mise"
        "${HOME}/.multica" "${HOME}/multica_workspaces_container" "${HOME}/.config/orca" "${HOME}/.paseo"
    )
    local problems=()
    local d mode probe foreign
    [ -r /proc/self/mountinfo ] || return 0
    for d in "${dirs[@]}"; do
        [ -d "${d}" ] || continue
        mode="$(mount_mode "${d}")"
        # 仅检查实际挂载点，并跳过显式 :ro 只读挂载（例如通过 override 只读挂载宿主机 ~/.ssh:ro）
        [ "${mode}" = "rw" ] || continue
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

# 4. 收敛持久化 ~/.ssh 目录及内部关键文件权限以满足 OpenSSH 严格校验（非致命，跳过 :ro 只读挂载与非本人属主文件）
normalize_ssh_permissions() {
    local ssh_dir="${HOME}/.ssh"
    local mode f first_line
    [ -d "${ssh_dir}" ] && [ ! -L "${ssh_dir}" ] || return 0
    [ "$(mount_mode "${ssh_dir}")" != "ro" ] || return 0

    if [ "$(stat -c '%u' "${ssh_dir}" 2>/dev/null || true)" = "${CURRENT_UID}" ]; then
        mode="$(stat -c '%a' "${ssh_dir}" 2>/dev/null || true)"
        if [ -n "${mode}" ] && [ "${mode}" != "700" ]; then
            chmod 700 "${ssh_dir}" 2>/dev/null \
                || echo "[agent-sandbox] WARN: could not tighten permissions on ${ssh_dir} to 700" >&2
        fi
    fi

    if [ -f "${ssh_dir}/config" ] && [ ! -L "${ssh_dir}/config" ]; then
        if [ "$(stat -c '%u' "${ssh_dir}/config" 2>/dev/null || true)" = "${CURRENT_UID}" ]; then
            mode="$(stat -c '%a' "${ssh_dir}/config" 2>/dev/null || true)"
            if [ -n "${mode}" ] && [ $(( 8#${mode} & 022 )) -ne 0 ]; then
                chmod go-w "${ssh_dir}/config" 2>/dev/null \
                    || echo "[agent-sandbox] WARN: could not tighten permissions on ${ssh_dir}/config" >&2
            fi
        fi
    fi

    shopt -s nullglob dotglob
    for f in "${ssh_dir}"/*; do
        [ -f "${f}" ] && [ ! -L "${f}" ] || continue
        # 仅按首行 PEM 私钥头识别私钥文件，避免改动 .pub / known_hosts / config 等其他文件
        IFS= read -r -n 128 first_line < "${f}" 2>/dev/null || continue
        first_line="${first_line%$'\r'}"
        case "${first_line}" in
            "-----BEGIN "*"PRIVATE KEY-----")
                if [ "$(stat -c '%u' "${f}" 2>/dev/null || true)" = "${CURRENT_UID}" ]; then
                    mode="$(stat -c '%a' "${f}" 2>/dev/null || true)"
                    if [ -n "${mode}" ] && [ $(( 8#${mode} & 077 )) -ne 0 ]; then
                        chmod 600 "${f}" 2>/dev/null \
                            || echo "[agent-sandbox] WARN: could not tighten permissions on ${f} to 600" >&2
                    fi
                fi
                ;;
        esac
    done
    shopt -u nullglob dotglob
}

normalize_ssh_permissions

# 5. 检查 Git 原生身份环境变量是否误配（空串或仅配置了一半；仅告警，不阻断启动）
check_git_identity_env() {
    local vars=(GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL)
    local empty_vars=() set_vars=() unset_vars=()
    local v
    for v in "${vars[@]}"; do
        if [ "${!v+x}" = "x" ]; then
            if [ -z "${!v}" ]; then
                empty_vars+=("${v}")
            else
                set_vars+=("${v}")
            fi
        else
            unset_vars+=("${v}")
        fi
    done

    if [ "${#empty_vars[@]}" -gt 0 ]; then
        echo "[agent-sandbox] WARN: Empty Git identity env var(s) detected: ${empty_vars[*]}. Git rejects empty values ('fatal: empty ident name'); comment them out in .env when unused or set non-empty values." >&2
    fi
    if [ "${#set_vars[@]}" -gt 0 ] && [ "${#unset_vars[@]}" -gt 0 ]; then
        echo "[agent-sandbox] WARN: Incomplete Git identity env vars (set: ${set_vars[*]}; unset: ${unset_vars[*]}). Without ~/.gitconfig, 'git commit' requires all four of GIT_AUTHOR_NAME, GIT_AUTHOR_EMAIL, GIT_COMMITTER_NAME, and GIT_COMMITTER_EMAIL." >&2
    fi
}

check_git_identity_env

# 6. 提示已显式开启 Claude Code 的 root 限制豁免（仅 Rootless UID 0 下有意义）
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
