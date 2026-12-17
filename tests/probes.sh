#!/bin/bash
# 成对探针（macOS、Linux）：该认的认得出、不该认的不认、守卫拦得住、开工提醒该闭嘴时闭嘴。
# 用法：bash tests/probes.sh。只关它自己起的测试进程（命令行都带 steward-test）。
cd "$(dirname "$0")/.." || exit 1
S=skills/machine-steward/scripts/steward.sh
# Mac 上固定用系统自带的 bash 3.2 跑（桌面扩展就是用它），按最差的情况测；PATH 里的 bash 可能是 Homebrew 的 bash 5
SH=bash; [ "$(uname -s)" = Darwin ] && SH=/bin/bash
echo "测试用的 bash：$($SH --version | head -1)"
export STEWARD_STATE_DIR=/tmp/steward-probe-state-$$
case "$(uname -s)" in Darwin) LOC=en_US.UTF-8 ;; *) LOC=C.UTF-8 ;; esac
key_of() { LC_ALL=$LOC ps -o lstart= -p "$1" 2>/dev/null | tr -d ' :'; }
spawn_orphan() { ( bash -c "exec -a '$1' sleep 600" < /dev/null > /dev/null 2>&1 & ); }
count_in() { STEWARD_MIN_AGE_MINUTES=0 $SH $S "$1" | grep -c -- "$2"; }
cleanup() { for p in $(ps -A -o pid=,args= | awk '/steward-test/ && !/awk/ {print $1}'); do kill "$p" 2>/dev/null; done; }
trap cleanup EXIT

echo "########## 1. 真机体检"
time $SH $S check
echo "开工提醒（这台机器正常时应为空）：[$($SH $S brief)]"
echo "状态栏：$($SH $S status)"

echo "########## 2. 认得出、不误认"
spawn_orphan "fake-mcp-server-steward-test"
spawn_orphan "plain-loop-steward-test"
spawn_orphan "claude -p unattended-steward-test"
spawn_orphan "/Users/x/.local/bin/claude daemon run-steward-test"
sleep 2
echo "假 MCP 残留：suspects $(count_in suspects fake-mcp-server) / detached $(count_in detached fake-mcp-server)（应 1 / 0）"
echo "普通后台循环：suspects $(count_in suspects plain-loop) / detached $(count_in detached plain-loop)（应 0 / 1）"
echo "无人值守的 claude -p：suspects $(count_in suspects unattended-steward) / detached $(count_in detached unattended-steward)（应 0 / 1，只交给 AI 判断）"
echo "claude daemon：suspects $(count_in suspects 'daemon run-steward') / detached $(count_in detached 'daemon run-steward')（应 0 / 0）"
echo "刚启动、不到 10 分钟的（用正式门槛）：$($SH $S suspects | grep -c fake-mcp-server)（应 0）"
for tmux_pid in $(ps -A -o pid=,args= | awk '$2 ~ /tmux/ && /(-D|new-session|server)/ {print $1}' | head -3); do
  echo "托管会话的 tmux ${tmux_pid}：在清单里 $(STEWARD_MIN_AGE_MINUTES=0 $SH $S detached | cut -f1 | grep -c "^$tmux_pid:")（应 0）"
done
if [ "$(uname -s)" = Linux ]; then
  svc_pid=$(for p in $(ps -o pid= -u "$(id -u)"); do tail -n 1 /proc/$p/cgroup 2>/dev/null | grep -q '[.]service$' && [ "$(ps -o ppid= -p $p | tr -d ' ')" = 1 ] && echo $p && break; done)
  [ -n "$svc_pid" ] && echo "systemd 管着的服务 ${svc_pid}：在清单里 $(STEWARD_MIN_AGE_MINUTES=0 $SH $S detached | cut -f1 | grep -c "^$svc_pid:")（应 0）"
fi

