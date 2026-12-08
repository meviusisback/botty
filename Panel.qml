import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model
import "ActiveMark.js" as ActiveMark

Panel {
  id: root
  moduleName: "meviusisback.botty"
  ipcTarget: "meviusisback.botty"
  manageIpc: false

  // Bar slot sizing
  implicitWidth: root.barShowsText ? Math.max(dataButton.implicitWidth, Style.space(120)) : button.implicitWidth
  implicitHeight: button.implicitHeight

  // Panel text sits on Botty's own surface, so it keeps the theme foreground and
  // does not follow the bar's surface.
  readonly property color foreground: Commons.Color.foreground
  // The bar slot draws with the bar's own ink: every stock widget paints with
  // Bar.barForeground, the bar's contrast-aware colour (WidgetButton.qml:12 is
  // `bar.barForeground`). Reading bar.foreground here painted the glyph in the
  // theme text colour, which is light-on-light on a light bar and disappears.
  readonly property color barForeground: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color dim: Qt.darker(foreground, 1.6)
  readonly property color muted: alpha(foreground, 0.45)
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color warning: Commons.Color.warning
  // What the slot is drawn on, as far as the facade can tell. Two cases hide
  // here and they are not one: a CLEAR bar is detectable (bar.transparent, set
  // by the shell for background "none", or a fill configured below full alpha)
  // and leaves no nameable surface, so the mark keeps the ink; a GLASSY bar is
  // not detectable at all — Ui/PluginBarApi.qml:24 exposes no glass flag and
  // still reports the theme's opaque background — so it is taken at face value
  // and the tint is computed against a colour the bar never paints. That is the
  // residue, not a solved case.
  readonly property color barSurface:
    bar && !bar.transparent && bar.background.a >= 0.99 ? bar.background : "transparent"
  // Shown mark: the accent's hue, walked toward the bar ink until it holds its
  // floor on the surface it lands on. The accent alone is chosen against the
  // theme background, so on a pale bar it can vanish (rose-pine 3.14:1,
  // catppuccin-latte 4.34:1). Copied from ente-auth 062144b: ActiveMark.js plus
  // the BarWidget.qml:37-38 surface above. Where that surface is unsampleable,
  // derive() answers with the ink and the glyph shape carries the state.
  readonly property color activeInk: ActiveMark.derive(accent, barForeground, barSurface)
  readonly property color track: Style.selectedFillFor(foreground, Commons.Color.accent)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // Plugin settings
  readonly property int refreshIntervalSec: Math.min(30, Math.max(1, Number(root.setting("refreshIntervalSec", 2)) || 2))
  readonly property string barDisplay: String(root.setting("barDisplay", "Icon"))
  readonly property bool showStatusInBar: (function (v) {
    // shell.json is untyped: the string "false" is truthy, so Boolean() left every
    // bar indicator on after a hand edit.
    if (typeof v === "string")
      return ["false", "0", "no", "off"].indexOf(v.trim().toLowerCase()) === -1
    return Boolean(v)
  })(root.setting("showStatusInBar", true))
  readonly property bool barShowsText: barDisplay.toLowerCase() === "status" || barDisplay.toLowerCase() === "compact"

  // Live state
  property var rawStatus: ({
    ok: true,
    state: "idle",
    headline: "Ready",
    last_query: "",
    last_answer: "",
    active_engine: "hermes",
    active_model: "ox-alpha-free",
    active_provider: "opencode-go",
    // Default matches the backend; present from the first frame so an ask that
    // starts before the first status poll still gets the correct watchdog budget.
    request_timeout_seconds: 600,
    session_turns: 0,
    memory_count: 0,
    skills_count: 0,
    has_active_work: false
  })

  property var historyData: ({ session_id: "botty-widget", messages: [] })

  // HANCORE 1.0.10 resource gates. Every child process is now guarded: a hard
  // runtime budget (watchdog) and a hard collectable-output budget. StdioCollector
  // buffers its whole output when waitForEnd is true, so collectors stream
  // incrementally and the owning process is killed the moment it crosses the cap.
  // The backend still owns the full conversation; the UI only retains a window.
  // Base gate for every child process. Only the ask wrapper gets a longer,
  // backend-derived deadline: it must outlive the backend's own request timeout so
  // the backend can kill the engine process group (and report a real timeout)
  // before this UI watchdog ever SIGKILLs the wrapper. Other helpers keep 300 s.
  property int procTimeoutMs: 300000
  property int maxCollectorChars: 4000000
  property int maxHistoryMessages: 1000
  property var procWatch: []

  function procTimeoutMsFor(proc) {
    // Only ask owns an engine child, so only its wrapper needs the longer budget.
    // Helpers (compact has a fixed 90 s budget, the file picker stays open by
    // design) must keep the old 300 s gate regardless of request_timeout_seconds.
    if (proc !== askProc) return root.procTimeoutMs
    var backend = Number(root.rawStatus && root.rawStatus.request_timeout_seconds)
    if (backend > 0) return Math.max(root.procTimeoutMs, backend * 1000 + 60000)
    return root.procTimeoutMs
  }

  function procWatchStart(proc) {
    if (!proc) return
    for (var i = 0; i < root.procWatch.length; i++) {
      if (root.procWatch[i].proc === proc) return
    }
    // Store the start, not a frozen deadline: a late status poll (or a config
    // edit) can change request_timeout_seconds while this process is still alive.
    root.procWatch.push({proc: proc, startedAt: Date.now()})
  }

  function procWatchStop(proc) {
    root.procWatch = root.procWatch.filter(function(e) { return e.proc !== proc })
  }

  function procOutputOverflow(proc) {
    if (!proc || !proc.running) return
    // SIGTERM then SIGKILL: a child flooding stdout must not pin the shell.
    proc.running = false
    proc.signal(9)
  }

  function clampHistory(data) {
    if (data && Array.isArray(data.messages) && data.messages.length > root.maxHistoryMessages) {
      var copy = Object.assign({}, data)
      copy.messages = data.messages.slice(-root.maxHistoryMessages)
      copy.truncated = true
      return copy
    }
    return data
  }

  Timer {
    id: procWatchdog
    interval: 1000
    repeat: true
    running: true
    onTriggered: {
      var now = Date.now()
      var keep = []
      for (var i = 0; i < root.procWatch.length; i++) {
        var entry = root.procWatch[i]
        if (!entry.proc || !entry.proc.running) continue
        if (now - entry.startedAt >= root.procTimeoutMsFor(entry.proc)) {
          entry.proc.running = false
          entry.proc.signal(9)
        } else {
          keep.push(entry)
        }
      }
      root.procWatch = keep
    }
  }

  // Id of the last assistant message that is a REAL sandbox proposal (a flag
  // written by the backend). Rows without the flag render no card at all, so
  // this is empty exactly when there is nothing to approve.
  // Prompt waiting to be written to the backend's stdin once the process starts.
  property string pendingStdinPayload: ""
  property string pendingCopyPayload: ""
  property string pendingMemPayload: ""
  property string queuedCopyText: ""
  property var queuedMem: null
  // `Process.running` only reports true on a later event-loop turn, so it cannot
  // guard the turn in which the command is handed over.
  property bool copyBusy: false
  property bool memBusy: false

  // One rule for the in-message card, the pinned banner and the bar badge. The
  // age limit is the backend's CARD_MAX_AGE_SECONDS (30 min); keeping it in a single
  // helper is what stops the three surfaces from disagreeing again.
  function cardIsApprovable(m) {
    // Date.now() at evaluation, never a cached property: nowTick is only a repaint
    // trigger, and while the predicate read it the clock froze whenever no card was
    // pending - so every card minted later was judged "from the future" and could
    // never be approved (and the timer that would unfreeze it was gated by this very
    // predicate).
    var now = Date.now() / 1000
    if (!m) return false
    // With no id there is nothing the backend could resolve: never offer it.
    if (!m.id) return false
    if (m.sandbox_approved_at || m.sandbox_denied_at || !m.sandbox_token) return false
    // No stored scope means the card cannot print what would run: never approve it.
    if (!m.sandbox_scope) return false
    // The resolver refuses a card it cannot date, so the UI must not offer one.
    if (typeof m.sandbox_minted_at !== "number" || m.sandbox_minted_at <= 0) return false
    if (m.sandbox_minted_at > now + 60) return false
    if (now - m.sandbox_minted_at > 1800) return false
    return true
  }

  // Repaints the "older than 30 minutes" sentence. It is NOT what decides
  // approvability any more, so a missed tick can no longer hide a card.
  property double nowTick: Date.now()
  Timer {
    interval: 30000
    repeat: true
    running: true
    onTriggered: root.nowTick = Date.now()
  }

  readonly property string pendingPermissionId: {
    var msgs = (root.historyData && root.historyData.messages) || []
    if (msgs.length === 0) return ""
    // The newest ACTIONABLE proposal, not simply the last message: a refusal row
    // or any other answer landing after the card must not hide the banner.
    for (var i = msgs.length - 1; i >= 0; i--) {
      var m = msgs[i]
      if (!m || m.role !== "assistant" || m.sandbox_request !== true) continue
      if (!root.cardIsApprovable(m)) continue   // used, denied, legacy or expired
      return String(m.id || "")
    }
    return ""
  }
  readonly property var pendingPermissionCard: {
    var id = root.pendingPermissionId
    if (id === "") return null
    var msgs = (root.historyData && root.historyData.messages) || []
    for (var i = 0; i < msgs.length; i++) {
      if (msgs[i] && String(msgs[i].id || "") === id) return msgs[i]
    }
    return null
  }

  property int lastMessageCount: 0
  property int lastReadMessageCount: 0
  property int unreadCount: 0

  property var modelsCatalog: ({ providers: [] })
  property var enginesData: ({ engines: [] })
  property string selectedProviderId: "opencode-go"
  property string modelSearchFilter: ""

  property var memoriesData: []
  property var skillsData: []
  // Staged learning proposals (model-derived memories/skills from compaction)
  // awaiting explicit per-entry user review (security: never auto-persist
  // model output as instructions).
  property var proposalsData: []
  property int pendingProposals: 0
  property int approvedProposals: 0
  // Hermes engine approval-gate state ("enforced" | "weakened: ..." | "off").
  property string hermesEnforcement: "enforced"
  property var vaultSecurity: ({ encryption_enabled: true, cipher: "AES-256-CBC (PBKDF2)" })

  property string currentView: "chat" // "chat" | "memories" | "settings" | "logs"
  property string promptText: ""
  // The Memories input lives behind a Loader (a hidden view must hold no native
  // text input), so its text is mirrored here: destroying the field on a view
  // switch must not throw away a half-typed fact.
  property string pendingMemoryText: ""
  
  // Generic File Attachment State
  property string attachedFilePath: ""
  property string attachedFileName: ""
  property string attachedFileSize: ""
  property string attachedFileIcon: "󰈔"
  property bool attachedFileIsImage: false

  // Situation Context & Visual Screenshot state
  property bool situationContextEnabled: false
  property var situationData: null
  // The selection capture staged at include time: { capture_id, text }. The id
  // binds the submit to the text the user reviewed — the submit path carries
  // BOTH to the backend, which refuses when they do not match (no re-read of
  // the desktop selection at Send; HANCORE #16527).
  property var selectionCapture: null
  // The include request that produced selectionCapture. A reply may only be
  // adopted when it echoes this id, and Send may only use a capture whose id is
  // the one recorded here (HANCORE round 2: a late/failed include must never
  // hand the next Send an earlier capture).
  property int captureRequestSeq: 0
  property string pendingCaptureRequestId: ""
  property string pendingIpcRequestId: ""
  property string stagedCaptureRequestId: ""
  // Query staged by an IPC captureAndAsk verb: it is sent by the situation
  // collector once the include-time capture has come back (so the submit carries
  // a real capture id, never a chip without one).
  property string pendingIpcQuery: ""
  property bool screenContextEnabled: false
  property var lastCaptureInfo: null

  // Sandbox Mode state
  property bool sandboxMode: true

  // Desktop Notifications preferences
  property var notificationConfig: ({ enabled: true, on_complete: true, on_blocked: true, on_error: true })

  // Logs & Hermes Deep Traces state
  property var logsData: ({ logs: "", log_count: 0, last_assistant_raw: "", last_assistant_model: "", last_assistant_engine: "", hermes_trace: null, hermes_agent_log: "", hermes_errors_log: "" })
  property var selectedMsgLog: null

  // Auto-scroll pinning state
  property bool autoScrollPinned: true
  // Monotonic history revision: poll responses older than the newest seen
  // state are ignored so a late pre-compaction response can't resurrect
  // pruned content in the view (M2/L3). FileView (live file state) always wins.
  property int historyRev: 0

  // Compact history window: only the recent slice renders. Paging grows
  // the window; show-all renders everything until collapsed again.
  property int chatVisibleCount: 10
  property bool chatShowAll: false

  function chatTotalMessages() {
    return (root.historyData && root.historyData.messages) ? root.historyData.messages.length : 0
  }

  function chatHiddenCount() {
    if (root.chatShowAll) return 0
    return Math.max(0, root.chatTotalMessages() - root.chatVisibleCount)
  }

  function chatVisibleMessages() {
    var msgs = (root.historyData && root.historyData.messages) ? root.historyData.messages : []
    if (root.chatShowAll || root.chatVisibleCount >= msgs.length) return msgs
    return msgs.slice(msgs.length - root.chatVisibleCount)
  }

  function chatHoldPosition(changeFn) {
    if (!chatFlick) { changeFn(); return }
    var oldH = chatFlick.contentHeight
    var oldY = chatFlick.contentY
    root.autoScrollPinned = false
    changeFn()
    Qt.callLater(function() {
      if (chatFlick) {
        chatFlick.contentY = Math.max(0, oldY + (chatFlick.contentHeight - oldH))
      }
    })
  }

  function chatShowMore() {
    root.chatShowAll = false
    var total = root.chatTotalMessages()
    var next = Math.min(total, root.chatVisibleCount + 20)
    if (next <= root.chatVisibleCount) return
    root.chatHoldPosition(function() { root.chatVisibleCount = next })
  }

  function chatShowAllFn() {
    var total = root.chatTotalMessages()
    root.chatHoldPosition(function() {
      root.chatShowAll = true
      root.chatVisibleCount = total
    })
  }

  function chatCollapseRecent() {
    root.chatShowAll = false
    root.chatVisibleCount = 10
    root.scrollChatToEnd()
  }

  // Voice dictation state
  property bool isRecordingVoice: false
  property bool isTranscribingVoice: false

  property bool isProcessing: (rawStatus && rawStatus.state === "working") || askProc.running

  function alpha(c, a) { return Qt.rgba(c.r, c.g, c.b, a) }

  function scriptPath() {
    return Qt.resolvedUrl("botty_backend.py").toString().replace(/^file:\/\//, "")
  }

  function chatMaxY() {
    if (!chatFlick) return 0
    return Math.max(0, chatFlick.contentHeight - chatFlick.height)
  }

  function scrollChat(delta) {
    if (!chatFlick) return
    var step = Style.space(70)
    var maxY = root.chatMaxY()
    var targetY = Math.max(0, Math.min(maxY, chatFlick.contentY + delta * step))
    chatFlick.contentY = targetY
    chatFlick.returnToBounds()
    root.autoScrollPinned = (targetY >= maxY - Style.space(10))
  }

  // Exact scroll to the bottom. chatCol measures for real (no ListView
  // height estimates), so bottom is exact math. One immediate set + one
  // deferred set one frame later for a layout that just finished.
  function scrollChatToEnd() {
    if (!chatFlick) return
    root.autoScrollPinned = true
    chatFlick.contentY = root.chatMaxY()
    chatFlick.returnToBounds()
    Qt.callLater(function() {
      if (chatFlick && root.autoScrollPinned) {
        chatFlick.contentY = root.chatMaxY()
      }
    })
  }

  function fetchStatus() {
    if (!statusProc.running) {
      statusProc.running = true
    }
  }

  function fetchHistory() {
    if (!historyProc.running) {
      historyProc.running = true
    }
  }

  function fetchModels(engine) {
    var eng = engine || root.rawStatus.active_engine || "hermes"
    modelsProc.command = ["python3", root.scriptPath(), "models", "--engine", eng]
    if (!modelsProc.running) {
      modelsProc.running = true
    }
    if (!enginesProc.running) {
      enginesProc.running = true
    }
  }

  function fetchMemories() {
    if (!memoriesProc.running) {
      memoriesProc.running = true
    }
    if (!vaultProc.running) {
      vaultProc.running = true
    }
    fetchProposals()
  }

  function fetchProposals() {
    if (proposalsProc.running) return
    proposalsProc.command = ["python3", root.scriptPath(), "proposals"]
    proposalsProc.running = true
  }

  function reviewProposal(propId, approve) {
    var cmd = ["python3", root.scriptPath(), approve ? "proposal-apply" : "proposal-reject"]
    cmd.push("--")
    cmd.push(String(propId))
    reviewPropProc.command = cmd
    reviewPropProc.running = true
  }

  function fetchSkills() {
    if (!skillsProc.running) {
      skillsProc.running = true
    }
  }

  function fetchLogs() {
    logsProc.command = ["python3", root.scriptPath(), "logs"]
    logsProc.running = false
    logsProc.running = true
  }

  function clearLogsNow() {
    clearLogsProc.command = ["python3", root.scriptPath(), "clear-logs"]
    clearLogsProc.running = false
    clearLogsProc.running = true
  }

  function showSpecificLog(msgData) {
    root.selectedMsgLog = msgData
    root.currentView = "logs"
    root.fetchLogs()
  }

  function newCaptureRequestId() {
    root.captureRequestSeq += 1
    return "capture-" + Date.now().toString(36) + "-" + String(root.captureRequestSeq)
  }

  function captureReplyMatches(data) {
    // No pending request or a mismatched id: this reply belongs to an earlier
    // include (or none) and must be discarded, never adopted.
    if (!data || !root.pendingCaptureRequestId) return false
    return String(data.request_id || "") === String(root.pendingCaptureRequestId)
  }

  function cancelPendingCaptureRequest() {
    // Cancelling an include invalidates BOTH its reply and any query an IPC
    // captureAndAsk staged for it.
    root.pendingCaptureRequestId = ""
    root.pendingIpcRequestId = ""
    root.pendingIpcQuery = ""
    root.stagedCaptureRequestId = ""
    root.selectionCapture = null
  }

  function endCaptureConsent() {
    // Closing or dismissing the panel ends the consent the Include granted.
    // The pending request id is cleared here too, so a reply that arrives after
    // the close no longer matches anything and is discarded by
    // captureReplyMatches even if the panel is reopened before it lands. The
    // staged capture, the Include chip and the chip's payload are cleared with
    // it: nothing is left for a Send, and a reopened panel needs a fresh
    // Include before it can send Desktop Context (HANCORE round 3, class 1).
    var rid = String(root.pendingCaptureRequestId || root.stagedCaptureRequestId
                     || root.pendingIpcRequestId || "")
    // Stop an include still running: its file must not be minted after the
    // discard below. Any file it already wrote is revoked and removed.
    if (situationProc.running) situationProc.running = false
    root.cancelPendingCaptureRequest()
    root.situationContextEnabled = false
    root.situationData = null
    if (rid.length > 0) {
      // The request identity is invalidated on the backend too: the stored
      // capture for this include is revoked and deleted, so the file is gone
      // or unusable even if the reply lands after this close.
      discardCaptureProc.command = ["python3", root.scriptPath(), "discard-capture",
                                    "--request-id", rid]
      discardCaptureProc.running = false
      discardCaptureProc.running = true
    }
  }

  function fetchSituationContext(isIpc) {
    // Every include is a NEW request: whatever an earlier action staged is no
    // longer sendable. Until THIS reply arrives there is no capture for Send.
    root.selectionCapture = null
    root.stagedCaptureRequestId = ""
    if (isIpc !== true) {
      // A manual include also cancels an IPC query whose capture never came
      // back; it must not ride this include's reply.
      root.pendingIpcQuery = ""
      root.pendingIpcRequestId = ""
    }
    root.situationContextEnabled = true
    root.screenContextEnabled = false
    var rid = root.newCaptureRequestId()
    root.pendingCaptureRequestId = rid
    if (isIpc === true) root.pendingIpcRequestId = rid
    situationProc.command = ["python3", root.scriptPath(), "situation-context", "--request-id", rid]
    situationProc.running = false
    situationProc.running = true
  }

  function attachFileNow(filepath) {
    if (!filepath) return
    inspectProc.command = ["python3", root.scriptPath(), "inspect-file", "--", filepath]
    inspectProc.running = true
  }

  function toggleSandboxMode() {
    var newVal = !root.sandboxMode
    root.sandboxMode = newVal
    setSandboxProc.command = ["python3", root.scriptPath(), "set-sandbox", newVal ? "true" : "false"]
    setSandboxProc.running = false
    setSandboxProc.running = true
  }

  // Id of the last assistant message that is a REAL sandbox proposal. The banner
  // also renders for legacy rows detected heuristically (no sandbox_request flag);
  // those have no approvable id and the backend refuses a bypass without one, so
  // they surface as "re-run the task" instead of executing something unvetted.
  function lastPendingPermissionId() { return root.pendingPermissionId }

  function approveSandboxBypass(messageId) {
    if (!messageId) {
      root.rawStatus.last_error = "This permission card has no approval id, so it cannot be approved. Re-run the task for a fresh card."
      root.showToast(root.rawStatus.last_error, true)
      return
    }
    root.keepDraftOnSend = true
    // The approval is bound to the card the user clicked: the id travels with the
    // request and the backend resolves THAT message (a forward/backward scan for
    // "the newest proposal" let an injected card become the executed payload).
    // Mode-aware, like the card's own title, body and Deny buttons: with Sandbox
    // Mode off the message must not tell the model to bypass a boundary that is
    // not there.
    var card = null
    var msgs = (root.historyData && root.historyData.messages) || []
    for (var i = 0; i < msgs.length; i++) {
      if (msgs[i] && String(msgs[i].id || "") === String(messageId)) { card = msgs[i]; break }
    }
    root.sendQuery((card && card.sandbox_mode === true)
                     ? "I approve this action. Please bypass the sandbox and execute the proposed changes."
                     : "I approve this action. Please carry out exactly the proposed changes.",
                   "", false, false, true, messageId)
  }

  function setNotificationPref(key, value) {
    var current = root.notificationConfig || { enabled: true, on_complete: true, on_blocked: true, on_error: true }
    current[key] = value
    root.notificationConfig = current
    var cmd = ["python3", root.scriptPath(), "set-notifications"]
    if (key === "enabled") cmd.push("--enabled", value ? "true" : "false")
    if (key === "on_complete") cmd.push("--complete", value ? "true" : "false")
    if (key === "on_blocked") cmd.push("--blocked", value ? "true" : "false")
    if (key === "on_error") cmd.push("--error", value ? "true" : "false")
    setNotifProc.command = cmd
    setNotifProc.running = false
    setNotifProc.running = true
  }

  function testSystemNotification(eventKey) {
    testNotifProc.command = ["python3", root.scriptPath(), "test-notification", "--event", eventKey || "complete"]
    testNotifProc.running = false
    testNotifProc.running = true
  }

  // Approve/Deny send a fixed sentence, not the composer: setting this keeps the
  // user's draft and staged attachment across the click.
  property bool keepDraftOnSend: false

  // The composer's capture state as the submit path sees it:
  // - both flags set       -> send the capture the user reviewed (id + text)
  // - include w/o capture  -> the composer shows a chip but no capture was
  //                            staged: refuse, tell the user to re-include
  // - capture w/o include  -> the capture is not part of this request
  function resolveSubmittedSnapshot(useSituation) {
    if (!useSituation) {
      root.selectionCapture = null
      return null
    }
    var cap = root.selectionCapture
    if (!cap || !cap.capture_id || !String(cap.text || "").length) {
      return null
    }
    // The capture must be the one an include reply actually staged for the
    // current composer. A stale object (or one whose request id was never
    // recorded) is not this Send's capture.
    if (!String(cap.request_id || "").length
        || String(cap.request_id) !== String(root.stagedCaptureRequestId || "")) {
      return null
    }
    return JSON.stringify({ capture_id: String(cap.capture_id), text: String(cap.text) })
  }

  function sendQuery(text, filePath, useScreen, useSituation, bypassSandbox, approveId, denyId) {
    // Consume the flag immediately: an early return below used to leave it latched,
    // so the NEXT ordinary send silently dropped the staged attachment.
    var keepDraft = root.keepDraftOnSend
    root.keepDraftOnSend = false
    if (askProc.running || root.rawStatus.state === "working") return

    var q = text || promptInput.text || ""
    // An approval runs only the proposal: the backend refuses an approved run that
    // carries an attachment, so never attach one to it.
    var fpath = filePath || (keepDraft ? "" : root.attachedFilePath) || ""
    var scr = (useScreen !== undefined) ? useScreen : root.screenContextEnabled
    var sit = (useSituation !== undefined) ? useSituation : root.situationContextEnabled

    if (!q.trim() && !fpath && !scr && !sit) return

    // HANCORE #16527: Send must carry the capture the user reviewed, never a
    // fresh read. The composer with the chip on but no staged capture is a
    // refusal, not a re-read: the user re-includes the text explicitly.
    var snapshotPayload = root.resolveSubmittedSnapshot(sit)
    if (sit && !snapshotPayload) {
      // Durable refusal, same shape as a backend one: the toast alone was
      // replaced by the next status poll, which read as a silent drop.
      var refusal = "Desktop Context not sent: no highlighted text is staged. Select the text and click Include again, then send."
      root.rawStatus.last_error = refusal
      root.showToast(refusal, true)
      refuseProc.command = ["python3", root.scriptPath(), "local-refusal", "--message", refusal]
      refuseProc.running = false
      refuseProc.running = true
      root.rawStatus.state = "idle"
      root.rawStatus.headline = "Ready"
      return
    }

    // Flags first; the prompt is NOT an argument — it goes over stdin below, so
    // it cannot be parsed as an option and cannot be read from /proc.
    var cmd = ["python3", root.scriptPath(), "ask"]
    if (fpath) {
      if (root.attachedFileIsImage) {
        cmd.push("--image")
      } else {
        cmd.push("--file")
      }
      cmd.push(fpath)
    }
    if (scr) {
      cmd.push("--screen")
    }
    if (sit) {
      cmd.push("--situation")
    }
    if (bypassSandbox) {
      cmd.push("--bypass-sandbox")
      if (approveId) {
        cmd.push("--approve-id")
        cmd.push(String(approveId))
      }
    }
    if (denyId) {
      // Retires the proposal in the backend, so a refused card cannot be approved
      // afterwards by a later click.
      cmd.push("--deny-id")
      cmd.push(String(denyId))
    }
    // The prompt travels on stdin, never in argv: on a host without hidepid any
    // local process can read another process's command line, and the README
    // promises this. Quickshell cannot close a child's stdin, so the payload is
    // followed by a nonce line the backend stops at.
    var stdinToken = root.newStdinToken()
    cmd.push("--query-stdin")
    cmd.push("--stdin-end")
    cmd.push(stdinToken)
    // The reviewed selection snapshot rides the same stdin frame, behind its own
    // mid token: argv carries only nonces, never the reviewed text.
    var stdinPayload = q + "\n"
    if (snapshotPayload) {
      var snapToken = root.newStdinToken()
      cmd.push("--stdin-snap")
      cmd.push(snapToken)
      stdinPayload += snapToken + "\n" + snapshotPayload + "\n"
    }
    stdinPayload += stdinToken + "\n"
    root.pendingStdinPayload = stdinPayload

    askProc.command = cmd
    askProc.running = true

    // Optimistically update status and clear input
    root.rawStatus.state = "working"
    root.rawStatus.headline = "Botty thinking…"
    if (!keepDraft) {
      promptInput.text = ""
      root.promptText = ""
      root.attachedFilePath = ""
      root.attachedFileName = ""
      root.attachedFileSize = ""
      root.attachedFileIsImage = false
      root.screenContextEnabled = false
      root.situationContextEnabled = false
      root.lastCaptureInfo = null
      root.situationData = null
    }
    // The staged capture is consumed by this send regardless of keepDraft (an
    // approval never carries a capture, and a stale one must never ride a later
    // request): the id was minted for THIS submission.
    root.selectionCapture = null
    root.stagedCaptureRequestId = ""
    root.fetchHistory()
    root.scrollChatToEnd()
    Qt.callLater(function() {
      root.scrollChatToEnd()
      root.focusPrompt()
    })
  }

  function captureScreenNow() {
    // A screen capture supersedes any pending situation include: its late reply
    // must not flip the composer back to text context.
    root.cancelPendingCaptureRequest()
    captureProc.command = ["python3", root.scriptPath(), "capture", "--mode", "activewindow"]
    captureProc.running = true
  }

  function attachClipboardImage() {
    clipProc.command = ["python3", root.scriptPath(), "clip-image"]
    clipProc.running = true
  }

  // The only way the composer may take the keyboard. The chat view is hidden,
  // not destroyed, so an unguarded forceActiveFocus() from any other view (or
  // from a closed popup) silently hands the keyboard to an input the user
  // cannot see — which happened from Clear Chat, dictation, sendQuery and every
  // IPC verb.
  function focusPrompt() {
    if (!root.opened || root.currentView !== "chat") return
    if (promptInput) promptInput.forceActiveFocus()
  }

  // Qt keeps focus on an item whose ancestor was hidden, and clearing it without
  // naming a new target leaves the popup with NO focus item, so Escape and the
  // panel keys stop working. Hand the keyboard to the catcher.
  function releasePromptFocus() {
    if (promptInput) promptInput.focus = false
    if (typeof textBlock !== "undefined" && textBlock) textBlock.focus = false
    if (typeof codeBlock !== "undefined" && codeBlock) codeBlock.focus = false
    if (typeof fallbackTextBlock !== "undefined" && fallbackTextBlock) fallbackTextBlock.focus = false
    if (root.opened && keyCatcher) keyCatcher.forceActiveFocus()
  }

  function clearChat() {
    // The backend refuses to clear while a request is live (an in-flight answer
    // would resurrect the session). Do not fire a command that will be refused
    // and whose error is invisible: the button is disabled too.
    if (root.isProcessing) return
    clearProc.command = ["python3", root.scriptPath(), "clear"]
    clearProc.running = true
    root.lastMessageCount = 0
    Qt.callLater(root.focusPrompt)
  }
  function selectEngine(engineId) {
    root.rawStatus.active_engine = engineId
    setEngineProc.command = ["python3", root.scriptPath(), "set-engine", engineId]
    setEngineProc.running = true
  }

  function selectModel(modelId, providerId) {
    var eng = root.rawStatus.active_engine || "hermes"
    var cmd = ["python3", root.scriptPath(), "set-model", modelId, "--engine", eng]
    if (providerId) {
      cmd.push("--provider")
      cmd.push(providerId)
    }
    setModelProc.command = cmd
    setModelProc.running = true
  }

  function toggleVoiceDictation() {
    if (root.isRecordingVoice) {
      root.isTranscribingVoice = true
      dictateStopProc.command = ["python3", root.scriptPath(), "dictate-stop"]
      dictateStopProc.running = true
    } else {
      dictateStartProc.command = ["python3", root.scriptPath(), "dictate-start"]
      dictateStartProc.running = true
    }
  }

  // One nonce shape for every stdin-framed call. It travels in argv (a nonce is
  // not sensitive) and cannot be produced by the payload by accident.
  function newStdinToken() {
    return "EOF-" + Math.random().toString(36).slice(2, 10) + "-" + Date.now().toString(36)
  }

  function copyText(text) {
    if (!text) return
    // One Process, one frame: writing a second payload while the first child is
    // starting would give it a nonce its command line does not carry, and the
    // backend would refuse a frame it cannot trust. Queue the newer text instead.
    if (root.copyBusy || copyProc.running) {
      root.queuedCopyText = text
      return
    }
    root.copyBusy = true
    // The text goes over stdin: on a host without hidepid argv is readable by any
    // local process, and what gets copied is often the whole answer.
    var tok = root.newStdinToken()
    root.pendingCopyPayload = text + "\n" + tok + "\n"
    copyProc.command = ["python3", root.scriptPath(), "copy", "--text-stdin", "--stdin-end", tok]
    copyProc.running = true
    if (root.currentView === "chat") {
      Qt.callLater(function() { root.focusPrompt() })
    }
  }

  function compactMemoryNow() {
    compactProc.command = ["python3", root.scriptPath(), "compact"]
    compactProc.running = true
  }

  function addMemoryNow(text, isUser, fromModel) {
    if (!text || !text.trim()) return
    if (root.memBusy || addMemProc.running) {
      root.queuedMem = { text: text, isUser: !!isUser, fromModel: !!fromModel }
      return
    }
    root.memBusy = true
    var cmd = ["python3", root.scriptPath(), "add-memory"]
    if (isUser) cmd.push("--user")
    if (fromModel) cmd.push("--from-model")
    // Same reason as copyText: memory text is model output, never argv.
    var tok = root.newStdinToken()
    cmd.push("--text-stdin")
    cmd.push("--stdin-end")
    cmd.push(tok)
    root.pendingMemPayload = text + "\n" + tok + "\n"
    addMemProc.command = cmd
    addMemProc.running = true
  }

  function deleteMemoryNow(memId, isUser) {
    var cmd = ["python3", root.scriptPath(), "delete-memory"]
    if (isUser) cmd.push("--user")
    cmd.push("--")
    cmd.push(String(memId))
    delMemProc.command = cmd
    delMemProc.running = true
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: pickFileProc
    command: ["python3", root.scriptPath(), "pick-file"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(pickFileProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.path) {
            root.attachFileNow(data.path)
          }
        } catch (e) {}
      }
    }
  }
  Timer {
    id: focusTimer
    interval: 30
    running: false
    repeat: false
    onTriggered: {
      if (root.opened && root.currentView === "chat" && promptInput) {
        root.focusPrompt()
      }
    }
  }

  onOpenedChanged: {
    if (opened) {
      // SUPER+A is documented as "opens the widget and focuses the chat input":
      // returning to whatever tab was left open broke that, and left a hidden
      // view current while the user typed.
      root.currentView = "chat"
      // Ask the backend once: it derives and stores the scope of a card minted by an
      // older build under the history lock, so the card can print what it would run.
      root.fetchHistory()
      root.unreadCount = 0
      root.lastReadMessageCount = (root.historyData && root.historyData.messages) ? root.historyData.messages.length : 0
      focusTimer.start()
      Qt.callLater(function() { root.focusPrompt() })
    } else {
      // Dismissal and close are both this transition. The user closed the
      // panel, so the include consent ends here: its pending request, staged
      // capture and chip are dropped, and a late reply can never reach Send.
      root.endCaptureConsent()
      root.releasePromptFocus()
    }
  }

  onIsProcessingChanged: {
    if (!isProcessing && root.opened && root.currentView === "chat" && promptInput) {
      focusTimer.start()
      Qt.callLater(function() { root.focusPrompt() })
    }
  }

  onCurrentViewChanged: {
    if (currentView === "chat") {
      focusTimer.start()
      Qt.callLater(function() { root.focusPrompt() })
    } else {
      root.releasePromptFocus()
    }
  }
  readonly property string homeDir: Quickshell.env("HOME") || ""
  readonly property string bottyDataDir: homeDir ? homeDir + "/.local/share/botty" : ""

  FileView {
    id: statusFileView
    path: root.bottyDataDir + "/status.json"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      try {
        var data = JSON.parse(text() || "{}")
        if (data && data.ok) {
          root.rawStatus = data
          if (data.sandbox_mode !== undefined) {
            root.sandboxMode = data.sandbox_mode
          }
          if (data.notifications) {
            // Merge over the current config: a partial payload used to bind the four
            // toggles to undefined ("Unable to assign [undefined] to bool").
            root.notificationConfig = Object.assign({}, root.notificationConfig || {},
                                                    data.notifications)
          }
        }
      } catch (e) {}
    }
  }

  FileView {
    id: historyFileView
    path: root.bottyDataDir + "/history.json"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      try {
        var data = JSON.parse(text() || "{}")
        if (data) {
          var msgs = data.messages || []
          var newCount = msgs.length
          var shouldScroll = (newCount > root.lastMessageCount)
          root.lastMessageCount = newCount
          root.historyData = root.clampHistory(data)
          root.historyRev = (data.rev || 0)
          if (root.opened) {
            root.unreadCount = 0
            root.lastReadMessageCount = newCount
          } else {
            if (newCount > root.lastReadMessageCount) {
              root.unreadCount = newCount - root.lastReadMessageCount
            }
          }
          if (shouldScroll) {
            root.scrollChatToEnd()
          }
        }
      } catch (e) {}
    }
  }

  // Periodic polls: run ONLY while the agent is actively working
  // to avoid waking the CPU continuously when idle. History is polled
  // alongside status so the just-sent user message appears (and the view
  // follows to the very bottom while pinned) instead of only arriving
  // with the final answer. fetchHistory() no-ops while a fetch is in
  // flight, so this is cheap.
  Timer {
    // The interval is the user's setting, so changing it really changes the
    // poll rate (it used to be a hard-coded 1500 while the setting was dead).
    interval: Math.max(250, root.refreshIntervalSec * 1000)
    running: (root.rawStatus && root.rawStatus.state === "working") || askProc.running
    repeat: true
    triggeredOnStart: false
    onTriggered: {
      root.fetchStatus()
      root.fetchHistory()
    }
  }

  // Live pulsing animation for active thinking state
  property real pulseOpacity: 1.0
  SequentialAnimation on pulseOpacity {
    running: root.rawStatus.state === "working"
    loops: Animation.Infinite
    NumberAnimation { to: 0.35; duration: 700; easing.type: Easing.InOutQuad }
    NumberAnimation { to: 1.0; duration: 700; easing.type: Easing.InOutQuad }
  }

  // Voice recording pulsing animation
  property real voicePulseOpacity: 1.0
  SequentialAnimation on voicePulseOpacity {
    running: root.isRecordingVoice
    loops: Animation.Infinite
    NumberAnimation { to: 0.25; duration: 500; easing.type: Easing.InOutQuad }
    NumberAnimation { to: 1.0; duration: 500; easing.type: Easing.InOutQuad }
  }

  // ------------------------------------------------------------- Process Handlers
  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: statusProc
    command: ["python3", root.scriptPath(), "status"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(statusProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.rawStatus = data
            if (data.sandbox_mode !== undefined) {
              root.sandboxMode = data.sandbox_mode
            }
            if (data.notifications) {
              root.notificationConfig = Object.assign({}, root.notificationConfig || {},
                                                      data.notifications)
            }
            if (data.pending_proposals !== undefined) {
              root.pendingProposals = data.pending_proposals
            }
            if (data.approved_proposals !== undefined) {
              root.approvedProposals = data.approved_proposals
            }
            if (data.hermes_enforcement !== undefined) {
              root.hermesEnforcement = data.hermes_enforcement
            }
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: historyProc
    command: ["python3", root.scriptPath(), "history"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(historyProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.history) {
            var rrev = data.history.rev || 0
            if (rrev < root.historyRev) return
            var msgs = data.history.messages || []
            var newCount = msgs.length
            var shouldScroll = (newCount > root.lastMessageCount)
            root.lastMessageCount = newCount
            root.historyData = root.clampHistory(data.history)
            root.historyRev = rrev
            if (root.opened) {
              root.unreadCount = 0
              root.lastReadMessageCount = newCount
            } else {
              if (newCount > root.lastReadMessageCount) {
                root.unreadCount = newCount - root.lastReadMessageCount
              }
            }
            if (shouldScroll) {
              root.scrollChatToEnd()
            }
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: inspectProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(inspectProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.attachedFilePath = data.path
            root.attachedFileName = data.filename
            root.attachedFileSize = data.size_str
            root.attachedFileIcon = data.icon || "󰈔"
            root.attachedFileIsImage = Boolean(data.is_image)
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: refuseProc
    // Local refusals (no staged capture) persist via the backend so they land
    // in status.json and history.json like every other refusal; the answer is
    // ignored, the durable record is the point.
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(refuseProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchHistory()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: askProc
    stdinEnabled: true
    onStarted: {
      if (root.pendingStdinPayload.length > 0) {
        askProc.write(root.pendingStdinPayload)
        root.pendingStdinPayload = ""
      }
    }
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(askProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchHistory()
      }
    }
    stderr: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(askProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchHistory()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: captureProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(captureProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.attachedFilePath = data.image_path
            root.attachedFileName = data.filename
            root.attachedFileSize = "Capture"
            root.attachedFileIcon = "󰄀"
            root.attachedFileIsImage = true
            root.screenContextEnabled = true
            root.situationContextEnabled = false
            root.lastCaptureInfo = data
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: situationProc
    command: ["python3", root.scriptPath(), "situation-context"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(situationProc) }
      onStreamFinished: {
        var data = null
        try {
          data = JSON.parse(text || "{}")
        } catch (e) {
          data = null
        }
        // Request binding: only the reply for the include request that is
        // pending NOW may be adopted. A reply for request A arriving after B
        // started is discarded whole (never promoted to the current composer).
        if (!root.captureReplyMatches(data)) return
        var rid = String(root.pendingCaptureRequestId)
        root.pendingCaptureRequestId = ""
        if (!data.ok) {
          // A failed include clears the staged capture and any IPC query bound
          // to it: the next Send is refused, never given an earlier capture.
          root.selectionCapture = null
          root.stagedCaptureRequestId = ""
          root.situationData = null
          root.screenContextEnabled = false
          root.pendingIpcQuery = ""
          root.pendingIpcRequestId = ""
          var refusal = "Desktop Context not captured: the include request failed. Select the text and click Include again."
          root.rawStatus.last_error = refusal
          root.rawStatus.state = "error"
          root.rawStatus.headline = "Desktop Context failed"
          root.showToast(refusal, true)
          refuseProc.command = ["python3", root.scriptPath(), "local-refusal", "--message", refusal]
          refuseProc.running = false
          refuseProc.running = true
          return
        }
        root.situationData = data
        root.situationContextEnabled = true
        root.screenContextEnabled = false
        // Include-time capture: whatever the backend read RIGHT NOW is what
        // the user chose to include. The stamped id travels with the composer
        // state and the submit hands the captured value back — Send never
        // re-reads the selection (HANCORE #16527).
        if (data.selection && data.selection.length > 0 && data.selection_capture && data.selection_capture.capture_id) {
          root.selectionCapture = {
            capture_id: String(data.selection_capture.capture_id),
            text: String(data.selection_capture.text || data.selection),
            request_id: rid
          }
          root.stagedCaptureRequestId = rid
        } else {
          root.selectionCapture = null
          root.stagedCaptureRequestId = ""
        }
        // An IPC captureAndAsk staged a query: send it only when THIS reply is
        // the request that staged it; otherwise it is dropped, not reused.
        if (root.pendingIpcQuery.length > 0 && root.pendingIpcRequestId === rid) {
          var q = root.pendingIpcQuery
          root.pendingIpcQuery = ""
          root.pendingIpcRequestId = ""
          root.sendQuery(q, "", false, true)
        } else if (root.pendingIpcQuery.length > 0) {
          root.pendingIpcQuery = ""
          root.pendingIpcRequestId = ""
        }
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: discardCaptureProc
    command: ["python3", root.scriptPath(), "discard-capture"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(discardCaptureProc) }
      // The answer is only a count; the durable effect is the file removal and
      // the revocation marker on the backend. Nothing to mirror into the UI.
      onStreamFinished: {}
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: logsProc
    command: ["python3", root.scriptPath(), "logs"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(logsProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.logsData = data
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: clearLogsProc
    command: ["python3", root.scriptPath(), "clear-logs"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(clearLogsProc) }
      onStreamFinished: {
        root.fetchLogs()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: setSandboxProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(setSandboxProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.sandbox_mode !== undefined) {
            root.sandboxMode = data.sandbox_mode
          }
        } catch (e) {}
        root.fetchStatus()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: getSandboxProc
    command: ["python3", root.scriptPath(), "get-sandbox"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(getSandboxProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.sandbox_mode !== undefined) {
            root.sandboxMode = data.sandbox_mode
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: setNotifProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(setNotifProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.notifications) {
            root.notificationConfig = data.notifications
          }
        } catch (e) {}
        root.fetchStatus()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: getNotifProc
    command: ["python3", root.scriptPath(), "get-notifications"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(getNotifProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.notifications) {
            root.notificationConfig = data.notifications
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: testNotifProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(testNotifProc) }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: clipProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(clipProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.attachedFilePath = data.image_path
            root.attachedFileName = data.filename
            root.attachedFileSize = "Clipboard"
            root.attachedFileIcon = "󰋩"
            root.attachedFileIsImage = true
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: clearProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(clearProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchHistory()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: enginesProc
    command: ["python3", root.scriptPath(), "engines"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(enginesProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.enginesData = data
            root.rawStatus.active_engine = data.active_engine
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: setEngineProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(setEngineProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchModels(root.rawStatus.active_engine)
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: modelsProc
    command: ["python3", root.scriptPath(), "models", "--engine", (root.rawStatus.active_engine || "hermes")]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(modelsProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.modelsCatalog = data
            root.rawStatus.active_model = data.active_model
            root.rawStatus.active_provider = data.active_provider
            // Preserve the user's provider tab: only initialise or repair
            // selectedProviderId, never clobber it on background refreshes.
            // Otherwise browsing any provider snaps back to the active one
            // ("redirects to the OpenCode Go page") and selection feels broken.
            var providers = data.providers || []
            var stillExists = false
            for (var i = 0; i < providers.length; i++) {
              if (providers[i].id === root.selectedProviderId) { stillExists = true; break }
            }
            if (!root.selectedProviderId || !stillExists) {
              if (data.active_provider && providers.some(function(p) { return p.id === data.active_provider })) {
                root.selectedProviderId = data.active_provider
              } else if (providers.length > 0) {
                root.selectedProviderId = providers[0].id
              }
            }
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: setModelProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(setModelProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            // Apply immediately so the UI reflects the switch without
            // waiting for the fetch round-trip.
            if (data.model) root.rawStatus.active_model = data.model
            if (data.provider) {
              root.rawStatus.active_provider = data.provider
              root.selectedProviderId = data.provider
            }
          }
        } catch (e) {}
        root.fetchStatus()
        root.fetchModels()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: dictateStartProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(dictateStartProc) }
      onStreamFinished: {
        var data = null
        try {
          data = JSON.parse(text || "{}")
        } catch (e) {
          data = null
        }
        if (!data || !data.ok || !data.recording) {
          root.isRecordingVoice = false
          var msg = (data && data.error) || "Could not start voice recording."
          root.rawStatus.last_error = msg
          root.showToast(msg, true)
          return
        }
        root.isRecordingVoice = true
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: dictateStopProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(dictateStopProc) }
      onStreamFinished: {
        root.isRecordingVoice = false
        root.isTranscribingVoice = false
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok && data.text) {
            var current = promptInput.text.trim()
            promptInput.text = current.length > 0 ? (current + " " + data.text) : data.text
            root.focusPrompt()
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: memoriesProc
    command: ["python3", root.scriptPath(), "memories"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(memoriesProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.memoriesData = data.memories || []
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: vaultProc
    command: ["python3", root.scriptPath(), "vault-status"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(vaultProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.vaultSecurity = data
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: delMemProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(delMemProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchMemories()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: proposalsProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(proposalsProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            var pending = []
            var approved = []
            var all = data.proposals || []
            for (var i = 0; i < all.length; i++) {
              if (all[i].status === "pending") pending.push(all[i])
              else if (all[i].status === "approved") approved.push(all[i])
            }
            root.proposalsData = all
            root.pendingProposals = pending.length
            root.approvedProposals = approved.length
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: reviewPropProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(reviewPropProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchMemories()
        root.fetchHistory()
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: skillsProc
    command: ["python3", root.scriptPath(), "skills"]
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(skillsProc) }
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok) {
            root.skillsData = data.skills || []
          }
        } catch (e) {}
      }
    }
  }

  Process {
    onRunningChanged: { if (running) root.procWatchStart(this); else root.procWatchStop(this) }
    id: compactProc
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(compactProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchMemories()
        root.fetchHistory()
      }
    }
  }

  Process {
    id: addMemProc
    stdinEnabled: true
    onStarted: {
      if (root.pendingMemPayload.length > 0) {
        addMemProc.write(root.pendingMemPayload)
        root.pendingMemPayload = ""
      }
    }
    onRunningChanged: {
      if (running) root.procWatchStart(this); else root.procWatchStop(this)
      if (running) return
      root.memBusy = false
      if (root.queuedMem !== null) {
        var next = root.queuedMem
        root.queuedMem = null
        root.addMemoryNow(next.text, next.isUser, next.fromModel)
      }
    }
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > root.maxCollectorChars) root.procOutputOverflow(addMemProc) }
      onStreamFinished: {
        root.fetchStatus()
        root.fetchMemories()
      }
    }
  }

  Process {
    id: copyProc
    stdinEnabled: true
    onStarted: {
      if (root.pendingCopyPayload.length > 0) {
        copyProc.write(root.pendingCopyPayload)
        root.pendingCopyPayload = ""
      }
    }
    onRunningChanged: {
      if (running) root.procWatchStart(this); else root.procWatchStop(this)
      if (running) return
      root.copyBusy = false
      if (root.queuedCopyText.length > 0) {
        var next = root.queuedCopyText
        root.queuedCopyText = ""
        root.copyText(next)
      }
    }
  }

  // ------------------------------------------------------------- IPC Handlers
  IpcHandler {
    enabled: true
    target: root.ipcTarget
    function open(): void { root.open(); focusTimer.start(); Qt.callLater(function() { root.focusPrompt() }) }
    function close(): void { root.close() }
    function toggle(): void { root.toggle(); if (root.opened) { focusTimer.start(); Qt.callLater(function() { root.focusPrompt() }) } }
    function refresh(): void { root.fetchStatus(); root.fetchHistory() }
    // The sibling verbs switch to the chat view first; without it the query ran
    // behind whatever view was current and the answer was never shown.
    function ask(query: string): void { root.currentView = "chat"; root.open(); focusTimer.start(); root.sendQuery(query, "", false, false) }
    // IPC verbs must go through the same include-time capture as the composer:
    // stage the situation context first (which stamps the capture id), then send
    // with the composer flag on so the capture rides the frame.
    function captureAndAsk(query: string): void {
      root.currentView = "chat"
      root.open()
      focusTimer.start()
      root.pendingIpcQuery = String(query || "")
      root.fetchSituationContext(true)
    }
    function situationContext(): void {
      root.currentView = "chat"
      if (root.opened && root.situationContextEnabled) {
        root.situationContextEnabled = false
        root.situationData = null
        root.cancelPendingCaptureRequest()
        root.selectionCapture = null
      } else {
        root.fetchSituationContext()
        if (!root.opened) {
          root.toggle()
        }
        focusTimer.start()
        Qt.callLater(function() { root.focusPrompt() })
      }
    }
    function captureWindowContext(): void {
      root.situationContext()
    }
    function captureScreenshot(): void {
      root.currentView = "chat"
      if (root.opened && root.screenContextEnabled) {
        root.screenContextEnabled = false
        root.attachedFilePath = ""
        root.lastCaptureInfo = null
      } else {
        root.captureScreenNow()
        if (!root.opened) {
          root.toggle()
        }
        focusTimer.start()
        Qt.callLater(function() { root.focusPrompt() })
      }
    }
    function attach(path: string): void { root.attachFileNow(path) }
    function clear(): void { root.clearChat() }
  }

  IpcHandler {
    enabled: true
    target: "botty"
    function open(): void { if (!root.opened) root.toggle(); focusTimer.start(); Qt.callLater(function() { root.focusPrompt() }) }
    function close(): void { if (root.opened) root.toggle() }
    function toggle(): void { root.toggle(); if (root.opened) { focusTimer.start(); Qt.callLater(function() { root.focusPrompt() }) } }
    function refresh(): void { root.fetchStatus(); root.fetchHistory() }
    function ask(query: string): void { root.currentView = "chat"; if (!root.opened) root.toggle(); focusTimer.start(); root.sendQuery(query, "", false, false) }
    function captureAndAsk(query: string): void {
      root.currentView = "chat"
      if (!root.opened) root.toggle()
      focusTimer.start()
      root.pendingIpcQuery = String(query || "")
      root.fetchSituationContext(true)
    }
    function situationContext(): void {
      root.currentView = "chat"
      if (root.opened && root.situationContextEnabled) {
        root.situationContextEnabled = false
        root.situationData = null
        root.cancelPendingCaptureRequest()
        root.selectionCapture = null
      } else {
        root.fetchSituationContext()
        if (!root.opened) {
          root.toggle()
        }
        focusTimer.start()
        Qt.callLater(function() { root.focusPrompt() })
      }
    }
    function captureWindowContext(): void {
      root.situationContext()
    }
    function captureScreenshot(): void {
      root.currentView = "chat"
      if (root.opened && root.screenContextEnabled) {
        root.screenContextEnabled = false
        root.attachedFilePath = ""
        root.lastCaptureInfo = null
      } else {
        root.captureScreenNow()
        if (!root.opened) {
          root.toggle()
        }
        focusTimer.start()
        Qt.callLater(function() { root.focusPrompt() })
      }
    }
    function attach(path: string): void { root.attachFileNow(path) }
    function clear(): void { root.clearChat() }
  }
  // ------------------------------------------------------------- Bar Button (Icon Mode)
  BarIconButton {
    id: button
    anchors.fill: parent
    visible: !root.barShowsText
    bar: root.bar
    text: Model.statusIcon(root.rawStatus.state)
    tooltipText: Model.getTooltipText(root.rawStatus, root.pendingPermissionId !== "")
    active: root.showStatusInBar && (root.rawStatus.state === "working" || root.rawStatus.state === "waiting")
    activeColor: root.showStatusInBar
      ? Model.statusColor(root.rawStatus.state, root.barForeground, root.activeInk, root.urgent, root.warning)
      : root.barForeground
    opacity: root.showStatusInBar && root.rawStatus.state === "working" ? root.pulseOpacity : 1.0

    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) {
        if (root.opened && root.situationContextEnabled) {
          root.situationContextEnabled = false
          root.situationData = null
          root.cancelPendingCaptureRequest()
          root.selectionCapture = null
        } else {
          root.fetchSituationContext()
          root.open()
        }
      } else {
        root.toggle()
      }
    }

    Rectangle {
      id: iconDot
      visible: (root.showStatusInBar || root.pendingPermissionId !== "") && ((!root.opened && root.unreadCount > 0)
               || root.pendingPermissionId !== ""
               || root.rawStatus.state === "working" || root.rawStatus.state === "error")
      anchors.top: parent.top
      anchors.right: parent.right
      anchors.topMargin: Style.space(3)
      anchors.rightMargin: Style.space(3)
      width: Style.space(6)
      height: Style.space(6)
      radius: width / 2
      color: root.pendingPermissionId !== ""
        ? root.urgent
        : Model.statusColor(root.rawStatus.state, root.activeInk, root.activeInk, root.urgent, root.warning)
    }
  }

  // ------------------------------------------------------------- Bar Button (Data / Status Mode)
  Item {
    id: dataButton
    anchors.fill: parent
    visible: root.barShowsText

    function triggerPress(buttonCode) {
      if (root.bar) root.bar.hideTooltip(dataButton)
      if (buttonCode === Qt.RightButton) {
        if (root.opened && root.situationContextEnabled) {
          root.situationContextEnabled = false
          root.situationData = null
          root.cancelPendingCaptureRequest()
          root.selectionCapture = null
        } else {
          root.fetchSituationContext()
          root.open()
        }
      } else {
        root.toggle()
      }
    }

    implicitWidth: chipRow.implicitWidth + Style.space(16)
    implicitHeight: chipRow.implicitHeight

    RowLayout {
      id: chipRow
      anchors.centerIn: parent
      spacing: Style.space(6)

      Text {
        textFormat: Text.PlainText
        text: Model.statusIcon(root.rawStatus.state)
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        color: root.showStatusInBar
          ? Model.statusColor(root.rawStatus.state, root.barForeground, root.activeInk, root.urgent, root.warning)
          : root.barForeground
        opacity: root.showStatusInBar && root.rawStatus.state === "working" ? root.pulseOpacity : 1.0
      }

      Text {
        textFormat: Text.PlainText
        // A pending card outranks the last-request snippet in every text mode:
        // Status mode used to show the previous query while a write waited.
        // Compact mode used to map a stale "Permission Required" headline to APPROVE
        // long after the card expired; the card scan is the only source of truth.
        text: root.pendingPermissionId !== ""
          ? Model.statusBadgeText("waiting", "Permission Required")
          : (root.barDisplay.toLowerCase() === "compact")
            ? Model.statusBadgeText(root.rawStatus.state, "")
            : Model.getBarHeadline(root.rawStatus, 24)
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        color: root.barForeground
        elide: Text.ElideRight
      }

      Rectangle {
        visible: (root.showStatusInBar || root.pendingPermissionId !== "") && ((!root.opened && root.unreadCount > 0)
               || root.pendingPermissionId !== ""
               || root.rawStatus.state === "working" || root.rawStatus.state === "error")
        width: Style.space(6)
        height: Style.space(6)
        radius: width / 2
        color: root.pendingPermissionId !== ""
          ? root.urgent
          : Model.statusColor(root.rawStatus.state, root.activeInk, root.activeInk, root.urgent, root.warning)
      }
    }

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      hoverEnabled: true
      onClicked: function(mouse) { dataButton.triggerPress(mouse.button) }
      onContainsMouseChanged: {
        if (!root.bar) return
        if (containsMouse) root.bar.showTooltip(dataButton,
                                               Model.getTooltipText(root.rawStatus,
                                                                    root.pendingPermissionId !== ""))
        else root.bar.hideTooltip(dataButton)
      }
      Component.onCompleted: if (root.bar && root.bar.registerClickTarget) root.bar.registerClickTarget(dataButton)
      Component.onDestruction: if (root.bar && root.bar.unregisterClickTarget) root.bar.unregisterClickTarget(dataButton)
    }
  }

  // ------------------------------------------------------------- Main Popup Card
  KeyboardPanel {
    id: popup
    anchorItem: root.barShowsText ? dataButton : button
    bar: root.bar
    owner: root
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: Style.space(560)
    readonly property real baseContentHeight: Style.space(680)
    readonly property real extraInputHeight: (root.currentView === "chat" && typeof promptInputContainer !== "undefined" && promptInputContainer)
      ? Math.max(0, promptInputContainer.implicitHeight - Style.space(32))
      : 0
    contentHeight: Math.min(baseContentHeight + extraInputHeight, popup.availableCardHeight > 0 ? popup.availableCardHeight : Style.space(850))

    onOpenChanged: {
      if (open) {
        statusFileView.reload()
        historyFileView.reload()
        root.fetchStatus()
        root.fetchHistory()
        root.fetchModels()
        focusTimer.start()
        Qt.callLater(function() {
          if (root.currentView === "chat" && promptInput) {
            root.focusPrompt()
          }
        })
      }
    }

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      // A hidden view must not hold a live text input: the chat view is only
      // made invisible, its prompt TextArea survives, and Qt does not clear
      // keyboard focus when an ancestor is hidden. Without the opened/view
      // guards the catcher stayed blocked on the Memories and Settings tabs, so
      // keys fell through to the invisible prompt and Enter there could send a
      // query from a view the user was not looking at.
      blocked: (root.opened && root.currentView === "chat" && promptInput && promptInput.activeFocus)
        || (root.opened && root.currentView === "memories" && newMemLoader.item && newMemLoader.item.inputActiveFocus)
        || (root.opened && root.currentView === "settings"
            && settingsViewItem.settingsTab === "models"
            && modelSearchLoader.item && modelSearchLoader.item.activeFocus)

      onMoveRequested: function(dx, dy) {
        if (root.currentView === "chat" && dy !== 0) {
          root.scrollChat(dy > 0 ? 1 : -1)
        }
      }

      onCloseRequested: root.close()

      onTextKey: function(t) {
        if (root.opened && root.currentView === "chat" && promptInput) {
          root.focusPrompt()
          promptInput.text = promptInput.text + t
        } else if (root.currentView === "settings"
                   && settingsViewItem.settingsTab === "models" && modelSearchLoader.item) {
          modelSearchLoader.item.forceActiveFocus()
          modelSearchLoader.item.text = modelSearchLoader.item.text + t
        }
      }

      ColumnLayout {
        anchors.fill: parent
        anchors.margins: Style.space(6)
        spacing: Style.space(10)
      // ========================================================= Header Row
      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(12)

        BorderSurface {
          implicitWidth: Style.space(38)
          implicitHeight: Style.space(38)
          radius: Style.space(19)
          color: root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.15)
          borderSpec: Border.controlSpec("normal", root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.4), root.accent)

          Text {
            textFormat: Text.PlainText
            anchors.centerIn: parent
            text: Model.statusIcon(root.rawStatus.state)
            color: Model.statusColor(root.rawStatus.state, root.foreground, root.accent, root.urgent, root.warning)
            font.family: root.fontFamily
            font.pixelSize: Style.space(20)
            opacity: root.showStatusInBar && root.rawStatus.state === "working" ? root.pulseOpacity : 1.0
          }
        }

        ColumnLayout {
          Layout.fillWidth: true
          spacing: Style.space(2)

          RowLayout {
            spacing: Style.space(6)

            Text {
              textFormat: Text.PlainText
              text: "Botty 🐼"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
            }

            Rectangle {
              radius: Style.space(4)
              color: root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.2)
              border.color: root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.5)
              border.width: 1
              implicitWidth: statusText.implicitWidth + Style.space(8)
              implicitHeight: statusText.implicitHeight + Style.space(3)

              Text {
                id: statusText
                anchors.centerIn: parent
                text: Model.statusBadgeText(root.rawStatus.state,
                                    root.pendingPermissionId !== "" ? "Permission Required" : "")
                textFormat: Text.PlainText
                font.family: root.fontFamily
                font.pixelSize: Style.space(9)
                font.bold: true
                color: Model.statusColor(root.rawStatus.state, root.foreground, root.accent, root.urgent, root.warning)
              }
            }

            Rectangle {
              radius: Style.space(4)
              color: root.alpha(root.foreground, 0.08)
              implicitWidth: engineText.implicitWidth + Style.space(8)
              implicitHeight: engineText.implicitHeight + Style.space(3)

              Text {
                id: engineText
                anchors.centerIn: parent
                text: String(root.rawStatus.active_engine || "hermes").toUpperCase()
                textFormat: Text.PlainText
                font.family: root.fontFamily
                font.pixelSize: Style.space(9)
                font.bold: true
                color: root.accent
              }
            }
          }

          Text {
            text: (root.rawStatus.active_model || "ox-alpha-free") + " (" + (root.rawStatus.active_provider || "opencode-go") + ")"
            textFormat: Text.PlainText
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            Layout.fillWidth: true
          }
        }

        // Header View Switchers & Action Buttons
        RowLayout {
          spacing: Style.space(4)

          Button {
            iconText: "󰭹"
            tooltipText: "Chat"
            selected: root.currentView === "chat"
            implicitWidth: Style.space(32)
            implicitHeight: Style.space(32)
            onClicked: root.currentView = "chat"
          }

          Button {
            iconText: "󰈙"
            tooltipText: "Agent Logs & Full Responses"
            selected: root.currentView === "logs"
            implicitWidth: Style.space(32)
            implicitHeight: Style.space(32)
            onClicked: {
              root.selectedMsgLog = null
              root.currentView = "logs"
              root.fetchLogs()
            }
          }

          Button {
            iconText: "󰋚"
            tooltipText: (() => {
              var parts = []
              if (root.pendingProposals > 0) parts.push(root.pendingProposals + " pending")
              if (root.approvedProposals > 0) parts.push(root.approvedProposals + " approved")
              if (parts.length > 0) return "Memories & Skills — " + parts.join(", ")
              return "Memories & Skills"
            })()
            selected: root.currentView === "memories"
            implicitWidth: Style.space(32)
            implicitHeight: Style.space(32)
            // Badge dot when proposals await review or have been approved
            Rectangle {
              visible: root.pendingProposals > 0 || root.approvedProposals > 0
              anchors.top: parent.top
              anchors.right: parent.right
              width: Style.space(9)
              height: Style.space(9)
              radius: width / 2
              color: root.pendingProposals > 0 ? root.warning : root.accent
            }
            onClicked: {
              root.currentView = "memories"
              root.fetchMemories()
              root.fetchSkills()
            }
          }

          Button {
            iconText: "󰒓"
            tooltipText: "Agents, Providers & Models"
            selected: root.currentView === "settings"
            implicitWidth: Style.space(32)
            implicitHeight: Style.space(32)
            onClicked: {
              root.currentView = "settings"
              root.fetchModels()
            }
          }

          Button {
            iconText: "󰆴"
            tooltipText: "Clear Chat"
            implicitWidth: Style.space(32)
            implicitHeight: Style.space(32)
            // The shared Button renders no disabled state, so hiding is the only
            // honest way to not offer a click that does nothing.
            visible: !root.isProcessing
            onClicked: root.clearChat()
          }

          Button {
            iconText: "󰅖"
            tooltipText: "Close Panel"
            implicitWidth: Style.space(32)
            implicitHeight: Style.space(32)
            onClicked: root.close()
          }
        }
      }

      PanelSeparator { Layout.fillWidth: true }

      // ========================================================= VIEW: CHAT
      Item {
        id: chatViewItem
        visible: root.currentView === "chat"
        Layout.fillWidth: true
        Layout.fillHeight: true

        MouseArea {
          anchors.fill: parent
          z: -1
          onClicked: root.focusPrompt()
        }
        ColumnLayout {
          anchors.fill: parent
          spacing: Style.space(8)

          // Scrollable Chat Message List Container
          Item {
            id: chatListContainer
            Layout.fillWidth: true
            Layout.fillHeight: true

            Flickable {
              id: chatFlick
              anchors.fill: parent
              contentWidth: width
              contentHeight: chatCol.height
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              flickableDirection: Flickable.VerticalFlick

              ScrollBar.vertical: ScrollBar {
                id: chatVerticalScrollBar
                policy: ScrollBar.AsNeeded
                active: true
              }

              // Follow the tail while pinned: safe here because setting
              // contentY cannot change contentHeight in a plain Flickable
              // (the old ListView estimation feedback loop is gone).
              // Covers new messages AND streaming growth of the last one.
              onContentHeightChanged: {
                if (root.autoScrollPinned && !dragging) {
                  contentY = Math.max(0, contentHeight - height)
                }
              }

              onContentYChanged: {
                if (dragging || flicking) {
                  root.autoScrollPinned = atYEnd
                }
              }

              onMovementStarted: {
                root.autoScrollPinned = atYEnd
              }

              onMovementEnded: {
                root.autoScrollPinned = atYEnd
              }

              Keys.onPressed: function(event) {
                if (event.key === Qt.Key_Up) {
                  root.scrollChat(-1)
                  event.accepted = true
                  root.focusPrompt()
                  return
                }
                if (event.key === Qt.Key_Down) {
                  root.scrollChat(1)
                  event.accepted = true
                  root.focusPrompt()
                  return
                }
                if (event.key === Qt.Key_PageUp) {
                  root.scrollChat(-4)
                  event.accepted = true
                  root.focusPrompt()
                  return
                }
                if (event.key === Qt.Key_PageDown) {
                  root.scrollChat(4)
                  event.accepted = true
                  root.focusPrompt()
                  return
                }
                if (event.key === Qt.Key_Escape) {
                  root.close()
                  event.accepted = true
                  return
                }
                if (event.text && event.text.length > 0 && promptInput && !promptInput.activeFocus
                    && root.opened && root.currentView === "chat") {
                  root.focusPrompt()
                  promptInput.text = promptInput.text + event.text
                  event.accepted = true
                  return
                }
              }
              Column {
                id: chatCol
                width: chatFlick.width
                spacing: Style.space(10)

                // Compact history header: paging controls for older messages.
                BorderSurface {
                  visible: root.chatTotalMessages() > 10
                  width: chatCol.width
                  implicitHeight: historyHeadCol.implicitHeight + Style.space(16)
                  radius: Style.space(8)
                  color: root.alpha(root.foreground, 0.04)
                  borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.12), root.accent)

                  ColumnLayout {
                    id: historyHeadCol
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: Style.space(8)
                    spacing: Style.space(6)

                    Text {
                      textFormat: Text.PlainText
                      visible: root.chatHiddenCount() > 0
                      text: root.chatHiddenCount() + " older messages"
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      color: root.muted
                    }

                    RowLayout {
                      spacing: Style.space(6)

                      BorderSurface {
                        visible: root.chatHiddenCount() > 0
                        implicitWidth: pillMoreText.implicitWidth + Style.space(16)
                        implicitHeight: Style.space(22)
                        radius: Style.space(11)
                        color: pillMoreMouse.containsMouse ? root.accent : root.alpha(root.accent, 0.12)
                        borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.4), root.accent)
                        Text {
                          textFormat: Text.PlainText
                          id: pillMoreText
                          anchors.centerIn: parent
                          text: "+ Show 20 more"
                          font.family: root.fontFamily
                          font.pixelSize: Style.space(10)
                          color: pillMoreMouse.containsMouse ? Commons.Color.background : root.foreground
                        }
                        MouseArea {
                          id: pillMoreMouse
                          anchors.fill: parent
                          hoverEnabled: true
                          cursorShape: Qt.PointingHandCursor
                          onClicked: root.chatShowMore()
                        }
                      }

                      BorderSurface {
                        visible: root.chatHiddenCount() > 0
                        implicitWidth: pillAllText.implicitWidth + Style.space(16)
                        implicitHeight: Style.space(22)
                        radius: Style.space(11)
                        color: pillAllMouse.containsMouse ? root.accent : root.alpha(root.accent, 0.12)
                        borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.4), root.accent)
                        Text {
                          textFormat: Text.PlainText
                          id: pillAllText
                          anchors.centerIn: parent
                          text: "Show all"
                          font.family: root.fontFamily
                          font.pixelSize: Style.space(10)
                          color: pillAllMouse.containsMouse ? Commons.Color.background : root.foreground
                        }
                        MouseArea {
                          id: pillAllMouse
                          anchors.fill: parent
                          hoverEnabled: true
                          cursorShape: Qt.PointingHandCursor
                          onClicked: root.chatShowAllFn()
                        }
                      }

                      BorderSurface {
                        visible: root.chatHiddenCount() === 0 && root.chatTotalMessages() > 10
                        implicitWidth: pillCollapseText.implicitWidth + Style.space(16)
                        implicitHeight: Style.space(22)
                        radius: Style.space(11)
                        color: pillCollapseMouse.containsMouse ? root.accent : root.alpha(root.foreground, 0.12)
                        borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.25), root.accent)
                        Text {
                          textFormat: Text.PlainText
                          id: pillCollapseText
                          anchors.centerIn: parent
                          text: "Collapse to recent"
                          font.family: root.fontFamily
                          font.pixelSize: Style.space(10)
                          color: pillCollapseMouse.containsMouse ? Commons.Color.background : root.foreground
                        }
                        MouseArea {
                          id: pillCollapseMouse
                          anchors.fill: parent
                          hoverEnabled: true
                          cursorShape: Qt.PointingHandCursor
                          onClicked: root.chatCollapseRecent()
                        }
                      }
                    }
                  }
                }

                Repeater {
                  id: chatRepeater
                  model: root.chatVisibleMessages()
                  delegate: Item {
                  id: msgDelegate
                  width: chatCol.width
                implicitHeight: msgCard.implicitHeight + Style.space(4)

                readonly property bool isUser: modelData.role === "user"
                readonly property bool isSummary: Boolean(modelData.is_summary || modelData.role === "system")
                readonly property var blocks: Model.parseBlocks(modelData.content || "")
                readonly property var attachments: modelData.attachments || []
                readonly property var actions: modelData.actions || []
                readonly property string assistantModel: {
                  if (modelData.model && String(modelData.model).trim().length > 0) {
                    return String(modelData.model).trim()
                  }
                  return String(root.rawStatus.active_model || "ox-alpha-free")
                }
                readonly property string assistantEngine: {
                  if (modelData.engine && String(modelData.engine).trim().length > 0) {
                    return String(modelData.engine).trim()
                  }
                  return String(root.rawStatus.active_engine || "hermes")
                }

                BorderSurface {
                  id: msgCard
                  anchors.left: isUser ? undefined : parent.left
                  anchors.right: isUser ? parent.right : undefined
                  anchors.leftMargin: isUser ? 0 : Style.space(4)
                  anchors.rightMargin: isUser ? Style.space(4) : 0
                  width: isUser ? Math.min(parent.width * 0.88, Math.max(contentCol.implicitWidth + Style.space(24), Style.space(140))) : (parent.width - Style.space(8))
                  implicitHeight: contentCol.implicitHeight + Style.space(20)
                  radius: Style.space(10)
                  color: isSummary ? root.alpha(root.warning, 0.08) : (isUser ? root.alpha(root.accent, 0.12) : root.alpha(root.foreground, 0.04))
                  borderSpec: Border.controlSpec("normal", isSummary ? root.alpha(root.warning, 0.3) : (isUser ? root.alpha(root.accent, 0.3) : root.alpha(root.foreground, 0.12)), isSummary ? root.warning : root.accent)

                  ColumnLayout {
                    id: contentCol
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: Style.space(10)
                    spacing: Style.space(6)

                    // Sender Header & Timestamp
                    RowLayout {
                      Layout.fillWidth: true
                      spacing: Style.space(6)

                      Text {
                        textFormat: Text.PlainText
                        text: isSummary ? "📌 Context Compacted" : (isUser ? "You" : "Botty 🐼")
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        color: isSummary ? root.foreground : (isUser ? root.accent : root.foreground)
                      }

                      // Agent badge for assistant answers
                      BorderSurface {
                        id: agentBadge
                        visible: !isUser && !isSummary && Boolean(assistantEngine.length > 0)
                        readonly property var agInfo: Model.agentLogoInfo(assistantEngine)
                        implicitHeight: Style.space(19)
                        implicitWidth: agRow.implicitWidth + Style.space(10)
                        radius: Style.space(4)
                        color: root.alpha(agInfo.color, 0.08)
                        borderSpec: Border.controlSpec("normal", root.alpha(agInfo.color, 0.22), agInfo.color)

                        Row {
                          id: agRow
                          anchors.centerIn: parent
                          spacing: Style.space(4)

                          Item {
                            width: Style.space(11)
                            height: Style.space(11)
                            anchors.verticalCenter: parent.verticalCenter

                            Image {
                              id: agLogoImg
                              anchors.fill: parent
                              source: (agentBadge.agInfo && agentBadge.agInfo.svg) ? Qt.resolvedUrl(agentBadge.agInfo.svg) : ""
                              sourceSize.width: Style.space(22)
                              sourceSize.height: Style.space(22)
                              fillMode: Image.PreserveAspectFit
                              visible: status === Image.Ready
                            }

                            Text {
                              textFormat: Text.PlainText
                              anchors.centerIn: parent
                              visible: agLogoImg.status !== Image.Ready
                              text: (agentBadge.agInfo && agentBadge.agInfo.fallbackIcon) ? agentBadge.agInfo.fallbackIcon : "󱚣"
                              font.family: root.fontFamily
                              font.pixelSize: Style.space(9)
                              color: agentBadge.agInfo.color
                            }
                          }

                          Text {
                            textFormat: Text.PlainText
                            text: agentBadge.agInfo.name || "Agent"
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(9)
                            font.bold: true
                            color: root.foreground
                            anchors.verticalCenter: parent.verticalCenter
                          }
                        }
                      }

                      // Model badge for assistant answers
                      BorderSurface {
                        id: modelBadge
                        visible: !isUser && Boolean(assistantModel.length > 0)
                        readonly property var logoInfo: Model.modelLogoInfo(assistantModel, assistantEngine)
                        implicitHeight: Style.space(19)
                        implicitWidth: badgeRow.implicitWidth + Style.space(10)
                        radius: Style.space(4)
                        color: root.alpha(logoInfo.color || root.accent, 0.08)
                        borderSpec: Border.controlSpec("normal", root.alpha(logoInfo.color || root.accent, 0.22), logoInfo.color || root.accent)

                        Row {
                          id: badgeRow
                          anchors.centerIn: parent
                          spacing: Style.space(4)

                          // Logo / Icon
                          Item {
                            width: Style.space(11)
                            height: Style.space(11)
                            anchors.verticalCenter: parent.verticalCenter

                            Image {
                              id: badgeLogoImg
                              anchors.fill: parent
                              source: (modelBadge.logoInfo && modelBadge.logoInfo.svg) ? Qt.resolvedUrl(modelBadge.logoInfo.svg) : ""
                              sourceSize.width: Style.space(22)
                              sourceSize.height: Style.space(22)
                              fillMode: Image.PreserveAspectFit
                              visible: status === Image.Ready
                            }

                            Text {
                              textFormat: Text.PlainText
                              anchors.centerIn: parent
                              visible: badgeLogoImg.status !== Image.Ready
                              text: (modelBadge.logoInfo && modelBadge.logoInfo.fallbackIcon) ? modelBadge.logoInfo.fallbackIcon : "󰚩"
                              font.family: root.fontFamily
                              font.pixelSize: Style.space(9)
                              color: (modelBadge.logoInfo && modelBadge.logoInfo.color) ? modelBadge.logoInfo.color : root.accent
                            }
                          }

                          // Model Name Label
                          Text {
                            textFormat: Text.PlainText
                            text: Model.cleanModelName(assistantModel)
                            font.family: "JetBrainsMono Nerd Font"
                            font.pixelSize: Style.space(9)
                            font.bold: true
                            color: root.foreground
                            anchors.verticalCenter: parent.verticalCenter
                          }
                        }
                      }

                      Item { Layout.fillWidth: true }

                      Button {
                        visible: isUser
                        iconText: "󰆏"
                        tooltipText: "Copy question"
                        implicitHeight: Style.space(20)
                        implicitWidth: Style.space(20)
                        fontSize: Style.space(9)
                        onClicked: root.copyText(modelData.content)
                      }

                      Text {
                        textFormat: Text.PlainText
                        text: Model.formatTimestamp(modelData.timestamp)
                        font.family: root.fontFamily
                        font.pixelSize: Style.space(9)
                        color: root.muted
                      }
                    }

                    // Context / Attachment Badge
                    Repeater {
                      model: attachments
                      delegate: BorderSurface {
                        Layout.fillWidth: true
                        implicitHeight: attRow.implicitHeight + Style.space(8)
                        radius: Style.space(4)
                        color: root.alpha(root.accent, 0.1)
                        borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.25), root.accent)

                        RowLayout {
                          id: attRow
                          anchors.left: parent.left
                          anchors.right: parent.right
                          anchors.top: parent.top
                          anchors.margins: Style.space(4)
                          spacing: Style.space(6)

                          Text {
                            textFormat: Text.PlainText
                            text: {
                              if (modelData.type === "situation") return "󰘦"
                              if (modelData.is_screen_capture) return "󰄀"
                              return modelData.icon || "󰈔"
                            }
                            color: root.accent
                            font.family: root.fontFamily
                            font.pixelSize: Style.font.caption
                          }

                          Text {
                            text: {
                              if (modelData.type === "situation") {
                                var appName = modelData.app_name || "Desktop"
                                var cwdStr = modelData.cwd ? (" • " + modelData.cwd.replace(/^\/home\/[^/]+/, "~")) : ""
                                var gitStr = modelData.git_branch ? (" (" + modelData.git_branch + ")") : ""
                                return "Situation Context: " + appName + cwdStr + gitStr
                              }
                              if (modelData.is_screen_capture) {
                                var app = modelData.app_name || "Active Window"
                                var title = modelData.window_title ? (" — " + modelData.window_title) : ""
                                return "Screenshot Context: " + app + title
                              }
                              var size = modelData.size_str ? (" (" + modelData.size_str + ")") : ""
                              return "Attached: " + (modelData.filename || "file") + size
                            }
                            textFormat: Text.PlainText
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            font.bold: true
                            color: root.accent
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                          }
                        }
                      }
                    }

                    // Rendered Content Blocks (Selectable with Mouse)
                    Repeater {
                      model: blocks
                      delegate: Item {
                        Layout.fillWidth: true
                        implicitHeight: modelData.type === "code" ? codeCard.implicitHeight : (textBlock.implicitHeight + Style.space(2))

                        TextEdit {
                          id: textBlock
                          visible: modelData.type !== "code"
                          width: parent.width
                          text: modelData.text || ""
                          // Agent output is attacker-influenced. Rendering it as
                          // plain text means no markdown/HTML is parsed at all:
                          // no remote images, no link handlers, no spoofed chrome.
                          // Formatting niceties (bold, clickable links) are the
                          // price; code blocks are split out earlier by
                          // Model.parseBlocks and rendered in their own card.
                          textFormat: TextEdit.PlainText
                          wrapMode: TextEdit.Wrap
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.body
                          color: root.foreground
                          readOnly: true
                          selectByMouse: true
                          mouseSelectionMode: TextEdit.SelectCharacters
                          cursorVisible: false
                          // never grab the keyboard while the chat view is hidden
                          activeFocusOnPress: root.opened && root.currentView === "chat"
                          selectionColor: root.alpha(root.accent, 0.4)
                          selectedTextColor: root.foreground
                          Keys.onPressed: function(event) {
                            if (event.matches(StandardKey.Copy) || ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_C)) {
                              if (selectedText.length > 0) {
                                copy()
                                root.copyText(selectedText)
                                event.accepted = true
                                return
                              }
                            }
                            if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Up) {
                              if (typeof moveCursorSelection === "function") moveCursorSelection(0)
                              else select(0, cursorPosition)
                              event.accepted = true
                              return
                            }
                            if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Down) {
                              if (typeof moveCursorSelection === "function") moveCursorSelection(text.length)
                              else select(cursorPosition, text.length)
                              event.accepted = true
                              return
                            }
                            if (event.key === Qt.Key_Escape) {
                              root.close()
                              event.accepted = true
                              return
                            }
                            if (event.text && event.text.length > 0 && !event.modifiers && promptInput
                                && root.opened && root.currentView === "chat") {
                              root.focusPrompt()
                              promptInput.text = promptInput.text + event.text
                              event.accepted = true
                              return
                            }
                          }

                          MouseArea {
                            anchors.fill: parent
                            acceptedButtons: Qt.RightButton
                            cursorShape: Qt.IBeamCursor
                            onClicked: function(mouse) {
                              if (mouse.button === Qt.RightButton) {
                                if (textBlock.selectedText && textBlock.selectedText.length > 0) {
                                  textBlock.copy()
                                  root.copyText(textBlock.selectedText)
                                } else {
                                  root.copyText(textBlock.text)
                                }
                              }
                            }
                          }
                        }

                        BorderSurface {
                          id: codeCard
                          visible: modelData.type === "code"
                          width: parent.width
                          implicitHeight: codeCol.implicitHeight + Style.space(16)
                          radius: Style.space(6)
                          color: root.alpha(root.foreground, 0.08)
                          borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.25), root.accent)

                          ColumnLayout {
                            id: codeCol
                            anchors.left: parent.left
                            anchors.right: parent.right
                            anchors.top: parent.top
                            anchors.margins: Style.space(8)
                            spacing: Style.space(4)

                            RowLayout {
                              Layout.fillWidth: true
                              Text {
                                textFormat: Text.PlainText
                                text: (modelData.language || "CODE").toUpperCase()
                                font.family: "JetBrainsMono Nerd Font"
                                font.pixelSize: Style.space(9)
                                font.bold: true
                                color: root.accent
                              }
                              Item { Layout.fillWidth: true }
                              Button {
                                iconText: "󰆏"
                                text: "Copy"
                                fontSize: Style.space(10)
                                implicitHeight: Style.space(22)
                                onClicked: root.copyText(modelData.code)
                              }
                            }

                            TextEdit {
                              id: codeBlock
                              text: modelData.code || ""
                              textFormat: TextEdit.PlainText
                              font.family: "JetBrainsMono Nerd Font"
                              font.pixelSize: Style.space(11)
                              color: root.foreground
                              wrapMode: TextEdit.Wrap
                              Layout.fillWidth: true
                              readOnly: true
                              selectByMouse: true
                              mouseSelectionMode: TextEdit.SelectCharacters
                              cursorVisible: false
                              // never grab the keyboard while the chat view is hidden
                              activeFocusOnPress: root.opened && root.currentView === "chat"
                              selectionColor: root.alpha(root.accent, 0.4)
                              selectedTextColor: root.foreground

                              Keys.onPressed: function(event) {
                                if (event.matches(StandardKey.Copy) || ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_C)) {
                                  if (selectedText.length > 0) {
                                    copy()
                                    root.copyText(selectedText)
                                    event.accepted = true
                                    return
                                  }
                                }
                                if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Up) {
                                  if (typeof moveCursorSelection === "function") moveCursorSelection(0)
                                  else select(0, cursorPosition)
                                  event.accepted = true
                                  return
                                }
                                if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Down) {
                                  if (typeof moveCursorSelection === "function") moveCursorSelection(text.length)
                                  else select(cursorPosition, text.length)
                                  event.accepted = true
                                  return
                                }
                                if (event.key === Qt.Key_Escape) {
                                  root.close()
                                  event.accepted = true
                                  return
                                }
                                if (event.text && event.text.length > 0 && !event.modifiers && promptInput
                                    && root.opened && root.currentView === "chat") {
                                  root.focusPrompt()
                                  promptInput.text = promptInput.text + event.text
                                  event.accepted = true
                                  return
                                }
                              }

                              MouseArea {
                                anchors.fill: parent
                                acceptedButtons: Qt.RightButton
                                cursorShape: Qt.IBeamCursor
                                onClicked: function(mouse) {
                                  if (mouse.button === Qt.RightButton) {
                                    if (codeBlock.selectedText && codeBlock.selectedText.length > 0) {
                                      codeBlock.copy()
                                      root.copyText(codeBlock.selectedText)
                                    } else {
                                      root.copyText(codeBlock.text)
                                    }
                                  }
                                }
                              }
                            }
                          }
                        }
                      }
                    }

                    // Fallback Text if blocks is empty or failed to render (Selectable with Mouse)
                    TextEdit {
                      id: fallbackTextBlock
                      visible: blocks.length === 0
                      text: (modelData.content && modelData.content.trim().length > 0) ? modelData.content : (isUser ? "(empty message)" : "✓ Done.")
                      textFormat: TextEdit.PlainText
                      wrapMode: TextEdit.Wrap
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      color: (modelData.content && modelData.content.trim().length > 0) ? root.foreground : root.muted
                      font.italic: !modelData.content || modelData.content.trim().length === 0
                      Layout.fillWidth: true
                      readOnly: true
                      selectByMouse: true
                      mouseSelectionMode: TextEdit.SelectCharacters
                      cursorVisible: false
                      // never grab the keyboard while the chat view is hidden
                      activeFocusOnPress: root.opened && root.currentView === "chat"
                      selectionColor: root.alpha(root.accent, 0.4)
                      selectedTextColor: root.foreground

                      Keys.onPressed: function(event) {
                        if (event.matches(StandardKey.Copy) || ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_C)) {
                          if (selectedText.length > 0) {
                            copy()
                            root.copyText(selectedText)
                            event.accepted = true
                            return
                          }
                        }
                        if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Up) {
                          if (typeof moveCursorSelection === "function") moveCursorSelection(0)
                          else select(0, cursorPosition)
                          event.accepted = true
                          return
                        }
                        if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Down) {
                          if (typeof moveCursorSelection === "function") moveCursorSelection(text.length)
                          else select(cursorPosition, text.length)
                          event.accepted = true
                          return
                        }
                        if (event.key === Qt.Key_Escape) {
                          root.close()
                          event.accepted = true
                          return
                        }
                        if (event.text && event.text.length > 0 && !event.modifiers && promptInput
                            && root.opened && root.currentView === "chat") {
                          root.focusPrompt()
                          promptInput.text = promptInput.text + event.text
                          event.accepted = true
                          return
                        }
                      }

                      MouseArea {
                        anchors.fill: parent
                        acceptedButtons: Qt.RightButton
                        cursorShape: Qt.IBeamCursor
                        onClicked: function(mouse) {
                          if (mouse.button === Qt.RightButton) {
                            if (fallbackTextBlock.selectedText && fallbackTextBlock.selectedText.length > 0) {
                              fallbackTextBlock.copy()
                              root.copyText(fallbackTextBlock.selectedText)
                            } else {
                              root.copyText(fallbackTextBlock.text)
                            }
                          }
                        }
                      }
                    }

                    // Action Receipts
                    Repeater {
                      model: actions
                      delegate: BorderSurface {
                        Layout.fillWidth: true
                        implicitHeight: actRow.implicitHeight + Style.space(8)
                        radius: Style.space(4)
                        color: root.alpha(root.accent, 0.08)
                        borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.2), root.accent)

                        RowLayout {
                          id: actRow
                          anchors.left: parent.left
                          anchors.right: parent.right
                          anchors.top: parent.top
                          anchors.margins: Style.space(4)
                          spacing: Style.space(6)

                          Text {
                            textFormat: Text.PlainText
                            text: "󰄬"
                            color: root.accent
                            font.family: root.fontFamily
                            font.pixelSize: Style.font.caption
                          }

                          Text {
                            text: modelData.text || "Action executed"
                            textFormat: Text.PlainText
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            color: root.dim
                            Layout.fillWidth: true
                            elide: Text.ElideRight
                          }
                        }
                      }
                    }

                    // Sandbox Permission Request Card
                    BorderSurface {
                      id: permCard
                      // Only a REAL flag mints an approval card. The heuristic
                      // fallback rendered one from model prose, so an injected
                      // answer could conjure a security-looking control.
                      visible: !isUser && modelData.sandbox_request === true
                      width: parent.width
                      Layout.fillWidth: true
                      implicitHeight: permCol.implicitHeight + Style.space(16)
                      radius: Style.space(6)
                      color: root.alpha(root.warning, 0.14)
                      borderSpec: Border.controlSpec("normal", root.alpha(root.warning, 0.55), root.warning)

                      ColumnLayout {
                        id: permCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: Style.space(8)
                        spacing: Style.space(6)

                        RowLayout {
                          Layout.fillWidth: true
                          spacing: Style.space(8)
                          Text {
                            textFormat: Text.PlainText
                            text: "🔒"
                            font.pixelSize: Style.space(14)
                          }
                          Text {
                            textFormat: Text.PlainText
                            text: (modelData.sandbox_mode === true) ? "Sandbox Write Permission Requested"
                                 : (modelData.sandbox_mode === false) ? "Write Permission Requested"
                                 : "Permission Requested (older card)"
                            font.family: root.fontFamily
                            font.pixelSize: Style.font.body
                            font.bold: true
                            color: root.warning
                            Layout.fillWidth: true
                          }
                        }

                        // The exact text the approved run receives, printed verbatim:
                        // the scope is normalised by the backend, so a numbered or
                        // oddly formatted proposal cannot differ from what executes.
                        Text {
                          visible: !!modelData.sandbox_scope
                          text: modelData.sandbox_scope || ""
                          textFormat: Text.PlainText
                          font.family: root.fontFamily
                          font.pixelSize: Style.space(10)
                          color: root.foreground
                          wrapMode: Text.Wrap
                          Layout.fillWidth: true
                          Layout.topMargin: Style.space(2)
                          leftPadding: Style.space(6)
                          rightPadding: Style.space(6)
                          topPadding: Style.space(4)
                          bottomPadding: Style.space(4)
                        }

                        Text {
                          text: ((modelData.sandbox_mode === true)
                            ? "Writes are technically blocked while Sandbox Mode is active. "
                            : (modelData.sandbox_mode === false)
                              ? "Sandbox Mode is off, so the engine's own gate is what refused this write. "
                              : "This card does not record which sandbox mode was in force. ")
                            + "Approving starts ONE unrestricted run: the engine's command approval gate is "
                            + "off for it, so it is scoped by this prompt alone (the proposed actions, with the "
                            + "rest of the conversation left out). Verify every listed path and command yourself."
                          textFormat: Text.PlainText
                          font.family: root.fontFamily
                          font.pixelSize: Style.space(10)
                          color: root.foreground
                          wrapMode: Text.Wrap
                          Layout.fillWidth: true
                        }

                        RowLayout {
                          Layout.fillWidth: true
                          spacing: Style.space(8)
                          Layout.topMargin: Style.space(2)

                          Text {
                            textFormat: Text.PlainText
                            text: !modelData.sandbox_scope
                                  ? "This card was made by an older Botty and does not record the text it would run. Re-run the task sandboxed for a fresh card."
                                  : (typeof modelData.sandbox_minted_at !== "number"
                                     || modelData.sandbox_minted_at <= 0)
                                    ? "This card does not record when it was made, so Botty cannot show it is fresh. Re-run the task sandboxed for a fresh card."
                                    : (modelData.sandbox_minted_at > root.nowTick / 1000 + 60)
                                      ? "This card records a time in the future, so Botty cannot verify it. Re-run the task sandboxed for a fresh card."
                                      : "This card is older than 30 minutes, so Botty will not run it. Re-run the task sandboxed for a fresh card."
                            visible: !!modelData.sandbox_token && !modelData.sandbox_approved_at
                                     && !modelData.sandbox_denied_at && !root.cardIsApprovable(modelData)
                            wrapMode: Text.Wrap
                            Layout.fillWidth: true
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            color: root.warning
                          }

                          Button {
                            iconText: "󰄬"
                            text: (modelData.sandbox_mode === true) ? "Approve & Bypass Sandbox" : "Approve & Run Once"
                            selected: true
                            implicitHeight: Style.space(32)
                            fontSize: Style.space(10)
                            // A consumed card must not offer Approve again: the
                            // backend refuses it, so the button would lie.
                            // A card older than the backend's 30-minute limit is
                            // refused on click: do not offer the button.
                            visible: root.cardIsApprovable(modelData)
                            enabled: !root.isProcessing
                            onClicked: {
                              root.approveSandboxBypass(
                                    modelData.sandbox_request === true ? modelData.id : "")
                            }
                          }

                          Text {
                            visible: !!modelData.sandbox_denied_at
                            textFormat: Text.PlainText
                            text: "Proposal denied — it cannot be approved any more. Re-run the task sandboxed for a fresh card."
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            color: root.dim
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                          }

                          Text {
                            visible: !modelData.sandbox_token
                            textFormat: Text.PlainText
                            text: "This card was made by an older Botty and carries no approval token: re-run the task sandboxed to get one you can approve."
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            color: root.dim
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                          }

                          Text {
                            visible: !!modelData.sandbox_approved_at
                            textFormat: Text.PlainText
                            text: "Approval already used — re-run the task for a fresh card."
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            color: root.dim
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                          }

                          Button {
                            iconText: "󰅖"
                            text: (modelData.sandbox_mode === true) ? "Deny (Keep Sandboxed)" : "Deny"
                            implicitHeight: Style.space(32)
                            fontSize: Style.space(10)
                            visible: !modelData.sandbox_approved_at && !modelData.sandbox_denied_at
                        enabled: !root.isProcessing
                            onClicked: {
                              // The refusal must RETIRE the card: a deny that only
                              // sends a chat message left the proposal executable
                              // on a later click.
                              root.keepDraftOnSend = true
                              root.sendQuery((modelData.sandbox_mode === true)
                                               ? "Do not execute these changes. Keep the environment sandboxed."
                                               : "Do not execute these changes.",
                                             "", false, false, false, "", modelData.id)
                            }
                          }
                        }
                      }
                    }

                    // Assistant Action Buttons
                    RowLayout {
                      visible: !isUser
                      Layout.fillWidth: true
                      spacing: Style.space(4)
                      Layout.topMargin: Style.space(2)

                      Item { Layout.fillWidth: true }

                      Button {
                        iconText: "󰈙"
                        text: "Log"
                        tooltipText: "Inspect raw response, thinking blocks & traces for this turn"
                        fontSize: Style.space(10)
                        implicitHeight: Style.space(22)
                        onClicked: root.showSpecificLog(modelData)
                      }

                      Button {
                        iconText: "󰆏"
                        text: "Copy"
                        fontSize: Style.space(10)
                        implicitHeight: Style.space(22)
                        onClicked: root.copyText(modelData.content)
                      }

                      Button {
                        iconText: "󰋚"
                        text: "Save Fact"
                        tooltipText: "Stage this answer excerpt as a memory proposal for review"
                        fontSize: Style.space(10)
                        implicitHeight: Style.space(22)
                        onClicked: root.addMemoryNow(modelData.content, false, true)
                      }
                    }
                  }
                }
                }
              }
            }
            }

            // Floating scroll to bottom button
            BorderSurface {
              id: scrollToBottomBtn
              visible: chatRepeater.count > 0 && !chatFlick.atYEnd
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              anchors.margins: Style.space(12)
              width: Style.space(32)
              height: Style.space(32)
              radius: width / 2
              color: scrollBottomMouse.containsMouse ? root.accent : root.alpha(root.foreground, 0.22)
              borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.4), root.accent)
              z: 10

              Text {
                textFormat: Text.PlainText
                anchors.centerIn: parent
                text: "󰁅"
                font.family: root.fontFamily
                font.pixelSize: Style.space(14)
                font.bold: true
                color: scrollBottomMouse.containsMouse ? Commons.Color.background : root.foreground
              }

              MouseArea {
                id: scrollBottomMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                  root.scrollChatToEnd()
                  root.focusPrompt()
                }
              }
            }
          }

          // Active Thinking Indicator Card
          BorderSurface {
            id: thinkingCard
            visible: root.rawStatus.state === "working"
            Layout.fillWidth: true
            implicitHeight: thinkRow.implicitHeight + Style.space(16)
            radius: Style.space(8)
            color: root.alpha(root.accent, 0.1)
            borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.3), root.accent)

            RowLayout {
              id: thinkRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(8)
              spacing: Style.space(10)

              Text {
                textFormat: Text.PlainText
                text: "󰑐"
                font.family: root.fontFamily
                font.pixelSize: Style.space(16)
                color: root.accent
                opacity: root.pulseOpacity
              }

              Text {
                textFormat: Text.PlainText
                text: "Botty is processing your request…"
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                color: root.foreground
                Layout.fillWidth: true
              }
            }
          }

          // Pinned Pending Sandbox Permission Banner
          BorderSurface {
            id: pendingPermissionBanner
            // Driven by the card scan, like the bar badge and the dot: keying it on
            // "the last message" hid the banner as soon as any row landed after the
            // card, while the bar still said APPROVE.
            visible: !root.isProcessing && root.pendingPermissionCard !== null
            Layout.fillWidth: true
            implicitHeight: permBannerCol.implicitHeight + Style.space(16)
            radius: Style.space(8)
            color: root.alpha(root.warning, 0.16)
            borderSpec: Border.controlSpec("normal", root.alpha(root.warning, 0.6), root.warning)

            ColumnLayout {
              id: permBannerCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(8)
              spacing: Style.space(6)

              RowLayout {
                Layout.fillWidth: true
                spacing: Style.space(8)

                Text {
                  textFormat: Text.PlainText
                  text: "🔒"
                  font.pixelSize: Style.space(16)
                }

                ColumnLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(2)

                  Text {
                    textFormat: Text.PlainText
                    text: {
                      var card = root.pendingPermissionCard
                      var mode = card && card.sandbox_mode === true
                      return mode ? "Permission Required for Sandbox Bypass"
                                  : "Permission Required for a Write"
                    }
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: true
                    color: root.warning
                    wrapMode: Text.Wrap
                    Layout.fillWidth: true
                  }

                  Text {
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    Layout.fillWidth: true
                    text: {
                      var card = root.pendingPermissionCard
                      var mode = card && card.sandbox_mode === true
                      // Same wording as the card: an approval is ONE unrestricted
                      // run scoped by the proposal, not a contained one.
                      return mode
                        ? "Botty halted file/system writes. Choose an action below. Verify every proposed path and command before approving."
                        : "The agent asked for a write it could not perform. Approving starts ONE unrestricted run (the engine's command gate is off for it), scoped by this proposal alone; verify every path and command first."
                    }
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    color: root.foreground
                  }

                  // A banner without the proposal is a blind approval surface: print
                  // the last line of the exact text that will run.
                  Text {
                    textFormat: Text.PlainText
                    // The WHOLE scope: one elided line let the payload hide behind a
                    // harmless last bullet, next to a button that runs all of it.
                    text: {
                      var card = root.pendingPermissionCard
                      if (!card || !card.sandbox_scope) return ""
                      var all = String(card.sandbox_scope).split("\n")
                      if (all.length <= 8) return all.join("\n")
                      // Never look complete while it is not: the button runs ALL of it.
                      return all.slice(0, 8).join("\n")
                             + "\n… +" + (all.length - 8) + " more line(s) — full text on the card"
                    }
                    visible: text !== ""
                    wrapMode: Text.Wrap
                    Layout.fillWidth: true
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    color: root.foreground
                    opacity: 0.85
                  }
                }
              }

              RowLayout {
                Layout.fillWidth: true
                spacing: Style.space(8)
                Layout.topMargin: Style.space(2)

                Button {
                  iconText: "󰄬"
                  text: (root.pendingPermissionCard && root.pendingPermissionCard.sandbox_mode === true)
                        ? "Approve & Run (Bypass)" : "Approve & Run Once"
                  selected: true
                  implicitHeight: Style.space(32)
                  fontSize: Style.space(10)
                  visible: root.pendingPermissionId !== ""
                  onClicked: {
                    root.approveSandboxBypass(root.pendingPermissionId)
                  }
                }

                Text {
                  visible: root.pendingPermissionId === ""
                  text: "No approval id on this card — re-run the task to get a fresh proposal."
                  textFormat: Text.PlainText
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(10)
                  color: root.dim
                  Layout.fillWidth: true
                  wrapMode: Text.Wrap
                }

                Button {
                  iconText: "󰅖"
                  text: (root.pendingPermissionCard && root.pendingPermissionCard.sandbox_mode === true)
                        ? "Deny (Keep Sandboxed)" : "Deny"
                  // Without an id there is nothing to retire: the click would send a
                  // plain sentence and leave the card alive.
                  visible: root.pendingPermissionId !== ""
                  implicitHeight: Style.space(32)
                  fontSize: Style.space(10)
                  onClicked: {
                    var carded = root.pendingPermissionCard
                    root.keepDraftOnSend = true
                    root.sendQuery((carded && carded.sandbox_mode === true)
                                     ? "Do not execute these changes. Keep the environment sandboxed."
                                     : "Do not execute these changes.", "", false, false, false,
                                   "", root.lastPendingPermissionId())
                  }
                }
              }
            }
          }

          // Active Context Strip (Situation, Files, Documents, Media, Screen)
          BorderSurface {
            id: contextStrip
            visible: root.attachedFilePath.length > 0 || root.screenContextEnabled || root.situationContextEnabled
            Layout.fillWidth: true
            implicitHeight: ctxRow.implicitHeight + Style.space(12)
            radius: Style.space(6)
            color: root.alpha(root.accent, 0.08)
            borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.3), root.accent)

            RowLayout {
              id: ctxRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(6)
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: {
                  if (root.situationContextEnabled) return "󰘦"
                  if (root.screenContextEnabled) return "󰄀"
                  return root.attachedFileIcon || "󰈔"
                }
                color: root.accent
                font.family: root.fontFamily
                font.pixelSize: Style.space(16)
              }

              ColumnLayout {
                Layout.fillWidth: true
                spacing: Style.space(2)

                Text {
                  text: {
                    if (root.situationContextEnabled) {
                      var sum = Model.formatSituationSummary(root.situationData)
                      return sum.title
                    }
                    if (root.screenContextEnabled) {
                      if (root.lastCaptureInfo && root.lastCaptureInfo.active_window) {
                        var w = root.lastCaptureInfo.active_window
                        var cls = w.class || "Active Window"
                        var tit = w.title ? (" — " + w.title) : ""
                        return cls + tit
                      }
                      return "Active Screen Context"
                    }
                    return root.attachedFileName || "Attached File"
                  }
                  textFormat: Text.PlainText
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.foreground
                  elide: Text.ElideRight
                  Layout.fillWidth: true
                }

                Text {
                  text: {
                    if (root.situationContextEnabled) {
                      var sum2 = Model.formatSituationSummary(root.situationData)
                      // The chip shows exactly what Send will hand the model: the
                      // staged capture when one is bound, a nudge to re-include
                      // when it is not (HANCORE #16527 — Send never re-reads).
                      if (root.selectionCapture && String(root.selectionCapture.text || "").length > 0) {
                        var t = String(root.selectionCapture.text).replace(/\s+/g, " ").trim()
                        if (t.length > 32) t = t.substring(0, 32) + "…"
                        return (sum2.subtitle.replace(" • Text selection captured", "")
                                + " • Selected: \"" + t + "\"")
                      }
                      return sum2.subtitle.replace(" • Text selection captured",
                                                   " • No text staged — include again")
                    }
                    if (root.screenContextEnabled && root.lastCaptureInfo && root.lastCaptureInfo.active_window) {
                      return "Visual Screenshot: " + (root.lastCaptureInfo.active_window.class || "App") + " (Multimodal image)"
                    }
                    var s = root.attachedFileSize ? ("Size: " + root.attachedFileSize + " • ") : ""
                    var p = root.attachedFilePath || ""
                    if (p.length > 42) p = "…" + p.substring(p.length - 40)
                    return s + p
                  }
                  textFormat: Text.PlainText
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(9)
                  color: root.muted
                  elide: Text.ElideMiddle
                  Layout.fillWidth: true
                }
              }

              Button {
                iconText: "󰅖"
                tooltipText: "Remove context / attachment"
                implicitWidth: Style.space(32)
                implicitHeight: Style.space(32)
                fontSize: Style.space(11)
                onClicked: {
                  root.attachedFilePath = ""
                  root.attachedFileName = ""
                  root.attachedFileSize = ""
                  root.attachedFileIsImage = false
                  root.screenContextEnabled = false
                  root.situationContextEnabled = false
                  root.lastCaptureInfo = null
                  root.situationData = null
                  root.cancelPendingCaptureRequest()
                  root.selectionCapture = null
                }
              }
            }
          }

          // Prompt & Context Controls
          ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.space(6)

            // Reorganized Input Row: [+] [󰘦 Situation] [󰄀 Screen] [Text Field] [Mic 󰍬] [Send 󰒭]
            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(6)

              // 1. Consolidated [+] Attachment Button (File, Image, Document, Code)
              Button {
                id: attachBtn
                enabled: !root.isProcessing
                iconText: "󰐕"
                tooltipText: "Attach file, document, code, or image (Right-click: paste clipboard image)"
                implicitHeight: Style.space(32)
                implicitWidth: Style.space(32)
                Layout.alignment: Qt.AlignBottom
                fontSize: Style.space(14)
                onClicked: if (!pickFileProc.running) pickFileProc.running = true
                onRightClicked: root.attachClipboardImage()
              }

              // 2. Desktop Situation Context Toggle Button
              Button {
                id: situationBtn
                enabled: !root.isProcessing
                iconText: "󰘦"
                tooltipText: root.situationContextEnabled ? "Situation Context Active (Click to remove)" : "Desktop Situation Context (Active window, directory, git repo, open tools) [Super + Shift + A]"
                selected: root.situationContextEnabled
                implicitHeight: Style.space(32)
                implicitWidth: Style.space(32)
                Layout.alignment: Qt.AlignBottom
                fontSize: Style.space(14)
                onClicked: {
                  if (!root.situationContextEnabled) {
                    root.fetchSituationContext()
                  } else {
                    root.situationContextEnabled = false
                    root.situationData = null
                    root.cancelPendingCaptureRequest()
                    root.selectionCapture = null
                  }
                }
              }

              // 3. Visual Screenshot Button (multimodal analysis)
              Button {
                id: screenBtn
                enabled: !root.isProcessing
                iconText: "󰄀"
                tooltipText: root.screenContextEnabled ? "Visual Screenshot Active (Click to remove)" : "Capture Visual Screenshot for Image Analysis (Right-click: paste clipboard image)"
                selected: root.screenContextEnabled
                implicitHeight: Style.space(32)
                implicitWidth: Style.space(32)
                Layout.alignment: Qt.AlignBottom
                fontSize: Style.space(14)
                onClicked: {
                  if (!root.screenContextEnabled) {
                    root.captureScreenNow()
                  } else {
                    root.screenContextEnabled = false
                    root.attachedFilePath = ""
                    root.lastCaptureInfo = null
                  }
                }
                onRightClicked: root.attachClipboardImage()
              }

              // 4. Sandbox Write Isolation Toggle Button
              Button {
                id: sandboxBtn
                enabled: !root.isProcessing
                iconText: root.sandboxMode ? "󰒃" : "󰒄"
                tooltipText: root.sandboxMode
                  ? (root.hermesEnforcement === "enforced"
                      ? "Sandbox: ACTIVE — writes technically denied until you approve (Hermes approval gate)"
                      : "Sandbox: ACTIVE but NOT enforced — your Hermes profile config weakens it (" + root.hermesEnforcement + ")")
                  : "Sandbox: OFF — no card is shown automatically and no bypass is pre-granted; the Hermes engine still applies its own gate, so a dangerous write can be denied, and a denial can still be proposed and approved once (click to enable Sandbox Mode)"
                selected: root.sandboxMode
                implicitHeight: Style.space(32)
                implicitWidth: Style.space(32)
                Layout.alignment: Qt.AlignBottom
                fontSize: Style.space(14)
                onClicked: root.toggleSandboxMode()
              }

              // 4. Multiline Expanding Text Input
              BorderSurface {
                id: promptInputContainer
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignBottom
                radius: Style.cornerRadius
                color: Style.controlFill(promptInput.activeFocus, promptInput.hovered, root.foreground, root.accent)
                borderSpec: Border.controlSpec(promptInput.activeFocus ? "focus" : (promptInput.hovered ? "hover-cursor" : "normal"), root.foreground, root.accent)
                implicitHeight: Math.min(Math.max(promptInputFlickable.contentHeight, Style.space(32)), Style.space(160))

                Flickable {
                  id: promptInputFlickable
                  anchors.fill: parent
                  anchors.topMargin: 1
                  anchors.bottomMargin: 1
                  anchors.leftMargin: Style.space(4)
                  anchors.rightMargin: Style.space(4)
                  clip: true
                  contentWidth: width
                  contentHeight: promptInput.implicitHeight
                  boundsBehavior: Flickable.StopAtBounds

                  ScrollBar.vertical: ScrollBar {
                    policy: promptInput.lineCount > 4 ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
                    active: true
                  }

                  TextArea.flickable: TextArea {
                    id: promptInput
                    focus: false
                    width: promptInputFlickable.width
                    wrapMode: TextEdit.Wrap
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    color: root.foreground
                    selectionColor: Style.selectionFillFor(root.foreground, root.accent)
                    selectedTextColor: root.foreground
                    placeholderTextColor: Qt.darker(root.foreground, 1.6)
                    placeholderText: root.isRecordingVoice ? "🎙️ Listening… speak now (click mic to transcribe)" : (root.isProcessing ? "Botty is thinking… (you can type your next prompt)" : "Ask Botty or command a desktop action… (Enter to send, Shift+Enter for newline)")
                    selectByMouse: true
                    mouseSelectionMode: TextEdit.SelectCharacters
                    leftPadding: Style.spacing.controlPaddingX
                    rightPadding: Style.spacing.controlPaddingX
                    topPadding: Style.spacing.inputPaddingY
                    bottomPadding: Style.spacing.inputPaddingY
                    background: null

                    Keys.onReturnPressed: function(event) {
                      if (event.modifiers & Qt.ShiftModifier) {
                        event.accepted = false
                      } else {
                        if (!root.isProcessing && (text.trim().length > 0 || root.attachedFilePath.length > 0 || root.screenContextEnabled || root.situationContextEnabled)) {
                          root.sendQuery(text, root.attachedFilePath, root.screenContextEnabled, root.situationContextEnabled)
                        }
                        event.accepted = true
                      }
                    }

                    Keys.onEnterPressed: function(event) {
                      if (event.modifiers & Qt.ShiftModifier) {
                        event.accepted = false
                      } else {
                        if (!root.isProcessing && (text.trim().length > 0 || root.attachedFilePath.length > 0 || root.screenContextEnabled || root.situationContextEnabled)) {
                          root.sendQuery(text, root.attachedFilePath, root.screenContextEnabled, root.situationContextEnabled)
                        }
                        event.accepted = true
                      }
                    }

                    Keys.onPressed: function(event) {
                      // SUPER + SHIFT + UP: select all previous text (cursor to start)
                      if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Up) {
                        if (typeof moveCursorSelection === "function") {
                          moveCursorSelection(0)
                        } else {
                          select(0, cursorPosition)
                        }
                        event.accepted = true
                        return
                      }

                      // SUPER + SHIFT + DOWN: select till end of text (cursor to end)
                      if ((event.modifiers & Qt.MetaModifier) && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Down) {
                        if (typeof moveCursorSelection === "function") {
                          moveCursorSelection(text.length)
                        } else {
                          select(cursorPosition, text.length)
                        }
                        event.accepted = true
                        return
                      }

                      // SUPER + UP (without shift): jump cursor to start
                      if ((event.modifiers & Qt.MetaModifier) && !(event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Up) {
                        cursorPosition = 0
                        deselect()
                        event.accepted = true
                        return
                      }

                      // SUPER + DOWN (without shift): jump cursor to end
                      if ((event.modifiers & Qt.MetaModifier) && !(event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_Down) {
                        cursorPosition = text.length
                        deselect()
                        event.accepted = true
                        return
                      }

                      // PageUp / PageDown scrolls chat
                      if (event.key === Qt.Key_PageUp) {
                        root.scrollChat(-4)
                        event.accepted = true
                        return
                      }
                      if (event.key === Qt.Key_PageDown) {
                        root.scrollChat(4)
                        event.accepted = true
                        return
                      }

                      // Ctrl+Up / Ctrl+Down scrolls chat from input
                      if ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_Up) {
                        root.scrollChat(-1)
                        event.accepted = true
                        return
                      }
                      if ((event.modifiers & Qt.ControlModifier) && event.key === Qt.Key_Down) {
                        root.scrollChat(1)
                        event.accepted = true
                        return
                      }

                      // Plain Up/Down when input is empty scrolls chat
                      if (!event.modifiers && promptInput.text.length === 0) {
                        if (event.key === Qt.Key_Up) {
                          root.scrollChat(-1)
                          event.accepted = true
                          return
                        }
                        if (event.key === Qt.Key_Down) {
                          root.scrollChat(1)
                          event.accepted = true
                          return
                        }
                      }
                    }
                  }
                }
              }

              // 5. Voice Dictation Button
              Button {
                id: micBtn
                enabled: !root.isProcessing
                iconText: root.isRecordingVoice ? "󰍬" : "󰍭"
                tooltipText: root.isRecordingVoice ? "Stop recording & transcribe" : "Voice Dictation (Click to speak)"
                selected: root.isRecordingVoice
                opacity: root.isRecordingVoice ? root.voicePulseOpacity : 1.0
                implicitHeight: Style.space(32)
                implicitWidth: Style.space(32)
                Layout.alignment: Qt.AlignBottom
                onClicked: root.toggleVoiceDictation()
              }

              // 6. Send Button
              Button {
                iconText: "󰒭"
                text: "Send"
                enabled: !root.isProcessing
                selected: true
                implicitHeight: Style.space(32)
                Layout.alignment: Qt.AlignBottom
                onClicked: {
                  if (!root.isProcessing && (promptInput.text.trim().length > 0 || root.attachedFilePath.length > 0 || root.screenContextEnabled || root.situationContextEnabled)) {
                    root.sendQuery(promptInput.text, root.attachedFilePath, root.screenContextEnabled, root.situationContextEnabled)
                  }
                }
              }
            }
          }
        }
      }

      // ========================================================= VIEW: MEMORIES & SKILLS
      Item {
        id: memoriesViewItem
        visible: root.currentView === "memories"
        Layout.fillWidth: true
        Layout.fillHeight: true

        ColumnLayout {
          anchors.fill: parent
          spacing: Style.space(10)

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: "Continuous Learning & Skills"
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
              color: root.foreground
            }

            Item { Layout.fillWidth: true }

            Button {
              iconText: "󰑐"
              text: "Compact Memory"
              implicitHeight: Style.space(32)
              onClicked: root.compactMemoryNow()
            }
          }

          // ⚠ Untrusted model-derived learning proposals — explicit review required.
          // Compaction stages distilled memories/skills here; nothing is written to
          // the live memory/skill stores until the user approves each entry.
          // Approved proposals are stored in APPROVED_STAGING_DIR (outside Hermes search roots).
          // User can copy approved content to live sites if desired.
          Item {
            visible: root.pendingProposals > 0 || root.approvedProposals > 0
            Layout.fillWidth: true
            Layout.preferredHeight: proposalsHeader.implicitHeight + Style.space(8)
            BorderSurface {
              id: proposalsHeader
              anchors.fill: parent
              radius: Style.space(6)
              color: root.pendingProposals > 0 ? root.alpha(root.warning, 0.12) : root.alpha(root.accent, 0.12)
              borderSpec: root.pendingProposals > 0
                ? Border.controlSpec("normal", root.alpha(root.warning, 0.4), root.warning)
                : Border.controlSpec("normal", root.alpha(root.accent, 0.4), root.accent)
              RowLayout {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Style.space(6)
                spacing: Style.space(8)
                Text { text: root.pendingProposals > 0 ? "⚠" : "✅"; textFormat: Text.PlainText; font.pixelSize: Style.space(13); color: root.pendingProposals > 0 ? root.warning : root.accent }
                Text {
                  textFormat: Text.PlainText
                  text: {
                    var parts = []
                    if (root.pendingProposals > 0) parts.push("Pending: " + root.pendingProposals)
                    if (root.approvedProposals > 0) parts.push("Approved: " + root.approvedProposals)
                    return "Learning Proposals (" + parts.join(", ") + ")"
                  }
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.pendingProposals > 0 ? root.warning : root.accent
                  Layout.fillWidth: true
                }
                Text {
                  textFormat: Text.PlainText
                  text: root.pendingProposals > 0 ? "AI-generated — verify before approving" : "Approved — inert, copy to install"
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(9)
                  color: root.dim
                }
              }
            }
          }

         ScrollView {
            visible: root.pendingProposals > 0 || root.approvedProposals > 0
            Layout.fillWidth: true
            implicitHeight: Math.min((root.pendingProposals + root.approvedProposals) * Style.space(64) + Style.space(8), Style.space(220))
            clip: true
            ListView {
              id: proposalsList
              model: root.proposalsData
              spacing: Style.space(4)
              delegate: Item {
                visible: modelData.status === "pending" || modelData.status === "approved"
                width: proposalsList.width
                implicitHeight: propCard.implicitHeight + Style.space(2)
                BorderSurface {
                  id: propCard
                  anchors.left: parent.left
                  anchors.right: parent.right
                  implicitHeight: propCol.implicitHeight + Style.space(10)
                  radius: Style.space(6)
                  color: root.alpha(root.foreground, 0.05)
                  borderSpec: modelData.status === "approved"
                    ? Border.controlSpec("normal", root.alpha(root.accent, 0.35), root.accent)
                    : Border.controlSpec("normal", root.alpha(root.warning, 0.35), root.warning)
                  ColumnLayout {
                    id: propCol
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: Style.space(6)
                    spacing: Style.space(4)
                    Text {
                      text: {
                        if (modelData.status === "approved") {
                          if (modelData.kind === "skill") return "✅ Approved Skill: " + (modelData.name || "")
                          return (modelData.is_user_fact ? "✅ Approved Memory (user): " : "✅ Approved Memory: ")
                        }
                        if (modelData.kind === "skill") return "󰘦 Proposed Skill: " + (modelData.name || "")
                        return (modelData.is_user_fact ? "󰋚 Proposed Memory (user): " : "🐼 Proposed Memory: ")
                      }
                      textFormat: Text.PlainText
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                      font.bold: true
                      color: modelData.status === "approved" ? root.accent : root.warning
                      Layout.fillWidth: true
                      elide: Text.ElideRight
                    }
                    Text {
                      // Proposals are UNTRUSTED model output: plain text only, never
                      // MarkdownText/RichText (display-time injection vector).
                      text: modelData.kind === "skill"
                            ? (modelData.description || "")
                            : (modelData.text || "")
                      textFormat: Text.PlainText
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                      color: root.foreground
                      wrapMode: Text.Wrap
                      Layout.fillWidth: true
                      maximumLineCount: 2
                      elide: Text.ElideRight
                    }
                    RowLayout {
                      Layout.fillWidth: true
                      spacing: Style.space(6)
                      Item { Layout.fillWidth: true }
                      Button {
                        visible: modelData.status === "pending"
                        iconText: "󰅖"
                        text: "Reject"
                        implicitHeight: Style.space(24)
                        fontSize: Style.space(9)
                        onClicked: root.reviewProposal(modelData.id, false)
                      }
                      Button {
                        visible: modelData.status === "pending"
                        iconText: "󰄬"
                        text: "Approve"
                        selected: true
                        implicitHeight: Style.space(24)
                        fontSize: Style.space(9)
                        onClicked: root.reviewProposal(modelData.id, true)
                      }
                      Text {
                        textFormat: Text.PlainText
                        visible: modelData.status === "approved"
                        text: "Saved to staging (outside Hermes)"
                        font.family: root.fontFamily
                        font.pixelSize: Style.space(8)
                        color: root.foreground
                      }
                      Button {
                        visible: modelData.status === "approved"
                        iconText: "󰆏"
                        text: "Copy"
                        implicitHeight: Style.space(24)
                        fontSize: Style.space(9)
                        onClicked: {
                          var content = modelData.kind === "skill"
                                ? (modelData.description + "\n\n" + (modelData.instructions || ""))
                                : (modelData.text || "");
                          root.copyText(content);
                        }
                      }
                    }
                  }
                }
              }
            }
          }

          // Local Security & Encryption Status Card
          BorderSurface {
            Layout.fillWidth: true
            implicitHeight: secRow.implicitHeight + Style.space(12)
            radius: Style.space(6)
            color: root.alpha(root.accent, 0.08)
            borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.25), root.accent)

            RowLayout {
              id: secRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(7)
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: "🔒"
                font.pixelSize: Style.space(14)
              }

              ColumnLayout {
                Layout.fillWidth: true
                spacing: Style.space(1)

                Text {
                  textFormat: Text.PlainText
                  text: "Memory Vault (Obfuscation-Grade Backup)"
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.accent
                }

                Text {
                  textFormat: Text.PlainText
                  text: "AES-256 backup copy • Real protection: POSIX 0600/0700 owner-only permissions • Sources remain plaintext on disk"
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(10)
                  color: root.dim
                  wrapMode: Text.Wrap
                  Layout.fillWidth: true
                }
              }
            }
          }

          // New Memory Input — instantiated only while the Memories view is
          // current, so a hidden view holds no native text input that the shell
          // could hand a Wayland clipboard offer to.
          Loader {
            id: newMemLoader
            Layout.fillWidth: true
            active: root.opened && root.currentView === "memories"
            sourceComponent: Component {
              RowLayout {
                anchors.fill: parent
                spacing: Style.space(6)
                readonly property bool inputActiveFocus: newMemInput.activeFocus

                TextField {
                  id: newMemInput
                  implicitHeight: Style.space(32)
                  Layout.fillWidth: true
                  placeholderText: "Teach Botty a fact to remember permanently…"
                  text: root.pendingMemoryText
                  onTextChanged: root.pendingMemoryText = text
                  Keys.onPressed: function(event) {
                    if (event.key === Qt.Key_Escape) {
                      root.releasePromptFocus()
                      event.accepted = true
                    }
                  }
                  onAccepted: {
                    if (text.trim()) {
                      root.addMemoryNow(text, false)
                      text = ""
                    }
                  }
                }

                Button {
                  iconText: "󰄬"
                  text: "Remember"
                  implicitHeight: Style.space(32)
                  selected: true
                  onClicked: {
                    if (newMemInput.text.trim()) {
                      root.addMemoryNow(newMemInput.text, false)
                      newMemInput.text = ""
                    }
                  }
                }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            text: "Stored Long-Term Memories (" + root.memoriesData.length + ")"
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            color: root.accent
          }

          ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            ListView {
              id: memoriesList
              model: root.memoriesData
              spacing: Style.space(6)

              delegate: Item {
                width: memoriesList.width
                implicitHeight: memCard.implicitHeight + Style.space(4)

                BorderSurface {
                  id: memCard
                  anchors.left: parent.left
                  anchors.right: parent.right
                  implicitHeight: memRow.implicitHeight + Style.space(16)
                  radius: Style.space(6)
                  color: root.alpha(root.foreground, 0.04)
                  borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.1), root.accent)

                  RowLayout {
                    id: memRow
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: Style.space(8)
                    spacing: Style.space(8)

                    Text {
                      textFormat: Text.PlainText
                      text: modelData.type === "user" ? "󰋚 User" : "🐼 Botty"
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                      font.bold: true
                      color: root.accent
                    }

                    Text {
                      text: modelData.text || ""
                      textFormat: Text.PlainText
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      color: root.foreground
                      wrapMode: Text.Wrap
                      Layout.fillWidth: true
                    }

                    Button {
                      iconText: "󰆏"
                      tooltipText: "Copy memory"
                      implicitWidth: Style.space(32)
                      implicitHeight: Style.space(32)
                      onClicked: root.copyText(modelData.text)
                    }

                    Button {
                      iconText: "󰆴"
                      tooltipText: "Delete / cancel this memory"
                      implicitWidth: Style.space(32)
                      implicitHeight: Style.space(32)
                      onClicked: root.deleteMemoryNow(modelData.id, modelData.type === "user")
                    }
                  }
                }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            text: "Learned Custom Skills (" + root.skillsData.length + ")"
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            color: root.accent
          }

          ScrollView {
            Layout.fillWidth: true
            implicitHeight: Style.space(130)
            clip: true

            ListView {
              id: skillsList
              model: root.skillsData
              spacing: Style.space(4)

              delegate: Item {
                width: skillsList.width
                implicitHeight: skillCard.implicitHeight + Style.space(2)

                BorderSurface {
                  id: skillCard
                  anchors.left: parent.left
                  anchors.right: parent.right
                  implicitHeight: skillRow.implicitHeight + Style.space(12)
                  radius: Style.space(6)
                  color: root.alpha(root.foreground, 0.04)
                  borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.1), root.accent)

                  RowLayout {
                    id: skillRow
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: Style.space(6)
                    spacing: Style.space(8)

                    Text {
                      textFormat: Text.PlainText
                      text: "󰘦"
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.icon
                      color: root.accent
                    }

                    ColumnLayout {
                      Layout.fillWidth: true
                      spacing: Style.space(2)

                      Text {
                        text: modelData.name || ""
                        textFormat: Text.PlainText
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.body
                        font.bold: true
                        color: root.foreground
                      }

                      Text {
                        text: modelData.description || ""
                        textFormat: Text.PlainText
                        font.family: root.fontFamily
                        font.pixelSize: Style.space(10)
                        color: root.dim
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }

      // ========================================================= VIEW: SETTINGS
      Item {
        id: settingsViewItem
        visible: root.currentView === "settings"
        Layout.fillWidth: true
        Layout.fillHeight: true

        property string settingsTab: "models" // "models" | "sandbox" | "notifications"

        readonly property var allEngines: (root.enginesData && root.enginesData.engines) ? root.enginesData.engines : []
        readonly property var allProviders: (root.modelsCatalog && root.modelsCatalog.providers) ? root.modelsCatalog.providers : []
        readonly property var currentProviderObj: {
          for (var i = 0; i < allProviders.length; i++) {
            if (allProviders[i].id === root.selectedProviderId) return allProviders[i]
          }
          return (allProviders.length > 0) ? allProviders[0] : ({ id: "opencode-go", name: "OpenCode Go", models: [] })
        }

        readonly property var filteredModels: {
          var list = (currentProviderObj && currentProviderObj.models) ? currentProviderObj.models : []
          var filter = root.modelSearchFilter.trim().toLowerCase()
          if (!filter) return list
          return list.filter(function(m) {
            var id = String(m.id || "").toLowerCase()
            var name = String(m.name || "").toLowerCase()
            return id.indexOf(filter) !== -1 || name.indexOf(filter) !== -1
          })
        }

        ColumnLayout {
          anchors.fill: parent
          spacing: Style.space(10)

          // Sub-Tab Switcher Row
          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(6)

            Button {
              iconText: "󰘚"
              text: "Engine & Models"
              selected: settingsViewItem.settingsTab === "models"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: {
                settingsViewItem.settingsTab = "models"
                // A sub-tab switch destroys the model-search field if it holds focus;
                // without this the popup is left with no active-focus item and
                // Escape/panel keys stop working until the user clicks inside.
                root.releasePromptFocus()
              }
            }

            Button {
              iconText: "󰒃"
              text: "Security & Sandbox"
              selected: settingsViewItem.settingsTab === "sandbox"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: {
                settingsViewItem.settingsTab = "sandbox"
                // A sub-tab switch destroys the model-search field if it holds focus;
                // without this the popup is left with no active-focus item and
                // Escape/panel keys stop working until the user clicks inside.
                root.releasePromptFocus()
              }
            }

            Button {
              iconText: "󰂚"
              text: "Notifications"
              selected: settingsViewItem.settingsTab === "notifications"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: {
                settingsViewItem.settingsTab = "notifications"
                // A sub-tab switch destroys the model-search field if it holds focus;
                // without this the popup is left with no active-focus item and
                // Escape/panel keys stop working until the user clicks inside.
                root.releasePromptFocus()
              }
            }

            Item { Layout.fillWidth: true }
          }

          // ── TAB: MODELS & ENGINES ──
          ColumnLayout {
            visible: settingsViewItem.settingsTab === "models"
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: Style.space(10)

            // Section 1: Agent Engine
            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(4)

              Text {
                textFormat: Text.PlainText
                text: "1. Agent Engine (Backend Runner):"
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                color: root.accent
                elide: Text.ElideRight
                Layout.fillWidth: true
              }

              Flow {
                Layout.fillWidth: true
                spacing: Style.space(6)

                Repeater {
                  model: settingsViewItem.allEngines
                  delegate: Button {
                    text: (modelData.icon ? (modelData.icon + " ") : "") + (modelData.name || modelData.id)
                    tooltipText: modelData.name + " (" + modelData.desc + ")"
                    fontSize: Style.space(11)
                    selected: modelData.id === (root.rawStatus.active_engine || "hermes")
                    implicitHeight: Style.space(32)
                    onClicked: {
                      root.selectEngine(modelData.id)
                      modelsProc.command = ["python3", root.scriptPath(), "models", "--engine", modelData.id]
                      modelsProc.running = true
                    }
                  }
                }
              }
            }

            PanelSeparator { Layout.fillWidth: true }

            // Section 2: Active Inference Providers
            ColumnLayout {
              Layout.fillWidth: true
              spacing: Style.space(4)

              Text {
                textFormat: Text.PlainText
                text: "2. Active Inference Providers in " + (root.rawStatus.active_engine ? root.rawStatus.active_engine.toUpperCase() : "HERMES") + " (" + settingsViewItem.allProviders.length + " configured):"
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                color: root.accent
                elide: Text.ElideRight
                Layout.fillWidth: true
              }

              Flow {
                Layout.fillWidth: true
                spacing: Style.space(6)

                Repeater {
                  model: settingsViewItem.allProviders
                  delegate: Button {
                    text: modelData.name || modelData.id
                    fontSize: Style.space(11)
                    selected: modelData.id === (settingsViewItem.currentProviderObj ? settingsViewItem.currentProviderObj.id : "")
                    implicitHeight: Style.space(32)
                    onClicked: {
                      root.selectedProviderId = modelData.id
                      root.modelSearchFilter = ""
                    }
                  }
                }
              }
            }

            // Section 3: Model Search & Selector
            ColumnLayout {
              Layout.fillWidth: true
              Layout.fillHeight: true
              spacing: Style.space(6)

              RowLayout {
                Layout.fillWidth: true
                spacing: Style.space(6)

                Text {
                  textFormat: Text.PlainText
                  text: "3. Select Model (" + settingsViewItem.filteredModels.length + " in " + settingsViewItem.currentProviderObj.name + "):"
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.accent
                  elide: Text.ElideRight
                  Layout.fillWidth: true
                }

                Item { Layout.fillWidth: true }
              }

              Loader {
                id: modelSearchLoader
                Layout.fillWidth: true
                active: root.opened && root.currentView === "settings"
                        && settingsViewItem.settingsTab === "models"
                sourceComponent: Component {
                  TextField {
                    id: modelSearchInput
                    anchors.fill: parent
                    implicitHeight: Style.space(32)
                    placeholderText: "🔍 Search models under " + settingsViewItem.currentProviderObj.name + "…"
                    font.pixelSize: Style.font.body
                    text: root.modelSearchFilter
                    onTextChanged: root.modelSearchFilter = text
                    Keys.onPressed: function(event) {
                      if (event.key === Qt.Key_Escape) {
                        // Hand the keyboard back: a focused field used to swallow
                        // Escape, so the popup could not be dismissed by keyboard.
                        root.releasePromptFocus()
                        event.accepted = true
                      }
                    }
                  }
                }
              }

              ScrollView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true

                ListView {
                  id: modelsList
                  model: settingsViewItem.filteredModels
                  spacing: Style.space(6)

                  delegate: Item {
                    width: modelsList.width
                    implicitHeight: modelCard.implicitHeight + Style.space(4)
                    readonly property bool isCurrent: modelData.id === root.rawStatus.active_model && root.selectedProviderId === root.rawStatus.active_provider

                    BorderSurface {
                      id: modelCard
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.leftMargin: Style.space(2)
                      anchors.rightMargin: Style.space(2)
                      implicitHeight: modelRow.implicitHeight + Style.space(14)
                      radius: Style.space(8)
                      color: isCurrent ? root.alpha(root.accent, 0.15) : root.alpha(root.foreground, 0.04)
                      borderSpec: Border.controlSpec("normal", isCurrent ? root.accent : root.alpha(root.foreground, 0.1), root.accent)

                      RowLayout {
                        id: modelRow
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: Style.space(7)
                        spacing: Style.space(8)

                        Text {
                          textFormat: Text.PlainText
                          text: isCurrent ? "󰄬" : "🐼"
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.icon
                          color: isCurrent ? root.accent : root.muted
                        }

                        ColumnLayout {
                          Layout.fillWidth: true
                          spacing: Style.space(2)

                          RowLayout {
                            spacing: Style.space(6)

                            Text {
                              textFormat: Text.PlainText
                              text: modelData.name || modelData.id
                              font.family: root.fontFamily
                              font.pixelSize: Style.font.body
                              font.bold: isCurrent
                              color: isCurrent ? root.accent : root.foreground
                              elide: Text.ElideRight
                              Layout.fillWidth: true
                            }
                          }

                          Text {
                            text: modelData.id
                            textFormat: Text.PlainText
                            font.family: "JetBrainsMono Nerd Font"
                            font.pixelSize: Style.space(10)
                            color: root.dim
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                          }
                        }

                        Button {
                          text: isCurrent ? "Active" : "Select"
                          selected: isCurrent
                          implicitHeight: Style.space(32)
                          fontSize: Style.space(10)
                          onClicked: root.selectModel(modelData.id, root.selectedProviderId)
                        }
                      }
                    }
                  }
                }
              }
            }
          }

          // ── TAB: SECURITY & SANDBOX ──
          ColumnLayout {
            visible: settingsViewItem.settingsTab === "sandbox"
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: Style.space(12)

            BorderSurface {
              Layout.fillWidth: true
              implicitHeight: sbBoxCol.implicitHeight + Style.space(20)
              radius: Style.space(8)
              color: root.sandboxMode ? root.alpha(root.accent, 0.08) : root.alpha(root.warning, 0.08)
              borderSpec: Border.controlSpec("normal", root.sandboxMode ? root.alpha(root.accent, 0.3) : root.alpha(root.warning, 0.3), root.accent)

              ColumnLayout {
                id: sbBoxCol
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Style.space(10)
                spacing: Style.space(10)

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(10)

                  Text {
                    textFormat: Text.PlainText
                    text: root.sandboxMode ? "󰒃" : "󰒄"
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(24)
                    color: root.sandboxMode ? root.accent : root.warning
                  }

                  ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(2)

                    Text {
                      textFormat: Text.PlainText
                      text: root.sandboxMode ? "Sandboxed Write Protection: ACTIVE" : "Sandboxed Write Protection: ENGINE GATE"
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      font.bold: true
                      color: root.foreground
                      elide: Text.ElideRight
                      Layout.fillWidth: true
                    }

                    Text {
                      textFormat: Text.PlainText
                      text: root.sandboxMode
                        ? (root.hermesEnforcement === "enforced"
                            ? "Hermes engine: writes technically denied until you approve. Full read access active."
                            : "WARNING: sandbox NOT enforced — your Hermes profile config weakens it (" + root.hermesEnforcement + ")")
                        : "No card is shown automatically and no bypass is pre-granted: the Hermes engine still applies its own gate, so a dangerous write can be denied. A denied action can still be proposed, and approving it once runs exactly that proposal."
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                      color: root.sandboxMode && root.hermesEnforcement !== "enforced" ? root.warning : root.dim
                      wrapMode: Text.Wrap
                      Layout.fillWidth: true
                    }
                  }

                  Button {
                    text: root.sandboxMode ? "Disable Sandbox Mode" : "Enable (Lock)"
                    iconText: root.sandboxMode ? "󰒄" : "󰒃"
                    implicitHeight: Style.space(32)
                    fontSize: Style.space(10)
                    selected: root.sandboxMode
                    onClicked: root.toggleSandboxMode()
                  }
                }

                PanelSeparator { Layout.fillWidth: true }

                Text {
                  textFormat: Text.PlainText
                  text: "How Sandboxing Works in Botty:"
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(11)
                  font.bold: true
                  color: root.accent
                }

                Text {
                  textFormat: Text.PlainText
                  text: "• Unrestricted Read Access: Botty can always read your files, inspect directories, check system logs, analyze git branches, and view process output without restriction.\n• Technically Enforced Sandbox (Hermes engine): Sandboxed runs launch Hermes WITHOUT --yolo, so its single-query approval gate (default: deny for dangerous commands) technically blocks writes and state changes regardless of prompt content. Botty warns you if your Hermes profile config weakens this.\n• Approval Card: When a task needs writes, the agent proposes concrete actions and Botty shows an approval card. Approving executes ONE follow-up whose prompt is the human-approved proposal itself — the original query and attachment/screen content are not re-inlined into that privileged run.\n• Non-Hermes engines (omp/claude/codex) run under their own permission models — the sandbox directive is advisory there, not engine-enforced."
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(10)
                  color: root.foreground
                  wrapMode: Text.Wrap
                  Layout.fillWidth: true
                }
              }
            }

            Item { Layout.fillHeight: true }
          }

          // ── TAB: DESKTOP NOTIFICATIONS ──
          ColumnLayout {
            visible: settingsViewItem.settingsTab === "notifications"
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: Style.space(12)

            BorderSurface {
              Layout.fillWidth: true
              implicitHeight: notifBoxCol.implicitHeight + Style.space(20)
              radius: Style.space(8)
              color: root.alpha(root.foreground, 0.04)
              borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.12), root.accent)

              ColumnLayout {
                id: notifBoxCol
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Style.space(10)
                spacing: Style.space(10)

                // Master Toggle
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(10)

                  Text {
                    textFormat: Text.PlainText
                    text: "󰂚"
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(20)
                    color: root.notificationConfig.enabled ? root.accent : root.muted
                  }

                  ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(2)

                    Text {
                      textFormat: Text.PlainText
                      text: "System Desktop Notifications"
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      font.bold: true
                      color: root.foreground
                      elide: Text.ElideRight
                      Layout.fillWidth: true
                    }

                    Text {
                      textFormat: Text.PlainText
                      text: "Send native desktop alerts via notify-send when widget is in the background."
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                      color: root.dim
                      wrapMode: Text.Wrap
                      Layout.fillWidth: true
                    }
                  }

                  Button {
                    text: root.notificationConfig.enabled ? "Enabled" : "Disabled"
                    selected: root.notificationConfig.enabled
                    implicitHeight: Style.space(32)
                    fontSize: Style.space(10)
                    onClicked: root.setNotificationPref("enabled", !root.notificationConfig.enabled)
                  }
                }

                PanelSeparator { Layout.fillWidth: true }

                Text {
                  textFormat: Text.PlainText
                  text: "Event Notification Triggers:"
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(11)
                  font.bold: true
                  color: root.accent
                }

                // Trigger 1: Task complete
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(8)

                  Text {
                    textFormat: Text.PlainText
                    text: "󰄬 Task Completed"
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(11)
                    color: root.foreground
                    Layout.fillWidth: true
                  }

                  Button {
                    text: root.notificationConfig.on_complete ? "ON" : "OFF"
                    selected: root.notificationConfig.on_complete
                    implicitHeight: Style.space(32)
                    fontSize: Style.space(9)
                    onClicked: root.setNotificationPref("on_complete", !root.notificationConfig.on_complete)
                  }
                }

                // Trigger 2: Blocked / Permission
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(8)

                  Text {
                    textFormat: Text.PlainText
                    text: "🔒 Permission Required / Blocked"
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(11)
                    color: root.foreground
                    Layout.fillWidth: true
                  }

                  Button {
                    text: root.notificationConfig.on_blocked ? "ON" : "OFF"
                    selected: root.notificationConfig.on_blocked
                    implicitHeight: Style.space(32)
                    fontSize: Style.space(9)
                    onClicked: root.setNotificationPref("on_blocked", !root.notificationConfig.on_blocked)
                  }
                }

                // Trigger 3: Errors / Timeouts
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(8)

                  Text {
                    textFormat: Text.PlainText
                    text: "󰅚 Execution Error & Timeout"
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(11)
                    color: root.foreground
                    Layout.fillWidth: true
                  }

                  Button {
                    text: root.notificationConfig.on_error ? "ON" : "OFF"
                    selected: root.notificationConfig.on_error
                    implicitHeight: Style.space(32)
                    fontSize: Style.space(9)
                    onClicked: root.setNotificationPref("on_error", !root.notificationConfig.on_error)
                  }
                }

                PanelSeparator { Layout.fillWidth: true }

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(8)

                  Button {
                    iconText: "󰂚"
                    text: "Send Test Notification"
                    implicitHeight: Style.space(32)
                    fontSize: Style.space(10)
                    onClicked: root.testSystemNotification("complete")
                  }

                  Item { Layout.fillWidth: true }
                }
              }
            }

            Item { Layout.fillHeight: true }
          }
        }
      }

      // ========================================================= VIEW: LOGS & HERMES DEEP TRACE
      Item {
        id: logsViewItem
        visible: root.currentView === "logs"
        Layout.fillWidth: true
        Layout.fillHeight: true

        property string logTab: root.selectedMsgLog ? "inspected" : "hermes-trace" // "hermes-trace" | "hermes-agent" | "hermes-errors" | "botty-stream" | "inspected"

        readonly property var hermesTraceObj: (root.logsData && root.logsData.hermes_trace) ? root.logsData.hermes_trace : null
        readonly property var traceSteps: (hermesTraceObj && hermesTraceObj.steps) ? hermesTraceObj.steps : []

        ColumnLayout {
          anchors.fill: parent
          spacing: Style.space(10)

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(8)

            Text {
              textFormat: Text.PlainText
              text: "Hermes Task Trace & Real Agent Logs"
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
              color: root.foreground
              elide: Text.ElideRight
              Layout.fillWidth: true
            }

            Item { Layout.fillWidth: true }

            Button {
              iconText: "󰌑"
              text: "Back to Chat"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: { root.currentView = "chat" }
            }
          }

          // Tab switchers & actions
          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(5)

            Button {
              iconText: "󰈙"
              text: "Hermes Trace"
              selected: logsViewItem.logTab === "hermes-trace"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: { logsViewItem.logTab = "hermes-trace" }
            }

            Button {
              iconText: "󰚩"
              text: "Agent Log"
              selected: logsViewItem.logTab === "hermes-agent"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: { logsViewItem.logTab = "hermes-agent" }
            }

            Button {
              iconText: "󰅚"
              text: "Errors Log"
              selected: logsViewItem.logTab === "hermes-errors"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: { logsViewItem.logTab = "hermes-errors" }
            }

            Button {
              iconText: "󰘦"
              text: "Botty Log"
              selected: logsViewItem.logTab === "botty-stream"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: { logsViewItem.logTab = "botty-stream" }
            }

            Button {
              visible: Boolean(root.selectedMsgLog)
              iconText: "󰈙"
              text: "Inspected"
              selected: logsViewItem.logTab === "inspected"
              implicitHeight: Style.space(32)
              fontSize: Style.space(10)
              onClicked: { logsViewItem.logTab = "inspected" }
            }

            Item { Layout.fillWidth: true }

            Button {
              iconText: "󰑐"
              tooltipText: "Refresh logs"
              implicitWidth: Style.space(32)
              implicitHeight: Style.space(32)
              fontSize: Style.space(11)
              onClicked: root.fetchLogs()
            }

            Button {
              iconText: "󰆏"
              tooltipText: "Copy active view to clipboard"
              implicitWidth: Style.space(32)
              implicitHeight: Style.space(32)
              fontSize: Style.space(11)
              onClicked: {
                var contentToCopy = ""
                if (logsViewItem.logTab === "hermes-trace") {
                  contentToCopy = JSON.stringify(root.logsData.hermes_trace || {}, null, 2)
                } else if (logsViewItem.logTab === "hermes-agent") {
                  contentToCopy = root.logsData.hermes_agent_log || ""
                } else if (logsViewItem.logTab === "hermes-errors") {
                  contentToCopy = root.logsData.hermes_errors_log || ""
                } else if (logsViewItem.logTab === "inspected" && root.selectedMsgLog) {
                  contentToCopy = root.selectedMsgLog.raw_output || root.selectedMsgLog.content || ""
                } else {
                  contentToCopy = root.logsData.logs || ""
                }
                root.copyText(contentToCopy)
              }
            }

            Button {
              iconText: "󰆴"
              tooltipText: "Clear botty.log"
              implicitWidth: Style.space(32)
              implicitHeight: Style.space(32)
              fontSize: Style.space(11)
              onClicked: root.clearLogsNow()
            }
          }

          // Metadata badge if inspecting a message
          BorderSurface {
            visible: logsViewItem.logTab === "inspected" && Boolean(root.selectedMsgLog)
            Layout.fillWidth: true
            implicitHeight: insRow.implicitHeight + Style.space(8)
            radius: Style.space(4)
            color: root.alpha(root.accent, 0.1)
            borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.3), root.accent)

            RowLayout {
              id: insRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(6)
              spacing: Style.space(6)

              Text {
                textFormat: Text.PlainText
                text: "Turn: " + (root.selectedMsgLog ? (root.selectedMsgLog.engine || "agent") + " / " + (root.selectedMsgLog.model || "model") : "")
                font.family: "JetBrainsMono Nerd Font"
                font.pixelSize: Style.space(10)
                font.bold: true
                color: root.accent
                Layout.fillWidth: true
                elide: Text.ElideRight
              }

              Button {
                text: "Dismiss"
                implicitHeight: Style.space(20)
                fontSize: Style.space(9)
                onClicked: {
                  root.selectedMsgLog = null
                  logsViewItem.logTab = "hermes-trace"
                }
              }
            }
          }

          // ── TAB: HERMES STRUCTURED TASK TRACE ──
          Item {
            visible: logsViewItem.logTab === "hermes-trace"
            Layout.fillWidth: true
            Layout.fillHeight: true

            ColumnLayout {
              anchors.fill: parent
              spacing: Style.space(8)

              // Session Summary Header
              BorderSurface {
                visible: Boolean(logsViewItem.hermesTraceObj && logsViewItem.hermesTraceObj.session)
                Layout.fillWidth: true
                implicitHeight: sessHdrRow.implicitHeight + Style.space(12)
                radius: Style.space(6)
                color: root.alpha(root.accent, 0.08)
                borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.25), root.accent)

                RowLayout {
                  id: sessHdrRow
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.margins: Style.space(6)
                  spacing: Style.space(10)

                  Text {
                    text: "🐼 " + (logsViewItem.hermesTraceObj && logsViewItem.hermesTraceObj.session ? logsViewItem.hermesTraceObj.session.id : "")
                    textFormat: Text.PlainText
                    font.family: "JetBrainsMono Nerd Font"
                    font.pixelSize: Style.space(11)
                    font.bold: true
                    color: root.foreground
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                  }

                  Text {
                    text: "• Model: " + (logsViewItem.hermesTraceObj && logsViewItem.hermesTraceObj.session ? logsViewItem.hermesTraceObj.session.model : "")
                    textFormat: Text.PlainText
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    color: root.dim
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                  }

                  Item { Layout.fillWidth: true }

                  Text {
                    textFormat: Text.PlainText
                    text: {
                      if (!logsViewItem.hermesTraceObj || !logsViewItem.hermesTraceObj.session || !logsViewItem.hermesTraceObj.session.tokens) return ""
                      var tok = logsViewItem.hermesTraceObj.session.tokens
                      return "Tokens: " + tok.input + " in / " + tok.output + " out" + (tok.reasoning ? (" (" + tok.reasoning + " thought)") : "")
                    }
                    font.family: "JetBrainsMono Nerd Font"
                    font.pixelSize: Style.space(9)
                    color: root.accent
                  }
                }
              }

              // Step-by-Step Trajectory List
              BorderSurface {
                Layout.fillWidth: true
                Layout.fillHeight: true
                radius: Style.space(8)
                color: root.alpha(root.foreground, 0.04)
                borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.12), root.accent)

                ScrollView {
                  anchors.fill: parent
                  anchors.margins: Style.space(8)
                  clip: true

                  ListView {
                    id: traceList
                    model: logsViewItem.traceSteps
                    spacing: Style.space(10)

                    delegate: Item {
                      width: traceList.width
                      implicitHeight: stepCard.implicitHeight + Style.space(4)

                      BorderSurface {
                        id: stepCard
                        anchors.left: parent.left
                        anchors.right: parent.right
                        implicitHeight: stepCol.implicitHeight + Style.space(14)
                        radius: Style.space(6)
                        color: modelData.role === "user" ? root.alpha(root.accent, 0.1) : (modelData.role === "tool" ? root.alpha(root.foreground, 0.03) : root.alpha(root.foreground, 0.06))
                        borderSpec: Border.controlSpec("normal", modelData.role === "user" ? root.alpha(root.accent, 0.3) : root.alpha(root.foreground, 0.1), root.accent)

                        ColumnLayout {
                          id: stepCol
                          anchors.left: parent.left
                          anchors.right: parent.right
                          anchors.top: parent.top
                          anchors.margins: Style.space(7)
                          spacing: Style.space(6)

                          // Step Header
                          RowLayout {
                            Layout.fillWidth: true
                            spacing: Style.space(6)

                            Text {
                              textFormat: Text.PlainText
                              text: modelData.role === "user" ? "󰀕 USER QUERY" : (modelData.role === "tool" ? ("󰘦 TOOL OUTPUT (" + (modelData.tool_name || "tool") + ")") : "🐼 HERMES ASSISTANT")
                              font.family: "JetBrainsMono Nerd Font"
                              font.pixelSize: Style.space(10)
                              font.bold: true
                              color: root.foreground
                            }

                            Item { Layout.fillWidth: true }

                            Text {
                              textFormat: Text.PlainText
                              text: Model.formatHermesTimestamp(modelData.timestamp)
                              font.family: "JetBrainsMono Nerd Font"
                              font.pixelSize: Style.space(9)
                              color: root.dim
                            }
                          }

                          // Reasoning / Thinking Box
                          BorderSurface {
                            visible: Boolean(modelData.reasoning)
                            Layout.fillWidth: true
                            implicitHeight: rCol.implicitHeight + Style.space(10)
                            radius: Style.space(4)
                            color: root.alpha(root.accent, 0.06)
                            borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.2), root.accent)

                            ColumnLayout {
                              id: rCol
                              anchors.left: parent.left
                              anchors.right: parent.right
                              anchors.top: parent.top
                              anchors.margins: Style.space(5)
                              spacing: Style.space(3)

                              Text {
                                textFormat: Text.PlainText
                                text: "󰌵 MODEL REASONING & THOUGHT TRACE:"
                                font.family: "JetBrainsMono Nerd Font"
                                font.pixelSize: Style.space(9)
                                font.bold: true
                                color: root.accent
                                elide: Text.ElideRight
                                Layout.fillWidth: true
                              }

                              TextEdit {
                                text: modelData.reasoning || ""
                                textFormat: TextEdit.PlainText
                                font.family: "JetBrainsMono Nerd Font"
                                font.pixelSize: Style.space(10)
                                color: root.foreground
                                wrapMode: TextEdit.Wrap
                                Layout.fillWidth: true
                                readOnly: true
                                selectByMouse: true
                                mouseSelectionMode: TextEdit.SelectCharacters
                                cursorVisible: false
                                activeFocusOnPress: false
                              }
                            }
                          }

                          // Tool Invocations List
                          Repeater {
                            model: modelData.tool_calls || []
                            delegate: BorderSurface {
                              Layout.fillWidth: true
                              implicitHeight: tcCol.implicitHeight + Style.space(10)
                              radius: Style.space(4)
                              color: root.alpha(root.accent, 0.08)
                              borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.3), root.accent)

                              ColumnLayout {
                                id: tcCol
                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: Style.space(5)
                                spacing: Style.space(3)

                                RowLayout {
                                  spacing: Style.space(6)

                                  Text {
                                    textFormat: Text.PlainText
                                    text: Model.formatToolBadge(modelData.name).icon + " TOOL CALL: " + modelData.name
                                    font.family: "JetBrainsMono Nerd Font"
                                    font.pixelSize: Style.space(9)
                                    font.bold: true
                                    color: root.accent
                                  }
                                }

                                TextEdit {
                                  text: typeof modelData.arguments === "object" ? JSON.stringify(modelData.arguments, null, 2) : String(modelData.arguments || "")
                                  textFormat: TextEdit.PlainText
                                  font.family: "JetBrainsMono Nerd Font"
                                  font.pixelSize: Style.space(10)
                                  color: root.foreground
                                  wrapMode: TextEdit.Wrap
                                  Layout.fillWidth: true
                                  readOnly: true
                                  selectByMouse: true
                                  mouseSelectionMode: TextEdit.SelectCharacters
                                  cursorVisible: false
                                  activeFocusOnPress: false
                                }
                              }
                            }
                          }

                          // Main Content Text
                          TextEdit {
                            visible: Boolean(modelData.content)
                            text: modelData.content || ""
                            textFormat: TextEdit.PlainText
                            wrapMode: TextEdit.Wrap
                            font.family: modelData.role === "tool" ? "JetBrainsMono Nerd Font" : root.fontFamily
                            font.pixelSize: modelData.role === "tool" ? Style.space(10) : Style.font.body
                            color: root.foreground
                            Layout.fillWidth: true
                            readOnly: true
                            selectByMouse: true
                            mouseSelectionMode: TextEdit.SelectCharacters
                            cursorVisible: false
                            activeFocusOnPress: false
                            selectionColor: root.alpha(root.accent, 0.4)
                            selectedTextColor: root.foreground
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }

          // ── TAB: RAW LOG STREAM (Agent / Errors / Botty / Inspected) ──
          BorderSurface {
            visible: logsViewItem.logTab !== "hermes-trace"
            Layout.fillWidth: true
            Layout.fillHeight: true
            radius: Style.space(8)
            color: root.alpha(root.foreground, 0.04)
            borderSpec: Border.controlSpec("normal", root.alpha(root.foreground, 0.12), root.accent)

            ScrollView {
              anchors.fill: parent
              anchors.margins: Style.space(8)
              clip: true

              TextEdit {
                id: logDisplayArea
                width: parent.width
                text: {
                  if (logsViewItem.logTab === "hermes-agent") {
                    return root.logsData.hermes_agent_log || "(Hermes agent.log is empty or not yet generated)"
                  }
                  if (logsViewItem.logTab === "hermes-errors") {
                    return root.logsData.hermes_errors_log || "(No Hermes errors recorded in errors.log ✓)"
                  }
                  if (logsViewItem.logTab === "inspected" && root.selectedMsgLog) {
                    return root.selectedMsgLog.raw_output || root.selectedMsgLog.content || "(No raw output saved for this message)"
                  }
                  return root.logsData.logs || "(Botty widget log file is empty: " + (root.logsData.log_path || "~/.local/share/botty/botty.log") + ")"
                }
                textFormat: TextEdit.PlainText
                wrapMode: TextEdit.Wrap
                font.family: "JetBrainsMono Nerd Font"
                font.pixelSize: Style.space(11)
                color: root.foreground
                readOnly: true
                selectByMouse: true
                mouseSelectionMode: TextEdit.SelectCharacters
                cursorVisible: false
                activeFocusOnPress: false
                selectionColor: root.alpha(root.accent, 0.4)
                selectedTextColor: root.foreground
              }
            }
          }
        }
      }
    }
  }
}
}
