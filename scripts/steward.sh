#!/bin/bash
# machine-steward：让 AI 当这台电脑的资源管家（macOS、Linux）。Windows 用同目录的 steward.ps1。
# 接口约定见同目录 CONTRACT.md。兼容 macOS 自带的 bash 3.2、BSD awk 和 Debian 的 mawk。
# 脚本只负责量准、列全；是不是残留，由 AI 读命令判断、用户点头。
set -u

OS_NAME=$(uname -s)
case "$OS_NAME" in
  Darwin) OS_KIND=macos ;;
  Linux) OS_KIND=linux ;;
  *) echo "machine-steward：这个脚本只支持 macOS 和 Linux；Windows 请用 steward.ps1" >&2; exit 2 ;;
esac

# 命令行像是 AI 干活时开出来、会话结束后容易留下的东西。不含 claude、codex：无人值守跑的 claude -p 本来就不挂终端。
# 这两个模式经 awk -v 传入，反斜杠会被吃掉，所以用 [.] [(] 这种写法
SUSPECT_PATTERN='--headless|ms-playwright|playwright|puppeteer|chrome-devtools-mcp|mcp-server|modelcontextprotocol|/mcp[-_]|agent-browser'
if [ "$OS_KIND" = macos ]; then
  SYSTEM_PATTERN='^/System/|^/usr/libexec/|^/usr/sbin/|^/sbin/|^/Library/Apple/|[.]app/Contents/|ssh-agent|^cloudphotod|^[(]|^[-]'
else
  SYSTEM_PATTERN='^/usr/lib/systemd/|^/lib/systemd/|^/usr/sbin/|^/sbin/|^[(]sd-pam[)]|^[-]|^[[]'
fi
STALE_SESSION_HOURS=24
MIN_AGE_MINUTES="${STEWARD_MIN_AGE_MINUTES:-10}"   # 刚启动的进程不算残留；环境变量只给 tests/probes.sh 用
NOTICE_COOLDOWN_HOURS=24
STATE_DIR="${STEWARD_STATE_DIR:-$HOME/.cache/machine-steward}"
MY_UID=$(id -u)
TAB=$(printf '\t')

if [ "$OS_KIND" = macos ]; then PS_LOCALE=en_US.UTF-8; else PS_LOCALE=C.UTF-8; fi

# ---------- 内存够不够 ----------

# 输出：档位<TAB>说明
memory_level() {
  case "${STEWARD_TEST_LEVEL:-}" in
    green|yellow|red) printf '%s\t测试用的固定档位\n' "$STEWARD_TEST_LEVEL"; return ;;
  esac
  if [ "$OS_KIND" = macos ]; then
    case "$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)" in
      1) printf 'green\t系统的内存压力为绿\n' ;;
      2) printf 'yellow\t系统的内存压力为黄\n' ;;
      4) printf 'red\t系统的内存压力为红（苹果的说法是该加内存了；先清一遍再看）\n' ;;
      *) printf 'unknown\t读不到系统的内存压力\n' ;;
    esac
    return
  fi
  if [ -r /proc/pressure/memory ]; then
    awk '
      { for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "avg60") v[$1] = kv[2] + 0 } }
      END {
        if (v["full"] >= 10) printf "red\t过去一分钟有 %.0f%% 的时间所有进程都在等内存\n", v["full"]
        else if (v["some"] >= 10) printf "yellow\t过去一分钟有 %.0f%% 的时间有进程在等内存\n", v["some"]
        else printf "green\t几乎没有进程在等内存（some %.1f%%，full %.1f%%）\n", v["some"], v["full"]
      }' /proc/pressure/memory
    return
  fi
  awk '
    /^MemTotal:/ { total = $2 } /^MemAvailable:/ { avail = $2 }
    END {
      if (total == 0) { printf "unknown\t读不到内存信息\n"; exit }
      p = 100 * avail / total
      level = (p < 5) ? "red" : (p < 10) ? "yellow" : "green"
      printf "%s\t没有压力指标，按可用内存估：可用 %.0f%%\n", level, p
    }' /proc/meminfo
}

