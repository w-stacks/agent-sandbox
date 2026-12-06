#!/usr/bin/env bash
# 将 ./data 下的持久化文件属主迁移为当前宿主机用户（仅限 Rootless Docker）。
#
# 适用场景：之前在 Rootless Docker 下以容器 UID 1000 运行过，./data 中的文件在宿主机上属于
# subuid（如 100999），切换到 docker-compose.rootless.yml（容器 UID 0）后无法写入。
#
# 原理：在 Rootless Docker 中启动一个一次性容器，容器内 root（= 宿主机当前用户，具备 CAP_CHOWN）
# 执行 chown -hR 0:0，使所有文件在宿主机上归属当前用户。
#
# 用法（先停止栈）：
#   docker compose -f docker-compose.yml -f docker-compose.rootless.yml down
#   ./scripts/rootless-fix-data-ownership.sh [data-dir]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_DIR="${1:-${ROOT_DIR}/data}"
HELPER_IMAGE="${HELPER_IMAGE:-busybox:1.37}"

if [ ! -d "${DATA_DIR}" ]; then
    echo "[ERROR] Data directory not found: ${DATA_DIR}" >&2
    exit 1
fi
DATA_DIR="$(cd "${DATA_DIR}" && pwd)"

# 安全校验：在 Rootful Docker 下执行 chown 0:0 会把文件交给宿主机真实 root，必须拒绝
SEC_OPTS="$(docker info --format '{{.SecurityOptions}}' 2>/dev/null || true)"
if ! printf '%s' "${SEC_OPTS}" | grep -q "rootless"; then
    echo "[ERROR] The active Docker daemon is not running in rootless mode; refusing to chown ${DATA_DIR} to container root." >&2
    echo "        On rootful Docker use instead: sudo chown -R <PUID>:<PGID> ${DATA_DIR}" >&2
    exit 1
fi

echo "[INFO] Rootless Docker detected; migrating ownership of ${DATA_DIR} to host user $(id -u):$(id -g) ..."
# -h：只修改符号链接本身（如 state/codex/packages 指向镜像内路径，不能解引用）
docker run --rm --network none \
    -v "${DATA_DIR}:/data" \
    "${HELPER_IMAGE}" chown -hR 0:0 /data

LEFTOVER="$(find "${DATA_DIR}" \( ! -uid "$(id -u)" -o ! -gid "$(id -g)" \) -print -quit 2>/dev/null || true)"
if [ -n "${LEFTOVER}" ]; then
    echo "[ERROR] Some files are still not owned by $(id -u):$(id -g) (e.g. ${LEFTOVER})." >&2
    echo "        They are owned by a UID outside the rootless mapping; fix them with: sudo chown -R $(id -u):$(id -g) ${DATA_DIR}" >&2
    exit 1
fi

echo "[OK] All files under ${DATA_DIR} are now owned by $(id -u):$(id -g)."
