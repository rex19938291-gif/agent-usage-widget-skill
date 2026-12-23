#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
unset CLAUDE_CODE_OAUTH_TOKEN

INSTALL_DIR="${AGENT_USAGE_WIDGET_DIR:-$HOME/.agent-usage-widget}"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.agentusage.widget.plist"
APP_LABEL="com.agentusage.widget"

mkdir -p "$INSTALL_DIR"/{App,Sources/AgentUsageWidget,scripts,build,.cache}
chmod 700 "$INSTALL_DIR" "$INSTALL_DIR/.cache"

cat > "$INSTALL_DIR/scripts/usage-summary.js" <<'NODE'
#!/usr/bin/env node

const fs = require("fs");
const path = require("path");
const readline = require("readline");
const crypto = require("crypto");
const { execFileSync, spawn } = require("child_process");

const HOME = process.env.HOME;
const INSTALL_DIR = process.env.AGENT_USAGE_WIDGET_DIR || path.join(HOME, ".agent-usage-widget");
const CLAUDE_ROOT = path.join(HOME, ".claude", "projects");
const CODEX_ROOT = path.join(HOME, ".codex", "sessions");
const CLAUDE_COOKIE_DB = path.join(HOME, "Library", "Application Support", "Claude", "Cookies");
const CODEX_AUTH = path.join(HOME, ".codex", "auth.json");
const CACHE_DIR = path.join(INSTALL_DIR, ".cache");
const CLAUDE_USAGE_CACHE = path.join(CACHE_DIR, "claude-usage-percentages.json");
const CODEX_USAGE_CACHE = path.join(CACHE_DIR, "codex-usage-percentages.json");
const MANUAL_REFRESH = process.argv.includes("--manual");
const FORCE_CLAUDE_REFRESH = MANUAL_REFRESH || process.argv.includes("--refresh-claude") || process.argv.includes("--refresh");
const QUOTA_ONLY = process.argv.includes("--quota-only");

// Affects --text rendering only. The JSON output stays language-neutral (raw percentages
// and epoch seconds) so the widget can localize it itself without re-running this script
// on every language change.
const LANG = (() => {
  const flag = process.argv.find((arg) => arg.startsWith("--lang="));
  const requested = (flag ? flag.slice("--lang=".length) : process.env.AGENT_USAGE_WIDGET_LANG || "")
    .toLowerCase();
  if (requested.startsWith("en")) return "en";
  if (requested.startsWith("zh")) return "zh";
  return "zh";
})();

const TEXT = {
  zh: {
    locale: "zh-TW",
    codexTitle: "Codex 可用額度",
    claudeTitle: "Claude 可用額度",
    geminiTitle: "Gemini 可用額度",
    geminiFailed: (error) => `Gemini 上次查詢失敗：${error}`,
    geminiSignedOut: "Gemini：Antigravity 尚未登入，請在終端機執行一次 agy 完成登入（小工具不會自動開登入頁）",
    geminiLastSuccess: (time) => `Gemini 上次成功讀取：${time}`,
    geminiQuerying: "（背景查詢中）",
    museTitle: "Muse 可用額度",
    museManual: (time) => `（手動紀錄 ${time}）`,
    museReported: (time) => `（Muse 回報 ${time}）`,
    museButton: (time) => `（按更新讀取 ${time}）`,
    museStale: "Muse：資料超過 36 小時沒更新。開著 Muse 按小工具的「更新」就會重讀；或看 Muse App 設定→一般→使用量後執行 usage-summary.js --set-muse",
    museWeek: (left, used, reset) => `1 週 剩 ${left}（已使用 ${used}）${reset}`,
    museWeekReset: (date) => `${date} 重設`,
    museWeekPassed: "已過重設日，數字未知",
    museExtra: (left, used, tokens) => `額外符元 剩 ${left}（已使用 ${used}，剩 ${tokens} 個符元，永不過期）`,
    museBadFile: (error) => `Muse 資料檔無法使用：${error}`,
    fiveHour: "5 小時",
    oneWeek: "1 週",
    noLimitOnPlan: "此方案無此限制",
    already100: "已是 100%",
    recovery: (when) => `回復 100%：${when}`,
    claudeReadFailed: (error) => `Claude 讀取失敗：${error}`,
    dataAge: (age) => `（${age}資料）`,
    minutesAgo: (n) => `${n} 分鐘前`,
    hoursAgo: (n) => `${n} 小時前`,
    daysAgo: (n) => `${n} 天前`,
  },
  en: {
    locale: "en-US",
    codexTitle: "Codex quota left",
    claudeTitle: "Claude quota left",
    geminiTitle: "Gemini quota left",
    geminiFailed: (error) => `Gemini last query failed: ${error}`,
    geminiSignedOut: "Gemini: Antigravity is signed out. Run agy once in a terminal to sign in (the widget never opens the sign-in page).",
    geminiLastSuccess: (time) => `Gemini last successful read: ${time}`,
    geminiQuerying: " (querying in background)",
    museTitle: "Muse quota left",
    museManual: (time) => ` (manual record ${time})`,
    museReported: (time) => ` (Muse report ${time})`,
    museButton: (time) => ` (read on refresh ${time})`,
    museStale: "Muse: data is over 36 hours old. Keep Muse open and press the widget's refresh button to read it again, or check Muse Settings > General > Usage and run usage-summary.js --set-muse.",
    museWeek: (left, used, reset) => `1 week ${left} left (${used} used) ${reset}`,
    museWeekReset: (date) => `resets ${date}`,
    museWeekPassed: "reset date passed, unknown",
    museExtra: (left, used, tokens) => `Extra tokens ${left} left (${used} used, ${tokens} tokens left, never expire)`,
    museBadFile: (error) => `Muse data file unusable: ${error}`,
    fiveHour: "5 hours",
    oneWeek: "1 week",
    noLimitOnPlan: "no such limit on this plan",
    already100: "already 100%",
    recovery: (when) => `back to 100%: ${when}`,
    claudeReadFailed: (error) => `Claude read failed: ${error}`,
    dataAge: (age) => ` (data from ${age})`,
    minutesAgo: (n) => `${n} min ago`,
    hoursAgo: (n) => `${n} h ago`,
    daysAgo: (n) => `${n} d ago`,
  },
};

const T = TEXT[LANG];

const now = new Date();
const nowMs = now.getTime();
const hourStartMs = nowMs - 60 * 60 * 1000;
const weekStartMs = startOfLocalWeek(now).getTime();
// Codex windows are rolling (5h / 7-day). Scan session files by an 8-day lookback
// so the newest rate-limit snapshot is found even after an idle gap or early in the
// local week, instead of being dropped by the narrower local-week-start filter.
const CODEX_SCAN_SINCE_MS = nowMs - 8 * 24 * 60 * 60 * 1000;

function startOfLocalWeek(date) {
  const d = new Date(date);
  d.setHours(0, 0, 0, 0);
  const day = d.getDay();
  d.setDate(d.getDate() + (day === 0 ? -6 : 1 - day));
  return d;
}

function emptyBucket() {
  return { total: 0, input: 0, cacheCreation: 0, cacheRead: 0, output: 0, reasoning: 0, events: 0 };
}

function number(value) {
  return Number.isFinite(value) ? value : 0;
}

function addUsage(bucket, usage) {
  const input = number(usage.input_tokens);
  const cacheCreation = number(usage.cache_creation_input_tokens);
  const cacheRead = number(usage.cache_read_input_tokens ?? usage.cached_input_tokens);
  const output = number(usage.output_tokens);
  const reasoning = number(usage.reasoning_output_tokens);
  bucket.total += number(usage.total_tokens) || input + cacheCreation + cacheRead + output;
  bucket.input += input;
  bucket.cacheCreation += cacheCreation;
  bucket.cacheRead += cacheRead;
  bucket.output += output;
  bucket.reasoning += reasoning;
  bucket.events += 1;
}

async function walkJsonlFiles(root, sinceMs) {
  const files = [];
  async function walk(dir) {
    let entries;
    try {
      entries = await fs.promises.readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        await walk(full);
      } else if (entry.isFile() && entry.name.endsWith(".jsonl")) {
        try {
          const stat = await fs.promises.stat(full);
          if (stat.mtimeMs + 5 * 60 * 1000 >= sinceMs) files.push(full);
        } catch {}
      }
    }
  }
  await walk(root);
  return files;
}

async function readJsonLines(file, onObject) {
  const stream = fs.createReadStream(file, { encoding: "utf8" });
  const rl = readline.createInterface({ input: stream, crlfDelay: Infinity });
  for await (const line of rl) {
    if (!line || line[0] !== "{") continue;
    try {
      await onObject(JSON.parse(line), file);
    } catch {}
  }
}

async function summarizeClaude() {
  const hour = emptyBucket();
  const week = emptyBucket();
  const [files, official] = await Promise.all([
    QUOTA_ONLY ? Promise.resolve([]) : walkJsonlFiles(CLAUDE_ROOT, weekStartMs),
    fetchClaudeOfficialUsage({ force: FORCE_CLAUDE_REFRESH }),
  ]);
  const seen = new Set();

  for (const file of files) {
    await readJsonLines(file, async (row) => {
      const usage = row?.message?.usage;
      const timestamp = Date.parse(row?.timestamp || "");
      if (!usage || !Number.isFinite(timestamp) || timestamp < weekStartMs) return;
      const dedupeKey = row?.message?.id ? `msg:${row.message.id}` : `${row.timestamp}:${JSON.stringify(usage)}`;
      if (seen.has(dedupeKey)) return;
      seen.add(dedupeKey);
      addUsage(week, usage);
      if (timestamp >= hourStartMs) addUsage(hour, usage);
    });
  }

  return { hour, week, official, filesScanned: files.length, dedupedEvents: seen.size };
}

const CLAUDE_POLL_MS = 10 * 60 * 1000;
// The weekly per-model window (e.g. Fable) only comes from a successful
// /api/oauth/usage answer in the same round; the messages-header fallback has no such
// field, so on any failure or skip it keeps the label only and the numbers are unknown.
// A 429 from /api/oauth/usage carries retry-after; obey it (capped) instead of asking
// again every poll, which only keeps the limiter engaged.
const CLAUDE_USAGE_RETRY_CAP_MS = 6 * 60 * 60 * 1000;
const CLAUDE_POLL_STATE = path.join(CACHE_DIR, "claude-oauth-poll.json");
let claudeCacheRejected = false;

function readClaudeLongLivedLogin() {
  try {
    return execFileSync("/bin/launchctl", ["getenv", "CLAUDE_CODE_OAUTH_TOKEN"],
      { encoding: "utf8", timeout: 2000, stdio: ["ignore", "pipe", "pipe"] }).trim();
  } catch { return ""; }
}

// The Claude Code CLI login (Keychain "Claude Code-credentials"). Long-lived
// setup-token logins lack the user:profile scope that /api/oauth/usage requires, so the
// per-model weekly window can only be read with this one. Held in memory only; never
// refreshed, written back, cached or printed here.
// External-command layer only (replaced in tests): a hard five-second cap, killed with
// SIGKILL so a stuck or prompt-blocked `security` cannot hold the refresh.
let CLAUDE_SECURITY_BIN = "/usr/bin/security";
// The Keychain can hold several items with this service name (seen 2026-12-24: a leftover
// one under account "unknown" without a usable login came back first). Ask for this macOS
// user's own item, and take whichever comes first only when that one is absent or empty.
function readClaudeKeychainRaw() {
  const read = account => execFileSync(CLAUDE_SECURITY_BIN,
    ["find-generic-password", "-s", "Claude Code-credentials", ...account, "-w"],
    { encoding: "utf8", timeout: 5000, killSignal: "SIGKILL", stdio: ["ignore", "pipe", "ignore"] }).trim();
  try {
    const own = read(["-a", require("os").userInfo().username]);
    if (JSON.parse(own)?.claudeAiOauth?.accessToken) return own;
  } catch (error) {
    if (error?.code === "ETIMEDOUT") throw error; // Do not wait another five seconds.
  }
  return read([]);
}

function readClaudeCliLogin() {
  const empty = { accessToken: "", expiresAt: null, hasProfileScope: false, hasRefresh: false };
  try {
    const raw = readClaudeKeychainRaw();
    const login = JSON.parse(raw)?.claudeAiOauth;
    if (!login || typeof login !== "object") return empty;
    const expiresAt = Number(login.expiresAt);
    return {
      accessToken: typeof login.accessToken === "string" ? login.accessToken : "",
      expiresAt: Number.isFinite(expiresAt) && expiresAt > 0 ? expiresAt : null,
      hasProfileScope: Array.isArray(login.scopes) && login.scopes.includes("user:profile"),
      hasRefresh: typeof login.refreshToken === "string" && login.refreshToken.length > 0,
    };
  } catch { return empty; }
}

function claudeCliLoginUsable(login) {
  return Boolean(login?.accessToken) && Number.isFinite(login.expiresAt) && login.expiresAt - 30000 > Date.now();
}

// The CLI renews its own login on its next API request, under its own cross-process
// lock, and writes it back to the Keychain. The widget only asks it to run once; it
// never touches the refresh value itself (that would bypass the CLI's lock).
const CLAUDE_CLI_RENEW_STATE = path.join(CACHE_DIR, "claude-cli-renew.json");
// Renewal only runs on a manual refresh (the background timer never passes --manual), so
// a 60-second cooldown matches the manual-refresh throttle and cannot make the timer
// spawn claude repeatedly. A longer cooldown locked the widget out for 10 minutes after
// one failed attempt (e.g. pressing refresh right after wake, before the network is up).
const CLAUDE_CLI_RENEW_COOLDOWN_MS = 60 * 1000;
let CLAUDE_CLI_RENEW_TIMEOUT_MS = 60 * 1000;
// No hooks, plugins, MCP servers or project files may run here. --safe-mode (2.1.309
// --help: hooks, plugins, MCP, CLAUDE.md and more disabled; auth works normally) plus the
// disableAllHooks setting, and the CLI runs in a fresh empty directory (see below).
const CLAUDE_CLI_RENEW_ARGS = ["-p", "ok", "--model", "haiku", "--safe-mode", "--settings", '{"disableAllHooks":true}',
  "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}', "--setting-sources", "local",
  "--disable-slash-commands", "--no-session-persistence"];

function resolveClaudeCliPath() {
  const usable = file => { try { fs.accessSync(file, fs.constants.X_OK); return fs.statSync(file).isFile(); } catch { return false; } };
  try {
    const recorded = fs.readFileSync(path.join(INSTALL_DIR, "claude-path"), "utf8").trim();
    if (path.isAbsolute(recorded) && usable(recorded)) return recorded;
  } catch {}
  // The recorded version directory disappears after a CLI self-update; follow the link again.
  try {
    const linked = fs.realpathSync(path.join(HOME, ".local/bin/claude"));
    if (usable(linked)) return linked;
  } catch {}
  return null;
}

function renewClaudeCliLogin(login) {
  if (!MANUAL_REFRESH || claudeCliLoginUsable(login) || !login?.hasRefresh) return false;
  let last = 0;
  try { last = Number(JSON.parse(fs.readFileSync(CLAUDE_CLI_RENEW_STATE, "utf8"))?.lastAttemptAt) || 0; } catch {}
  // A record from the "future" (clock moved back) also counts as recent.
  if (Math.abs(Date.now() - last) < CLAUDE_CLI_RENEW_COOLDOWN_MS) return false;
  const cli = resolveClaudeCliPath();
  if (!cli) return false;
  try {
    fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
    fs.writeFileSync(CLAUDE_CLI_RENEW_STATE, JSON.stringify({ lastAttemptAt: Date.now() }), { mode: 0o600 });
  } catch { return false; } // Without a cooldown record, do not risk repeated runs.
  // Minimal environment, built from scratch: the long-lived token and any API key are
  // never passed, so the CLI uses its own Keychain login.
  const env = { HOME, PATH: "/usr/bin:/bin", CLAUDE_CODE_SAFE_MODE: "1" };
  for (const key of ["USER", "LOGNAME", "TMPDIR"]) if (process.env[key]) env[key] = process.env[key];
  // A new empty directory each time: no project or local settings can be picked up.
  let cwd;
  try { cwd = fs.mkdtempSync(path.join(require("os").tmpdir(), "agent-usage-widget-renew-")); } catch { return false; }
  try {
    execFileSync(cli, CLAUDE_CLI_RENEW_ARGS, { env, cwd, timeout: CLAUDE_CLI_RENEW_TIMEOUT_MS,
      stdio: "ignore", killSignal: "SIGKILL" });
    return true;
  } catch { return false; }
  finally { try { fs.rmSync(cwd, { recursive: true, force: true }); } catch {} }
}

// Server labels are display text only: a bounded plain string, never an object.
const NEUTRAL_MODEL_LABEL = LANG === "en" ? "Model" : "模型";
function safeModelLabel(value) {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  // Line breaks and control characters would break the one-line row; reject them.
  if (/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(trimmed)) return null;
  return trimmed.length > 0 && trimmed.length <= 32 ? trimmed : null;
}

function scopedUnknown(cached) {
  return { usedPercent: null, resetsAt: null, label: safeModelLabel(cached?.weekScoped?.label) || NEUTRAL_MODEL_LABEL };
}

function normalizeClaudeOfficial(data, cached, source) {
  const limits = normalizeClaudeLimitsArray(data?.limits);
  let scoped = limits?.weekScoped;
  if (!scoped?.label) {
    const key = Object.keys(data || {}).find(key => key.startsWith("seven_day_") && data[key] && typeof data[key] === "object");
    scoped = key ? { ...normalizeClaudeLimit(data[key]), label: safeModelLabel(key.slice(10).replace(/^./, c => c.toUpperCase())) || NEUTRAL_MODEL_LABEL } : scopedUnknown(cached);
  }
  const fiveHour = limits?.fiveHour ?? normalizeClaudeLimit(data?.five_hour);
  const weekAll = limits?.weekAll ?? normalizeClaudeLimit(data?.seven_day);
  return { available: Number.isFinite(fiveHour.usedPercent) || Number.isFinite(weekAll.usedPercent),
    fetchedAt: new Date().toISOString(), source, fiveHour, weekAll, weekScoped: scoped };
}

function parseClaudeUsageHeaders(headers, cached) {
  const observedAt = Date.now();
  const window = name => {
    const utilization = headers.get(`anthropic-ratelimit-unified-${name}-utilization`);
    const reset = headers.get(`anthropic-ratelimit-unified-${name}-reset`);
    const fraction = utilization === null || utilization.trim() === "" ? NaN : Number(utilization);
    const seconds = reset === null || reset.trim() === "" ? NaN : Number(reset);
    const valid = Number.isFinite(fraction) && fraction >= 0 && fraction <= 1 &&
      Number.isFinite(seconds) && !isWindowExpired(seconds, observedAt);
    return { usedPercent: valid ? Math.round(fraction * 100) : null,
      resetsAt: valid ? seconds : null };
  };
  const fiveHour = window("5h"), weekAll = window("7d");
  return { available: Number.isFinite(fiveHour.usedPercent) || Number.isFinite(weekAll.usedPercent),
    fetchedAt: new Date(observedAt).toISOString(), source: "oauth_headers", fiveHour, weekAll, weekScoped: scopedUnknown(cached) };
}

function readClaudePollState() {
  try {
    const state = JSON.parse(fs.readFileSync(CLAUDE_POLL_STATE, "utf8"));
    return typeof state?.attemptId === "string" && state.attemptId.length > 0 &&
      ["in_progress", "succeeded", "failed"].includes(state.state) && Number.isFinite(state.startedAt) ? state : null;
  } catch { return null; }
}
function writeClaudePollState(state) {
  fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
  const tmp = `${CLAUDE_POLL_STATE}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(state), { mode: 0o600 });
  fs.renameSync(tmp, CLAUDE_POLL_STATE);
}

function withClaudePollLock(action) {
  const lock = `${CLAUDE_POLL_STATE}.lock`;
  try {
    fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
    try { fs.mkdirSync(lock); } catch {
      if (Date.now() - fs.statSync(lock).mtimeMs < CLAUDE_POLL_MS) return { busy: true };
      fs.rmdirSync(lock); fs.mkdirSync(lock);
    }
  } catch { return { busy: true }; }
  try { return action(); } finally { try { fs.rmdirSync(lock); } catch {} }
}

function matchingClaudeCache(state, cached) {
  // Conservatively show unknown throughout in_progress, even when a previous success
  // exists. A crash or failed terminal-state write must not revive that older value.
  return !claudeCacheRejected && state?.state === "succeeded" &&
    cached?.attemptId === state.attemptId && isUsableObservation(cached);
}

function readVerifiedClaudeCache() {
  const result = withClaudePollLock(() => {
    const state = readClaudePollState();
    const cached = readClaudeUsageCache({ maxAgeMs: Infinity });
    if (!matchingClaudeCache(state, cached)) return null;
    // Check replacement of the ACTUAL state file, not an unrelated small probe file.
    // Preserve the observation/attempt times. If this exact write path is broken,
    // a different process must also reject the old percentage.
    try { writeClaudePollState(state); return cached; } catch { return null; }
  });
  return result?.busy ? null : result;
}

function claudeCliUserAgent() {
  // Same shape as Claude Code's own requests; the version follows the installed CLI.
  try {
    const version = path.basename(fs.readlinkSync(path.join(HOME, ".local/bin/claude")));
    if (/^\d+\.\d+\.\d+$/.test(version)) return `claude-cli/${version} (external, cli)`;
  } catch {}
  return "claude-cli (external, cli)";
}

// retry-after is either delta-seconds or an HTTP date. Returns an epoch-ms deadline.
function parseRetryAfter(value, at = Date.now()) {
  if (typeof value !== "string" || value.trim() === "") return null;
  const text = value.trim();
  // Only non-negative integer seconds count as delta-seconds; anything else must be a date.
  const delay = /^\d+$/.test(text) ? Number(text) * 1000 : Date.parse(text) - at;
  if (!Number.isFinite(delay) || delay <= 0) return null;
  return at + Math.min(delay, CLAUDE_USAGE_RETRY_CAP_MS);
}

// A second, lock-free record of the 429 wait: one file per attempt and deadline,
// created exclusively ("wx") and never rewritten, so a slow process can never replace
// a later deadline written by another one. Readers take the latest unexpired record.
const CLAUDE_RETRY_DIR = path.join(CACHE_DIR, "claude-retry");
function readClaudeRetryMarker() {
  let latest = null;
  let names = [];
  try { names = fs.readdirSync(CLAUDE_RETRY_DIR); } catch { return null; }
  for (const name of names) {
    if (!name.endsWith(".json")) continue;
    const file = path.join(CLAUDE_RETRY_DIR, name);
    try {
      const value = JSON.parse(fs.readFileSync(file, "utf8"))?.usageRetryAt;
      if (!Number.isFinite(value)) continue;
      if (value <= Date.now()) { try { fs.unlinkSync(file); } catch {} continue; }
      if (latest === null || value > latest) latest = value;
    } catch { /* A file still being written or unreadable is skipped, never trusted. */ }
  }
  return latest;
}
function writeClaudeRetryMarker(attemptId, retryAt) {
  try {
    if (!Number.isFinite(retryAt) || !/^[A-Za-z0-9-]{1,80}$/.test(String(attemptId))) return false;
    fs.mkdirSync(CLAUDE_RETRY_DIR, { recursive: true, mode: 0o700 });
    const file = path.join(CLAUDE_RETRY_DIR, `${attemptId}-${Math.round(retryAt)}.json`);
    try {
      fs.writeFileSync(file, JSON.stringify({ usageRetryAt: retryAt }), { mode: 0o600, flag: "wx" });
    } catch (error) {
      // The same attempt already recorded this exact deadline.
      if (error?.code !== "EEXIST") throw error;
    }
    return true;
  } catch { return false; }
}

// Persist a 429 wait the moment it arrives. Two independent records: a per-attempt
// file, and the poll state under the usual ownership rule. Either one surviving
// protects the deadline; only when both fail does this return false, and the
// caller must then stop this round.
function persistClaudeRetryAt(attempt, retryAt) {
  if (!Number.isFinite(retryAt)) return true;
  attempt.usageRetryAt = Math.max(retryAt, Number.isFinite(attempt.usageRetryAt) ? attempt.usageRetryAt : 0);
  const recordSaved = writeClaudeRetryMarker(attempt.attemptId, attempt.usageRetryAt) === true;
  for (let i = 0; i < 20; i++) {
    const result = withClaudePollLock(() => {
      const current = readClaudePollState();
      // Superseded: this attempt no longer owns the state, so only the record counts.
      if (current?.attemptId !== attempt.attemptId || current.state !== "in_progress") return { ok: false };
      const keep = Number.isFinite(current.usageRetryAt) ? current.usageRetryAt : 0;
      try { writeClaudePollState({ ...current, usageRetryAt: Math.max(keep, attempt.usageRetryAt) }); return { ok: true }; }
      catch { return { ok: false }; }
    });
    if (!result?.busy) return recordSaved || result.ok === true;
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
  }
  return recordSaved;
}

class ClaudeRetryPersistError extends Error {}

async function fetchClaudeLongLivedUsage(cached, { usageRetryAt = null, skipUsage = false, onRetryAt = () => {} } = {}) {
  const credential = readClaudeLongLivedLogin();
  const userAgent = claudeCliUserAgent();
  let official;
  let usageError = null;
  let retryAt = Number.isFinite(usageRetryAt) && usageRetryAt > Date.now() ? usageRetryAt : null;
  if (!retryAt && !skipUsage) {
    // /api/oauth/usage needs the CLI login (user:profile); the long-lived one is refused.
    let login = readClaudeCliLogin();
    if (!claudeCliLoginUsable(login) && renewClaudeCliLogin(login)) login = readClaudeCliLogin();
    if (!login.accessToken) usageError = "cli_login_missing";
    else if (!claudeCliLoginUsable(login)) usageError = "cli_login_expired";
    else if (!login.hasProfileScope) usageError = "usage_scope_missing";
    else {
      try {
        const usage = await fetch("https://api.anthropic.com/api/oauth/usage", {
          headers: { authorization: `Bearer ${login.accessToken}`, "anthropic-beta": "oauth-2025-04-20",
            "user-agent": userAgent, "content-type": "application/json" },
          redirect: "error", signal: AbortSignal.timeout(8000),
        });
        if (usage.status === 200) official = normalizeClaudeOfficial(await usage.json(), cached, "oauth_usage");
        else {
          if (usage.status === 429) {
            retryAt = parseRetryAfter(usage.headers?.get?.("retry-after") ?? null);
            if (onRetryAt(retryAt) === false) {
              await usage.body?.cancel?.().catch?.(() => {});
              throw new ClaudeRetryPersistError();
            }
          }
          // A fixed code only; the response body is never kept.
          usageError = usage.status === 403 ? "usage_scope_missing" : `usage_http_${Number(usage.status) || 0}`;
          await usage.body?.cancel?.().catch?.(() => {});
        }
      } catch (error) {
        if (error instanceof ClaudeRetryPersistError) throw error;
        usageError ||= "usage_unavailable";
        /* Otherwise the independent messages request must still run. */
      }
    }
  }
  if (!official?.available && credential) {
    // An unavailable CLI login skipped the first request, leaving its eight seconds unused.
    const timeoutMs = usageError === "cli_login_missing" || usageError === "cli_login_expired" ? 16000 : 8000;
    try {
      const response = await fetch("https://api.anthropic.com/v1/messages", {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(timeoutMs),
        headers: { authorization: `Bearer ${credential}`, "anthropic-beta": "oauth-2025-04-20", "user-agent": userAgent,
          "anthropic-version": "2023-06-01", "content-type": "application/json" },
        body: JSON.stringify({ model: "claude-haiku-4-5", max_tokens: 1, messages: [{ role: "user", content: "hi" }] }),
      });
      official = parseClaudeUsageHeaders(response.headers, cached);
      await response.body?.cancel().catch(() => {});
    } catch { /* Never expose request context or login material. */ }
  }
  return { official: official?.available ? official : null, usageRetryAt: retryAt, usageError };
}

async function fetchClaudeCookieUsage(cached) {
  const session = readClaudeDesktopSession();
  if (!session.orgId || !session.cookieHeader) return { available: false, error: "missing_session" };
  const response = await fetch(`https://claude.ai/api/organizations/${encodeURIComponent(session.orgId)}/usage`, {
    signal: AbortSignal.timeout(8000), redirect: "error",
    headers: { accept: "application/json, text/plain, */*", cookie: session.cookieHeader,
      referer: "https://claude.ai/settings/usage", origin: "https://claude.ai",
      "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X) AgentUsageWidget" },
  });
  if (!response.ok) return { available: false, error: `http_${response.status}` };
  return normalizeClaudeOfficial(await response.json(), cached, "desktop_cookie");
}

function finishClaudeAttempt(attempt, official) {
  return withClaudePollLock(() => {
    const current = readClaudePollState();
    // Ownership, not wall-clock ordering, decides whether this result may commit.
    if (current?.attemptId !== attempt.attemptId || current.state !== "in_progress") {
      const cached = readClaudeUsageCache({ maxAgeMs: Infinity });
      return matchingClaudeCache(current, cached) ? { ...cached, cache: "cached" } : null;
    }
    try {
      if (official?.available) {
        const observed = { ...official, attemptId: attempt.attemptId };
        writeClaudeUsageCache(observed); // Must throw on replacement failure.
        writeClaudePollState({ ...attempt, state: "succeeded" });
        claudeCacheRejected = false;
        return { ...observed, cache: "live" };
      }
      writeClaudePollState({ ...attempt, state: "failed", error: official?.error || "live_unavailable" });
    } catch {
      // in_progress + any old/mismatched cache is always unknown, even if this fails.
      try { writeClaudePollState({ ...attempt, state: "failed", error: "cache_write_failed" }); } catch {}
    }
    claudeCacheRejected = true;
    return null;
  });
}