level_label() {
  case "$1" in
    green) echo "绿（够用）" ;;
    yellow) echo "黄（吃紧）" ;;
    red) echo "红（严重）" ;;
    *) echo "未知" ;;
  esac
}

swap_used_mb() {
  if [ "$OS_KIND" = macos ]; then
    sysctl -n vm.swapusage | awk '{ for (i = 1; i <= NF; i++) if ($i == "used") { v = $(i + 2); sub(/M$/, "", v); printf "%d", v } }'
  else
    awk '/^SwapTotal:/ { t = $2 } /^SwapFree:/ { f = $2 } END { printf "%d", (t - f) / 1024 }' /proc/meminfo
  fi
}

total_mb() {
  if [ "$OS_KIND" = macos ]; then sysctl -n hw.memsize | awk '{ printf "%d", $1 / 1048576 }'
  else awk '/^MemTotal:/ { printf "%d", $2 / 1024 }' /proc/meminfo; fi
}

container_warning() {
  [ "$OS_KIND" = linux ] || return 0
  if [ -e /.dockerenv ] || [ -e /run/.containerenv ] || grep -qE 'docker|kubepods|containerd' /proc/1/cgroup 2>/dev/null; then
    echo "看起来在容器或云端沙箱里，量到的可能不是你自己的电脑"
  fi
}

# ---------- 进程表 ----------

# 每行：pid ppid 有无终端(0/1) 内存KB etime uid 启动时间键 args...
# Mac 的内存用 top 的 MEM 列（和活动监视器同口径，含被压缩的部分）；ps 的 RSS 会把跑了很久的程序低估好几倍
proc_table() {
  {
    if [ "$OS_KIND" = macos ] && [ -z "${STEWARD_FAST:-}" ]; then
      top -l 1 -stats pid,mem 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { print "M", $1, $2 }'
    fi
    LC_ALL=$PS_LOCALE ps -A -o pid=,ppid=,tty=,rss=,etime=,uid=,lstart=,args= 2>/dev/null | sed 's/^/P /'
  } | awk '
    function to_kb(v,   n, u) { gsub(/[+-]/, "", v); n = v + 0; u = substr(v, length(v)); if (u == "G") return n * 1048576; if (u == "M") return n * 1024; if (u == "K") return n; return n / 1024 }
    $1 == "M" { mem[$2] = to_kb($3); next }
    {
      pid = $2; kb = ($2 in mem) ? int(mem[$2]) : $5
      has_tty = ($4 == "?" || $4 == "??") ? 0 : 1
      key = $8 $9 $10 $11 $12; gsub(/:/, "", key)
      args = ""; for (i = 13; i <= NF; i++) args = args " " $i
      print pid, $3, has_tty, kb, $6, $7, key, substr(args, 2)
    }'
}

# 本脚本自己的上游进程，不进任何清单
ancestor_pids() {
  pid=$$
  out=" "
  while [ -n "$pid" ] && [ "$pid" != 0 ] && [ "$pid" != 1 ]; do
    out="$out$pid "
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
  echo "$out"
}

AWK_LIB='
  function minutes(t,   d, n, p) { d = 0; if (index(t, "-")) { split(t, p, "-"); d = p[1]; t = p[2] } n = split(t, p, ":"); if (n == 3) return (d * 24 + p[1]) * 60 + p[2]; return d * 1440 + p[1] }
  function tree_kb(pid,   k, total) { total = kb[pid]; for (k in parent) if (parent[k] == pid && k != pid) total += tree_kb(k); return total }
  # 下面挂着有终端的进程，说明它托管着正在用的会话（比如 tmux），绝不能当残留
  function hosts_live_session(pid,   k) { for (k in parent) if (parent[k] == pid && k != pid) { if (tty[k] || hosts_live_session(k)) return 1 } return 0 }
  function args_of(   i, a) { a = ""; for (i = 8; i <= NF; i++) a = a " " $i; return substr(a, 2) }
  # Claude Code 的后台会话管理进程（claude daemon）本来就不挂终端，关掉它会停掉用户放在后台的任务
  function is_claude_daemon(a) { return a ~ /claude(\.exe)?( [^ ]+)* daemon( |$)/ }
