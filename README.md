# machine-steward：让 AI 当这台电脑的资源管家

电脑卡死，很多时候不是机器不够大，是没人管：人这边开着一堆不用的应用，AI 这边干完活留下 MCP 服务、无头浏览器、卡住的脚本没收。我们把电脑权限交给了 AI，却从没让它管这台机器的资源。

这个项目把这件事交给 AI。Mac、Windows、Linux 都能用。

## 三种用法，按你用的 Claude 选

| 你在哪里用 | 装什么 | 能做什么 |
|---|---|---|
| Claude Code 命令行、Claude 桌面版的 Code 页 | Claude Code 插件 | 体检、汇报、经你同意清理；开工时内存吃紧或发现残留会提醒 |
| Claude 桌面版的普通对话（Mac、Windows） | 桌面扩展 `machine-steward.mcpb`（实验性） | 体检、汇报、经你同意清理 |
| 什么都不想装，或者用 Codex 等别的 AI | 不装，用 [提示词.md](提示词.md) | 整段发给 AI，它照着体检、清理、立规矩 |

Cowork 和网页版是在云端跑代码，看不到你的电脑，用不了。

### 装 Claude Code 插件

在 Claude Code 里（桌面版的 Code 页也可以在「+ → 插件」里加）：

```
/plugin marketplace add xntj-ai/machine-steward
/plugin install machine-steward@machine-steward
```

装好后新开一个会话生效。

### 装桌面扩展（实验性）

还没在 Claude 桌面版里实装测过：扩展里的程序在 Mac、Windows 上按协议直接调用测过，体检、关进程、拒绝没确认的请求都正常，但装进桌面版这一步没验。用上有问题欢迎提 issue。


从 [Releases](https://github.com/xntj-ai/machine-steward/releases) 下载 `machine-steward.mcpb`，双击，或者拖进 Claude 桌面版的「设置 → 扩展」。装好后在对话里说「我的电脑好卡，帮我看看」。

想让对话里的 AI 按这套做法来，再把 `skills/machine-steward` 打成 zip，在桌面版的技能里上传。

## 安全边界

- 体检只读。清理必须经你同意。
- 只按**凭证**关进程：凭证是「进程编号 + 启动时间」，不接受裸进程编号。动手前再核一遍，进程退出了、编号被别的进程占了、或者它已经不在清单里，一律跳过；强制结束之前还会再核一次启动时间。
- 进清单要同时满足：脱离了终端（原来的会话已经没了）、属于当前用户、启动超过 10 分钟、不是系统进程。命令行像 AI 开出来的（MCP 服务、无头浏览器、Playwright）进「疑似残留」，其余进「其他后台进程」，由 AI 读命令判断、你点头。
- 永远不进清单、也就关不到的：挂着终端的会话、托管会话的进程（比如 tmux）、图形应用、系统进程、由 systemd 管着的服务、Claude Code 的后台会话管理进程（`claude daemon`）。无人值守跑的 `claude -p` 不当成疑似残留。
- 不用 `pkill`、`killall`、`taskkill /IM` 这种按名字批量杀的命令。
- 桌面扩展的「关闭进程」工具标成了「有破坏性」，Claude 桌面版调用它之前会请你批准。**别点「总是允许」**：AI 自己填的「用户已同意」参数挡不住它，你的批准才是最后一道关。

## 开工提醒会不会添乱

这几种情况都实测过：

- 机器正常时一声不吭；同一批残留 24 小时内只提一次；内存吃紧时每次都提。
- 提醒只让 AI 告诉你一声，然后照常干活，重活分批做。不会让无人值守的任务停下来等人：「吃紧就先问我」这种写法，在无人值守的任务里 6 次全停住不干。
- 每次开工的检查：Mac 约 0.07 秒，Linux 约 0.1 到 0.5 秒，Windows 约 1.5 秒（要先起 PowerShell）。
- Windows 上开工提醒要装了 Git Bash 才有。故意没用 `bash` 去调：没装 Git Bash 时，`bash` 会去启动 WSL。

## 直接用脚本

```
scripts/steward.sh check            # Mac、Linux：完整体检
scripts/steward.ps1 check           # Windows（powershell -NoProfile -ExecutionPolicy Bypass -File ...）
... brief                           # 一行摘要，正常时无输出
... status                          # 状态栏用，如「内存🟢 交换0.4G」
... suspects | detached             # 两份清单，第一列是凭证
... json                            # 机器读的完整体检
... kill <凭证>...                  # 只关仍在清单里、启动时间对得上的进程
```

接口约定见 [scripts/CONTRACT.md](scripts/CONTRACT.md)。`steward.sh` 兼容 macOS 自带的 bash 3.2。测试：`bash tests/probes.sh`（Mac、Linux）、`tests/probes.ps1`（Windows）、`node tests/mcp_client.js`（桌面扩展）。

## 内存够不够，怎么判

| 系统 | 看什么 | 黄（吃紧） | 红（严重） |
|---|---|---|---|
| Mac | 系统的内存压力 | 系统判黄 | 系统判红 |
| Linux | `/proc/pressure/memory`；没有时看可用内存 | 过去一分钟有进程在等内存的时间 ≥ 10%；可用 < 10% | 所有进程都在等内存的时间 ≥ 10%；可用 < 5% |
| Windows | 可用内存、已提交占上限 | 可用 < 10%，或已提交 ≥ 90% | 可用 < 5%，或已提交 ≥ 97% |

Mac 的三档是系统给的；Linux、Windows 的门槛是本项目定的。

## 参考

- 苹果：[活动监视器的内存压力怎么看](https://support.apple.com/guide/activity-monitor/check-if-your-mac-needs-more-ram-actmntr34865/mac)（黄色＝以后可能要加内存，红色＝需要更多内存）
- Linux：[PSI 压力指标](https://docs.kernel.org/accounting/psi.html)
- Claude Code 官方：[排障文档](https://code.claude.com/docs/en/troubleshooting)、[hooks](https://code.claude.com/docs/en/hooks)、[桌面版](https://code.claude.com/docs/en/desktop)；桌面扩展：[MCPB](https://github.com/modelcontextprotocol/mcpb)
- 社区里的同类清理工具，思路各有取舍：[claude-code-cleanup](https://github.com/YuancFeng/claude-code-cleanup)、[cc-reaper](https://github.com/thequert/cc-reaper)、[zclean](https://github.com/TheStack-ai/zclean)

## 已知限制

- 不在收工时自动清理：SessionEnd hook 默认只有 1.5 秒、会话崩溃时也不触发，所以改成下次开工时发现、经你同意再清。
- 脚本按关键词和进程关系找候选，判断不了来历；「其他后台进程」那份清单需要 AI 逐个读命令。
- 开工提醒只把情况告诉 AI，不拦它开工。
- 桌面扩展只声明了 Mac 和 Windows：Linux 桌面版还是测试版，官方没写支持扩展。
- Windows 上，脚本如果跑在会话 0（比如经 ssh 进来的 Claude Code），桌面上开的程序进不了清单，体检开头会提示。

MIT License
