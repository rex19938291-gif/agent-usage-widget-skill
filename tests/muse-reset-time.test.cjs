// Muse 設定頁只寫重設日期：換到下一週時要保留已知的重設時刻，重設日當天才不會整天沒有數字。
const {test} = require('node:test'), assert = require('node:assert/strict'), fs = require('node:fs'), os = require('node:os'), path = require('node:path'), {execFileSync} = require('node:child_process');
const load = () => process.env.SCRIPT ? fs.readFileSync(process.env.SCRIPT, 'utf8')
  : fs.readFileSync(path.join(__dirname, '../agent-usage-widget-skill/scripts/install-agent-usage-widget.sh'), 'utf8').split("<<'NODE'\n")[1].split('\nNODE\n')[0];
function run(body) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-reset-'));
  try {
    const f = path.join(home, 's.js');
    fs.writeFileSync(f, load().replace('const nowMs =', 'let nowMs =').replace('main().catch(', `main = async () => { process.stdout.write(JSON.stringify((() => { ${body} })())); };\nmain().catch(`));
    return JSON.parse(execFileSync(process.execPath, [f], {env: {HOME: home, PATH: '/usr/bin:/bin', TZ: 'Asia/Taipei'}, encoding: 'utf8', timeout: 15000}));
  } finally { fs.rmSync(home, {recursive: true, force: true}); }
}
const read = (prevDate, prevAt, month, day, at) => run(`
  const r = parseMuseSettingsTexts(["免費方案", "每週上限會於 ${month}月${day}日重設", "已使用 71%", "額外符元", "已使用 0%（剩餘 40 億個符元）"],
    {at: new Date(${JSON.stringify(at)}), previous: ${JSON.stringify(prevDate && {weekResetDate: prevDate, ...(prevAt ? {weekResetAt: prevAt} : {})})}});
  return {ok: r.ok, date: r.record?.weekResetDate, at: r.record?.weekResetAt ?? null};`);
const T = '14:41 +08:00';
for (let gap = -7; gap <= 35; gap++) test(`重設日相差 ${gap} 天`, () => {
  const prev = new Date(Date.UTC(2026, 11, 24 - gap)).toISOString().slice(0, 10);
  const r = read(prev, `${prev} ${T}`, 12, 24, '2026-12-23T20:52:00Z');
  assert.equal(r.ok, true); assert.equal(r.date, '2026-12-24');
  assert.equal(r.at, gap >= 0 && gap <= 28 && gap % 7 === 0 ? `2026-12-24 ${T}` : null);
});
test('跨年', () => assert.equal(read('2026-12-31', `2026-12-31 ${T}`, 1, 7, '2027-01-01T00:00:00Z').at, `2027-01-07 ${T}`));
test('沒有舊紀錄、舊紀錄沒時刻、時刻壞掉或日期對不上時，不自己編時刻', () => {
  for (const [d, a] of [[null, null], ['2026-12-17', null], ['2026-12-17', '2026-12-17 25:00 +08:00'], ['2026-12-17', `2026-12-16 ${T}`], ['bad', 'bad']])
    assert.equal(read(d, a, 12, 24, '2026-12-23T20:52:00Z').at, null);
});
test('重設日當天：時刻前有數字、時刻後未知', () => {
  const view = now => run(`nowMs = Date.parse(${JSON.stringify(now)}); fs.mkdirSync(INSTALL_DIR, {recursive: true});
    fs.writeFileSync(MUSE_DATA, JSON.stringify({observedAt: '2026-12-23T20:52:00Z', plan: 'x', weekUsedPercent: 71, weekResetDate: '2026-12-24', weekResetAt: '2026-12-24 ${T}', extraUsedPercent: 0, extraRemainingTokens: 4e9, source: MUSE_BUTTON_SOURCE}));
    const w = summarizeMuse().week; return {left: w.remainingPercent, future: w.resetsAt * 1000 > nowMs};`);
  assert.deepEqual(view('2026-12-24T06:40:59Z'), {left: 29, future: true});
  assert.deepEqual(view('2026-12-24T06:41:00Z'), {left: 29, future: false});
});
test('整條流程：上週的檔案按更新後，重設日當天在重設前有數字', () => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-flow-'));
  try {
    const dir = path.join(home, '.agent-usage-widget'), f = path.join(dir, 's.js'), data = path.join(dir, 'muse-usage.json');
    const env = {HOME: home, PATH: '/usr/bin:/bin', TZ: 'Asia/Taipei'};
    const day = n => new Date(Date.now() + 8 * 3600000 + n * 86400000).toISOString().slice(0, 10);
    fs.mkdirSync(dir); fs.writeFileSync(f, load());
    fs.writeFileSync(data, JSON.stringify({observedAt: new Date(Date.now() - 6 * 86400000).toISOString(), plan: '免費方案', weekUsedPercent: 9, weekResetDate: day(-7), weekResetAt: `${day(-7)} 23:59 +08:00`, extraUsedPercent: 0, extraRemainingTokens: 3e9, source: 'Muse 自動回報（report_usage）'}));
    const [, m, d] = day(0).split('-').map(Number);
    for (let i = 0; i < 2; i++) execFileSync(process.execPath, [f, '--set-muse-ax'], {env, encoding: 'utf8', timeout: 15000,
      input: JSON.stringify({texts: ['免費方案', `每週上限會於 ${m}月${d}日重設`, '已使用 71%', '額外符元', '已使用 0%（剩餘 40 億個符元）']})});
    const saved = JSON.parse(fs.readFileSync(data, 'utf8'));
    assert.equal(saved.weekUsedPercent, 71); assert.equal(saved.weekResetAt, `${day(0)} 23:59 +08:00`);
    fs.writeFileSync(f, load().replace('main().catch(', 'main = async () => { process.stdout.write(JSON.stringify(summarizeMuse())); };\nmain().catch('));
    const week = JSON.parse(execFileSync(process.execPath, [f], {env, encoding: 'utf8', timeout: 15000})).week;
    assert.equal(week.remainingPercent, 29); assert.equal(week.resetTime, '23:59');
    assert.equal(week.resetsAt, Date.parse(`${day(0)}T23:59:00+08:00`) / 1000);
  } finally { fs.rmSync(home, {recursive: true, force: true}); }
});