async function fetchClaudeOfficialUsage({ force = false } = {}) {
  const cached = readClaudeUsageCache({ maxAgeMs: Infinity });
  const unknown = error => ({ ...cached, available: false, cache: "stale", error,
    fiveHour: { usedPercent: null, resetsAt: null }, weekAll: { usedPercent: null, resetsAt: null },
    weekScoped: scopedUnknown(cached) });
  if (!force) {
    const verified = readVerifiedClaudeCache();
    return verified ? { ...verified, cache: "cached" } : unknown("stale_usage");
  }
  const claim = withClaudePollLock(() => {
    const state = readClaudePollState();
    const currentCache = readClaudeUsageCache({ maxAgeMs: Infinity });
    // Cookie-only observations retain their existing three-minute lifetime. They
    // may be refreshed sooner, while the long-lived requests keep their own cap.
    const longLivedInterval = MANUAL_REFRESH ? 60000 : CLAUDE_POLL_MS;
    // A manual click must not replace an active attempt. Only abandoned attempts
    // older than the existing ten-minute lease can be reclaimed.
    const cookieInterval = state?.state === "succeeded" && currentCache?.attemptId === state.attemptId &&
      currentCache.source === "desktop_cookie" ? 180000 : CLAUDE_POLL_MS;
    const interval = state?.state === "in_progress" ? CLAUDE_POLL_MS :
      (MANUAL_REFRESH ? 60000 : cookieInterval);
    // A future start is also throttled: clock rollback cannot bypass the cap.
    if (state && Date.now() - state.startedAt < interval) return { throttled: true, state };
    const skipLongLived = Number.isFinite(state?.longLivedStartedAt) && Date.now() - state.longLivedStartedAt < longLivedInterval;
    const attempt = { attemptId: `${process.pid}-${crypto.randomUUID()}`, state: "in_progress", startedAt: Date.now(),
      previousSuccessId: state?.state === "succeeded" ? state.attemptId : null,
      longLivedStartedAt: skipLongLived ? state.longLivedStartedAt : Date.now(),
      ...(() => {
        const fromState = Number.isFinite(state?.usageRetryAt) && state.usageRetryAt > Date.now() ? state.usageRetryAt : 0;
        const wait = Math.max(fromState, readClaudeRetryMarker() || 0);
        if (wait > 0) return { usageRetryAt: wait };
        // Taking over an abandoned attempt that left no deadline anywhere: it may have
        // received a 429 it could not record. Treat the wait as unknown and skip the
        // official usage endpoint (and the web-login source) for this one round.
        return state?.state === "in_progress" ? { waitUnknown: true } : {};
      })() };
    try { writeClaudePollState(attempt); } catch {
      claudeCacheRejected = true;
      // A failed atomic replacement can still permit in-place invalidation. Under
      // this lock it is safe; interrupted/invalid content also fails closed on read.
      try { fs.writeFileSync(CLAUDE_POLL_STATE, JSON.stringify({ ...attempt, state: "failed" }), { mode: 0o600 }); } catch {
        try { fs.truncateSync(CLAUDE_USAGE_CACHE, 0); } catch {
          try { fs.unlinkSync(CLAUDE_USAGE_CACHE); } catch {}
        }
      }
      return { failed: true };
    }
    return { attempt, skipLongLived };
  });
  if (claim.busy) return unknown("refresh_pending");
  if (claim.failed) return unknown("cache_write_failed");
  if (claim.throttled) {
    const verified = readVerifiedClaudeCache();
    return verified ? { ...verified, cache: "throttled" } : unknown(claim.state.state === "in_progress" ? "refresh_pending" : claim.state.error || "refresh_failed");
  }
  let official;
  if (!claim.skipLongLived) {
    try {
      const result = await fetchClaudeLongLivedUsage(cached, { usageRetryAt: claim.attempt.usageRetryAt,
        skipUsage: claim.attempt.waitUnknown === true,
        onRetryAt: retryAt => persistClaudeRetryAt(claim.attempt, retryAt) });
      official = result.official;
      if (result.usageError) claim.attempt.usageError = result.usageError;
      if (!Number.isFinite(result.usageRetryAt) && !(claim.attempt.usageRetryAt > Date.now())) delete claim.attempt.usageRetryAt;
    } catch (error) {
      if (error instanceof ClaudeRetryPersistError) {
        // The wait could not be recorded in the poll state: stop every further request
        // this round and leave the state in_progress until its lease runs out.
        claudeCacheRejected = true;
        return unknown("retry_persist_failed");
      }
    }
  }
  // While the official usage endpoint has asked us to wait, do not turn to the
  // claude.ai web-login source either.
  const waiting = claim.attempt.waitUnknown === true ||
    (Number.isFinite(claim.attempt.usageRetryAt) && claim.attempt.usageRetryAt > Date.now());
  if (!official?.available && !waiting) {
    try { official = await fetchClaudeCookieUsage(cached); } catch {}
  }
  const finished = finishClaudeAttempt(claim.attempt, official);
  return finished && !finished.busy ? finished : unknown(official?.error || "live_unavailable");
}

// Fallback Codex quota (second source, after the app-server). The local session logs only
// get written while the Codex CLI runs, so log-derived numbers can be a day stale.
async function fetchCodexOfficialUsage({ force = false } = {}) {
  if (!force) {
    const cached = readCodexUsageCache();
    if (cached) return { ...cached, cache: "cached" };
    return { available: false, error: "manual_refresh_required" };
  }

  try {
    const session = readCodexSession();
    if (!session.accessToken || !session.accountId) return { available: false, error: "missing_session" };

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 8000);
    let response;
    try {
      response = await fetch("https://chatgpt.com/backend-api/codex/usage", {
        signal: controller.signal, redirect: "manual",
        headers: {
          accept: "application/json",
          authorization: `Bearer ${session.accessToken}`,
          "chatgpt-account-id": session.accountId,
          originator: "codex_cli_rs",
          "user-agent": "AgentUsageWidget",
        },
      });
    } finally {
      clearTimeout(timer);
    }
    if (!response.ok) return { available: false, error: `http_${response.status}` };

    const official = normalizeCodexUsage(await response.json());
    if (official.available) writeCodexUsageCache(official);
    return { ...official, cache: "live" };
  } catch {
    // Fixed codes only: a raw error message may echo request context.
    const cached = readCodexUsageCache();
    if (cached) return { ...cached, cache: "stale", error: "live_unavailable" };
    return { available: false, error: "unavailable" };
  }
}

// Primary Codex source: the Codex CLI's own app-server (JSON-RPC, one message per line on
// stdio), the same channel the Codex apps use to read rate limits. Only percentages and
// times leave this function; the raw response is never stored or printed.
const CODEX_APP_SERVER_POLL_MS = 10 * 60 * 1000;
const CODEX_APP_SERVER_MANUAL_MS = 60 * 1000;
let CODEX_APP_SERVER_TIMEOUT_MS = 15 * 1000;
const CODEX_APP_SERVER_STATE = path.join(CACHE_DIR, "codex-app-server-poll.json");
const CODEX_APP_SERVER_MAX_OUTPUT = 4 * 1024 * 1024;

let CODEX_CLI_CANDIDATES = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", path.join(HOME, ".local/bin/codex")];
function resolveCodexCliPath() {
  const usable = file => { try { fs.accessSync(file, fs.constants.X_OK); return fs.statSync(file).isFile(); } catch { return false; } };
  try {
    const recorded = fs.readFileSync(path.join(INSTALL_DIR, "codex-path"), "utf8").trim();
    if (path.isAbsolute(recorded) && usable(recorded)) return recorded;
  } catch {}
  // launchd's PATH has no codex; try the usual install locations instead.
  for (const candidate of CODEX_CLI_CANDIDATES) {
    if (usable(candidate)) return candidate;
  }
  return null;
}

// Windows are classified by their length, never by slot: a weekly-only plan reports the
// weekly window as primary and secondary as null.
function normalizeCodexAppServerLimits(rateLimits) {
  let fiveHour = null;
  let week = null;
  for (const window of [rateLimits?.primary, rateLimits?.secondary]) {
    if (!window || typeof window !== "object") continue;
    const used = Number(window.usedPercent);
    const minutes = Number(window.windowDurationMins);
    if (typeof window.usedPercent !== "number" || !Number.isFinite(used) || used < 0 || used > 100) continue;
    if (!Number.isFinite(minutes) || minutes <= 0) continue;
    const entry = { usedPercent: used, resetsAt: finiteOrNull(window.resetsAt) };
    if (minutes <= 360) fiveHour = entry;
    else if (minutes >= 4320) week = entry;
  }
  return { available: Boolean(fiveHour || week), source: "app_server", fetchedAt: new Date().toISOString(), fiveHour, week };
}

function readCodexAppServerState() {
  try { return Number(JSON.parse(fs.readFileSync(CODEX_APP_SERVER_STATE, "utf8"))?.lastAttemptAt) || 0; } catch { return 0; }
}

