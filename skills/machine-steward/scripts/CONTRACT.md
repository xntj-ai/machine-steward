# steward 脚本的接口约定（steward.sh 与 steward.ps1 必须一致）

桌面扩展（server/）和 skill 都只认这份约定。两份脚本任何一处输出格式变了，先改这里。

## 子命令

| 子命令 | 作用 | 输出 |
|---|---|---|
| `check` | 完整体检，给人和 AI 读 | 中文分节文本 |
| `brief` | 开工提醒 | 一行中文，或什么都不输出 |
| `status` | 状态栏 | 一小段，如 `内存🟢 交换0.4G` |
| `suspects` | 疑似残留 | 每行 `TOKEN<TAB>内存MB<TAB>已运行<TAB>命令` |
| `detached` | 其他脱离终端的后台进程，交给 AI 判断 | 同上 |
| `json` | 机器读的完整体检（桌面扩展用） | 一个 JSON 对象，见下 |
| `kill TOKEN...` | 按凭证关进程 | 每个凭证一行结果 |
| `clean [--dry-run]` | 自动清理 AI 留下的残留（v0.3 起） | 见「clean 的规矩」 |
| `hook [--agent claude\|codex]` | 开工钩子：先 clean，再输出给 AI 和给用户的话 | 一个 JSON 对象，或什么都不输出 |
| `schedule on\|off\|status` | 系统定时任务，每 30 分钟跑一次 clean | 中文一两行 |

退出码：0 正常；2 用法错误。

## 凭证 TOKEN

`PID:启动时间键`。启动时间键只用字母和数字，同一个进程每次读到的都一样，进程编号被复用后一定不同。

- Mac、Linux：`ps -o lstart=` 去掉空白和冒号，如 `Tue Dec 16 04:33:17 2026` 写成 `TueDec160433172026`（ps 在英文 locale 下跑）。
- Windows：`Win32_Process.CreationDate` 格式化成 `yyyyMMddHHmmssfff`。

`kill` 只接受凭证，不接受裸 PID。对每个凭证：
1. 进程不在了，或启动时间键对不上（编号被复用了）：跳过，输出 `跳过 <TOKEN>：……`。
2. 它当下不在 `suspects` 或 `detached` 清单里：跳过。
3. 发正常结束信号；最多等 5 秒；还在的话，**再核一次启动时间键**，对得上才强制结束。Windows 没有正常结束信号，先 `taskkill /PID`（不带 /F，给窗口程序发关闭消息），等 5 秒，再核对、再用 `Stop-Process -Force`。
4. 输出 `已关闭 <PID>` 或 `已强制关闭 <PID>`。

只关凭证指向的那个进程，它的子进程不跟着关。Windows 上没有窗口的控制台程序收不到 `taskkill` 的关闭消息，会直接报错，这时不空等，直接核对启动时间再强制结束，所以通常显示「已强制关闭」。

## 清单的判据（两份脚本同一套意思）

都要满足：属于当前用户；启动超过 10 分钟；脱离了终端；不是系统进程；不是本脚本自己的上游进程；不是 `claude daemon`；它自己和它下面的进程都没有托管着有人在用的会话。

- 脱离终端：Mac、Linux 是父进程为 1（Linux 也算 `systemd --user`）且不挂终端；Windows 是父进程不在了，或父进程的启动时间比它晚（编号被复用）。
  - Windows 上 Git Bash 的程序 fork、exec 之后，Windows 层的父进程会断，只看 Windows 关系会把在用的 Git Bash 进程大批报成脱离（实测一台机 15 个）。所以用 Git 自带的 `ps.exe -e -l` 补上 Git Bash 记着的父进程和终端：它记着的父进程不是 1，就以它为准。没装 Git 时退回只看 Windows 关系，并在 `warnings` 里提示。
