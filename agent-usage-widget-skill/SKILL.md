---
name: agent-usage-widget-skill
description: Install, maintain, and query a local macOS desktop widget that shows Claude and Codex quota availability. Use in Claude Code, Codex, or compatible Agent Skills clients when a user invokes /agent-usage-widget-skill, asks for current remaining Claude/Codex usage percentages, asks when usage recovers to 100%, wants a quota-recovery continuation checkpoint after interruption, or wants to install, update, troubleshoot, auto-start, uninstall, or package a Mac desktop usage monitor. 也適用於想在 Mac 桌面查看或直接詢問 Claude / Codex 剩餘可用額度百分比、回復 100% 時間、額度用完後如何接續任務、設定開機自動啟動、或排查 macOS Keychain 提示時。
---

# Agent Usage Widget

Use this skill to query, install, or update a local-only macOS desktop widget that shows Claude and Codex quota availability.

繁體中文重點：這個 skill 會替使用者安裝一個 macOS 桌面小工具，用百分比呈現 Claude 與 Codex 的可用額度與回復 100% 時間。它只讀取本機資料；Claude 官方百分比優先使用本機既有的長效登入，在記憶體中查詢官方額度或極小請求的回應標頭；桌面版登入僅作備援。不得輸出、保存、提交 cookie、token、org ID 或 Keychain secret，也不得傳送給 Claude 官方 API 以外的第三方。

## Agent Compatibility

This skill follows the Agent Skills folder pattern: `SKILL.md` is the entrypoint, `scripts/` contains executable helpers, and `agents/openai.yaml` contains Codex/OpenAI UI metadata. It is usable from Claude Code, Codex, and other compatible agents that can read a skill folder and run local scripts with user approval.

Use `<skill-folder>` to mean the directory containing this `SKILL.md`. In Claude Code, this is the installed skill directory such as `$HOME/.claude/skills/agent-usage-widget-skill`; in Codex, it is the installed skill directory such as `$HOME/.codex/skills/agent-usage-widget-skill`.

Do not assume shell commands are pre-approved. Ask for or rely on the host's normal approval flow before running installer, Keychain, LaunchAgent, GUI-launch, or uninstall commands.

## 使用情境

- 使用者想在桌面左上角查看 Claude / Codex 可用額度。
- 使用者在手機或電腦的 Codex 對話輸入 `/agent-usage-widget-skill`，想直接知道目前剩餘幾％。
- 使用者想用百分比而不是 token 數呈現額度。
- 使用者想在額度低、額度用完、任務中斷前，建立可讓 Claude Code 或 Codex 之後接續的 checkpoint。
- 使用者想設定開機自動啟動。
- 使用者遇到 `Claude Safe Storage` 的 macOS Keychain 提示，需要你解釋 `允許` / `永遠允許` 的差異。
- 使用者想更新、排查或移除這個本機小工具。

## Default Skill Behavior

When the user invokes `/agent-usage-widget-skill` without asking to install, update, or uninstall, report the current remaining usage percentages and recovery-to-100% timing first.

Run:

```bash
node <skill-folder>/scripts/report-current-usage.js
```

Then summarize the output in Traditional Chinese. Do not expose raw JSON unless the user asks.

Important: the default slash query should not force a Claude live refresh. It should read the widget's local cache, because the desktop widget already refreshes Claude official usage every 60 seconds. This avoids false "Claude read failed" messages in mobile/background Codex sessions where macOS Keychain prompts cannot be handled.

If the command says the widget data source is unavailable, explain briefly:

- The query only works in a Codex environment that can read the same Mac user's `$HOME`.
- Claude live percentages require an existing long-lived Claude Code login available through `launchctl getenv CLAUDE_CODE_OAUTH_TOKEN`, or the Desktop cookie fallback and access to `Claude Safe Storage`.
- On a phone, the chat UI can trigger the skill, but the actual read still happens wherever Codex is executing. If that is not this Mac, it cannot see this Mac's local session.

For an explicit live refresh, only when the user asks for it, run:

```bash
node <skill-folder>/scripts/report-current-usage.js --live
```

## Quota Recovery Continuation