echo "########## 3. 关进程的守卫"
MCP=$(STEWARD_MIN_AGE_MINUTES=0 $SH $S suspects | grep fake-mcp-server | cut -f1)
MCP_PID=${MCP%%:*}
echo "裸 PID：$(STEWARD_MIN_AGE_MINUTES=0 $SH $S kill "$MCP_PID")"
echo "启动时间对不上的凭证：$(STEWARD_MIN_AGE_MINUTES=0 $SH $S kill "$MCP_PID:Mon Jan 1")"
echo "1 号进程：$(STEWARD_MIN_AGE_MINUTES=0 $SH $S kill "1:$(key_of 1)")"
TTY_PID=$(ps -A -o pid=,tty=,uid= | awk -v me="$(id -u)" '$2 != "?" && $2 != "??" && $3 == me {print $1; exit}')
[ -n "$TTY_PID" ] && echo "挂终端的进程 ${TTY_PID}：$(STEWARD_MIN_AGE_MINUTES=0 $SH $S kill "$TTY_PID:$(key_of "$TTY_PID")")"
echo "关假 MCP 残留：$(STEWARD_MIN_AGE_MINUTES=0 $SH $S kill "$MCP")"
echo "它还在吗（应 0）：$(ps -o pid= -p "$MCP_PID" | grep -c .)"
[ -n "$TTY_PID" ] && echo "挂终端的进程还在吗（应 1）：$(ps -o pid= -p "$TTY_PID" | grep -c .)"

echo "########## 4. json"
STEWARD_MIN_AGE_MINUTES=0 $SH $S json | python3 -c '
import json, sys
d = json.load(sys.stdin)
need = ["os", "level", "level_note", "total_mb", "swap_used_mb", "top_apps", "sessions", "suspects", "detached", "warnings"]
print("缺的字段（应为空）：", [k for k in need if k not in d], "｜档位", d["level"], "｜detached 里有普通循环：", any("plain-loop" in e["command"] for e in d["detached"]))'