'

# Linux：由 systemd 管着的服务（cgroup 以 .service 结尾）不算残留
drop_managed_services() {
  if [ "$OS_KIND" != linux ]; then cat; return; fi
  while IFS= read -r line; do
    pid=${line%%:*}
    tail -n 1 "/proc/$pid/cgroup" 2>/dev/null | grep -q '[.]service$' && continue
    printf '%s\n' "$line"
  done
}

# 输出：TOKEN<TAB>内存MB<TAB>已运行<TAB>命令。mode=suspects 只要命令行像 AI 开出来的；mode=detached 要其余的
list_by_mode() {
  reapers=" 1 "
  if [ "$OS_KIND" = linux ]; then
    reapers="$reapers$(ps -o pid=,args= -u "$MY_UID" 2>/dev/null | awk '$2 ~ /systemd$/ && $3 == "--user" { printf "%s ", $1 }')"
  fi
  proc_table | awk -v mode="$1" -v pat="$SUSPECT_PATTERN" -v sys="$SYSTEM_PATTERN" -v minage="$MIN_AGE_MINUTES" \
      -v me="$MY_UID" -v reapers="$reapers" -v ancestors="$(ancestor_pids)" "$AWK_LIB"'
    {
      parent[$1] = $2; kb[$1] = $4; tty[$1] = $3
      a = args_of()
      if (!index(reapers, " " $2 " ") || $3 || $6 != me || minutes($5) < minage) next
      if (index(ancestors, " " $1 " ") || is_claude_daemon(a) || a ~ sys) next
      is_suspect = (a ~ pat)
      if ((mode == "suspects") == is_suspect) { cand[$1] = substr(a, 1, 200); age[$1] = $5; key[$1] = $7 }
    }
    END { for (c in cand) if (!hosts_live_session(c)) printf "%s:%s\t%d\t%s\t%s\n", c, key[c], tree_kb(c) / 1024, age[c], cand[c] }' | drop_managed_services
}

list_suspects() { list_by_mode suspects; }
list_detached() { list_by_mode detached; }

# 输出：名字<TAB>PID<TAB>内存MB<TAB>已运行<TAB>备注
list_sessions() {
  proc_table | awk -v stale="$STALE_SESSION_HOURS" -v me="$MY_UID" "$AWK_LIB"'
    { parent[$1] = $2; kb[$1] = $4; if ($6 == me) line[$1] = $0 }
    END {
      for (pid in line) {
        $0 = line[pid]; a = args_of()
        if (a !~ /(^|\/)claude(\.exe)?( |$)|claude-code\/cli|(^|\/)codex( |$)/ || is_claude_daemon(a)) continue
        h = int(minutes($5) / 60); note = ""
        if ($2 == 1 && !$3) note = "不挂终端，可能是无人值守的任务，也可能原会话已结束"
        else if (h >= stale) note = "开了 " h " 小时，长会话会越占越多"
        name = (a ~ /codex/) ? "codex" : "claude"
        printf "%s\t%s\t%d\t%s\t%s\n", name, $1, tree_kb($1) / 1024, $5, note
      }
    }' | sort
}

