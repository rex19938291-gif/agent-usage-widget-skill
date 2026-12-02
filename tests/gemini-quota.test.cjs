// Gemini（Antigravity）額度：/usage 解析、快取、新鮮度、刷新間隔、鎖與逾時的離線測試。
// 全部用假的 agy 腳本，不連網、不讀任何真實登入資料。
// 安裝腳本路徑預設是本倉庫內的副本；要測正本可設 AGENT_USAGE_INSTALLER。
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {execFileSync, spawnSync} = require('node:child_process');

const installerPath = process.env.AGENT_USAGE_INSTALLER
  || path.join(__dirname, '../agent-usage-widget-skill/scripts/install-agent-usage-widget.sh');
const installer = fs.readFileSync(installerPath, 'utf8');
const source = installer.split("<<'NODE'\n")[1].split('\nNODE\n')[0];
const RUN_TIMEOUT = Number(process.env.USAGE_TEST_TIMEOUT_MS) || 15000;

// 與既有測試相同的離線替身：Claude／Codex 一律不碰真的登入、鑰匙圈或網路。
const OFFLINE_MOCKS = `
readClaudeLongLivedLogin = () => "";
readClaudeDesktopSession = () => ({});
readClaudeCliLogin = () => ({accessToken: "", expiresAt: null, hasProfileScope: false, hasRefresh: false});
resolveClaudeCliPath = () => null;
resolveCodexCliPath = () => null;
fetch = async () => { throw new Error("offline test forbids unexpected network"); };
`;

const iso = ms => new Date(ms).toISOString();
// 與真實 /usage 同形：週視窗故意放在 5 小時前面，id 也故意不照慣例，確保只看 window。
function usageOutput({gemini = true, five = 0.942, week = 0.978, fiveReset = Date.now() + 4 * 3600e3, weekReset = Date.now() + 6 * 86400e3, extraBuckets = []} = {}) {
  const groups = [];
  if (gemini) groups.push({name: 'Gemini Models', buckets: [
    {id: 'b', name: 'Weekly Limit Remaining', window: 'weekly', remaining_fraction: week, reset_time: iso(weekReset)},
    {id: 'a', name: 'Five Hour Limit Remaining', window: '5h', remaining_fraction: five, reset_time: iso(fiveReset)},
    ...extraBuckets,
  ]});
  groups.push({name: 'Claude and GPT models', buckets: [
    {id: '3p-weekly', window: 'weekly', remaining_fraction: 1, reset_time: '1970-01-01T00:00:00Z'},
    {id: '3p-5h', window: '5h', remaining_fraction: 1, reset_time: '1970-01-01T00:00:00Z'},
  ]});
  return JSON.stringify({conversation_id: '', status: 'SUCCESS', response: 'table text', num_turns: 0,
    usage: {total_tokens: 0}, command: {name: 'usage', data: {groups}}});
}

