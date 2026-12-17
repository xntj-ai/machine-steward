#!/bin/bash
# machine-steward：让 AI 当这台电脑的资源管家（macOS、Linux）。Windows 用同目录的 steward.ps1。
# 接口约定见同目录 CONTRACT.md。兼容 macOS 自带的 bash 3.2、BSD awk 和 Debian 的 mawk。
# 脚本负责量准、列全，并自动关掉确定是 AI 留下的残留（clean）；拿不准的只报告，由 AI 读命令判断。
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
# 系统排除里的例外：Playwright 下载的浏览器装在 .app/Contents/ 里，但它是 AI 开出来的
SYSTEM_EXCEPT='ms-playwright|for Testing[.]app'
STALE_SESSION_HOURS=24
MIN_AGE_MINUTES="${STEWARD_MIN_AGE_MINUTES:-10}"   # 刚启动的进程不算残留；环境变量只给 tests/probes.sh 用
NOTICE_COOLDOWN_HOURS=24
STATE_DIR="${STEWARD_STATE_DIR:-$HOME/.cache/machine-steward}"
AUTO_MIN_AGE_MINUTES="${STEWARD_AUTO_MIN_AGE_MINUTES:-30}"   # 自动清理比列清单更保守
AUTO_MAX_PER_ROUND=8
NEVER_AUTO_PATTERN='agent-browser'
KEEP_FILE="${STEWARD_KEEP_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/machine-steward/keep.txt}"
CLEAN_LOG="$STATE_DIR/cleaned.log"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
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
  proc_table | awk -v mode="$1" -v pat="$SUSPECT_PATTERN" -v sys="$SYSTEM_PATTERN" -v sysx="$SYSTEM_EXCEPT" -v minage="$MIN_AGE_MINUTES" \
      -v me="$MY_UID" -v reapers="$reapers" -v ancestors="$(ancestor_pids)" "$AWK_LIB"'
    {
      parent[$1] = $2; kb[$1] = $4; tty[$1] = $3
      a = args_of()
      if (!index(reapers, " " $2 " ") || $3 || $6 != me || minutes($5) < minage) next
      if (index(ancestors, " " $1 " ") || is_claude_daemon(a) || (a ~ sys && a !~ sysx)) next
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
  echo "【machine-steward】内存$(level_label "$level")，交换 $(swap_used_mb)MB，疑似残留进程 ${count} 个。在回复开头用一句话把这个情况告诉用户，然后照常干活，不用停下来等用户；压力不是绿的时候，重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个。AI 留下的残留由 clean 自动关；用户自己开的软件不替用户关。"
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
  pt=$(STEWARD_FAST=1 proc_table)
  for token in "$@"; do
    pid=${token%%:*}; key=${token#*:}
    if [ "$pid" = "$token" ] || [ -z "$key" ]; then echo "跳过 ${token}：只接受清单里的凭证（PID:启动时间），不接受裸 PID"; continue; fi
    if [ "$(start_key_of "$pid")" != "$key" ]; then echo "跳过 ${token}：这个进程已经退出，或者编号已经被别的进程占用"; continue; fi
    if ! printf '%s\n' "$current" | grep -qxF "$token"; then echo "跳过 ${token}：它现在不在清单里（可能是挂着终端的会话、托管会话的进程、系统进程或刚启动的进程）"; continue; fi
    tree=$(tree_of "$pt" "$pid")
    count=$(printf '%s\n' "$tree" | grep -c .)
    clean_log "手动关$TAB$token$TAB$(full_args_of "$pid")"
    result=$(printf '%s\n' "$tree" | close_processes)
    forced=$(printf '%s' "$result" | cut -f2); failed=$(printf '%s' "$result" | cut -f3)
    children=""; [ "$count" -gt 1 ] && children="（连同 $((count - 1)) 个子进程）"
    if [ "$failed" -gt 0 ]; then echo "没关掉 ${pid}${children}：有 ${failed} 个进程还在"
    elif [ "$forced" -gt 0 ]; then echo "已强制关闭 ${pid}${children}"
    else echo "已关闭 ${pid}${children}"; fi
  done
}


# ---------- 自动清理 ----------

# 保留名单：一行一个子串，不分大小写。名单读不了就返回 1（宁可不清）
read_keep() {
  [ -e "$KEEP_FILE" ] || return 0
  if [ ! -r "$KEEP_FILE" ]; then echo "没有读权限"; return 1; fi
  if ! LC_ALL=C tr -d '\000' < "$KEEP_FILE" | cmp -s - "$KEEP_FILE"; then echo "像是 UTF-16 编码，请另存为 UTF-8"; return 1; fi
  bom=$(printf '\357\273\277')
  LC_ALL=C tr -d '\r' < "$KEEP_FILE" | LC_ALL=C sed "1s/^$bom//" |
    awk 'NF && $0 !~ /^[ \t]*#/ { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); print tolower($0) }'
}

# 整棵树（先子后父）：pid<TAB>启动时间键<TAB>内存KB。第一个参数是进程表，第二个是根
tree_of() {
  printf '%s\n' "$1" | awk -v root="$2" '
    { parent[$1] = $2; key[$1] = $7; kb[$1] = $4 }
    function walk(p,   k) { for (k in parent) if (parent[k] == p && k != p) walk(k); printf "%s\t%s\t%d\n", p, key[p], kb[p] }
    END { if (root in parent) walk(root) }'
}

full_args_of() { ps -o args= -p "$1" 2>/dev/null; }

cwd_of() {
  if [ "$OS_KIND" = linux ]; then readlink "/proc/$1/cwd" 2>/dev/null; return; fi
  lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1
}

# 树里有没有进程在用 TCP（监听或已连接）：0 有，1 没有，2 查不了
tree_uses_network() {
  if [ "$OS_KIND" = linux ] && command -v ss >/dev/null 2>&1; then
    ss -tanp 2>/dev/null | awk -v pids=",$1," '
      $1 == "LISTEN" || $1 == "ESTAB" { s = $0; while (match(s, /pid=[0-9]+/)) { if (index(pids, "," substr(s, RSTART + 4, RLENGTH - 4) ",")) found = 1; s = substr(s, RSTART + RLENGTH) } }
      END { exit found ? 0 : 1 }'
    return $?
  fi
  command -v lsof >/dev/null 2>&1 || return 2
  [ -n "$(lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN,ESTABLISHED -t 2>/dev/null)" ]
}

# 读整棵树的完整命令行，判断有没有浏览器用着临时目录以外的配置（强制结束会丢登录）
uses_persistent_profile() {
  awk -v tmp="${TMPDIR:-/tmp}" '
    { s = $0
      while ((i = index(s, "--user-data-dir")) > 0) {
        s = substr(s, i + 15); v = s; sub(/^[= ]+/, "", v)
        if (substr(v, 1, 1) == "\"") { v = substr(v, 2); sub(/".*/, "", v) } else sub(/ .*/, "", v)
        if (v != "" && v !~ /^(\/tmp\/|\/private\/tmp\/|\/var\/folders\/|\/private\/var\/folders\/)/ && index(v, tmp) != 1) found = 1
      } }
    END { exit found ? 0 : 1 }'
}

signature_of() { printf '%s' "$1" | sed 's/[0-9][0-9]*/#/g' | cut -c1-160; }

short_name_of() {
  printf '%s\n' "$1" | awk '{ out = ""; n = 0; for (i = 1; i <= NF && n < 3; i++) { w = $i; if (w ~ /^-/) continue; sub(/.*\//, "", w); if (w == "") continue; out = out (n ? " " : "") w; n++ } print substr(out, 1, 50) }'
}

seconds_of_etime() {
  printf '%s\n' "$1" | awk '{ t = $1; d = 0; if (index(t, "-")) { split(t, p, "-"); d = p[1]; t = p[2] } n = split(t, p, ":"); if (n == 3) s = p[1] * 3600 + p[2] * 60 + p[3]; else s = p[1] * 60 + p[2]; print d * 86400 + s }'
}

clean_log() {
  mkdir -p "$STATE_DIR" 2>/dev/null || return
  if [ -f "$CLEAN_LOG" ] && [ "$(wc -c < "$CLEAN_LOG" | tr -d ' ')" -gt 524288 ]; then mv -f "$CLEAN_LOG" "$CLEAN_LOG.1"; fi
  printf '%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$CLEAN_LOG"
}

# 关一批进程（stdin：pid<TAB>启动时间键<TAB>内存KB），先一起发正常结束，最多等 3 秒，再逐个核对后强制。
# 输出：确认退出的内存KB合计<TAB>强制结束数<TAB>没关掉数
close_processes() {
  list=$(cat)
  [ -z "$list" ] && { printf '0\t0\t0\n'; return; }
  # 发信号之前再核一次启动时间，对不上的（编号已被复用）直接剔除
  verified=""
  while IFS="$TAB" read -r pid key kb; do
    [ -n "$pid" ] || continue
    [ "$(start_key_of "$pid")" = "$key" ] && verified="$verified$pid$TAB$key$TAB$kb
"
  done <<EOF_LIST
$list
EOF_LIST
  printf '%s' "$verified" | while IFS="$TAB" read -r pid key kb; do [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null; done
  waited=0
  while [ "$waited" -lt 6 ]; do
    alive=0
    printf '%s' "$verified" | { while IFS="$TAB" read -r pid key kb; do [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && exit 1; done; exit 0; } || alive=1
    [ "$alive" = 0 ] && break
    sleep 0.5 2>/dev/null || sleep 1; waited=$((waited + 1))
  done
  gone_kb=0; forced=0; failed=0
  while IFS="$TAB" read -r pid key kb; do
    [ -n "$pid" ] || continue
    if kill -0 "$pid" 2>/dev/null; then
      if [ "$(start_key_of "$pid")" = "$key" ]; then
        kill -KILL "$pid" 2>/dev/null; sleep 0.2 2>/dev/null
        if kill -0 "$pid" 2>/dev/null; then failed=$((failed + 1)); clean_log "没关掉$TAB$pid:$key"; continue; fi
        forced=$((forced + 1)); clean_log "已强制关闭$TAB$pid:$key"
      else
        clean_log "已关闭$TAB$pid:${key}（编号已被别的进程占用，没有强制）"
      fi
    else
      clean_log "已关闭$TAB$pid:$key"
    fi
    gone_kb=$((gone_kb + kb))
  done <<EOF_VER
$verified
EOF_VER
  printf '%s\t%s\t%s\n' "$gone_kb" "$forced" "$failed"
}

cmd_clean() {
  report_reason=""
  [ "${1:-}" = "--dry-run" ] && report_reason="试运行"
  if [ "${STEWARD_AUTO_CLEAN:-1}" = 0 ] || [ -f "$STATE_DIR/paused" ]; then
    echo "自动清理已暂停（去掉 STEWARD_AUTO_CLEAN=0、删掉 $STATE_DIR/paused 即恢复）"; return 0
  fi
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  lock="$STATE_DIR/clean.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    [ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ] || return 0
    rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
  fi
  trap 'rmdir "$lock" 2>/dev/null' EXIT
  date '+%Y-%m-%d %H:%M:%S' > "$STATE_DIR/last-clean"
  if ! keep=$(read_keep); then echo "保留名单 $KEEP_FILE 读不了（${keep}），这轮不自动清理"; return 0; fi
  warning=$(container_warning)
  [ -n "$warning" ] && [ -z "$report_reason" ] && report_reason="$warning"
  first_run=0
  if [ ! -f "$STATE_DIR/clean-armed" ]; then first_run=1; [ -z "$report_reason" ] && report_reason="第一次运行，先列给你看"; fi

  candidates=$(MIN_AGE_MINUTES=$AUTO_MIN_AGE_MINUTES list_suspects)
  # 只给 tests/probes.sh 用：只碰命令行含这个标记的进程，免得测试关到真机上真实的残留
  [ -n "${STEWARD_TEST_CANDIDATE_FILTER:-}" ] && candidates=$(printf '%s\n' "$candidates" | grep -F -- "$STEWARD_TEST_CANDIDATE_FILTER")
  if [ -z "$candidates" ]; then
    [ "$first_run" = 1 ] && [ "${1:-}" != "--dry-run" ] && : > "$STATE_DIR/clean-armed"
    return 0
  fi
  pt=$(STEWARD_FAST= proc_table)
  launchd_pids=" "
  [ "$OS_KIND" = macos ] && launchd_pids=" $(launchctl list 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { printf "%s ", $1 }')"
  now=$(date +%s)
  eligible=""; eligible_names=""; eligible_count=0; skipped=""; skipped_tokens=""
  while IFS="$TAB" read -r token mb age _cmd; do
    [ -n "$token" ] || continue
    pid=${token%%:*}
    tree=$(tree_of "$pt" "$pid")
    [ -n "$tree" ] || continue
    pids=$(printf '%s\n' "$tree" | cut -f1 | tr '\n' ',' | sed 's/,$//')
    args_all=$(printf '%s\n' "$tree" | cut -f1 | while read -r p; do full_args_of "$p"; done)
    root_args=$(full_args_of "$pid")
    reason=""
    if [ -n "$keep" ] && printf '%s\n' "$args_all" | awk -v pats="$keep" 'BEGIN { n = split(pats, k, "\n") } { a = tolower($0); for (i = 1; i <= n; i++) if (k[i] != "" && index(a, k[i])) found = 1 } END { exit found ? 0 : 1 }'; then reason="保留名单"
    elif printf '%s\n' "$root_args" | grep -q "$NEVER_AUTO_PATTERN"; then reason="不自动关的类型"
    elif case "$launchd_pids" in *" $pid "*) true ;; *) false ;; esac; then reason="由系统服务管理器拉起"
    else
      tree_uses_network "$pids"; net=$?
      if [ "$net" = 0 ]; then reason="在用网络端口"
      elif [ "$net" = 2 ]; then reason="查不了网络端口"
      elif printf '%s\n' "$args_all" | uses_persistent_profile; then reason="浏览器用的是长期配置"
      else
        sig=$(signature_of "$root_args")
        started=$((now - $(seconds_of_etime "$age")))
        if [ -f "$STATE_DIR/closed.tsv" ] && awk -F '\t' -v sig="$sig" -v st="$started" '$2 == sig && st - $1 >= 0 && st - $1 <= 120 { f = 1 } END { exit f ? 0 : 1 }' "$STATE_DIR/closed.tsv"; then reason="关掉后又被拉起来"; fi
      fi
    fi
    if [ -n "$reason" ]; then skipped="$skipped$reason
"; skipped_tokens="$skipped_tokens$token "; continue; fi
    eligible_count=$((eligible_count + 1))
    eligible="$eligible$token$TAB$mb$TAB$(cwd_of "$pid")$TAB$root_args
"
    name=$(short_name_of "$root_args")
    eligible_names="$eligible_names${eligible_names:+、}$name"
  done <<EOF_CAND
$candidates
EOF_CAND

  if [ "$eligible_count" -gt "$AUTO_MAX_PER_ROUND" ] && [ -z "$report_reason" ]; then report_reason="一次要关 ${eligible_count} 个，超过 ${AUTO_MAX_PER_ROUND} 个，可能判据出错，这轮不动"; fi

  # 跳过的那一批和上次一样、不到 24 小时，就不再重复
  skipped_line=""
  if [ -n "$skipped" ]; then
    stamp="$STATE_DIR/last-skipped"
    if ! { [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$skipped_tokens" ] && [ -n "$(find "$stamp" -mmin -$((NOTICE_COOLDOWN_HOURS * 60)) 2>/dev/null)" ]; }; then
      skipped_line="没动的 $(printf '%s' "$skipped" | grep -c .) 个：$(printf '%s' "$skipped" | sort | uniq -c | awk '{ printf "%s%s×%d", (NR > 1 ? "，" : ""), $2, $1 }')。"
      echo "$skipped_tokens" > "$stamp"
    fi
  fi

  if [ "$eligible_count" -eq 0 ]; then
    [ -n "$skipped_line" ] && echo "【machine-steward】$skipped_line 要关就把凭证交给 kill；要一直留着，写进 ${KEEP_FILE}。"
    [ "$first_run" = 1 ] && [ "${1:-}" != "--dry-run" ] && : > "$STATE_DIR/clean-armed"
    return 0
  fi

  if [ -n "$report_reason" ]; then
    echo "【machine-steward】（只列出，没有关：${report_reason}）以后会自动关：${eligible_names}。${skipped_line}要留哪个，把它命令行里的一段写进 ${KEEP_FILE}。"
    [ "$first_run" = 1 ] && [ "${1:-}" != "--dry-run" ] && : > "$STATE_DIR/clean-armed"
    return 0
  fi

  all_trees=""; root_count=0
  while IFS="$TAB" read -r token mb cwd root_args; do
    [ -n "$token" ] || continue
    root_count=$((root_count + 1))
    clean_log "准备关$TAB$token$TAB${mb}MB$TAB$cwd$TAB$root_args"
    printf '%s\t%s\n' "$now" "$(signature_of "$root_args")" >> "$STATE_DIR/closed.tsv"
    all_trees="$all_trees$(tree_of "$pt" "${token%%:*}")
"
  done <<EOF_EL
$eligible
EOF_EL
  result=$(printf '%s' "$all_trees" | awk 'NF && !seen[$1]++' | close_processes)
  gone_kb=$(printf '%s' "$result" | cut -f1); failed=$(printf '%s' "$result" | cut -f3)
  process_count=$(printf '%s' "$all_trees" | awk 'NF && !seen[$1]++' | grep -c .)
  extra=""; [ "$failed" -gt 0 ] && extra="其中 ${failed} 个进程没关掉。"
  echo "【machine-steward】已自动关闭 ${root_count} 个 AI 留下的残留（共 ${process_count} 个进程），腾出约 $((gone_kb / 1024)) MB：${eligible_names}。${extra}${skipped_line}明细：$CLEAN_LOG"
}

# ---------- 开工钩子 ----------

# 无人值守：Claude Code 的 claude -p / SDK（12-16 实测：交互会话 SESSION_ATTENDED=1、ENTRYPOINT=cli；claude -p 是 0 和 sdk-cli）。读不到就当有人在场
# Codex 不给钩子任何「无人值守」标记（12-16 实测：环境变量只有 CODEX_HOME 等，输入只有 source=startup），只能看父进程链里有没有 codex exec
is_unattended() {
  [ "${CLAUDE_CODE_SESSION_ATTENDED:-}" = 0 ] && return 0
  case "${CLAUDE_CODE_ENTRYPOINT:-}" in sdk*) return 0 ;; esac
  [ "${HOOK_AGENT:-claude}" = codex ] || return 1
  pid=$PPID; depth=0
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ "$depth" -lt 8 ]; do
    case " $(ps -o args= -p "$pid" 2>/dev/null) " in *codex*" exec "*|*codex*" e "*) return 0 ;; esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' '); depth=$((depth + 1))
  done
  return 1
}

cmd_hook() {
  agent=claude
  [ "${1:-}" = "--agent" ] && agent=${2:-claude}
  HOOK_AGENT=$agent
  user_msg=""; ai_msg=""
  if ! is_unattended || [ "${STEWARD_CLEAN_UNATTENDED:-0}" = 1 ]; then
    refresh_scheduled_copy
    user_msg=$(cmd_clean 2>/dev/null)
    case "$user_msg" in
      *"只列出，没有关：第一次运行"*) is_unattended || ai_msg="machine-steward 第一次运行，列出了以后会自动关的 AI 残留进程（见下）。在回复开头用一句话告诉用户：这些以后会自动关，要留的写进保留名单 ${KEEP_FILE}。$user_msg" ;;
    esac
  fi
  level_line=$(memory_level); level=${level_line%%"$TAB"*}
  if [ "$level" = yellow ] || [ "$level" = red ]; then
    level_text="内存$(level_label "$level")，交换 $(swap_used_mb)MB。"
    guide="重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个，不用停下来等用户。"
    [ "$level" = red ] && guide="内存严重不足：重活先别开，先停下来等用户回话；读文件、改代码这类轻活照常。"
    ai_msg="【machine-steward】$level_text$guide${ai_msg:+ $ai_msg}"
    user_msg="${user_msg:+$user_msg }【machine-steward】$level_text"
  fi
  [ -z "$user_msg" ] && [ -z "$ai_msg" ] && return 0
  if [ "$agent" = codex ]; then
    # Codex 不显示 systemMessage，给用户的话并进上下文，请 AI 转告
    [ -n "$user_msg" ] && ! is_unattended && ai_msg="${ai_msg:+$ai_msg }开工检查的结果，在回复开头用一句话转告用户：$user_msg"
    [ -z "$ai_msg" ] && return 0
    printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":%s}}\n' "$(json_string "$ai_msg")"
    return 0
  fi
  out='{'
  [ -n "$user_msg" ] && out="$out\"systemMessage\":$(json_string "$user_msg")"
  if [ -n "$ai_msg" ]; then
    [ "$out" != '{' ] && out="$out,"
    out="$out\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"additionalContext\":$(json_string "$ai_msg")}"
  fi
  printf '%s}\n' "$out"
}