No skill can guarantee that an offline or rate-limited agent will automatically wake itself up later unless the host product also provides a scheduler, reminder, or automation. The safe default is checkpoint-only recovery: checkpoint the task before stopping, record the recovery time, and give the next agent a restart prompt.

Do not create a wakeup automation by default. Only enable a one-time wakeup when the user explicitly asks for uninterrupted or continuous development, for example `不間斷開發`, `不中斷續跑`, `keep working after quota recovers`, or `continuous development`. A normal quota query, normal install, or ordinary long-task checkpoint is not enough consent to schedule a wakeup.

Use checkpoint-only mode when quota is very low, quota is exhausted, a long task is likely to cross a quota window, or the user asks how to continue after quota recovery.

1. Run the normal quota report first.
2. If the active quota window is under about `10%`, stop high-consumption actions such as browser screenshot matrices, large imports/exports, package installs, or broad multi-agent work.
3. Write a local checkpoint with:

```bash
node <skill-folder>/scripts/quota-continuation-checkpoint.js \
  --service auto \
  --task "<current task name>" \
  --handoff "<path to TASK_HANDOFF.md or project handoff, if any>" \
  --next "<single concrete next step>" \
  --authorization "<approval already granted for this same task, if any>"
```

4. Tell the user the checkpoint path and the suggested `Resume after` time from the command output.
5. The default checkpoint must not include a wakeup prompt. If the user explicitly requested uninterrupted or continuous development, create the checkpoint with `--uninterrupted` or `--continuous`, then use the generated `One-Time Wakeup Automation Prompt`.
6. If the host provides thread wakeups, reminders, or one-time automations, and the checkpoint was created with `--uninterrupted`, create exactly one wakeup for the `Resume after` time. In Codex app, prefer a thread heartbeat attached to the current thread; if resuming a different paused task thread, explicitly target that task thread when the host supports it. In Claude Code or Claude Desktop, use Claude's own wakeup/reminder/scheduler feature if available. Do not hand-write raw scheduler config; use the host-provided automation/reminder tool.
7. The wakeup prompt must check quota again before continuing. If quota is still under about `10%`, it should update the checkpoint and create one new one-time wakeup for the next recovery time only if uninterrupted mode is still explicitly in scope, then stop.
8. The wakeup prompt must preserve the original task's authorization envelope. If the same task thread, task card, or handoff already records approval for the next action, do not ask the user to approve the same action again merely because this is a resumed turn. Ask only when the action is outside the preserved scope or the host requires a tool-level approval.
9. After the wakeup fires, it must end as a one-time run. Do not leave a recurring automation running unless the user explicitly asks for recurring monitoring.
10. If no host wakeup/reminder exists, ask the user to reopen Claude/Codex after the `Resume after` time and paste/use the checkpoint's resume prompt.

The default checkpoint path is `AGENT_QUOTA_CONTINUATION.md` in the current working directory. It may contain local paths and task details, so do not commit it publicly without review.

Keep this separation clear: the widget reports quota state and writes the checkpoint; the host scheduler owns waking an agent or notifying the user. Without a scheduler, the mechanism is resumable but not automatic.

Uninterrupted mode example:

```bash
node <skill-folder>/scripts/quota-continuation-checkpoint.js \
  --service auto \
  --task "<current task name>" \
  --handoff "<path to TASK_HANDOFF.md or project handoff, if any>" \
  --next "<single concrete next step>" \
  --uninterrupted
```

### Preserve The Task Authorization Envelope

Quota recovery resumes the same task. It should not silently shrink the task's approved scope.

When creating a checkpoint, include repeatable `--authorization` notes for approvals already granted in the active task, for example:

```bash
node <skill-folder>/scripts/quota-continuation-checkpoint.js \
  --service codex \
  --task "Local visual parity task" \
  --handoff "/path/to/TASK_HANDOFF.md" \
  --next "Run the already-approved narrow visual verifier" \
  --target-thread "<paused task thread id if known>" \
  --authorization "Side Browser / Browser / Chrome visual verification is already approved for this task" \
  --authorization "Work is limited to the local test site; no production deploy"
```

