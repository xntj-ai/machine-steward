// 直接按 MCP 协议调桌面扩展，验证它在这台机器上能用：node tests/mcp_client.js [关闭用的凭证...]
'use strict';
const { spawn } = require('child_process');
const path = require('path');
const server = spawn(process.execPath, [path.join(__dirname, '..', 'server', 'index.js')], { stdio: ['pipe', 'pipe', 'inherit'] });
const pending = new Map();
let buffer = '';
server.stdout.on('data', (chunk) => {
  buffer += chunk.toString('utf8');
  let index;
  while ((index = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0, index); buffer = buffer.slice(index + 1);
    const message = JSON.parse(line);
    if (pending.has(message.id)) { pending.get(message.id)(message); pending.delete(message.id); }
  }
});
let nextId = 1;
function call(method, params) {
  const id = nextId++;
  server.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
  return new Promise((resolve) => pending.set(id, resolve));
}
(async () => {
  const init = await call('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'probe', version: '0' } });
  server.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
  console.log('initialize：', init.result.serverInfo.name, init.result.protocolVersion);
  const list = await call('tools/list', {});
  console.log('工具：', list.result.tools.map((t) => `${t.name}(destructive=${t.annotations.destructiveHint})`).join(', '));
  const started = Date.now();
  const health = await call('tools/call', { name: 'health_check', arguments: {} });
  const report = health.result.structuredContent || {};
  if (health.result.isError) console.log('health_check 报错内容：', health.result.content[0].text.slice(0, 400));
  console.log(`health_check：isError=${health.result.isError} 用时 ${Date.now() - started}ms 系统=${report.os} 档位=${report.level}（${report.level_note}）suspects=${(report.suspects || []).length} detached=${(report.detached || []).length}`);
  const tokensFromArgs = process.argv.slice(2);
  const sample = tokensFromArgs[0] || '1:abc';
  const noConfirm = await call('tools/call', { name: 'close_processes', arguments: { tokens: [sample], user_confirmed: false } });
  console.log('没确认就关（应拒绝）：', noConfirm.result.isError, noConfirm.result.content[0].text.slice(0, 40));
  const barePid = await call('tools/call', { name: 'close_processes', arguments: { tokens: ['12345'], user_confirmed: true } });
  console.log('裸 PID（应拒绝）：', barePid.result.isError, barePid.result.content[0].text.slice(0, 40));
  const unknown = await call('tools/call', { name: 'nope', arguments: {} });
  console.log('不存在的工具（应报错）：', Boolean(unknown.error));
  if (tokensFromArgs.length) {
    const closed = await call('tools/call', { name: 'close_processes', arguments: { tokens: tokensFromArgs, user_confirmed: true } });
    console.log('关闭结果：', closed.result.content[0].text.replace(/\n/g, ' ｜ '));
  }
  server.stdin.end();
})();