function fixture(t, injection = '') {
  const tmpRoot = path.join(__dirname, '../.test-tmp');
  fs.mkdirSync(tmpRoot, {recursive: true});
  const home = fs.mkdtempSync(path.join(tmpRoot, 'gemini-'));
  t.after(() => fs.rmSync(home, {recursive: true, force: true}));
  const install = path.join(home, '.agent-usage-widget');
  const cache = path.join(install, '.cache');
  fs.mkdirSync(cache, {recursive: true});
  const script = path.join(install, 'summary.js');
  fs.writeFileSync(script, source.replace('main().catch(', `${OFFLINE_MOCKS}\n${injection}\nmain().catch(`));
  // 假 agy：記錄被呼叫的參數、工作目錄與環境變數名稱，再照設定輸出或睡覺。
  const agy = path.join(home, 'fake-agy');
  const setAgy = ({output = usageOutput(), sleep = 0, exit = 0, stderr = ''} = {}) => {
    fs.writeFileSync(path.join(home, 'agy-stderr.txt'), stderr);
    fs.writeFileSync(path.join(home, 'agy-output.json'), output);
    fs.writeFileSync(agy, `#!/bin/bash
echo $$ >> "${home}/agy-pids"
echo "call" >> "${home}/agy-calls"
printf '%s\\n' "$@" > "${home}/agy-args"
pwd > "${home}/agy-cwd"
ls -A > "${home}/agy-cwd-listing"
env | cut -d= -f1 | sort > "${home}/agy-env"
echo "$PATH" > "${home}/agy-path"
open "https://example.invalid/should-not-open" >> "${home}/agy-open-result" 2>&1; echo "open-exit=$?" >> "${home}/agy-open-result"
cat "${home}/agy-stderr.txt" >&2
if [ ${sleep} -gt 0 ]; then sleep ${sleep} & echo $! > "${home}/agy-sleep-pid"; wait; fi
cat "${home}/agy-output.json"
exit ${exit}
`, {mode: 0o755});
  };
  setAgy();
  const env = (extra = {}) => ({
    HOME: home, PATH: '/usr/bin:/bin', AGY_BIN: agy,
    // 這些不應被轉送給 agy。
    OPENAI_API_KEY: 'sk-should-not-leak', ANTHROPIC_API_KEY: 'should-not-leak', HTTPS_PROXY: 'http://127.0.0.1:9',
    ...extra,
  });
  const run = (args = [], extraEnv = {}) => execFileSync(process.execPath, [script, '--quota-only', ...args],
    {env: env(extraEnv), encoding: 'utf8', timeout: RUN_TIMEOUT * 4});
  const cacheFile = path.join(cache, 'gemini-quota.json');
  const readCache = () => JSON.parse(fs.readFileSync(cacheFile, 'utf8'));
  const writeCache = data => fs.writeFileSync(cacheFile, JSON.stringify(data));
  const calls = () => { try { return fs.readFileSync(path.join(home, 'agy-calls'), 'utf8').trim().split('\n').filter(Boolean).length; } catch { return 0; } };
  return {home, install, cache, cacheFile, script, agy, setAgy, run, readCache, writeCache, calls};
}

// 只載入函式、不執行 main：給純函式做單元測試。
function loadFunctions(t) {
  const f = fixture(t);
  fs.writeFileSync(f.script, source.replace('main().catch(', `module.exports = {geminiRefreshReason, parseAgyUsage, buildGeminiView};\nif (false) main().catch(`));
  const saved = process.env.HOME;
  process.env.HOME = f.home;
  try { return require(f.script); } finally { process.env.HOME = saved; }
}

async function waitFor(check, ms = 15000) {
  const until = Date.now() + ms;
  while (Date.now() < until) { if (check()) return true; await new Promise(r => setTimeout(r, 100)); }
  return check();
}
const alive = pid => { try { process.kill(pid, 0); return true; } catch { return false; } };
const freshWindows = (at = Date.now()) => ({
  fiveHour: {remainingPercent: 55, resetsAt: Math.round(at / 1000) + 3600},
  week: {remainingPercent: 80, resetsAt: Math.round(at / 1000) + 86400},
});

test('parseAgyUsage：以 window 辨識兩個視窗，1970 視為未使用，缺 Gemini 組當失敗', t => {
  const {parseAgyUsage} = loadFunctions(t);
  const ok = parseAgyUsage(usageOutput());
  assert.equal(ok.gemini.fiveHour.remainingPercent, 94.2);
  assert.equal(ok.gemini.week.remainingPercent, 97.8);
  assert.ok(ok.gemini.week.resetsAt > ok.gemini.fiveHour.resetsAt, '週視窗沒有被順序搞混');
  const unusedFive = parseAgyUsage(usageOutput({fiveReset: 0}));
  assert.equal(unusedFive.gemini.fiveHour, null, '1970 重設時間＝未使用');
  assert.equal(unusedFive.gemini.week.remainingPercent, 97.8);
  assert.equal(parseAgyUsage(usageOutput({fiveReset: 0, weekReset: 0})).error, 'agy_no_gemini_windows');
  assert.equal(parseAgyUsage(usageOutput({gemini: false})).error, 'agy_no_gemini_group', 'Claude/GPT 組不能頂替');
  assert.equal(parseAgyUsage(usageOutput({five: 1.4, week: -0.1})).error, 'agy_no_gemini_windows');
  assert.equal(parseAgyUsage(usageOutput({extraBuckets: [{window: 'daily', remaining_fraction: 0.1, reset_time: iso(Date.now() + 1e6)}]})).gemini.fiveHour.remainingPercent, 94.2);
  assert.equal(parseAgyUsage('not json').error, 'agy_bad_output');
  assert.equal(parseAgyUsage(JSON.stringify({status: 'ERROR'})).error, 'agy_not_success');
  assert.equal(parseAgyUsage(JSON.stringify({status: 'SUCCESS', response: 'x'})).error, 'agy_bad_output');
});

