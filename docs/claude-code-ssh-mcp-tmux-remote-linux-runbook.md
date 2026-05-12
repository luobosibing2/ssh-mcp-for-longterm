# Claude Code + ssh-mcp + tmux：稳定操作远端 Linux 的方案

## 研究问题 / 目标

用户问的是：`Claude Code + tufantunc/ssh-mcp + tmux` 这套组合能不能让 PC 稳定连接并操作远端 Linux 机器，具体该怎么做。

本文给出一个可落地方案：PC 上运行 Claude Code 和本地 `ssh-mcp` MCP server；`ssh-mcp` 只负责把短命令通过 SSH 送到远端；远端 Linux 用 `tmux` 承接长任务、交互式 shell、日志和断线恢复。

本方案基于这些资料：

- `ssh-mcp` 本地归档源码：[raw/source](../raw/source/)；上游官方仓库：https://github.com/tufantunc/ssh-mcp
- Claude Code MCP 官方文档本地归档：[claude-code-mcp.html](../raw/claude-code-mcp.html)；官方 URL：https://code.claude.com/docs/en/mcp
- tmux 手册本地归档：[tmux-arch-manpage.html](../raw/tmux-arch-manpage.html)；官方/手册 URL：https://man.archlinux.org/man/tmux.1.en
- tmux Advanced Use 本地归档：[tmux-advanced-use.md](../raw/tmux-advanced-use.md)；上游 wiki raw：https://raw.githubusercontent.com/wiki/tmux/tmux/Advanced-Use.md

## 快速导读

- **是啥**：这不是“让 Claude Code 远程登录一台机器”，而是把远端 Linux 包装成一个 MCP 工具，再用 tmux 在远端保存操作上下文。
- **怎么用**：PC 上 `claude mcp add --transport stdio ssh-linux -- ... ssh-mcp ...`；远端预装 `tmux` 和一个 `cc-tmux` helper；Claude Code 通过 `exec` 调 `cc-tmux run/capture/tail`。
- **何时使用**：适合远端巡检、部署观察、日志分析、构建、长时间脚本、服务状态排查。尤其适合 PC 网络不稳定、Claude Code 重启、SSH 短断的场景。
- **为何如此**：`ssh-mcp` 的主执行路径有 timeout，且不是强会话管理器；tmux 会话能在 SSH 断开后继续后台运行，并可通过 `capture-pane` 抓回输出。
- **一句话总结**：**Claude Code 负责决策，ssh-mcp 负责短命令通道，tmux 负责远端持久执行面。**

## 先给答案

1. 这套方案可行，但稳定性的关键不是 `ssh-mcp` 自身，而是把所有长任务放进远端 tmux。【有明确证据支撑】`ssh-mcp` 的工具是 `exec` / `sudo-exec`，主路径 timeout 后只返回错误；tmux 手册说明 session 可 detach 后继续后台运行并重新 attach。
2. 推荐默认禁用 `sudo-exec`，使用低权限 SSH user + key auth + 远端受限 `sudoers`。不要把 root password 或 sudo password 写进 Claude Code MCP 配置。【推断得出】依据是 `ssh-mcp` 暴露任意 shell command，且源码没有 command allowlist、host policy 或审计策略。
3. 操作模型应是“短命令控制 tmux，长命令在 tmux 内跑”：`init -> run -> capture/tail -> interrupt/status`。【有明确证据支撑】tmux 官方 Advanced Use 明确说 tmux 适合脚本化，并支持 `send-keys`、`capture-pane`、`pipe-pane`。
4. 稳定性要靠四层：SSH key 可重连、Claude Code MCP local scope、tmux session 持久化、日志文件 + sentinel 标记判断命令完成。【推断得出】这是把 Claude Code、`ssh-mcp` 和 tmux 的边界组合起来后的工程策略；不是上游项目内置的一键能力。

## 推荐架构

```mermaid
flowchart LR
  PC["PC / laptop\nClaude Code"] --> MCP["local stdio MCP server\nnpx -y ssh-mcp"]
  MCP --> SSH["SSH connection\nlow-priv key auth"]
  SSH --> Linux["remote Linux host"]
  Linux --> Tmux["tmux session: cc-ops"]
  Tmux --> Main["window: main\ncommands/builds"]
  Tmux --> Logs["window: logs\njournalctl/tail"]
  Tmux --> Work["~/.claude-remote\nlogs/work/helper"]
```

