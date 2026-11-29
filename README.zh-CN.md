# Agent Sandbox (Containerized Multi-Agent Workstation)

基于 **Debian 13 (`trixie-slim`)** 的纯非 root 容器化 AI Coding Agent 工作站，默认使用 `zsh` + `oh-my-zsh`（`random` 主题），集成按需语言版本管理工具 `mise` 与独立 Rust 无头 CDP 浏览器 [`lexmount/moli`](https://github.com/lexmount/moli)，支持按需构建多种 Coding Agents，并通过子镜像继承架构扩展 **Multica 边缘运行时** 与 **Orca Remote Server**。

## 架构概览

项目采用 **“统一 Agent 底座 + 独立编排子镜像 + 独立浏览器”** 的 4 镜像架构：

| 服务 (Compose) | Dockerfile | 继承关系 | 说明 | 启动方式 |
| :--- | :--- | :--- | :--- | :--- |
| `agent` | `Dockerfile.agent` | `debian:trixie-slim` | 默认交互式 `zsh` 工作站，含 `mise` 与按需 Coding Agents | 默认启动 |
| `multica-edge` | `Dockerfile.multica` | 继承自 `agent` | 前台 PID 1 运行 Multica 边缘运行时 | `--profile multica` |
| `orca-server` | `Dockerfile.orca` | 继承自 `agent` | 无头远程服务端模式运行 `orca-ide serve` | `--profile orca` |
| `moli` | `Dockerfile.moli` | `debian:trixie-slim` | 独立 Rust CDP / WebDriver 浏览器（只读根文件系统，内网 `http://moli:9222`） | 随主服务自动启动 |

### 底座按需构建开关 (`Dockerfile.agent`)

| 构建开关 (`ARG` / `.env`) | 说明 | 命令 | 持久化目录 |
| :--- | :--- | :--- | :--- |
| `INSTALL_ANTIGRAVITY` | Antigravity CLI | `agy` | `./data/state/gemini` |
| `INSTALL_CLAUDE` | Claude Code CLI | `claude` | `./data/state/claude` |
| `INSTALL_CODEX` | OpenAI Codex CLI | `codex` | `./data/state/codex` |
| `INSTALL_GOOSE` | Goose CLI (`aaif-goose/goose`) | `goose` | `./data/state/goose` |
| `INSTALL_PI` | Pi (`earendil-works/pi`) | `pi` | `./data/state/pi` |
| `INSTALL_BUILD_TOOLS` | 可选 C/C++ 编译工具链 (`build-essential`) | — | — |

> **编排器持久化目录**：`multica-edge` 使用 `./data/state/multica` 与 `./data/state/multica-workspaces`；`orca-server` 使用 `./data/state/orca`。

---

## 快速开始

### 1. 初始化持久化目录与环境变量

```bash
cp .env.example .env

# 创建宿主机持久化目录（确保属主与 PUID/PGID 一致）
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{agents,gemini,claude,codex,goose,pi,multica,multica-workspaces,orca}
```

编辑 `.env`：
- 设置 `CUSTOM_HOSTNAME` 自定义容器操作系统 hostname。
- 设置 `PUID` / `PGID` 与宿主机当前用户一致（可通过 `id -u` 和 `id -g` 查看）。
- 若**本地构建**：按需勾选 `INSTALL_*` 开关。
- 若**直接拉取 GHCR 镜像**：将 `AGENT_IMAGE`、`MULTICA_IMAGE`、`ORCA_IMAGE`、`MOLI_IMAGE` 指向对应的 `ghcr.io/<owner>/<repo>/...` 标签。

### 2. 启动默认工作站

**方式 A：本地按需构建并启动**
```bash
docker compose up -d --build
```

**方式 B：直接拉取 GHCR 预构建镜像**
```bash
# 若 GHCR 包仍为私有状态，首次拉取前需先执行 docker login ghcr.io
docker compose pull
docker compose up -d --no-build
```

### 3. 进入交互式 `zsh` 终端并验证环境

```bash
docker compose exec agent zsh
```

```bash
hostname                                   # 验证自定义 hostname
echo $SHELL                                # 应输出 /usr/bin/zsh
curl -s http://moli:9222/json/version      # 验证独立 moli CDP 浏览器状态
```

---

## 日常使用指南

### 1. `mise` 按需安装语言运行时

底座镜像仅安装 `mise` 本体，不预装 Node.js / Python，且已默认信任 `/workspace` 下的项目配置：

```bash
# 进入已有 .mise.toml / .nvmrc / .python-version 的项目自动安装
cd /workspace/my-project && mise install

# 为当前项目声明并安装指定版本
mise use node@22 python@3.12

# 安装为容器全局默认工具
mise use -g uv@latest
```
所有下载的运行时与缓存均持久化在宿主机 `./data/mise` 与 `./data/mise-cache`。

### 2. Coding Agents 首次认证

首次运行对应 CLI 完成登录后，认证状态保存在 `./data/state/*`，后续更新或重建镜像无需重复认证：

```bash
agy              # Antigravity CLI（无桌面环境下按提示粘贴 OAuth 授权码）
claude           # Claude Code CLI
codex            # OpenAI Codex CLI
goose configure  # Goose CLI 配置模型提供方
pi               # Pi（启动后输入 /login 连接订阅或 API Key）
```

### 3. 运行 Multica 边缘运行时（独立子镜像）

1. 在 `.env` 中配置 `MULTICA_SERVER_URL`（云端或自托管 Multica 地址）与 `MULTICA_WORKSPACE_SLUG`。
2. 构建或拉取镜像并启动：
   ```bash
   # 本地构建（Compose 会自动按依赖链先构建 agent 底座，再增量构建 multica-edge）
   docker compose --profile multica up -d --build

   # 若只启动 multica-edge 而不运行空闲的 agent 容器：
   docker compose --profile multica build agent multica-edge
   docker compose --profile multica up -d multica-edge
   ```
3. 首次认证（无头容器推荐使用 Personal Access Token）：
   ```bash
   docker compose exec multica-edge multica --profile container login --token
   docker compose exec multica-edge multica --profile container workspace switch <你的工作区-slug>
   docker compose restart multica-edge
   docker compose logs -f multica-edge
   ```
> **注意**：`./data/state/multica` 持久化了 `daemon.id` 与访问令牌，请勿随意清空，否则会重新注册为新运行时。

### 4. 运行 Orca Remote Server（独立子镜像）

1. 在 `.env` 中配置监听与配对地址（推荐绑定 **Tailscale IP** 或 `127.0.0.1` 配合 SSH 隧道，严禁暴露至公网）：
   ```dotenv
   ORCA_HOST_BIND=100.x.y.z
   ORCA_PORT=6768
   ORCA_PAIRING_ADDRESS=100.x.y.z
   ORCA_MOBILE_PAIRING=false
   ```
2. 构建并启动服务，查看配对链接：
   ```bash
   docker compose --profile orca up -d --build
   docker compose logs -f orca-server
   ```
3. 在 Orca Desktop（`Settings -> Remote Orca Servers -> Add server`）中粘贴日志输出的配对链接即可接入。

### 5. 使用 `moli` 无头浏览器

所有容器均可通过内网地址 `http://moli:9222` 访问 CDP / WebDriver Classic / WebDriver BiDi。如需开启完整布局计算与资源加载，可调整 `docker-compose.yml` 中 `moli` 的启动参数：
```yaml
command: ["serve", "--host", "0.0.0.0", "--port", "9222", "--layout", "--resource"]
```

---

## GitHub Actions 定期与手动构建

工作流位于 `.github/workflows/build-images.yml`，默认构建 `linux/amd64` 与 `linux/arm64` 双架构镜像并推送至 GHCR。

### 1. 定期自动刷新
每两天 UTC `02:00` 自动以 `no-cache` 无缓存方式全量刷新并推送：
- `ghcr.io/<owner>/<repo>/agent:core`（Antigravity + Claude + Codex）
- `ghcr.io/<owner>/<repo>/agent:full`（全部 5 个 Coding Agents）
- `ghcr.io/<owner>/<repo>/multica:latest`（继承自 `agent:full`）
- `ghcr.io/<owner>/<repo>/orca:latest`（继承自 `agent:full`）
- `ghcr.io/<owner>/<repo>/moli:latest`（最新 Rust 无头浏览器）

### 2. 手动按需构建
在 GitHub 仓库进入 **Actions -> Build & Publish Agent Images -> Run workflow**：
- **`mode: presets`**：立即刷新上述全部预设镜像；可独立勾选是否构建 `moli`、`multica`、`orca`。
- **`mode: custom`**：自由勾选底座包含的 Coding Agents，并指定 `custom_tag`；若同时勾选 `build_multica` / `build_orca`，子镜像会自动继承刚刚生成的 `agent:<custom_tag>` 并同步打上 `<custom_tag>` 标签。

> **首次构建提示**：初次推送到 GHCR 的镜像包默认可见性为 **Private**。CI 内部因配置了 OCI `source` 标签可正常拉取；若希望本地无需登录直接 `docker compose pull`，请在首次构建成功后前往仓库右侧 **Packages -> Package settings** 将对应包调整为 Public。

---

## 安全建议

- **零特权运行**：全部 4 个容器均从 PID 1 起以非 root 运行，启用 `no-new-privileges:true` 与 `cap_drop: [ALL]`。
- **严禁公网直连控制端口**：`moli` 的 9222 端口不映射到宿主机；`orca-server` 仅应通过 Tailscale、WireGuard、可信内网或 SSH 隧道访问。
- **最小化目录挂载**：仅挂载专用 `./data/workspace`，切勿直接映射宿主机 `$HOME` 或 `~/.ssh`。
- **保持版本控制**：Coding Agent 拥有工作区读写和终端执行权限，重要代码务必随时提交 Git。