# 输出：内存MB<TAB>名字，取前 10。Mac 把同一个 .app 下的辅助进程合并
top_apps() {
  proc_table | awk "$AWK_LIB"'
    {
      a = args_of()
      if (match(a, /\/[^\/]+\.app\//)) name = substr(a, RSTART + 1, RLENGTH - 6)
      else { split(a, w, " "); n = split(w[1], q, "/"); name = q[n] }
      sum[name] += $4
    }
    END { for (k in sum) printf "%d\t%s\n", sum[k] / 1024, k }' | sort -rn | head -10
}

# ---------- 子命令 ----------

print_list() {
  if [ -z "$1" ]; then echo "  （没有）"; return; fi
  echo "  凭证	内存MB（含子进程）	已运行	命令"
  printf '%s\n' "$1" | sed 's/^/  /'
}

cmd_check() {
  level_line=$(memory_level); level=${level_line%%"$TAB"*}; note=${level_line#*"$TAB"}
  warning=$(container_warning)
  [ -n "$warning" ] && echo "⚠ $warning" && echo
  echo "== 内存（${OS_KIND}，共 $(( $(total_mb) / 1024 )) GB）"
  echo "  够不够用：$(level_label "$level")　$note"
  echo "  交换（挪到硬盘上的）：$(swap_used_mb) MB"
  echo "  判读：内存「用满」不等于不够用，要看上面的档位；交换有几百 MB 但档位是绿，多半是早先换出去的冷数据。"
  echo
  if [ "$OS_KIND" = macos ]; then basis="和活动监视器同口径"; else basis="RSS，共享内存会重复计入，偏高"; fi
  echo "== 最占内存的 10 个应用（${basis}）"
  top_apps | awk -F '\t' '{ printf "  %6d MB  %s\n", $1, $2 }'
  echo
  echo "== 正在跑的 AI 会话"
  sessions=$(list_sessions)
  if [ -n "$sessions" ]; then printf '%s\n' "$sessions" | awk -F '\t' '{ printf "  %s\tPID %s\t%sMB（含子进程）\t已运行 %s\t%s\n", $1, $2, $3, $4, $5 }'; else echo "  （没有）"; fi
  echo
  echo "== 疑似残留（原会话已结束、不挂终端、命令行像是 AI 开出来的）"
  print_list "$(list_suspects)"
  echo
  echo "== 其他脱离了终端的后台进程（不一定是残留，常驻服务也长这样；逐个读命令、查来历再判断）"
  print_list "$(list_detached)"
  echo
  echo "核对并经用户同意后：steward.sh kill <凭证>（只会关仍在以上两份清单里、且启动时间对得上的进程）"
}

cmd_brief() {
  level_line=$(memory_level); level=${level_line%%"$TAB"*}
  suspect_tokens=$(STEWARD_FAST=1 list_suspects | cut -f1 | sort | tr '\n' ' ')
  count=$(echo "$suspect_tokens" | wc -w | tr -d ' ')
  if [ "$level" = green ] && [ "$count" -eq 0 ]; then exit 0; fi
  # 压力正常、只是有残留：同一批残留提醒过就先不再提，免得用户决定留着的东西每次开工都被念一遍
  if [ "$level" = green ]; then
    stamp="$STATE_DIR/last-suspects"
    if [ -f "$stamp" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$suspect_tokens" ] && [ -n "$(find "$stamp" -mmin -$((NOTICE_COOLDOWN_HOURS * 60)) 2>/dev/null)" ]; then exit 0; fi
    mkdir -p "$STATE_DIR" 2>/dev/null && echo "$suspect_tokens" > "$stamp"
  fi
  echo "【machine-steward】内存$(level_label "$level")，交换 $(swap_used_mb)MB，疑似残留进程 ${count} 个。在回复开头用一句话把这个情况告诉用户，然后照常干活，不用停下来等用户；压力不是绿的时候，重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个。用户要处理再跑体检，清理要经用户同意。"
}

cmd_status() {
  level_line=$(memory_level); level=${level_line%%"$TAB"*}
  case "$level" in green) dot="🟢" ;; yellow) dot="🟡" ;; red) dot="🔴" ;; *) dot="⚪" ;; esac
  awk -v d="$dot" -v s="$(swap_used_mb)" 'BEGIN { printf "内存%s 交换%.1fG\n", d, s / 1024 }'
}

# JSON 字符串转义（命令行里可能有引号、反斜杠、控制字符）
JSON_LIB='
  function jesc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, " ", s); gsub(/[[:cntrl:]]/, " ", s); return "\"" s "\"" }
'