test('geminiRefreshReason：背景每 10 分鐘、手動 60 秒、明確指令立即', t => {
  const {geminiRefreshReason: reason} = loadFunctions(t);
  const at = Date.now(), min = 60e3;
  const c = (observedAgo, attemptAgo) => ({
    observedAt: observedAgo === null ? undefined : iso(at - observedAgo),
    lastAttemptAt: attemptAgo === null ? undefined : at - attemptAgo,
  });
  assert.equal(reason({}, {at}), 'poll', '從沒查過就要查');
  assert.equal(reason(c(5 * min, 5 * min), {at}), null);
  assert.equal(reason(c(11 * min, 11 * min), {at}), 'poll');
  assert.equal(reason(c(30 * min, 5 * min), {at}), null, '失敗也算嘗試：10 分鐘內不重試');
  assert.equal(reason(c(2 * min, 2 * min), {at, manual: true}), 'manual');
  assert.equal(reason(c(2 * min, 30e3), {at, manual: true}), null, '手動最快 60 秒');
  assert.equal(reason(c(min, 1e3), {at, explicit: true}), 'explicit');
  assert.equal(reason(c(null, -5 * min), {at}), null, '未來的嘗試時間也算剛試過');
  assert.equal(reason({lastAttemptAt: 1e20}, {at}), 'poll', '無效時間當作沒有');
});

test('buildGeminiView：30 分鐘過期、各視窗重設已過即未知、壞掉的時間不拋錯', t => {
  const {buildGeminiView: view} = loadFunctions(t);
  const at = Date.now();
  const cache = (observedAgo, windows = freshWindows(at)) => ({observedAt: iso(at - observedAgo), windows});
  const fresh = view(cache(60e3), null, at);
  assert.equal(fresh.available, true);
  assert.equal(fresh.fiveHour.remainingPercent, 55);
  assert.equal(fresh.week.remainingPercent, 80);
  const old = view(cache(31 * 60e3), null, at);
  assert.equal(old.available, false);
  assert.equal(old.week.remainingPercent, null);
  assert.equal(old.error, 'stale_usage');
  const fivePassed = view(cache(60e3, {...freshWindows(at), fiveHour: {remainingPercent: 55, resetsAt: Math.round(at / 1000) - 1}}), null, at);
  assert.equal(fivePassed.fiveHour.remainingPercent, null, '重設時間過了不能假設回滿');
  assert.equal(fivePassed.week.remainingPercent, 80);
  assert.equal(view(cache(-60e3), null, at).available, false, '未來的觀測時間不算');
  assert.equal(view({}, null, at).error, 'gemini_no_data');
  const broken = view({lastAttemptAt: 1e20, observedAt: 'garbage', attemptState: 'queued', windows: freshWindows(at)}, null, at);
  assert.equal(broken.lastAttemptAt, null);
  assert.equal(broken.attemptState, 'abandoned');
});

