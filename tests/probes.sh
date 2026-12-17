#!/bin/bash
# 成对探针（macOS、Linux）：该认的认得出、不该认的不认、守卫拦得住、开工提醒该闭嘴时闭嘴。
# 用法：bash tests/probes.sh。只关它自己起的测试进程（命令行都带 steward-test）。
cd "$(dirname "$0")/.." || exit 1
S=scripts/steward.sh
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
echo "开工入口 hook.sh（这台机器正常时应为空）：[$(sh scripts/hook.sh)]"
TIMEFORMAT="  %R 秒"; echo "开工提醒用时："; for i in 1 2 3; do time $SH $S brief > /dev/null; done
cleanup; sleep 1; rm -rf "$STEWARD_STATE_DIR"
echo "剩余测试进程（应 0）：$(ps -A -o args= | grep -c '[s]teward-test')"