json_entries() {
  awk -F '\t' "$JSON_LIB"'
    { split($1, t, ":"); printf "%s{\"token\":%s,\"pid\":%d,\"mb\":%d,\"age\":%s,\"command\":%s}", (NR > 1 ? "," : ""), jesc($1), t[1], $2, jesc($3), jesc($4) }'
}

json_string() { printf '%s' "$1" | awk "$JSON_LIB"'{ printf "%s", jesc($0) }'; }

# 注意：macOS 自带的 bash 3.2 解析双引号里的 $(...) 有 bug，里面 awk 程序的 {a,b} 会被当成花括号展开。
# 所以每段先赋给变量（赋值不在双引号里），最后再拼。
cmd_json() {
  level_line=$(memory_level); level=${level_line%%"$TAB"*}; note=${level_line#*"$TAB"}
  warning=$(container_warning)
  note_json=$(json_string "$note")
  apps_json=$(top_apps | awk -F '\t' "$JSON_LIB"'{ printf "%s{\"name\":%s,\"mb\":%d}", (NR > 1 ? "," : ""), jesc($2), $1 }')
  sessions_json=$(list_sessions | awk -F '\t' "$JSON_LIB"'{ printf "%s{\"pid\":%d,\"name\":%s,\"mb\":%d,\"age\":%s,\"note\":%s}", (NR > 1 ? "," : ""), $2, jesc($1), $3, jesc($4), jesc($5) }')
  suspects_json=$(list_suspects | json_entries)
  detached_json=$(list_detached | json_entries)
  warnings_json=""
  [ -n "$warning" ] && warnings_json=$(json_string "$warning")
  printf '{"os":"%s","level":"%s","level_note":%s,"total_mb":%d,"swap_used_mb":%d,' "$OS_KIND" "$level" "$note_json" "$(total_mb)" "$(swap_used_mb)"
  printf '"top_apps":[%s],"sessions":[%s],"suspects":[%s],"detached":[%s],"warnings":[%s]}\n' \
    "$apps_json" "$sessions_json" "$suspects_json" "$detached_json" "$warnings_json"
}

start_key_of() {
  LC_ALL=$PS_LOCALE ps -o lstart= -p "$1" 2>/dev/null | tr -d ' :'
}

cmd_kill() {
  [ $# -eq 0 ] && { echo "用法：steward.sh kill <凭证>...（凭证在 suspects / detached 清单的第一列，形如 PID:启动时间）" >&2; exit 2; }
  current=$( { list_suspects; list_detached; } | cut -f1)
  for token in "$@"; do
    pid=${token%%:*}; key=${token#*:}
    if [ "$pid" = "$token" ] || [ -z "$key" ]; then echo "跳过 ${token}：只接受清单里的凭证（PID:启动时间），不接受裸 PID"; continue; fi
    if [ "$(start_key_of "$pid")" != "$key" ]; then echo "跳过 ${token}：这个进程已经退出，或者编号已经被别的进程占用"; continue; fi
    if ! printf '%s\n' "$current" | grep -qxF "$token"; then echo "跳过 ${token}：它现在不在清单里（可能是挂着终端的会话、托管会话的进程、系统进程或刚启动的进程）"; continue; fi
    kill -TERM "$pid" 2>/dev/null
    for _ in 1 2 3 4 5; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    if ! kill -0 "$pid" 2>/dev/null; then echo "已关闭 $pid"; continue; fi
    # 强制之前再核一次：等的这几秒里它可能退出了，编号又被新进程占了
    if [ "$(start_key_of "$pid")" != "$key" ]; then echo "已关闭 ${pid}（编号已被别的进程占用，没有强制）"; continue; fi
    kill -KILL "$pid" 2>/dev/null && echo "已强制关闭 $pid"
  done
}

case "${1:-check}" in
  check) cmd_check ;;
  brief) cmd_brief ;;
  status) cmd_status ;;
  suspects) list_suspects ;;
  detached) list_detached ;;
  json) cmd_json ;;
  kill) shift; cmd_kill "$@" ;;
  *) echo "用法：steward.sh check|brief|status|suspects|detached|json|kill <凭证>..." >&2; exit 2 ;;
esac
