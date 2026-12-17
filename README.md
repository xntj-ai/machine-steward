# machine-steward：让 AI 当这台电脑的资源管家

电脑卡死，很多时候不是机器不够大，是没人管：人这边开着一堆不用的应用，AI 这边干完活留下 MCP 服务、无头浏览器、卡住的脚本没收。我们把电脑权限交给了 AI，却从没让它管这台机器的资源。

这个项目把这件事交给 AI：AI 留下的残留，按严格的判据**自动关掉**，关完告诉你关了什么；拿不准的只列出来；你自己开的软件只提醒，不替你关。Mac、Windows、Linux 都能用；Claude Code、Codex、Gemini CLI 这类能在你电脑上执行命令的 AI 都能用。

## 按你用的 AI 选装法

| 你在用 | 装什么 | 自动清理什么时候跑 |
|---|---|---|
| Claude Code（命令行，或桌面版的 Code 页） | Claude Code 插件 | 每次开工；想不开 AI 也清，再开定时清理 |
| Codex | `npx skills add` 装技能，再加一段开工钩子 | 每次开工（`codex exec` 无人值守时不清） |
| Gemini CLI、Cursor 等别的 AI | `npx skills add` 装技能 | 开定时清理，每 30 分钟一次 |
| 什么都不想装 | 不装，用 [提示词.md](提示词.md) | 你把提示词发给 AI 的时候 |
| Claude 桌面版的普通对话 | 桌面扩展 `machine-steward.mcpb`（实验性） | 不自动清理，只体检、经你批准再关 |

Cowork 和网页版是在云端跑代码，看不到你的电脑，用不了。

### Claude Code

```
/plugin marketplace add xntj-ai/machine-steward
/plugin install machine-steward@machine-steward
```

装好后新开一个会话生效。

### Codex、Gemini CLI 等别的 AI

```
npx skills add xntj-ai/machine-steward -g
```

技能连同 `scripts/` 一起装进 `~/.agents/skills/machine-steward`，Codex、Gemini CLI、Cursor、GitHub Copilot 等都读这个目录。装好后对 AI 说「我的电脑好卡，帮我看看」。用 Claude Code 的装插件就够了，插件里带着同一份技能，还多一个开工钩子。

想让它不开 AI 也定时清理，对 AI 说「打开 machine-steward 的定时清理」，或者自己跑 `scripts/steward.sh schedule on`（Windows 是 `steward.ps1 schedule on`）。

Codex 想每次开工就清一遍，在 `~/.codex/hooks.json` 里加一段（已有这个文件就并进 `SessionStart`）：

```json
{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"sh ~/.agents/skills/machine-steward/scripts/hook.sh --agent codex","timeout":30}]}]}}
```

路径按 `npx skills add` 实际装到的位置改。

### 桌面扩展（实验性）