- 托管着有人在用的会话：Mac、Linux 是下面有挂终端的进程（比如 tmux 服务端托管的会话）。Windows 没有「挂终端」标记，以下任一条成立就算：tmux、screen、psmux、zellij 进程（服务端、客户端都算）；ConPTY 伪终端（`conhost` 或 `OpenConsole` 带 `--headless`）；Git Bash 记着它挂在某个终端上；有可见窗口；交互式的 claude、codex 会话（带 `-p`、`--print`、`exec` 的不算）。
- 系统进程：Mac 排除 `/System/` `/usr/libexec/` `/usr/sbin/` `/sbin/` `/Library/Apple/` 和所有 `.app/Contents/` 里的程序；Linux 排除 `/usr/lib/systemd/` `/lib/systemd/` `/usr/sbin/` `/sbin/` 和 cgroup 以 `.service` 结尾的进程（由 systemd 管着的服务）；Windows 排除 `C:\Windows\` 下的程序（但 `powershell.exe` `cmd.exe` `cscript.exe` `wscript.exe` 这几个脚本宿主不排除：AI 留下的卡死循环常常就是它们）、读不到程序路径的进程、不在当前会话（SessionId）里的进程。
- `suspects`：命令行像 AI 干活时开出来的东西：`--headless` `ms-playwright` `playwright` `puppeteer` `chrome-devtools-mcp` `mcp-server` `modelcontextprotocol` `/mcp-` `/mcp_`（Windows 还有 `\mcp-` `\mcp_`）`agent-browser`。**不含 `claude`、`codex`**：无人值守跑的 `claude -p` 本来就不挂终端。Windows 上 Git Bash 自带的程序（`\Git\usr\bin\` 下的）不进 `suspects`，只进 `detached`。
- `detached`：其余满足条件的进程。脚本不判断它是不是残留。

内存：Mac 用 `top` 的 MEM 列（和活动监视器同口径），Linux 用 RSS，Windows 用私有工作集（任务管理器同口径）；都按整棵进程树合计。

## 内存够不够（三档：green / yellow / red，读不到是 unknown）

- Mac：`kern.memorystatus_vm_pressure_level` 1 / 2 / 4。
- Linux：`/proc/pressure/memory` 的 full avg60 ≥ 10 为 red，some avg60 ≥ 10 为 yellow；没有这个文件时按 MemAvailable 占比估（< 5% red，< 10% yellow），并在说明里写「没有压力指标，按可用内存估」。
- Windows：可用内存 < 物理内存 5%，或已提交占上限 ≥ 97% 为 red；可用 < 10%，或已提交 ≥ 90% 为 yellow。

以上 Linux、Windows 的门槛是本项目定的，不是系统给的；Mac 的三档是系统给的。

测试用环境变量：`STEWARD_TEST_LEVEL=green|yellow|red` 强制档位；`STEWARD_STATE_DIR` 改状态目录；`STEWARD_MIN_AGE_MINUTES` 改「启动超过 10 分钟」的门槛（测试里设 0，让刚起的假残留进清单）；`STEWARD_AUTO_MIN_AGE_MINUTES` 改自动清理的 30 分钟门槛；`STEWARD_TEST_CANDIDATE_FILTER=<子串>` 让 clean 只考虑命令行含这个子串的候选，保证测试只关自己起的进程；`STEWARD_TEST_IGNORE_SESSION0=1`（只 Windows）绕过会话 0 的只报告。读不到档位（unknown）时，brief 按 green 处理。

## brief 的规矩

- green 且没有疑似残留：不输出。
- green、只有疑似残留：同一批残留（按凭证集合比，多了或少了都算新的一批）24 小时内只提一次（状态记在 `STEWARD_STATE_DIR`，默认 Mac/Linux `~/.cache/machine-steward`，Windows `%LOCALAPPDATA%\machine-steward`）。
- yellow、red：每次都提。
- 文案：`【machine-steward】内存<档位说明>，<交换或页面文件>，疑似残留进程 N 个。在回复开头用一句话把这个情况告诉用户，然后照常干活，不用停下来等用户；压力不是绿的时候，重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个。AI 留下的残留由 clean 自动关；用户自己开的软件不替用户关。`
- 不论哪个系统，输出都是 UTF-8、LF 换行、不带 BOM（经 Git Bash 管道读也不乱码，TSV 最后一列不粘 `\r`）。
- Windows 上 `status`、`brief` 写「页面文件」，不写「交换」；json 的 `swap_used_mb` 填页面文件已用量。
- Windows 上本脚本如果跑在会话 0（比如经 sshd 进来的 CC），桌面会话里的进程按「同一会话」这条永远进不了清单，`check` 开头和 json 的 `warnings` 要提示这一点。

## json 的字段

```json
{
  "os": "macos|linux|windows",
  "level": "green|yellow|red|unknown",
  "level_note": "中文一句话，说明怎么判的",
  "total_mb": 16384,
  "swap_used_mb": 439,
  "top_apps": [{"name": "Google Chrome", "mb": 1352}],
  "sessions": [{"pid": 87951, "name": "claude", "mb": 300, "age": "4-06:12:00", "note": ""}],
  "suspects": [{"token": "42868:TueDec030417002026", "pid": 42868, "mb": 2, "age": "13-02:00:00", "command": "…"}],
  "detached": [],
  "warnings": ["中文提示，比如『看起来在容器或云端沙箱里，量到的可能不是你的电脑』"]
}
```

在容器或云端沙箱里（Linux 上有 `/.dockerenv`、`/run/.containerenv`，或 `/proc/1/cgroup` 含 docker、kubepods、containerd）：照常输出，但 `warnings` 和 `check` 的开头都要提示这一点。

## clean 的规矩（自动清理，不问人）

原则：**确定的自动关，拿不准的只报告，不逐个问人。** 只碰 `suspects`，`detached` 永远不自动关。

按顺序：

1. **暂停**：环境变量 `STEWARD_AUTO_CLEAN=0`，或状态目录里有 `paused` 文件 ⇒ 输出 `自动清理已暂停……` 后退出。
2. **锁**：状态目录里建 `clean.lock` 目录；建不成且它不到 2 分钟 ⇒ 别的 clean 正在跑，什么都不输出、退出；超过 2 分钟当作残锁删掉重建。退出时删锁。
3. **保留名单**：Mac、Linux 是 `${XDG_CONFIG_HOME:-~/.config}/machine-steward/keep.txt`，Windows 是 `%APPDATA%\machine-steward\keep.txt`；`STEWARD_KEEP_FILE` 可改。每个非空、不以 `#` 开头的行是一个子串，**不分大小写**，拿去匹配整棵进程树里每个进程的**完整命令行**（不是清单里截断的那段）。读的时候去掉 BOM 和行尾的 `\r`。文件存在但读不了，或者里面有 NUL 字节（UTF-16 编码）⇒ 输出 `保留名单读不了（原因），这轮不自动清理` 后退出（宁可不清，也不在名单失效时清）。
4. **只报告不清理的情况**：`warnings` 不为空（在容器里；Windows 上没有 Git 的 ps.exe；Windows 上跑在会话 0）；第一次运行（状态目录里还没有 `clean-armed`；这次跑完建上它）；加了 `--dry-run`；可关的超过 8 个（判据多半出错了）。
5. **候选**：`suspects` 清单，但「启动超过」的门槛是 30 分钟（`STEWARD_AUTO_MIN_AGE_MINUTES` 可改，测试用）。
6. **逐个排除**（命中第一条就跳过，记下原因）：
   - `保留名单`；
   - `不自动关的类型`：命令行含 `agent-browser`（它本来就设计成跨多次调用常驻）；
   - `由系统服务管理器拉起`：Mac 上 PID 出现在 `launchctl list` 里；
   - `在用网络端口`：树里任一进程有 TCP 的 LISTEN 或 ESTABLISHED 连接（Mac 用 `lsof`，Linux 用 `ss`，Windows 用 `Get-NetTCPConnection`）；查不了 ⇒ `查不了网络端口`，同样跳过；
   - `浏览器用的是长期配置`：树里任一进程带 `--user-data-dir`，值不在临时目录下（Mac `/var/folders/` `/private/var/folders/` `/tmp/` `/private/tmp/` 和 `$TMPDIR`；Linux `/tmp/` 和 `$TMPDIR`；Windows `%TEMP%`）。强制结束会丢登录状态；
   - `关掉后又被拉起来`：同一个签名（完整命令行把数字换成 `#` 后的前 160 个字符）上次被 clean 关掉后 120 秒内又启动了——有东西在把它拉起来，关了也白关。