# ---------- 定时任务（不依赖任何一家 AI） ----------

SCHEDULE_LABEL=ai.xntj.machine-steward
SCHEDULE_BIN="$STATE_DIR/bin"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/$SCHEDULE_LABEL.plist"

# 读当前 crontab：读不到（不是「本来就没有」那种）就返回 1，绝不拿空内容去覆盖用户已有的定时任务
read_crontab() {
  out=$(crontab -l 2>&1); rc=$?
  if [ "$rc" -eq 0 ]; then printf '%s\n' "$out"; return 0; fi
  printf '%s' "$out" | grep -qi 'no crontab' && return 0
  return 1
}

write_crontab_without_ours() {  # $1：要追加的一行（可空）
  current=$(read_crontab) || { echo "读不到现有的 crontab，没有改动"; return 1; }
  mkdir -p "$STATE_DIR" && printf '%s\n' "$current" > "$STATE_DIR/crontab.before"
  { [ -n "$current" ] && printf '%s\n' "$current" | grep -v '# machine-steward$'; [ -n "$1" ] && echo "$1"; } | crontab - || { echo "写 crontab 失败，原内容备份在 $STATE_DIR/crontab.before"; return 1; }
}

is_scheduled() {
  if [ "$OS_KIND" = macos ]; then [ -f "$LAUNCH_AGENT" ]; else crontab -l 2>/dev/null | grep -q '# machine-steward$'; fi
}