echo "########## 5. 开工提醒：什么时候出声、什么时候闭嘴"
cleanup; sleep 1; rm -rf "$STEWARD_STATE_DIR"
echo "绿、无残留（应为空）：[$(STEWARD_TEST_LEVEL=green $SH $S brief)]"
echo "黄（应 1）：$(STEWARD_TEST_LEVEL=yellow $SH $S brief | grep -c 黄)；连着第二次仍应出声（应 1）：$(STEWARD_TEST_LEVEL=yellow $SH $S brief | grep -c 黄)"
echo "红（应 1）：$(STEWARD_TEST_LEVEL=red $SH $S brief | grep -c 红)"
echo "状态栏 绿/黄/红：$(STEWARD_TEST_LEVEL=green $SH $S status) | $(STEWARD_TEST_LEVEL=yellow $SH $S status) | $(STEWARD_TEST_LEVEL=red $SH $S status)"
spawn_orphan "fake-mcp-server-steward-test"; sleep 2
echo "绿、有残留，第一次（应 1）：$(STEWARD_TEST_LEVEL=green STEWARD_MIN_AGE_MINUTES=0 $SH $S brief | grep -c 残留)"
echo "绿、同一批，第二次（应 0）：$(STEWARD_TEST_LEVEL=green STEWARD_MIN_AGE_MINUTES=0 $SH $S brief | grep -c 残留)"
spawn_orphan "fake-mcp-server-steward-test-2"; sleep 2
echo "绿、多了一个新残留（应 1）：$(STEWARD_TEST_LEVEL=green STEWARD_MIN_AGE_MINUTES=0 $SH $S brief | grep -c 残留)"
echo "开工入口 hook.sh（这台机器正常时应为空）：[$(sh skills/machine-steward/scripts/hook.sh)]"
TIMEFORMAT="  %R 秒"; echo "开工提醒用时："; for i in 1 2 3; do time $SH $S brief > /dev/null; done
echo "########## 6. 自动清理（只碰命令行带 steward-test 的测试进程）"
cleanup; sleep 1; rm -rf "$STEWARD_STATE_DIR"
export STEWARD_TEST_CANDIDATE_FILTER=steward-test STEWARD_AUTO_MIN_AGE_MINUTES=0 STEWARD_KEEP_FILE=/tmp/steward-probe-keep-$$.txt
alive() { kill -0 "$1" 2>/dev/null && echo 1 || echo 0; }
pid_of() { ps -A -o pid=,args= | awk -v m="$1" 'index($0, m) && !/awk/ { print $1; exit }'; }
clean() { $SH $S clean; }
# 带子进程的假残留：父进程改名成 fake-mcp-server-tree，下面挂一个 sleep
( bash -c "exec -a 'fake-mcp-server-tree-steward-test' bash -c 'sleep 600 & wait'" < /dev/null > /dev/null 2>&1 & ); sleep 2
TREE=$(pid_of fake-mcp-server-tree-steward-test); CHILD=$(ps -A -o pid=,ppid= | awk -v p="$TREE" '$2 == p { print $1; exit }')
echo "造好：父 ${TREE}，子 $CHILD"
out=$(clean); echo "第一次运行（应只列不关）：$(echo "$out" | grep -c '只列出')；父还在（应 1）：$(alive $TREE)"
out=$(clean); echo "第二次运行：$out"
echo "父、子都没了（应 0 / 0）：$(alive $TREE) / $(alive $CHILD)"
echo "日志里先写「准备关」再写结果（应 ≥2）：$(grep -c "steward-test\|$TREE" "$STEWARD_STATE_DIR/cleaned.log")"
spawn_orphan "fake-mcp-server-relaunch-steward-test"; sleep 2; R1=$(pid_of fake-mcp-server-relaunch-steward-test); clean > /dev/null
spawn_orphan "fake-mcp-server-relaunch-steward-test"; sleep 2; R2=$(pid_of fake-mcp-server-relaunch-steward-test)
out=$(clean); echo "关掉后马上又起来的（应跳过、还在 1）：$(echo "$out" | grep -c '又被拉起来') / $(alive $R2)"; kill "$R2" 2>/dev/null
spawn_orphan "fake-mcp-server-keep-steward-test"; sleep 2; K=$(pid_of fake-mcp-server-keep-steward-test)
printf '\357\273\277# 注释\r\nKEEP-STEWARD-TEST\r\n' > "$STEWARD_KEEP_FILE"
out=$(clean); echo "保留名单（带 BOM、CRLF、大小写不同）里有的（应跳过、还在 1）：$(echo "$out" | grep -c '保留名单') / $(alive $K)"
printf 'k\000e\000e\000p\000' > "$STEWARD_KEEP_FILE"
out=$(clean); echo "UTF-16 的保留名单（应整轮不清）：$(echo "$out" | grep -c '读不了') / 还在 $(alive $K)"
rm -f "$STEWARD_KEEP_FILE"
touch "$STEWARD_STATE_DIR/paused"; out=$(clean); echo "暂停文件（应不清、还在 1）：$(echo "$out" | grep -c '暂停') / $(alive $K)"; rm -f "$STEWARD_STATE_DIR/paused"
mkdir "$STEWARD_STATE_DIR/clean.lock"; out=$(clean); echo "别的 clean 正在跑（应无输出、还在 1）：[$out] / $(alive $K)"; rmdir "$STEWARD_STATE_DIR/clean.lock"
kill "$K" 2>/dev/null
( bash -c "exec -a 'fake-mcp-server-net-steward-test' perl -MIO::Socket::INET -e '\$s = IO::Socket::INET->new(Listen => 1, LocalAddr => \"127.0.0.1\", LocalPort => 0) or die; sleep 600'" < /dev/null > /dev/null 2>&1 & ); sleep 2
N=$(pid_of fake-mcp-server-net-steward-test)
out=$(clean); echo "监听着端口的（应跳过、还在 1）：$(echo "$out" | grep -c '网络端口') / $(alive $N)"; kill "$N" 2>/dev/null
spawn_orphan "fake-mcp-server-profile-steward-test --user-data-dir=$HOME/fake-profile"; sleep 2; P=$(pid_of fake-mcp-server-profile-steward-test)
out=$(clean); echo "浏览器用长期配置的（应跳过、还在 1）：$(echo "$out" | grep -c '长期配置') / $(alive $P)"; kill "$P" 2>/dev/null
spawn_orphan "fake-mcp-server-tmpprofile-steward-test --user-data-dir=/tmp/playwright_chromiumdev_profile-x"; sleep 2; TP=$(pid_of fake-mcp-server-tmpprofile-steward-test)
out=$(clean); echo "临时目录配置的（应关掉 0）：$(alive $TP)"
for i in 1 2 3 4 5 6 7 8 9; do spawn_orphan "fake-mcp-server-many$i-steward-test"; done; sleep 2
out=$(clean); echo "一次 9 个（应只报告、9 个都在）：$(echo "$out" | grep -c '超过 8 个') / $(ps -A -o args= | grep -c '[f]ake-mcp-server-many')"
cleanup; sleep 1
spawn_orphan "fake-mcp-server-hook-steward-test"; sleep 2; H=$(pid_of fake-mcp-server-hook-steward-test)
out=$(CLAUDE_CODE_SESSION_ATTENDED=0 CLAUDE_CODE_ENTRYPOINT=sdk-cli STEWARD_TEST_LEVEL=yellow sh skills/machine-steward/scripts/hook.sh)
echo "无人值守的 hook（应不清、还在 1；不含「告诉用户」0）：$(alive $H) / $(echo "$out" | grep -c '告诉用户')"
out=$(CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_CODE_ENTRYPOINT=cli STEWARD_TEST_LEVEL=yellow sh skills/machine-steward/scripts/hook.sh)
echo "有人在场的 hook（应关掉 0）：$(alive $H)；输出：$out"
if command -v python3 > /dev/null; then JP=python3; else JP=""; fi
[ -n "$JP" ] && echo "hook 输出是合法 JSON、两个字段都在（应 True True）：$(printf '%s' "$out" | $JP -c 'import json,sys; d=json.load(sys.stdin); print("systemMessage" in d, "additionalContext" in d.get("hookSpecificOutput", {}))')"
out=$(STEWARD_TEST_LEVEL=yellow sh skills/machine-steward/scripts/hook.sh --agent codex)
[ -n "$JP" ] && echo "Codex 格式（应 False True）：$(printf '%s' "$out" | $JP -c 'import json,sys; d=json.load(sys.stdin); print("systemMessage" in d, "additionalContext" in d.get("hookSpecificOutput", {}))')"
echo "绿、没东西可清的 hook（应为空）：[$(STEWARD_TEST_LEVEL=green sh skills/machine-steward/scripts/hook.sh)]"
TIMEFORMAT="  %R 秒"; echo "开工钩子用时（没东西可清）："; for i in 1 2 3; do time sh skills/machine-steward/scripts/hook.sh > /dev/null; done
unset STEWARD_TEST_CANDIDATE_FILTER STEWARD_AUTO_MIN_AGE_MINUTES STEWARD_KEEP_FILE