function runCodexAppServer(cli) {
  return new Promise(resolve => {
    const env = { HOME, PATH: [path.dirname(cli), path.dirname(process.execPath), "/usr/bin", "/bin"].join(":") };
    for (const key of ["USER", "LOGNAME", "TMPDIR", "CODEX_HOME"]) if (process.env[key]) env[key] = process.env[key];
    let cwd;
    try { cwd = fs.mkdtempSync(path.join(require("os").tmpdir(), "agent-usage-widget-codex-")); }
    catch { return resolve({ error: "codex_app_server_failed" }); }
    let child;
    let settled = false;
    let result = null;
    let buffer = "";
    let received = 0;
    const cleanupDir = () => { try { fs.rmSync(cwd, { recursive: true, force: true }); } catch {} };
    // The child leads its own process group, so killing the group also takes any helper
    // processes it started with it.
    const killGroup = () => {
      if (!child?.pid) return;
      try { process.kill(-child.pid, "SIGKILL"); } catch { try { child.kill("SIGKILL"); } catch {} }
    };
    let finalTimer = null;
    let closed = false;
    let resolved = false;
    const done = () => {
      if (resolved) return;
      resolved = true;
      clearTimeout(timer);
      clearTimeout(finalTimer);
      cleanupDir();
      resolve(result);
    };
    const finish = value => {
      if (settled) return;
      settled = true;
      result = value;
      killGroup();
      // Resolve once the child has been reaped ("close"), so no zombie is left; a bounded
      // wait guards against a child that somehow never reports back.
      if (closed) return done();
      finalTimer = setTimeout(done, 3000);
    };
    const timer = setTimeout(() => finish({ error: "codex_app_server_timeout" }), CODEX_APP_SERVER_TIMEOUT_MS);
    const send = message => { try { child.stdin.write(`${JSON.stringify(message)}\n`); } catch {} };
    try {
      child = spawn(cli, ["app-server"], { cwd, env, stdio: ["pipe", "pipe", "ignore"], detached: true });
    } catch {
      clearTimeout(timer);
      cleanupDir();
      return resolve({ error: "codex_app_server_failed" });
    }
    // "close" (not "exit") so every line already written is processed first.
    child.once("close", () => {
      closed = true;
      if (settled) done(); else finish({ error: "codex_app_server_exited" });
    });
    child.on("error", () => finish({ error: "codex_app_server_failed" }));
    child.stdin.on("error", () => {});
    child.stdout.on("data", chunk => {
      received += chunk.length;
      if (received > CODEX_APP_SERVER_MAX_OUTPUT) return finish({ error: "codex_app_server_bad_output" });
      buffer += chunk.toString("utf8");
      let newline;
      while (!settled && (newline = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        let message;
        try { message = JSON.parse(line); } catch { continue; }
        // Notifications and anything else without our ids are ignored.
        if (!message || typeof message !== "object") continue;
        if (message.id === 1) {
          if (message.error || !message.result) return finish({ error: "codex_app_server_init_failed" });
          send({ id: 2, method: "account/rateLimits/read", params: {} });
        } else if (message.id === 2) {
          const rateLimits = message.result?.rateLimits;
          if (message.error || !rateLimits || typeof rateLimits !== "object") return finish({ error: "codex_app_server_bad_output" });
          return finish({ rateLimits });
        }
      }
    });
    send({ id: 1, method: "initialize", params: { clientInfo: { name: "agent-usage-widget", version: "1.0" } } });
  });
}

// Background refreshes ask the app-server at most once per ten minutes (counting failures);
// the refresh button at most once per minute. A failure never revives an older number:
// the caller falls through to the next source instead.
async function fetchCodexAppServerUsage({ manual = false } = {}) {
  const cached = readCodexUsageCache();
  const cachedAge = cached ? Date.now() - Date.parse(cached.fetchedAt || "") : NaN;
  const cacheFresh = cached?.source === "app_server" && Number.isFinite(cachedAge) && cachedAge >= -5000 && cachedAge < CODEX_APP_SERVER_POLL_MS;
  // A record from the "future" (clock moved back) also counts as recent.
  const sinceAttempt = Math.abs(Date.now() - readCodexAppServerState());
  if (!manual && cacheFresh) return { ...cached, cache: "cached" };
  if (sinceAttempt < (manual ? CODEX_APP_SERVER_MANUAL_MS : CODEX_APP_SERVER_POLL_MS)) {
    return cacheFresh ? { ...cached, cache: "cached" } : { available: false, error: "codex_app_server_throttled" };
  }
  const cli = resolveCodexCliPath();
  if (!cli) return { available: false, error: "codex_cli_missing" };
  try {
    fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
    fs.writeFileSync(CODEX_APP_SERVER_STATE, JSON.stringify({ lastAttemptAt: Date.now() }), { mode: 0o600 });
  } catch { return { available: false, error: "codex_app_server_state_unwritable" }; }
  const answer = await runCodexAppServer(cli);
  if (!answer?.rateLimits) return { available: false, error: answer?.error || "codex_app_server_failed" };
  const official = normalizeCodexAppServerLimits(answer.rateLimits);
  if (!official.available) return { available: false, error: "codex_app_server_no_windows" };
  writeCodexUsageCache(official);
  return { ...official, cache: "live" };
}

// The OAuth material the Codex CLI itself uses. Held in memory only: never cached, logged,
// or written back to disk — only the resulting percentages are cached.
function readCodexSession() {
  try {
    const auth = JSON.parse(fs.readFileSync(CODEX_AUTH, "utf8"));
    return {
      accessToken: auth?.tokens?.access_token || "",
      accountId: auth?.tokens?.account_id || "",
    };
  } catch {
    return { accessToken: "", accountId: "" };
  }
}

// Windows are NOT in fixed slots: on a plan with no 5-hour limit, primary_window IS the
// weekly one and secondary_window is null. Classify by limit_window_seconds, exactly as
// the log parser classifies by window_minutes.
function normalizeCodexUsage(data) {
  const windows = [data?.rate_limit?.primary_window, data?.rate_limit?.secondary_window];
  let fiveHour = null;
  let week = null;
  for (const window of windows) {
    if (!window || !Number.isFinite(window.used_percent)) continue;
    const seconds = Number(window.limit_window_seconds);
    if (!Number.isFinite(seconds)) continue;
    const entry = { usedPercent: window.used_percent, resetsAt: finiteOrNull(window.reset_at) };
    if (seconds <= 6 * 3600) fiveHour = entry;
    else if (seconds >= 3 * 86400) week = entry;
  }
  return {
    available: Boolean(fiveHour || week),
    fetchedAt: new Date().toISOString(),
    fiveHour,
    week,
  };
}

function readCodexUsageCache() {
  try {
    const cached = JSON.parse(fs.readFileSync(CODEX_USAGE_CACHE, "utf8"));
    if (!cached || cached.available !== true) return null;
    return {
      available: true,
      fetchedAt: typeof cached.fetchedAt === "string" ? cached.fetchedAt : null,
      source: cached.source,
      fiveHour: cached.fiveHour || null,
      week: cached.week || null,
    };
  } catch {
    return null;
  }
}

function writeCodexUsageCache(official) {
  try {
    fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
    const tmp = `${CODEX_USAGE_CACHE}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, `${JSON.stringify(official, null, 2)}\n`, { mode: 0o600 });
    fs.renameSync(tmp, CODEX_USAGE_CACHE);
  } catch {}
}

function readClaudeDesktopSession() {
  if (!fs.existsSync(CLAUDE_COOKIE_DB)) return { orgId: "", cookieHeader: "" };
  const password = execFileSync("security", ["find-generic-password", "-s", "Claude Safe Storage", "-w"], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  }).trim();
  if (!password) return { orgId: "", cookieHeader: "" };

  const query =
    "select host_key||char(9)||name||char(9)||value||char(9)||hex(encrypted_value) " +
    "from cookies where host_key in ('.claude.ai','claude.ai') order by host_key,name;";
  const rows = execFileSync("sqlite3", [CLAUDE_COOKIE_DB, query], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  }).trim().split("\n").filter(Boolean);

  const pairs = [];
  let orgId = "";
  for (const line of rows) {
    const [host, name, plainValue, encryptedHex] = line.split("\t");
    let value = plainValue || "";
    if (!value && encryptedHex) value = decryptChromiumCookie(host, encryptedHex, password);
    if (!isSafeCookieValue(value)) continue;
    pairs.push(`${name}=${value}`);
    if (host === ".claude.ai" && name === "lastActiveOrg") orgId = value;
  }
  return { orgId, cookieHeader: pairs.join("; ") };
}

function decryptChromiumCookie(host, encryptedHex, password) {
  const encrypted = Buffer.from(encryptedHex, "hex");
  if (!encrypted.subarray(0, 3).equals(Buffer.from("v10"))) return "";
  const key = crypto.pbkdf2Sync(password, "saltysalt", 1003, 16, "sha1");
  const iv = Buffer.alloc(16, 0x20);
  const decipher = crypto.createDecipheriv("aes-128-cbc", key, iv);
  let decrypted = Buffer.concat([decipher.update(encrypted.subarray(3)), decipher.final()]);
  const digest = crypto.createHash("sha256").update(host).digest();
  if (decrypted.length > digest.length && decrypted.subarray(0, digest.length).equals(digest)) {
    decrypted = decrypted.subarray(digest.length);
  }
  return decrypted.toString("utf8");
}

function isSafeCookieValue(value) {
  return typeof value === "string" && value.length > 0 && !/[\r\n;]/.test(value);
}

function normalizeClaudeLimit(limit, at = Date.now()) {
  if (!limit || typeof limit !== "object") return { usedPercent: null, resetsAt: null };
  let usedPercent = finiteOrNull(limit.utilization ?? limit.used_percentage ?? limit.usedPercent);
  let resetsAt = parseReset(limit.resets_at ?? limit.resetsAt);
  // Without a valid future reset, even a cached zero cannot describe this window.
  if (!Number.isFinite(resetsAt) || isWindowExpired(resetsAt, at)) {
    usedPercent = null;
    resetsAt = null;
  }
  return { usedPercent, resetsAt };
}

// The usage API's `limits` array is the source the Claude UI itself renders: one entry
// per window, each tagged by `kind`, with the scoped weekly window naming its model in
// `scope.model.display_name` (e.g. "Fable"). Returns null when absent so the caller can
// fall back to the legacy flat fields.
function normalizeClaudeLimitsArray(limits) {
  if (!Array.isArray(limits) || limits.length === 0) return null;
  const pick = (kind) => limits.find((entry) => entry && entry.kind === kind) || null;
  const toLimit = (entry) => normalizeClaudeLimit(entry ? { utilization: entry.percent, resets_at: entry.resets_at } : null);
  const session = pick("session");
  const weeklyAll = pick("weekly_all");
  // Several per-model rows may be listed: take the first one that is usable (a percent
  // and a future reset), falling back to the first row so its label is still known.
  const scopedRows = limits.filter((entry) => entry && entry.kind === "weekly_scoped");
  const usable = (entry) => { const value = toLimit(entry).usedPercent; return Number.isFinite(value) && value >= 0 && value <= 100; };
  const scoped = scopedRows.find(usable) || scopedRows[0] || null;
  if (!session && !weeklyAll && !scoped) return null;
  return {
    fiveHour: toLimit(session),
    weekAll: toLimit(weeklyAll),
    weekScoped: { ...(scoped && usable(scoped) ? toLimit(scoped) : { usedPercent: null, resetsAt: null }),
      label: scoped ? (safeModelLabel(scoped.scope?.model?.display_name) || NEUTRAL_MODEL_LABEL) : null },
  };
}

function isWindowExpired(resetsAtSeconds, at) {
  return Number.isFinite(resetsAtSeconds) && resetsAtSeconds * 1000 <= at;
}

function pickClaudeWindow(data, exactKey, keyword) {
  if (!data || typeof data !== "object") return null;
  if (data[exactKey] && typeof data[exactKey] === "object") return data[exactKey];
  for (const key of Object.keys(data)) {
    if (key.toLowerCase().includes(keyword) && data[key] && typeof data[key] === "object") {
      return data[key];
    }
  }
  return null;
}

// Crossing a reset does not reveal usage in the new window.
function applyWindowExpiry(window, at = Date.now()) {
  if (!window || typeof window !== "object") return window;
  if (Number.isFinite(window.resets_at) && !isWindowExpired(window.resets_at, at)) return window;
  return { ...window, used_percent: null, resets_at: null };
}

// Share this rule across the widget, text reports and machine-readable consumers.
// A newly generated report must never make an old vendor observation look current.
function isUsableObservation(official, at = Date.now()) {
  const age = at - Date.parse(official?.fetchedAt || "");
  if (!Number.isFinite(age) || age < -5000) return false;
  if (official.source === "session_record") return age <= 2 * 86400000;
  if (official.source === "app_server") return age <= CODEX_APP_SERVER_POLL_MS;
  return age <= (official.source?.startsWith("oauth_") ? CLAUDE_POLL_MS : 180000);
}

function enforceFreshUsage(summary, at) {
  for (const vendor of ["claude", "codex"]) {
    const official = summary[vendor]?.official;
    if (!official) continue;
    for (const key of ["fiveHour", "week", "weekAll", "weekScoped", "weekSonnet"]) {
      if (official[key]) official[key] = { ...official[key], ...normalizeClaudeLimit(official[key], at) };
    }
    if (official.available && !official.error && official.cache !== "stale" && isUsableObservation(official, at)) continue;
    official.available = false;
    official.error ||= "stale_usage";
    for (const key of ["fiveHour", "week", "weekAll", "weekScoped", "weekSonnet"]) {
      if (official[key]) official[key] = { ...official[key], usedPercent: null, resetsAt: null };
    }
  }
  for (const key of ["primary", "secondary"]) {
    const window = summary.codex?.rateLimits?.[key];
    if (!window) continue;
    summary.codex.rateLimits[key] = summary.codex.official?.available
      ? applyWindowExpiry(window, at)
      : { ...window, used_percent: null, resets_at: null };
  }
  return summary;
}

function formatAge(ms) {
  const minutes = Math.round(ms / 60000);
  if (minutes < 60) return T.minutesAgo(minutes);
  const hours = Math.round(minutes / 60);
  if (hours < 48) return T.hoursAgo(hours);
  return T.daysAgo(Math.round(hours / 24));
}

function finiteOrNull(value) {
  return Number.isFinite(value) ? value : null;
}

function parseReset(value) {
  if (Number.isFinite(value)) return value > 10_000_000_000 ? value / 1000 : value;
  if (typeof value === "string") {
    const parsed = Date.parse(value);
    return Number.isFinite(parsed) ? parsed / 1000 : null;
  }
  if (value && typeof value === "object") {
    for (const key of ["seconds", "_seconds", "epoch_seconds", "epochSeconds"]) {
      if (Number.isFinite(value[key])) return value[key];
    }
  }
  return null;
}

function readClaudeUsageCache({ maxAgeMs }) {
  try {
    const at = Date.now();
    const stat = fs.statSync(CLAUDE_USAGE_CACHE);
    if (at - stat.mtimeMs > maxAgeMs) return null;
    const cached = JSON.parse(fs.readFileSync(CLAUDE_USAGE_CACHE, "utf8"));
    if (!cached || cached.available !== true) return null;
    // weekSonnet is the pre-`limits` cache shape; keep reading it so an existing cache
    // written by an older install still renders instead of showing n/a.
    const scoped = cached.weekScoped || cached.weekSonnet || null;
    // Header observations never carry a per-model window. An older version could merge
    // a carried one into them, so such numbers are dropped on read; a per-model
    // observation time of its own must also be present and within ten minutes.
    let scopedLimit = normalizeClaudeLimit(scoped, at);
    const scopedAge = scoped && "fetchedAt" in scoped ? at - Date.parse(scoped.fetchedAt || "") : 0;
    if (cached.source === "oauth_headers" || !Number.isFinite(scopedAge) || scopedAge < -5000 || scopedAge > CLAUDE_POLL_MS) {
      scopedLimit = { usedPercent: null, resetsAt: null };
    }
    return {
      available: true,
      fetchedAt: typeof cached.fetchedAt === "string" ? cached.fetchedAt : null,
      source: cached.source,
      attemptId: cached.attemptId,
      fiveHour: normalizeClaudeLimit(cached.fiveHour, at),
      weekAll: normalizeClaudeLimit(cached.weekAll, at),
      weekScoped: { ...scopedLimit, label: safeModelLabel(scoped?.label) || (cached.weekSonnet ? "Sonnet" : null) },
    };
  } catch {
    return null;
  }
}

function writeClaudeUsageCache(official) {
  fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
  const tmp = `${CLAUDE_USAGE_CACHE}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify(official, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(tmp, CLAUDE_USAGE_CACHE);
}

function recentCodexFiles() {
  const files = [];
  let count = 0, overflow = false;
  const visit = dir => {
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      if (overflow) return;
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) visit(file);
      else if (entry.isFile() && /^rollout-.*\.jsonl$/.test(entry.name)) {
        if (++count > 5000) { overflow = true; return; }
        try {
          const stat = fs.statSync(file);
          if (nowMs - stat.mtimeMs <= 2 * 86400000) files.push({ file, mtime: stat.mtimeMs });
        } catch {}
      }
    }
  };
  visit(CODEX_ROOT);
  if (overflow) {
    // Bounded metadata fallback: above 5000 rollout files, only creation directories
    // from the last 30 calendar days are inspected. Older resumed sessions may be
    // unavailable in this exceptional case. No file contents are read here.
    files.length = 0;
    for (let offset = 0; offset < 30; offset++) {
      const day = new Date(nowMs); day.setDate(day.getDate() - offset);
      const dir = path.join(CODEX_ROOT, String(day.getFullYear()), String(day.getMonth() + 1).padStart(2, "0"), String(day.getDate()).padStart(2, "0"));
      try {
        for (const name of fs.readdirSync(dir)) {
          if (!/^rollout-.*\.jsonl$/.test(name)) continue;
          const file = path.join(dir, name);
          try {
            const stat = fs.statSync(file);
            if (stat.isFile() && nowMs - stat.mtimeMs <= 2 * 86400000) files.push({ file, mtime: stat.mtimeMs });
          } catch {}
        }
      } catch {}
    }
  }
  return files.sort((a,b) => b.mtime - a.mtime).slice(0,5).map(entry => entry.file);
}

function lastCodexRateLimitEvent(file) {
  let fd;
  try {
    fd = fs.openSync(file, "r");
    let position = fs.fstatSync(fd).size, carry = Buffer.alloc(0);
    // Decode only complete lines: a multibyte character may straddle read boundaries.
    while (position > 0) {
      const length = Math.min(position, 65536); position -= length;
      const block = Buffer.alloc(length); fs.readSync(fd, block, 0, length, position);
      const data = Buffer.concat([block, carry]);
      let end = data.length;
      for (let i = data.length - 1; i >= 0; i--) {
        if (data[i] !== 10) continue;
        const line = data.subarray(i + 1, end).toString("utf8"); end = i;
        const event = parseCodexRateLimitEvent(line);
        if (event) return event;
      }
      carry = data.subarray(0, end);
    }
    return parseCodexRateLimitEvent(carry.toString("utf8"));
  } catch { return null; } finally { if (fd !== undefined) fs.closeSync(fd); }
}

function parseCodexRateLimitEvent(line) {
  try {
    const at = Date.now();
    const row = JSON.parse(line), ts = Date.parse(row.timestamp || "");
    if (row?.payload?.type !== "token_count" || !row.payload.rate_limits || !Number.isFinite(ts) || ts > at + 5000 || ts < at - 2*86400000) return null;
    const windows = [row.payload.rate_limits.primary, row.payload.rate_limits.secondary].map(classifyCodexWindow).filter(Boolean);
    if (!windows.length) return null;
    const toLimit = kind => {
      const w = windows.find(w => w.kind === kind);
      if (!w) return null;
      return Number.isFinite(w.resets_at) ? normalizeClaudeLimit({ usedPercent: w.used_percent, resetsAt: w.resets_at }, at) : { usedPercent: null, resetsAt: null };
    };
    return { available: true, source: "session_record", fetchedAt: new Date(ts).toISOString(), fiveHour: toLimit("five"), week: toLimit("week") };
  } catch { return null; }
}

function chooseCodexObservation(official, recorded) {
  const at = Date.now();
  const candidates = [official, recorded].filter(value => value?.available && !value.error && value.cache !== "stale" && isUsableObservation(value, at));
  return candidates.sort((a,b) => Date.parse(b.fetchedAt) - Date.parse(a.fetchedAt))[0] || official;
}

async function summarizeCodex() {
  const hour = emptyBucket(), week = emptyBucket();
  const force = process.argv.includes("--refresh") || process.argv.includes("--refresh-codex");
  // Order: app-server, then the direct HTTP endpoint, then the session records below.
  let live = force ? await fetchCodexAppServerUsage({ manual: MANUAL_REFRESH }) : null;
  if (!live?.available) {
    const http = await fetchCodexOfficialUsage({ force });
    if (http.available || !live) live = http;
  }
  const files = recentCodexFiles();
  const records = files.map(lastCodexRateLimitEvent).filter(Boolean).sort((a,b) => Date.parse(b.fetchedAt) - Date.parse(a.fetchedAt));
  const official = chooseCodexObservation(live, records[0]);
  return { hour, week, latestAt: Date.parse(official?.fetchedAt) || 0, official,
    rateLimits: buildCodexRateLimits(null, null, official), filesScanned: files.length };
}

function classifyCodexWindow(window) {
  if (!window || typeof window !== "object") return null;
  const used = window.used_percent;
  if (!Number.isFinite(used)) return null;
  const wm = Number(window.window_minutes);
  if (!Number.isFinite(wm) || wm <= 0) return null;
  if (wm <= 360) return { kind: "five", used_percent: used, resets_at: window.resets_at };
  if (wm >= 4320) return { kind: "week", used_percent: used, resets_at: window.resets_at };
  return null;
}

function buildCodexRateLimits(five, weekly, official) {
  // When the live endpoint answered, trust it completely and do NOT fall back to the logs
  // per-row: it is authoritative about which windows even exist. A plan with no 5-hour
  // limit reports that window as absent, and filling that row from a month-old log
  // reading would resurrect a number that no longer means anything.
  if (official?.available) {
    const observedAt = official.fetchedAt ? Math.round(Date.parse(official.fetchedAt) / 1000) : null;
    const fromOfficial = (limit, windowMinutes) => {
      if (!limit || !Number.isFinite(limit.usedPercent)) return null;
      return applyWindowExpiry({
        used_percent: limit.usedPercent,
        resets_at: finiteOrNull(limit.resetsAt),
        window_minutes: windowMinutes,
        observed_at: Number.isFinite(observedAt) ? observedAt : null,
      });
    };
    const primary = fromOfficial(official.fiveHour, 300);
    const secondary = fromOfficial(official.week, 10080);
    if (primary || secondary) return { primary, secondary };
  }

  const toWindow = (reading, windowMinutes) => {
    if (!reading) return null;
    return applyWindowExpiry({
      used_percent: reading.used_percent,
      resets_at: reading.resets_at,
      window_minutes: windowMinutes,
      // When this snapshot was written, so consumers can say how old the number is
      // instead of presenting a day-old reading as the current one.
      observed_at: Number.isFinite(reading.ts) ? Math.round(reading.ts / 1000) : null,
    });
  };
  const primary = toWindow(five, 300);
  const secondary = toWindow(weekly, 10080);
  if (!primary && !secondary) return null;
  return { primary, secondary };
}

function remainingPercent(usedPercent) {
  if (!Number.isFinite(usedPercent)) return null;
  return Math.max(0, Math.min(100, 100 - usedPercent));
}

function formatPercent(value) {
  return Number.isFinite(value) ? `${Math.round(value)}%` : "n/a";
}

function formatReset(epochSeconds, compact = false) {
  if (!epochSeconds) return "n/a";
  const date = new Date(epochSeconds * 1000);
  if (compact) return date.toLocaleString(T.locale, { month: "2-digit", day: "2-digit" });
  const sameDay = date.toDateString() === new Date().toDateString();
  // hourCycle rather than hour12: with hour12 present ICU ignores hourCycle and
  // renders midnight as 24:00 in zh-TW.
  return date.toLocaleString(T.locale, sameDay
    ? { hour: "numeric", minute: "2-digit", hourCycle: "h23" }
    : { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
}

function recoveryText(epochSeconds, remainingPercent, compact = false, preferReset = false) {
  if (preferReset) return T.recovery(Number.isFinite(epochSeconds) ? formatReset(epochSeconds, compact) : "n/a");
  if (Number.isFinite(remainingPercent) && Math.round(remainingPercent) >= 100) return T.already100;
  if (!Number.isFinite(epochSeconds)) return T.recovery("n/a");
  return T.recovery(formatReset(epochSeconds, compact));
}

function buildText(summary) {
  const reportedAt = Date.parse(summary.generatedAt);
  const c = summary.claude;
  const x = summary.codex;
  const codexPrimaryRemaining = remainingPercent(x.rateLimits?.primary?.used_percent);
  const codexSecondaryRemaining = remainingPercent(x.rateLimits?.secondary?.used_percent);
  const claudeFiveRemaining = remainingPercent(c.official?.fiveHour?.usedPercent);
  const claudeWeekRemaining = remainingPercent(c.official?.weekAll?.usedPercent);
  const claudeScopedRemaining = remainingPercent(c.official?.weekScoped?.usedPercent);
  const scopedLabel = safeModelLabel(c.official?.weekScoped?.label) || NEUTRAL_MODEL_LABEL;
  // Codex snapshots only appear when the Codex CLI runs, so they can be hours old while
  // the desktop app shows something quite different. Label the age instead of implying
  // the number is live.
  const codexAge = x.official?.source === "session_record"
    ? (LANG === "en" ? " (last record " : "（最後紀錄 ") + new Date(x.official.fetchedAt).toLocaleTimeString(T.locale, { hour: "2-digit", minute: "2-digit", hour12: false }) + (LANG === "en" ? ")" : "）")
    : (x.official?.available && x.official.fetchedAt ? T.dataAge(formatAge(reportedAt - Date.parse(x.official.fetchedAt))) : "");
  // "no such window on this plan" is a different fact from "could not read it", and the
  // live endpoint can tell them apart: it reports the absent window explicitly.
  const codexNoFiveHour = x.official?.available === true && !x.official.fiveHour;
  const lines = [
    `${T.codexTitle}${codexAge}`,
    codexNoFiveHour
      ? `${T.fiveHour} ${T.noLimitOnPlan}`
      : `${T.fiveHour} ${formatPercent(codexPrimaryRemaining)} ${recoveryText(x.rateLimits?.primary?.resets_at, codexPrimaryRemaining, false, true)}`,
    `${T.oneWeek} ${formatPercent(codexSecondaryRemaining)} ${recoveryText(x.rateLimits?.secondary?.resets_at, codexSecondaryRemaining, true)}`,
    T.claudeTitle + (c.official?.fetchedAt ? T.dataAge(formatAge(reportedAt - Date.parse(c.official.fetchedAt))) : ""),
    `${T.fiveHour} ${formatPercent(claudeFiveRemaining)} ${recoveryText(c.official?.fiveHour?.resetsAt, claudeFiveRemaining, false, true)}`,
    `${T.oneWeek} ${formatPercent(claudeWeekRemaining)} ${recoveryText(c.official?.weekAll?.resetsAt, claudeWeekRemaining, false, true)}`,
    `${scopedLabel} ${formatPercent(claudeScopedRemaining)} ${recoveryText(c.official?.weekScoped?.resetsAt, claudeScopedRemaining, false, true)}`,
  ];
  // Without this, a blocked/unauthenticated Claude fetch is indistinguishable from
  // an idle account: every row just reads "n/a" with no hint of where to look.
  if (c.official?.error) {
    lines.push(T.claudeReadFailed(c.official.error));
  }
  if (x.official?.error) lines.push(`Codex: ${x.official.error}`);
  // Gemini 區塊只在本機找得到 agy 時出現；沒裝就整段省略、不報錯。
  const g = summary.gemini;
  if (g?.installed) {
    const geminiRemaining = g.fiveHour?.remainingPercent;
    const querying = ["started", "running", "queued"].includes(g.refresh) || ["queued", "running"].includes(g.attemptState);
    const geminiWeekRemaining = g.week?.remainingPercent;
    lines.push(
      T.geminiTitle + (g.observedAt ? T.dataAge(formatAge(nowMs - Date.parse(g.observedAt))) : "") + (querying ? T.geminiQuerying : ""),
      `${T.fiveHour} ${formatPercent(geminiRemaining)} ${recoveryText(g.fiveHour?.resetsAt, geminiRemaining, false, true)}`,
      `${T.oneWeek} ${formatPercent(geminiWeekRemaining)} ${recoveryText(g.week?.resetsAt, geminiWeekRemaining, false, true)}`,
    );
    if (g.lastError === "agy_not_signed_in") lines.push(T.geminiSignedOut);
    else if (g.lastError) lines.push(T.geminiFailed(g.lastError));
    else if (g.error && g.error !== "gemini_no_data") lines.push(`Gemini: ${g.error}`);
    // 沒有可用數字時說明上次成功是什麼時候，而不是只留一片未知。
    if (!g.available && g.observedAt) {
      const last = new Date(g.observedAt);
      const two = value => String(value).padStart(2, "0");
      // 自己組字串：系統的地區格式會夾不固定的空白字元。
      if (Number.isFinite(last.getTime())) lines.push(T.geminiLastSuccess(`${two(last.getMonth() + 1)}/${two(last.getDate())} ${two(last.getHours())}:${two(last.getMinutes())}`));
    }
  }
  const m = summary.muse;
  if (m?.installed) {
    const when = m.observedAt ? new Date(m.observedAt) : null;
    const two = value => String(value).padStart(2, "0");
    const stamp = when && Number.isFinite(when.getTime()) ? `${two(when.getMonth() + 1)}/${two(when.getDate())} ${two(when.getHours())}:${two(when.getMinutes())}` : "";
    const stampText = m.source === "muse_report" ? T.museReported : (m.source === "muse_button" ? T.museButton : T.museManual);
    lines.push(T.museTitle + (stamp ? stampText(stamp) : ""));
    if (m.available) {
      const passed = !(m.week.resetsAt > nowMs / 1000);
      // 自動回報有重設時刻就一起寫出（例如 12/17 18:00），只有日期時照舊只寫日期。
      const resetDate = m.week.resetDate.slice(5).replace("-", "/") + (m.week.resetTime ? ` ${m.week.resetTime}` : "");
      lines.push(passed
        ? `${T.oneWeek} ${T.museWeekPassed}`
        : T.museWeek(formatPercent(m.week.remainingPercent), formatPercent(m.week.usedPercent), T.museWeekReset(resetDate)));
      lines.push(T.museExtra(formatPercent(m.extra.remainingPercent), formatPercent(m.extra.usedPercent), formatTokenAmount(m.extra.remainingTokens)));
      if (m.stale) lines.push(T.museStale);
    } else {
      lines.push(T.museBadFile(m.error || "unknown"));
    }
  }
  return lines.join("\n");
}

// ===== Meta Muse 額度（資料檔：手動抄寫或 Muse 自動回報）=====
// Muse App 的用量只顯示在 App 畫面（設定→一般→使用量）。本機找不到可安全讀取的用量檔：
// 偏好設定與公開設定只有功能開關，App 網路快取含登入資料，依規定不讀、不攔截、不呼叫私有介面。
// 所以由人看畫面後用 --set-muse 寫入本機資料檔，小工具只讀這個檔；資料超過 36 小時標示過舊（Muse 每天自動回報一次，時間前後差幾小時也不會誤報），
// 週額度的重設時間一到就顯示未知（不假設回滿）：自動回報有完整重設時刻就用該時刻，手動只有日期就從當天 0:00 起。
// 標題依資料檔 source 標「Muse 回報」「按更新讀取」或「手動紀錄」。沒有這個檔就整段不顯示。
// 2026-12-11 起多一個來源：使用者按小工具「更新」時，小工具用 macOS 輔助使用讀 Muse 設定頁（只取用量那幾行字），
// 交給本檔 --set-muse-ax 檢查後寫入。背景 60 秒重整從不讀 Muse。
const MUSE_DATA = path.join(INSTALL_DIR, "muse-usage.json");
const MUSE_STALE_MS = 36 * 60 * 60 * 1000;

function parseTokenAmount(text) {
  const raw = String(text || "").replace(/[,\s，個符元]/g, "");
  const match = raw.match(/^(\d+(?:\.\d+)?)(億|萬|[kKmMbB])?$/);
  if (!match) return null;
  const unit = { "億": 1e8, "萬": 1e4, k: 1e3, K: 1e3, m: 1e6, M: 1e6, b: 1e9, B: 1e9 }[match[2]] || 1;
  const value = Math.round(Number(match[1]) * unit);
  return Number.isFinite(value) && value >= 0 ? value : null;
}

function formatTokenAmount(value) {
  if (!Number.isFinite(value)) return "n/a";
  if (LANG === "en") {
    if (value >= 1e9) return `${+(value / 1e9).toFixed(1)}B`;
    if (value >= 1e6) return `${+(value / 1e6).toFixed(1)}M`;
    return String(value);
  }
  if (value >= 1e8) return `${+(value / 1e8).toFixed(1)}億`;
  if (value >= 1e4) return `${+(value / 1e4).toFixed(1)}萬`;
  return String(value);
}

// 手動抄寫的重設日只有日期（畫面寫「12月17日重設」、沒有時刻），保守地從當地當天 0:00 起就視為已重設。
function museResetEpoch(dateText) {
  const match = String(dateText || "").match(/^(\d{4})-(\d{2})-(\d{2})$/);
  if (!match) return null;
  const date = new Date(Number(match[1]), Number(match[2]) - 1, Number(match[3]), 0, 0, 0);
  return Number.isFinite(date.getTime()) ? Math.floor(date.getTime() / 1000) : null;
}

// Muse 自動回報（inbox 取單程式寫入）另存 weekResetAt，格式固定「YYYY-MM-DD HH:MM +08:00」（台北時間）。
// 日期要與 weekResetDate 相同、時刻要真的存在，否則回 null，由呼叫端退回只看日期的判斷。
function museResetAtEpoch(text, dateText) {
  const match = String(text || "").match(/^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}) \+08:00$/);
  if (!match || `${match[1]}-${match[2]}-${match[3]}` !== dateText) return null;
  const [year, month, day, hour, minute] = match.slice(1).map(Number);
  if (hour > 23 || minute > 59) return null;
  const ms = Date.UTC(year, month - 1, day, hour - 8, minute, 0);
  const check = new Date(ms + 8 * 3600000);
  if (check.getUTCFullYear() !== year || check.getUTCMonth() !== month - 1 || check.getUTCDate() !== day) return null;
  return { epoch: Math.floor(ms / 1000), time: `${match[4]}:${match[5]}` };
}

// 來源只認固定字串；其他（含 --set-muse 寫的、舊檔沒有 source）一律當手動。
const MUSE_REPORT_SOURCE = "Muse 自動回報（report_usage）";
const MUSE_BUTTON_SOURCE = "Muse 設定頁（按更新讀取）";

function validPercent(value) {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 100;
}

function summarizeMuse() {
  let data;
  try { data = JSON.parse(fs.readFileSync(MUSE_DATA, "utf8")); }
  catch (error) {
    if (error?.code === "ENOENT") return { installed: false };
    return { installed: true, available: false, error: "muse_bad_file" };
  }
  const observedMs = Date.parse(data?.observedAt || "");
  const age = nowMs - observedMs;
  const reported = data?.source === MUSE_REPORT_SOURCE;
  const button = data?.source === MUSE_BUTTON_SOURCE;
  const exactReset = (reported || button) ? museResetAtEpoch(data?.weekResetAt, data?.weekResetDate) : null;
  const dateReset = museResetEpoch(data?.weekResetDate);
  const resetsAt = dateReset && (exactReset ? exactReset.epoch : dateReset);
  if (!Number.isFinite(observedMs) || age < -5000 || !validPercent(data?.weekUsedPercent) || !resetsAt
      || !validPercent(data?.extraUsedPercent) || !(Number.isFinite(data?.extraRemainingTokens) && data.extraRemainingTokens >= 0)) {
    return { installed: true, available: false, observedAt: data?.observedAt || null, error: "muse_bad_file" };
  }
  return {
    installed: true,
    available: true,
    source: reported ? "muse_report" : (button ? "muse_button" : "manual_file"),
    observedAt: new Date(observedMs).toISOString(),
    stale: age > MUSE_STALE_MS,
    plan: typeof data.plan === "string" ? data.plan.slice(0, 40) : null,
    week: { usedPercent: data.weekUsedPercent, remainingPercent: 100 - data.weekUsedPercent, resetsAt, resetDate: data.weekResetDate, resetTime: exactReset ? exactReset.time : null },
    extra: { usedPercent: data.extraUsedPercent, remainingPercent: 100 - data.extraUsedPercent, remainingTokens: data.extraRemainingTokens, expires: "never" },
  };
}

// usage-summary.js --set-muse --week-used=1 --reset=2026-12-17 --extra-used=0 --extra-left=30億 [--observed=2026-12-10T17:55:00+08:00] [--plan=免費方案]
function setMuseMain() {
  const arg = (name) => { const hit = process.argv.find(item => item.startsWith(`--${name}=`)); return hit ? hit.slice(name.length + 3) : undefined; };
  const fail = (message) => { console.error(message); process.exit(2); };
  const weekUsed = Number(arg("week-used"));
  const extraUsed = Number(arg("extra-used"));
  const reset = arg("reset");
  const extraLeft = parseTokenAmount(arg("extra-left"));
  const observedText = arg("observed");
  const observedMs = observedText ? Date.parse(observedText) : Date.now();
  if (!validPercent(weekUsed)) fail("--week-used 要 0 到 100 的數字（畫面上「已使用」的百分比）");
  if (!validPercent(extraUsed)) fail("--extra-used 要 0 到 100 的數字");
  if (!museResetEpoch(reset)) fail("--reset 要寫成 YYYY-MM-DD，例如 2026-12-17");
  if (extraLeft === null) fail("--extra-left 要寫剩餘符元數，例如 30億 或 3000000000");
  if (!Number.isFinite(observedMs) || observedMs > Date.now() + 5000) fail("--observed 時間無效或在未來");
  const record = {
    observedAt: new Date(observedMs).toISOString(),
    plan: arg("plan") || "免費方案",
    weekUsedPercent: weekUsed,
    weekResetDate: reset,
    extraUsedPercent: extraUsed,
    extraRemainingTokens: extraLeft,
    source: "Muse App 設定→一般→使用量（手動抄寫）",
  };
  const temp = `${MUSE_DATA}.${process.pid}.tmp`;
  fs.writeFileSync(temp, `${JSON.stringify(record, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(temp, MUSE_DATA);
  process.stdout.write(`已寫入 ${MUSE_DATA}\n`);
}

// ===== 按「更新」時讀 Muse 設定頁 =====
// 小工具（main.swift）只在使用者按「更新」時，用輔助使用讀 Muse「設定→一般」對話框，
// 而且只留下符合下列格式的字（方案名稱、重設日、已使用％、額外符元），依畫面順序經 stdin 交來：
//   {"texts":["免費方案","每週上限會於 12月17日重設","已使用 7%","額外符元","已使用 0%（剩餘 30 億個符元）"]}
// 這裡再按「重設那行之後的第一個已使用＝週額度；額外符元之後的第一個已使用＝額外」嚴格解析，
// 順序、格式、範圍有任何不對就不寫檔（保留舊資料），回 {"ok":false,"error":...}。讀不到永遠不當成 0%。
const MUSE_AX_RESET = /^每週上限會於\s?(\d{1,2})月(\d{1,2})日重設$/;
const MUSE_AX_WEEK = /^已使用\s?(\d{1,3})%$/;
const MUSE_AX_EXTRA_LABEL = /^額外符元$/;
const MUSE_AX_EXTRA = /^已使用\s?(\d{1,3})%（剩餘\s?([\d,.]+\s?(?:億|萬)?)\s?個符元）$/;
const MUSE_AX_PLAN = /^[^\s]{1,16}方案$/;

function two(value) { return String(value).padStart(2, "0"); }

// 設定頁只寫「12月17日」沒有年份：在「昨天到 8 天後」之間找唯一合理的年份（跨年時自動用明年）。
function museAxResetDate(month, day, at) {
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  const today = new Date(at.getFullYear(), at.getMonth(), at.getDate());
  for (const year of [at.getFullYear() - 1, at.getFullYear(), at.getFullYear() + 1]) {
    const date = new Date(year, month - 1, day);
    if (date.getMonth() !== month - 1 || date.getDate() !== day) continue;
    const days = Math.round((date - today) / 86400000);
    if (days >= -1 && days <= 8) return `${year}-${two(month)}-${two(day)}`;
  }
  return null;
}

function parseMuseSettingsTexts(texts, { at = new Date(), previous = null } = {}) {
  if (!Array.isArray(texts) || texts.length === 0) return { ok: false, error: "not_found" };
  if (texts.length > 20 || texts.some(item => typeof item !== "string" || item.length > 60)) return { ok: false, error: "bad_value" };
  const resetIndexes = texts.map((t, i) => MUSE_AX_RESET.test(t) ? i : -1).filter(i => i >= 0);
  if (resetIndexes.length !== 1) return { ok: false, error: "not_found" };
  const r = resetIndexes[0];
  const weekIndex = texts.findIndex((t, i) => i > r && MUSE_AX_WEEK.test(t));
  const labelIndex = texts.findIndex((t, i) => i > weekIndex && MUSE_AX_EXTRA_LABEL.test(t));
  const extraIndex = texts.findIndex((t, i) => i > labelIndex && MUSE_AX_EXTRA.test(t));
  // 週額度那行要緊接在重設那行後面（中間只容許沒被保留的字），額外符元同理。
  if (weekIndex !== r + 1 || labelIndex < 0 || extraIndex !== labelIndex + 1) return { ok: false, error: "not_found" };
  const [, month, day] = texts[r].match(MUSE_AX_RESET).map(Number);
  const weekUsed = Number(texts[weekIndex].match(MUSE_AX_WEEK)[1]);
  const extraMatch = texts[extraIndex].match(MUSE_AX_EXTRA);
  const extraUsed = Number(extraMatch[1]);
  const extraLeft = parseTokenAmount(extraMatch[2]);
  const resetDate = museAxResetDate(month, day, at);
  if (!validPercent(weekUsed) || !validPercent(extraUsed) || extraLeft === null || extraLeft > 1e12 || !resetDate) {
    return { ok: false, error: "bad_value" };
  }
  const planText = texts.slice(0, r).reverse().find(t => MUSE_AX_PLAN.test(t));
  const record = {
    observedAt: at.toISOString(),
    plan: planText || (typeof previous?.plan === "string" ? previous.plan.slice(0, 40) : "未知方案"),
    weekUsedPercent: weekUsed,
    weekResetDate: resetDate,
    extraUsedPercent: extraUsed,
    extraRemainingTokens: extraLeft,
    source: MUSE_BUTTON_SOURCE,
  };
  // 設定頁只有日期。舊紀錄（Muse 回報或上次讀取）有完整時刻就沿用：同一個重設日照抄；
  // 剛好晚 7、14、21 或 28 天就把同一個時刻推到新的重設日（每週一輪）。其他情況只存日期。
  if (previous && museResetAtEpoch(previous.weekResetAt, previous.weekResetDate)) {
    const days = (Date.parse(`${resetDate}T00:00:00Z`) - Date.parse(`${previous.weekResetDate}T00:00:00Z`)) / 86400000;
    if (days >= 0 && days <= 28 && days % 7 === 0) record.weekResetAt = `${resetDate}${previous.weekResetAt.slice(10)}`;
  }
  return { ok: true, record };
}

// usage-summary.js --set-muse-ax  < {"texts":[...]}
// 結束碼：0 已寫入；3 格式或數值不對（沒寫）；2 輸入壞掉或寫入失敗（沒寫）。stdout 一律一行 JSON，不含輸入的字。
function setMuseAxMain() {
  const done = (code, body) => { process.stdout.write(`${JSON.stringify(body)}\n`); process.exit(code); };
  let input;
  try { input = JSON.parse(fs.readFileSync(0, "utf8").slice(0, 8192)); }
  catch { return done(2, { ok: false, error: "bad_input" }); }
  let previous = null;
  try { previous = JSON.parse(fs.readFileSync(MUSE_DATA, "utf8")); } catch { previous = null; }
  const result = parseMuseSettingsTexts(input?.texts, { at: new Date(), previous });
  if (!result.ok) return done(3, result);
  try {
    const temp = `${MUSE_DATA}.${process.pid}.tmp`;
    fs.writeFileSync(temp, `${JSON.stringify(result.record, null, 2)}\n`, { mode: 0o600 });
    fs.chmodSync(temp, 0o600);
    fs.renameSync(temp, MUSE_DATA);
  } catch { return done(2, { ok: false, error: "write_failed" }); }
  return done(0, { ok: true, weekResetDate: result.record.weekResetDate });
}

// ===== Gemini（Antigravity）額度 =====
// 來源只有本機 Antigravity CLI（agy）的子指令 `agy usage --json`：
// 它不開對話、不呼叫模型、不消耗額度，也不占派工的同時件數。未登入時約 3 秒內以結束碼 1
// 回報「Please sign in」，不會開瀏覽器。舊做法 `agy -p "/usage"` 在登入失效（或剛喚醒還沒有網路）時
// 會自己啟動瀏覽器登入流程，背景每 10 分鐘跳一次登入頁（2026-12-02 實測），所以不再使用。
// 另外把一個什麼都不做的 `open` 放在子程序 PATH 最前面當保險：就算日後 agy 改了行為，也開不了瀏覽器。
// 取 groups 裡 name 為 "Gemini Models" 那組的 buckets，以 window 欄位（"5h"／"weekly"）辨識，不靠順序或 id。
// 仍不讓 60 秒循環等待 agy：需要刷新時另開脫離的背景程序（--gemini-worker），有鎖、一次只跑一個、
// 30 秒逾時。快取只存各視窗剩餘百分比、重設時間、觀測時間與嘗試狀態，不存原始回覆。
const GEMINI_CACHE = path.join(CACHE_DIR, "gemini-quota.json");
const GEMINI_LOCK = path.join(CACHE_DIR, "gemini-quota.lock");
const GEMINI_POLL_MS = 10 * 60 * 1000;      // 背景最多每 10 分鐘查一次（失敗也算）
const GEMINI_MANUAL_MS = 60 * 1000;         // 按刷新最快每 60 秒一次
const GEMINI_MAX_AGE_MS = 30 * 60 * 1000;   // 觀測超過 30 分鐘就顯示為未知
let GEMINI_TIMEOUT_MS = 30 * 1000;          // 查詢逾時，確實結束整個子程序群組
const GEMINI_MAX_OUTPUT = 1024 * 1024;
const GEMINI_GROUP_NAME = "Gemini Models";

let AGY_CANDIDATES = [path.join(HOME, ".local/bin/agy"), "/opt/homebrew/bin/agy", "/usr/local/bin/agy"];
function resolveAgyPath() {
  const usable = file => { try { fs.accessSync(file, fs.constants.X_OK); return fs.statSync(file).isFile(); } catch { return false; } };
  // 明確指定 AGY_BIN 時只認它；指定錯了就當作沒有安裝，不再猜別的位置。
  if (process.env.AGY_BIN) return path.isAbsolute(process.env.AGY_BIN) && usable(process.env.AGY_BIN) ? process.env.AGY_BIN : null;
  for (const candidate of AGY_CANDIDATES) if (usable(candidate)) return candidate;
  return null;
}

function readGeminiCache() {
  try {
    const data = JSON.parse(fs.readFileSync(GEMINI_CACHE, "utf8"));
    return data && typeof data === "object" ? data : {};
  } catch { return {}; }
}

// 先寫暫存檔再改名，讀的一方永遠看到完整檔案。
// 只保留白名單欄位：舊版留下的其他欄位（例如以前的 groups）不會被一路帶著寫回。
const GEMINI_CACHE_KEYS = ["lastAttemptAt", "attemptState", "attemptReason", "attemptId", "attemptError", "queueId", "observedAt", "windows", "finishedAt"];
function writeGeminiCache(input) {
  const data = {};
  for (const key of GEMINI_CACHE_KEYS) if (input?.[key] !== undefined) data[key] = input[key];
  fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
  const temp = `${GEMINI_CACHE}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  fs.writeFileSync(temp, JSON.stringify(data), { mode: 0o600 });
  fs.renameSync(temp, GEMINI_CACHE);
}

// 快取裡的時間可能壞掉（超出範圍、不是數字）：一律當成沒有，絕不讓轉換拋錯拖垮整份報告。
function isoOrNull(ms) {
  const value = Number(ms);
  if (!Number.isFinite(value) || value <= 0) return null;
  const date = new Date(value);
  return Number.isFinite(date.getTime()) ? date.toISOString() : null;
}

function validMsOrZero(ms) {
  return isoOrNull(ms) ? Number(ms) : 0;
}

function geminiObservedMs(cache) {
  const at = typeof cache?.observedAt === "string" ? Date.parse(cache.observedAt) : NaN;
  return Number.isFinite(at) && isoOrNull(at) ? at : null;
}

// 決定這一輪要不要刷新；回傳原因字串或 null。規則比照 Codex app-server：
// 背景每 10 分鐘最多一次、手動最快 60 秒一次，失敗也算一次嘗試。純函式，方便離線測試。
function geminiRefreshReason(cache, { explicit = false, manual = false, at = Date.now() } = {}) {
  if (explicit) return "explicit";
  const lastAttemptAt = validMsOrZero(cache?.lastAttemptAt);
  // 時鐘倒退造成的「未來」嘗試也算剛試過。
  const sinceAttempt = lastAttemptAt ? Math.abs(at - lastAttemptAt) : Infinity;
  const observed = geminiObservedMs(cache);
  const observedAge = observed === null ? Infinity : at - observed;
  const cacheRecent = observedAge >= -5000 && observedAge < GEMINI_POLL_MS;
  if (!manual && cacheRecent) return null;
  if (sinceAttempt < (manual ? GEMINI_MANUAL_MS : GEMINI_POLL_MS)) return null;
  return manual ? "manual" : "poll";
}

// 解析 /usage 的輸出。只認 "Gemini Models" 組；以 window 欄位分 5 小時與 1 週。
// 重設時間是 1970（或更早）代表該視窗未使用、沒有意義，當作沒有這個視窗。格式不符一律當失敗。
function parseAgyUsage(stdout) {
  let outer;
  try { outer = JSON.parse(stdout); } catch { return { error: "agy_bad_output" }; }
  if (!outer || typeof outer !== "object") return { error: "agy_bad_output" };
  // 子指令 `agy usage --json` 與舊的 `-p "/usage"` 包裝層不同，兩種都接受；有 status 欄位時必須是 SUCCESS。
  if (outer.status !== undefined && outer.status !== "SUCCESS") return { error: "agy_not_success" };
  const groups = [outer.command?.data?.groups, outer.data?.groups, outer.groups].find(Array.isArray);
  if (!Array.isArray(groups)) return { error: "agy_bad_output" };
  const group = groups.find(item => item && typeof item === "object" && item.name === GEMINI_GROUP_NAME);
  if (!group || !Array.isArray(group.buckets)) return { error: "agy_no_gemini_group" };
  const windows = { fiveHour: null, week: null };
  for (const bucket of group.buckets) {
    if (!bucket || typeof bucket !== "object") continue;
    const key = bucket.window === "5h" ? "fiveHour" : bucket.window === "weekly" ? "week" : null;
    if (!key) continue;
    const fraction = typeof bucket.remaining_fraction === "number" ? bucket.remaining_fraction : NaN;
    const resetsMs = typeof bucket.reset_time === "string" ? Date.parse(bucket.reset_time) : NaN;
    if (!Number.isFinite(fraction) || fraction < 0 || fraction > 1) continue;
    if (!Number.isFinite(resetsMs) || resetsMs <= 86400000) continue;
    windows[key] = { remainingPercent: Math.round(fraction * 1000) / 10, resetsAt: Math.round(resetsMs / 1000) };
  }
  if (!windows.fiveHour && !windows.week) return { error: "agy_no_gemini_windows" };
  return { gemini: windows };
}

// 子程序不轉送任何代理或 API 金鑰類環境變數，只給最少的幾個。
// 保險：PATH 最前面放一個不做事的 open，agy 就算想開瀏覽器登入頁也開不了。建不出來就不放（子指令本來就不開）。
const AGY_NO_BROWSER_DIR = path.join(CACHE_DIR, "agy-no-browser");
function ensureNoBrowserDir() {
  try {
    fs.mkdirSync(AGY_NO_BROWSER_DIR, { recursive: true, mode: 0o700 });
    const shim = path.join(AGY_NO_BROWSER_DIR, "open");
    const body = "#!/bin/sh\nexit 0\n";
    let current = null;
    try { current = fs.readFileSync(shim, "utf8"); } catch {}
    if (current !== body) {
      const temp = `${shim}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
      fs.writeFileSync(temp, body, { mode: 0o700 });
      fs.renameSync(temp, shim);
    }
    fs.chmodSync(shim, 0o700);
    return AGY_NO_BROWSER_DIR;
  } catch { return null; }
}

// agy 的錯誤訊息只用來分類（未登入或其他），不存、不印。
function classifyAgyFailure(stderrText) {
  return /please sign in|not logged in/i.test(String(stderrText || "")) ? "agy_not_signed_in" : "agy_exit_nonzero";
}

function agyChildEnv(agy) {
  const noBrowser = ensureNoBrowserDir();
  const env = { HOME, PATH: [noBrowser, path.dirname(agy), "/usr/bin", "/bin", "/usr/sbin", "/sbin"].filter(Boolean).join(":") };
  for (const key of ["USER", "LOGNAME", "TMPDIR", "LANG"]) if (process.env[key]) env[key] = process.env[key];
  return env;
}

function runAgyUsage(agy) {
  return new Promise(resolve => {
    let cwd;
    try { cwd = fs.mkdtempSync(path.join(require("os").tmpdir(), "agent-usage-widget-gemini-")); }
    catch { return resolve({ error: "agy_failed" }); }
    const args = ["usage", "--json"];
    let child, settled = false, resolved = false, exitCode, out = "", err = "", received = 0, result = null;
    let killTimer = null, exitTimer = null;
    const cleanupDir = () => { try { fs.rmSync(cwd, { recursive: true, force: true }); } catch {} };
    // agy 自成一個程序群組，逾時就整組結束，連它開的輔助程序一起。
    const killGroup = signal => { if (!child?.pid) return; try { process.kill(-child.pid, signal); } catch { try { child.kill(signal); } catch {} } };
    const done = () => {
      if (resolved) return;
      resolved = true;
      clearTimeout(timer); clearTimeout(killTimer); clearTimeout(exitTimer);
      cleanupDir();
      resolve(result);
    };
    // 逾時、輸出過大或啟動失敗：先請整組結束，3 秒後強制結束，再等 1 秒收尾。
    const abort = value => {
      if (settled) return;
      settled = true;
      result = value;
      killGroup("SIGTERM");
      killTimer = setTimeout(() => { killGroup("SIGKILL"); setTimeout(done, 1000); }, 3000);
    };
    // agy 正常結束：用它的結束碼與已收到的輸出判斷。
    const complete = () => {
      if (settled) return done();
      settled = true;
      result = exitCode === 0 ? parseAgyUsage(out) : { error: classifyAgyFailure(err) };
      done();
    };
    const timer = setTimeout(() => abort({ error: "agy_timeout" }), GEMINI_TIMEOUT_MS);
    try {
      child = spawn(agy, args, { cwd, env: agyChildEnv(agy), stdio: ["ignore", "pipe", "pipe"], detached: true });
    } catch { clearTimeout(timer); cleanupDir(); return resolve({ error: "agy_failed" }); }
    child.on("error", () => abort({ error: "agy_failed" }));
    // 錯誤輸出只留前 4 KB 做分類，其餘丟掉（要持續讀，管線才不會塞住）。
    child.stderr.on("data", chunk => { if (err.length < 4096) err += chunk.toString("utf8").slice(0, 4096 - err.length); });
    child.stderr.on("error", () => {});
    child.stdout.on("data", chunk => {
      received += chunk.length;
      if (received > GEMINI_MAX_OUTPUT) return abort({ error: "agy_bad_output" });
      if (!settled) out += chunk.toString("utf8");
    });
    child.once("exit", code => {
      exitCode = code;
      // 主程序結束後清掉同群組殘留的輔助程序；它們若握著輸出管線，最多再等 3 秒。
      killGroup("SIGKILL");
      exitTimer = setTimeout(complete, 3000);
    });
    child.once("close", code => {
      if (exitCode === undefined) exitCode = code;
      complete();
    });
  });
}

function processAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch (error) { return error?.code === "EPERM"; }
}

function geminiLockHeld(at = Date.now()) {
  try {
    const lock = JSON.parse(fs.readFileSync(GEMINI_LOCK, "utf8"));
    const age = at - Number(lock?.startedAt);
    return processAlive(Number(lock?.pid)) && Number.isFinite(age) && age < GEMINI_TIMEOUT_MS + 30000;
  } catch { return false; }
}

// 用 O_EXCL 建鎖檔；鎖的主人已死或超過逾時加 30 秒就視為遺棄，清掉再搶一次。
function acquireGeminiLock() {
  fs.mkdirSync(CACHE_DIR, { recursive: true, mode: 0o700 });
  for (let tries = 0; tries < 2; tries += 1) {
    // 先把鎖資訊完整寫進暫存檔，再用硬連結一次放到鎖檔位置（已存在就失敗）：
    // 別人永遠不會讀到空的或寫一半的鎖檔。
    const temp = `${GEMINI_LOCK}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
    try {
      fs.writeFileSync(temp, JSON.stringify({ pid: process.pid, startedAt: Date.now() }), { flag: "wx", mode: 0o600 });
      fs.linkSync(temp, GEMINI_LOCK);
      return true;
    } catch (error) {
      if (error?.code !== "EEXIST" || geminiLockHeld()) return false;
      try { fs.unlinkSync(GEMINI_LOCK); } catch {}
    } finally {
      try { fs.unlinkSync(temp); } catch {}
    }
  }
  return false;
}

function releaseGeminiLock() {
  try {
    const lock = JSON.parse(fs.readFileSync(GEMINI_LOCK, "utf8"));
    if (Number(lock?.pid) === process.pid) fs.unlinkSync(GEMINI_LOCK);
  } catch {}
}

// 一次完整查詢：拿鎖 → 記下嘗試（失敗也算一次） → 跑 agy → 只有仍是自己的嘗試才寫回結果。
async function runGeminiRefresh(reason, queueId = null) {
  const agy = resolveAgyPath();
  if (!agy) return { error: "agy_missing" };
  if (!acquireGeminiLock()) return { error: "gemini_busy" };
  process.once("exit", releaseGeminiLock);
  const attemptId = crypto.randomUUID();
  try {
    const before = readGeminiCache();
    // 拿到鎖之後再確認一次：背景工作只執行「自己被排進來的那一次」；若期間已有別的查詢跑過，
    // 就不再查，間隔規則不會因為兩個程序同時起跑而被繞過。
    if (queueId !== null && !(before.attemptState === "queued" && before.queueId === queueId)) return { error: "gemini_superseded" };
    writeGeminiCache({ ...before, lastAttemptAt: Date.now(), attemptId, attemptState: "running", attemptReason: reason, attemptError: null });
    const answer = await runAgyUsage(agy);
    const latest = readGeminiCache();
    if (latest.attemptId !== attemptId) return { error: "gemini_superseded" };
    if (answer?.gemini) {
      writeGeminiCache({ ...latest, attemptState: "succeeded", attemptError: null, observedAt: new Date().toISOString(), windows: answer.gemini, finishedAt: Date.now() });
      return { ok: true };
    }
    writeGeminiCache({ ...latest, attemptState: "failed", attemptError: answer?.error || "agy_failed", finishedAt: Date.now() });
    return { error: answer?.error || "agy_failed" };
  } finally {
    releaseGeminiLock();
  }
}

// 背景刷新：先在快取記下嘗試時間（避免下一輪 60 秒循環重複開），再開脫離的工作程序。
// 工作程序的 stdio 全部丟棄，小工具等的管線不會被它占住。
function startGeminiBackgroundRefresh(reason) {
  if (geminiLockHeld()) return Promise.resolve("running");
  const queueId = crypto.randomUUID();
  // 啟動失敗就直接記為失敗（失敗也算一次嘗試），不讓畫面一直停在「查詢中」。
  const markStartFailed = () => {
    try {
      const latest = readGeminiCache();
      if (latest.queueId === queueId && latest.attemptState === "queued") {
        writeGeminiCache({ ...latest, attemptState: "failed", attemptError: "gemini_worker_start_failed", finishedAt: Date.now() });
      }
    } catch {}
  };
  try {
    const cache = readGeminiCache();
    writeGeminiCache({ ...cache, lastAttemptAt: Date.now(), attemptState: "queued", attemptReason: reason, queueId });
    const env = { HOME, PATH: ["/usr/bin", "/bin"].join(":") };
    for (const key of ["USER", "LOGNAME", "TMPDIR", "LANG", "AGENT_USAGE_WIDGET_DIR", "AGY_BIN"]) {
      if (process.env[key] !== undefined) env[key] = process.env[key];
    }
    const child = spawn(process.execPath, [__filename, "--gemini-worker", `--gemini-reason=${reason}`, `--gemini-queue=${queueId}`], {
      cwd: CACHE_DIR, env, stdio: "ignore", detached: true,
    });
    child.unref();
    // spawn 的錯誤事件在下一個事件迴圈前送出；等到那之後才回報結果。
    return new Promise(resolve => {
      let failed = false;
      child.on("error", () => { failed = true; markStartFailed(); });
      setImmediate(() => resolve(failed ? "start_failed" : "started"));
    });
  } catch { markStartFailed(); return Promise.resolve("start_failed"); }
}

// 對外只給語言中立的數字與時間；觀測超過 30 分鐘就全部未知，
// 各視窗重設時間已過就該視窗未知，不能假設回滿。
function buildGeminiView(cache, refresh, at = Date.now()) {
  const observed = geminiObservedMs(cache);
  const empty = { remainingPercent: null, resetsAt: null };
  const view = {
    installed: true,
    source: "agy_usage",
    available: false,
    observedAt: observed === null ? null : new Date(observed).toISOString(),
    fiveHour: { ...empty },
    week: { ...empty },
    attemptState: typeof cache?.attemptState === "string" ? cache.attemptState : null,
    lastAttemptAt: isoOrNull(cache?.lastAttemptAt),
    // 快取壞掉時錯誤欄位可能不是字串；畫面端只收字串，一律轉成固定代碼。
    lastError: cache?.attemptState === "failed" ? (typeof cache.attemptError === "string" && /^[a-z_]{1,40}$/.test(cache.attemptError) ? cache.attemptError : "agy_failed") : null,
    signedOut: cache?.attemptState === "failed" && cache.attemptError === "agy_not_signed_in",
    refresh: refresh || null,
    error: null,
  };
  // 排隊或執行中卻已超過逾時加 30 秒：工作程序已不在，不再顯示「查詢中」。
  const attemptAt = validMsOrZero(cache?.lastAttemptAt);
  if (["queued", "running"].includes(view.attemptState) && (!attemptAt || at - attemptAt > GEMINI_TIMEOUT_MS + 30000)) view.attemptState = "abandoned";
  const windows = cache?.windows;
  if (observed === null || !windows || typeof windows !== "object") {
    view.error = view.lastError || "gemini_no_data";
    return view;
  }
  if (at - observed < -5000 || at - observed > GEMINI_MAX_AGE_MS) {
    view.error = "stale_usage";
    return view;
  }
  let usable = 0, passed = 0;
  for (const key of ["fiveHour", "week"]) {
    const remaining = Number(windows[key]?.remainingPercent);
    const resetsAt = Number(windows[key]?.resetsAt);
    if (!windows[key] || !Number.isFinite(remaining) || !Number.isFinite(resetsAt)) continue;
    if (resetsAt * 1000 <= at) { passed += 1; continue; }
    view[key] = { remainingPercent: Math.max(0, Math.min(100, remaining)), resetsAt };
    usable += 1;
  }
  view.available = usable > 0;
  if (!usable) view.error = passed ? "gemini_reset_passed" : "gemini_no_data";
  return view;
}

// 任何意外都只讓 Gemini 區塊變成未知，絕不讓 Claude／Codex 的報告跟著失敗。
async function summarizeGemini() {
  try { return await summarizeGeminiUnsafe(); }
  catch { return { installed: true, source: "agy_usage", available: false, fiveHour: { remainingPercent: null, resetsAt: null }, week: { remainingPercent: null, resetsAt: null }, error: "gemini_failed" }; }
}

async function summarizeGeminiUnsafe() {
  if (!resolveAgyPath()) return { installed: false };
  const explicit = process.argv.includes("--refresh-gemini");
  let cache = readGeminiCache();
  const reason = geminiRefreshReason(cache, { explicit, manual: MANUAL_REFRESH });
  let refresh = null;
  if (reason === "explicit") {
    // 明確指令：在前景等這一次查詢（同一把鎖、同樣逾時），結果直接反映在輸出。
    const outcome = await runGeminiRefresh("explicit");
    refresh = outcome.ok ? "live" : outcome.error;
    cache = readGeminiCache();
  } else if (reason) {
    refresh = await startGeminiBackgroundRefresh(reason);
    cache = readGeminiCache();
  } else if (geminiLockHeld()) {
    refresh = "running";
  }
  return buildGeminiView(cache, refresh);
}

async function geminiWorkerMain() {
  const flag = process.argv.find(arg => arg.startsWith("--gemini-reason="));
  const queue = process.argv.find(arg => arg.startsWith("--gemini-queue="));
  // 雙保險：無論如何不讓背景程序活過逾時加 20 秒。
  setTimeout(() => process.exit(1), GEMINI_TIMEOUT_MS + 20000).unref();
  await runGeminiRefresh(flag ? flag.slice("--gemini-reason=".length) : "background", queue ? queue.slice("--gemini-queue=".length) : "");
}

async function main() {
  if (process.argv.includes("--gemini-worker")) return geminiWorkerMain();
  if (process.argv.includes("--set-muse-ax")) return setMuseAxMain();
  if (process.argv.includes("--set-muse")) return setMuseMain();
  const [claude, codex, gemini] = await Promise.all([summarizeClaude(), summarizeCodex(), summarizeGemini()]);
  const reportedAt = Date.now();
  const summary = enforceFreshUsage({
    generatedAt: new Date(reportedAt).toISOString(),
    windows: {
      hourStart: new Date(hourStartMs).toISOString(),
      weekStart: new Date(weekStartMs).toISOString(),
    },
    claude,
    codex,
    gemini,
    muse: summarizeMuse(),
  }, reportedAt);

  if (process.argv.includes("--text")) {
    process.stdout.write(`${buildText(summary)}\n`);
  } else {
    process.stdout.write(`${JSON.stringify(summary, null, 2)}\n`);
  }
}

// 測試用：被 require 時只匯出解析函式，不執行主程式。
if (require.main === module) {
  main().catch((error) => {
    console.error(error?.message || String(error));
    process.exit(1);
  });
} else {
  module.exports = { parseMuseSettingsTexts, museAxResetDate, MUSE_BUTTON_SOURCE, geminiRefreshReason, parseAgyUsage, buildGeminiView };
}
NODE

chmod 700 "$INSTALL_DIR/scripts/usage-summary.js"

# Resolve ONE absolute node binary to bake into the app. Two reasons this cannot be
# left to `env node` at runtime:
#   1. The widget is launched by launchd, which supplies a bare PATH
#      (/usr/bin:/bin:/usr/sbin:/sbin) containing no node at all — so after a reboot
#      every row reads 更新失敗.
#   2. The claude.ai usage endpoint rejects some node builds outright: node 25 gets
#      HTTP 403 where node 20 and 22 get 200 with byte-identical cookies and headers.
# So prefer a candidate that can actually complete a live Claude usage fetch, and
# prefer stable absolute paths over nvm ones (those vanish on the next node upgrade).
NODE_CANDIDATES=()
add_node_candidate() {
  local candidate="$1"
  [[ -n "$candidate" && -x "$candidate" ]] || return 0
  local existing
  for existing in ${NODE_CANDIDATES+"${NODE_CANDIDATES[@]}"}; do
    [[ "$existing" == "$candidate" ]] && return 0
  done
  NODE_CANDIDATES+=("$candidate")
}

add_node_candidate "${AGENT_USAGE_WIDGET_NODE:-}"
add_node_candidate /usr/local/bin/node
add_node_candidate /opt/homebrew/bin/node
while IFS= read -r nvm_node; do add_node_candidate "$nvm_node"; done < <(ls -t "$HOME"/.nvm/versions/node/*/bin/node 2>/dev/null || true)
add_node_candidate "$(command -v node 2>/dev/null || true)"

if [[ ${#NODE_CANDIDATES[@]} -eq 0 ]]; then
  echo "找不到可用的 node，請先安裝 Node.js 再重跑安裝。" >&2
  exit 1
fi

# Probes the real fetch path rather than guessing from version numbers, so a future
# node release that starts or stops being blocked needs no change here.
NODE_BIN=""
NODE_UNTESTED=0
for candidate in "${NODE_CANDIDATES[@]}"; do
  # Read the verdict out of the claude block alone. --refresh-claude also forces a live
  # codex fetch, so matching the whole document as a string sees codex's status too and
  # would accept a node that claude rejects with HTTP 403 whenever codex happens to answer.
  probe="$("$candidate" "$INSTALL_DIR/scripts/usage-summary.js" --quota-only --refresh-claude 2>/dev/null \
    | "$candidate" -e '
let raw = "";
process.stdin.on("data", (chunk) => { raw += chunk; });
process.stdin.on("end", () => {
  try {
    const official = JSON.parse(raw).claude.official;
    if (official.available !== true) return console.log(String(official.error || "unknown"));
    // A stale cache answers even when the live fetch failed, so it proves nothing here.
    // Preserve the reason: HTTP 403 is specific to some Node builds and means the probe
    // must continue to the next candidate instead of locking in the rejected runtime.
    console.log(official.cache === "stale" ? String(official.error || "stale") : "available");
  } catch (error) {
    console.log("unreadable");
  }
});
' 2>/dev/null || true)"
  case "$probe" in
    available) NODE_BIN="$candidate"; break ;;
    http_403) continue ;;
    # No local Claude session to verify against (not signed in to Claude Desktop, or
    # Keychain access declined), or only a stale cache to answer from. Claude percentages
    # are untestable either way, so any working node is equally good — stop probing.
    missing_session|manual_refresh_required|stale|live_unavailable:*) NODE_BIN="$candidate"; NODE_UNTESTED=1; break ;;
  esac
done

if [[ -z "$NODE_BIN" ]]; then
  # Every candidate was refused by the usage endpoint. Still install with a working
  # node so Codex percentages and the widget itself keep functioning.
  NODE_BIN="${NODE_CANDIDATES[0]}"
  NODE_UNTESTED=1
fi

# Record the choice so the skill's own scripts can reuse it instead of resolving `node`
# from PATH, where they would pick up a build the usage endpoint rejects.
printf '%s\n' "$NODE_BIN" > "$INSTALL_DIR/node-path"
chmod 600 "$INSTALL_DIR/node-path"

# The Claude Code CLI, used only by a manual refresh to let the CLI renew its own
# expired login. Prefer the resolved target of ~/.local/bin/claude; without one the
# widget simply skips renewal.
CLAUDE_BIN=""
for candidate in "$HOME/.local/bin/claude" "$(command -v claude 2>/dev/null || true)"; do
  [[ -n "$candidate" && -e "$candidate" ]] || continue
  resolved="$(/bin/realpath "$candidate" 2>/dev/null || true)"
  if [[ -n "$resolved" && -x "$resolved" ]]; then CLAUDE_BIN="$resolved"; break; fi
done
if [[ -n "$CLAUDE_BIN" ]]; then
  printf '%s\n' "$CLAUDE_BIN" > "$INSTALL_DIR/claude-path"
  chmod 600 "$INSTALL_DIR/claude-path"
else
  rm -f "$INSTALL_DIR/claude-path"
fi

# The Codex CLI, used to read Codex quota through its own app-server (launchd's PATH has
# no codex). Keep the link rather than its resolved target: a Homebrew cask upgrade
# replaces the versioned directory but keeps the link.
CODEX_BIN=""
for candidate in "$(command -v codex 2>/dev/null || true)" /opt/homebrew/bin/codex /usr/local/bin/codex "$HOME/.local/bin/codex"; do
  [[ -n "$candidate" && -x "$candidate" && -f "$candidate" ]] || continue
  CODEX_BIN="$candidate"; break
done
if [[ -n "$CODEX_BIN" && "$CODEX_BIN" == /* ]]; then
  printf '%s\n' "$CODEX_BIN" > "$INSTALL_DIR/codex-path"
  chmod 600 "$INSTALL_DIR/codex-path"
else
  rm -f "$INSTALL_DIR/codex-path"
fi

echo "Using node: $NODE_BIN ($("$NODE_BIN" --version 2>/dev/null || echo unknown))"
if [[ "$NODE_UNTESTED" == "1" ]]; then
  echo "注意：安裝時未能完成一次 Claude 官方用量查詢，Claude 百分比可能顯示 n/a。"
  echo "      可執行 $INSTALL_DIR/scripts/usage-summary.js --quota-only --refresh-claude --text 看失敗原因。"
fi

cat > "$INSTALL_DIR/App/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.agentusage.widget</string>
  <key>CFBundleName</key>
  <string>AgentUsageWidget</string>
  <key>CFBundleExecutable</key>
  <string>AgentUsageWidget</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
PLIST

# Same Swift source the packaged .app is built from: it resolves node and
# usage-summary.js at runtime, so nothing needs interpolating here.
cat > "$INSTALL_DIR/Sources/AgentUsageWidget/main.swift" <<'SWIFT'
import AppKit
import ApplicationServices

struct UsageSummary: Decodable { let generatedAt: String; let claude: ClaudeSummary; let codex: CodexSummary; let gemini: GeminiSummary?; let muse: MuseSummary? }
// Meta Muse：數字來自資料檔（手動 usage-summary.js --set-muse、Muse 自動回報經取單程式寫入、或按「更新」時讀 Muse 設定頁；source 分別是 manual_file／muse_report／muse_button）。
// 沒有資料檔時 installed 為 false，整塊不顯示；百分比照面板慣例顯示「剩下多少」。
struct MuseSummary: Decodable { let installed: Bool?; let available: Bool?; let source: String?; let observedAt: String?; let stale: Bool?; let week: MuseLimit?; let extra: MuseExtra?; let error: String? }
struct MuseLimit: Decodable { let usedPercent: Double?; let remainingPercent: Double?; let resetsAt: Double? }
struct MuseExtra: Decodable { let usedPercent: Double?; let remainingPercent: Double?; let remainingTokens: Double? }
// Gemini（Antigravity）：只有本機找得到 agy 時 installed 才是 true；舊版腳本沒有這個鍵就整塊不顯示。
struct GeminiSummary: Decodable { let installed: Bool?; let available: Bool?; let observedAt: String?; let fiveHour: GeminiLimit?; let week: GeminiLimit?; let attemptState: String?; let refresh: String?; let error: String?; let lastError: String?; let signedOut: Bool? }
struct GeminiLimit: Decodable { let remainingPercent: Double?; let resetsAt: Double? }
struct ClaudeSummary: Decodable { let official: ClaudeOfficial? }
struct ClaudeOfficial: Decodable { let source: String?; let available: Bool?; let fetchedAt: String?; let cache: String?; let error: String?; let fiveHour: ClaudeLimit?; let weekAll: ClaudeLimit?; let weekScoped: ClaudeScopedLimit? }
struct ClaudeLimit: Decodable { let usedPercent: Double?; let resetsAt: Double? }
// The scoped weekly window names its own model, so the row label comes from the data
// rather than being hardcoded — it reads "Fable" or "Sonnet" depending on the account.
struct ClaudeScopedLimit: Decodable { let usedPercent: Double?; let resetsAt: Double?; let label: String? }
struct CodexSummary: Decodable { let rateLimits: RateLimits?; let official: CodexOfficial? }
// available with a nil window means the plan genuinely has no such limit — distinct from
// being unable to read it, which leaves available false.
struct CodexOfficial: Decodable {
    let source: String?; let fetchedAt: String?; let cache: String?; let error: String?; let available: Bool?; let fiveHour: CodexLimit?; let week: CodexLimit?
    // True only when the key is present and literally null. A missing key (older script,
    // partial output) is "unknown", which must keep the 5-hour row on screen as --%.
    let fiveHourExplicitlyNull: Bool
    private enum CodingKeys: String, CodingKey { case source, fetchedAt, cache, error, available, fiveHour, week }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        fetchedAt = try c.decodeIfPresent(String.self, forKey: .fetchedAt)
        cache = try c.decodeIfPresent(String.self, forKey: .cache)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        available = try c.decodeIfPresent(Bool.self, forKey: .available)
        fiveHour = try c.decodeIfPresent(CodexLimit.self, forKey: .fiveHour)
        week = try c.decodeIfPresent(CodexLimit.self, forKey: .week)
        fiveHourExplicitlyNull = c.contains(.fiveHour) ? ((try? c.decodeNil(forKey: .fiveHour)) ?? false) : false
    }
}
struct CodexLimit: Decodable { let usedPercent: Double?; let resetsAt: Double? }
struct RateLimits: Decodable { let primary: RateLimitWindow?; let secondary: RateLimitWindow? }
struct RateLimitWindow: Decodable { let used_percent: Double?; let resets_at: Double?; let observed_at: Double? }

enum Language: String, CaseIterable {
    case auto = "auto"
    case zhHant = "zh-Hant"
    case english = "en"

    private static let preferenceKey = "language"

    static var preference: Language {
        get { Language(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: preferenceKey) }
    }

    // `auto` follows the system; the explicit cases resolve to themselves. Anything that
    // is not Chinese falls to English rather than to the project's own zh-first default,
    // because a Japanese or German system reading Chinese labels is worse than English.
    var resolved: Language {
        guard self == .auto else { return self }
        return (Locale.preferredLanguages.first ?? "en").hasPrefix("zh") ? .zhHant : .english
    }
}

// Every user-visible string in one place. Because Strings has no defaults, the compiler
// refuses a language that is missing a field — a translation cannot be left half-done.
struct Strings {
    // Section headings are just the service name: the bar already says "what is left", so
    // repeating "quota left" on every block was noise.
    let codexTitle: String
    let claudeTitle: String
    let geminiTitle: String
    // Gemini 查詢很慢，在背景跑；標題右側說明正在查，而不是看起來像壞掉。
    let geminiQuerying: String
    // 讀不到新數字時：未登入就直說，否則標出上次成功的時間，不一直停在「查詢中」。
    let geminiSignedOut: String
    let geminiLast: (String) -> String
    // Muse：手動紀錄的時間、超過 36 小時的過舊標示、額外符元列名稱與剩餘量。
    let museTitle: String
    let museExtra: String
    let museManual: (String) -> String
    let museReported: (String) -> String
    let museOld: (String) -> String
    // 按「更新」讀 Muse 設定頁：成功標「讀取 HH:mm」；失敗時標題右側一句短原因，右鍵選單有完整說明。
    let museRead: (String) -> String
    let museNotes: [String: String]
    let museNoteDetails: [String: String]
    let museOpenAccessibility: String
    let tokensLeft: (String) -> String
    let tokenAmount: (Double) -> String
    let fiveHour: String
    let oneWeek: String
    // Reset times inside the next day read as "in 4h"; anything later as a date.
    let minutesLater: (Int) -> String
    let hoursLater: (Int) -> String
    let updating: String
    let updateFailed: String
    let lastUpdated: (String) -> String
    let dataTime: (String) -> String
    let recordedTime: (String) -> String
    let staleData: String
    let refreshTooltip: String
    let refreshNow: String
    let listSeparator: String
    let languageMenu: String
    let languageAuto: String
    let languageZhHant: String
    let languageEnglish: String
    let launchAtLogin: String
    let installSkill: String
    let installSkillDone: (String) -> String
    let installSkillFailed: String
    let openWebsite: String
    let quit: String
    let restart: String
    // Passed through to usage-summary.js --lang so its --text output matches the widget.
    let scriptLang: String

    static let zhHant = Strings(
        codexTitle: "Codex",
        claudeTitle: "Claude",
        geminiTitle: "Gemini",
        geminiQuerying: "查詢中",
        geminiSignedOut: "未登入",
        geminiLast: { "上次 \($0)" },
        museTitle: "Muse",
        museExtra: "額外",
        museManual: { "手動 \($0)" },
        museReported: { "Muse 回報 \($0)" },
        museOld: { "過舊 \($0)" },
        museRead: { "讀取 \($0)" },
        museNotes: [
            "noPermission": "需輔助使用權限", "notRunning": "Muse 開不起來", "noWindow": "Muse 視窗沒出來",
            "otherDialog": "Muse 有對話框", "notFound": "讀不到用量", "badValue": "數值不合理",
            "writeFailed": "存檔失敗", "notClosed": "設定頁沒關上",
        ],
        museNoteDetails: [
            "noPermission": "Muse：小工具還沒有「輔助使用」權限，讀不到 Muse 設定頁。請到 系統設定 > 隱私權與安全性 > 輔助使用 打開 AgentUsageWidget。畫面上是上次的數字。",
            "notRunning": "Muse：Muse 沒開，小工具試著在背景開啟但沒成功（可能沒安裝），這次沒有讀。畫面上是上次的數字。",
            "noWindow": "Muse：小工具在背景叫 Muse 視窗，但 10 秒內沒出來，這次沒有讀，已還原原本狀態。畫面上是上次的數字。",
            "otherDialog": "Muse：Muse 畫面上開著別的對話框或設定分頁，為了不打擾就沒有讀。關掉後再按一次更新。",
            "notFound": "Muse：設定頁裡找不到用量那幾行（Muse 可能停在登入或歡迎頁，或還沒載入完），這次沒有更新。畫面上是上次的數字。",
            "badValue": "Muse：讀到的用量格式或數字不合理，沒有採用。畫面上是上次的數字。",
            "writeFailed": "Muse：讀到了，但存檔失敗。畫面上是上次的數字。",
            "notClosed": "Muse：用量已更新，但小工具開的設定頁沒能自動關上，請在 Muse 按 Esc 關掉。",
        ],
        museOpenAccessibility: "開啟輔助使用設定…",
        tokensLeft: { "剩\($0)" },
        tokenAmount: { value in
            if value >= 1e8 { let n = value / 1e8; return (n >= 100 || n == n.rounded() ? String(format: "%.0f", n) : String(format: "%.1f", n)) + "億" }
            if value >= 1e4 { return String(format: "%.0f", value / 1e4) + "萬" }
            return String(format: "%.0f", value)
        },
        fiveHour: "5 小時",
        oneWeek: "1 週",
        minutesLater: { "\($0) 分後" },
        hoursLater: { "\($0) 小時後" },
        updating: "更新中…",
        updateFailed: "更新失敗",
        lastUpdated: { "更新 \($0)" },
        dataTime: { $0 },
        recordedTime: { "紀錄 \($0)" },
        staleData: "舊資料",
        refreshTooltip: "重新抓取數據",
        refreshNow: "立即刷新",
        listSeparator: "、",
        languageMenu: "語言",
        languageAuto: "跟隨系統",
        languageZhHant: "繁體中文",
        languageEnglish: "English",
        launchAtLogin: "開機自動啟動",
        installSkill: "安裝 Skill 到 Claude Code / Codex",
        installSkillDone: { "Skill 已安裝到 \($0)" },
        installSkillFailed: "Skill 安裝失敗",
        openWebsite: "說明網站",
        quit: "結束",
        restart: "重新啟動小工具",
        scriptLang: "zh"
    )

    static let english = Strings(
        codexTitle: "Codex",
        claudeTitle: "Claude",
        geminiTitle: "Gemini",
        geminiQuerying: "querying",
        geminiSignedOut: "signed out",
        geminiLast: { "last \($0)" },
        museTitle: "Muse",
        museExtra: "Extra",
        museManual: { "manual \($0)" },
        museReported: { "Muse report \($0)" },
        museOld: { "old \($0)" },
        museRead: { "read \($0)" },
        museNotes: [
            "noPermission": "needs Accessibility", "notRunning": "Muse won't open", "noWindow": "no Muse window",
            "otherDialog": "Muse dialog open", "notFound": "usage not found", "badValue": "odd values",
            "writeFailed": "save failed", "notClosed": "settings left open",
        ],
        museNoteDetails: [
            "noPermission": "Muse: the widget has no Accessibility permission, so it cannot read Muse settings. Turn on AgentUsageWidget in System Settings > Privacy & Security > Accessibility. The numbers shown are from the last read.",
            "notRunning": "Muse: Muse was not running and the widget could not open it in the background (maybe not installed), nothing was read. The numbers shown are from the last read.",
            "noWindow": "Muse: the widget asked Muse for a window in the background, but none appeared within 10 seconds. Nothing was read and Muse was put back as it was. The numbers shown are from the last read.",
            "otherDialog": "Muse: another Muse dialog or settings tab is open, so the widget left it alone. Close it and refresh again.",
            "notFound": "Muse: the usage lines were not found in Muse settings (Muse may be on its sign-in or welcome screen, or still loading), nothing was updated. The numbers shown are from the last read.",
            "badValue": "Muse: the usage text looked wrong, so it was not used. The numbers shown are from the last read.",
            "writeFailed": "Muse: read the usage but could not save it. The numbers shown are from the last read.",
            "notClosed": "Muse: usage updated, but the settings page the widget opened did not close. Press Esc in Muse.",
        ],
        museOpenAccessibility: "Open Accessibility settings…",
        tokensLeft: { "\($0) left" },
        tokenAmount: { value in
            if value >= 1e9 { let n = value / 1e9; return (n >= 100 || n == n.rounded() ? String(format: "%.0f", n) : String(format: "%.1f", n)) + "B" }
            if value >= 1e6 { return String(format: "%.0f", value / 1e6) + "M" }
            if value >= 1e3 { return String(format: "%.0f", value / 1e3) + "K" }
            return String(format: "%.0f", value)
        },
        fiveHour: "5 hours",
        oneWeek: "1 week",
        minutesLater: { "in \($0)m" },
        hoursLater: { "in \($0)h" },
        updating: "Updating…",
        updateFailed: "Update failed",
        lastUpdated: { "Updated \($0)" },
        dataTime: { $0 },
        recordedTime: { "recorded \($0)" },
        staleData: "stale",
        refreshTooltip: "Fetch the latest numbers",
        refreshNow: "Refresh now",
        listSeparator: ", ",
        languageMenu: "Language",
        languageAuto: "Follow system",
        languageZhHant: "繁體中文",
        languageEnglish: "English",
        launchAtLogin: "Launch at login",
        installSkill: "Install skill for Claude Code / Codex",
        installSkillDone: { "Skill installed to \($0)" },
        installSkillFailed: "Skill install failed",
        openWebsite: "Help website",
        quit: "Quit",
        restart: "Restart widget",
        scriptLang: "en"
    )

    // Explicit lookup, so callers that need a language other than the active one (the layout
    // check measures both) never have to write the preference to read its strings.
    static func about(_ language: Language) -> Strings {
        language.resolved == .english ? .english : .zhHant
    }

    // In-memory language override for --check-row-toggle only: it lets the check switch
    // languages without writing UserDefaults (see the --check-layout note on why that leaks).
    static var checkOverride: Language?
    static var current: Strings { about(checkOverride ?? Language.preference) }
}

// One source of truth for the layout grid: every row is the same height and the same
// pitch apart, and all sections derive from the same paddings, so no gap can drift.
// Compact glass layout (2026-12): each row is label | capsule bar | reset hint | percent.
private enum Metrics {
    // Everything scales with the menu bar's own font size, read at run time: the smallest
    // text on the panel is never smaller than the menu bar text. The grid was designed at
    // a 10.5pt base, so each dimension is that design value times base / 10.5.
    static func pt(_ value: CGFloat) -> CGFloat { (value * TypeScale.scale).rounded() }
    static let width: CGFloat = pt(252)
    static let padding: CGFloat = pt(12)
    // Also the bottom padding: the last row sits exactly this far above the bottom edge.
    static let topPadding: CGFloat = pt(10)
    static let titleHeight: CGFloat = pt(14)
    static let titleGap: CGFloat = pt(3)
    static let sectionGap: CGFloat = pt(5)
    static let rowHeight: CGFloat = pt(14)
    static let rowPitch: CGFloat = pt(16)
    static let cornerRadius: CGFloat = pt(16)
    // Compact target from the original design (200pt at the 10.5pt base), scaled alike.
    static let heightTarget: CGFloat = pt(200)

    // Text columns are sized from the longest string they must hold in either language,
    // measured in the font actually drawn, so a bigger menu bar font never truncates.
    private static func fit(_ texts: [String], _ font: NSFont) -> CGFloat {
        ceil(texts.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0) + 4
    }
    private static let both = [Strings.zhHant, Strings.english]

    // Header row: service name on the left; on the Codex row the right side carries the
    // panel-wide status text and the refresh icon, on the others the data time.
    static let iconSize: CGFloat = pt(12)
    static let statusMaxWidth: CGFloat = fit(both.flatMap { [$0.updating, $0.updateFailed, $0.lastUpdated("23:59")] }, Fonts.meta)
    // Codex title carries an optional inline suffix ("· stale", "· recorded 23:59").
    static let titleWidth: CGFloat = width - 2 * padding - statusMaxWidth - iconSize - pt(6)
    static let nameWidth: CGFloat = pt(120)
    static let metaWidth: CGFloat = fit(both.flatMap { [$0.dataTime("23:59"), $0.staleData, $0.geminiQuerying, $0.geminiSignedOut, $0.geminiLast("23:59"), $0.geminiLast("12/31"), $0.museManual("23:59"), $0.museManual("12/31"), $0.museReported("23:59"), $0.museReported("12/31"), $0.museOld("12/31"), $0.museRead("23:59"), $0.museRead("12/31")] + Array($0.museNotes.values) }, Fonts.meta)

    // Row columns, left to right.
    static let labelX: CGFloat = padding
    static let labelWidth: CGFloat = max(pt(44), fit(both.flatMap { [$0.fiveHour, $0.oneWeek, $0.museExtra] } + ["Sonnet"], Fonts.rowLabel))
    static let barX: CGFloat = labelX + labelWidth + pt(4)
    static let barHeight: CGFloat = pt(4)
    static let percentWidth: CGFloat = fit(["100%"], Fonts.percent)
    static let percentX: CGFloat = width - padding - percentWidth
    static let resetWidth: CGFloat = fit(both.flatMap { [$0.minutesLater(59), $0.hoursLater(23), $0.tokensLeft($0.tokenAmount(99.9e8))] } + ["12/31"], Fonts.reset)
    static let resetX: CGFloat = percentX - pt(4) - resetWidth
    static let barWidth: CGFloat = resetX - pt(6) - barX

    static var codexRowsTop: CGFloat { topPadding + titleHeight + titleGap }
    // 2 when the Codex plan has a 5-hour window (or it is still unknown), 1 when the live
    // data says the plan has none: the 5-hour row is then removed and everything below it,
    // plus the panel's own height, moves up by one row pitch.
    static var codexRowCount: Int = 2
    static var dividerTop: CGFloat { codexRowsTop + rowPitch * CGFloat(codexRowCount - 1) + rowHeight + sectionGap }
    static var claudeTitleTop: CGFloat { dividerTop + 1 + sectionGap }
    static var claudeRowsTop: CGFloat { claudeTitleTop + titleHeight + titleGap }
    static var claudeBottom: CGFloat { claudeRowsTop + rowPitch * 2 + rowHeight }
    // Gemini 區塊（分隔線、標題、5 小時與 1 週兩行）只在本機有 agy 時加在 Claude 下方。
    static var geminiVisible: Bool = false
    static var geminiDividerTop: CGFloat { claudeBottom + sectionGap }
    static var geminiTitleTop: CGFloat { geminiDividerTop + 1 + sectionGap }
    static var geminiRowsTop: CGFloat { geminiTitleTop + titleHeight + titleGap }
    static var geminiBottom: CGFloat { geminiVisible ? geminiRowsTop + rowPitch + rowHeight : claudeBottom }
    // Muse 區塊（分隔線、標題、1 週與額外符元兩行）只在有手動資料檔時接在最下面。
    static var museVisible: Bool = false
    static var museDividerTop: CGFloat { geminiBottom + sectionGap }
    static var museTitleTop: CGFloat { museDividerTop + 1 + sectionGap }
    static var museRowsTop: CGFloat { museTitleTop + titleHeight + titleGap }
    static var museBlockHeight: CGFloat { museRowsTop + rowPitch + rowHeight - geminiBottom }
    static var height: CGFloat { (museVisible ? museRowsTop + rowPitch + rowHeight : geminiBottom) + topPadding }
    static var lastRowIndex: Int { museVisible ? 8 : (geminiVisible ? 6 : 4) }

    // AppKit's origin is bottom-left; the grid above is written top-down.
    static func flip(_ top: CGFloat, _ height: CGFloat) -> CGFloat { self.height - top - height }
    static var codexTitleY: CGFloat { flip(topPadding, titleHeight) }
    static var dividerY: CGFloat { flip(dividerTop, 1) }
    static var claudeTitleY: CGFloat { flip(claudeTitleTop, titleHeight) }
    static var geminiDividerY: CGFloat { flip(geminiDividerTop, 1) }
    static var geminiTitleY: CGFloat { flip(geminiTitleTop, titleHeight) }
    static var museDividerY: CGFloat { flip(museDividerTop, 1) }
    static var museTitleY: CGFloat { flip(museTitleTop, titleHeight) }
    // Index 0 is the Codex 5-hour row, 1 the Codex weekly row, 2...4 the Claude rows, 5 and 6
    // the Gemini 5-hour and weekly rows. With a single Codex row the weekly row takes the first slot (the hidden
    // 5-hour row shares it).
    static func rowY(_ index: Int) -> CGFloat {
        let top = index < 2
            ? codexRowsTop + CGFloat(codexRowCount == 2 ? index : 0) * rowPitch
            : (index >= 7 ? museRowsTop + CGFloat(index - 7) * rowPitch
               : (index >= 5 ? geminiRowsTop + CGFloat(index - 5) * rowPitch : claudeRowsTop + CGFloat(index - 2) * rowPitch))
        return flip(top, rowHeight)
    }
}

// The panel's base text size is the menu bar's font size (13pt on a default Mac), read at
// run time rather than hard-coded. Read once at launch; a change applies on restart.
private enum TypeScale {
    static let base: CGFloat = max(NSFont.menuBarFont(ofSize: 0).pointSize, 10)
    static let scale: CGFloat = base / 10.5
}

// Type scale, kept in one place so --check-layout measures exactly what is drawn.
// Row labels, times, status and the "—" use the menu bar size; service names and
// percentages one point larger, to keep the hierarchy.
private enum Fonts {
    static let title = NSFont.systemFont(ofSize: TypeScale.base + 1, weight: .semibold)
    static let meta = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.base, weight: .regular)
    static let rowLabel = NSFont.systemFont(ofSize: TypeScale.base, weight: .medium)
    static let reset = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.base, weight: .regular)
    // SF Pro Rounded with equal-width digits, so "8%" and "100%" share one right edge.
    static let percent: NSFont = {
        let size = TypeScale.base + 1
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded),
              let font = NSFont(descriptor: rounded, size: size) else { return base }
        return font
    }()
}

// Unknown values: a dim dash and no bar, instead of "--%" filling the row.
private enum Placeholder {
    static let percent = "—"
    static let reset = ""
}

// Quiet text tones. Light glass keeps the system tertiary grey; on the see-through dark
// glass that grey washes out, so dark mode uses brighter fixed whites instead.
private enum Palette {
    private static func dark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
    // Data time, reset hints, "Updated hh:mm".
    static let faint = NSColor(name: nil) { dark($0) ? NSColor.white.withAlphaComponent(0.72) : .tertiaryLabelColor }
    // Row labels that have data: brighter than the time text so the hierarchy holds.
    static let rowLabel = NSColor(name: nil) { dark($0) ? NSColor.white.withAlphaComponent(0.85) : .secondaryLabelColor }
    // Unknown rows: label and the "—".
    static let dim = NSColor(name: nil) { dark($0) ? NSColor.white.withAlphaComponent(0.5) : .tertiaryLabelColor }
}

fileprivate func makeLabel(_ font: NSFont, color: NSColor) -> NSTextField {
    let label = NSTextField(labelWithString: "")
    label.font = font
    label.textColor = color
    label.backgroundColor = .clear
    label.isBordered = false
    label.lineBreakMode = .byTruncatingTail
    // The see-through background can let light wallpaper wash out grey text on dark glass:
    // a very faint shadow keeps it legible there, and resolves to nothing in light mode.
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -0.5)
    shadow.shadowBlurRadius = 1.5
    shadow.shadowColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor.black.withAlphaComponent(0.45) : .clear
    }
    label.shadow = shadow
    return label
}

private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

// Thin capsule showing the REMAINING share, in one neutral tone (no status colours):
// near-opaque white on a faint white track on dark glass; on light glass white would
// vanish, so the fill becomes a strong label tone instead. Drawn in draw(_:) so it resolves against
// the current light/dark appearance on every redraw.
final class CapsuleBar: NSView {
    var fraction: Double? { didSet { if fraction != oldValue { needsDisplay = true } } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let fraction else { return }
        let height = Metrics.barHeight
        let track = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.12)).setFill()
        NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).fill()
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0 else { return }
        // Never thinner than a dot, so 1% is still visible as "almost empty".
        let width = max(track.width * CGFloat(clamped), height)
        (dark ? NSColor.white.withAlphaComponent(0.92) : NSColor.labelColor.withAlphaComponent(0.78)).setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: width, height: height),
                     xRadius: height / 2, yRadius: height / 2).fill()
    }
}

// One quota row: label | capsule bar | reset hint | percent.
final class QuotaRow {
    let label = makeLabel(Fonts.rowLabel, color: Palette.rowLabel)
    let bar = CapsuleBar()
    let reset = makeLabel(Fonts.reset, color: Palette.faint)
    let percent = makeLabel(Fonts.percent, color: .labelColor)

    var views: [NSView] { [label, bar, reset, percent] }

    init() {
        reset.alignment = .right
        percent.alignment = .right
        percent.stringValue = Placeholder.percent
        reset.stringValue = Placeholder.reset
    }

    func add(to parent: NSView, y: CGFloat) {
        for view in views { parent.addSubview(view) }
        place(y: y)
    }

    func place(y: CGFloat) {
        label.frame = NSRect(x: Metrics.labelX, y: y, width: Metrics.labelWidth, height: Metrics.rowHeight)
        bar.frame = NSRect(x: Metrics.barX, y: y, width: Metrics.barWidth, height: Metrics.rowHeight)
        reset.frame = NSRect(x: Metrics.resetX, y: y, width: Metrics.resetWidth, height: Metrics.rowHeight)
        percent.frame = NSRect(x: Metrics.percentX, y: y, width: Metrics.percentWidth, height: Metrics.rowHeight)
    }

    func setHidden(_ hidden: Bool) {
        for view in views { view.isHidden = hidden }
    }

    // nil remaining = unknown: dim label, dash, no bar, no reset hint.
    func render(remaining: Double?, resetText: String) {
        let percentText = remaining.map { String(format: "%.0f%%", $0) } ?? Placeholder.percent
        let changed = percent.stringValue != percentText
        percent.stringValue = percentText
        reset.stringValue = remaining == nil ? Placeholder.reset : resetText
        bar.fraction = remaining.map { $0 / 100 }
        label.textColor = remaining == nil ? Palette.dim : Palette.rowLabel
        percent.textColor = remaining == nil ? Palette.dim : .labelColor
        // A short fade only when a number actually changes; nothing when motion is reduced.
        if changed, remaining != nil, !reduceMotion, percent.window?.isVisible == true {
            percent.alphaValue = 0.35
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                percent.animator().alphaValue = 1
            }
        }
    }
}

// The panel never becomes active, and by default AppKit spends the first click in an
// inactive window on activation instead of delivering it. Accept it directly so a single
// click refreshes.
final class InstantButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// The widget must not intercept clicks meant for the desktop or the windows above it, so
// every point misses except the refresh control.
final class ClickThroughView: NSView {
    weak var clickableView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // A right-click anywhere on the widget must land, because an LSUIElement app has no
        // Dock icon and no menu bar item — this menu is the only place its settings can
        // live. Left-clicks keep falling through to whatever is behind the widget.
        if let event = NSApp.currentEvent {
            switch event.type {
            case .rightMouseDown, .rightMouseUp:
                return self
            case .leftMouseDown where event.modifierFlags.contains(.control):
                return self
            default:
                break
            }
        }
        guard let clickableView else { return nil }
        let local = convert(point, from: superview)
        // Slightly generous target: a 16pt glyph is hard to hit precisely.
        return clickableView.frame.insetBy(dx: -6, dy: -6).contains(local) ? clickableView : nil
    }

    // Popping the menu explicitly rather than relying on the view's `menu` property: the
    // panel is non-activating, so AppKit's automatic context-menu path is unreliable here.
    override func rightMouseDown(with event: NSEvent) {
        guard let menu else { return super.rightMouseDown(with: event) }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

// Where node and usage-summary.js live differs by distribution channel, so resolve both at
// runtime instead of baking absolute paths in at build time. That keeps ONE Swift source
// serving the packaged .app and the build-from-source install.
private enum Runtime {
    private static let bundledResources = Bundle.main.resourceURL

    static let sourceRoot: String = {
        let override = ProcessInfo.processInfo.environment["AGENT_USAGE_WIDGET_DIR"] ?? ""
        return override.isEmpty ? NSHomeDirectory() + "/.agent-usage-widget" : override
    }()

    static var scriptPath: String {
        if let url = bundledResources?.appendingPathComponent("usage-summary.js"),
           FileManager.default.isReadableFile(atPath: url.path) {
            return url.path
        }
        return sourceRoot + "/scripts/usage-summary.js"
    }

    // An absolute node is mandatory, not a nicety: launchd hands the widget a bare PATH
    // (/usr/bin:/bin:/usr/sbin:/sbin) with no node in it, and some node builds are refused
    // outright by the Claude usage endpoint — node 25 gets HTTP 403 where 20 and 22 get 200
    // with byte-identical cookies. The packaged bundle therefore carries its own known-good
    // node; the source install records the one its installer probed for.
    static var nodePath: String {
        if let url = bundledResources?.appendingPathComponent("node"),
           FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        // Read at each refresh rather than at build time, so re-running the installer to
        // pick a different node takes effect without recompiling the widget.
        if let recorded = try? String(contentsOfFile: sourceRoot + "/node-path", encoding: .utf8) {
            let trimmed = recorded.trimmingCharacters(in: .whitespacesAndNewlines)
            if FileManager.default.isExecutableFile(atPath: trimmed) { return trimmed }
        }
        return ""
    }

    // Carrying its own node is what distinguishes the installer-delivered app from the
    // build-from-source install, and the two need different start-at-login programs.
    static var isPackaged: Bool {
        guard let url = bundledResources?.appendingPathComponent("node") else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    // The skill ships inside the app so an installer-delivered copy can set up Claude Code
    // and Codex without the user cloning anything.
    static var bundledSkill: URL? {
        guard let url = bundledResources?.appendingPathComponent("skill", isDirectory: true),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static let websiteURL = "https://github.com/rex19938291-gif/agent-usage-widget-skill"
}

// 判斷「看不見要不要重開」的純邏輯，--check-visibility 會把各種情況全跑一遍。
struct VisibilityGuard {
    static let lastRestartKey = "lastVisibilityRestart"
    static let threshold = 3
    static let minimumGap: TimeInterval = 300
    private(set) var misses = 0

    // 回傳 true 表示現在該重開。sinceLastRestart：距離上次自動重開幾秒；nil 是沒重開過，負數是時鐘被往回調。
    mutating func step(visible: Bool, canJudge: Bool, busy: Bool, sinceLastRestart: TimeInterval?) -> Bool {
        guard canJudge, !visible else { misses = 0; return false }
        misses = min(misses + 1, Self.threshold)
        guard misses == Self.threshold, !busy else { return false }
        if let since = sinceLastRestart, since >= 0, since < Self.minimumGap { return false }
        return true
    }
}

// 螢幕現在顯示的是一般桌面還是全螢幕空間。公開 API 分不出「正在用全螢幕」和「視窗弄丟了」，
// 所以唯讀查系統的空間清單；查不到就回 nil，由呼叫端當成無法判斷。
private enum DesktopSpace {
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    static func isShowingDesktop(on screen: NSScreen) -> Bool? {
        guard let skyLight, let connection = dlsym(skyLight, "CGSMainConnectionID"),
              let copySpaces = dlsym(skyLight, "CGSCopyManagedDisplaySpaces"),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return nil }
        let cid = unsafeBitCast(connection, to: (@convention(c) () -> Int32).self)()
        let copy = unsafeBitCast(copySpaces, to: (@convention(c) (Int32) -> Unmanaged<CFArray>?).self)
        guard let displays = copy(cid)?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
        return currentSpaceIsDesktop(displays, uuid: uuid)
    }

    // 純函式（可測）。type 0 是一般桌面，4 是全螢幕。螢幕共用空間時識別碼是 "Main"。
    static func currentSpaceIsDesktop(_ displays: [[String: Any]], uuid: String?) -> Bool? {
        let match = displays.first { $0["Display Identifier"] as? String == uuid }
            ?? displays.first { $0["Display Identifier"] as? String == "Main" }
        guard let current = match?["Current Space"] as? [String: Any], let type = current["type"] as? Int else { return nil }
        return type == 0
    }
}

// 自動重開的紀錄，事後查得到是哪一次、什麼時候。只寫時間與視窗位置。
private enum VisibilityLog {
    static func write(_ message: String) {
        let url = URL(fileURLWithPath: Runtime.sourceRoot + "/visibility.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

// Start-at-login is a plain per-user LaunchAgent rather than SMAppService, because the
// packaged app is ad-hoc signed and SMAppService ties registration to a stable signing
// identity — it would break the moment the app is rebuilt.
private enum LoginItem {
    static let label = "com.agentusage.widget"

    static var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    // launchd 會把結束的小工具叫回來，所以選單要寫「重新啟動」而不是「結束」。
    // 要真的載入了才算；只有設定檔在，按下去就不會回來。
    static var keepsAlive: Bool { !Runtime.isPackaged && isEnabled && launchctl(["print", domain]) }

    // The packaged app launches its own binary. The source install goes through
    // run-widget.sh, which recompiles before launching — something the packaged app must
    // never do, since it ships without a Swift toolchain requirement.
    private static var program: String? {
        if Runtime.isPackaged { return Bundle.main.executableURL?.path }
        return Runtime.sourceRoot + "/run-widget.sh"
    }

    static func enable() throws {
        guard let program else {
            throw failure("could not resolve the widget's own executable path")
        }
        var plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": Runtime.isPackaged ? [program] : [program, "--supervise"],
            "RunAtLoad": true,
            // Aqua only: there is no desktop to draw on in an ssh or daemon context.
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": "/tmp/agent-usage-widget-launchd.out.log",
            "StandardErrorPath": "/tmp/agent-usage-widget-launchd.err.log",
        ]
        // 原始碼版的 run-widget.sh --supervise 會一直等到小工具結束，launchd 再把它叫回來。
        // 打包版直接執行 App，下面的 bootout 會先結束自己，所以維持原本只在登入時啟動。
        if !Runtime.isPackaged { plist["KeepAlive"] = true }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plistURL)
        // bootout first: bootstrap fails outright if the label is already loaded, which is
        // exactly the case when the plist is being rewritten to a new program path.
        launchctl(["bootout", domain])
        guard launchctl(["bootstrap", "gui/\(getuid())", plistURL.path]) else {
            // 沒載入就不要留著設定檔，免得選單顯示已開啟。
            try? FileManager.default.removeItem(at: plistURL)
            throw failure("launchctl refused to load \(plistURL.path)")
        }
    }

    static func disable() throws {
        // 先刪檔再卸載：小工具若正好由 launchd 直接執行，卸載會結束自己，後面就來不及刪。
        if isEnabled { try FileManager.default.removeItem(at: plistURL) }
        launchctl(["bootout", domain])
    }

    private static var domain: String { "gui/\(getuid())/\(label)" }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        // 直接丟掉輸出：launchctl print 會列出環境變數，裡面可能有登入憑證。
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return false
        }
        return process.terminationStatus == 0
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "AgentUsageWidget", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private enum SkillInstaller {
    // Both hosts read skills from the same layout, so one bundled copy serves both.
    private static let hosts = [(directory: ".claude", name: "Claude Code"), (directory: ".codex", name: "Codex")]

    // Returns the hosts it installed into. Only hosts that are actually present get a skills
    // directory: creating ~/.codex for someone who has never installed Codex would leave
    // litter behind and imply support that isn't there.
    static func install() throws -> [String] {
        guard let source = Runtime.bundledSkill else {
            throw failure("this build carries no bundled skill")
        }
        let fileManager = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory())
        var installed: [String] = []

        for host in hosts {
            let hostRoot = home.appendingPathComponent(host.directory)
            guard fileManager.fileExists(atPath: hostRoot.path) else { continue }
            let destination = hostRoot.appendingPathComponent("skills/agent-usage-widget-skill")
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Replace wholesale: copying over an older version would leave files that the
            // new one has dropped, and the skill is small enough that this is cheap.
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: source, to: destination)
            installed.append(host.name)
        }

        guard !installed.isEmpty else {
            throw failure("neither ~/.claude nor ~/.codex exists — install Claude Code or Codex first")
        }
        return installed
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "AgentUsageWidget", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - 按「更新」時讀 Muse 設定頁（輔助使用）
//
// 只在使用者按「更新」（或右鍵「立即刷新」）時執行；背景 60 秒重整從不呼叫。
// Muse 沒開、視窗關了、全部縮到 Dock 或 App 隱藏時，先在背景（不搶前景）把視窗叫出來再讀；
// 讀完（含失敗、逾時）一律還原：自己開的視窗按關閉鈕關掉、放出來的縮回去、隱藏的藏回去、前景換回來，不結束 App。
// 只存取 com.meta.endo；只按兩個東西：選單「Muse > 設定」、設定清單裡標題剛好是「一般」的按鈕，
// 讀完用 Esc（只送給 Muse）關掉自己開的設定頁。使用者原本就開著的設定頁不關、不切分頁。
// 只讀 AXApplicationDialog（設定對話框）裡的字，聊天區不在對話框內所以不會讀到；
// 而且只保留下面幾種格式的字交給 usage-summary.js --set-muse-ax 檢查，其他字不留、不記錄、不輸出。
enum MuseAX {
    static let bundleID = "com.meta.endo"
    static let accessibilitySettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

    // 結果代碼（面板顯示與 --check-muse-ax 共用）。
    enum Outcome: Equatable {
        case read([String], closedOk: Bool)
        case noPermission, notRunning, noWindow, otherDialog, notFound
    }

    private static let patterns: [NSRegularExpression] = [
        #"^[^\s]{1,16}方案$"#,
        #"^每週上限會於\s?\d{1,2}月\d{1,2}日重設$"#,
        #"^已使用\s?\d{1,3}%$"#,
        #"^額外符元$"#,
        #"^已使用\s?\d{1,3}%（剩餘\s?[\d,.]+\s?(億|萬)?\s?個符元）$"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let marker = try! NSRegularExpression(pattern: #"^每週上限會於\s?\d{1,2}月\d{1,2}日重設$"#)

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    static func keep(_ text: String) -> Bool { text.count <= 60 && patterns.contains { matches($0, text) } }
    static func isMarker(_ text: String) -> Bool { matches(marker, text) }

    // 純函式（可測）：每個對話框依畫面順序的字 → 只有「剛好一個對話框、裡面剛好一行重設字」才回傳過濾後的字。
    static func pickSettingsTexts(_ dialogs: [[String]]) -> [String]? {
        let hits = dialogs.filter { $0.filter(isMarker).count == 1 }
        guard hits.count == 1, dialogs.filter({ $0.contains(where: isMarker) }).count == 1 else { return nil }
        let kept = hits[0].filter(keep)
        return kept.count <= 20 ? kept : nil
    }

    // MARK: AX helpers
    private static func attr(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    private static func children(_ element: AXUIElement) -> [AXUIElement] { (attr(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    private static func string(_ element: AXUIElement, _ name: String) -> String { (attr(element, name) as? String) ?? "" }

    // 視窗裡所有設定對話框（AXApplicationDialog），不往對話框外的聊天內容收字。
    private static func dialogs(_ app: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var visited = 0
        func walk(_ element: AXUIElement, _ depth: Int) {
            visited += 1
            guard visited <= 8000, depth <= 60 else { return }
            if string(element, kAXSubroleAttribute) == "AXApplicationDialog" { found.append(element); return }
            for child in children(element) { walk(child, depth + 1) }
        }
        for window in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { walk(window, 0) }
        return found
    }
    // 對話框裡的字（AXValue），依畫面順序。只在記憶體裡，呼叫端立刻過濾。
    private static func texts(_ dialog: AXUIElement) -> [String] {
        var out: [String] = []
        var visited = 0
        func walk(_ element: AXUIElement, _ depth: Int) {
            visited += 1
            guard visited <= 3000, depth <= 40 else { return }
            if string(element, kAXRoleAttribute) == "AXStaticText" { let value = string(element, kAXValueAttribute); if !value.isEmpty { out.append(value) } }
            for child in children(element) { walk(child, depth + 1) }
        }
        walk(dialog, 0)
        return out
    }
    private static func settingsMenuItem(_ app: AXUIElement) -> AXUIElement? {
        guard let barValue = attr(app, kAXMenuBarAttribute) else { return nil }
        let bar = barValue as! AXUIElement
        let items = children(bar)
        // 第 0 個是蘋果選單，第 1 個是 App 選單（標題 Muse）。
        guard items.count > 1, string(items[1], kAXTitleAttribute) == "Muse" else { return nil }
        for menu in children(items[1]) {
            for item in children(menu) where ["設定", "設定…", "設定⋯", "Settings", "Settings…"].contains(string(item, kAXTitleAttribute)) {
                return item
            }
        }
        return nil
    }
    private static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }
    private static func sendEscape(_ pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] { CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: down)?.postToPid(pid) }
    }

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    // 純函式（可測）：依按下更新當時的 Muse 狀態，決定要怎麼在背景把視窗叫出來。
    struct Prep: Equatable { var launch = false, unhide = false, unminimizeFirst = false, reopen = false }
    static func plan(running: Bool, hidden: Bool, windows: Int, minimized: Int) -> Prep {
        var p = Prep()
        if !running { p.launch = true; return p }      // App 沒開：背景開啟（不搶前景），開出來的視窗都是自己的
        if hidden { p.unhide = true }                    // 隱藏：先取消隱藏，讀完再藏回去
        if windows == 0 { p.reopen = true }              // 視窗用關閉鈕關了：背景重新開啟喚回主視窗
        else if minimized >= windows { p.unminimizeFirst = true } // 全部縮到 Dock：放出第一個，讀完再縮回去
        return p
    }

    // 呼叫前的狀態與自己做過的動作；不論成功或失敗都靠它還原。
    private final class Restore {
        var hide = false
        var reminimize: AXUIElement?
        var windowsBefore: [AXUIElement] = []
        var openedWindows = false
        var front: NSRunningApplication?
    }

    private static func axWindows(_ app: AXUIElement) -> [AXUIElement] { (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] }
    private static func isMinimized(_ window: AXUIElement) -> Bool { (attr(window, kAXMinimizedAttribute) as? Bool) == true }
    private static func visibleWindows(_ app: AXUIElement) -> [AXUIElement] { axWindows(app).filter { !isMinimized($0) } }
    private static func isEnabled(_ element: AXUIElement) -> Bool { (attr(element, kAXEnabledAttribute) as? Bool) ?? true }

    // 背景開啟（或對開著的 App 送「重新開啟」叫回主視窗），activates = false 不搶前景；最多等 seconds 秒。
    private static func openInBackground(seconds: TimeInterval) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        let done = DispatchSemaphore(value: 0)
        var ok = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in ok = app != nil && error == nil; done.signal() }
        return done.wait(timeout: .now() + seconds) == .success && ok
    }

    // 換回原本的前景 App（Muse 自己跑到前面時）。
    private static func restoreFront(_ front: NSRunningApplication?) {
        guard let front, front.bundleIdentifier != bundleID, !front.isTerminated else { return }
        for _ in 0..<4 {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != bundleID { return }
            front.activate()
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    // 還原：自己開出來的視窗按關閉鈕關掉、放出來的縮回 Dock、原本隱藏的藏回去、前景換回來。
    // 原本就開著的視窗不動；App 原本沒開的也不結束。回傳自己開的視窗是否都關掉了。
    @discardableResult
    private static func restore(_ r: Restore, _ running: NSRunningApplication?, _ app: AXUIElement?) -> Bool {
        var allClosed = true
        if let app, r.openedWindows {
            for _ in 0..<3 {
                let mine = axWindows(app).filter { w in !r.windowsBefore.contains { CFEqual($0, w) } }
                if mine.isEmpty { break }
                allClosed = false
                for window in mine {
                    if let button = attr(window, kAXCloseButtonAttribute) { _ = press(button as! AXUIElement) }
                }
                for _ in 0..<6 {
                    Thread.sleep(forTimeInterval: 0.25)
                    if axWindows(app).allSatisfy({ w in r.windowsBefore.contains { CFEqual($0, w) } }) { allClosed = true; break }
                }
                if allClosed { break }
            }
        }
        if let window = r.reminimize { AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) }
        if r.hide, let running, !running.isTerminated { running.hide() }
        restoreFront(r.front)
        return allClosed
    }

    // 在背景執行緒呼叫。叫出視窗最多約 10 秒，讀設定頁最多約 8 秒，關頁與還原約 3 秒。
    static func read(promptForPermission: Bool) -> Outcome {
        guard isTrusted(prompt: promptForPermission) else { return .noPermission }
        let r = Restore()
        r.front = NSWorkspace.shared.frontmostApplication
        var running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated })
        var app = running.map { AXUIElementCreateApplication($0.processIdentifier) }
        if let app { AXUIElementSetMessagingTimeout(app, 2.0) }
        let before = app.map(axWindows) ?? []
        let prep = plan(running: running != nil, hidden: running?.isHidden == true,
                        windows: before.count, minimized: before.filter(isMinimized).count)
        r.windowsBefore = before
        let readyDeadline = Date().addingTimeInterval(10)

        // 1. 在背景把視窗叫出來。
        if prep.launch {
            r.openedWindows = true
            guard openInBackground(seconds: 10) else { restoreFront(r.front); return .notRunning }
            while running == nil, Date() < readyDeadline {
                running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated })
                if running == nil { Thread.sleep(forTimeInterval: 0.25) }
            }
            guard let launched = running else { restoreFront(r.front); return .notRunning }
            app = AXUIElementCreateApplication(launched.processIdentifier)
            AXUIElementSetMessagingTimeout(app!, 2.0)
        }
        guard let running, let app else { return .notRunning }
        if prep.unhide { r.hide = true; running.unhide() }
        if prep.unminimizeFirst, let first = before.first {
            r.reminimize = first
            AXUIElementSetAttributeValue(first, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        if prep.reopen {
            r.openedWindows = true
            _ = openInBackground(seconds: 3)
        }
        // 等到有看得到的視窗、而且「Muse > 設定」選單可以按（剛開的 App 選單會晚一點才好）。
        // 原本就開著對話框（例如設定頁）時選單可能是灰的，這時直接往下讀，不等選單。
        // Muse 16.0 實測：視窗用關閉鈕關掉後，背景開啟叫不回視窗，但按「Muse > 設定」會連主視窗一起開出來
        // （Muse 會跑到前面，下面立刻換回）。所以自己叫視窗時，2 秒內沒出來就改按「設定」（本來就要按的那一項）。
        var item: AXUIElement? = nil
        var ready = false
        var pressedSettings = false
        let fallbackAt = Date().addingTimeInterval(2)
        while Date() < readyDeadline {
            if !visibleWindows(app).isEmpty {
                if pressedSettings { ready = true; break }
                if let found = settingsMenuItem(app), isEnabled(found) { item = found; ready = true; break }
                if !dialogs(app).isEmpty { ready = true; break }
            } else if r.openedWindows, !pressedSettings, Date() >= fallbackAt,
                      let found = settingsMenuItem(app), isEnabled(found), press(found) {
                item = found
                pressedSettings = true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        // 自己叫出來的視窗：前景立刻換回（設定頁之後靠關閉鈕連視窗一起關）。
        // 原本就開著的視窗：設定頁要靠 Esc 關，而 Muse 在背景時 Esc 關不掉（2026-12-12 實測），所以等關完才換回。
        if r.openedWindows { restoreFront(r.front) }
        guard ready else {
            restore(r, running, app)
            return visibleWindows(app).isEmpty ? .noWindow : .notFound
        }

        let outcome = readSettings(app, running, item, fresh: prep != Prep(), alreadyPressed: pressedSettings)
        let closedMine = restore(r, running, app)
        // 設定頁開在自己叫出來的視窗裡：視窗關掉，設定頁也跟著關了。
        if case .read(let picked, let closedOk) = outcome, !closedOk, r.openedWindows, closedMine { return .read(picked, closedOk: true) }
        return outcome
    }

    // 視窗已就緒後，照原流程讀設定頁。fresh＝視窗是剛叫出來的，內容可能還沒載入，選單按了沒反應要重試。
    // alreadyPressed＝叫視窗時已經按過「設定」，畫面上的設定頁是自己開的，直接等它載入。
    private static func readSettings(_ app: AXUIElement, _ running: NSRunningApplication, _ item: AXUIElement?, fresh: Bool, alreadyPressed: Bool) -> Outcome {
        // 1. 原本就開著設定頁：直接讀，不關。開著別的對話框：不碰。
        if !alreadyPressed {
            let before = dialogs(app)
            if !before.isEmpty {
                if let picked = pickSettingsTexts(before.map(texts)) { return .read(picked, closedOk: true) }
                return .otherDialog
            }
        }
        // 2. 用選單開設定頁（輔助使用動作）。沒反應就在期限內重按（只在畫面上還沒有對話框時）。
        guard let item, alreadyPressed || press(item) else { return .notFound }
        var picked: [String]? = nil
        var pressedGeneral = false
        var lastPress = Date()
        let deadline = Date().addingTimeInterval(fresh ? 8 : 4)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            let open = dialogs(app)
            if let found = pickSettingsTexts(open.map(texts)) { picked = found; break }
            // 設定頁停在清單時，只按標題剛好是「一般」的那一顆。登入頁、歡迎頁沒有這顆，就不按任何東西。
            if !pressedGeneral, open.count == 1, string(open[0], kAXTitleAttribute) == "設定",
               let general = children(open[0]).first(where: { string($0, kAXRoleAttribute) == "AXButton" && string($0, kAXTitleAttribute) == "一般" }) {
                pressedGeneral = press(general)
            }
            if open.isEmpty, Date().timeIntervalSince(lastPress) >= 1.5, let again = settingsMenuItem(app), isEnabled(again) {
                _ = press(again)
                lastPress = Date()
            }
        }
        // 3. 關掉自己開的設定頁（Esc 只送給 Muse），最多試兩次。
        var closed = false
        for _ in 0..<2 where !closed {
            if dialogs(app).isEmpty { closed = true; break }
            sendEscape(running.processIdentifier)
            for _ in 0..<6 { Thread.sleep(forTimeInterval: 0.25); if dialogs(app).isEmpty { closed = true; break } }
        }
        // 讀不到絕不當 0%：交給呼叫端回「讀不到用量」，保留舊數字。
        guard let picked else { return .notFound }
        return .read(picked, closedOk: closed)
    }
}

final class UsageWidget: NSObject, NSApplicationDelegate {
    private var panel: NSPanel!
    private var visual: ClickThroughView!
    // Frosted background as its own bottom layer, so its opacity can drop (more see-through)
    // without fading the text and bars drawn above it.
    private let glass = NSVisualEffectView()
    static let glassOpacity: CGFloat = 0.7
    private let divider = NSBox()
    private var timer: Timer?
    private var isRefreshing = false
    // 使用者按「更新」時會去讀 Muse 設定頁並還原它的視窗；這段期間不能自動重開。
    private var manualRefreshInFlight = false
    private var visibilityGuard = VisibilityGuard()
    private var visibilityTimer: Timer?
    private var reportedUnknownSpace = false
    private var drillSignal: DispatchSourceSignal?
    private var pendingManualRefresh = false
    private var activeRefreshToken: UUID?
    private var lastCompletedAt: Date?
    // Kept so a language change can re-render the numbers already on screen instead of
    // waiting for the next 60-second refresh.
    private var lastSummary: UsageSummary?
    // Set when the latest read failed and cleared only by the next successful read. While
    // set, re-rendering (a language switch) must not bring back numbers from lastSummary.
    private var lastRefreshFailed = false
    // 最近一次按「更新」讀 Muse 的結果代碼（nil＝成功）；10 分鐘後不再顯示。只在主執行緒讀寫。
    private var museNote: (code: String, at: Date)?
    // 沒權限時系統的「打開系統設定」提示每次啟動只跳一次。
    private var musePermissionPrompted = false

    // Codex heading: name plus an optional inline suffix (stale / recorded time).
    private let titleLabel = makeLabel(Fonts.title, color: .labelColor)
    // Panel-wide status ("Updated 14:47" / "Updating…" / "Update failed"), beside the icon.
    private let updatedLabel = makeLabel(Fonts.meta, color: Palette.faint)
    private let claudeTitle = makeLabel(Fonts.title, color: .labelColor)
    private let claudeMeta = makeLabel(Fonts.meta, color: Palette.faint)
    private let geminiDivider = NSBox()
    private let geminiTitle = makeLabel(Fonts.title, color: .labelColor)
    private let geminiMeta = makeLabel(Fonts.meta, color: Palette.faint)
    private let museDivider = NSBox()
    private let museTitle = makeLabel(Fonts.title, color: .labelColor)
    private let museMeta = makeLabel(Fonts.meta, color: Palette.faint)
    private let codexFive = QuotaRow()
    private let codexWeek = QuotaRow()
    private let claudeFive = QuotaRow()
    private let claudeWeek = QuotaRow()
    // Same type scale as the other rows: this row is one more quota window, not a footnote.
    private let claudeScoped = QuotaRow()
    private let geminiFive = QuotaRow()
    private let geminiWeek = QuotaRow()
    private let museWeek = QuotaRow()
    private let museExtra = QuotaRow()
    private let refreshButton = InstantButton()

    // Field accessors kept under their long-standing names; the row-toggle check reads them.
    private var codexFiveLabel: NSTextField { codexFive.label }
    private var codexFivePercent: NSTextField { codexFive.percent }
    private var codexFiveReset: NSTextField { codexFive.reset }
    private var codexWeekPercent: NSTextField { codexWeek.percent }
    private var codexWeekReset: NSTextField { codexWeek.reset }
    private var claudeFivePercent: NSTextField { claudeFive.percent }
    private var claudeFiveReset: NSTextField { claudeFive.reset }
    private var claudeWeekPercent: NSTextField { claudeWeek.percent }
    private var claudeWeekReset: NSTextField { claudeWeek.reset }
    private var claudeScopedLabel: NSTextField { claudeScoped.label }
    private var claudeScopedPercent: NSTextField { claudeScoped.percent }
    private var claudeScopedReset: NSTextField { claudeScoped.reset }
    private var geminiFiveLabel: NSTextField { geminiFive.label }
    private var geminiFivePercent: NSTextField { geminiFive.percent }
    private var geminiFiveReset: NSTextField { geminiFive.reset }
    private var geminiWeekLabel: NSTextField { geminiWeek.label }
    private var geminiWeekPercent: NSTextField { geminiWeek.percent }
    private var geminiWeekReset: NSTextField { geminiWeek.reset }

    // Grid order: index i of this array sits at Metrics.rowY(i).
    private var rows: [QuotaRow] { [codexFive, codexWeek, claudeFive, claudeWeek, claudeScoped, geminiFive, geminiWeek, museWeek, museExtra] }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // launchd can start the widget while a copy opened from /Applications is already
        // running; two identical panels stacked on the desktop read as a rendering bug.
        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
               .contains(where: { $0 != NSRunningApplication.current }) {
            NSApp.terminate(nil)
            return
        }
        buildPanel()
        // A display added, removed or rearranged moves the visible frame: re-anchor.
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        refresh(forceClaude: true)
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh(forceClaude: true) }
        startVisibilityGuard()
    }

    // MARK: 看不見就自己重開
    //
    // 程式活著不代表桌面上看得到。每 10 秒問系統一次「這個視窗現在有沒有顯示」，連續 3 次沒有就整個重開。
    // 重開而不是就地修：視窗被系統收進別的空間後，還會留下分隔線之類的殘骸，結束程式才會一起清掉。
    private func startVisibilityGuard() {
        visibilityTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.checkVisibility() }
        // 演習：`pkill -USR1 -x AgentUsageWidget` 會故意弄丟視窗，用來驗證真的會自己回來。
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            VisibilityLog.write("演習：故意把視窗弄丟")
            self?.panel.orderOut(nil)
        }
        source.resume()
        drillSignal = source
    }

    private func checkVisibility() {
        let last = UserDefaults.standard.object(forKey: VisibilityGuard.lastRestartKey) as? Date
        let restart = visibilityGuard.step(visible: isPanelOnScreen(), canJudge: canJudgeVisibility(),
                                           busy: manualRefreshInFlight,
                                           sinceLastRestart: last.map { Date().timeIntervalSince($0) })
        if restart { relaunchBecauseInvisible() }
    }

    private func isPanelOnScreen() -> Bool {
        guard !panel.styleMask.contains(.fullScreen),
              NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }),
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return windows.contains { ($0[kCGWindowNumber as String] as? Int) == panel.windowNumber }
    }

    // 螢幕睡著、鎖定、切到別的使用者、正在用全螢幕 App 時，看不到是正常的，不能拿來判斷。
    // 全螢幕期間真的弄丟，會在回到一般桌面約 30 秒後修好——那時才看得到桌面，也才有差。
    private func canJudgeVisibility() -> Bool {
        guard !NSScreen.screens.isEmpty, CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true else { return false }
        guard session["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) }) ?? NSScreen.screens[0]
        guard let onDesktop = DesktopSpace.isShowingDesktop(on: screen) else {
            if !reportedUnknownSpace {
                reportedUnknownSpace = true
                VisibilityLog.write("查不到目前是桌面還是全螢幕，自動檢查停用")
            }
            return false
        }
        return onDesktop
    }

    private func relaunchBecauseInvisible() {
        // 先安排好接手的人，才結束自己；安排不成就留著，下次再試。
        // launchd 通常會立刻重開；15 秒後這一手只在 launchd 沒接手時才有作用（已經在跑就什麼都不做）。
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "sleep 15; exec /usr/bin/open -g \"$1\"", "sh", Bundle.main.bundlePath]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do { try helper.run() } catch {
            VisibilityLog.write("桌面上看不到小工具，但安排重開失敗，先不結束")
            return
        }
        UserDefaults.standard.set(Date(), forKey: VisibilityGuard.lastRestartKey)
        UserDefaults.standard.synchronize()
        VisibilityLog.write("程式還在但桌面上看不到，自動重開（視窗 \(panel.frame)）")
        exit(0)
    }

    // Stretchable rounded mask: it clips the glass to the corner radius AND gives the
    // window server the shape for the soft drop shadow.
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    private func buildPanel(show: Bool = true) {
        let frame = NSRect(x: 18, y: 18, width: Metrics.width, height: Metrics.height)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Above the Finder's desktop-icon window, not just the desktop: that window spans
        // the whole screen and, being higher, swallowed every click aimed at the widget
        // even though it is transparent. Still far below .normal, so real app windows keep
        // covering the widget as before.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        // .fullScreenNone is what keeps macOS from pulling the panel into a Split View tile.
        // Without it the window server tags this panel as tileable like any app window: on
        // 2026-12-23 two full-screen spaces were merged in Mission Control, the panel was taken
        // as a tile, and when that tile dissolved it belonged to no space at all — the process
        // kept running with nothing on the desktop. (.fullScreenDisallowsTiling alone does not
        // clear the tag; measured.)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // No shadow and no rim: the panel is a borderless, see-through pane.
        panel.hasShadow = false
        // Mouse events must reach the refresh button, so the panel cannot ignore them
        // wholesale. ClickThroughView below re-establishes click-through everywhere
        // except the button, keeping the widget out of the way of real windows.
        panel.ignoresMouseEvents = false

        // Translucent glass: behind-window blur of the desktop at reduced opacity, rounded,
        // no outline. Semantic text colours on top keep light and dark appearances legible.
        visual = ClickThroughView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height))
        glass.frame = visual.bounds
        glass.autoresizingMask = [.width, .height]
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.maskImage = UsageWidget.roundedMask(radius: Metrics.cornerRadius)
        glass.alphaValue = UsageWidget.glassOpacity
        visual.addSubview(glass)

        titleLabel.frame = NSRect(x: Metrics.padding, y: Metrics.codexTitleY, width: Metrics.titleWidth, height: Metrics.titleHeight)
        visual.addSubview(titleLabel)

        refreshButton.isBordered = false
        refreshButton.bezelStyle = .inline
        refreshButton.imagePosition = .imageOnly
        refreshButton.imageScaling = .scaleProportionallyDown
        refreshButton.contentTintColor = .secondaryLabelColor
        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)
        visual.addSubview(refreshButton)
        visual.clickableView = refreshButton
        visual.menu = contextMenu

        updatedLabel.alignment = .right
        visual.addSubview(updatedLabel)

        codexFive.add(to: visual, y: Metrics.rowY(0))
        codexWeek.add(to: visual, y: Metrics.rowY(1))
        for box in [divider, geminiDivider, museDivider] {
            box.boxType = .separator
            visual.addSubview(box)
        }
        divider.frame = NSRect(x: Metrics.padding, y: Metrics.dividerY, width: Metrics.width - Metrics.padding * 2, height: 1)

        claudeTitle.frame = NSRect(x: Metrics.padding, y: Metrics.claudeTitleY, width: Metrics.nameWidth, height: Metrics.titleHeight)
        visual.addSubview(claudeTitle)
        claudeMeta.alignment = .right
        claudeMeta.frame = NSRect(x: Metrics.width - Metrics.padding - Metrics.metaWidth, y: Metrics.claudeTitleY, width: Metrics.metaWidth, height: Metrics.titleHeight)
        visual.addSubview(claudeMeta)
        claudeFive.add(to: visual, y: Metrics.rowY(2))
        claudeWeek.add(to: visual, y: Metrics.rowY(3))
        claudeScoped.add(to: visual, y: Metrics.rowY(4))

        geminiDivider.frame = NSRect(x: Metrics.padding, y: Metrics.geminiDividerY, width: Metrics.width - Metrics.padding * 2, height: 1)
        geminiTitle.frame = NSRect(x: Metrics.padding, y: Metrics.geminiTitleY, width: Metrics.nameWidth, height: Metrics.titleHeight)
        visual.addSubview(geminiTitle)
        geminiMeta.alignment = .right
        geminiMeta.frame = NSRect(x: Metrics.width - Metrics.padding - Metrics.metaWidth, y: Metrics.geminiTitleY, width: Metrics.metaWidth, height: Metrics.titleHeight)
        visual.addSubview(geminiMeta)
        geminiFive.add(to: visual, y: Metrics.rowY(5))
        geminiWeek.add(to: visual, y: Metrics.rowY(6))
        for view in geminiViews { view.isHidden = !Metrics.geminiVisible }

        museDivider.frame = NSRect(x: Metrics.padding, y: Metrics.museDividerY, width: Metrics.width - Metrics.padding * 2, height: 1)
        museTitle.frame = NSRect(x: Metrics.padding, y: Metrics.museTitleY, width: Metrics.nameWidth, height: Metrics.titleHeight)
        visual.addSubview(museTitle)
        museMeta.alignment = .right
        museMeta.frame = NSRect(x: Metrics.width - Metrics.padding - Metrics.metaWidth, y: Metrics.museTitleY, width: Metrics.metaWidth, height: Metrics.titleHeight)
        visual.addSubview(museMeta)
        museWeek.add(to: visual, y: Metrics.rowY(7))
        museExtra.add(to: visual, y: Metrics.rowY(8))
        for view in museViews { view.isHidden = !Metrics.museVisible }


        claudeScopedLabel.stringValue = "Sonnet"
        for row in rows { row.render(remaining: nil, resetText: Placeholder.reset) }
        applyLanguage()

        panel.contentView = visual
        positionTopLeft()
        guard show else { return }
        panel.orderFront(nil)
        panel.orderBack(nil)
    }

    // Every language-dependent string is set from here — on launch and again on each
    // language change — so a switch cannot leave half the panel in the previous language.
    private func applyLanguage() {
        let strings = Strings.current
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: strings.refreshTooltip)?
            .withSymbolConfiguration(.init(pointSize: Metrics.pt(10), weight: .semibold))
        refreshButton.toolTip = strings.refreshTooltip
        claudeTitle.stringValue = strings.claudeTitle
        geminiTitle.stringValue = strings.geminiTitle
        codexFive.label.stringValue = strings.fiveHour
        codexWeek.label.stringValue = strings.oneWeek
        claudeFive.label.stringValue = strings.fiveHour
        claudeWeek.label.stringValue = strings.oneWeek
        geminiFive.label.stringValue = strings.fiveHour
        geminiWeek.label.stringValue = strings.oneWeek
        museTitle.stringValue = strings.museTitle
        museWeek.label.stringValue = strings.oneWeek
        museExtra.label.stringValue = strings.museExtra
        // The Codex title carries a data-age suffix and the status line a timestamp, so both
        // are re-rendered from the last summary rather than reset to their initial text —
        // switching language must not look like the numbers went stale.
        if lastRefreshFailed {
            renderAllUnknown()
            if isRefreshing { setStatus(strings.updating) }
        } else if let lastSummary {
            // Re-rendering cached data may keep an already-hidden row hidden, but must never
            // hide a row that loading or a failed read has just brought back.
            updateUI(lastSummary, allowHidingCodexFiveHour: Metrics.codexRowCount == 1)
            if isRefreshing { setStatus(strings.updating) }
        } else {
            setCodexTitle(suffix: nil)
            setStatus(strings.updating)
        }
    }

    // "Codex" in the heading style, plus an optional quieter inline suffix.
    private func setCodexTitle(suffix: String?) {
        let text = NSMutableAttributedString(string: Strings.current.codexTitle,
                                             attributes: [.font: Fonts.title, .foregroundColor: NSColor.labelColor])
        if let suffix, !suffix.isEmpty {
            text.append(NSAttributedString(string: "  " + suffix,
                                           attributes: [.font: Fonts.meta, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        titleLabel.attributedStringValue = text
    }

    // Shows or removes the Codex 5-hour row. Every y in the grid is measured from the panel's
    // bottom edge, so a height change re-places every element; the panel's top edge stays
    // where it was so the widget shrinks upward-anchored instead of jumping.
    private func setCodexFiveHourVisible(_ visible: Bool) {
        let count = visible ? 2 : 1
        codexFive.setHidden(!visible)
        guard count != Metrics.codexRowCount else { return }
        Metrics.codexRowCount = count
        relayoutPanel()
    }

    // 顯示或移除 Gemini 區塊（本機有沒有 agy 決定），面板高度跟著變、左上角錨點不動。
    private var geminiViews: [NSView] {
        [geminiDivider, geminiTitle, geminiMeta] + geminiFive.views + geminiWeek.views
    }

    private var museViews: [NSView] {
        [museDivider, museTitle, museMeta] + museWeek.views + museExtra.views
    }

    private func setMuseVisible(_ visible: Bool) {
        for view in museViews { view.isHidden = !visible }
        guard visible != Metrics.museVisible else { return }
        Metrics.museVisible = visible
        relayoutPanel()
    }

    private func setGeminiVisible(_ visible: Bool) {
        for view in geminiViews { view.isHidden = !visible }
        guard visible != Metrics.geminiVisible else { return }
        Metrics.geminiVisible = visible
        relayoutPanel()
    }

    // Re-places every element after the panel height changed (Codex 5-hour row or Gemini block).
    private func relayoutPanel() {
        let top = panel.frame.maxY
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - Metrics.height, width: Metrics.width, height: Metrics.height), display: false)
        // Re-anchor to the corner after every height change; keeping only the old top
        // edge drifted the panel away from the menu bar.
        positionTopLeft()
        visual.frame = NSRect(x: 0, y: 0, width: Metrics.width, height: Metrics.height)
        titleLabel.frame.origin.y = Metrics.codexTitleY
        for (index, row) in rows.enumerated() { row.place(y: Metrics.rowY(index)) }
        divider.frame.origin.y = Metrics.dividerY
        claudeTitle.frame.origin.y = Metrics.claudeTitleY
        claudeMeta.frame.origin.y = Metrics.claudeTitleY
        geminiDivider.frame.origin.y = Metrics.geminiDividerY
        geminiTitle.frame.origin.y = Metrics.geminiTitleY
        geminiMeta.frame.origin.y = Metrics.geminiTitleY
        museDivider.frame.origin.y = Metrics.museDividerY
        museTitle.frame.origin.y = Metrics.museTitleY
        museMeta.frame.origin.y = Metrics.museTitleY
        layOutStatusRow()
        visual.needsDisplay = true
    }

    // Every failed read puts the Codex 5-hour row back as unknown: a hidden row
    // must only ever mean fresh data said "this plan has no 5-hour window".
    private func showCodexFiveHourUnknown() {
        setCodexFiveHourVisible(true)
        codexFive.render(remaining: nil, resetText: Placeholder.reset)
    }

    // Loading keeps whatever the row showed last: restoring it here made the panel jump
    // between four and five rows on every 60-second refresh. Failure, stale or unavailable
    // data restore it instead (refreshFailedUI / updateUI).
    private func beginLoadingUI() {
        setStatus(Strings.current.updating)
        refreshButton.alphaValue = 0.4
    }

    // A failed read means every number on screen is unknown, not "the last good value".
    private func refreshFailedUI() {
        lastRefreshFailed = true
        renderAllUnknown()
    }

    private func renderAllUnknown() {
        let strings = Strings.current
        showCodexFiveHourUnknown()
        for row in [codexWeek, claudeFive, claudeWeek, claudeScoped, geminiFive, geminiWeek, museWeek, museExtra] {
            row.render(remaining: nil, resetText: Placeholder.reset)
        }
        museMeta.stringValue = strings.staleData
        museMeta.textColor = .secondaryLabelColor
        setCodexTitle(suffix: strings.staleData)
        claudeMeta.stringValue = strings.staleData
        geminiMeta.stringValue = strings.staleData
        claudeMeta.textColor = .secondaryLabelColor
        geminiMeta.textColor = .secondaryLabelColor
        setStatus(strings.updateFailed)
    }

    private func refreshSucceeded(_ summary: UsageSummary) {
        lastRefreshFailed = false
        lastCompletedAt = Date()
        updateUI(summary)
    }

    // Drives the row through every transition on a never-shown panel and reports any step
    // whose row count, visibility or cell text is wrong. Used by --check-row-toggle.
    func runRowToggleCheck() -> [String] {
        buildPanel(show: false)
        var problems: [String] = []
        // After every four/five-row switch the panel must still sit 18 points inside the
        // top-left corner of the visible frame.
        func anchored() -> Bool {
            guard let visible = NSScreen.main?.visibleFrame else { return true }
            return abs(panel.frame.maxY - (visible.maxY - 18)) < 0.5 && abs(panel.frame.minX - (visible.minX + 18)) < 0.5
        }
        func expect(_ step: String, rows: Int, percent: String? = nil, reset: String? = nil,
                    allUnknown: Bool = false, claudeFive: String? = nil, fiveLabel: String? = nil) {
            let hidden = codexFiveLabel.isHidden
            let others = [codexWeekPercent, claudeFivePercent, claudeWeekPercent, claudeScopedPercent,
                          codexWeekReset, claudeFiveReset, claudeWeekReset, claudeScopedReset]
            let ok = Metrics.codexRowCount == rows
                && (!allUnknown || others.allSatisfy { $0.stringValue == Placeholder.percent || $0.stringValue == Placeholder.reset })
                && (claudeFive == nil || claudeFivePercent.stringValue == claudeFive)
                && (fiveLabel == nil || codexFiveLabel.stringValue == fiveLabel) && hidden == (rows == 1)
                && codexFivePercent.isHidden == hidden && codexFiveReset.isHidden == hidden && codexFive.bar.isHidden == hidden
                && panel.frame.height == Metrics.height
                && anchored()
                && (percent == nil || codexFivePercent.stringValue == percent)
                && (reset == nil || codexFiveReset.stringValue == reset)
            print(String(format: "%-40s rows=%d hidden=%@ percent=%@ reset=%@ height=%.0f minX=%.0f maxY=%.0f  %@",
                         (step as NSString).utf8String!, Metrics.codexRowCount, hidden ? "yes" : "no",
                         codexFivePercent.stringValue, codexFiveReset.stringValue, panel.frame.height,
                         panel.frame.minX, panel.frame.maxY, ok ? "ok" : "PROBLEM"))
            if !ok { problems.append(step) }
        }
        let now = ISO8601DateFormatter().string(from: Date())
        let old = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-7200))
        func summary(_ codexOfficial: String, at: String, claude: String = "null") -> UsageSummary {
            let json = """
            {"generatedAt":"\(at)","claude":{"official":\(claude)},
             "codex":{"rateLimits":{"primary":{"used_percent":40,"resets_at":2000000000},"secondary":{"used_percent":10,"resets_at":2000000000}},
                      "official":\(codexOfficial)}}
            """
            return try! JSONDecoder().decode(UsageSummary.self, from: Data(json.utf8))
        }
        let noWindow = summary(#"{"source":"live","available":true,"fetchedAt":"\#(now)","fiveHour":null,"week":{"usedPercent":10}}"#, at: now)
        let missingKey = summary(#"{"source":"live","available":true,"fetchedAt":"\#(now)","week":{"usedPercent":10}}"#, at: now)
        let claudeFresh = #"{"source":"oauth_usage","available":true,"fetchedAt":"\#(now)","fiveHour":{"usedPercent":30,"resetsAt":2000000000},"weekAll":{"usedPercent":20,"resetsAt":2000000000},"weekScoped":{"usedPercent":10,"resetsAt":2000000000,"label":"Fable"}}"#
        let withWindow = summary(#"{"source":"live","available":true,"fetchedAt":"\#(now)","fiveHour":{"usedPercent":40},"week":{"usedPercent":10}}"#, at: now, claude: claudeFresh)
        let staleNoWindow = summary(#"{"source":"live","available":true,"fetchedAt":"\#(old)","fiveHour":null,"week":{"usedPercent":10}}"#, at: old)
        let unavailable = summary(#"{"source":"live","available":false,"fetchedAt":"\#(now)","fiveHour":null}"#, at: now)
        let topBefore = panel.frame.maxY
        expect("initial (loading)", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset)
        refreshSucceeded(noWindow); expect("fresh data, fiveHour explicitly null", rows: 1)
        if panel.frame.maxY != topBefore { problems.append("top edge moved when hiding") }
        beginLoadingUI(); expect("refresh started keeps four rows", rows: 1)
        applyLanguage(); expect("language switch while loading", rows: 1)
        refreshSucceeded(noWindow); expect("fresh no-window again", rows: 1)
        applyLanguage(); expect("language switch while hidden", rows: 1)
        refreshFailedUI(); expect("child failed / timed out / bad output", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset)
        applyLanguage(); expect("language switch after failure", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset)
        refreshSucceeded(missingKey); expect("fiveHour key missing (unknown)", rows: 2, percent: "60%")
        refreshSucceeded(staleNoWindow); expect("stale data with null fiveHour", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset)
        refreshSucceeded(unavailable); expect("official unavailable", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset)
        refreshSucceeded(noWindow); expect("fresh no-window before recovery", rows: 1)
        refreshSucceeded(withWindow); expect("plan has 5-hour window again", rows: 2, percent: "60%")
        // Numbers on screen -> failed read -> switch through both languages: still unknown.
        refreshFailedUI(); expect("numbers then failed read", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset, allUnknown: true)
        if rows.contains(where: { $0.bar.fraction != nil }) { problems.append("unknown row still draws a bar") }
        Strings.checkOverride = .zhHant; applyLanguage()
        expect("failed, switched to zh-Hant", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset, allUnknown: true, fiveLabel: Strings.about(.zhHant).fiveHour)
        Strings.checkOverride = .english; applyLanguage()
        expect("failed, switched to English", rows: 2, percent: Placeholder.percent, reset: Placeholder.reset, allUnknown: true, fiveLabel: Strings.about(.english).fiveHour)
        refreshSucceeded(withWindow); expect("next successful read clears failure", rows: 2, percent: "60%", claudeFive: "70%")
        // The capsule shows the remaining share: 60% left fills 0.6 of the track.
        if codexFive.bar.fraction != 0.6 || claudeFive.bar.fraction != 0.7 { problems.append("bar fraction does not match remaining") }
        Strings.checkOverride = .zhHant; applyLanguage()
        expect("success, switched language keeps numbers", rows: 2, percent: "60%", claudeFive: "70%", fiveLabel: Strings.about(.zhHant).fiveHour)
        Strings.checkOverride = nil
        // Gemini 區塊：有 agy 才出現；過期、重設已過、讀取失敗都顯示未知；沒有 gemini 鍵就收起。
        func geminiSummary(_ gemini: String) -> UsageSummary {
            let json = """
            {"generatedAt":"\(now)","claude":{"official":\(claudeFresh)},
             "codex":{"rateLimits":{"primary":{"used_percent":40,"resets_at":2000000000},"secondary":{"used_percent":10,"resets_at":2000000000}},
                      "official":{"source":"live","available":true,"fetchedAt":"\(now)","fiveHour":{"usedPercent":40},"week":{"usedPercent":10}}},
             "gemini":\(gemini)}
            """
            return try! JSONDecoder().decode(UsageSummary.self, from: Data(json.utf8))
        }
        func expectGemini(_ step: String, shown: Bool, percent: String? = nil, reset: String? = nil, week: String? = nil) {
            let ok = Metrics.geminiVisible == shown && geminiTitle.isHidden == !shown && geminiFiveLabel.isHidden == !shown
                && geminiFivePercent.isHidden == !shown && geminiDivider.isHidden == !shown && geminiMeta.isHidden == !shown
                && geminiFive.bar.isHidden == !shown
                && panel.frame.height == Metrics.height && anchored()
                && geminiFiveLabel.frame.origin.y == Metrics.rowY(5) && geminiWeekLabel.frame.origin.y == Metrics.rowY(6)
                && claudeScopedLabel.frame.origin.y == Metrics.rowY(4) && geminiWeekLabel.isHidden == !shown
                && (percent == nil || geminiFivePercent.stringValue == percent)
                && (reset == nil || geminiFiveReset.stringValue == reset)
                && (week == nil || geminiWeekPercent.stringValue == week)
            print(String(format: "%-40s gemini=%@ 5h=%@ %@ week=%@ %@ height=%.0f  %@",
                         (step as NSString).utf8String!, shown ? "shown" : "hidden",
                         geminiFivePercent.stringValue, geminiFiveReset.stringValue,
                         geminiWeekPercent.stringValue, geminiWeekReset.stringValue, panel.frame.height, ok ? "ok" : "PROBLEM"))
            if !ok { problems.append(step) }
        }
        let fortyMinutesAgo = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-2400))
        let heightWithoutGemini = panel.frame.height
        refreshSucceeded(geminiSummary(#"{"installed":true,"available":true,"observedAt":"\#(now)","fiveHour":{"remainingPercent":96,"resetsAt":2000000000},"week":{"remainingPercent":98,"resetsAt":2000000000}}"#))
        expectGemini("gemini fresh", shown: true, percent: "96%", week: "98%")
        if panel.frame.maxY != topBefore { problems.append("top edge moved when showing Gemini") }
        if panel.frame.height <= heightWithoutGemini { problems.append("panel did not grow for Gemini") }
        refreshSucceeded(geminiSummary(#"{"installed":true,"available":true,"observedAt":"\#(fortyMinutesAgo)","fiveHour":{"remainingPercent":96,"resetsAt":2000000000}}"#))
        expectGemini("gemini older than 30 minutes", shown: true, percent: Placeholder.percent, reset: Placeholder.reset, week: Placeholder.percent)
        refreshSucceeded(geminiSummary(#"{"installed":true,"available":true,"observedAt":"\#(now)","fiveHour":{"remainingPercent":96,"resetsAt":1000000000},"week":{"remainingPercent":98,"resetsAt":2000000000}}"#))
        expectGemini("gemini 5h reset passed, week still valid", shown: true, percent: Placeholder.percent, reset: Placeholder.reset, week: "98%")
        refreshSucceeded(geminiSummary(#"{"installed":true,"available":false,"refresh":"started","fiveHour":{"remainingPercent":null,"resetsAt":null}}"#))
        expectGemini("gemini querying, no data yet", shown: true, percent: Placeholder.percent, reset: Placeholder.reset)
        if geminiMeta.stringValue != Strings.current.geminiQuerying { problems.append("gemini querying title") }
        refreshSucceeded(geminiSummary(#"{"installed":true,"available":false,"observedAt":"\#(fortyMinutesAgo)","refresh":"started","attemptState":"running","fiveHour":{"remainingPercent":null,"resetsAt":null}}"#))
        expectGemini("gemini stale shows last success", shown: true, percent: Placeholder.percent, reset: Placeholder.reset)
        if !geminiMeta.stringValue.hasPrefix(Strings.current.geminiLast("")) || geminiMeta.stringValue == Strings.current.geminiLast("") { problems.append("gemini last-success title") }
        refreshSucceeded(geminiSummary(#"{"installed":true,"available":false,"observedAt":"\#(fortyMinutesAgo)","lastError":"agy_not_signed_in","signedOut":true,"fiveHour":{"remainingPercent":null,"resetsAt":null}}"#))
        expectGemini("gemini signed out", shown: true, percent: Placeholder.percent, reset: Placeholder.reset)
        if geminiMeta.stringValue != Strings.current.geminiSignedOut { problems.append("gemini signed-out title") }
        refreshFailedUI(); expectGemini("gemini after failed read", shown: true, percent: Placeholder.percent, reset: Placeholder.reset, week: Placeholder.percent)
        refreshSucceeded(geminiSummary(#"{"installed":false}"#)); expectGemini("agy not installed", shown: false)
        refreshSucceeded(withWindow); expectGemini("older script without gemini key", shown: false)
        if panel.frame.height != heightWithoutGemini { problems.append("panel height not restored after hiding Gemini") }
        if panel.frame.maxY != topBefore { problems.append("top edge moved after restoring") }
        return problems
    }

    @objc private func screenParametersChanged() {
        positionTopLeft()
    }

    private func positionTopLeft() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.minX + 18, y: visible.maxY - size.height - 18))
    }

    @objc private func refreshTapped() {
        refresh(forceClaude: true, manual: true)
    }

    // MARK: - Context menu
    //
    // With no Dock icon and no menu bar item, this menu is the app's entire settings
    // surface: language, start-at-login, skill install and quit all live here.

    private lazy var contextMenu: NSMenu = {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }()

    // Rebuilt on every open rather than once at launch, so the language of the titles and
    // the state of the start-at-login checkmark are always current — the LaunchAgent can be
    // removed from outside the app.
    fileprivate func rebuildMenu(_ menu: NSMenu) {
        let strings = Strings.current
        menu.removeAllItems()
        menu.addItem(item(strings.refreshNow, #selector(refreshTapped)))
        // 最近一次讀 Muse 的完整原因，以及沒有權限時的設定入口。
        if let note = currentMuseNote, let detail = strings.museNoteDetails[note] {
            let info = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        }
        if (currentMuseNote == "noPermission" || lastSummary?.muse?.installed == true) && !MuseAX.isTrusted(prompt: false) {
            menu.addItem(item(strings.museOpenAccessibility, #selector(openAccessibilitySettings)))
        }

        let languageItem = NSMenuItem(title: strings.languageMenu, action: nil, keyEquivalent: "")
        let languageSubmenu = NSMenu()
        let choices: [(Language, String)] = [
            (.auto, strings.languageAuto),
            (.zhHant, strings.languageZhHant),
            (.english, strings.languageEnglish),
        ]
        for (language, title) in choices {
            let choice = item(title, #selector(languageSelected(_:)))
            choice.representedObject = language.rawValue
            choice.state = Language.preference == language ? .on : .off
            languageSubmenu.addItem(choice)
        }
        languageItem.submenu = languageSubmenu
        menu.addItem(languageItem)

        let loginItem = item(strings.launchAtLogin, #selector(toggleLaunchAtLogin))
        loginItem.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(loginItem)

        // Only offered by builds that carry the skill; the source install already put it in
        // place, so the item would be a no-op there.
        if Runtime.bundledSkill != nil {
            menu.addItem(item(strings.installSkill, #selector(installSkill)))
        }
        menu.addItem(item(strings.openWebsite, #selector(openWebsite)))
        menu.addItem(.separator())
        menu.addItem(item(LoginItem.keepsAlive ? strings.restart : strings.quit, #selector(quit)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func languageSelected(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let language = Language(rawValue: raw) else { return }
        Language.preference = language
        applyLanguage()
    }

    @objc private func toggleLaunchAtLogin() {
        let strings = Strings.current
        do {
            if LoginItem.isEnabled {
                try LoginItem.disable()
            } else {
                try LoginItem.enable()
            }
        } catch {
            presentAlert(strings.launchAtLogin, error.localizedDescription)
        }
    }

    @objc private func installSkill() {
        let strings = Strings.current
        do {
            let hosts = try SkillInstaller.install()
            presentAlert(strings.installSkillDone(hosts.joined(separator: strings.listSeparator)), "")
        } catch {
            presentAlert(strings.installSkillFailed, error.localizedDescription)
        }
    }

    @objc private func openWebsite() {
        guard let url = URL(string: Runtime.websiteURL) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func presentAlert(_ title: String, _ message: String) {
        // The panel is non-activating, so without this the alert can open behind whatever
        // window the user was working in and look like nothing happened.
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        if !message.isEmpty { alert.informativeText = message }
        alert.runModal()
    }

    private func setStatus(_ text: String) {
        updatedLabel.stringValue = text
        layOutStatusRow()
    }

    // The refresh icon sits at the right edge of the Codex heading; the status text is
    // right-aligned against it, measured so the pair stays tight whatever the text says.
    private func layOutStatusRow() {
        let iconSize = Metrics.iconSize
        let gap: CGFloat = 3
        let rightEdge = Metrics.width - Metrics.padding
        // sizeToFit, not attributedStringValue.size(): the latter omits the text field's own
        // insets, so the box came out narrower than the glyphs and clipped the timestamp.
        updatedLabel.sizeToFit()
        let fitted = updatedLabel.frame.size
        let textWidth = min(ceil(fitted.width) + 2, Metrics.statusMaxWidth)
        let textHeight = ceil(fitted.height)
        // Both boxes are centred on one shared centre line with the Codex heading.
        let centerY = Metrics.codexTitleY + Metrics.titleHeight / 2
        refreshButton.frame = NSRect(x: rightEdge - iconSize, y: centerY - iconSize / 2, width: iconSize, height: iconSize)
        updatedLabel.frame = NSRect(x: refreshButton.frame.minX - gap - textWidth, y: centerY - textHeight / 2, width: textWidth, height: textHeight)
    }

    private func refresh(forceClaude: Bool = false, manual: Bool = false) {
        if isRefreshing {
            if manual { pendingManualRefresh = true }
            beginLoadingUI()
            return
        }
        isRefreshing = true
        manualRefreshInFlight = manual
        let token = UUID()
        activeRefreshToken = token
        beginLoadingUI()
        // 只有使用者按「更新」才讀 Muse 設定頁；背景 60 秒重整（manual == false）從不碰 Muse。
        let readMuse = manual
        let promptMuse = manual && !musePermissionPrompted
        if promptMuse { musePermissionPrompted = true }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            if readMuse { self.readMuseSettings(prompt: promptMuse) }
            let process = Process()
            // Last-resort env lookup only if neither the bundle nor node-path yielded a
            // node — it works when run from a shell but not under launchd.
            let resolvedNode = Runtime.nodePath
            var arguments = [Runtime.scriptPath, "--quota-only"]
            if forceClaude { arguments.append("--refresh") }
            if manual { arguments.append("--manual") }
            if resolvedNode.isEmpty { arguments.insert("node", at: 0) }
            process.executableURL = URL(fileURLWithPath: resolvedNode.isEmpty ? "/usr/bin/env" : resolvedNode)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            // An unread stderr pipe can fill and block the child forever; discard it.
            process.standardError = FileHandle.nullDevice
            // Output is collected on the file handle's own queue, so a child writing more
            // than the pipe buffer never blocks against our wait for its exit.
            let reader = pipe.fileHandleForReading
            let outputLock = NSLock()
            var output = Data()
            let reachedEnd = DispatchSemaphore(value: 0)
            reader.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    reachedEnd.signal()
                } else {
                    outputLock.lock(); output.append(chunk); outputLock.unlock()
                }
            }
            let exited = DispatchGroup()
            exited.enter()
            process.terminationHandler = { _ in exited.leave() }
            do {
                try process.run()
            } catch {
                reader.readabilityHandler = nil
                try? reader.close()
                DispatchQueue.main.async {
                    self.refreshFailedUI()
                    self.finishRefresh(token)
                }
                return
            }
            // A hung child must not leave "Updating…" on screen. Its own requests time
            // out after 8 seconds each, so 45 seconds means it is stuck: ask it to stop,
            // and if it ignores that for 5 seconds, kill it outright. A manual refresh may
            // first let the Claude CLI renew its login (up to 60 seconds), so it gets 100.
            var timedOut = false
            if exited.wait(timeout: .now() + (manual ? 100 : 45)) == .timedOut {
                timedOut = true
                process.terminate()
                if exited.wait(timeout: .now() + 5) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + 5)
                }
            }
            // A descendant that inherited the pipe can keep it open after the child exits.
            // Give a normal exit 2 seconds to deliver the rest, then close our end anyway.
            if reachedEnd.wait(timeout: .now() + (timedOut ? 0 : 2)) == .timedOut {
                reader.readabilityHandler = nil
                try? reader.close()
            }
            outputLock.lock(); let data = output; outputLock.unlock()
            let succeeded = !timedOut && !process.isRunning && process.terminationStatus == 0
            DispatchQueue.main.async {
                if succeeded, let summary = try? JSONDecoder().decode(UsageSummary.self, from: data) {
                    self.refreshSucceeded(summary)
                } else {
                    self.refreshFailedUI()
                }
                self.finishRefresh(token)
            }
        }
    }

    // 背景執行緒：讀 Muse 設定頁 → 交 usage-summary.js --set-muse-ax 檢查並寫檔。失敗只記代碼、不動資料檔。
    private func readMuseSettings(prompt: Bool) {
        let code: String?
        switch MuseAX.read(promptForPermission: prompt) {
        case .noPermission: code = "noPermission"
        case .notRunning: code = "notRunning"
        case .noWindow: code = "noWindow"
        case .otherDialog: code = "otherDialog"
        case .notFound: code = "notFound"
        case .read(let texts, let closedOk):
            let saved = saveMuseTexts(texts)
            code = saved != nil ? saved : (closedOk ? nil : "notClosed")
        }
        DispatchQueue.main.async { self.museNote = code.map { ($0, Date()) } }
    }

    // 回傳 nil＝已寫入；否則是失敗代碼。輸入只有過濾後的用量字，輸出只有一行結果，都不落地。
    private func saveMuseTexts(_ texts: [String]) -> String? {
        guard let input = try? JSONSerialization.data(withJSONObject: ["texts": texts]) else { return "badValue" }
        let node = Runtime.nodePath
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node.isEmpty ? "/usr/bin/env" : node)
        process.arguments = (node.isEmpty ? ["node"] : []) + [Runtime.scriptPath, "--set-muse-ax"]
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let exited = DispatchGroup()
        exited.enter()
        process.terminationHandler = { _ in exited.leave() }
        do { try process.run() } catch { return "writeFailed" }
        stdin.fileHandleForWriting.write(input)
        try? stdin.fileHandleForWriting.close()
        if exited.wait(timeout: .now() + 10) == .timedOut {
            process.terminate()
            return "writeFailed"
        }
        let output = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
        switch process.terminationStatus {
        case 0: return nil
        case 3:
            let error = (try? JSONSerialization.jsonObject(with: output) as? [String: Any])?["error"] as? String
            return error == "not_found" ? "notFound" : "badValue"
        default: return "writeFailed"
        }
    }

    @objc private func openAccessibilitySettings() {
        guard let url = URL(string: MuseAX.accessibilitySettingsURL) else { return }
        NSWorkspace.shared.open(url)
    }

    private var currentMuseNote: String? {
        guard let note = museNote, Date().timeIntervalSince(note.at) < 600 else { return nil }
        return note.code
    }

    // Runs at most once per refresh: only the token of the refresh in flight counts.
    private func finishRefresh(_ token: UUID) {
        guard token == activeRefreshToken else { return }
        activeRefreshToken = nil
        isRefreshing = false
        manualRefreshInFlight = false
        refreshButton.alphaValue = 1
        if pendingManualRefresh {
            pendingManualRefresh = false
            refresh(forceClaude: true, manual: true)
        }
    }

    private func updateUI(_ summary: UsageSummary, allowHidingCodexFiveHour: Bool = true) {
        lastSummary = summary
        let strings = Strings.current
        let primary = summary.codex.rateLimits?.primary
        let secondary = summary.codex.rateLimits?.secondary
        let claude = summary.claude.official
        let codexFresh = summary.codex.official?.available == true && isFresh(summary.codex.official?.fetchedAt, source: summary.codex.official?.source)
        let claudeFresh = claude?.available == true && isFresh(claude?.fetchedAt, source: claude?.source)
        let codexFiveRemaining = codexFresh ? remainingPercent(fromUsed: primary?.used_percent) : nil
        let codexWeekRemaining = codexFresh ? remainingPercent(fromUsed: secondary?.used_percent) : nil
        let claudeFiveRemaining = claudeFresh ? remainingPercent(fromUsed: claude?.fiveHour?.usedPercent) : nil
        let claudeWeekRemaining = claudeFresh ? remainingPercent(fromUsed: claude?.weekAll?.usedPercent) : nil
        let claudeScopedRemaining = claudeFresh ? remainingPercent(fromUsed: claude?.weekScoped?.usedPercent) : nil
        // The live endpoint distinguishes "this plan has no 5-hour window" from "unknown",
        // so the absent window is removed rather than shown as if the read had failed.
        let codexNoFiveHour = codexFresh && summary.codex.official?.available == true
            && summary.codex.official?.fiveHour == nil && summary.codex.official?.fiveHourExplicitlyNull == true
        // Only hide the row on a positive "no such window" answer from fresh live data;
        // while loading or after a failed read the row stays and shows as unknown.
        let hideCodexFiveHour = codexNoFiveHour && allowHidingCodexFiveHour
        setCodexFiveHourVisible(!hideCodexFiveHour)
        codexFive.render(remaining: codexNoFiveHour ? nil : codexFiveRemaining,
                         resetText: formatResetHint(codexFresh ? primary?.resets_at : nil))
        // A fully recovered Codex week has nothing left to wait for; the full bar says so.
        codexWeek.render(remaining: codexWeekRemaining,
                         resetText: (codexWeekRemaining ?? 0).rounded() >= 100 ? "" : formatResetHint(codexFresh ? secondary?.resets_at : nil))
        // Claude: the official reset time is shown whenever it exists, even at 100%.
        claudeFive.render(remaining: claudeFiveRemaining, resetText: formatResetHint(claudeFresh ? claude?.fiveHour?.resetsAt : nil))
        claudeWeek.render(remaining: claudeWeekRemaining, resetText: formatResetHint(claudeFresh ? claude?.weekAll?.resetsAt : nil))
        claudeScoped.render(remaining: claudeScopedRemaining, resetText: formatResetHint(claudeFresh ? claude?.weekScoped?.resetsAt : nil))
        // Whichever model the plan scopes its weekly window to ("Fable", "Sonnet", ...).
        if let scopedLabel = claude?.weekScoped?.label, !scopedLabel.isEmpty {
            claudeScopedLabel.stringValue = scopedLabel
        }
        // Codex snapshots come from Codex CLI runs only, so they can be hours stale while
        // the Codex app shows a different number. Say so rather than looking live.
        let recorded = summary.codex.official?.source == "session_record" && codexFresh
        setCodexTitle(suffix: recorded
            ? strings.recordedTime(formatGeneratedAt(summary.codex.official?.fetchedAt ?? ""))
            : (codexFresh ? nil : strings.staleData))
        claudeMeta.stringValue = claudeFresh ? strings.dataTime(formatGeneratedAt(claude?.fetchedAt ?? "")) : strings.staleData
        claudeMeta.textColor = claudeFresh ? Palette.faint : .secondaryLabelColor
        updateGemini(summary.gemini)
        updateMuse(summary.muse)
        if isRefreshing && pendingManualRefresh {
            setStatus(strings.updating)
        } else if codexFresh && claudeFresh, let completedAt = lastCompletedAt {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            setStatus(strings.lastUpdated(formatter.string(from: completedAt)))
        } else {
            setStatus(strings.updateFailed)
        }
    }

    // Gemini：觀測超過 30 分鐘或重設時間已過就是未知（不能假設回滿）。它的狀態不影響右上角
    // 「更新」狀態列，因為它本來就只在背景偶爾查一次。
    private func updateGemini(_ gemini: GeminiSummary?) {
        let strings = Strings.current
        setGeminiVisible(gemini?.installed == true)
        guard let gemini, gemini.installed == true else { return }
        let fresh = gemini.available == true && isFresh(gemini.observedAt, source: "gemini_agy")
        let now = Date().timeIntervalSince1970
        // 每個視窗各自檢查：重設時間已過就是未知，不假設回滿。
        func usable(_ limit: GeminiLimit?) -> (Double, Double)? {
            guard fresh, let reset = limit?.resetsAt, reset > now, let value = limit?.remainingPercent else { return nil }
            return (min(max(value, 0), 100), reset)
        }
        let five = usable(gemini.fiveHour)
        let week = usable(gemini.week)
        geminiFive.render(remaining: five?.0, resetText: formatResetHint(five?.1))
        geminiWeek.render(remaining: week?.0, resetText: formatResetHint(week?.1))
        let querying = ["started", "running", "queued", "explicit"].contains(gemini.refresh ?? "")
            || ["queued", "running"].contains(gemini.attemptState ?? "")
        let hasData = five != nil || week != nil
        if hasData { geminiMeta.stringValue = strings.dataTime(formatGeneratedAt(gemini.observedAt ?? "")) }
        else if gemini.signedOut == true || gemini.lastError == "agy_not_signed_in" { geminiMeta.stringValue = strings.geminiSignedOut }
        else if let last = formatLastSuccess(gemini.observedAt) { geminiMeta.stringValue = strings.geminiLast(last) }
        else if querying { geminiMeta.stringValue = strings.geminiQuerying }
        else { geminiMeta.stringValue = strings.staleData }
        geminiMeta.textColor = hasData ? Palette.faint : .secondaryLabelColor
    }

    // Muse：資料檔（手動或 Muse 自動回報，標題右側分別寫「手動」「Muse 回報」）。重設時間已過的週額度顯示未知（不假設回滿）；額外符元不會過期，
    // 但資料超過 36 小時（由 usage-summary.js 判斷）就把標題右側改成「過舊 MM/dd」提醒重新抄一次。讀取失敗不影響狀態列。
    private func updateMuse(_ muse: MuseSummary?) {
        let strings = Strings.current
        let note = currentMuseNote
        // 沒有資料檔但剛按過更新而讀不到：也把區塊顯示出來，讓原因看得到（數字都是未知）。
        setMuseVisible(muse?.installed == true || note != nil)
        guard let muse, muse.installed == true else {
            if let note {
                museWeek.render(remaining: nil, resetText: "")
                museExtra.render(remaining: nil, resetText: "")
                museMeta.stringValue = strings.museNotes[note] ?? strings.staleData
                museMeta.textColor = .secondaryLabelColor
            }
            return
        }
        let ok = muse.available == true
        let now = Date().timeIntervalSince1970
        var weekRemaining: Double? = nil
        var weekReset: Double? = nil
        if ok, let reset = muse.week?.resetsAt, reset > now, let value = muse.week?.remainingPercent {
            weekRemaining = min(max(value, 0), 100)
            weekReset = reset
        }
        museWeek.render(remaining: weekRemaining, resetText: formatResetHint(weekReset))
        let extraRemaining = ok ? muse.extra?.remainingPercent.map { min(max($0, 0), 100) } : nil
        let extraText = (ok ? muse.extra?.remainingTokens : nil).map { strings.tokensLeft(strings.tokenAmount($0)) } ?? ""
        museExtra.render(remaining: extraRemaining, resetText: extraText)
        let when = formatLastSuccess(muse.observedAt)
        if !ok || when == nil { museMeta.stringValue = strings.staleData }
        else if muse.stale == true { museMeta.stringValue = strings.museOld(when!) }
        else { museMeta.stringValue = muse.source == "muse_report" ? strings.museReported(when!) : (muse.source == "muse_button" ? strings.museRead(when!) : strings.museManual(when!)) }
        museMeta.textColor = (ok && muse.stale != true && when != nil) ? Palette.faint : .secondaryLabelColor
        // 這次按更新讀不到：數字保留上次的，標題右側改成一句短原因（10 分鐘內）。
        if let note, let text = strings.museNotes[note] {
            museMeta.stringValue = text
            museMeta.textColor = .secondaryLabelColor
        }
    }

    private func isFresh(_ timestamp: String?, source: String? = nil) -> Bool {
        guard let timestamp else { return false }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) else { return false }
        let age = Date().timeIntervalSince(date)
        // app_server: the Codex app-server is polled at most once per ten minutes.
        // gemini_agy: Gemini 背景最多每 10 分鐘查一次，30 分鐘內的觀測仍可用。
        let lifetime: Double = source == "session_record" ? 172800
            : source == "gemini_agy" ? 1800
            : ((source?.hasPrefix("oauth_") ?? false) || source == "app_server" ? 600 : 180)
        return age >= -5 && age <= lifetime
    }

    private func freshnessSuffix(_ fresh: Bool) -> String {
        fresh ? "" : Strings.current.staleData
    }

    private func remainingPercent(fromUsed used: Double?) -> Double? {
        guard let used else { return nil }
        return min(max(100 - used, 0), 100)
    }

    // Short reset hint beside the percent: inside the next 24 hours a relative time
    // ("in 4h", "4 小時後"; under an hour "in 38m"), otherwise the date ("12/08").
    // Unknown or already-passed resets show nothing rather than a guess.
    private func formatResetHint(_ epochSeconds: Double?, now: Date = Date()) -> String {
        guard let epochSeconds else { return "" }
        let strings = Strings.current
        let seconds = epochSeconds - now.timeIntervalSince1970
        guard seconds > 0 else { return "" }
        if seconds < 3600 { return strings.minutesLater(max(1, Int((seconds / 60).rounded(.up)))) }
        if seconds < 86400 { return strings.hoursLater(max(1, Int((seconds / 3600).rounded()))) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "MM/dd"
        return formatter.string(from: Date(timeIntervalSince1970: epochSeconds))
    }

    // 上次成功觀測的時間：24 小時內顯示 HH:mm，更久顯示 MM/dd；沒有或壞掉回 nil。
    private func formatLastSuccess(_ isoString: String?) -> String? {
        guard let isoString else { return nil }
        let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = withFractionalSeconds.date(from: isoString) ?? ISO8601DateFormatter().date(from: isoString) else { return nil }
        let age = Date().timeIntervalSince(date)
        guard age >= -5 else { return nil }
        let output = DateFormatter()
        output.locale = Locale.current
        output.dateFormat = age < 86400 ? "HH:mm" : "MM/dd"
        return output.string(from: date)
    }

    private func formatGeneratedAt(_ isoString: String) -> String {
        let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let withoutFractionalSeconds = ISO8601DateFormatter()
        withoutFractionalSeconds.formatOptions = [.withInternetDateTime]
        guard let date = withFractionalSeconds.date(from: isoString) ?? withoutFractionalSeconds.date(from: isoString) else { return "--:--" }
        let output = DateFormatter()
        output.locale = Locale.current
        output.dateFormat = "HH:mm"
        return output.string(from: date)
    }
}

extension UsageWidget: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }
}

// Headless equivalents of the context-menu actions. Two reasons they exist: the menu of an
// LSUIElement app cannot be driven by a script, so without these the login-item and skill
// paths could only ever be tested by hand; and they give anyone automating a setup the same
// operations the UI offers.
func runHeadless(_ command: String) -> Never {
    func fail(_ error: Error) -> Never {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }

    switch command {
    case "--enable-login-item":
        do {
            try LoginItem.enable()
            print("login item enabled: \(LoginItem.plistURL.path)")
        } catch { fail(error) }
    case "--disable-login-item":
        do {
            try LoginItem.disable()
            print("login item disabled")
        } catch { fail(error) }
    case "--install-skill":
        do {
            let hosts = try SkillInstaller.install()
            print("skill installed for: \(hosts.joined(separator: ", "))")
        } catch { fail(error) }
    case "--check-layout":
        // The panel is a fixed pixel grid, so a translation that is wider than its column is
        // silently truncated with an ellipsis rather than reflowing. This measures every
        // language-dependent string with the font it is actually drawn in.
        // Measured through Strings.about rather than by switching the stored preference. An
        // earlier version set the preference for each language and restored it in a defer,
        // which silently left the widget in English: UserDefaults writes reach cfprefsd
        // asynchronously, and exit() drops the pending restore while the last measured
        // language had already landed.
        var problems: [String] = []
        var fiveRowHeight: CGFloat = 0
        // Columns never overlap, the bar keeps a usable length, and the header pieces fit.
        let columnsOK = Metrics.labelX + Metrics.labelWidth <= Metrics.barX
            && Metrics.barX + Metrics.barWidth <= Metrics.resetX
            && Metrics.resetX + Metrics.resetWidth <= Metrics.percentX
            && Metrics.percentX + Metrics.percentWidth <= Metrics.width - Metrics.padding
            && Metrics.barWidth >= Metrics.pt(60)
            && Metrics.padding + Metrics.titleWidth + Metrics.statusMaxWidth + Metrics.iconSize <= Metrics.width - Metrics.padding
            && Metrics.nameWidth + Metrics.metaWidth <= Metrics.width - 2 * Metrics.padding
        print("menu bar font \(TypeScale.base)pt (panel base), scale \(String(format: "%.3f", TypeScale.scale))")
        print("columns: label \(Int(Metrics.labelWidth)) | bar \(Int(Metrics.barWidth)) | reset \(Int(Metrics.resetWidth)) | percent \(Int(Metrics.percentWidth)), panel width \(Int(Metrics.width))pt  \(columnsOK ? "ok" : "PROBLEM")")
        if !columnsOK { problems.append("row or header columns overlap") }
        // 有沒有 Gemini 區塊兩種都量；Codex 5 小時列在或不在也各量一次。
        for museShown in [false, true] {
        for geminiShown in [false, true] {
        for codexRows in [2, 1] {
        Metrics.codexRowCount = codexRows
        Metrics.geminiVisible = geminiShown
        Metrics.museVisible = museShown
        let layoutName = (codexRows == 2 ? "5-row" : "4-row") + (geminiShown ? "+gemini" : "") + (museShown ? "+muse" : "")
        print("== layout \(layoutName) (Codex rows: \(codexRows), Gemini: \(geminiShown ? "shown" : "hidden")), panel \(Int(Metrics.width))x\(Int(Metrics.height))pt ==")
        // Vertical geometry: every visible row inside the panel, in order, without overlap,
        // and the divider and Claude title between the last Codex row and the first Claude row.
        let visibleRows = (codexRows == 2 ? [0, 1, 2, 3, 4] : [1, 2, 3, 4]) + (geminiShown ? [5, 6] : []) + (museShown ? [7, 8] : [])
        var previousBottom = Metrics.codexTitleY  // y of the element above, AppKit coordinates
        var geometryOK = true
        for index in visibleRows {
            let y = Metrics.rowY(index)
            let top = y + Metrics.rowHeight
            if y < 0 || top > Metrics.height || top > previousBottom + 0.5 { geometryOK = false
                problems.append("\(layoutName) row \(index): y=\(y) top=\(top) above-bottom=\(previousBottom) height=\(Metrics.height)") }
            previousBottom = y
            if index == 1 {
                if !(Metrics.dividerY + 1 <= y && Metrics.claudeTitleY + Metrics.titleHeight <= Metrics.dividerY) { geometryOK = false
                    problems.append("\(layoutName) divider/title out of order") }
                previousBottom = Metrics.claudeTitleY
            }
            if index == 4 && geminiShown {
                if !(Metrics.geminiDividerY + 1 <= y && Metrics.geminiTitleY + Metrics.titleHeight <= Metrics.geminiDividerY) { geometryOK = false
                    problems.append("\(layoutName) Gemini divider/title out of order") }
                previousBottom = Metrics.geminiTitleY
            }
            if museShown && index == (geminiShown ? 6 : 4) {
                if !(Metrics.museDividerY + 1 <= y && Metrics.museTitleY + Metrics.titleHeight <= Metrics.museDividerY) { geometryOK = false
                    problems.append("\(layoutName) Muse divider/title out of order") }
                previousBottom = Metrics.museTitleY
            }
        }
        // The 4-row panel must be exactly one row pitch shorter than the 5-row one.
        if codexRows == 2 { fiveRowHeight = Metrics.height }
        let expectedHeight: CGFloat = codexRows == 2 ? fiveRowHeight : fiveRowHeight - Metrics.rowPitch
        if Metrics.height != expectedHeight { geometryOK = false
            problems.append("\(layoutName) height \(Metrics.height) != \(expectedHeight)") }
        // The last row must sit exactly one bottom padding above the panel's bottom edge.
        if Metrics.rowY(Metrics.lastRowIndex) != Metrics.topPadding { geometryOK = false
            problems.append("\(layoutName) bottom padding \(Metrics.rowY(Metrics.lastRowIndex)) != \(Metrics.topPadding)") }
        // Compact target: even the tallest layout (every section, both Codex rows) stays
        // within the scaled 200pt design target.
        // Muse 區塊是額外加在最下面的一段，不算進原本 200pt 的精簡目標。
        if Metrics.height > Metrics.heightTarget + (museShown ? Metrics.museBlockHeight : 0) { geometryOK = false
            problems.append("\(layoutName) height \(Metrics.height) exceeds the \(Int(Metrics.heightTarget))pt compact target") }
        print("geometry \(layoutName): \(geometryOK ? "ok" : "PROBLEM")")
        }
        }
        }
        for language in [Language.zhHant, Language.english] {
            let strings = Strings.about(language)
            let checks: [(String, String, CGFloat, NSFont)] = [
                // Worst case for the Codex heading is the name plus the recorded-time suffix,
                // measured entirely in the heading font (wider than the real suffix font).
                ("codexStaleTitle", strings.codexTitle + "  " + strings.staleData, Metrics.titleWidth, Fonts.title),
                ("codexRecordTitle", strings.codexTitle + "  " + strings.recordedTime("23:59"), Metrics.titleWidth, Fonts.title),
                ("claudeTitle", strings.claudeTitle, Metrics.nameWidth, Fonts.title),
                ("geminiTitle", strings.geminiTitle, Metrics.nameWidth, Fonts.title),
                ("dataTime", strings.dataTime("23:59"), Metrics.metaWidth, Fonts.meta),
                ("staleData", strings.staleData, Metrics.metaWidth, Fonts.meta),
                ("geminiQuerying", strings.geminiQuerying, Metrics.metaWidth, Fonts.meta),
                ("museTitle", strings.museTitle, Metrics.nameWidth, Fonts.title),
                ("museManual", strings.museManual("12/31"), Metrics.metaWidth, Fonts.meta),
                ("museReported", strings.museReported("12/31"), Metrics.metaWidth, Fonts.meta),
                ("museOld", strings.museOld("12/31"), Metrics.metaWidth, Fonts.meta),
                ("museRead", strings.museRead("12/31"), Metrics.metaWidth, Fonts.meta),
            ] + strings.museNotes.sorted { $0.key < $1.key }.map { ("museNote.\($0.key)", $0.value, Metrics.metaWidth, Fonts.meta) } + [
                ("museExtra", strings.museExtra, Metrics.labelWidth, Fonts.rowLabel),
                ("tokensLeft", strings.tokensLeft(strings.tokenAmount(99.9e8)), Metrics.resetWidth, Fonts.reset),
                ("fiveHour", strings.fiveHour, Metrics.labelWidth, Fonts.rowLabel),
                ("oneWeek", strings.oneWeek, Metrics.labelWidth, Fonts.rowLabel),
                ("modelSonnet", "Sonnet", Metrics.labelWidth, Fonts.rowLabel),
                ("percent100", "100%", Metrics.percentWidth, Fonts.percent),
                ("minutesLater", strings.minutesLater(59), Metrics.resetWidth, Fonts.reset),
                ("hoursLater", strings.hoursLater(23), Metrics.resetWidth, Fonts.reset),
                ("resetDate", "12/31", Metrics.resetWidth, Fonts.reset),
                ("updating", strings.updating, Metrics.statusMaxWidth, Fonts.meta),
                ("updateFailed", strings.updateFailed, Metrics.statusMaxWidth, Fonts.meta),
                ("lastUpdated", strings.lastUpdated("23:59"), Metrics.statusMaxWidth, Fonts.meta),
            ]
            for (name, text, limit, font) in checks {
                // +4: an NSTextField label draws its text inside a small inset on each side.
                let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 4
                let status = width > limit ? "OVERFLOW" : "ok"
                print(String(format: "%-8s %-16s %6.1f / %5.0f  %@",
                             (language.rawValue as NSString).utf8String!, (name as NSString).utf8String!,
                             width, limit, status))
                if width > limit {
                    problems.append("\(language.rawValue) \(name): \(Int(width))pt in a \(Int(limit))pt column")
                }
            }
        }
        Metrics.codexRowCount = 2
        Metrics.geminiVisible = false
        Metrics.museVisible = false
        guard problems.isEmpty else {
            FileHandle.standardError.write(Data(("\n" + problems.joined(separator: "\n") + "\n").utf8))
            exit(1)
        }
        print("\nno overflow in either language, in the 5-row and 4-row layouts, with and without Gemini and Muse")
    case "--check-row-toggle":
        // Exercises hide/restore of the Codex 5-hour row through loading, failure, language
        // switch, missing key, stale data and recovery, on a panel that is never shown.
        _ = NSApplication.shared
        let widget = UsageWidget()
        let problems = withExtendedLifetime(widget) { widget.runRowToggleCheck() }
        guard problems.isEmpty else {
            FileHandle.standardError.write(Data(("\nrow toggle problems:\n" + problems.joined(separator: "\n") + "\n").utf8))
            exit(1)
        }
        print("\nrow toggle: all transitions ok")
    case "--check-muse-ax":
        // 假資料測試：只認「剛好一個設定對話框、裡面剛好一行重設字」，聊天內容不在對話框裡；只留用量格式的字。
        var problems: [String] = []
        func expect(_ name: String, _ dialogs: [[String]], _ want: [String]?) {
            let got = MuseAX.pickSettingsTexts(dialogs)
            print("\(got == want ? "ok  " : "FAIL") \(name)")
            if got != want { problems.append("\(name): got \(String(describing: got))") }
        }
        let general = ["一般", "帳號管理中心", "使用量", "免費方案", "每週上限會於 12月17日重設", "已使用 7%", "額外符元", "已使用 0%（剩餘 30 億個符元）", "升級", "語言", "Keep computer awake"]
        let kept = ["免費方案", "每週上限會於 12月17日重設", "已使用 7%", "額外符元", "已使用 0%（剩餘 30 億個符元）"]
        expect("設定頁正常", [general], kept)
        expect("沒有對話框", [], nil)
        expect("只有設定清單（沒有用量）", [["設定", "一般", "瀏覽器", "登出"]], nil)
        expect("兩個對話框都有重設字（不採用）", [general, general], nil)
        expect("對話框裡有兩行重設字（聊天表格混進來，不採用）", [general + ["每週上限會於 12月24日重設", "已使用 99%"]], nil)
        expect("另一個對話框是聊天表格（只有一個含重設字的才採用）", [["重設時間", "已使用 50%", "額外符元"], general], kept)
        expect("無關的字（含個資、長句）全部濾掉", [["某人的對話：每週上限會於 12月17日重設 嗎？", "重設時間是 12/17", "已使用 7% 這樣對嗎", "每週上限會於 12月17日重設", "已使用 8%", "額外符元", "已使用 1%（剩餘 29.5 億個符元）"]],
               ["每週上限會於 12月17日重設", "已使用 8%", "額外符元", "已使用 1%（剩餘 29.5 億個符元）"])
        // 叫出視窗的計畫（純函式）。
        func expectPlan(_ name: String, _ got: MuseAX.Prep, _ want: MuseAX.Prep) {
            print("\(got == want ? "ok  " : "FAIL") \(name)")
            if got != want { problems.append("\(name): got \(got)") }
        }
        expectPlan("視窗開著 → 什麼都不做", MuseAX.plan(running: true, hidden: false, windows: 1, minimized: 0), MuseAX.Prep())
        expectPlan("一個開著一個縮小 → 什麼都不做", MuseAX.plan(running: true, hidden: false, windows: 2, minimized: 1), MuseAX.Prep())
        expectPlan("視窗關了 → 背景重新開啟", MuseAX.plan(running: true, hidden: false, windows: 0, minimized: 0), MuseAX.Prep(reopen: true))
        expectPlan("全部縮小 → 放出第一個", MuseAX.plan(running: true, hidden: false, windows: 2, minimized: 2), MuseAX.Prep(unminimizeFirst: true))
        expectPlan("隱藏 → 取消隱藏", MuseAX.plan(running: true, hidden: true, windows: 1, minimized: 0), MuseAX.Prep(unhide: true))
        expectPlan("隱藏且沒視窗 → 取消隱藏＋重新開啟", MuseAX.plan(running: true, hidden: true, windows: 0, minimized: 0), MuseAX.Prep(unhide: true, reopen: true))
        expectPlan("App 沒開 → 背景開啟", MuseAX.plan(running: false, hidden: false, windows: 0, minimized: 0), MuseAX.Prep(launch: true))
        let enKeys = Set(Strings.english.museNotes.keys), zhKeys = Set(Strings.zhHant.museNotes.keys)
        let detailKeys = Set(Strings.english.museNoteDetails.keys).union(Strings.zhHant.museNoteDetails.keys)
        if enKeys != zhKeys || detailKeys != zhKeys { problems.append("museNotes keys differ between languages") } else { print("ok   兩種語言的原因代碼一致（\(zhKeys.count) 種）") }
        guard problems.isEmpty else {
            FileHandle.standardError.write(Data(("\nmuse ax problems:\n" + problems.joined(separator: "\n") + "\n").utf8))
            exit(1)
        }
        print("\nmuse ax: all checks ok")
    case "--check-visibility":
        // 每一步 32 種輸入（看得到嗎×能判斷嗎×忙嗎×距上次重開多久），連續 4 步全部排列組合跑一遍。
        let gaps: [TimeInterval?] = [nil, -5, 299, 300]
        var inputs: [(visible: Bool, canJudge: Bool, busy: Bool, since: TimeInterval?)] = []
        for v in [true, false] { for j in [true, false] { for b in [true, false] { for g in gaps { inputs.append((v, j, b, g)) } } } }
        var sequences = 0, restarts = 0, wrong = 0
        func explore(_ state: VisibilityGuard, _ history: [Bool], _ depth: Int) {
            if depth == 0 { sequences += 1; return }
            for input in inputs {
                var next = state
                let got = next.step(visible: input.visible, canJudge: input.canJudge, busy: input.busy, sinceLastRestart: input.since)
                let seen = history + [input.canJudge && !input.visible]
                let lost = seen.count >= 3 && seen.suffix(3).allSatisfy { $0 }
                let tooSoon = input.since == 299
                if got != (lost && !input.busy && !tooSoon) { wrong += 1 }
                if got { restarts += 1 }
                explore(next, seen, depth - 1)
            }
        }
        explore(VisibilityGuard(), [], 4)
        func display(_ id: String, _ type: Int?) -> [String: Any] {
            ["Display Identifier": id, "Current Space": type.map { ["type": $0] } ?? [:]]
        }
        let spaceCases: [(String, [[String: Any]], String?, Bool?)] = [
            ("一般桌面", [display("A", 0)], "A", true), ("全螢幕", [display("A", 4)], "A", false),
            ("另一台螢幕全螢幕", [display("B", 4), display("A", 0)], "A", true),
            ("這台全螢幕、另一台桌面", [display("B", 0), display("A", 4)], "A", false),
            ("共用空間、桌面", [display("Main", 0)], "A", true), ("共用空間、全螢幕", [display("Main", 4)], nil, false),
            ("清單空的", [], "A", nil), ("沒有類型", [display("A", nil)], "A", nil), ("找不到這台", [display("B", 0)], "A", nil),
        ]
        for (name, displays, uuid, want) in spaceCases where DesktopSpace.currentSpaceIsDesktop(displays, uuid: uuid) != want {
            wrong += 1
            print("space case wrong: \(name)")
        }
        print("space cases: \(spaceCases.count), now on desktop: \(NSScreen.screens.first.flatMap { DesktopSpace.isShowingDesktop(on: $0) }.map(String.init) ?? "unknown")")
        print("visibility guard: \(sequences) sequences, \(restarts) restarts, \(wrong) wrong")
        exit(wrong == 0 && restarts > 0 ? 0 : 1)
    case "--status":
        print("version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")
        print("packaged: \(Runtime.isPackaged)")
        print("node: \(Runtime.nodePath.isEmpty ? "(falling back to PATH)" : Runtime.nodePath)")
        print("script: \(Runtime.scriptPath)")
        print("language: \(Language.preference.rawValue) -> \(Language.preference.resolved.rawValue)")
        print("login item: \(LoginItem.isEnabled ? "enabled" : "disabled")")
    default:
        print("""
        AgentUsageWidget — desktop widget showing remaining Claude and Codex quota.

        Run with no arguments to show the widget. Available commands:
          --status               print resolved paths, language and login-item state
          --enable-login-item    start the widget automatically at login
          --disable-login-item   stop starting it at login
          --install-skill        install the bundled skill for Claude Code / Codex
        """)
    }
    exit(0)
}

if let command = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--") }) {
    runHeadless(command)
}

let app = NSApplication.shared
let delegate = UsageWidget()
app.delegate = delegate
app.run()
SWIFT

cat > "$INSTALL_DIR/run-widget.sh" <<'RUN'
#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
unset CLAUDE_CODE_OAUTH_TOKEN

ROOT="${AGENT_USAGE_WIDGET_DIR:-$HOME/.agent-usage-widget}"
BUILD_DIR="$ROOT/build"
BIN="$BUILD_DIR/AgentUsageWidget"
APP="$BUILD_DIR/AgentUsageWidget.app"
SOURCE="$ROOT/Sources/AgentUsageWidget/main.swift"
STAMP_FILE="$BUILD_DIR/.source-stamp"

mkdir -p "$BUILD_DIR"
STAGING="$BUILD_DIR/staging-app"

# 在旁邊編好、簽好、驗過，最後才換上去；任何一步失敗，舊的都原封不動。
build_app() {
  # 最低系統版本要寫死：不寫的話編譯器會自己猜，2026-12-23 在 macOS 27.3 上猜成 28.0，
  # 系統就拒絕開啟（open 回 -10825）。
  swiftc -O -target "$(uname -m)-apple-macos13.0" -o "$BIN" "$SOURCE" || return 1
  rm -rf "$STAGING" || return 1
  if [[ -d "$APP" ]]; then cp -Rp "$APP" "$STAGING" || return 1; fi
  mkdir -p "$STAGING/Contents/MacOS" "$STAGING/Contents/Resources" || return 1
  rm -f "$STAGING/Contents/MacOS/AgentUsageWidget" || return 1
  cp "$BIN" "$STAGING/Contents/MacOS/AgentUsageWidget" || return 1
  cp "$ROOT/App/Info.plist" "$STAGING/Contents/Info.plist" || return 1
  # 對整個 .app 重新做 ad hoc 簽章（連結器只簽了執行檔本身，放進 bundle 後簽章與內容不符）。
  codesign --force --sign - "$STAGING" || return 1
  codesign -v "$STAGING" || return 1
  rm -rf "$BUILD_DIR/previous-app" || return 1
  if [[ -d "$APP" ]]; then mv "$APP" "$BUILD_DIR/previous-app" || return 1; fi
  if ! mv "$STAGING" "$APP"; then
    [[ -d "$BUILD_DIR/previous-app" ]] && mv "$BUILD_DIR/previous-app" "$APP"
    return 1
  fi
  printf '%s\n' "$STAMP" > "$STAMP_FILE"
}

app_ok() { [[ -x "$APP/Contents/MacOS/AgentUsageWidget" ]] && codesign -v "$APP" >/dev/null 2>&1; }

# 上次換檔換到一半被中斷：App 不在但前一版還在，先搬回來。
if [[ ! -d "$APP" && -d "$BUILD_DIR/previous-app" ]]; then mv "$BUILD_DIR/previous-app" "$APP" || true; fi

# 原始碼與 App 設定檔都沒變、App 還在而且簽章有效，就直接啟動，不重新編譯。
# 原因：這裡用的是 ad hoc 簽章，系統「輔助使用」授權綁的是執行檔的雜湊。同一份原始碼、同一個編譯器編出來的檔相同
# （2026-12-11 實測），但 Xcode／命令列工具一更新，下次開機重編出來的檔就不同，授權會無聲失效。
STAMP="$(cat "$SOURCE" "$ROOT/App/Info.plist" 2>/dev/null | shasum -a 256 | cut -d' ' -f1 || true)"
if app_ok && [[ -f "$STAMP_FILE" && "$(cat "$STAMP_FILE")" == "$STAMP" ]]; then
  echo "原始碼沒變，沿用已編好的 AgentUsageWidget.app（輔助使用授權不受影響）。"
elif build_app; then
  # 換檔後，還開著的舊版已經不是這個 App 了，open -W 接不上它；關掉，由下面開新版。
  pkill -f "^$APP/Contents/MacOS/AgentUsageWidget\$" 2>/dev/null && sleep 1 || true
  echo "已重新編譯 AgentUsageWidget.app；如果有用到 Muse 按鈕讀取，要到 系統設定 > 隱私權與安全性 > 輔助使用 把 AgentUsageWidget 關掉再打開一次。"
elif app_ok; then
  # 例如 Xcode 更新後還沒同意條款、磁碟滿：不能讓小工具整個消失，舊的還能用就先用舊的。
  echo "重新編譯失敗，先沿用舊的 AgentUsageWidget.app。" >&2
else
  echo "重新編譯失敗，也沒有可用的舊版，未啟動。" >&2
  # launchd 會一直重試；隔 10 分鐘再編一次，不要每 10 秒編一次。
  if [[ "${1:-}" == "--supervise" ]]; then sleep "${AGENT_USAGE_WIDGET_RETRY_SECONDS:-600}"; fi
  exit 1
fi

# --supervise（launchd 用）：等到小工具結束才返回，launchd 的 KeepAlive 就會把它叫回來。
# 已經在跑時 open -W 會接上那一份繼續等，不會開第二份；-g 不搶前景。
if [[ "${1:-}" == "--supervise" ]]; then
  open -g -W "$APP" || exec "$APP/Contents/MacOS/AgentUsageWidget"
else
  open -g "$APP"
fi
RUN

chmod 700 "$INSTALL_DIR/run-widget.sh"

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$LAUNCH_AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$APP_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/env</string>
    <string>-i</string>
    <string>HOME=$HOME</string>
    <string>PATH=/usr/bin:/bin:/usr/sbin:/sbin</string>
    <string>$INSTALL_DIR/run-widget.sh</string>
    <string>--supervise</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$INSTALL_DIR</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>StandardOutPath</key>
  <string>/tmp/agent-usage-widget-launchd.out.log</string>
  <key>StandardErrorPath</key>
  <string>/tmp/agent-usage-widget-launchd.err.log</string>
</dict>
</plist>
PLIST

plutil -lint "$LAUNCH_AGENT"
bash -n "$INSTALL_DIR/run-widget.sh"
"$NODE_BIN" --check "$INSTALL_DIR/scripts/usage-summary.js"

if [[ "${AGENT_USAGE_WIDGET_SKIP_LAUNCH:-0}" != "1" ]]; then
  "$INSTALL_DIR/run-widget.sh"

  uid="$(id -u)"
  launchctl bootout "gui/$uid/$APP_LABEL" >/dev/null 2>&1 || true
  # 剛 bootout 完馬上 bootstrap 可能被拒絕；重試，還是不行就講出來，不要假裝裝好了。
  loaded=0
  for _ in 1 2 3 4 5; do
    if launchctl bootstrap "gui/$uid" "$LAUNCH_AGENT" >/dev/null 2>&1; then loaded=1; break; fi
    sleep 1
  done
  if [[ "$loaded" != "1" ]]; then
    echo "自動守護沒有載入成功：小工具這次會顯示，但關掉或當掉不會自己回來。" >&2
    exit 1
  fi
fi

echo "Installed Agent Usage Widget at $INSTALL_DIR"
echo "LaunchAgent: $LAUNCH_AGENT"
echo "如果 macOS 提示 Claude Safe Storage，請依你的安全偏好選擇「允許」或「永遠允許」。"