核心原则：

- `ssh-mcp exec` 只跑短命令：初始化 tmux、发送命令、抓取 pane、读日志、查状态。
- 长命令不直接放在 `ssh-mcp exec` 里等待结束，而是用 `tmux send-keys` 放进远端 session。
- 所有长命令都输出 `__CLAUDE_START:<id>__` 和 `__CLAUDE_DONE:<id>:<rc>__`，Claude Code 通过 `capture` 判断是否结束。
- 输出过大时不让 MCP 一次性返回全部内容，只抓最近 100-300 行，完整输出写入远端日志文件。

## 具体落地步骤

### 0. 远端 Linux 准备

远端必须有 `ssh`、`bash`、`tmux`。推荐单独建一个低权限用户，例如 `claudeops`：

```bash
sudo useradd -m -s /bin/bash claudeops
sudo mkdir -p /home/claudeops/.ssh
sudo chown -R claudeops:claudeops /home/claudeops/.ssh
sudo chmod 700 /home/claudeops/.ssh
```

如果远端是 Debian/Ubuntu：

```bash
sudo apt-get update
sudo apt-get install -y tmux
```

如果远端是 RHEL/CentOS/Fedora：

```bash
sudo dnf install -y tmux
```

### 1. PC 生成专用 SSH key

在 PC 上生成专用 key，不要复用自己的主 key：

```bash
ssh-keygen -t ed25519 -f ~/.ssh/claude_linux_ops -C "claude-code-ssh-mcp"
```

把 public key 放到远端：

```bash
ssh-copy-id -i ~/.ssh/claude_linux_ops.pub claudeops@YOUR_HOST
```

先用普通 SSH 手动验证一次：

```bash
ssh -i ~/.ssh/claude_linux_ops claudeops@YOUR_HOST 'whoami && hostname && tmux -V'
```

### 2. 安装远端 `cc-tmux` helper

本仓已经放了一个 helper 模板：[cc-tmux-helper.sh](templates/cc-tmux-helper.sh)。把它复制到远端：

```bash
ssh -i ~/.ssh/claude_linux_ops claudeops@YOUR_HOST 'mkdir -p ~/.claude-remote/bin ~/.claude-remote/logs ~/.claude-remote/work'
scp -i ~/.ssh/claude_linux_ops tufantunc-ssh-mcp/docs/templates/cc-tmux-helper.sh claudeops@YOUR_HOST:~/.claude-remote/bin/cc-tmux
ssh -i ~/.ssh/claude_linux_ops claudeops@YOUR_HOST 'chmod +x ~/.claude-remote/bin/cc-tmux && ~/.claude-remote/bin/cc-tmux init && ~/.claude-remote/bin/cc-tmux status'
```

helper 暴露这些稳定操作：

```bash
~/.claude-remote/bin/cc-tmux init
~/.claude-remote/bin/cc-tmux status
~/.claude-remote/bin/cc-tmux run main 'uname -a && df -h'
~/.claude-remote/bin/cc-tmux capture main 200
~/.claude-remote/bin/cc-tmux tail main 120
~/.claude-remote/bin/cc-tmux interrupt main
```

### 3. PC 安装 Claude Code MCP server

在本地项目或用户环境中添加 `ssh-mcp`。推荐先用 `--scope local`，并默认 `--disableSudo`：

```bash
claude mcp add --transport stdio --scope local ssh-linux -- \
  npx -y ssh-mcp -- \
  --host=YOUR_HOST \
  --port=22 \
  --user=claudeops \
  --key=/ABSOLUTE/PATH/TO/.ssh/claude_linux_ops \
  --timeout=15000 \
  --maxChars=4000 \
  --disableSudo
```

为什么这些参数这样选：

- `--transport stdio`：`ssh-mcp` 是本地子进程 MCP server，不是 HTTP 服务。
- `--scope local`：把 SSH host、user、key path 留在本地，不写入团队共享 `.mcp.json`。
- `--timeout=15000`：MCP 只跑短控制命令，15 秒足够；长任务进 tmux。
- `--maxChars=4000`：够用来发一段 tmux 控制命令，但不鼓励塞超长脚本。
- `--disableSudo`：避免 Claude Code 直接看到 `sudo-exec` 这个高风险工具。

添加后检查：

