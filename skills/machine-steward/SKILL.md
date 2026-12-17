---
name: machine-steward
description: 当这台电脑（Mac、Windows、Linux）的资源管家——体检内存够不够用，找出最占内存的应用、开了太久的 AI 会话；AI 留下的残留进程（原会话已结束的 MCP 服务、无头浏览器）按严格判据自动关掉并汇报，拿不准的只列出、用户自己的应用只提醒；给出能长期见效的设置。Claude Code、Codex、Gemini CLI 等能在本机执行命令的 AI 通用。Use when 用户说「电脑卡 / 卡死 / 内存不够 / 风扇狂转 / 要不要换电脑 / 帮我清一下内存 / 看看谁在占内存」，或开工时上下文里出现【machine-steward】。NOT for 清磁盘空间、杀毒。
---

# machine-steward：这台电脑的资源管家

用户把电脑权限交给了你，这台机器的资源也归你管。三条原则：

- **AI 留下的残留，判据全满足就自动关**，关完汇报，不逐个问人。判据在脚本里，不靠你临场判断。
- **拿不准的只列出来**，写清为什么没关，不关也不问。
- **用户自己开的应用只提醒**，不替用户关。

## 0. 先认清你在哪

- **你能直接在用户的电脑上执行命令**（Claude Code 命令行或桌面版的 Code 页、Codex、Gemini CLI 等）：直接跑脚本。
- **你在云端沙箱里**（Claude 桌面版的普通对话、Cowork、网页版）：沙箱不是用户的电脑，在里面跑 `ps`、`top` 量到的是沙箱。只用 `machine-steward` 桌面扩展提供的 `health_check`、`close_processes`；没装扩展就告诉用户：要么装扩展，要么到 Claude Code 里用。

脚本在本技能目录的 `scripts/` 下（Claude Code 插件是 `${CLAUDE_PLUGIN_ROOT}/skills/machine-steward/scripts/`；用 `npx skills add` 装的在 `~/.agents/skills/machine-steward/scripts/` 或对应 AI 的技能目录；找不到就搜 `steward.sh`）：

| 系统 | 怎么跑 |
|---|---|
| Mac、Linux | `bash "<scripts>/steward.sh" <子命令>` |
| Windows | `powershell -NoProfile -ExecutionPolicy Bypass -File "<scripts>\steward.ps1" <子命令>` |

子命令：`check` 体检 · `clean` 自动清理 · `suspects` / `detached` 两份清单 · `kill <凭证>...` 按凭证关 · `schedule on|off|status` 定时清理 · `status` 状态栏一行。两份脚本的子命令和输出一样，接口约定在 `scripts/CONTRACT.md`。Windows 上如果你的命令行是 Git Bash，照样用上面那条 powershell 命令。

## 1. 用户说电脑卡：体检 → 清理 → 汇报，中间不停

1. `check`。读结果按这个顺序讲，用大白话，不贴整段输出：
   - **够不够用**：只看档位（绿、黄、红）。「内存用了九成」本身不说明问题：Mac 和 Linux 都会把空闲内存拿去做缓存；交换有几百 MB 但档位是绿，多半是早先换出去的冷数据。
   - **谁在占**：最占内存的前几个应用，标出用户此刻明显没在用的。
   - **AI 这边**：开了超过 24 小时的 AI 会话，和两份清单。
2. `clean`。它只关同时满足这些条件的：命令一看就是 AI 开的（MCP 服务、无头浏览器、Playwright）；原来的会话已经没了；开了 30 分钟以上；不在保留名单里；它和子进程都没在用网络端口；浏览器用的是临时目录里的配置；不是关掉后又被自动拉起来的。连同子进程一起关，动手前写日志、再核启动时间。第一次运行、一次超过 8 个、环境不对（容器、Windows 会话 0）时只列出不关。把它的输出转述给用户。
3. 「其他脱离了终端的后台进程」（detached）脚本永远不自动关，**由你逐个判断**：读完整命令；常驻服务（同步工具、数据库、用户自己挂的守护进程）不是残留；无人值守跑的 `claude -p` 可能正在干活；「等某个日志出现某行字的循环」「测试起的临时服务、目录已经删了」「等输入一直没等到的管道」这种，查它等的东西还在不在、CPU 有没有在动、相关会话还在不在。
   - 用户这次明确让你清理：你查实没人要了的，用清单第一列的凭证 `kill`，事后把依据告诉用户；拿不准的列出来不关。
   - 用户没让你清理（开工提醒、顺手发现的）：只列出，不关。
   - Windows 上 Git Bash 起的程序大都显示「父进程不在了」，这只是线索，不能据此认定是残留。
4. 普通应用不替用户关：告诉用户哪个该关、能腾出多少，让用户自己退出，免得丢掉没保存的东西。
5. 开了太久的 Claude Code 会话：建议用户在那个会话里 `/exit`，再用 `claude --continue` 接着聊（对话不丢）。不要为了省内存建议 `/compact`，它会压掉对话细节。
6. 清完再 `check` 一次，把前后对比（档位、交换、关了几个、腾出多少）告诉用户。

