# Agent Sandbox（容器化多智能体开发工作站）

[English](./README.md) | 简体中文

基于 **Debian 13 (`trixie-slim`)** 构建的非 root 容器化 AI Coding Agent 工作站。内置 `zsh` + `oh-my-zsh`（`random` 主题）、`mise` 按需语言运行时管理，以及独立 Rust 无头 CDP 浏览器 [`lexmount/moli`](https://github.com/lexmount/moli)。底座镜像支持在构建时按需勾选各类 Coding Agents，**Multica 边缘运行时** 与 **Orca 远程服务端** 通过独立子镜像继承扩展。

## 架构概览

本项目采用解耦的 **4 镜像架构（统一 Agent 底座 + 专用编排子镜像 + 独立无头浏览器）**：

| Compose 服务 | Dockerfile | 基础镜像 | 说明 | 启用方式 |
| :--- | :--- | :--- | :--- | :--- |
| `agent` | `Dockerfile.agent` | `debian:trixie-slim` | 交互式 `zsh` 工作站，内置 `mise` 与按需安装的 Coding Agents | 默认启动 |
| `multica-edge` | `Dockerfile.multica` | `agent` | 前台 PID 1 运行 Multica 边缘守护进程 | `--profile multica` |
| `orca-server` | `Dockerfile.orca` | `agent` | 以无头远程服务模式运行 `orca-ide serve` | `--profile orca` |
| `moli` | `Dockerfile.moli` | `debian:trixie-slim` | 私有 Rust CDP / WebDriver 浏览器（只读根文件系统，内部固定 IP `http://172.28.0.10:9222`） | 自动随栈启动 |

### 底座镜像构建开关（`Dockerfile.agent`）

| 构建开关 (`ARG` / `.env`) | 工具 | CLI 命令 | 持久化状态目录 |
| :--- | :--- | :--- | :--- |
| `INSTALL_ANTIGRAVITY` | Antigravity CLI | `agy` | `./data/state/gemini` |
| `INSTALL_CLAUDE` | Claude Code CLI | `claude` | `./data/state/claude` |
| `INSTALL_CODEX` | OpenAI Codex CLI | `codex` | `./data/state/codex` |
| `INSTALL_GOOSE` | Goose CLI (`aaif-goose/goose`) | `goose` | `./data/state/goose` |
| `INSTALL_PI` | Pi (`earendil-works/pi`，隔离私有 Node 24) | `pi` | `./data/state/pi` |
| `INSTALL_BUILD_TOOLS` | 可选 C/C++ 编译工具链 (`build-essential`) | — | — |

> **其他持久化目录：** 全局共享 Agent Skills（`npx skills -g`）持久化于 `./data/state/agents`；`multica-edge` 使用 `./data/state/multica` 与 `./data/state/multica-workspaces`；`orca-server` 使用 `./data/state/orca`。

---

## 快速开始

### 1. 初始化持久化目录与环境变量

```bash
cp .env.example .env

# 预先创建宿主机目录并对齐属主至 PUID:PGID（默认 1000:1000）
mkdir -p data/workspace data/mise data/mise-cache \
  data/state/{gemini,claude,codex,goose,pi,agents,multica,multica-workspaces,orca}
sudo chown -R 1000:1000 data
```

编辑 `.env`：
- 设置 `CUSTOM_HOSTNAME` 自定义容器主机名。
- 本地构建时可将 `PUID` / `PGID` 设为宿主机当前用户（`id -u` / `id -g`）；若拉取 GHCR 预构建镜像请保持 `1000:1000`。
- 按宿主机资源适当调整 `AGENT_CPUS` / `AGENT_MEMORY` / `MOLI_CPUS` / `MOLI_MEMORY`。
- **本地构建：** 保持 `AGENT_IMAGE`、`MULTICA_IMAGE`、`ORCA_IMAGE`、`MOLI_IMAGE` 为注释状态（默认使用 `*:local`），按需开启 `INSTALL_*` 开关。
- **使用 GHCR 预构建镜像：** 取消上述 4 个 `*_IMAGE` 变量的注释并填入你的 `ghcr.io/<owner>/<repo>/...` 标签。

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
hostname                                              # 验证自定义主机名
echo $SHELL                                           # 应输出 /usr/bin/zsh
curl -sf http://172.28.0.10:9222/json/version | jq .  # 验证内部 moli CDP 端点
```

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

通过 `npx skills add -g` 安装的全局技能保存在 `./data/state/agents`（`/home/agent/.agents`）。如需让 Antigravity CLI（`agy`）自动识别，在容器内执行一次软链即可：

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

### 3. 运行 Multica 边缘运行时（子镜像）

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
   确保 `./secrets/multica_pat` 权限为 `600` 且对 `PUID:PGID` 可读，在 `.env` 中填好 `MULTICA_WORKSPACE_SLUG`，然后执行 `docker compose --profile multica up -d multica-edge` 即可。

> **注意：** `./data/state/multica` 保存着 `daemon.id` 与访问令牌，除非打算注册全新的运行时节点，否则请勿清空该目录。

### 4. 运行 Orca 远程服务端（子镜像）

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
   ```
3. 将配对链接粘贴至 Orca Desktop（`Settings -> Remote Orca Servers -> Add server`）。

### 5. 使用 `moli` 无头浏览器

#### 5.1 默认栈内网调试访问

默认栈内所有容器均通过 `$CDP_URL`（`http://172.28.0.10:9222`）访问 `moli` 的 CDP、WebDriver Classic 与 WebDriver BiDi 协议。使用固定内网 IP 可满足 `moli v1.1.28+` 的严格 `Host` 头校验，并确保 `webSocketDebuggerUrl` 可被同网段容器直接连接。

如需开启完整页面布局渲染与资源加载（如截图），修改 `docker-compose.yml` 中的 `moli` 启动命令：
```yaml
command: ["serve", "--host", "172.28.0.10", "--port", "9222", "--layout", "--resource"]
```

#### 5.2 独立部署 `moli` 与独立网络（其他网络容器接入示例）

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
    healthcheck:
      test: ["CMD", "curl", "-sf", "http://172.29.0.10:9222/json/version"]
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 5s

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

#### 5.3 通过 `caddy-docker-proxy` 单独对外暴露与身份认证（DMZ 隔离模式）

**严禁**将内部 `moli` 容器接入外部反代网络。对外提供 CDP 服务时，应复用同一 `moli` 镜像部署独立的 `moli-public` 栈，且**仅接入**外部 `caddy_ext` 网络。完整可运行模板位于 [`examples/moli-public/`](./examples/moli-public/)。

[`examples/moli-public/docker-compose.yml`](./examples/moli-public/docker-compose.yml) 内置以下安全防护：
- **严格网络隔离：** 仅连接 `caddy_ext`，绝不接入 `agent_net` 或 `moli_net`。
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
    healthcheck:
      test: ["CMD", "curl", "-sf", "http://127.0.0.1:9222/json/version"]
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 5s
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

在推送至 `main`、`pull_request`、手动触发 `workflow_dispatch`，以及 `build-images.yml` **发布前门禁**阶段自动运行。工作流在 `linux/amd64` 上原生构建全量（`full`）底座与全部 4 个镜像，并执行 [`tests/run-functional-tests.sh`](./tests/run-functional-tests.sh)。该脚本**仅限 CI 运行**（未设置 `CI=true` 时拒绝执行，因为它会覆盖 `.env`、修改 `./data` 属主并执行 `docker compose down -v`），验证内容包括：
- Shell 脚本语法校验、主栈及 `examples/moli-standalone` / `examples/moli-public` Compose 配置校验、Dockerfile Buildx 检查。
- `agent` 容器：非 root `1000:1000`、`zsh`、`mise`、全部 5 个 Coding Agent CLI（`agy`、`claude`、`codex` 软链映射、`goose`、`pi` 私有 Node 24）以及 `agy` `settings.json` 自动初始化。
- 内部 `moli`：只读根文件系统（`HostConfig.ReadonlyRootfs`）、`/tmp` 可写、健康检查、`/json/version`（`172.28.0.10:9222`）、`/status` 以及使用 `moli fetch` 渲染 `agent_net` 内的本地 HTTP 测试页面（不依赖外部站点）。
- `multica-edge`：`docker compose run --entrypoint multica` 一次性命令执行、启动前置检查所依赖的 `auth status` 子命令存在性，以及未登录启动时打印登录指引并以非零退出码退出。
- `orca-server`：`orca-ide --version` 及服务端启动与配对日志输出。
- 独立 `moli`：`examples/moli-standalone/` 独立 `moli_net` 网络与跨网络客户端容器访问。
- 公网 `moli-public`：使用真实 `lucaslorentz/caddy-docker-proxy` 容器拉起 `examples/moli-public/`，校验只读根文件系统与仅挂载 `caddy_ext` 网络；实测无 Token / 错误 Bearer 或 Query Token 返回 `401`、合法 Token 携带 `Origin` 头返回 `403`、Bearer 与 Query Token 返回 `200`，以及经 Caddy 的 WebSocket 升级（`?token=` 返回 `101`、携带 `Origin` 返回 `403`、无 Token 返回 `401`）。
- `--block-private-networks` 实际生效：[`tests/cdp_probe.py`](./tests/cdp_probe.py) 通过真实 CDP 导航（`Target.createTarget` → `Page.navigate` → `Runtime.evaluate`），分别控制未开启该参数的对照 `moli` 与经 Caddy 的 `moli-public`。对照组必须能渲染 RFC1918 测试页并访问 `169.254.169.254`（保证测试不会空跑）；`moli-public` 访问 RFC1918 测试页、自身回环 CDP 端点与云元数据地址必须全部失败。

### 2. 自动定时与手动多架构构建（`.github/workflows/build-images.yml`）

在向 GHCR 推送多架构（`linux/amd64`、`linux/arm64`）镜像前，工作流会先执行 Stage 0 `functional-tests` 门禁（任一测试失败即阻断发布；手动触发时可通过 `skip_tests` 紧急跳过）。

**定时刷新：** 每两天 `02:00 UTC` 执行一次 `no-cache` 构建，同时发布滚动标签与日期构建号标签（`YYYYMMDD-<run>`）：
- `ghcr.io/<owner>/<repo>/agent:core`（Antigravity + Claude + Codex）
- `ghcr.io/<owner>/<repo>/agent:full` 与 `ghcr.io/<owner>/<repo>/agent:latest`（全部 5 个 Coding Agents）
- `ghcr.io/<owner>/<repo>/multica:latest`（继承 `agent:full`）
- `ghcr.io/<owner>/<repo>/orca:latest`（继承 `agent:full`）
- `ghcr.io/<owner>/<repo>/moli:latest`（最新 Rust 无头浏览器）

**手动按需构建：** 进入 **Actions -> Build & Publish Agent Images -> Run workflow**：
- **`mode: presets`**：刷新预设矩阵，可按需开关 `build_moli`、`build_multica`、`build_orca`。
- **`mode: custom`**：自由勾选 Coding Agents 并指定 `custom_tag`，启用的 `multica` / `orca` 子镜像会自动继承 `agent:<custom_tag>` 并发布对应 `<custom_tag>` 与 `<custom_tag>-YYYYMMDD-<run>` 标签。

> **首次推送可见性提示：** 新推送的 GHCR 包默认为 **Private**。CI 内部 Stage 2 拉取已通过 OCI `source` 标签自动授权；如需本地免登录 `docker compose pull`，请在 **Packages -> Package settings** 中将可见性改为 **Public**。

---

## 安全建议

- **零特权基线：** 全部 4 个容器均以非 root 用户作为 PID 1 运行，并启用 `no-new-privileges:true` 与 `cap_drop: [ALL]`。
- **内部端口不暴露：** 严禁将内部 `moli` 的 `9222` 端口映射到宿主机；`orca-server` 仅应通过 Tailscale、WireGuard、可信内网或 SSH 隧道访问。
- **最小化宿主机挂载：** 仅挂载专用的 `./data/workspace` 目录，切勿将宿主机 `$HOME` 或 `~/.ssh` 直接挂载进容器。
- **及时提交代码：** Coding Agents 对 `/workspace` 拥有读写与命令执行权限，请保持工作区变更受 Git 跟踪。