On resume, the agent must first read the checkpoint's `Authorization Envelope`, then the original thread or durable handoff when available. Do not re-ask for approvals that are already inside that envelope. Still stop for genuinely new gates such as production, DNS, deploys, public tunnels, credential disclosure, sensitive/customer data, payment/order/invoice data, destructive commands, or new tool/package installs that were not previously approved. Host-level permission prompts remain authoritative and cannot be bypassed by a checkpoint.

### Claude Code Notes

For Claude-focused work, prefer `--service claude` so the checkpoint's `Resume after` time prioritizes Claude quota windows:

```bash
node "$HOME/.claude/skills/agent-usage-widget-skill/scripts/quota-continuation-checkpoint.js" \
  --service claude \
  --task "<current Claude Code task name>" \
  --handoff "<path to TASK_HANDOFF.md or project handoff, if any>" \
  --next "<single concrete next step>"
```

If Claude's host does not expose a wakeup/reminder/scheduler, the checkpoint is still useful but not automatic: the user or an external scheduler must reopen Claude Code after `Resume after` and ask it to read `AGENT_QUOTA_CONTINUATION.md`. Codex app heartbeat automations can resume Codex threads, but they cannot directly post into a Claude conversation unless Claude exposes a supported bridge.

Claude Desktop app conversations are different from Claude Code CLI sessions. `claude --resume` and `claude --continue` do not resume an existing Claude Desktop app conversation. For a task started in Claude Desktop, use Claude Desktop's own supported scheduler/bridge if one exists; otherwise use a reminder/manual paste workflow from the checkpoint. Do not use GUI automation or Claude Code CLI commands as the public default for Desktop app recovery.

When a local Claude Code CLI is available, and the user explicitly requested uninterrupted or continuous development, an external one-shot scheduler may use Claude itself as the executor after quota recovers. Prefer resuming the exact session when known:

```bash
claude --resume "<session-id>" --print "Continue the interrupted task. Read <checkpoint> first, preserve its Authorization Envelope, re-check quota, then continue."
```

If the original Claude task is the most recent conversation in the same working directory, use:

```bash
cd "<original working directory>"
claude --continue --print "Continue the interrupted task. Read <checkpoint> first, preserve its Authorization Envelope, re-check quota, then continue the original task without re-asking for already-granted approvals."
```

Do not use `--dangerously-skip-permissions` for quota recovery. Host-level permission prompts remain authoritative. If neither exact session id nor working directory is known, start a new Claude Code session from the checkpoint instead of guessing the wrong conversation.

## What To Install

There are two installation channels, and **checking which one is in use comes first**.
Running the source installer on a machine that already has the packaged app produces two
parallel installs fighting over one LaunchAgent label:

```bash
[ -d /Applications/AgentUsageWidget.app ] && echo packaged || echo not-packaged
```

**Packaged** (installed from `.dmg` / `.pkg`) — the app carries its own Node and its own copy
of `usage-summary.js`. Do **not** run the source installer. Everything is available either
from the widget's right-click menu or as a command:

```bash
A=/Applications/AgentUsageWidget.app/Contents/MacOS/AgentUsageWidget
"$A" --status               # resolved node/script paths, language, login-item state
"$A" --enable-login-item    # or --disable-login-item
"$A" --install-skill        # refresh this skill from the app bundle
"$A" --check-layout         # verify no label overflows its column in either language
```

**Source** — run the bundled installer, which compiles with `swiftc` and probes for a usable
Node:

```bash
bash <skill-folder>/scripts/install-agent-usage-widget.sh
```

It writes the app to `$HOME/.agent-usage-widget` and creates a user LaunchAgent at
`$HOME/Library/LaunchAgents/com.agentusage.widget.plist`. The packaged channel uses the same
LaunchAgent label but points it at `/Applications`.

## Staying visible

"The process is running" does not mean "the widget is on the desktop". Check the window, not the PID.

- The panel uses `.fullScreenNone`. Without it macOS may take it as a Split View tile when full-screen
  spaces are merged in Mission Control, and it can end up in no space at all (2026-12-23).
- Every 10 seconds the widget checks that its window is on screen; three misses in a row restart it, at most
  once per five minutes, never while the display is asleep or locked. Each restart is recorded in
  `$HOME/.agent-usage-widget/visibility.log`.