从 [Releases](https://github.com/xntj-ai/machine-steward/releases) 下载 `machine-steward.mcpb`，双击，或者拖进 Claude 桌面版的「设置 → 扩展」。还没在桌面版里实装测过：扩展里的程序在 Mac、Windows 上按协议直接调用测过，但装进桌面版这一步没验，有问题欢迎提 issue。

## 自动清理关什么、不关什么

**同时满足这些才自动关**：

- 命令一看就是 AI 开的：MCP 服务、无头浏览器、Playwright 这一类；
- 原来开它的会话已经没了（脱离了终端），属于你这个用户，不是系统进程；
- 开了 30 分钟以上；
- 不在你的保留名单里；
- 它和它的子进程都没在用网络端口（在用的多半是别的会话还连着的服务）；
- 如果是浏览器，用的是临时目录里的配置（用长期配置的，强关会丢登录）；
- 不是系统服务管理器拉起来的，也不是关掉后马上又被拉起来的。

**怎么关**：连同子进程一起关，先正常结束，最多等 3 秒，还在才强制；动手前先写日志，强制之前再核一遍启动时间，编号被别的进程占了就不动。

**这些时候只列出、不关**：第一次运行（先让你看看以后会关哪些）；一次要关的超过 8 个（多半是判据出了错）；跑在容器里或 Windows 的会话 0；你设了暂停。

**永远不自动关**：

- 认不出来历的后台进程。只列出来，等 AI 或你判断。
- 你自己开的应用。只提醒哪个该关、能腾出多少。
- 挂着终端的会话、托管会话的进程（比如 tmux）、系统进程、systemd 管着的服务、Claude Code 的后台会话管理进程（`claude daemon`）。这些连清单都不进。

**你能管的开关**：

- 保留名单：Mac、Linux 在 `~/.config/machine-steward/keep.txt`，Windows 在 `%APPDATA%\machine-steward\keep.txt`。一行写一段命令行里的字，不分大小写；名单读不了时整轮不清。
- 暂停：设环境变量 `STEWARD_AUTO_CLEAN=0`，或在状态目录（Mac、Linux `~/.cache/machine-steward/`）放一个 `paused` 文件。
- 明细：每次关了什么，记在状态目录的 `cleaned.log`。

不用 `pkill`、`killall`、`taskkill /IM` 这种按名字批量杀的命令。

## 开工钩子会不会添乱

都实测过：

- 没东西可清、内存正常时一声不吭；关了东西告诉你一句；内存吃紧时每次都说。
- 无人值守时（`claude -p`、`codex exec`）不清理、不出声，不让 AI 停下来等人。
- 内存吃紧时只让 AI 分批做重活，不停下来等你；只有严重时才停。写成「吃紧就先问我」，无人值守的任务 6 次全停住不干。
- 每次开工的检查（没东西可清时）：Mac 约 0.3 秒，Linux 约 0.15 到 0.25 秒，Windows 约 1.5 到 1.9 秒（要先起 PowerShell）。
- Windows 上 Claude Code 的开工钩子要装了 Git Bash 才有。故意没用 `bash` 去调：没装 Git Bash 时，`bash` 会去启动 WSL。

## 直接用脚本

```
scripts/steward.sh check            # Mac、Linux：完整体检
scripts/steward.ps1 check           # Windows（powershell -NoProfile -ExecutionPolicy Bypass -File ...）
... clean [--dry-run]               # 自动清理；--dry-run 只列出
... schedule on|off|status          # 定时清理，每 30 分钟一次
... suspects | detached             # 两份清单，第一列是凭证
... kill <凭证>...                  # 只关仍在清单里、启动时间对得上的进程，连同子进程
... brief | status | json           # 一行摘要、状态栏一行、机器读的完整体检
```

脚本在 `skills/machine-steward/scripts/`，接口约定见 [CONTRACT.md](skills/machine-steward/scripts/CONTRACT.md)。`steward.sh` 兼容 macOS 自带的 bash 3.2。测试：`bash tests/probes.sh`（Mac、Linux）、`tests/probes.ps1`（Windows）、`node tests/mcp_client.js`（桌面扩展）。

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
- Claude Code 官方：[排障文档](https://code.claude.com/docs/en/troubleshooting)、[hooks](https://code.claude.com/docs/en/hooks)；桌面扩展：[MCPB](https://github.com/modelcontextprotocol/mcpb)；跨 AI 装技能：[skills](https://github.com/vercel-labs/skills)
- 社区里的同类清理工具，思路各有取舍：[claude-code-cleanup](https://github.com/YuancFeng/claude-code-cleanup)、[cc-reaper](https://github.com/thequert/cc-reaper)、[zclean](https://github.com/TheStack-ai/zclean)

## 已知限制

- 不在收工时清：Claude Code 的收工钩子默认只给 1.5 秒，会话崩溃时也不触发，所以放在开工和定时。
- 脚本按关键词和进程关系认 AI 残留，认不出来历的一律不自动关。
- Codex 的开工钩子只在 Mac 上实测过；第一次用要在 Codex 的 `/hooks` 里信任它（我们测试时跳过了信任这一步）。Windows 上的 Codex 钩子、Gemini CLI 等别家的钩子没测，这些用定时清理。
- 桌面扩展只声明了 Mac 和 Windows：Linux 桌面版还是测试版，官方没写支持扩展。
- Windows 上，脚本跑在会话 0（比如经 ssh 进来的 AI）时看不到桌面上开的程序，只列出不清理。

MIT License