7. **关**：先把每一项写进 `cleaned.log`（`时间<TAB>准备关<TAB>凭证<TAB>内存MB<TAB>工作目录<TAB>完整命令`），再动手。整棵树（根和所有后代）一起关：所有进程一次发正常结束（Windows 用 `taskkill /PID`，不带 /F），统一最多等 3 秒；还活着的逐个**再核启动时间键**，对得上才强制结束。每个结果再写一行 `已关闭 / 已强制关闭 / 没关掉`。关掉的签名和时间记进 `closed.tsv`。日志超过 512KB 轮转成 `cleaned.log.1`。
8. **输出**（给人读，中文；没有可关的、也没有新的跳过原因时什么都不输出）：
   - 关了：`已自动关闭 N 个 AI 留下的残留（共 M 个进程），腾出约 X MB：<每项的短名>。`；X 是**确认已经退出**的进程原来占的内存之和。
   - 跳过：`没动的 K 个：<原因>×<数>……。` 跳过的那一批（凭证集合）和上次一样、且不到 24 小时，不再重复这一句。
   - 只报告：`（只列出，没有关：<原因>）以后会自动关：<短名>……`。
   - 最后一句：`明细：<cleaned.log 的绝对路径>`。

`kill TOKEN` 也改成整棵树一起关，同样核启动时间。