```bash
claude mcp list
claude mcp get ssh-linux
```

在 Claude Code 里也可以用 `/mcp` 看 server 是否连上。

### 4. 给 Claude Code 的操作约束

建议在使用时直接告诉 Claude Code：

```text
你可以使用 ssh-linux MCP server 操作远端 Linux。

规则：
1. 不要直接用 exec 跑超过 15 秒的命令。
2. 所有长任务都通过 ~/.claude-remote/bin/cc-tmux run <window> '<command>' 进入 tmux。
3. 观察结果用 ~/.claude-remote/bin/cc-tmux capture <window> 200 或 tail <window> 120。
4. 如果需要持续日志，创建 logs window，不要让 exec 阻塞。
5. 破坏性操作、sudo、删除、重启服务、改防火墙前必须先问我。
6. 每次判断任务完成，要找 __CLAUDE_DONE:<id>:<rc>__ 标记。
```

更具体的第一条测试 prompt：

```text
请用 ssh-linux 的 exec 工具执行：
~/.claude-remote/bin/cc-tmux init &&
~/.claude-remote/bin/cc-tmux run main 'whoami && hostname && uptime && df -h' &&
~/.claude-remote/bin/cc-tmux capture main 120
```

## 日常操作配方

### 查机器状态

让 Claude Code 通过 `ssh-linux exec` 执行：

```bash
~/.claude-remote/bin/cc-tmux run main 'date; uname -a; uptime; free -h; df -h'
~/.claude-remote/bin/cc-tmux capture main 120
```

### 跑长任务

```bash
~/.claude-remote/bin/cc-tmux run main 'cd /srv/app && git status && npm ci && npm run build'
~/.claude-remote/bin/cc-tmux capture main 200
```

如果还没有出现 `__CLAUDE_DONE`，继续抓：

```bash
~/.claude-remote/bin/cc-tmux capture main 200
```

### 追日志

创建单独 window：

```bash
~/.claude-remote/bin/cc-tmux new logs 'journalctl -u YOUR_SERVICE -f'
~/.claude-remote/bin/cc-tmux capture logs 200
```

如果只是看最近日志，不要启动 long-running tail：

```bash
journalctl -u YOUR_SERVICE -n 200 --no-pager
```

### 运行复杂脚本

先在远端写脚本，再 `run-file`：

```bash
cat > ~/.claude-remote/work/deploy-check.sh <<'EOF'
set -euo pipefail
cd /srv/app
git status
npm ci
npm run build
systemctl --user status my-app --no-pager || true
EOF

~/.claude-remote/bin/cc-tmux run-file main ~/.claude-remote/work/deploy-check.sh
~/.claude-remote/bin/cc-tmux capture main 200
```

这比把很长的脚本塞进 `ssh-mcp exec` 更稳，也更容易复查。

### 中断卡住的任务

```bash
~/.claude-remote/bin/cc-tmux interrupt main
~/.claude-remote/bin/cc-tmux capture main 120
```

如果中断不了，再查进程：

```bash
ps -ef | grep -E 'npm|python|java|node|go|cargo' | grep -v grep
```

## sudo 策略

默认不要启用 `ssh-mcp` 的 `sudo-exec`。如果确实要操作服务，优先在远端配置有限 `sudoers`，让低权限用户只能无密码执行少数命令：

```bash
sudo visudo -f /etc/sudoers.d/claudeops
```

示例：

```sudoers
claudeops ALL=(root) NOPASSWD: /usr/bin/systemctl status YOUR_SERVICE
claudeops ALL=(root) NOPASSWD: /usr/bin/journalctl -u YOUR_SERVICE *
claudeops ALL=(root) NOPASSWD: /usr/bin/systemctl restart YOUR_SERVICE
```

这样 Claude Code 仍然只看到 `exec`，但远端 OS 权限层只允许明确动作。不要把 `--sudoPassword=...` 或 `--suPassword=...` 写进 MCP 配置，除非这是一次性测试环境。

## 稳定性设计