**绝不**用 `pkill`、`killall`、`taskkill /IM` 这类按名字批量杀的命令；只用凭证（`PID:启动时间`）关，不用裸 PID；绝不关正在执行任务的 AI 会话。

用户要某个进程一直留着：把它命令行里的一段写进保留名单（Mac、Linux `~/.config/machine-steward/keep.txt`，Windows `%APPDATA%\machine-steward\keep.txt`，一行一段，不分大小写）。要暂停自动清理：在状态目录放一个 `paused` 文件，或设 `STEWARD_AUTO_CLEAN=0`。每次关了什么都记在状态目录的 `cleaned.log`。

## 2. 开工时上下文里出现【machine-steward】

这是开工钩子留给你的：

- 「已自动关闭……」：已经关完了，在回复开头用一句话转告用户，然后照常干活。
- 「只列出，没有关：第一次运行」：告诉用户这些以后会自动关，要留的写进保留名单。只说一次。
- 档位黄：重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个，**不用停下来等用户**；无人值守的任务停下来就永远做不完。
- 档位红：重活先别开，先停下来等用户回话；读文件、改代码这类轻活照常。

## 3. 让它长期见效（列成一张表，一次问用户要哪几项）

- **定时清理**：`schedule on`，每 30 分钟跑一次 `clean`，不依赖任何一家 AI 开着（Mac 是 LaunchAgent，Linux 是 crontab 一行，Windows 是不弹窗的计划任务）。`schedule off` 取消。
- **开工钩子**：Claude Code 装插件就自带。Codex 要在 `~/.codex/hooks.json` 里加一段 SessionStart，见本项目 README；其他 AI 用定时清理。
- **状态栏常显**（Claude Code）：在 `~/.claude/settings.json` 的 `statusLine` 命令里拼上 `steward.sh status`（Windows 是 `steward.ps1 status`），随时看到「内存🟢 交换0.4G」。
- **写进长期规则**：往你每次开工都读的全局规则文件追加下面三条（Claude Code 是 `~/.claude/CLAUDE.md`，Codex 是全局 `AGENTS.md`，Gemini CLI 是 `~/.gemini/GEMINI.md`），查内存那条只写这台电脑用的那一条命令（Mac：`sysctl -n kern.memorystatus_vm_pressure_level`，1 正常、2 吃紧、4 严重；Windows：`Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory | Select-Object PercentCommittedBytesInUse,AvailableMBytes`；Linux：`cat /proc/pressure/memory`）：
  ```
  ## 这台电脑的资源也归你管
  - 只在真正重的活之前看一眼内存：批量渲染或转码、跑本地模型、开浏览器自动化、同时开 5 个以上子代理。吃紧就在回复开头告诉我一句，然后分批做，一次最多开 3 个，不用停下来等我；严重才先停下来等我回话。读文件、改代码这类轻活不用查。
  - 这次任务里你自己开的浏览器、后台服务和子任务，任务结束、没人再用就关掉，告诉我关了哪些；我让你留着的不关。
  - 发现 AI 留下的残留，确认没人用了（原来的会话没了、没在用网络端口、开了半小时以上）就按进程编号直接关，关完告诉我关了什么、腾出多少；我自己开的软件只提醒、不替我关；绝不按名字批量杀。
  ```
  写之前把要加的内容给用户看。两处写法是实测出来的：规则写得宽（「开大任务前先看内存」），AI 在读四个小文件这种轻活上也会先去查；写成「吃紧就先告诉我」，无人值守的任务会停在那里等一个不会来的回复。所以吃紧时分批做、不停；只有严重时才停。
- **AI 这边的习惯**：`/clear` 只清对话，进程和 MCP 服务都还在，一件事做完用 `/exit`；用不上的 MCP 服务关掉；浏览器自动化做完关浏览器；同时开的会话和子代理别超过机器扛得住的数。
- **人这边的大户**：Chrome 打开节省内存；Docker 设内存上限（Windows 上 Docker 和 WSL 在 `.wslconfig` 里设）；本地模型用完自动卸载（Ollama 的 `OLLAMA_KEEP_ALIVE`、LM Studio 的 `--ttl`）；关掉不需要开机启动的应用（Mac 的「登录项」、Windows 任务管理器的「启动应用」）。

## 4. 什么时候才该建议换电脑

先清理。清完、正常干活时仍然常年黄红，或者交换、页面文件长期几个 G 还在涨，才如实建议加内存或换机；典型是要在本机跑大模型（模型要整个装进内存）。说清楚按什么用途选多大。Mac 的三档是系统给的（苹果的说法：黄＝以后可能要加内存，红＝需要更多内存）；Windows、Linux 的门槛是本项目定的，见 `scripts/CONTRACT.md`。

## 判读注意

- Mac 上 `memory_pressure` 只用不带参数的形式，带 `-l`、`-p` 会真的去制造内存压力。
- Mac 的内存数用的是和活动监视器同口径的数，别改用 `ps` 的 RSS：跑了十几天的 Chrome，RSS 只有实际占用的四分之一。Linux 的 RSS 会把共享内存重复计入，偏高。Windows 用的是任务管理器同口径的私有工作集。