- Source installs run under launchd `KeepAlive` through `run-widget.sh --supervise`, so a quit, crash or
  kill brings it back in about ten seconds. The menu therefore says "Restart widget". To stop it for good,
  turn off start-at-login and then quit, or `launchctl bootout gui/$(id -u)/com.agentusage.widget` first.
- Drill: `pkill -USR1 -x AgentUsageWidget` deliberately loses the window; it must be back within a minute.
- Offline logic check: `AgentUsageWidget --check-visibility`.

## Data Sources

Both services prefer official observations and retain bounded local fallbacks.

- Codex (primary): the Codex CLI's own `codex app-server` over stdio JSON-RPC
  (`initialize`, then `account/rateLimits/read`). The installer records the CLI location
  (launchd's PATH has none); without it the report says `codex_cli_missing`. The child runs
  with a minimal environment in a fresh empty directory, stderr discarded, its whole process
  group killed after the answer or after 15 seconds. Unrelated notification lines are
  ignored; only the replies to our request ids count. Windows are classified by
  `windowDurationMins` (300 = 5 hours, 10080 = 1 week), never by slot. Only percentages and
  reset/observation times are cached, never the raw reply.
- Codex polling: background refreshes ask the app-server at most once per ten minutes,
  failures included, and reuse an app-server observation younger than ten minutes; the
  refresh button may ask again after 60 seconds. A failed attempt never revives an older
  number; the report falls through to the next source.
- Codex second source: `https://chatgpt.com/backend-api/codex/usage` with the existing
  local login, kept as a backup only.
- Codex fallback: enumerate `rollout-*.jsonl` metadata throughout the session tree,
  retaining the five newest files modified within two days, including resumed conversations
  created on older dates. Above 5000 files, restrict metadata lookup to the last 30 calendar
  days of creation directories. Read backward to the last valid
  `token_count.rate_limits` event per file, and compare event observation times with any
  usable official observation. Label recorded observations with their time. Never scan
  the full session history contents for a quota report or mix windows across different events.
- Claude: read the existing long-lived login via `launchctl getenv CLAUDE_CODE_OAUTH_TOKEN`
  in memory only. Try `https://api.anthropic.com/api/oauth/usage`; if unavailable, send one
  minimal `claude-haiku-4-5` request (`max_tokens: 1`) to the official `/v1/messages`
  service. Read unified usage/reset headers even on non-200 responses. This minimal
  request consumes a small amount of quota and requires the user's authorization.
- The entire Claude long-lived polling cycle is capped at once per ten minutes, including
  failures. Before any network cycle, persist a unique attempt ID and in-progress state;
  commit the matching ID to the percentage cache before marking the state succeeded. Persist
  only IDs, state and attempt times in the existing cache directory; cache
  percentages/timestamps and retain the scoped model label with unknown numbers when
  that source lacks model-specific usage. No credential refresh or Keychain writes.
- Each Claude window needs a valid future reset before its percentage can be used,
  including cached header observations. Adopt a percentage only when its ID matches a
  succeeded state. Missing, broken, failed or in-progress state means unknown; even the
  previous success stays unknown throughout a new attempt, to survive failed terminal writes.
  Cache-only reads confirm replacement of the actual state file under the same short lock;
  unrelated writable files cannot prove this works. Claim write failure prevents all network
  requests and invalidates in place where possible, then falls back to clearing/removing
  the old cache. Attempt ownership prevents older completions from overwriting newer results.
  Observation timestamps allow at most five seconds of future skew (also enforced in Swift).
  Cookie observations retain their three-minute cache lifetime; their refresh cannot bypass
  the separate ten-minute background limit on long-lived requests (explicit `--manual`
  requests use a 60-second limit). No credential is persisted.
- Claude final fallback: the existing Desktop cookie store and `Claude Safe Storage`,
  sent only to `https://claude.ai/api/organizations/<org_uuid>/usage`.

- Gemini (Antigravity, optional): only through the local Antigravity CLI `agy`
  (`$AGY_BIN`, else `$HOME/.local/bin/agy`, `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`).
  Without it the whole Gemini block is omitted, with no error. The source is the CLI's own
  subcommand `agy usage --json`, which **opens no conversation, calls no model, costs no quota
  and takes no dispatch slot** (about 3 seconds). Do **not** go back to
  `agy -p "/usage" --output-format json`: when the saved sign-in cannot be used (expired, or the
  Mac just woke with no network) print mode starts the interactive browser sign-in by itself, so
  a background poll pops a Google sign-in page every ten minutes and its forced stop can leave the
  sign-in broken (measured 2026-12-02). The subcommand instead exits 1 with "Please sign in" and
  opens nothing; that is recorded as `agy_not_signed_in`. As a second guard the child's `PATH`
  starts with `.cache/agy-no-browser/`, which holds a do-nothing `open`, so no future CLI change
  can open a browser from the widget. Signing in is the user's one manual step: run `agy` once in
  a terminal. Only the group named
  `Gemini Models` in the reply's `groups` (top level, `data.groups` or `command.data.groups`) is read; its `buckets` are classified by `window`
  (`5h`, `weekly`), never by order or id. A bucket whose `reset_time` is the 1970 epoch is unused
  and ignored; other groups (Claude/GPT through Antigravity) are not shown. A missing Gemini
  group or unusable output counts as a failure. Polling matches the Codex app-server: the
  60-second cycle only reads `.cache/gemini-quota.json` (per-window percentages, reset times,
  observation time and attempt state; never the raw reply) and, at most once per ten minutes
  (failures included), starts a detached `--gemini-worker`; `--manual` may ask again after 60
  seconds, `--refresh-gemini` queries in the foreground. The worker holds a lock (one at a time),
  kills the `agy` process group after 30 seconds, runs with a minimal environment (no agent/API
  token or proxy variables) in a fresh empty directory, and records a failed start or query as a
  failed attempt. The CLI's error text is used only to tell "not signed in" from other failures;
  it is never stored or printed. Corrupt cache times are ignored, and any Gemini error leaves the Claude and
  Codex report intact.

Windows are identified by their **duration**, never by their position in the response.
Neither API keeps a fixed slot per window: on a Codex plan with no 5-hour limit,
`primary_window` is the weekly one and `secondary_window` is null.

### Meta Muse（手動資料檔）

Muse 的用量只在 Muse App 畫面（設定→一般→使用量）。2026-12-10 盤點 `~/Library/Application Support/com.meta.endo`、`~/Library/Caches/com.meta.endo`與 Muse 偏好設定：只有功能開關，沒有用量數字；App 網路快取（`Cache.db`、`WebKit`）含登入資料，**不讀、不攔截 App 連線、不呼叫 Meta 私有介面，也不用需要登入的 `muse` 指令**。所以 Muse 走手動資料檔：

- 資料檔 `$INSTALL_DIR/muse-usage.json`（權限 600），沒有這個檔小工具就不顯示 Muse 區塊。
- 看完 App 畫面後寫入（`--extra-left` 可寫 `30億`、`3000000000`）：

```bash
"$(cat ~/.agent-usage-widget/node-path)" ~/.agent-usage-widget/scripts/usage-summary.js --set-muse \
  --week-used=1 --reset=2026-12-17 --extra-used=0 --extra-left=30億 [--observed=2026-12-10T17:55:00+08:00]
```

- 面板照其他列的慣例顯示「剩下多少」：`1 週` 列＝100 − 已使用％、右側重設日；`額外` 列＝額外符元剩餘％、右側剩餘量（如「剩30億」）。`--text` 查詢同時寫出已使用％。
- 標題右側是資料時間，依資料檔 `source` 標來源：手動抄寫寫「手動 HH:mm」；Muse 自動回報（`source` 為「Muse 自動回報（report_usage）」，由 Muse 收件程式寫入）寫「Muse 回報 HH:mm」。超過 36 小時改「過舊 MM/dd」（Muse 每天自動回報一次，留 12 小時緩衝）。按更新讀取的頁面只有日期：舊紀錄有完整時刻時，同一天照抄，剛好晚 1～4 週就推到新的重設日（以每週同一時刻推算）。手動只有重設日期，當天 0:00 起週額度顯示未知；自動回報帶 `weekResetAt`（台北時間重設時刻）時，到那個時刻才顯示未知（都不假設回滿）。小工具本身不新增任何排程。
- 按更新讀取（2026-12-11）：只有使用者按小工具「更新」時，小工具才用 macOS 輔助使用（需在系統設定授權 AgentUsageWidget）開 Muse「設定→一般」、只讀方案／重設日／已使用％／額外符元那幾行、讀完關掉自己開的設定頁；Muse 沒開、視窗關了、縮到 Dock 或隱藏時，先在背景把視窗叫出來（約 10 秒內；Muse 16.0 背景開啟叫不回視窗時改按「Muse > 設定」，前景立刻換回），讀完不論成敗都還原（自己開的視窗按關閉鈕關掉、縮小與隱藏放回原狀、前景換回，不結束 App），經 `usage-summary.js --set-muse-ax` 檢查後寫入（`source`「Muse 設定頁（按更新讀取）」，標題右側「讀取 HH:mm」）；讀不到就保留舊資料並在標題右側寫一句原因，背景重整從不讀 Muse。`run-widget.sh` 只在 `main.swift` 或 App 設定檔變了才重編，避免 ad hoc 簽章的輔助使用授權每次開機失效。

## 顯示方式

- 字級：執行時讀 `NSFont.menuBarFont(ofSize: 0).pointSize`（選單列字級，一般 Mac 為 13 點）當基準，不寫死。列標籤、重置時間、資料時間、「更新 hh:mm」、「—」都用這個大小；服務名稱與百分比大 1 點。寬高、列高、間距都按「基準 ÷ 10.5」等比放大，文字欄寬依中英文最長字串實測決定，所以不會截斷。13 點基準時：寬 312 點，高度 Codex＋Claude 173 點、加 Gemini 244 點，Codex 無 5 小時視窗時各少 20 點。
- 面板（2026-12 改版）：半透明毛玻璃卡片（底層 `NSVisualEffectView` `.popover`、behind-window、不透明度 0.7、圓角隨字級放大（13 點基準時 20 點）；無邊線、無內緣高光、無外陰影；只有背景變透，文字與進度條維持原本濃度；深色外觀下文字加極淡陰影保可讀，且資料時間、重置提示、「更新 hh:mm」改用白色 0.72，有資料的列標籤用白色 0.85（比時間字亮），無資料暗列與「—」用白色 0.5；淺色外觀不加陰影、維持系統灰），文字全用系統語意色，深淺色外觀都可讀。
- 每塊只有服務名稱小標（`Codex`／`Claude`／`Gemini`），右側極小灰字是資料時間；資料過期顯示「舊資料」，Codex 只用 CLI 紀錄時標「紀錄 hh:mm」。全面板只有 Codex 小標右側一個刷新鈕，旁邊是整體狀態（更新 hh:mm／更新中…／更新失敗）。
- 每列：左側標籤＋細膠囊進度條（長度＝**剩餘**比例）＋重置提示小灰字＋右側百分比（SF Pro Rounded 等寬數字）。進度條不分顏色等級：深色外觀填色為白色（不透明度 0.92）、軌道白色 0.18；淺色外觀改用高不透明度的系統文字色填色、軌道黑色 0.12，確保看得清楚；文字不上色。重置提示：24 小時內顯示相對時間（`4 小時後`、不到 1 小時 `38 分後`；英文 `in 4h`／`in 38m`），更久顯示 `MM/dd`；沒有重置時間或已過就留空。數字變動時淡入 0.14 秒，系統開「減少動態效果」時不動。
- 未知資料：標籤變暗、百分比顯示 `—`、不畫進度條、不顯示重置提示（不再用 `--%` 佔滿整列）。
- Codex：`5 小時` 與 `1 週`。只有新鮮的即時資料明確說方案沒有 5 小時視窗時才移除該列；讀取中、失敗或過期一律保留並顯示未知，不要顯示為讀取失敗。Codex `1 週` 已回滿 100% 時不顯示重置提示。
- Claude：`5 小時`、`1 週`，以及方案綁定的單一模型週視窗。該模型名稱由 API 決定（例如 `Fable` 或 `Sonnet`），不可寫死。只要官方提供 `resetsAt` 就顯示重置提示，即使是 100%。
- Gemini（只有本機有 `agy` 才出現在 Claude 下方）：`5 小時` 與 `1 週` 兩行，皆為 `Gemini Models` 群組的剩餘％，小標右側是觀測時間；背景查詢中標「查詢中」。觀測超過 30 分鐘或該視窗重設時間已過一律顯示未知，不假設回滿；沒有可用數字時小標右側依序顯示：Antigravity 未登入標「未登入」、有過成功觀測標「上次 hh:mm」（超過一天標 `MM/dd`）、從未成功且正在查才標「查詢中」。小工具絕不自己開登入頁；顯示「未登入」時請使用者在終端機執行一次 `agy` 登入。Antigravity 附帶的 Claude／GPT 群組不顯示。查詢用 `agy usage --json`，不耗額度、不占派工件數（規則見 Data Sources）。
- 百分比代表**可用**額度，不是已使用額度。
- 對話查詢（`usage-summary.js --text`，與面板分開）應同時顯示查詢時間、資料生成時間，以及各窗口回復 100% 的日期與時間。Claude 的 `5 小時`、`1 週`、模型週視窗只要官方提供 `resetsAt`，一律顯示 `MM/dd HH:mm`，即使百分比是 100% 也不得用「已是 100%」取代。官方沒有 active session／`resetsAt` 時才顯示無法取得，不得用「現在加五小時」或其他推算值猜測。
- 小工具本身支援繁體中文與英文（右鍵選單切換，預設跟隨系統語言）。面板是固定像素格線，
  較長的字串會被靜默截斷成 `…` 而不是換行；改動任何面板字串後要跑 `--check-layout` 確認。
- 小工具維持低干擾桌面層級；一般 App 視窗可以覆蓋它。只有右上角的重新整理圖示可點擊，其餘區域點擊穿透。
- 每 60 秒自動刷新，使用者也可點右上角圖示立即刷新。

## Safety Rules

- Do not print, log, cache, or save Claude cookies, organization IDs, Keychain secrets, or
  the Codex OAuth tokens in `$HOME/.codex/auth.json`.
- Send that login material only to the documented official usage service or authorized
  minimal messages request, never to any third party. Disable redirects on bearer requests.
- Cache only non-sensitive usage percentages and timestamps.
- Use `$HOME` and runtime discovery. Do not hard-code a developer's username, absolute home path, LaunchAgent label, org ID, PID, or local project path.
- Keep the public skill free of `allowed-tools` preapprovals or dynamic shell injection unless a maintainer deliberately reviews and accepts that broader trust model.
- When spawning child Node processes from an agent session, avoid forwarding common agent/API token environment variables.
- Treat quota checkpoints as local private handoffs. Do not put raw credentials, customer data, private screenshots, or unreviewed sensitive logs into them.
- Before publishing or committing, scan the skill for private paths, tokens, cache files, screenshots, and handoff files.

## User Prompts To Explain

If macOS asks whether `security` may access `Claude Safe Storage`, explain:

- `允許` permits this one access.
- `永遠允許` prevents repeated prompts during automatic refresh.
- The risk is local: any process running as the same macOS user that can call `/usr/bin/security` may be able to read that Keychain item.

繁體中文建議說法：

`永遠允許` 的好處是每分鐘自動刷新時不會一直跳 Keychain 提示；風險是 `/usr/bin/security` 這個本機工具之後可以讀取該 Keychain 項目。若這台 Mac 是你信任且自己使用的裝置，通常可以接受；若是共用或不完全信任的環境，就選 `允許` 或 `拒絕`。

## Verification

After install or update, run:

Packaged install:

```bash
A=/Applications/AgentUsageWidget.app
launchctl list | grep com.agentusage.widget
"$A/Contents/Resources/node" "$A/Contents/Resources/usage-summary.js" \
  --quota-only --refresh --text
```

Source install:

```bash
bash "$HOME/.agent-usage-widget/run-widget.sh"
launchctl list | grep com.agentusage.widget
"$(cat "$HOME/.agent-usage-widget/node-path")" \
  "$HOME/.agent-usage-widget/scripts/usage-summary.js" --quota-only --refresh --text
```

After a source update, also inspect the live executable path. An older checkout can leave an
`AgentUsageWidget` process running, and a newly started copy exits when it finds one already
running. The accepted path must start with
`$HOME/.agent-usage-widget/`:

```bash
ps -axo pid=,command= | grep '[A]gentUsageWidget.app/Contents/MacOS/AgentUsageWidget'
```

If the only live path is another checkout, stop that specific old PID (if launchd keeps bringing it
back, `launchctl bootout gui/$(id -u)/com.agentusage.widget` first), run
`$HOME/.agent-usage-widget/run-widget.sh` once, and inspect the process path again. Do not report
the update as active merely because the installer printed `Installed Agent Usage Widget`.

Never invoke a bare `node` from PATH. Use the interpreter the install recorded — `node-path`
for a source install, the bundled binary for a packaged one. The Claude endpoint rejects some
Node builds outright with HTTP 403 while accepting others with identical cookies, and the
cutoff does not follow the version numbering (measured 2026-08-13: 22.17.0–22.19.0 return
200; 22.20.0, 22.22.0, 22.23.2 and 25.x return 403). A launchd-started app also gets a PATH
with no `node` in it at all.

`--text` accepts `--lang=zh|en`; the JSON output is language-neutral.

Use `plutil -lint "$HOME/Library/LaunchAgents/com.agentusage.widget.plist"` to validate auto-start.

## Uninstall

These commands cover both channels. The last two apply only to a packaged install, whose app
is owned by root and whose `.pkg` receipt therefore needs `sudo`:

```bash
launchctl bootout "gui/$(id -u)/com.agentusage.widget" 2>/dev/null || true
pkill -x AgentUsageWidget 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.agentusage.widget.plist"
rm -rf "$HOME/.agent-usage-widget"
rm -rf "$HOME/.claude/skills/agent-usage-widget-skill" "$HOME/.codex/skills/agent-usage-widget-skill"
defaults delete com.agentusage.widget 2>/dev/null || true
# packaged install only; the .pkg one is owned by root
sudo rm -rf /Applications/AgentUsageWidget.app
sudo pkgutil --forget com.agentusage.widget.pkg 2>/dev/null || true
```

Deleting the cloned repository does **not** uninstall anything: installing copies files into
`$HOME` and, for the packaged channel, `/Applications`. The widget has no Dock icon or menu
bar item (`LSUIElement`), so it cannot be quit from the app switcher. A packaged install quits from
its right-click menu or with `pkill -x AgentUsageWidget`. A source install with start-at-login on
comes back after either; stop it as described in "Staying visible".

## Freshness and failed refreshes

Never infer a full quota when a cached reset time passes. Usage in the new window is
unknown until another observation arrives. A newly generated report cannot renew an
observation. Ordinary official/cache observations expire after three minutes; Claude
long-lived observations and Codex app-server observations stay usable for ten minutes
to match polling. Codex recorded
observations may be up to two days old, must name the observation time, and require an
unexpired reset for each displayed window. Reject invalid times or times more than
five seconds in the future. Apply the same source-specific lifetime in JavaScript and Swift.

A failed or pending Claude polling attempt cannot revive an older cached success,
including a cached 100% remaining value. Preserve the model label. Both refresh controls
and `--live` request a refresh, subject to the ten-minute background cap.
The widget button and “Refresh now” menu pass `--manual`: completed attempts may
be retried after 60 seconds; active attempts retain the existing mutual exclusion
and abandoned-attempt lease. Repeated clicks during a running update queue one
manual follow-up. The status shows the local completion time; each service title
keeps its observation time or marks stale data. Never rewrite credentials,
change login or create a scheduler as part of quota recovery. Real authenticated access
must be verified separately from the offline suite.

Run the offline regression suite from the repository root with
`node --test tests/usage-freshness.test.cjs tests/gemini-quota.test.cjs tests/keychain-login.test.cjs` (the Gemini suite uses a
fake `agy`; real `agy` access is verified separately with `--quota-only --refresh-gemini --text`), then compile the widget and run
`AgentUsageWidget --check-layout`. Restart only the identified installed widget process
and verify its executable path. Passing offline tests does not prove live quota access.