| 风险 | 为什么会发生 | 方案里的处理 |
| --- | --- | --- |
| PC 网络断开 | SSH/MCP 子进程可能断 | tmux session 继续在远端跑，恢复后 `capture` |
| Claude Code 重启 | stdio MCP server 重启，连接状态丢失 | 重新连接后 `cc-tmux status/capture` |
| 长命令超过 `ssh-mcp` timeout | `ssh-mcp exec` 有命令 timeout | 只用 `exec` 发短 tmux 控制命令 |
| 输出太大 | MCP 输出会进入模型上下文，Claude Code 有输出限制 | `capture 200` / `tail 120`，完整日志写远端文件 |
| 命令卡住 | 远端进程仍在 tmux pane 内 | `interrupt` 发 `C-c`，必要时人工确认后 kill |
| sudo 权限过大 | `sudo-exec` 是任意 root shell command | 默认 `--disableSudo`，用远端受限 `sudoers` |
| 机器重启 | tmux 不是服务管理器，重启会丢 session | 真正服务交给 systemd，tmux 只做操作会话 |

## 机制依据

### Claude Code 侧

Claude Code 官方 MCP 文档说明它支持安装本地 stdio server，并提供 MCP installation scopes、server 管理、输出限制等机制。本文把 `ssh-mcp` 放在 local scope，是为了避免把 host/user/key path 写入项目共享配置。官方 HTML 已归档到 [claude-code-mcp.html](../raw/claude-code-mcp.html)，原始 URL 是 https://code.claude.com/docs/en/mcp。

