# ssh-mcp-for-longterm

这个仓库归档并整理 `Claude Code + tufantunc/ssh-mcp + tmux` 的远端 Linux 长任务操作方案。

## 内容

- [Claude Code + ssh-mcp + tmux 稳定操作远端 Linux runbook](docs/claude-code-ssh-mcp-tmux-remote-linux-runbook.md)
- [ssh-mcp 用途与实现研究](docs/ssh-mcp-remote-command-mcp-research.md)
- [远端 cc-tmux helper 模板](docs/templates/cc-tmux-helper.sh)
- [raw archive](raw/)：上游 `tufantunc/ssh-mcp` 源码快照、Claude Code MCP 文档归档、tmux 手册归档

## 核心结论

推荐架构是：

```text
Claude Code on PC -> local ssh-mcp stdio server -> SSH low-priv user -> remote tmux session
```

`ssh-mcp` 只负责短控制命令；长任务、日志跟随、构建、服务排查都放进远端 `tmux`。默认使用低权限 SSH user、key auth、`--disableSudo` 和远端受限 `sudoers`，不要把 root/sudo password 写进 MCP 配置。

## 快速入口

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

远端初始化 helper：

```bash
mkdir -p ~/.claude-remote/bin ~/.claude-remote/logs ~/.claude-remote/work
install -m 755 docs/templates/cc-tmux-helper.sh ~/.claude-remote/bin/cc-tmux
~/.claude-remote/bin/cc-tmux init
```
