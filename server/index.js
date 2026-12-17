#!/usr/bin/env node
// machine-steward 桌面扩展：让 Claude 桌面版的普通对话也能管这台电脑。
// 只做转接：两个工具，背后调 skills/machine-steward/scripts/ 里的同一份脚本（Mac、Linux 是 steward.sh，Windows 是 steward.ps1）。
// 不依赖任何第三方包；按 MCP 协议在标准输入输出上逐行收发 JSON-RPC。
'use strict';

const { execFile } = require('child_process');
const path = require('path');
const readline = require('readline');

const SCRIPTS_DIR = path.join(__dirname, '..', 'skills', 'machine-steward', 'scripts');
const IS_WINDOWS = process.platform === 'win32';
const SCRIPT_TIMEOUT_MS = 90 * 1000;
const TOKEN_PATTERN = /^\d+:[A-Za-z0-9]+$/;
const SERVER_INFO = { name: 'machine-steward', version: '0.3.0' };

const TOOLS = [
  {
    name: 'health_check',
    title: '电脑体检',
    description:
      '体检这台电脑（运行 Claude 桌面版的这台，不是云端沙箱）：内存够不够用（green 够用 / yellow 吃紧 / red 严重）、交换或页面文件、最占内存的应用、正在跑的 AI 会话、疑似残留进程（suspects）、其他脱离终端的后台进程（detached）。只读，不改任何东西。' +
      '汇报时先用一句话说够不够用；detached 里的进程要逐个读命令判断来历，常驻服务也长这样，不要一律当残留。',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    annotations: { title: '电脑体检', readOnlyHint: true, destructiveHint: false, openWorldHint: false },
  },
  {
    name: 'close_processes',
    title: '关闭残留进程',
    description:
      '按凭证关闭进程。凭证来自 health_check 结果里 suspects / detached 的 token（形如 PID:启动时间），不接受裸 PID。' +
      '调用前必须先把要关的每一项列给用户（是什么、占多少、凭什么判断没在用），用户明确同意后才调，并把 user_confirmed 设为 true。' +
      '脚本会再核一遍：进程已退出、编号被别的进程占了、或者它已经不在清单里的，一律跳过。挂着终端的会话、托管会话的进程、系统进程永远不会被关。',
    inputSchema: {
      type: 'object',
      properties: {
        tokens: { type: 'array', items: { type: 'string', pattern: '^\\d+:[A-Za-z0-9]+$' }, minItems: 1, maxItems: 50 },
        user_confirmed: { type: 'boolean', description: '用户已经看过清单并明确同意关掉这些进程' },
      },
      required: ['tokens', 'user_confirmed'],
      additionalProperties: false,
    },
    annotations: { title: '关闭残留进程', readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
  },
];

function runSteward(args) {
  const [file, fileArgs] = IS_WINDOWS
    ? ['powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', path.join(SCRIPTS_DIR, 'steward.ps1'), ...args]]
    : ['/bin/bash', [path.join(SCRIPTS_DIR, 'steward.sh'), ...args]];
  return new Promise((resolve) => {
    execFile(file, fileArgs, { timeout: SCRIPT_TIMEOUT_MS, windowsHide: true, maxBuffer: 16 * 1024 * 1024, encoding: 'utf8' }, (error, stdout, stderr) => {
      resolve({ ok: !error, stdout: stdout || '', stderr: (stderr || '') + (error && !stderr ? String(error.message) : '') });
    });
  });
}

function textResult(text, isError = false) {
  return { content: [{ type: 'text', text }], isError };
}

async function callHealthCheck() {
  const { ok, stdout, stderr } = await runSteward(['json']);
  if (!ok) return textResult(`体检脚本出错：${stderr.trim() || '没有输出'}`, true);
  let report;
  try {
    report = JSON.parse(stdout);
  } catch {
    return textResult(`体检结果不是合法的 JSON：${stdout.slice(0, 500)}`, true);
  }
  return { content: [{ type: 'text', text: JSON.stringify(report, null, 2) }], structuredContent: report, isError: false };
}

async function callCloseProcesses(input) {
  const tokens = Array.isArray(input.tokens) ? input.tokens : [];
  if (input.user_confirmed !== true) {
    return textResult('没有关任何进程：先把要关的每一项列给用户，用户明确同意后，再带上 user_confirmed: true 调用。', true);
  }
  const malformed = tokens.filter((token) => typeof token !== 'string' || !TOKEN_PATTERN.test(token));
  if (tokens.length === 0 || malformed.length > 0) {
    return textResult(`没有关任何进程：凭证格式不对（应为 health_check 给出的 PID:启动时间）：${malformed.join(', ') || '空'}`, true);
  }
  const { stdout, stderr } = await runSteward(['kill', ...tokens]);
  return textResult((stdout + (stderr ? `\n${stderr}` : '')).trim() || '脚本没有输出');
}

async function handleRequest(message) {
  const { method, params } = message;
  if (method === 'initialize') {
    return {
      protocolVersion: (params && params.protocolVersion) || '2025-06-18',
      capabilities: { tools: {} },
      serverInfo: SERVER_INFO,
    };
  }
  if (method === 'ping') return {};
  if (method === 'tools/list') return { tools: TOOLS };
  if (method === 'tools/call') {
    const name = params && params.name;
    const input = (params && params.arguments) || {};
    if (name === 'health_check') return callHealthCheck();
    if (name === 'close_processes') return callCloseProcesses(input);
    throw { code: -32602, message: `没有这个工具：${name}` };
  }
  throw { code: -32601, message: `不支持的方法：${method}` };
}

function send(payload) {
  process.stdout.write(JSON.stringify(payload) + '\n');
}

const lines = readline.createInterface({ input: process.stdin, terminal: false });
lines.on('line', async (line) => {
  if (!line.trim()) return;
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    send({ jsonrpc: '2.0', id: null, error: { code: -32700, message: '收到的不是合法的 JSON' } });
    return;
  }
  const isNotification = message.id === undefined || message.id === null;
  try {
    const result = await handleRequest(message);
    if (!isNotification) send({ jsonrpc: '2.0', id: message.id, result });
  } catch (error) {
    if (isNotification) return;
    const code = typeof error.code === 'number' ? error.code : -32603;
    send({ jsonrpc: '2.0', id: message.id, error: { code, message: error.message || String(error) } });
  }
});
