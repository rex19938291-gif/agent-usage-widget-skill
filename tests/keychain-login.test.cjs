// 鑰匙圈裡有兩筆同名「Claude Code-credentials」時，要拿到本機使用者自己那筆登入。
// 從安裝檔抽出程式來測；只用假的 security，不碰真鑰匙圈，也不依賴本機是否裝過小工具。
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {execFileSync} = require('node:child_process');

const RUN_TIMEOUT = Number(process.env.USAGE_TEST_TIMEOUT_MS) || 15000;
const installer = fs.readFileSync(path.join(__dirname, '../agent-usage-widget-skill/scripts/install-agent-usage-widget.sh'), 'utf8');
const source = installer.split("<<'NODE'\n")[1].split('\nNODE\n')[0];
const start = source.indexOf('let CLAUDE_SECURITY_BIN');
const end = source.indexOf('function claudeCliLoginUsable');
assert.ok(start >= 0 && end > start, '安裝檔裡找不到讀取鑰匙圈的程式');
const reader = source.slice(start, end);

const user = os.userInfo().username;
const item = (token, expiresAt = 1893456000000) => JSON.stringify({claudeAiOauth: {
  accessToken: token, expiresAt, scopes: ['user:profile'], refreshToken: 'dummy-refresh'}});
const answer = {
  沒有: () => 'exit 44',
  空的: () => `echo '${JSON.stringify({claudeAiOauth: {expiresAt: 0}})}'`,
  壞掉: () => 'echo not-json',
  好的: token => `echo '${item(token)}'`,
  過期: token => `echo '${item(token, 1000)}'`,
  卡住: () => "trap '' TERM; exec /bin/sleep 60",
};

for (const own of Object.keys(answer)) for (const first of ['沒有', '空的', '壞掉', '好的']) {
  test(`鑰匙圈兩筆登入：自己帳號那筆${own}、先回傳那筆${first}`, t => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'keychain-login-'));
    t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
    const bin = path.join(dir, 'security'), calls = path.join(dir, 'calls'), script = path.join(dir, 'read.js');
    fs.writeFileSync(bin, `#!/bin/sh
echo x >> "${calls}"
if [ "$4" = -a ]; then
  [ "$5" = "${user}" ] || exit 9
  ${answer[own]('dummy-own')}
else
  ${answer[first]('dummy-first')}
fi
`, {mode: 0o755});
    fs.writeFileSync(script, `const {execFileSync} = require('child_process');
${reader}
CLAUDE_SECURITY_BIN = ${JSON.stringify(bin)};
const startedAt = Date.now();
const login = readClaudeCliLogin();
console.log(JSON.stringify({token: login.accessToken, ms: Date.now() - startedAt}));`);
    const result = JSON.parse(execFileSync(process.execPath, [script], {encoding: 'utf8', timeout: RUN_TIMEOUT, env: {HOME: dir, PATH: '/usr/bin:/bin'}}));
    const ownWins = own === '好的' || own === '過期';
    // 卡住時不再查第二次，免得多等五秒。
    const expected = ownWins ? 'dummy-own' : own !== '卡住' && first === '好的' ? 'dummy-first' : '';
    assert.equal(result.token, expected);
    assert.ok(result.ms < 8000, `讀取花了 ${result.ms} 毫秒`);
    assert.equal(fs.readFileSync(calls, 'utf8').trim().split('\n').length, ownWins || own === '卡住' ? 1 : 2);
  });
}