test('--refresh-gemini：呼叫 /usage，只存百分比與時間、不轉送金鑰、在空目錄執行', t => {
  const f = fixture(t);
  f.writeCache({groups: {gemini: {remainingPercent: 1}}, response: 'old raw'});
  const data = JSON.parse(f.run(['--refresh-gemini']));
  assert.equal(data.gemini.installed, true);
  assert.equal(data.gemini.available, true);
  assert.equal(data.gemini.fiveHour.remainingPercent, 94.2);
  assert.equal(data.gemini.week.remainingPercent, 97.8);
  assert.equal(data.gemini.refresh, 'live');
  const cache = f.readCache();
  assert.deepEqual(Object.keys(cache.windows).sort(), ['fiveHour', 'week']);
  assert.equal(cache.attemptState, 'succeeded');
  assert.ok(!/response|Claude and GPT|buckets|groups/.test(JSON.stringify(cache)), '不存原始回覆，也不帶著舊欄位');
  const args = fs.readFileSync(path.join(f.home, 'agy-args'), 'utf8').trim().split('\n');
  assert.deepEqual(args, ['usage', '--json'], '用不開對話、不會跳登入頁的子指令');
  const agyPath = fs.readFileSync(path.join(f.home, 'agy-path'), 'utf8').trim().split(':');
  assert.equal(agyPath[0], path.join(f.cache, 'agy-no-browser'), 'PATH 最前面是擋瀏覽器的目錄');
  assert.equal(fs.readFileSync(path.join(f.home, 'agy-open-result'), 'utf8').trim(), 'open-exit=0', 'agy 呼叫 open 只會碰到不做事的替身');
  assert.equal(fs.readFileSync(path.join(f.cache, 'agy-no-browser', 'open'), 'utf8'), '#!/bin/sh\nexit 0\n');
  const env = fs.readFileSync(path.join(f.home, 'agy-env'), 'utf8').split('\n');
  for (const key of ['OPENAI_API_KEY', 'ANTHROPIC_API_KEY', 'HTTPS_PROXY', 'AGY_BIN']) assert.ok(!env.includes(key), `${key} 不應轉送`);
  const cwd = fs.readFileSync(path.join(f.home, 'agy-cwd'), 'utf8').trim();
  assert.ok(!cwd.startsWith(f.home), '不在快取或安裝目錄執行');
  assert.equal(fs.readFileSync(path.join(f.home, 'agy-cwd-listing'), 'utf8').trim(), '', '工作目錄是空的');
  assert.ok(!fs.existsSync(cwd), '暫存目錄用完就刪');
  assert.ok(!fs.existsSync(path.join(f.cache, 'gemini-quota.lock')), '鎖用完要放掉');
  assert.deepEqual(fs.readdirSync(f.cache).filter(n => n.includes('.tmp')), [], '沒有殘留暫存檔');
  const text = f.run(['--text']);
  assert.match(text, /Gemini 可用額度/);
  assert.match(text, /\n5 小時 94% 回復 100%：.+\n1 週 98% 回復 100%：/);
  assert.match(f.run(['--text', '--lang=en']), /Gemini quota left.*\n5 hours 94% .*\n1 week 98% /);
});

test('一般 60 秒循環只讀快取：10 分鐘內的快取不呼叫 agy', t => {
  const f = fixture(t);
  f.writeCache({observedAt: iso(Date.now() - 5 * 60e3), lastAttemptAt: Date.now() - 5 * 60e3, attemptState: 'succeeded', windows: freshWindows()});
  const data = JSON.parse(f.run(['--refresh']));
  assert.equal(data.gemini.fiveHour.remainingPercent, 55);
  assert.equal(data.gemini.refresh, null);
  assert.equal(f.calls(), 0);
});

test('背景刷新不等待 agy，有鎖、同時只跑一個；手動 60 秒內不重複', async t => {
  const f = fixture(t);
  f.setAgy({sleep: 3});
  f.writeCache({observedAt: iso(Date.now() - 11 * 60e3), lastAttemptAt: Date.now() - 11 * 60e3, attemptState: 'succeeded', windows: freshWindows()});
  const started = Date.now();
  const first = JSON.parse(f.run());
  assert.ok(Date.now() - started < 2500, '不等 agy 的 3 秒');
  assert.equal(first.gemini.refresh, 'started');
  assert.equal(first.gemini.fiveHour.remainingPercent, 55, '11 分鐘前的資料仍在 30 分鐘內可用');
  await waitFor(() => fs.existsSync(path.join(f.cache, 'gemini-quota.lock')));
  const lock = JSON.parse(fs.readFileSync(path.join(f.cache, 'gemini-quota.lock'), 'utf8'));
  assert.ok(Number.isInteger(lock.pid) && Number.isFinite(lock.startedAt), '鎖檔一出現就是完整內容');
  assert.ok(['running', null].includes(JSON.parse(f.run(['--manual'])).gemini.refresh), '剛排過，60 秒內手動不再開新的查詢');
  assert.ok(await waitFor(() => f.readCache().attemptState === 'succeeded'), '背景查詢完成');
  assert.equal(f.calls(), 1);
  assert.equal(JSON.parse(f.run()).gemini.week.remainingPercent, 97.8);
  assert.equal(f.calls(), 1, '剛查過不再查');
});