## hook 的规矩

- **无人值守**：`CLAUDE_CODE_SESSION_ATTENDED=0`，或 `CLAUDE_CODE_ENTRYPOINT` 以 `sdk` 开头（12-16 实测：交互会话是 `1` 和 `cli`，`claude -p` 是 `0` 和 `sdk-cli`）；`--agent codex` 时另看父进程链（最多 8 层）里有没有 `codex exec`（12-16 实测：Codex 给钩子的环境变量和输入里都没有无人值守的标记）。无人值守时默认不跑 clean（`STEWARD_CLEAN_UNATTENDED=1` 才跑），也不让 AI「告诉用户」。
- 有人在场：先跑 clean。
- 输出一个 JSON：
  - `systemMessage`（直接显示给用户，不进模型上下文；`claude -p` 的输出里不会出现，12-16 实测）：clean 的输出；档位不是绿时再加一句档位。
  - `hookSpecificOutput.additionalContext`（给 AI）：档位不是绿时写档位和「重活分批做，一次最多开 3 个，不用停下来等用户；红档才先停下来等用户回话」；第一次运行列出了以后会自动关的进程时，写「在回复开头用一句话告诉用户这些以后会自动关，要留的写进保留名单 <路径>」。
  - 两项都空 ⇒ 什么都不输出。
- `--agent codex` 时只输出 `hookSpecificOutput.additionalContext`，给用户的话并进去，请 AI 在回复开头转告（12-16 实测：Codex 读 additionalContext，`systemMessage` 在 `codex exec` 里哪里都不显示）。

## schedule 的规矩（不依赖任何一家 AI 的自动清理）

- `schedule on`：先把 `scripts/` 复制到状态目录下的 `bin/`（插件升级会换目录，定时任务指向固定的副本），再登记每 30 分钟跑一次 `clean`：Mac 是 LaunchAgent `~/Library/LaunchAgents/ai.xntj.machine-steward.plist`（`StartInterval` 1800）；Linux 是 crontab 里一行，行尾带 `# machine-steward`；Windows 是计划任务 `machine-steward`，用 `conhost.exe --headless` 起 PowerShell，不弹窗口。重复执行不会登记出第二份。
- `schedule off`：删掉登记，副本留着。
- `schedule status`：说清楚有没有登记、上次 clean 是什么时候、关了什么。
- 定时跑的 clean 一样遵守暂停、保留名单和上面全部排除。

