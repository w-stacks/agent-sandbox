# Agent Sandbox（容器化多智能体开发工作站）

[English](./README.md) | 简体中文

基于 **Debian 13 (`trixie-slim`)** 构建的非 root 容器化 AI Coding Agent 工作站。内置 `zsh` + `oh-my-zsh`（`random` 主题）、`mise` 按需语言运行时管理、独立 Rust 无头 CDP 浏览器 [`lexmount/moli`](https://github.com/lexmount/moli)，以及独立 Elixir/OTP 端到端加密 WebSocket 中继 [`getpaseo/paseo-relay`](https://github.com/getpaseo/paseo-relay)。底座镜像支持在构建时按需勾选各类 Coding Agents，**Multica 边缘运行时**、**Orca 远程服务端** 与 **Paseo 服务端** 通过独立子镜像继承扩展。

## 架构概览

本项目采用解耦的 **5 镜像自建架构（统一 Agent 底座 + 专用编排子镜像 + 独立无头浏览器）**，并配套复用上游官方 [`ghcr.io/getpaseo/paseo-relay`](https://github.com/getpaseo/paseo-relay) 镜像：

| Compose 服务 | 来源 / Dockerfile | 基础镜像 | 说明 | 启用方式 |
| :--- | :--- | :--- | :--- | :--- |
| `agent` | `Dockerfile.agent` | `debian:trixie-slim` | 交互式 `zsh` 工作站，内置 `mise` 与按需安装的 Coding Agents | 默认启动 |
| `multica-edge` | `Dockerfile.multica` | `agent` | 前台 PID 1 运行 Multica 边缘守护进程 | `--profile multica` |
| `orca-server` | `Dockerfile.orca` | `agent` | 以无头远程服务模式运行 `orca-ide serve` | `--profile orca` |
| `paseo-server` | `Dockerfile.paseo` | `agent` | 运行 Paseo 守护进程与内置 Web UI（`0.0.0.0:6767`），内置隔离 Node 24 运行时 | `--profile paseo` |
| `moli` | `Dockerfile.moli` | `gcr.io/distroless/cc-debian13:nonroot` | 基于 Google Distroless 的私有 Rust CDP / WebDriver 浏览器（UID `65532`，无 shell / 包管理器，只读根文件系统，内部固定 IP `http://172.28.0.10:9222`） | 自动随栈启动 |
| `paseo-relay` | 官方 `ghcr.io/getpaseo/paseo-relay:latest` | `debian:bookworm-slim`（仅 `linux/amd64`） | 上游 Elixir/OTP 端到端加密 WebSocket 中继，通过 Compose 运行时加固（UID `10001`、`RELEASE_DISTRIBUTION=none`、只读根文件系统、独立 `paseo_relay_net`） | `--profile paseo-relay` |

### 底座镜像构建开关（`Dockerfile.agent`）

| 构建开关 (`ARG` / `.env`) | 工具 | CLI 命令 | 持久化状态目录 |
| :--- | :--- | :--- | :--- |
| `INSTALL_ANTIGRAVITY` | Antigravity CLI | `agy` | `./data/state/gemini` |
| `INSTALL_CLAUDE` | Claude Code CLI | `claude` | `./data/state/claude` |
| `INSTALL_CODEX` | OpenAI Codex CLI | `codex` | `./data/state/codex` |
| `INSTALL_GOOSE` | Goose CLI (`aaif-goose/goose`) | `goose` | `./data/state/goose` |
| `INSTALL_PI` | Pi (`earendil-works/pi`，隔离私有 Node 24) | `pi` | `./data/state/pi` |
| `INSTALL_BUILD_TOOLS` | 可选 C/C++ 编译工具链 (`build-essential`) | — | — |

> **其他持久化目录：** 全局共享 Agent Skills（`npx skills -g`）持久化于 `./data/state/agents`；沙箱隔离的 SSH 密钥、`config` 与 `known_hosts` 持久化于 `./data/state/ssh`（`agent`、`multica-edge`、`orca-server`、`paseo-server` 共用）；`multica-edge` 使用 `./data/state/multica` 与 `./data/state/multica-workspaces`；`orca-server` 使用 `./data/state/orca`；`paseo-server` 使用 `./data/state/paseo`。

---

## 快速开始

### 1. 初始化持久化目录与环境变量

```bash
cp .env.example .env

# 预先创建宿主机目录并对齐属主至 PUID:PGID（默认 1000:1000）
# （仅适用于普通 Rootful Docker。Rootless Docker 请跳过 chown，参见下文「在 Rootless Docker 下运行」）
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,ssh,multica,multica-workspaces,orca,paseo}
sudo chown -R 1000:1000 data
```

编辑 `.env`：
- 设置 `CUSTOM_HOSTNAME` 自定义容器主机名。
- 可选：同时取消 `GIT_AUTHOR_NAME` / `GIT_AUTHOR_EMAIL` / `GIT_COMMITTER_NAME` / `GIT_COMMITTER_EMAIL` 四行注释以持久化 Git 提交身份（参见 [Git 提交身份与 SSH 密钥持久化](#3-git-提交身份与-ssh-密钥持久化)）。
- 本地构建时可将 `PUID` / `PGID` 设为宿主机当前用户（`id -u` / `id -g`）；若拉取 GHCR 预构建镜像请保持 `1000:1000`。
- 按宿主机资源适当调整 `AGENT_CPUS` / `AGENT_MEMORY` / `MOLI_CPUS` / `MOLI_MEMORY` / `PASEO_RELAY_CPUS` / `PASEO_RELAY_MEMORY`。
- **本地构建：** 保持所有 `*_IMAGE` 变量为注释状态（Rootful 默认 `*:local`，Rootless 默认 `*:rootless-local`），按需开启 `INSTALL_*` 开关。
- **使用 GHCR 预构建镜像：** 取消对应模式的 `*_IMAGE` 变量注释（Rootful 使用 `AGENT_IMAGE` / `MULTICA_IMAGE` / `ORCA_IMAGE` / `PASEO_IMAGE`，Rootless 使用 `AGENT_ROOTLESS_IMAGE` / `MULTICA_ROOTLESS_IMAGE` / `ORCA_ROOTLESS_IMAGE` / `PASEO_ROOTLESS_IMAGE`，共用 `MOLI_IMAGE`）并填入你的 `ghcr.io/<owner>/<repo>/...` 标签。`paseo-relay` 默认直接拉取官方 `ghcr.io/getpaseo/paseo-relay:latest`（生产环境建议通过 `PASEO_RELAY_IMAGE` 固定到 `@sha256:<digest>`）。

### 2. 启动默认工作站

**方式 A：本地按需构建**
```bash
docker compose up -d --build
```

**方式 B：拉取 GHCR 预构建镜像**
```bash
# 若你的 GHCR 包仍为私有，请先执行 `docker login ghcr.io`
docker compose pull
docker compose up -d --no-build
```

### 3. 进入交互式 `zsh` 并验证

```bash
docker compose exec agent zsh
```

```bash
cat /etc/hostname                                     # 验证自定义主机名
echo $SHELL                                           # 应输出 /usr/bin/zsh
curl -sf http://172.28.0.10:9222/json/version | jq .  # 验证内部 moli CDP 端点
```

> **启动顺序：** Distroless `moli` 镜像不含 shell 与 `curl`，因此没有容器健康检查，依赖它的服务使用 `depends_on: condition: service_started`。`up -d` 后 `moli` 可能需要几秒才能响应 `/json/version`；如需存活监控，请在自己的监控系统中探测该端点。

---

## 在 Rootless Docker 下运行

在 [Rootless Docker](https://docs.docker.com/engine/security/rootless/) 下，容器内 UID `1000` 会映射到宿主机的 subuid（如 `100999`），写入 `./data` 的文件不属于你的宿主机用户，不用 `sudo` 就无法在宿主机上编辑。而容器内 UID `0` 恰好映射为**你自己的宿主机用户**。

为避免容器 UID `0`（配合 `cap_drop: [ALL]`）读写镜像内 UID `1000` 属主的 `/home/agent` 目录时出现权限异常，本仓库提供**独立的 `:rootless` 镜像变体**（`RUNTIME_MODE=rootless`）与**独立完整的 [`docker-compose.rootless.yml`](./docker-compose.rootless.yml)**。`:rootless` 镜像（`agent` / `multica` / `orca` / `paseo`）在构建期即以原生 UID `0:0` 与标准家目录 `/root` 安装全部工具（仍保持 `cap_drop: [ALL]` 与 `no-new-privileges`），因此 `/root`、`/root/.local/bin`、内置 CLI、运行时自装工具以及 `./data/*` 宿主机挂载目录全部天然归属 `0:0`（= 宿主机当前用户）且完全可写。`moli`（Distroless UID `65532`）与 `paseo-relay`（UID `10001`）均无宿主机目录挂载且只读运行，通过 `extends` 与 Rootful 共用同一份镜像。

### 1. 启动

> [!WARNING]
> **破坏性变更：** `docker-compose.rootless.yml` 现在是**独立完整**的编排文件，**不要**再与 `docker-compose.yml` 叠加使用（`-f docker-compose.yml -f docker-compose.rootless.yml`），否则会合并出「rootless 镜像 + `/home/agent` 与 `/root` 两套挂载」的混合配置。请始终单独使用 `docker compose -f docker-compose.rootless.yml ...`。注意指定 `-f` 后 `docker-compose.override.yml` **不会**自动加载，需显式传入（`-f docker-compose.rootless.yml -f docker-compose.override.yml`）。

```bash
cp .env.example .env
# 不要 sudo chown：目录必须保持属于你的宿主机用户
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,ssh,multica,multica-workspaces,orca,paseo}

# 本地按需构建（使用 *:rootless-local 标签，无需叠加 docker-compose.yml）
docker compose -f docker-compose.rootless.yml up -d --build
docker compose -f docker-compose.rootless.yml exec agent zsh

# 可选子镜像与本地中继
docker compose -f docker-compose.rootless.yml --profile multica up -d --build
docker compose -f docker-compose.rootless.yml --profile orca up -d --build
docker compose -f docker-compose.rootless.yml --profile paseo up -d --build
docker compose -f docker-compose.rootless.yml --profile paseo-relay up -d
```

如需拉取 GHCR 预构建的 `:rootless` 镜像，请在 `.env` 中取消 `AGENT_ROOTLESS_IMAGE`、`MULTICA_ROOTLESS_IMAGE`、`ORCA_ROOTLESS_IMAGE`、`PASEO_ROOTLESS_IMAGE` 与 `MOLI_IMAGE` 的注释（按需固定 `PASEO_RELAY_IMAGE`），然后执行：

```bash
docker compose -f docker-compose.rootless.yml pull
docker compose -f docker-compose.rootless.yml up -d --no-build
```

CI 在真实的 Rootless Docker 守护进程下验证了：`/root` 与 `/root/.local/bin` 在 `cap_drop: [ALL]` 下天然归属 `0:0` 且完全可写（支持运行时向 `/root/.local`、`/root/.config` 安装工具与写配置）；容器内创建的文件属于宿主机用户（反之亦然），宿主机无需 `sudo` 即可编辑、`git status`/提交和删除这些文件；`zsh`/`oh-my-zsh`（无需 `ZSH_DISABLE_COMPFIX`）、`mise`、全部 5 个 Coding Agent CLI、Distroless `moli`、`paseo-relay`（通过 `extends` 复用）、`orca-server`（`ORCA_USER_DATA_PATH=/root/.config/orca`）、`paseo-server`（`PASEO_HOME=/root/.paseo`、宿主机可读的自动生成 `.generated-password` 以及与 `paseo-relay` 的实时 WebSocket 握手），以及 `multica-edge`（验证到登录检查为止，CI 未运行已登录的守护进程）在命名空间内 UID `0` 下均可正常工作。

### 2. 迁移已有数据（之前使用过普通 UID 1000 镜像时）

之前由容器 UID `1000` 写入的数据属于宿主机 subuid，`:rootless` 镜像的 UID `0` 没有 `CAP_DAC_OVERRIDE`，**无法写入**。入口脚本会检测到这种情况并提示使用迁移脚本。停止栈后执行一次即可：

```bash
docker compose -f docker-compose.rootless.yml down
./scripts/rootless-fix-data-ownership.sh        # 可选参数：数据目录路径（默认 ./data）
```

该脚本会在 Rootless 守护进程上启动一个一次性 `busybox` 容器执行 `chown -hR 0:0 /data`，使所有文件归属你的宿主机用户。它在**普通 Rootful Docker 下会拒绝执行**（那里 `chown 0:0` 会把文件交给真正的 root）。属于 Rootless 映射范围之外 UID 的文件（例如宿主机 UID 不是 `1000` 时执行过 `sudo chown -R 1000:1000 data`）无法这样修复，脚本会列出它们并提示执行 `sudo chown -R $(id -u):$(id -g) data`。若 `./data/state/codex/packages` 中仍保留旧版指向 `/home/agent/.local/share/codex/packages` 的软链，`entrypoint.sh` 会在启动时自动将其更新为 `/root/.local/share/codex/packages`。`./data` 中其他写死的 `/home/agent/...` 绝对路径（例如 multica 工作区路径、CLI 配置）依然可用：`:rootless` 镜像内置兼容软链 `/home/agent -> /root`，会解析到同一挂载目录。

### 3. 内置安全检查

- **防止在 Rootful 下误用：** 若在普通 Rootful 守护进程上运行 `:rootless` 镜像或 `docker-compose.rootless.yml`，`entrypoint.sh` 会通过 `/proc/self/uid_map` 发现容器 UID `0` 映射到宿主机 root，拒绝启动 `agent`、`multica-edge`、`orca-server` 与 `paseo-server`。覆盖入口的一次性命令（`--entrypoint multica`、`--entrypoint orca-ide`、`--entrypoint paseo`）会绕过这一检查，因此切勿在 Rootful 守护进程上搭配 `:rootless` 镜像使用。
- **误用普通镜像提示：** 在 Rootless Docker 下运行普通 UID `1000` 镜像时，容器会打印 `[agent-sandbox] WARN: Running as UID 1000 inside a user namespace ...` 并提示改用 `docker compose -f docker-compose.rootless.yml up -d`。
- **属主提示：** 启动时，若挂载的状态目录不可写或包含不属于当前 UID 的文件，会打印警告及对应修复方法（Rootless：迁移脚本；Rootful：`sudo chown`）。

### 4. 资源限制（`AGENT_CPUS` / `AGENT_MEMORY` 等）

Rootless Docker 只有以 **systemd 用户服务**运行、且 cgroup v2 控制器已委派给当前用户时，才能执行 `deploy.resources.limits`。没有用户会话时，CI 实测容器会启动失败（`unable to start unit ... requires interactive authentication`）。CI 中使用并验证过的配置：

```bash
sudo mkdir -p /etc/systemd/system/user@.service.d
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' \
  | sudo tee /etc/systemd/system/user@.service.d/delegate.conf
sudo systemctl daemon-reload
sudo loginctl enable-linger "$(id -un)"
sudo systemctl restart "user@$(id -u).service"   # 或重新登录，使委派生效
dockerd-rootless-setuptool.sh install            # CI 额外加了 --force，因为已停止的 Rootful 守护进程仍处于安装状态
```

按此配置，CI 在 `agent` 容器内读到 `memory.max=4294967296` 与 `cpu.max=200000 100000`，对应 `AGENT_MEMORY=4G` / `AGENT_CPUS=2.0`。

### 5. Claude Code 在命名空间内 UID 0 下的行为

- 以 UID `0` 运行时，Claude Code 会拒绝 `--dangerously-skip-permissions` / `bypassPermissions`（`cannot be used with root/sudo privileges`），尽管这里的 UID `0` 实际是你的普通宿主机用户。逐条确认权限的交互式使用不受影响。
- 在 `.env` 中设置 `IS_SANDBOX=1`（[`.env.example`](./.env.example) 中默认注释）可解除该限制；CI 在 `agent`、`multica-edge` 与 `paseo-server` 中都验证了这两种行为。这不是 Claude Code 官方文档中的开关，未来版本可能失效。开启后，Agent 将在不逐条确认的情况下读写 `/workspace` 与 `./data/state/*`；入口脚本会打印 `[agent-sandbox] NOTICE` 提醒。
- **Rootless Docker 下的 `multica-edge` 需要 `IS_SANDBOX=1`** 才能执行 Claude Code 任务：`multica` 可执行文件中包含 `bypassPermissions` / `--dangerously-skip-permissions` 参数，以及它自己的提示 `Claude Code refuses bypassPermissions under root/sudo privileges ... or set IS_SANDBOX=1`。（该结论来自对可执行文件的扫描，CI 未运行真实任务。如需确认实际参数，可在任务执行时运行 `docker compose -f docker-compose.rootless.yml exec multica-edge ps -eo args | grep claude`。）
- 在 `:rootless` 镜像中 `/root/.local` 原生归属 `0:0` 且可写，不再强制设置 `DISABLE_AUTOUPDATER=1`（与 Rootful 镜像保持一致）。

> **安全取舍：** Rootless 模式下容器的 UID `0` *就是*你的宿主机用户。一旦容器逃逸，攻击者得到的是你的用户权限；而以 UID `1000` 运行的 Rootless 容器逃逸后只会得到一个不拥有任何文件的 subuid。`cap_drop: [ALL]` 与 `no-new-privileges` 依然保留。

---

## 日常使用指南

### 1. 使用 `mise` 按需管理语言运行时

底座镜像不预装全局 Node.js 或 Python，`/workspace` 已预信任：

```bash
# 自动安装 .mise.toml / .nvmrc / .python-version 声明的运行时
cd /workspace/my-project && mise install

# 为当前项目固定并安装指定版本
mise use node@22 python@3.12

# 在容器内安装全局默认工具
mise use -g uv@latest
```

所有工具链与缓存持久化在 `./data/mise` 与 `./data/mise-cache`。

通过 `npx skills add -g` 安装的全局技能保存在 `./data/state/agents`（`~/.agents`，Rootful 镜像为 `/home/agent/.agents`，`:rootless` 镜像为 `/root/.agents`）。如需让 Antigravity CLI（`agy`）自动识别，在容器内执行一次软链即可：

```bash
mkdir -p ~/.gemini/config && ln -sfn ~/.agents/skills ~/.gemini/config/skills
```

### 2. Coding Agents 首次认证

每个 CLI 只需登录一次，凭据会持久化在 `./data/state/*` 中，重建容器或升级镜像后无需重新登录：

```bash
agy                        # Antigravity CLI（无头环境粘贴 OAuth 授权码）
claude                     # Claude Code CLI
codex login --device-auth  # OpenAI Codex CLI（无头设备流登录）
goose configure            # Goose CLI 模型提供商配置
pi                         # Pi Coding Agent（进入会话后执行 /login）
```

### 3. Git 提交身份与 SSH 密钥持久化

#### 3.1 通过 `.env` 配置 Git 提交身份

无需额外挂载 `~/.gitconfig`，只需在 `.env` 中**同时取消以下 4 个 Git 原生环境变量的注释**（通过 `env_file` 自动注入 `agent`、`multica-edge`、`orca-server` 与 `paseo-server`，更新镜像或重建容器后保持生效）：

```dotenv
GIT_AUTHOR_NAME=Your Name
GIT_AUTHOR_EMAIL=you@example.com
GIT_COMMITTER_NAME=Your Name
GIT_COMMITTER_EMAIL=you@example.com
```

> **注意事项：**
> - **4 个必须同时启用：** 仅设 `GIT_AUTHOR_*` 且容器内没有 `~/.gitconfig` 时，`git commit` 会报 `Committer identity unknown`。
> - **不使用时保持 `#` 注释，切勿留空值：** 若写成 `GIT_AUTHOR_NAME=`（空字符串），Git 会报 `fatal: empty ident name` 导致无法提交。`entrypoint.sh` 启动时若检测到空串或仅配了一半，会打印非阻断 `[agent-sandbox] WARN` 告警。
> - **优先级说明：** Git 原生环境变量会覆盖单仓库 `.git/config` 中的 `user.name` 与 `user.email`。

#### 3.2 沙箱隔离的 `.ssh` 持久化（默认方案）

`./data/state/ssh` 默认挂载到 `agent`、`multica-edge`、`orca-server`、`paseo-server` 的 `~/.ssh`（Rootful 为 `/home/agent/.ssh`，Rootless 为 `/root/.ssh`）。容器内通过 `ssh-keygen` 生成的密钥、`~/.ssh/config` 与 `known_hosts` 均会在更新镜像和重建容器后保留，同时与宿主机个人私钥隔离。

容器启动时，`entrypoint.sh` 会检查挂载目录属主，并对可写的 `~/.ssh` 自动收敛权限以满足 OpenSSH 严格校验（目录设为 `700`、`~/.ssh/config` 去除组/其他写权限、首行匹配 `-----BEGIN *PRIVATE KEY-----` 的私钥文件收紧为 `600`，不改动 `.pub` 公钥与 `known_hosts`）；显式 `:ro` 只读挂载会被自动跳过，不会产生误告警。

#### 3.3 可选：通过 `docker-compose.override.yml` 复用宿主机 `~/.ssh` 或 `~/.gitconfig`

如果明确希望将宿主机的 `~/.ssh` 或 `~/.gitconfig` 共享给容器（需注意安全取舍：容器内 Agent 将可读取挂载进去的宿主机密钥），可新建 `docker-compose.override.yml`：

```yaml
# Rootful 示例（Rootless 请把容器内路径中的 /home/agent 替换为 /root）
services:
  agent:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
  multica-edge:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
  orca-server:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
  paseo-server:
    volumes:
      - ${HOME}/.ssh:/home/agent/.ssh:ro
      - ${HOME}/.gitconfig:/home/agent/.gitconfig:ro
```

- **只读挂载（`:ro`）限制：** 只读挂载时，`ssh` 无法向 `known_hosts` 追加新主机指纹，`git config --global` 也无法写入 `~/.gitconfig`。`entrypoint.sh` 会通过 `/proc/self/mountinfo` 识别 `:ro` 挂载并跳过写探针与 `chmod`。
- **Rootful UID 对齐：** OpenSSH 要求挂载的密钥与 `config` 对容器 `PUID:PGID`（预构建镜像默认 `1000:1000`）可读且权限严格（`700`/`600`）。若宿主机 UID 不是 `1000`，建议改用默认隔离的 `./data/state/ssh` 或本地以匹配 `PUID`/`PGID` 构建镜像。
- **Rootless Docker：** 将容器路径中的 `/home/agent` 改为 `/root`（容器 UID `0` 直接映射到宿主机当前用户，宿主机 `700`/`600` 权限天然匹配），并在命令中显式传入 override 文件：`docker compose -f docker-compose.rootless.yml -f docker-compose.override.yml up -d`。

### 4. 运行 Multica 边缘运行时（子镜像）

1. 在 `.env` 中配置 `MULTICA_SERVER_URL` 与 `MULTICA_WORKSPACE_SLUG`。
2. 构建或拉取镜像：
   ```bash
   # 本地构建（Compose 通过 additional_contexts 自动先构建 agent 底座）
   docker compose --profile multica build agent multica-edge

   # 或拉取 GHCR 预构建镜像
   docker compose --profile multica pull
   ```
3. **首次登录初始化（启动守护进程前必须完成）：**

   > **初次 `up -d` 失败原因：** `entrypoint-multica.sh` 在启动前台守护进程前会校验 `multica --profile container auth status`。当 `./data/state/multica` 为空且未挂载 PAT 密钥时，容器会打印登录指引并以非零退出码退出并进入重启循环，因此无法直接执行 `docker compose exec multica-edge ...`。请任选以下两种方式之一完成首次登录（请使用 `--entrypoint multica`，不要使用 `--entrypoint ""`，部分 Compose 版本会将空字符串视为未设置并回退到守护进程入口脚本）：

   **方式 A：通过 `docker compose run` 一次性登录（推荐）**
   ```bash
   # 1. 将 entrypoint 覆盖为 multica 可执行文件，使用 Personal Access Token 完成登录
   docker compose --profile multica run --rm --entrypoint multica multica-edge \
     --profile container login --token

   # 2. 切换至目标工作空间
   docker compose --profile multica run --rm --entrypoint multica multica-edge \
     --profile container workspace switch <workspace-slug>

   # 3. 后台启动守护进程并查看日志
   docker compose --profile multica up -d multica-edge
   docker compose logs -f multica-edge
   ```

   **方式 B：通过 `/run/secrets/multica_pat` 自动无头登录**

   `entrypoint-multica.sh` 已内置无头初始化逻辑：若将 Personal Access Token 文件以只读方式挂载到容器内 `/run/secrets/multica_pat`，首次启动时会自动执行登录并切换至 `MULTICA_WORKSPACE_SLUG`。例如新增 `docker-compose.override.yml`：
   ```yaml
   services:
     multica-edge:
       volumes:
         - ./secrets/multica_pat:/run/secrets/multica_pat:ro
   ```
   确保 `./secrets/multica_pat` 权限为 `600` 且对 `PUID:PGID` 可读（Rootless Docker 使用 `docker-compose.rootless.yml` 时，保持其属于你的宿主机用户即可），在 `.env` 中填好 `MULTICA_WORKSPACE_SLUG`，然后执行 `docker compose --profile multica up -d multica-edge` 即可（Rootless Docker：`docker compose -f docker-compose.rootless.yml -f docker-compose.override.yml --profile multica up -d multica-edge`）。

> **注意：** `./data/state/multica` 保存着 `daemon.id` 与访问令牌，除非打算注册全新的运行时节点，否则请勿清空该目录。

> **Rootless Docker：** 本节所有 `docker compose` 命令都要加上 `-f docker-compose.rootless.yml`（例如 `docker compose -f docker-compose.rootless.yml --profile multica run --rm --entrypoint multica multica-edge --profile container login --token`）。在 Rootless 守护进程上漏加会启动 UID `1000` 镜像，并以 subuid 属主把凭据写入 `./data/state/multica`。在 `:rootless` 镜像下，`entrypoint-multica.sh` 打印的登录指引已自动包含 `-f docker-compose.rootless.yml`。此外 Multica 会以 `bypassPermissions` 模式运行 Claude Code，而 Claude Code 在 UID `0` 下会拒绝该模式，请在 `.env` 中设置 `IS_SANDBOX=1`（参见 [Claude Code 在命名空间内 UID 0 下的行为](#5-claude-code-在命名空间内-uid-0-下的行为)）。

### 5. 运行 Orca 远程服务端（子镜像）

1. 在 `.env` 中配置监听与配对参数（建议仅绑定 **Tailscale IP** 或 `127.0.0.1` 配合 SSH 隧道，严禁直接暴露公网）：
   ```dotenv
   ORCA_HOST_BIND=100.x.y.z
   ORCA_PORT=6768
   ORCA_PAIRING_ADDRESS=100.x.y.z
   ORCA_MOBILE_PAIRING=false
   ```
2. 启动服务并在日志中获取配对链接：
   ```bash
   docker compose --profile orca up -d --build
   docker compose logs -f orca-server

   # Rootless Docker
   docker compose -f docker-compose.rootless.yml --profile orca up -d --build
   docker compose -f docker-compose.rootless.yml logs -f orca-server
   ```
3. 将配对链接粘贴至 Orca Desktop（`Settings -> Remote Orca Servers -> Add server`）。

### 6. 运行 Paseo 服务端、Relay 与 Hub

| 组件 | 角色 | 状态属性 | 在 `agent-sandbox` 中的部署位置 | 依赖关系 |
| :--- | :--- | :--- | :--- | :--- |
| **Paseo 服务端** | 在 `/workspace` 内执行 Coding Agents 并提供本地 Web UI 的守护进程 | 有状态（`./data/state/paseo`） | 主栈（`--profile paseo`，Rootful 与 Rootless） | 无（继承 `agent` 底座） |
| **Paseo Relay** | 供 NAT/防火墙后的手机、桌面与 Web 客户端远程接入的可选 E2EE 中继 | 无状态（`read_only: true`） | 本地 `--profile paseo-relay` 或 `examples/paseo-relay/` | 对 `paseo-server` 可选 |
| **Paseo Hub** | 承接外部 Webhook、定时任务与团队共享运行历史的多机控制面 | 有状态（PostgreSQL + 认证凭据） | **外部独立部署**（参见 [`getpaseo/hub`](https://github.com/getpaseo/hub)，本仓库不内置） | 独立于 Relay；`paseo-server` 经 HTTPS/WSS 主动出站直连 |

#### 6.1 Paseo 服务端（`--profile paseo`）

`paseo-server` 继承 `agent` 底座，在 `~/.local/share/paseo-runtime` 隔离的 Node 24 运行时中安装 `@getpaseo/cli`（默认安装 `latest`，可通过 `PASEO_VERSION` 构建参数指定版本；已自带 `@getpaseo/server`、`node-pty` 预编译二进制与自托管 Web UI），不污染工作区全局 `PATH` 与 `mise` shims。

1. 启动 `paseo-server`（默认仅绑定 `127.0.0.1:6767`，且显式设置 `PASEO_RELAY_ENABLED=false` 避免悄悄外连 `relay.paseo.sh`）：
   ```bash
   docker compose --profile paseo up -d --build

   # Rootless Docker
   docker compose -f docker-compose.rootless.yml --profile paseo up -d --build
   ```
2. **密码鉴权（默认安全）：**
   - 密码优先级：`.env` 中的 `PASEO_PASSWORD` → `/run/secrets/paseo_password` → 首次启动自动生成 32 字节随机 base64url 密码并持久化至 `./data/state/paseo/.generated-password`（权限 `0600`，日志仅输出文件路径，绝不打印明文）。密码不可为纯空白字符且不超过 72 UTF-8 字节（bcrypt 上限）；校验失败或 `./data/state/paseo` 不可写时将直接拒绝启动。
   - 由于 `entrypoint-paseo.sh` 以环境变量形式注入 `PASEO_PASSWORD` 与 `PASEO_RELAY_ENABLED`，Paseo 会将密码与中继开关标记为环境变量托管（`passwordManagedByEnv: true`）：如需修改，请编辑 `.env`（或密钥文件）后重建容器，而非通过 `paseo daemon set-password` 或 Web UI 开关修改。
   - 通过 `http://127.0.0.1:6767`（或经 SSH 隧道 / Tailscale IP）访问内置 Web UI，可用 `curl -sf http://127.0.0.1:6767/api/health` 检查健康状态。
   - 一次性 CLI 示例：`docker compose --profile paseo run --rm --no-deps --entrypoint paseo paseo-server --version`（Rootless Docker 下加 `-f docker-compose.rootless.yml`）。镜像已设置 `PASEO_CLI` 指向 `~/.local/bin/paseo`，确保 Paseo 终端与 Agent Hooks 直接复用隔离 Node 24 包装脚本，无需全局安装 `node`。

> **Rootless Docker：** Paseo 通过 `@anthropic-ai/claude-agent-sdk` 调用 Claude Code，在 `docker-compose.rootless.yml` 下如需以绕过确认模式运行 Claude 任务，请在 `.env` 中设置 `IS_SANDBOX=1`。

#### 6.2 本地/内网 Paseo Relay（`--profile paseo-relay`）

如需本地或内网联调，`docker-compose.yml`（以及 `docker-compose.rootless.yml` 通过 `extends` 复用）提供了可选的 `paseo-relay` 服务，直接复用上游官方 `ghcr.io/getpaseo/paseo-relay:latest` 镜像，并仅接入独立桥接网络 `paseo_relay_net`（`172.31.0.0/24`，绝不接入 `agent_net`）。Compose 在运行时对官方镜像补齐安全加固：`user: "10001:10001"`、只读根文件系统、`/tmp` `tmpfs`、`HOME=/tmp`、`RELEASE_TMP=/tmp`、`ERL_CRASH_DUMP=/dev/null` 与 `RELEASE_DISTRIBUTION=none`（关闭 `epmd` 4369 端口）。

> **上游官方镜像注意事项：**
> - **架构限制：** `ghcr.io/getpaseo/paseo-relay` 当前仅提供 `linux/amd64`。在 ARM64 宿主机上通过 QEMU / Rosetta 模拟运行时，Erlang/OTP 29 JIT 需要设置 `ERL_FLAGS="+JMsingle true"` 以避免双映射段错误。
> - **版本固定与 Cookie：** 官方 `:latest` 跟随上游 `main` 滚动更新（基于 `debian:bookworm-slim`），生产环境建议通过 `PASEO_RELAY_IMAGE` 固定到不可变引用 `@sha256:<digest>` 或 `:sha-<commit>`。官方镜像内置全局可读的 `/app/releases/COOKIE`，在 `RELEASE_DISTRIBUTION=none` 下不会启用；若后续改为多节点集群（`RELEASE_DISTRIBUTION=name|sname`），**务必**同时显式设置高熵 `RELEASE_COOKIE`。

```bash
# 启动本地中继（拉取官方镜像，默认仅绑定 127.0.0.1:4000；Rootless Docker 下加 -f docker-compose.rootless.yml）
docker compose --profile paseo-relay up -d
curl -sf http://127.0.0.1:4000/health   # {"status":"ok"}
curl -sf http://127.0.0.1:4000/ready    # {"status":"ready"}
```

让 `paseo-server` 连接本地中继时，在 `.env` 中配置：
```dotenv
PASEO_RELAY_ENABLED=true
PASEO_RELAY_ENDPOINT=paseo-relay:4000
PASEO_RELAY_USE_TLS=false
# PASEO_RELAY_PUBLIC_ENDPOINT 填写手机/桌面客户端实际可访问的地址（将写入配对二维码）
```

#### 6.3 通过 `caddy-docker-proxy` 独立部署公网 Paseo Relay（DMZ 隔离模式）

公网远程访问时，请使用独立模板 [`examples/paseo-relay/`](./examples/paseo-relay/)，容器**仅接入** `caddy_ext`（严禁接入 `agent_net`、`moli_net` 或 `paseo_relay_net`）：
- Caddy 的 `0_handle` 拦截 `/metrics`（返回 `HTTP 403`），避免泄露连接数与 BEAM 节点状态。
- Caddy 的 `1_handle` 为 `/ws`、`/health`、`/ready` 提供 HTTPS/WSS 反代，并剥离客户端可能伪造的 `x-paseo-rerouted`、`x-reroute-target` 请求头（不拦截 `Origin`，浏览器 Web 客户端需要该请求头，且载荷为端到端加密、无 Cookie 鉴权）。
- `paseo-relay` 本身不校验调用方身份，请通过容器 CPU/内存限额以及 `PASEO_RELAY_ACCEPTORS` / `PASEO_RELAY_CONNECTIONS_PER_ACCEPTOR` / `PASEO_RELAY_INGRESS_BUDGET_BYTES` 控制资源占用。

#### 6.4 将 Paseo 服务端接入外部 Paseo Hub

[Paseo Hub](https://github.com/getpaseo/hub) 是基于 PostgreSQL 的有状态控制面，用于在多台机器上通过外部事件、定时任务和 Webhook（GitHub、Linear、Slack、Discord）启动 Coding Agent 并与团队共享运行历史。为使 `agent-sandbox` 保持聚焦于单机开发工作站与无状态边缘组件，Paseo Hub 保持外部独立部署（不自建镜像，也不纳入 `docker-compose*.yml` 或 `examples/`）。`paseo-server` 会在保持 `PASEO_RELAY_ENABLED=false` 的前提下直接出站通过 HTTPS/WSS 连接外部 Hub。

1. **多机唯一主机名：** 两套 Compose 文件默认使用 `hostname: ${CUSTOM_HOSTNAME:-agent-dev-node01}-paseo`。多机接入前请在各宿主机 `.env` 中设置不同的 `CUSTOM_HOSTNAME` 并重建容器（`up -d --force-recreate paseo-server`），避免在 Hub 中产生 daemon slug 冲突。
2. **向运行中的守护进程发起无头注册（避免密钥进命令历史）：** 对运行中的 `paseo-server` 容器使用 `docker compose exec`（与离线一次性命令 `run --rm --no-deps --entrypoint paseo ... --version` 不同，Hub 注册作用于运行中守护进程，并在三层密码模式下自动通过 `${PASEO_HOME}/local-credential` 完成本地认证）。通过 `read -rs` 读入并以无内联值的 `-e PASEO_HUB_API_KEY` 临时传入，避免密钥进入命令历史或共享 `.env`：
   ```bash
   # 静默读取组织级 API Key，并仅传递变量名给 exec
   read -rs -p "PASEO_HUB_API_KEY: " PASEO_HUB_API_KEY && echo
   export PASEO_HUB_API_KEY

   # Rootful Docker
   docker compose --profile paseo exec -e PASEO_HUB_API_KEY paseo-server \
     paseo hub connect https://hub.example.com

   # Rootless Docker
   docker compose -f docker-compose.rootless.yml --profile paseo exec -e PASEO_HUB_API_KEY paseo-server \
     paseo hub connect https://hub.example.com

   unset PASEO_HUB_API_KEY
   ```
   守护进程会用 API Key 换取一次性注册令牌，并在 `./data/state/paseo/hub-relationship.json` 中仅持久化可吊销的单机关系凭据（容器重建后自动保留）。
3. **授予远端执行权限、查看状态与断开连接：** `paseo hub connect` 仅注册机器身份（`hub.execute` 默认关闭为 `no`）。需显式授权后，外部 Webhook 或定时任务才可触发 Agent（也可直接在 `connect` 时附加 `--permission hub.execute`）：
   ```bash
   # Rootless Docker 下请为以下每条命令加上 `-f docker-compose.rootless.yml`
   docker compose --profile paseo exec paseo-server paseo hub permissions grant hub.execute
   docker compose --profile paseo exec paseo-server paseo hub status

   # 后续按需收回执行权限或断开连接
   docker compose --profile paseo exec paseo-server paseo hub permissions revoke hub.execute
   docker compose --profile paseo exec paseo-server paseo hub disconnect   # Hub 不可达时加 --force
   ```

> **安全与运维注意事项：**
> - **密钥隔离：** 严禁将 `PASEO_HUB_API_KEY` 写入根目录共享 `.env`（`&common-runtime` 会把根目录 `.env` 注入 `agent`、`multica-edge`、`orca-server` 与 `paseo-server` 全部 4 个服务）。
> - **Rootless 无人值守 Claude 任务：** 在 `docker-compose.rootless.yml` 下请在 `.env` 中设置 `IS_SANDBOX=1`，避免 Hub 触发的 Claude Code 因 UID 0 限制被拒绝执行。
> - **自托管上游 Hub 加固：** 切勿将上游 [`getpaseo/hub`](https://github.com/getpaseo/hub) 的示例 `compose.yml` 带着默认 `POSTGRES_PASSWORD=paseo`、直曝 3000 端口或开放注册直接暴露公网；请经反向代理终结 HTTPS、将 PostgreSQL 放入内部隔离网络、更换高强度密钥并关闭公开注册。

### 7. 使用 `moli` 无头浏览器

#### 7.1 默认栈内网调试访问

默认栈内所有容器均通过 `$CDP_URL`（`http://172.28.0.10:9222`）访问 `moli` 的 CDP、WebDriver Classic 与 WebDriver BiDi 协议。使用固定内网 IP 可满足 `moli v1.1.28+` 的严格 `Host` 头校验，并确保 `webSocketDebuggerUrl` 可被同网段容器直接连接。

`moli` 镜像基于 `gcr.io/distroless/cc-debian13:nonroot` 构建：以 UID `65532` 运行，不含 `/bin/sh`、`curl` 或包管理器，根文件系统只读且仅 `/tmp` 为 `tmpfs`。执行一次性命令时请直接调用二进制，例如 `docker compose exec moli moli fetch --dump markdown --wait done <url>`。

如需开启完整页面布局渲染与资源加载（如截图），修改 `docker-compose.yml` 中的 `moli` 启动命令：
```yaml
command: ["serve", "--host", "172.28.0.10", "--port", "9222", "--layout", "--resource"]
```

#### 7.2 独立部署 `moli` 与独立网络（其他网络容器接入示例）

可将 `moli` 作为独立 Compose 项目部署在专用桥接网络（`moli_net`，固定网段 `172.29.0.0/24`，固定 IP `172.29.0.10`），供其他项目容器按需接入，避免暴露 `agent_net`。完整可运行模板位于 [`examples/moli-standalone/`](./examples/moli-standalone/)。

**1. 独立部署 `moli`（`examples/moli-standalone/docker-compose.yml`）：**
```yaml
services:
  moli:
    image: ${MOLI_IMAGE:-moli-browser:local}
    container_name: moli-standalone
    restart: unless-stopped
    init: true
    command: ["serve", "--host", "172.29.0.10", "--port", "9222"]
    networks:
      moli_net:
        ipv4_address: 172.29.0.10
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    read_only: true
    tmpfs:
      - /tmp:size=256m,noexec,nosuid
    shm_size: "512m"
    # Distroless 镜像不含 shell/curl，因此没有容器健康检查

networks:
  moli_net:
    name: moli_net
    driver: bridge
    ipam:
      config:
        - subnet: 172.29.0.0/24
```

**2. 其他网络中的容器接入示例（`examples/moli-standalone/client-example.compose.yml`）：**
业务容器在保留自身网络（`app_net`）的同时，以外部网络方式加入 `moli_net`，即可通过 `http://172.29.0.10:9222` 访问：
```yaml
services:
  my-app:
    image: curlimages/curl:8.12.1
    command: ["sh", "-c", "curl -sf http://172.29.0.10:9222/json/version"]
    environment:
      CDP_URL: "http://172.29.0.10:9222"
    networks:
      - app_net
      - moli_net

networks:
  app_net:
    driver: bridge
  moli_net:
    name: moli_net
    external: true
```

#### 7.3 通过 `caddy-docker-proxy` 单独对外暴露与身份认证（DMZ 隔离模式）

**严禁**将内部 `moli` 容器接入外部反代网络。对外提供 CDP 服务时，应复用同一 `moli` 镜像部署独立的 `moli-public` 栈，且**仅接入**外部 `caddy_ext` 网络。完整可运行模板位于 [`examples/moli-public/`](./examples/moli-public/)。

[`examples/moli-public/docker-compose.yml`](./examples/moli-public/docker-compose.yml) 内置以下安全防护：
- **严格网络隔离：** 仅连接 `caddy_ext`，绝不接入 `agent_net`、`moli_net` 或 `paseo_relay_net`。
- **SSRF 与连接数限流：** 启动命令强制开启 `--block-private-networks`、`--http-max-total-connections` 与 `--http-max-concurrent`。CI 通过真实 CDP 导航验证：内网拦截会以 `net::ERR_FAILED` 拒绝 RFC1918 地址、本机回环（`127.0.0.1`）与链路本地云元数据地址（`169.254.169.254`），而未开启该参数的对照 `moli` 可以访问这些地址。连接数上限仅做了配置，未做压力测试。
- **防跨站 WebSocket 劫持（CSWSH）：** Caddy 拦截所有携带 `Origin` 请求头的访问，直接返回 `HTTP 403`。
- **双模式 Token 认证：** 同时支持 `Authorization: Bearer <token>` 请求头与 `?token=<token>` 查询参数（兼容不便自定义 Header 的 CDP WebSocket 客户端），未通过认证返回 `HTTP 401`。
- **适配 `moli v1.1.28+` 严格 Host 校验：** Caddy 自动注入 `header_up Host 127.0.0.1:9222`，且不硬编码任何静态 WebSocket UUID。

> **标签顺序至关重要：** Caddy 中 `handle` 先于顶层 `respond` 执行，因此 `Origin` 拦截必须是**第一个** `handle`（`0_handle`），否则携带合法 Token 的请求会在 `Origin` 检查前被直接反代。下方片段摘自 [`examples/moli-public/docker-compose.yml`](./examples/moli-public/docker-compose.yml)，以该文件（经 CI 实测）为准。

```yaml
services:
  moli-public:
    image: ${MOLI_IMAGE:-moli-browser:local}
    container_name: moli-public
    restart: unless-stopped
    init: true
    command:
      - serve
      - --host
      - 0.0.0.0
      - --port
      - "9222"
      - --block-private-networks
      - --http-max-total-connections
      - "${MOLI_MAX_TOTAL_CONN:-64}"
      - --http-max-concurrent
      - "${MOLI_MAX_CONCURRENT:-16}"
    networks:
      - caddy_ext
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    read_only: true
    tmpfs:
      - /tmp:size=256m,noexec,nosuid
    shm_size: "512m"
    # Distroless 镜像不含 shell/curl，因此没有容器健康检查
    labels:
      caddy: "${MOLI_PUBLIC_SITE:-moli.example.com}"
      caddy.@has_origin.header: "Origin *"
      caddy.@bearer_ok.header: 'Authorization "Bearer ${MOLI_PUBLIC_TOKEN:?MOLI_PUBLIC_TOKEN must be set}"'
      caddy.@query_ok.query: "token=${MOLI_PUBLIC_TOKEN:?MOLI_PUBLIC_TOKEN must be set}"
      caddy.0_handle: "@has_origin"
      caddy.0_handle.respond: '"Forbidden: Origin header is not allowed" 403'
      caddy.1_handle: "@bearer_ok"
      caddy.1_handle.reverse_proxy: "{{upstreams 9222}}"
      caddy.1_handle.reverse_proxy.header_up: "Host 127.0.0.1:9222"
      caddy.2_handle: "@query_ok"
      caddy.2_handle.reverse_proxy: "{{upstreams 9222}}"
      caddy.2_handle.reverse_proxy.header_up: "Host 127.0.0.1:9222"
      caddy.3_handle.respond: '"Unauthorized" 401'

networks:
  caddy_ext:
    name: ${CADDY_EXT_NETWORK:-caddy_ext}
    external: true
```

启动 `examples/moli-public` 后的验证命令：
```bash
# Bearer Token 认证（预期返回 HTTP 200 JSON）
curl -sf -H "Authorization: Bearer <your-token>" https://moli.example.com/json/version | jq .

# Query Token 认证（适用于 WebSocket / CDP 客户端）
curl -sf "https://moli.example.com/json/version?token=<your-token>" | jq .

# 无 Token 请求返回 HTTP 401；携带 Origin 请求头返回 HTTP 403
```

**CDP 客户端连接方式：** `moli-public` 绑定在 `0.0.0.0`，因此 `/json/version` 返回的 `webSocketDebuggerUrl` 为 `ws://0.0.0.0:9222/devtools/browser/<uuid>`（CI 实测），外部无法直接连接，Puppeteer `browserURL`、Playwright `connectOverCDP("https://...")` 等自动发现方式不可用。请取出其路径自行拼接公网地址，并作为 `browserWSEndpoint` 传入：
```bash
WS_PATH=$(curl -sf -H "Authorization: Bearer <your-token>" https://moli.example.com/json/version \
  | jq -r '.webSocketDebuggerUrl' | sed -E 's#^ws://[^/]+##')
echo "wss://moli.example.com${WS_PATH}?token=<your-token>"
```
> **令牌安全：** `?token=` 会出现在 Caddy 访问日志中并透传至上游。请使用专用随机令牌（`openssl rand -hex 32`），切勿复用其他系统凭据。

---

## GitHub Actions 自动化功能测试与镜像构建

### 1. 完整端到端功能测试工作流（`.github/workflows/functional-tests.yml`）

在推送至 `main`、`pull_request`、手动触发 `workflow_dispatch`，以及 `build-images.yml` **发布前门禁**阶段自动运行。工作流在 `linux/amd64` 上运行两个任务（都会以 `full` 预设构建全部 5 个自建镜像并拉取官方 `ghcr.io/getpaseo/paseo-relay:latest`），关键结果同时写入各任务的 **Summary** 概览页。两个脚本都**仅限 CI 运行**（未设置 `CI=true` 时拒绝执行，因为它们会覆盖 `.env`、修改 `./data` 属主并执行 `docker compose down -v`）。

**Rootful 任务** —— [`tests/run-functional-tests.sh`](./tests/run-functional-tests.sh) 验证：
- Shell/Python 语法、Compose 配置校验（`docker-compose.yml`、独立 `docker-compose.rootless.yml`、`examples/moli-standalone`、`examples/moli-public`、`examples/paseo-relay`）、防漂移检查（断言两套栈解析出的 `moli` 与 `paseo-relay` 服务、`agent_net` 与 `paseo_relay_net` 网络以及 agent 类服务的 `profiles`/`init`/`restart`/`cap_drop`/`security_opt`/`deploy`/`networks`/`depends_on`/`ports`/`environment` 完全一致）、两套栈全部 4 个 agent 服务均挂载 `./data/state/ssh` 校验、Rootful 镜像属主校验（`agent` / `multica` / `orca` / `paseo` 保持 `1000:1000`），以及 Dockerfile Buildx 检查（覆盖 `Dockerfile.agent` 的 `rootful` 与 `rootless`、`Dockerfile.moli`）。
- `agent` 容器：非 root `1000:1000`、`zsh`、`mise`、全部 5 个 Coding Agent CLI（`agy`、`claude`、`codex` 软链映射、`goose`、`pi` 私有 Node 24）、`agy` `settings.json` 自动初始化、不出现 `[agent-sandbox] WARN` 警告、UID `1000` 不会触发 Claude Code 的 root 限制、`~/.ssh` 在 `--force-recreate` 后持久化与 OpenSSH 权限自动收敛（目录 `700`、`config` 去 `go-w`、PEM 私钥 `600` 且保留 `.pub`/`known_hosts` 原权限）及 `:ro` 挂载无误告警，以及 `GIT_AUTHOR_*`/`GIT_COMMITTER_*` 生效提交与空值/半配告警。
- 内部 Distroless `moli`：UID `65532`/`nonroot`、不存在 `/bin/sh`、只读根文件系统且 `/tmp` 为 tmpfs、`/json/version`（`172.28.0.10:9222`）、`/status`，以及使用 `moli fetch` 渲染 `agent_net` 内的本地 HTTP 测试页面（不依赖外部站点）。
- `multica-edge`：`docker compose run --entrypoint multica` 一次性命令执行、共享 `./data/state/ssh` 挂载、`auth status` 子命令存在性、未登录启动时打印登录指引（不包含 `docker-compose.rootless.yml`）并以非零退出码退出，以及对 `multica` 可执行文件中 Claude 权限参数的参考性扫描。
- `orca-server`：`orca-ide --version`、共享 `./data/state/ssh` 挂载，以及服务端启动与配对日志输出。
- `paseo-server` 与本地 `paseo-relay`：一次性 `paseo --version`、离线 `paseo hub --help`（退出码 `0` 且列出 `login`/`init`/`connect`/`status`/`disconnect`/`permissions`/`logout`）、`PASEO_HOME=/home/agent/.paseo`、`PASEO_CLI=/home/agent/.local/bin/paseo` 在无全局 `node` 下正常执行、私有 Node 不污染全局 `PATH`、共享 `./data/state/ssh` 挂载、纯空白/超过 72 字节密码或不可写 `PASEO_HOME` 时的拒绝启动守卫、同 `boot_id` 陈旧 PID-1 `paseo.pid` 自动清理恢复、`/api/health`、Web UI HTML、自动生成 `0600` `.generated-password` 且日志不含明文、`/api/status` 鉴权（`401` vs `200`）与三层密码优先级（`PASEO_PASSWORD` > `/run/secrets/paseo_password` > `.generated-password`）、本地守护进程 `exec ... paseo hub status`（在 `.generated-password` 与 `/run/secrets/paseo_password` 下经 `local-credential` 返回 `not_connected`；CI 不执行外部 Paseo Hub 实连）、`PASEO_RELAY_ENABLED=false` 默认值、官方 `paseo-relay` 运行时加固（非 root UID `10001`、只读根文件系统、`/tmp` `tmpfs`、`HOME=/tmp`、`RELEASE_TMP=/tmp`、`RELEASE_DISTRIBUTION=none` / `:nonode@nohost`、未监听 `epmd` 4369、`/health` & `/ready` & `/metrics`）、严格 `paseo_relay_net` 隔离（不可达 `172.28.0.10:9222`、`agent` 无法解析），以及 `paseo-server` → `paseo-relay` 真实 WebSocket 握手（`paseo_relay_active_websockets >= 1`）。
- 独立 `moli`：`examples/moli-standalone/` 独立 `moli_net` 网络与跨网络客户端容器访问（同样执行上述 Distroless 检查）。
- 公网 `moli-public`：使用真实 `lucaslorentz/caddy-docker-proxy` 容器拉起 `examples/moli-public/`，校验只读根文件系统与仅挂载 `caddy_ext` 网络；实测无 Token / 错误 Bearer 或 Query Token 返回 `401`、合法 Token 携带 `Origin` 头返回 `403`、Bearer 与 Query Token 返回 `200`，以及经 Caddy 的 WebSocket 升级（`?token=` 返回 `101`、携带 `Origin` 返回 `403`、无 Token 返回 `401`）。
- 公网 `paseo-relay-public`：在同一个真实 `caddy-docker-proxy` 容器后拉起 `examples/paseo-relay/`，校验仅挂载 `caddy_ext` 网络、`/metrics` 返回 `403`、`/health` 与 `/ready` 返回 `200`、携带浏览器 `Origin` 头的 `/ws` 升级返回 `101`，以及 Caddy 剥离 `x-paseo-rerouted` / `x-reroute-target` 内部路由头。
- `--block-private-networks` 实际生效：[`tests/cdp_probe.py`](./tests/cdp_probe.py) 通过真实 CDP 导航（`Target.createTarget` → `Page.navigate` → `Runtime.evaluate`），分别控制未开启该参数的对照 `moli` 与经 Caddy 的 `moli-public`。对照组必须能渲染 RFC1918 测试页并访问 `169.254.169.254`（保证测试不会空跑）；`moli-public` 访问 RFC1918 测试页、自身回环 CDP 端点与云元数据地址必须全部失败。
- 防误用守卫：在 Rootful 守护进程上运行构建出的 `:rootless` 镜像，或以 `--user 0:0` 运行 `agent`、`multica-edge`、`orca-server`、`paseo-server` 时都拒绝启动；`scripts/rootless-fix-data-ownership.sh` 拒绝执行且不改动 `./data`。

**Rootless 任务** —— 工作流先停止 Rootful 守护进程，把 cgroup v2 控制器委派给 runner 用户并开启 linger，用 `dockerd-rootless-setuptool.sh` 将 Rootless Docker 安装为 systemd 用户服务，然后针对独立 `docker-compose.rootless.yml`（`:rootless` 镜像）执行 [`tests/run-rootless-tests.sh`](./tests/run-rootless-tests.sh)，验证：
- 当前守护进程报告 `name=rootless`。
- 旧数据与软链迁移：复现属于 subuid 的旧数据（含 `./data/state/ssh` 与 `./data/state/paseo`）及旧版 `/home/agent/.local/share/codex/packages` 软链，检查误用普通镜像和属主不一致两类警告，确认迁移前 UID `0` 无法写入旧文件，执行 `scripts/rootless-fix-data-ownership.sh` 后宿主机与容器都能在不使用 `sudo` 的情况下写入，且 `/root/.ssh` 自动收敛为 `700`、`/root/.codex/packages` 自动更新指向 `/root/.local/share/codex/packages`，旧版 `/home/agent/...` 绝对路径（multica 工作区软链与 `/home/agent/.paseo`）仍可通过 `/home/agent -> /root` 兼容软链解析。
- `/root` 原生可写与双向属主一致：`HOME=/root`、`/etc/passwd` 匹配 `:/root:/usr/bin/zsh`、`/home/agent` 为指向 `/root` 的软链、`/root` 与 `/root/.local/bin` 在 `cap_drop: [ALL]` 下归属 `0:0` 且可直接创建/执行自定义工具与写入 `/root/.local/share`、`/root/.config`，容器 ↔ 宿主机编辑/`git`/删除、`/root/.ssh` 重建持久化与宿主机属主一致、权限自动收敛与 `:ro` 挂载无误告警、`GIT_AUTHOR_*`/`GIT_COMMITTER_*` 生效提交与误配置告警、`zsh` 启动无需 `ZSH_DISABLE_COMPFIX` 且无权限/compfix 警告、全部 5 个 Coding Agent CLI，以及 Distroless `moli` fetch。
- `AGENT_MEMORY=4G` / `AGENT_CPUS=2.0` 实际生效（容器内 `memory.max` / `cpu.max`）。
- `agent`、`multica-edge` 与 `paseo-server` 中的 Claude Code：不再强制 `DISABLE_AUTOUPDATER`、默认触发 root 限制、设置 `IS_SANDBOX=1` 后解除，以及入口脚本的 `NOTICE` 提示。
- 全部 4 个 `:rootless` 镜像（`agent` / `multica-edge` / `orca-server` / `paseo-server`）下 `/root`、`/usr/local`、`/opt` 全量文件归属 `0:0`；`multica-edge`（`:rootless`，归属 `0:0` 且不在 `/home/agent` 下，共享 `./data/state/ssh`）通过 `uid_map` 守卫并打印包含 `-f docker-compose.rootless.yml` 的登录指引；`orca-server`（`ORCA_USER_DATA_PATH=/root/.config/orca`，共享 `./data/state/ssh`）正常启动且其状态文件属于宿主机用户；`paseo-server`（`PASEO_HOME=/root/.paseo`、`PASEO_CLI=/root/.local/bin/paseo`、离线 `paseo hub --help`、无外部 Hub 请求的本地 `exec ... paseo hub status` 经 `local-credential` 返回 `not_connected`、共享 `./data/state/ssh`）正常启动且状态文件（含 `.generated-password`）属于宿主机用户；`paseo-relay`（通过 `extends` 复用、UID `10001`、只读根文件系统）正常运行，并与 `paseo-server` 在 Rootless Docker 下完成实时 WebSocket 握手。

### 2. 自动定时与手动多架构构建（`.github/workflows/build-images.yml`）

在向 GHCR 推送多架构（`linux/amd64`、`linux/arm64`）镜像前，工作流会先执行 Stage 0 `functional-tests` 门禁（包括 Rootful 与 Rootless 两个任务，任一测试失败即阻断发布；手动触发时可通过 `skip_tests` 紧急跳过）。

**定时刷新：** 每两天 `02:00 UTC` 执行一次 `no-cache` 构建，同时发布 Rootful 与 `:rootless` 两套变体的滚动标签与日期构建号标签（`YYYYMMDD-<run>`）：
- Rootful：
  - `ghcr.io/<owner>/<repo>/agent:core`（Antigravity + Claude + Codex）
  - `ghcr.io/<owner>/<repo>/agent:full` 与 `ghcr.io/<owner>/<repo>/agent:latest`（全部 5 个 Coding Agents）
  - `ghcr.io/<owner>/<repo>/multica:latest`（继承 `agent:full`）
  - `ghcr.io/<owner>/<repo>/orca:latest`（继承 `agent:full`）
  - `ghcr.io/<owner>/<repo>/paseo:latest`（继承 `agent:full`）
- Rootless（`RUNTIME_MODE=rootless`，UID `0` / `/root`）：
  - `ghcr.io/<owner>/<repo>/agent:core-rootless`（Antigravity + Claude + Codex）
  - `ghcr.io/<owner>/<repo>/agent:full-rootless` 与 `ghcr.io/<owner>/<repo>/agent:rootless`（全部 5 个 Coding Agents）
  - `ghcr.io/<owner>/<repo>/multica:rootless`（继承 `agent:full-rootless`）
  - `ghcr.io/<owner>/<repo>/orca:rootless`（继承 `agent:full-rootless`）
  - `ghcr.io/<owner>/<repo>/paseo:rootless`（继承 `agent:full-rootless`）
- 共用：
  - `ghcr.io/<owner>/<repo>/moli:latest`（最新 Rust 无头浏览器）

**手动按需构建：** 进入 **Actions -> Build & Publish Agent Images -> Run workflow**：
- **`mode: presets`**：刷新预设矩阵，可按需开关 `build_rootless`（默认 `true`）、`build_moli`、`build_multica`、`build_orca`、`build_paseo`。
- **`mode: custom`**：选择 `runtime_mode`（`rootful` 或 `rootless`）、自由勾选 Coding Agents 并指定 `custom_tag`，启用的 `multica` / `orca` / `paseo` 子镜像会自动继承 `agent:<custom_tag>` 并发布对应 `<custom_tag>` 与 `<custom_tag>-YYYYMMDD-<run>` 标签。

> **首次推送可见性提示：** 新推送的 GHCR 包默认为 **Private**。CI 内部 Stage 2 拉取已通过 OCI `source` 标签自动授权；如需本地免登录 `docker compose pull`，请在 **Packages -> Package settings** 中将可见性改为 **Public**。

---

## 安全建议

- **零特权基线：** 所有容器都启用 `no-new-privileges:true` 与 `cap_drop: [ALL]`。普通 Rootful Docker 下，`agent` / `multica-edge` / `orca-server` / `paseo-server` 以 UID `1000` 运行，`moli` 以 Distroless UID `65532` 运行，`paseo-relay` 以 UID `10001` 运行；使用 `docker-compose.rootless.yml` 时，agent 类服务以命名空间内 UID `0`（即你的宿主机用户）运行，安全取舍见[在 Rootless Docker 下运行](#在-rootless-docker-下运行)。
- **内部端口不暴露：** 严禁将内部 `moli` 的 `9222` 端口映射到宿主机；`orca-server` 与 `paseo-server` 仅应通过 Tailscale、WireGuard、可信内网或 SSH 隧道访问（公网远程接入 Paseo 请使用独立的 `examples/paseo-relay/` DMZ 栈）。
- **最小化宿主机挂载：** 默认仅挂载专用的 `./data/workspace` 与 `./data/state/*`（含独立隔离的 `./data/state/ssh`），避免直接挂载宿主机 `$HOME` 或个人 `~/.ssh`，除非明确接受在 override 中向容器内 Agent 暴露宿主机密钥的安全取舍。
- **及时提交代码：** Coding Agents 对 `/workspace` 拥有读写与命令执行权限，请保持工作区变更受 Git 跟踪。
- **隔离服务专用凭据：** 切勿将组织级令牌（例如 `PASEO_HUB_API_KEY`）写入根目录共享 `.env`（`&common-runtime` 会将其注入全部 4 个 agent 服务）；一次性注册密钥应通过 `exec -e <VAR>`（不写内联值）临时传递，持久化专用密钥应通过单服务 override 隔离。
