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

测试用环境变量：`STEWARD_TEST_LEVEL=green|yellow|red` 强制档位；`STEWARD_STATE_DIR` 改状态目录；`STEWARD_MIN_AGE_MINUTES` 改「启动超过 10 分钟」的门槛（测试里设 0，让刚起的假残留进清单）。读不到档位（unknown）时，brief 按 green 处理。

## brief 的规矩

- green 且没有疑似残留：不输出。
- green、只有疑似残留：同一批残留（按凭证集合比，多了或少了都算新的一批）24 小时内只提一次（状态记在 `STEWARD_STATE_DIR`，默认 Mac/Linux `~/.cache/machine-steward`，Windows `%LOCALAPPDATA%\machine-steward`）。
- yellow、red：每次都提。
- 文案：`【machine-steward】内存<档位说明>，<交换或页面文件>，疑似残留进程 N 个。在回复开头用一句话把这个情况告诉用户，然后照常干活，不用停下来等用户；压力不是绿的时候，重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个。用户要处理再跑体检，清理要经用户同意。`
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