# 插件升级会换目录，定时任务跑的是状态目录里的副本；开工时顺手把副本换成最新的
refresh_scheduled_copy() {
  is_scheduled || return 0
  [ "$SCRIPT_DIR" = "$SCHEDULE_BIN" ] && return 0
  cmp -s "$SCRIPT_DIR/steward.sh" "$SCHEDULE_BIN/steward.sh" 2>/dev/null && return 0
  mkdir -p "$SCHEDULE_BIN" && cp -f "$SCRIPT_DIR"/steward.sh "$SCRIPT_DIR"/hook.sh "$SCHEDULE_BIN"/ 2>/dev/null
}

cmd_schedule() {
  case "${1:-status}" in
    on)
      mkdir -p "$SCHEDULE_BIN" && cp -f "$SCRIPT_DIR"/steward.sh "$SCRIPT_DIR"/hook.sh "$SCHEDULE_BIN"/ || { echo "复制脚本到 $SCHEDULE_BIN 失败"; return 1; }
      if [ "$OS_KIND" = macos ]; then
        mkdir -p "$HOME/Library/LaunchAgents"
        cat > "$LAUNCH_AGENT" <<EOF_PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$SCHEDULE_LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$SCHEDULE_BIN/steward.sh</string><string>clean</string></array>
  <key>StartInterval</key><integer>1800</integer>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>/dev/null</string>
