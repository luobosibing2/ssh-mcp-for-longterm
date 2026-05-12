# ssh-mcp 项目研究：把远端 SSH 命令暴露成 MCP 工具

## 研究问题 / 目标

用户要求下载并研究 [tufantunc/ssh-mcp](https://github.com/tufantunc/ssh-mcp) 的用途。本文回答四个问题：

1. `ssh-mcp` 是什么，适合拿来做什么。
2. 它如何把 MCP tool call 转成远端 SSH 命令。
3. 它的安全边界靠什么成立，哪些地方不能误解成强隔离。
4. 如果要试用或继续验证，应从哪些命令和风险点开始。

官方来源已经归档在本主题目录：GitHub 仓库快照见 [raw/source](../raw/source/)，GitHub API 元数据见 [raw/github-repo.json](../raw/github-repo.json)。本文基于归档 commit `463d25fee532990be75794afd674523eac423321`。

## 快速导读

- **是啥**：`ssh-mcp` 是一个本地运行的 MCP server，通过 stdio 接入 Claude Desktop、Claude Code、Cursor、Windsurf 等 MCP client，再用 `ssh2` 连接一个配置好的远端 Linux/Windows 主机。
- **怎么用**：给 MCP client 配 `npx -y ssh-mcp -- --host=... --user=... --key=...` 或 `--password=...`，之后模型可以调用 `exec` 或 `sudo-exec` 在远端主机执行 shell command。
- **何时使用**：适合低风险、可回滚、需要人工监督的远端检查和运维辅助，例如查日志、看进程、验证部署状态、跑固定诊断命令。
- **为何如此**：MCP client 本身只会调用本地 tool；`ssh-mcp` 把本地 tool call 转成远端 SSH exec，让模型能跨机器操作。
- **一句话总结**：它是“LLM 到单台远端主机 shell”的桥，不是完整的服务器管理平台，也不是强安全沙箱。

## 先给答案

1. `ssh-mcp` 的直接用途是让 MCP client 通过自然语言触发远端 SSH 命令。【有明确证据支撑】README 明确说它是 local MCP server，暴露 Linux/Windows SSH control；工具面只有 `exec` 和 `sudo-exec`。
2. 实现很薄：一个 TypeScript 入口文件完成 argv 解析、MCP stdio server、SSH persistent connection、两类工具注册和命令执行。【有明确证据支撑】`package.json` 的 bin 指向 `build/index.js`，核心代码集中在 [src/index.ts](../raw/source/src/index.ts#L1)。
3. 它的安全边界主要来自 SSH 账号权限、启动参数、`maxChars`、timeout 和是否启用 sudo，而不是命令 allowlist、审计策略或容器隔离。【有明确证据支撑】`sanitizeCommand()` 只做类型、空字符串和长度检查；`exec` 直接把命令交给 SSH exec。
4. README 的 timeout 描述需要谨慎读：主工具路径使用 persistent connection，超时后只 reject 当前 Promise；“尝试 kill hanging process”的逻辑只在兼容旧函数 `execSshCommand()` 中明确出现。【有明确证据支撑】`exec` / `sudo-exec` 调的是 `execSshCommandWithConnection()`，该函数的 timeout 分支没有 abort 远端进程；旧函数里才有 `pkill` 逻辑。

只记一句话：**如果你愿意把某台机器的 shell 权限交给 MCP client，`ssh-mcp` 可以很快接起来；如果你想要细粒度审批、命令白名单、多主机资产管理或生产变更治理，它还不够。**

## 机制地图 / 核心代码路径

### 1. 包入口：npm bin 启动本地 MCP stdio server

`package.json` 声明包名、版本、Node 要求和二进制入口：`ssh-mcp` 指向构建后的 `build/index.js`，运行脚本是 `tsc` 构建、`@modelcontextprotocol/inspector` 调试、`vitest` 测试。证据见 [package.json](../raw/source/package.json#L2)、[package.json](../raw/source/package.json#L7)、[package.json](../raw/source/package.json#L10)、[package.json](../raw/source/package.json#L21)、[package.json](../raw/source/package.json#L58)。

运行时依赖很少：`@modelcontextprotocol/sdk` 提供 MCP server，`ssh2` 提供 SSH client，`zod` 定义 tool schema。证据见 [package.json](../raw/source/package.json#L21)。

### 2. 启动参数：单 server 绑定一组 SSH 连接配置

入口先用 `parseArgv()` 解析 `--host=...`、`--port=...`、`--user=...`、`--password=...`、`--key=...`、`--timeout=...`、`--maxChars=...`、`--disableSudo` 等参数。`validateConfig()` 只强制 `host` 和 `user` 存在，并检查 port 是数字。证据见 [src/index.ts](../raw/source/src/index.ts#L10)、[src/index.ts](../raw/source/src/index.ts#L31)、[src/index.ts](../raw/source/src/index.ts#L39)、[src/index.ts](../raw/source/src/index.ts#L46)、[src/index.ts](../raw/source/src/index.ts#L59)。

这意味着一个 `ssh-mcp` 进程天然对应一组启动参数；如果要接多台机器，更合理的方式是给 MCP client 配多个 server 实例，而不是期望它内部做多主机路由。【推断得出】依据是源码只有一个模块级 `HOST/USER/PORT` 和一个模块级 `connectionManager`。

### 3. MCP 工具面：`exec` 和可选的 `sudo-exec`

MCP server 在 [src/index.ts](../raw/source/src/index.ts#L341) 创建，注册了两个工具：

- `exec`：参数是 `command` 和可选 `description`，用于普通 SSH shell command。
- `sudo-exec`：默认启用；如果启动时传 `--disableSudo`，这个工具不注册。

证据见 [src/index.ts](../raw/source/src/index.ts#L350)、[src/index.ts](../raw/source/src/index.ts#L354)、[src/index.ts](../raw/source/src/index.ts#L420)、[src/index.ts](../raw/source/src/index.ts#L423)、[src/index.ts](../raw/source/src/index.ts#L426)。

`description` 会被拼成 shell 注释追加到命令末尾，而不是只作为 MCP 元数据保存。代码会转义 `#`，但没有看到对换行等 shell 分隔符的专门处理。由于 `command` 本身已经是任意 shell 命令，这不是额外开放一个比 `command` 更大的能力面；但它提醒我们：这个字段不是纯展示字段，审计或包装时不应把它当无害文本。【推断得出】证据见 [src/index.ts](../raw/source/src/index.ts#L405)、[src/index.ts](../raw/source/src/index.ts#L476)。

### 4. 命令校验：只做基本输入合法性和长度限制

`sanitizeCommand()` 的检查很明确：

- `command` 必须是 string。
- trim 后不能为空。
- 如果 `MAX_CHARS` 是有限值，长度不能超过限制。
- 通过后返回 trim 后的原始 shell command。

证据见 [src/index.ts](../raw/source/src/index.ts#L73)、[src/index.ts](../raw/source/src/index.ts#L79)、[src/index.ts](../raw/source/src/index.ts#L84)、[src/index.ts](../raw/source/src/index.ts#L92)。

`maxChars` 默认是 `1000`；`none`、`0` 或负数会变成无限制。证据见 [src/index.ts](../raw/source/src/index.ts#L40)、[src/index.ts](../raw/source/src/index.ts#L47)、[src/index.ts](../raw/source/src/index.ts#L50)、[src/index.ts](../raw/source/src/index.ts#L53)。

所以它并不做 command allowlist，也不试图阻止 `rm -rf`、写文件、改服务、发网络请求等行为。真正的权限边界是远端 SSH user 自己能做什么。

### 5. SSH 连接：`SSHConnectionManager` 维护 persistent connection

`SSHConnectionManager` 持有一个 `ssh2.Client`，`connect()` 会复用已有连接，正在连接时复用同一个 promise，连接超时是 30 秒。证据见 [src/index.ts](../raw/source/src/index.ts#L119)、[src/index.ts](../raw/source/src/index.ts#L132)、[src/index.ts](../raw/source/src/index.ts#L137)、[src/index.ts](../raw/source/src/index.ts#L145)、[src/index.ts](../raw/source/src/index.ts#L195)。

`exec` / `sudo-exec` 第一次被调用时才创建 connection manager；认证可以用 password，也可以读取 `--key` 指向的私钥文件。证据见 [src/index.ts](../raw/source/src/index.ts#L361)、[src/index.ts](../raw/source/src/index.ts#L373)、[src/index.ts](../raw/source/src/index.ts#L375)、[src/index.ts](../raw/source/src/index.ts#L376)。

### 6. 普通执行：SSH exec 返回 stdout，stderr 被当成错误

主执行函数是 `execSshCommandWithConnection()`。没有 `su` shell 时，它调用 `conn.exec(command)`，收集 stdout/stderr；stream close 时，如果 stderr 非空就 reject，否则返回 MCP text content。证据见 [src/index.ts](../raw/source/src/index.ts#L500)、[src/index.ts](../raw/source/src/index.ts#L553)、[src/index.ts](../raw/source/src/index.ts#L554)、[src/index.ts](../raw/source/src/index.ts#L577)、[src/index.ts](../raw/source/src/index.ts#L581)、[src/index.ts](../raw/source/src/index.ts#L585)。

这个设计简单，但有一个行为边界：很多正常命令会向 stderr 打 warning。当前实现只要 stderr 有内容就把整个 tool call 当错误处理，即使 exit code 可能是 0。【推断得出】依据是 close 回调只检查 `stderr` 字符串，不先判断 exit code 是否失败。

### 7. sudo / su：两种提升权限路径

`sudo-exec` 的普通路径是把命令包成：

```bash
sudo -n sh -c '...'
```

如果传了 `--sudoPassword`，则改成通过 `printf` 把密码 pipe 给 `sudo -S`。证据见 [src/index.ts](../raw/source/src/index.ts#L472)、[src/index.ts](../raw/source/src/index.ts#L480)、[src/index.ts](../raw/source/src/index.ts#L484)、[src/index.ts](../raw/source/src/index.ts#L486)。

`--suPassword` 是另一条路径：connection manager 打开一个 interactive shell，发送 `su -`，看到 password prompt 后写入密码，再用 `#` 判断是否进入 root prompt。之后 `execSshCommandWithConnection()` 会优先把命令写入这个 persistent root shell。证据见 [src/index.ts](../raw/source/src/index.ts#L231)、[src/index.ts](../raw/source/src/index.ts#L246)、[src/index.ts](../raw/source/src/index.ts#L264)、[src/index.ts](../raw/source/src/index.ts#L271)、[src/index.ts](../raw/source/src/index.ts#L516)。

这说明 `sudo-exec` 和 `suPassword` 都是高风险能力。尤其是把真实密码写入 MCP 配置或命令行参数时，要把配置 scope 控制在个人本地，避免提交到项目级 `.mcp.json`。

### 8. Stdio transport：它不是 HTTP 服务

主函数只创建 `StdioServerTransport` 并 `server.connect(transport)`，随后注册 SIGINT/SIGTERM/exit cleanup。证据见 [src/index.ts](../raw/source/src/index.ts#L695)、[src/index.ts](../raw/source/src/index.ts#L696)、[src/index.ts](../raw/source/src/index.ts#L701)、[src/index.ts](../raw/source/src/index.ts#L710)。

因此这个项目的常规接入方式是由 MCP client 作为子进程拉起，不是打开一个长期监听端口供外部访问。

## 数据流 / 状态流

典型 `exec` 调用链：

1. MCP client 根据配置启动 `npx -y ssh-mcp -- --host=... --user=... --key=...`。
2. `ssh-mcp` 解析 argv，验证 host/user，创建 stdio MCP server。
3. 用户让模型执行远端操作；模型发起 MCP `tools/call`，工具名为 `exec`。
4. server 取 `command`，通过 `sanitizeCommand()` 做基础校验。
5. 如果还没有 SSH connection，读取 password 或 private key，创建 `SSHConnectionManager` 并连接远端 host。
6. server 调 `conn.exec(command)`。
7. stdout 被包装成 MCP text content 返回给模型；stderr 非空则返回 MCP error。
8. 进程收到退出信号时关闭 persistent SSH connection。

典型 `sudo-exec` 调用链：

1. 启动时不传 `--disableSudo`，工具才会存在。
2. 工具调用时同样先校验 `command`。
3. 没有 `sudoPassword` 时使用 `sudo -n`，即远端如果需要密码会失败。
4. 有 `sudoPassword` 时用 `printf` pipe 给 `sudo -S`。
5. 如果配置了 `suPassword` 并已建立 `su` root shell，则后续命令可能直接走 persistent root shell。

关键 side effects：

- 远端命令拥有 SSH user 的真实权限。
- `sudo-exec` 可能拥有 root 权限。
- 命令输出会回到 MCP client，上下文可能进入模型会话或客户端日志。
- password/key path 写在 MCP 配置里；如果使用项目级配置，容易泄露给仓库或团队成员。
- timeout 在主工具路径上不等于可靠终止远端进程。

## 具体使用方式 / 行动清单

### 推荐的低风险试用姿势

优先用专门的低权限 SSH user 和 key auth，不要一上来给 root password：

```bash
claude mcp add --transport stdio ssh-mcp --scope local -- \
  npx -y ssh-mcp -- \
  --host=YOUR_HOST \
  --user=limited-user \
  --key=/absolute/path/to/id_ed25519 \
  --timeout=30000 \
  --disableSudo
```

然后只问可观察命令，例如：

```text
Run `uname -a` and `df -h` on the remote server.
```

### 需要 sudo 时的姿势

只有确认要让模型执行管理员命令时，才启用 `sudo-exec`：

```bash
claude mcp add --transport stdio ssh-mcp --scope local -- \
  npx -y ssh-mcp -- \
  --host=YOUR_HOST \
  --user=admin \
  --key=/absolute/path/to/id_ed25519 \
  --sudoPassword=YOUR_SUDO_PASSWORD \
  --timeout=30000
```

更稳妥的替代方案是远端 `sudoers` 只允许一小组无密码诊断命令，然后 MCP 配置不保存 sudo password。`ssh-mcp` 自身没有这层策略，需要在远端 OS 权限系统里做。

### 上游项目验证路径

上游仓库给了测试和 Inspector 路径：

```bash
npm install
npm run build
npm run inspect
```

如果要跑集成测试，需要先启动测试 SSH 服务：

```bash
docker compose up -d
npm test
```

测试 SSH 服务来自 [docker-compose.yml](../raw/source/docker-compose.yml#L1)，默认暴露 `127.0.0.1:2222`，测试 user/password 是 `test` / `secret`。相关 smoke test 和 persistent connection test 见 [smoke.ssh.test.ts](../raw/source/test/smoke.ssh.test.ts#L9)、[persistent-connection.test.ts](../raw/source/test/persistent-connection.test.ts#L38)。

本文本次没有执行完整 `npm test`，因为目标是下载和用途研究，不是验证上游项目在本机完整运行。若要进入可用性评估，最小下一步是按上述 Docker 路径跑一遍，并额外测试 timeout 是否会留下远端 `sleep` 进程。

## 证据汇总

| 来源类型 | 本地归档 | 支撑结论 |
| --- | --- | --- |
| official-source / README | [README.md](../raw/source/README.md) | 项目定位、工具列表、安装方式、Claude Code 配置、timeout/maxChars/sudo 参数 |
| repository metadata | [github-repo.json](../raw/github-repo.json) | 仓库描述、默认分支、license、pushed_at、stars/forks/open issues 等辅助元数据 |
| source code / package | [package.json](../raw/source/package.json) | npm bin、Node 版本、依赖、build/test/inspect 脚本 |
| source code / MCP server | [src/index.ts](../raw/source/src/index.ts) | argv 解析、MCP stdio server、tool schema、SSH connection manager、exec/sudo-exec 实现 |
| source code / tests | [test/](../raw/source/test/) | maxChars、description、sudo、persistent connection、zod compatibility 的测试意图 |
| source code / docker | [docker-compose.yml](../raw/source/docker-compose.yml) | 集成测试用 OpenSSH server 环境 |

## 结论列表

| 结论 | 置信度 | 解释深度 | 系统定位 | 边界条件 |
| --- | --- | --- | --- | --- |
| `ssh-mcp` 是单机 SSH command bridge，把 MCP tool call 转成远端 shell command | 【有明确证据支撑】 | [机制性] | MCP tool adapter / remote execution bridge | 基于当前 README 与 `src/index.ts`；不覆盖未来 release |
| 工具面只有 `exec` 和可选 `sudo-exec`，没有文件资源、日志资源、多主机管理或命令模板 | 【有明确证据支撑】 | [机制性] | Tool surface | 文件传输可通过 shell 间接完成，但项目没有独立 MCP file tool |
| 安全边界主要来自 SSH 账号权限和 MCP 配置 scope，不是项目内置策略引擎 | 【有明确证据支撑】 | [结构性] | Security boundary | 若外层 MCP client 另有审批/allowlist，则可额外收紧 |
| README 对 timeout 的“automatic process abortion”描述与主工具路径实现不完全一致 | 【有明确证据支撑】 | [机制性] | Failure handling | 基于归档 commit；未来可能修复 |
| 它适合受控诊断和低风险远端操作，不适合作为无人值守生产 root 运维入口 | 【推断得出】 | [情境性] | Usage decision | 推断依据是任意 shell 执行、sudo/root 能力、缺少 allowlist 和审计策略；若用户在外层加审批和远端 sudoers 限制，适用范围可扩大 |

## 系统性总结

### 架构全景

`ssh-mcp` 的整体结构很小：

- **MCP client**：Claude Code、Claude Desktop、Cursor、Windsurf 等，负责启动本地 server 并发出 tool call。
- **ssh-mcp stdio server**：接收 MCP JSON-RPC 消息，暴露 `exec` / `sudo-exec`。
- **SSHConnectionManager**：维护一个 persistent `ssh2.Client`，按需连接和复用远端连接。
- **Remote shell**：执行普通 shell command、`sudo sh -c` command，或 persistent `su` root shell command。

核心张力是：这个项目把远端操作能力交给模型，换来很直接的自动化体验；代价是权限面非常真实，必须靠 SSH 账号、MCP 配置 scope、人工确认和远端系统权限来控风险。

### 流程全景

流程分为四段：

1. **配置阶段**：在 MCP client 里写入 host、user、password/key、timeout、maxChars、sudo 开关。
2. **启动阶段**：client 拉起本地 stdio server，server 校验基本配置。
3. **执行阶段**：模型调用 `exec` / `sudo-exec`，server 建立或复用 SSH connection，远端执行 command。
4. **回收阶段**：stdout/stderr 被映射回 MCP response，进程退出时关闭 connection。

异常分支主要有：缺少 host/user、SSH 连接失败、命令为空或过长、stderr 非空、sudo 需要密码但未提供、su elevation timeout、命令执行 timeout。

### 决策地图

| 选择 | 适用场景 | 默认建议 | 优化路径 |
| --- | --- | --- | --- |
| password vs key | 临时测试 vs 稳定使用 | key auth | 单独生成低权限 key，限制来源和 command 权限 |
| `exec` vs `sudo-exec` | 普通诊断 vs 管理员操作 | `exec` | 远端 sudoers 限制可执行命令 |
| `--disableSudo` | 不需要 root 能力 | 默认开启这个 flag | 只有明确需要时移除 |
| `--maxChars` 默认值 | 限制一次性超长命令 | 保持 `1000` | 对脚本类操作改用远端已有脚本或手动上传 |
| 项目级 vs 用户级 MCP 配置 | 团队共享 vs 个人机器 | `--scope local` 或 user-local 私密配置 | 不把 password 写入 `.mcp.json` |
| 用于生产 | 只读诊断 vs 变更操作 | 只读/低权限 | 外层审批、日志、堡垒机、最小 sudo 权限 |

## 认知升级声明

- **结构洞察**：`ssh-mcp` 不是一个“会 SSH 的 agent”，而是 MCP tool adapter：模型仍在外部 MCP client 中，项目只负责把 tool call 送到远端 shell。
- **因果洞察**：自然语言能变成远端操作，不是因为项目理解运维语义，而是因为模型选择调用 `exec`，`exec` 把字符串原样交给 SSH shell。
- **权衡洞察**：实现越薄，接入越快；但越薄也意味着权限治理、命令审批、审计、host key 策略、secret 管理都要交给外层系统。
- **边界洞察**：结论适用于归档 commit 的开源代码和 README；如果未来版本加入 allowlist、policy engine、PTY 管理或真实 timeout kill，风险判断需要重看。

## 证据-系统映射表

| 系统模块 | 流程节点 | 关键结论 | 支撑证据 | 置信度 |
| --- | --- | --- | --- | --- |
| README | 产品定位 | 本地 MCP server 暴露 Linux/Windows SSH control | [README.md](../raw/source/README.md#L14), [README.md](../raw/source/README.md#L33) | 【有明确证据支撑】 |
| package | 启动入口 | npm `ssh-mcp` bin 指向 `build/index.js` | [package.json](../raw/source/package.json#L7) | 【有明确证据支撑】 |
| argv parser | 配置阶段 | host/user/timeout/maxChars/sudo 等由启动参数决定 | [src/index.ts](../raw/source/src/index.ts#L10), [src/index.ts](../raw/source/src/index.ts#L31) | 【有明确证据支撑】 |
| tool registry | MCP 工具面 | 暴露 `exec` 和可选 `sudo-exec` | [src/index.ts](../raw/source/src/index.ts#L350), [src/index.ts](../raw/source/src/index.ts#L420) | 【有明确证据支撑】 |
| sanitizer | 输入边界 | 只检查类型、空字符串和长度，不做命令策略 | [src/index.ts](../raw/source/src/index.ts#L73), [src/index.ts](../raw/source/src/index.ts#L84) | 【有明确证据支撑】 |
| SSH manager | 远端连接 | 使用 persistent `ssh2.Client`，按需连接并复用 | [src/index.ts](../raw/source/src/index.ts#L119), [src/index.ts](../raw/source/src/index.ts#L132) | 【有明确证据支撑】 |
| exec implementation | 执行阶段 | `conn.exec(command)` 后 stdout 成功返回、stderr 转错误 | [src/index.ts](../raw/source/src/index.ts#L554), [src/index.ts](../raw/source/src/index.ts#L585) | 【有明确证据支撑】 |
| timeout paths | 异常处理 | 主工具路径 timeout 不明确终止远端进程，旧函数才有 `pkill` | [src/index.ts](../raw/source/src/index.ts#L508), [src/index.ts](../raw/source/src/index.ts#L622) | 【有明确证据支撑】 |
| tests | 验证意图 | 仓库覆盖 maxChars、sudo、persistent connection、zod v3 compatibility | [maxChars.test.ts](../raw/source/test/maxChars.test.ts#L5), [sudo-exec.test.ts](../raw/source/test/sudo-exec.test.ts#L76), [persistent-connection.test.ts](../raw/source/test/persistent-connection.test.ts#L10), [zod.compat.test.ts](../raw/source/test/zod.compat.test.ts#L3) | 【有明确证据支撑】 |

## 边界与不确定性

### 已确认边界

- 覆盖来源：本地归档的 `tufantunc/ssh-mcp` 仓库快照 [raw/source](../raw/source/)，GitHub API metadata [raw/github-repo.json](../raw/github-repo.json)。
- 覆盖 commit：`463d25fee532990be75794afd674523eac423321`，默认分支 `main`。
- 覆盖模式：stdio MCP server、本地 npm/Node 启动、单 SSH host 配置、`exec` / `sudo-exec` 工具路径。
- 覆盖判断：用途、核心调用链、权限边界、README 与源码之间的 timeout 差异。

### 未覆盖范围

- 没有实际连接远端 SSH server 执行命令。
- 没有运行 `npm install`、`npm run build`、`npm test` 或 MCP Inspector。
- 没有验证 npm registry 上发布包的 tarball 是否与 GitHub commit 完全一致。
- 没有验证各 MCP client 的实际审批 UI、日志行为、secret 存储方式。
- 没有验证 `ssh2` 默认 host key 行为在不同环境下的最终安全语义；源码中没有看到项目自己配置 `hostVerifier` 或 host key pinning。

### 推断项

- 【推断得出】“适合低风险受控运维，不适合作为无人值守生产 root 入口”：依据是任意 shell command、sudo/root 能力、缺少 command allowlist、缺少项目内审计策略。若外层 MCP client 提供强审批，远端账号权限被严格限制，此判断的风险等级会下降。
- 【推断得出】“多主机应配多个 MCP server 实例”：依据是模块级单 host/user/connectionManager；如果未来版本增加 host 参数或连接池，这个判断会失效。
- 【推断得出】“description 不是纯展示字段”：依据是源码把 description 拼进 shell command；如果未来改为只记录在日志或 MCP annotations，此判断会失效。

### 待验证项

1. **可运行性验证**：在 [raw/source](../raw/source/) 执行 `npm install && npm run build`，确认 TypeScript 构建通过。
2. **集成测试验证**：执行 `docker compose up -d && npm test`，确认测试 SSH server、sudo、persistent connection、maxChars 行为都通过。
3. **timeout 真实行为验证**：用 `--timeout=1000` 调 `sleep 30`，随后在远端查 `ps`，确认主工具路径是否留下进程。
4. **stderr 行为验证**：执行一个 exit code 0 但写 stderr 的命令，确认 MCP client 端体验是否过于保守。
5. **secret 暴露验证**：检查目标 MCP client 在 local/user/project scope 下如何保存 `--password`、`--sudoPassword` 和 `--key`。