echo "########## 7. 定时任务（Linux 用假的 crontab，不碰真机的；Mac 真登记一次再取消）"
if [ "$(uname -s)" = Linux ]; then
  FAKE=/tmp/steward-fake-cron-$$; mkdir -p $FAKE/bin; printf '0 9 * * * echo 用户原有的任务 # 别动我\n' > $FAKE/tab
  printf '#!/bin/sh\nif [ "$1" = "-l" ]; then cat %s/tab; elif [ "$1" = "-" ]; then cat > %s/tab; fi\n' $FAKE $FAKE > $FAKE/bin/crontab; chmod +x $FAKE/bin/crontab
  PATH=$FAKE/bin:$PATH $SH $S schedule on > /dev/null; PATH=$FAKE/bin:$PATH $SH $S schedule on > /dev/null
  echo "on 两次后：原有任务还在 $(grep -c 别动我 $FAKE/tab)（应 1），我们的行 $(grep -c '# machine-steward$' $FAKE/tab)（应 1）"
  PATH=$FAKE/bin:$PATH $SH $S schedule off > /dev/null
  echo "off 后：原有任务 $(grep -c 别动我 $FAKE/tab)（应 1），我们的行 $(grep -c '# machine-steward$' $FAKE/tab)（应 0）"
  printf '#!/bin/sh\nif [ "$1" = "-l" ]; then echo "crontab: 权限不够" >&2; exit 1; elif [ "$1" = "-" ]; then cat > %s/tab; fi\n' $FAKE > $FAKE/bin/crontab
  out=$(PATH=$FAKE/bin:$PATH $SH $S schedule on); echo "读不到 crontab 时（应拒绝改、原有任务还在 1）：$out / $(grep -c 别动我 $FAKE/tab)"
  rm -rf $FAKE
else
  $SH $S schedule on; $SH $S schedule on > /dev/null
  echo "登记了几份（应 1）：$(launchctl list 2>/dev/null | grep -c ai.xntj.machine-steward)"
  $SH $S schedule status | head -1
  $SH $S schedule off
  echo "取消后（应 0 / 文件不在）：$(launchctl list 2>/dev/null | grep -c ai.xntj.machine-steward) / $(ls ~/Library/LaunchAgents/ai.xntj.machine-steward.plist 2>/dev/null | wc -l | tr -d ' ')"
fi

cleanup; sleep 1; rm -rf "$STEWARD_STATE_DIR"
echo "剩余测试进程（应 0）：$(ps -A -o args= | grep -c '[s]teward-test')"