test('鎖被占用時：工作中的查詢不重複開；拿到鎖後若已被別次查詢取代就不再查', async t => {
  const f = fixture(t);
  f.setAgy({sleep: 2});
  // 先用前景查詢占住鎖
  const {spawn} = require('node:child_process');
  const holder = spawn(process.execPath, [f.script, '--quota-only', '--refresh-gemini'],
    {env: {HOME: f.home, PATH: '/usr/bin:/bin', AGY_BIN: f.agy}, stdio: 'ignore'});
  await waitFor(() => fs.existsSync(path.join(f.cache, 'gemini-quota.lock')));
  const during = JSON.parse(f.run(['--manual']));
  assert.ok(['running', null].includes(during.gemini.refresh));
  await new Promise(r => holder.on('exit', r));
  assert.equal(f.calls(), 1);
  // 排隊編號不符（已被別次取代）的工作程序：拿到鎖後放棄
  f.writeCache({...f.readCache(), attemptState: 'queued', queueId: 'someone-else'});
  execFileSync(process.execPath, [f.script, '--gemini-worker', '--gemini-reason=poll', '--gemini-queue=mine'],
    {env: {HOME: f.home, PATH: '/usr/bin:/bin', AGY_BIN: f.agy}, timeout: RUN_TIMEOUT});
  assert.equal(f.calls(), 1, '被取代的排隊不再查');
});

test('逾時：整組子程序被結束，失敗也記一次嘗試，舊的成功觀測保留', async t => {
  const f = fixture(t, 'GEMINI_TIMEOUT_MS = 1500;');
  f.setAgy({sleep: 30});
  const observedAt = iso(Date.now() - 60e3);
  f.writeCache({observedAt, lastAttemptAt: Date.now() - 60e3, attemptState: 'succeeded', windows: freshWindows()});
  const started = Date.now();
  const data = JSON.parse(f.run(['--refresh-gemini']));
  assert.ok(Date.now() - started < 12000, '逾時後很快結束');
  assert.equal(data.gemini.refresh, 'agy_timeout');
  assert.equal(data.gemini.lastError, 'agy_timeout');
  assert.equal(data.gemini.fiveHour.remainingPercent, 55, '舊觀測仍在 30 分鐘內');
  const cache = f.readCache();
  assert.equal(cache.attemptState, 'failed');
  assert.equal(cache.observedAt, observedAt);
  const pids = fs.readFileSync(path.join(f.home, 'agy-pids'), 'utf8').trim().split('\n').map(Number);
  const sleepPid = Number(fs.readFileSync(path.join(f.home, 'agy-sleep-pid'), 'utf8'));
  assert.ok(await waitFor(() => !pids.some(alive) && !alive(sleepPid), 5000), 'agy 與它的子程序都已結束');
  assert.match(f.run(['--text']), /Gemini 上次查詢失敗：agy_timeout/);
  assert.equal(JSON.parse(f.run(['--manual'])).gemini.refresh, null, '失敗後 60 秒內手動不重試');
});

test('未登入：記為 agy_not_signed_in，不存錯誤原文，文字報告請使用者登入並附上次成功時間', t => {
  const f = fixture(t);
  f.setAgy({output: '', exit: 1, stderr: 'Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\n'});
  const observedAt = iso(Date.now() - 40 * 60e3);
  f.writeCache({observedAt, lastAttemptAt: Date.now() - 11 * 60e3, attemptState: 'succeeded', windows: freshWindows()});
  const data = JSON.parse(f.run(['--refresh-gemini']));
  assert.equal(data.gemini.lastError, 'agy_not_signed_in');
  assert.equal(data.gemini.signedOut, true);
  assert.equal(data.gemini.available, false);
  assert.equal(data.gemini.fiveHour.remainingPercent, null, '超過 30 分鐘的舊數字不復活');
  assert.equal(data.gemini.observedAt, observedAt, '仍回報上次成功觀測時間');
  const cache = f.readCache();
  assert.equal(cache.attemptError, 'agy_not_signed_in');
  assert.ok(!/Please sign in/.test(JSON.stringify(cache)), '不存 agy 的錯誤原文');
  const text = f.run(['--text']);
  assert.match(text, /Antigravity 尚未登入/);
  assert.match(text, /Gemini 上次成功讀取：\d\d\/\d\d \d\d:\d\d/);
  f.setAgy({output: '', exit: 1, stderr: 'some other failure\n'});
  f.writeCache({...f.readCache(), lastAttemptAt: Date.now() - 11 * 60e3});
  assert.equal(JSON.parse(f.run(['--refresh-gemini'])).gemini.lastError, 'agy_exit_nonzero');
});