</dict>
</plist>
EOF_PLIST
        launchctl bootout "gui/$MY_UID/$SCHEDULE_LABEL" 2>/dev/null
        launchctl bootstrap "gui/$MY_UID" "$LAUNCH_AGENT" 2>/dev/null || launchctl load "$LAUNCH_AGENT" 2>/dev/null
      else
        line="*/30 * * * * /bin/bash '$SCHEDULE_BIN/steward.sh' clean >/dev/null 2>&1 # machine-steward"
        write_crontab_without_ours "$line" || return 1
      fi
      echo "已登记：每 30 分钟自动清理一次 AI 留下的残留（跑的是 $SCHEDULE_BIN 里的副本）。关掉：steward.sh schedule off"
      ;;
    off)
      if [ "$OS_KIND" = macos ]; then
        launchctl bootout "gui/$MY_UID/$SCHEDULE_LABEL" 2>/dev/null || launchctl unload "$LAUNCH_AGENT" 2>/dev/null
        rm -f "$LAUNCH_AGENT"
      else
        write_crontab_without_ours "" || return 1
      fi
      echo "已取消定时清理"
      ;;
    status)
      if is_scheduled; then echo "定时清理：已登记，每 30 分钟一次"; else echo "定时清理：没有登记（打开：steward.sh schedule on）"; fi
      [ -f "$STATE_DIR/last-clean" ] && echo "上次运行 clean：$(cat "$STATE_DIR/last-clean")"
      if [ -f "$CLEAN_LOG" ]; then echo "最近的清理记录："; tail -n 5 "$CLEAN_LOG"; fi
      ;;
    *) echo "用法：steward.sh schedule on|off|status" >&2; return 2 ;;
  esac
}

case "${1:-check}" in
  check) cmd_check ;;
  brief) cmd_brief ;;
  status) cmd_status ;;
  suspects) list_suspects ;;
  detached) list_detached ;;
  json) cmd_json ;;
  kill) shift; cmd_kill "$@" ;;
  clean) shift; cmd_clean "$@" ;;
  hook) shift; cmd_hook "$@" ;;
  schedule) shift; cmd_schedule "$@" ;;
  *) echo "用法：steward.sh check|brief|status|suspects|detached|json|kill <凭证>...|clean [--dry-run]|hook [--agent claude|codex]|schedule on|off|status" >&2; exit 2 ;;
esac