`ssh-mcp` README 也给了 Claude Code 的 `claude mcp add --transport stdio ssh-mcp -- npx -y ssh-mcp -- ...` 示例，包含 password、key、timeout、maxChars、sudo/su 参数。证据见 [README.md](../raw/source/README.md#L121)、[README.md](../raw/source/README.md#L127)、[README.md](../raw/source/README.md#L138)、[README.md](../raw/source/README.md#L143)、[README.md](../raw/source/README.md#L148)。

### ssh-mcp 侧

`ssh-mcp` 的主工具是 `exec` 和可选 `sudo-exec`。`exec` 第一次调用时创建 `SSHConnectionManager`，用 password 或 private key 连接远端，然后执行 `execSshCommandWithConnection()`。证据见 [src/index.ts](../raw/source/src/index.ts#L350)、[src/index.ts](../raw/source/src/index.ts#L373)、[src/index.ts](../raw/source/src/index.ts#L375)、[src/index.ts](../raw/source/src/index.ts#L386)、[src/index.ts](../raw/source/src/index.ts#L410)。

主执行路径的 timeout 只是 reject 当前调用，源码里没有在这个路径看到可靠杀掉远端进程的逻辑。证据见 [src/index.ts](../raw/source/src/index.ts#L508)、[src/index.ts](../raw/source/src/index.ts#L512)。这就是为什么本文不建议直接让 `exec` 等待长任务。

### tmux 侧

tmux 手册说明它是 terminal multiplexer，可以创建、访问、控制多个 terminal，并且 session 可 detach 后在后台继续运行、之后重新 attach；每个 session 可有多个 window 和 pane。证据见 [tmux-arch-manpage.html](../raw/tmux-arch-manpage.html#L72)、[tmux-arch-manpage.html](../raw/tmux-arch-manpage.html#L80)。

tmux Advanced Use 说明 tmux 适合脚本化，`send-keys` 可以向 pane 发送按键，`capture-pane -p` 可以把 pane 内容写到 stdout，`pipe-pane` 可以把 pane 输出写入日志文件。证据见 [tmux-advanced-use.md](../raw/tmux-advanced-use.md#L432)、[tmux-advanced-use.md](../raw/tmux-advanced-use.md#L779)、[tmux-advanced-use.md](../raw/tmux-advanced-use.md#L808)、[tmux-advanced-use.md](../raw/tmux-advanced-use.md#L288)。

## 结论列表

| 结论 | 置信度 | 解释深度 | 行动含义 | 边界 |
| --- | --- | --- | --- | --- |
| `ssh-mcp + tmux` 能稳定操作远端 Linux，但必须把长任务放到 tmux | 【有明确证据支撑】 | [机制性] | `exec` 只发控制命令，`tmux` 执行长任务 | 不等于远端服务守护，机器重启后 tmux 会话会消失 |
| 默认应该 `--disableSudo`，不要把 sudo/root password 暴露给 MCP 配置 | 【推断得出】 | [结构性] | 用低权限 user + 远端 sudoers 替代 `sudo-exec` | 个人测试机可临时放宽，但不建议长期使用 |
| `cc-tmux` helper 是这套方案的操作协议层 | 【推断得出】 | [机制性] | 统一 `init/run/capture/tail/interrupt`，减少 Claude Code 自由发挥 | helper 是本文生成模板，不是上游官方组件 |
| 输出要限量抓取 | 【有明确证据支撑】 | [情境性] | 用 `capture 200` / `tail 120`，不要一次性读完整日志 | 需要完整日志时读远端文件或分段 grep |

## 系统性总结

### 架构全景

这套方案有四层：

- **Claude Code**：用户交互和智能决策层。
- **ssh-mcp**：本地 stdio MCP server，提供 SSH shell tool。
- **SSH low-priv user**：远端权限边界。
- **tmux + helper**：远端持久执行和观测层。

核心张力是：模型需要足够能力完成真实远端操作，但又不能直接拿到无限 root shell。本文的默认路径把权力压到低权限 user 和 tmux session 内，把管理动作交给远端 `sudoers` 明确授权。

### 流程全景

1. PC 用 Claude Code 启动 `ssh-mcp`。
2. `ssh-mcp` 通过 key auth 连到远端 `claudeops`。
3. Claude Code 发送 `cc-tmux init/run/capture`。
4. tmux 在远端执行长任务，并把输出留在 pane history 和日志文件。
5. Claude Code 通过 `capture` 或 `tail` 小块读取状态。
6. 断线或重启 Claude Code 后，重新连接并 `status/capture` 恢复上下文。

### 决策地图

| 目标 | 默认选择 | 何时升级 | 不建议 |
| --- | --- | --- | --- |
| 连接远端 | key auth + low-priv user | 需要堡垒机/VPN 时放到 SSH 层处理 | password/root 直连 |
| 命令执行 | `exec` 调 `cc-tmux` | 简单只读命令可直接 `exec` | 长任务直接等 `exec` 返回 |
| 权限提升 | 远端受限 sudoers | 明确服务管理命令 | `--sudoPassword` 长期写入 MCP |
| 输出观察 | `capture 200` / `tail 120` | grep 远端日志文件 | 一次性 dump 大日志 |
| 会话恢复 | `cc-tmux status/capture` | 机器重启后重新 init | 把 tmux 当 systemd |

## 边界与不确定性

### 已确认边界

- 覆盖 PC 侧 Claude Code stdio MCP 接入、`ssh-mcp` 单远端 host 配置、远端 Linux + tmux 操作模型。
- 覆盖 `ssh-mcp` 归档 commit `463d25fee532990be75794afd674523eac423321` 的源码行为。
- 覆盖 tmux session/window/pane、`send-keys`、`capture-pane`、`pipe-pane` 的脚本化用法。

### 未覆盖范围

- 没有在真实远端 Linux 上实测 helper。
- 没有验证 Claude Code 当前版本在本机的 MCP UI、tool approval UI、日志保存位置。
- 没有验证 `ssh-mcp` npm 发布包与归档 GitHub commit 的完全一致性。
- 没有解决 host key pinning；`ssh-mcp` 源码里没有看到项目级 `hostVerifier` 配置，生产环境应结合 VPN、固定内网、堡垒机或 fork 后加 host key 校验。

### 推断项

- 【推断得出】“默认禁用 `sudo-exec` 更安全”：依据是 `ssh-mcp` 的工具面是任意 shell command，且没有 allowlist。若外层 Claude Code 组织策略已有强 allowlist/审批，这个风险可下降。
- 【推断得出】“helper 是稳定操作协议层”：依据是 Claude Code 通过自然语言生成命令容易在 quoting、长输出、超时上不稳定；固定 helper 可以把常用动作收敛成少量命令。

### 待验证项

1. 在目标 PC 上执行 `claude mcp add`，用 `claude mcp list` 和 `/mcp` 确认 server 可用。
2. 在目标远端执行 `cc-tmux init/status/run/capture`，确认 tmux session 能跨 SSH 断开保留。
3. 人为断开 PC 网络或重启 Claude Code，再运行 `cc-tmux capture main 200`，确认能恢复任务上下文。
4. 用一个 5 分钟 `sleep` 或构建命令测试 `ssh-mcp exec` timeout 后 tmux 内任务是否仍在跑。
5. 检查 Claude Code MCP 配置文件，确认没有泄露 password、sudoPassword、suPassword 或私钥内容。