test('子指令的輸出沒有 command 包裝層也能解析', t => {
  const {parseAgyUsage} = loadFunctions(t);
  const groups = JSON.parse(usageOutput()).command.data.groups;
  assert.equal(parseAgyUsage(JSON.stringify({groups})).gemini.fiveHour.remainingPercent, 94.2);
  assert.equal(parseAgyUsage(JSON.stringify({data: {groups}})).gemini.week.remainingPercent, 97.8);
  assert.deepEqual(parseAgyUsage(JSON.stringify({status: 'ERROR', groups})), {error: 'agy_not_success'});
});

test('缺 Gemini 組：記為失敗，不覆蓋舊數字', t => {
  const f = fixture(t);
  f.setAgy({output: usageOutput({gemini: false})});
  const data = JSON.parse(f.run(['--refresh-gemini']));
  assert.equal(data.gemini.available, false);
  assert.equal(data.gemini.lastError, 'agy_no_gemini_group');
  assert.equal(f.readCache().windows, undefined);
});

test('快取裡的時間壞掉：Gemini 變未知，Claude／Codex 照常輸出', t => {
  const f = fixture(t);
  f.writeCache({lastAttemptAt: 1e20, observedAt: 8.64e15 + 1, attemptState: 'running', finishedAt: 'x', windows: {fiveHour: {remainingPercent: 'x', resetsAt: 1e20}}});
  f.setAgy({sleep: 0});
  const data = JSON.parse(f.run());
  assert.ok(data.claude && data.codex, 'Claude／Codex 照常在報告裡');
  assert.equal(data.gemini.installed, true);
  assert.match(f.run(['--text']), /Claude 可用額度[\s\S]*Codex|Codex 可用額度[\s\S]*Claude 可用額度/);
});

test('背景工作程序啟動失敗：直接記為失敗，不一直顯示查詢中', t => {
  // 讓背景工作程序的直譯器路徑不存在：spawn 會以錯誤事件失敗。
  const f = fixture(t, 'Object.defineProperty(process, "execPath", {value: "/nonexistent-node-binary"});');
  const data = JSON.parse(f.run());
  assert.equal(data.gemini.refresh, 'start_failed');
  const cache = f.readCache();
  assert.equal(cache.attemptState, 'failed');
  assert.equal(cache.attemptError, 'gemini_worker_start_failed');
  assert.match(f.run(['--text']), /Gemini 上次查詢失敗：gemini_worker_start_failed/);
  assert.ok(!/查詢中/.test(f.run(['--text'])));
});

test('找不到 agy：整個 Gemini 區塊不顯示、不報錯', t => {
  const f = fixture(t);
  const missing = {AGY_BIN: path.join(f.home, 'missing-agy')};
  assert.deepEqual(JSON.parse(f.run([], missing)).gemini, {installed: false});
  assert.ok(!/Gemini/.test(f.run(['--text'], missing)));
  assert.ok(!fs.existsSync(f.cacheFile));
});

test('遺棄的鎖（主人已死）會被清掉再查', t => {
  const f = fixture(t);
  const dead = spawnSync('/usr/bin/true').pid;
  fs.writeFileSync(path.join(f.cache, 'gemini-quota.lock'), JSON.stringify({pid: dead, startedAt: Date.now()}));
  assert.equal(JSON.parse(f.run(['--refresh-gemini'])).gemini.refresh, 'live');
  assert.equal(f.calls(), 1);
});
