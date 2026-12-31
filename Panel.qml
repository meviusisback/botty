import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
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

  implicitWidth: root.barShowsText ? Math.max(dataButton.implicitWidth, Style.space(120)) : button.implicitWidth
  implicitHeight: button.implicitHeight

  readonly property color foreground: Commons.Color.foreground
  readonly property color barForeground: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color dim: Qt.darker(foreground, 1.6)
  readonly property color muted: alpha(foreground, 0.45)
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color warning: Commons.Color.warning
  readonly property color barSurface: bar && !bar.transparent && bar.background.a >= 0.99 ? bar.background : "transparent"
  readonly property color activeInk: ActiveMark.derive(accent, barForeground, barSurface)
  // Composer surface and the inks that hold their contrast floors on it. The
  // panel surface is the popup card the composer sits on; when a theme makes
  // it translucent, fall back to the opaque theme background. The focus-lift
  // surface is the worst case for ink contrast (it moves toward foreground),
  // so the ink helpers are checked against it.
  readonly property color panelSurface: (function () {
    var surface = Commons.Color.popups.background
    if (surface && (surface.a === undefined || surface.a >= 0.99))
      return Qt.rgba(surface.r, surface.g, surface.b, 1)
    return Commons.Color.background
  })()
  readonly property color composerSurface: ActiveMark.mix(root.panelSurface, root.foreground, 0.035)
  readonly property color composerFocusSurface: ActiveMark.mix(root.panelSurface, root.foreground, 0.065)
  readonly property color activePillSurface: ActiveMark.mix(root.composerFocusSurface, root.accent, 0.15)
  readonly property color activePillInk: ActiveMark.accentInk(root.accent, root.foreground, Commons.Color.background, root.activePillSurface, 4.5)
  readonly property color quietLabelInk: ActiveMark.mute(root.foreground, root.composerFocusSurface, 4.5)
  readonly property color quietIconInk: ActiveMark.mute(root.foreground, root.composerFocusSurface, 3.0)
  readonly property color sendInk: ActiveMark.inkOn(root.accent, root.foreground, Commons.Color.background, 4.5)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property string barDisplay: String(root.setting("barDisplay", "Icon"))
  readonly property bool showStatusInBar: (function (v) {
    if (typeof v === "string")
      return ["false", "0", "no", "off"].indexOf(v.trim().toLowerCase()) === -1
    return Boolean(v)
  })(root.setting("showStatusInBar", true))
  readonly property bool barShowsText: barDisplay.toLowerCase() === "status" || barDisplay.toLowerCase() === "compact"
  readonly property string pluginDir: Qt.resolvedUrl(".").toString().replace(/^file:\/\//, "")
  readonly property string bottyDataDir: (Quickshell.env("HOME") || "") + "/.local/share/botty"

  // Live state (snapshot is authoritative; FileViews keep it fresh)
  property var rawStatus: ({
    ok: true, state: "idle", headline: "Ready", last_query: "", last_error: "",
    active_engine: "omarchy-default", resolved_engine: "hermes",
    active_model: "ox-alpha-free", active_provider: "opencode-go",
    request_timeout_seconds: 600, memory_count: 0, skills_count: 0,
    sandbox_mode: true, hermes_enforcement: "enforced",
    omarchy_default_agent: "hermes", hermes_profile: "default", has_active_work: false
  })
  property var historyData: ({ session_id: "botty-widget", messages: [] })
  property int historyRev: 0
  property var enginesData: []
  property var modelProviders: []
  property var memoriesData: []
  property var skillsData: []
  property var notificationConfig: ({ enabled: true, on_complete: true, on_blocked: true, on_error: true })
  property bool sandboxMode: true
  property string currentView: "chat"
  property int chatWindow: 40

  // Composer state
  property string promptText: ""
  property string attachedFilePath: ""
  property string attachedFileName: ""
  property string attachedFileSize: ""
  property bool attachedFileIsImage: false
  property bool screenContextEnabled: false
  property bool situationContextEnabled: false
  property var situationData: null
  property var lastCaptureInfo: null

  property bool snapshotBusy: false
  property bool snapshotDirty: false
  property string askPendingPayload: ""
  property string toastText: ""
  property real pulseOpacity: 1.0
  property double nowTick: Date.now()
  readonly property int maxHistoryMessages: 400

  readonly property bool isProcessing: (rawStatus && rawStatus.state === "working") || askProc.running
  readonly property bool canSend: !root.isProcessing
    && (String(root.promptText || "").trim().length > 0
      || root.attachedFilePath.length > 0
      || root.screenContextEnabled
      || root.situationContextEnabled)

  readonly property var engineOptions: (function () {
    var out = []
    var list = root.enginesData || []
    for (var i = 0; i < list.length; i++) {
      out.push({ value: String(list[i].id), label: String(list[i].name || list[i].id) })
    }
    return out
  })()

  readonly property var modelOptions: (function () {
    var out = []
    var provs = root.modelProviders || []
    for (var i = 0; i < provs.length; i++) {
      var p = provs[i]
      var ms = (p && p.models) || []
      for (var j = 0; j < ms.length; j++) {
        out.push({
          value: String(p.id) + "|" + String(ms[j].id),
          label: String(p.name || p.id) + " · " + String(ms[j].name || ms[j].id)
        })
      }
    }
    return out
  })()

  function alpha(c, a) { return Qt.rgba(c.r, c.g, c.b, a) }

  function engineSummary() {
    var st = root.rawStatus || {}
    var e = String(st.resolved_engine || st.active_engine || "hermes")
    var m = String(st.active_model || "")
    var p = String(st.active_provider || "")
    var model = m ? (m + (p ? " (" + p + ")" : "")) : "agent default model"
    return e + " · " + model
  }

  function showToast(msg) {
    root.toastText = String(msg || "")
    if (root.toastText.length > 0) toastTimer.restart()
  }

  function newStdinToken() {
    return "EOF-" + Math.random().toString(36).slice(2, 10) + "-" + Date.now().toString(36)
  }

  // Generic one-shot backend process (no per-command Process boilerplate).
  function runBackend(args, onDone, stdinText) {
    var cmd = ["python3", "-m", "botty_backend"].concat(args)
    var proc = runnerComp.createObject(root, {
      command: cmd,
      stdinPayload: stdinText || "",
      stdinEnabled: (stdinText || "").length > 0,
      doneCb: onDone || null
    })
    if (!proc) { if (onDone) onDone(""); return null }
    proc.running = true
    return proc
  }

  function applySnapshot(data) {
    if (!data || !data.ok) return
    if (data.status) {
      root.rawStatus = Object.assign({}, root.rawStatus, data.status)
      if (data.status.sandbox_mode !== undefined) root.sandboxMode = data.status.sandbox_mode === true
      if (data.status.notifications) root.notificationConfig = Object.assign({}, root.notificationConfig, data.status.notifications)
    }
    if (data.config && data.config.notifications)
      root.notificationConfig = Object.assign({}, root.notificationConfig, data.config.notifications)
    if (Array.isArray(data.engines)) root.enginesData = data.engines
    if (data.models && Array.isArray(data.models.providers)) root.modelProviders = data.models.providers
    if (Array.isArray(data.memories)) root.memoriesData = data.memories
    if (Array.isArray(data.skills)) root.skillsData = data.skills
    if (data.history && Array.isArray(data.history.messages)) {
      var h = root.clampHistory(data.history)
      if (root.applyHistoryIfChanged(h))
        Qt.callLater(root.scrollChatToEnd)
    }
  }

  function applyHistoryIfChanged(h) {
    var nextRev = h.rev || 0
    var curMsgs = (root.historyData && root.historyData.messages) || []
    var nextMsgs = h.messages || []
    var curLen = root.historyData ? curMsgs.length : -1
    var curLastId = curLen > 0 ? String((curMsgs[curLen - 1] || {}).id || "") : ""
    var nextLastId = nextMsgs.length > 0 ? String((nextMsgs[nextMsgs.length - 1] || {}).id || "") : ""
    var changed = !root.historyData || nextRev !== root.historyRev || nextMsgs.length !== curLen || nextLastId !== curLastId
    if (!changed) return false
    root.historyData = h
    root.historyRev = nextRev
    return true
  }

  function clampHistory(data) {
    if (!data || !Array.isArray(data.messages)) return data
    if (data.messages.length <= root.maxHistoryMessages) return data
    var copy = Object.assign({}, data)
    copy.messages = data.messages.slice(-root.maxHistoryMessages)
    copy.truncated = true
    return copy
  }

  function refresh() {
    if (root.snapshotBusy) { root.snapshotDirty = true; return }
    root.snapshotBusy = true
    root.snapshotDirty = false
    root.runBackend(["snapshot"], function (out) {
      root.snapshotBusy = false
      var data = null
      try { data = JSON.parse(out || "{}") } catch (e) {}
      if (data && data.ok) root.applySnapshot(data)
      if (root.snapshotDirty) root.refresh()
    })
  }

  // ── Chat helpers ──────────────────────────────────────────────────────────
  function chatTotalMessages() {
    return (root.historyData && root.historyData.messages) ? root.historyData.messages.length : 0
  }
  function hiddenMessageCount() {
    return Math.max(0, root.chatTotalMessages() - root.chatWindow)
  }
  function chatVisibleMessages() {
    var msgs = (root.historyData && root.historyData.messages) ? root.historyData.messages : []
    if (root.chatWindow >= msgs.length) return msgs
    return msgs.slice(msgs.length - root.chatWindow)
  }
  function chatMaxY() {
    if (!chatFlick) return 0
    return Math.max(0, chatFlick.contentHeight - chatFlick.height)
  }
  function scrollChat(delta) {
    if (!chatFlick) return
    var maxY = root.chatMaxY()
    chatFlick.contentY = Math.max(0, Math.min(maxY, chatFlick.contentY + delta * Style.space(70)))
  }
  function scrollChatToEnd() {
    if (!chatFlick) return
    chatFlick.contentY = root.chatMaxY()
    Qt.callLater(function () { if (chatFlick) chatFlick.contentY = root.chatMaxY() })
  }
  function focusPrompt() {
    if (root.opened && root.currentView === "chat" && promptInput) promptInput.forceActiveFocus()
  }
  function setPromptText(t) {
    root.promptText = String(t || "")
    if (promptInput) promptInput.text = root.promptText
  }
  function releasePromptFocus() {
    if (promptInput) promptInput.focus = false
    if (root.opened && keyCatcher) keyCatcher.forceActiveFocus()
  }

  function cardIsApprovable(m) {
    var now = (root.nowTick || Date.now()) / 1000
    if (!m) return false
    if (!m.id) return false
    if (m.sandbox_approved_at || m.sandbox_denied_at || !m.sandbox_token) return false
    if (!m.sandbox_scope) return false
    if (m.sandbox_profile !== "botty" && m.sandbox_profile !== "default") return false
    if (m.engine !== "hermes") return false
    if (typeof m.sandbox_minted_at !== "number" || m.sandbox_minted_at <= 0) return false
    if (m.sandbox_minted_at > now + 60) return false
    if (now - m.sandbox_minted_at > 1800) return false
    return true
  }
  readonly property bool hasPendingPermissionCandidate: (function () {
    var msgs = (root.historyData && root.historyData.messages) || []
    for (var i = msgs.length - 1; i >= 0; i--) {
      var m = msgs[i]
      if (m && m.role === "assistant" && m.sandbox_request === true
          && !m.sandbox_approved_at && !m.sandbox_denied_at)
        return true
    }
    return false
  })()
  readonly property var pendingPermissionCard: (function () {
    var msgs = (root.historyData && root.historyData.messages) || []
    for (var i = msgs.length - 1; i >= 0; i--) {
      var m = msgs[i]
      if (!m || m.role !== "assistant" || m.sandbox_request !== true) continue
      if (root.cardIsApprovable(m)) return m
    }
    return null
  })()
  readonly property string pendingPermissionId: root.pendingPermissionCard
    ? String(root.pendingPermissionCard.id || "") : ""

  function findMessageById(messageId) {
    var id = String(messageId || "")
    var msgs = (root.historyData && root.historyData.messages) || []
    for (var i = 0; i < msgs.length; i++)
      if (msgs[i] && String(msgs[i].id || "") === id) return msgs[i]
    return null
  }
  function approveSandboxBypass(messageId) {
    if (!messageId) { root.showToast("This card has no approval id. Re-run the task for a fresh card."); return }
    var card = root.findMessageById(messageId) || root.pendingPermissionCard
    root.sendQuery(card && card.sandbox_mode === true
                     ? "I approve this action. Please bypass the sandbox and execute the proposed changes."
                     : "I approve this action. Please carry out exactly the proposed changes.",
                   { bypassSandbox: true, approveId: String(messageId) })
  }
  function denySandboxRequest(messageId) {
    if (!messageId) return
    var card = root.findMessageById(messageId) || root.pendingPermissionCard
    root.sendQuery(card && card.sandbox_mode === true
                     ? "Do not execute these changes. Keep the environment sandboxed."
                     : "Do not execute these changes.",
                   { denyId: String(messageId) })
  }

  function sendQuery(text, opts) {
    opts = opts || {}
    if (askProc.running || (root.rawStatus && root.rawStatus.state === "working")) return
    var approveId = opts.approveId ? String(opts.approveId) : ""
    var denyId = opts.denyId ? String(opts.denyId) : ""
    var bypass = opts.bypassSandbox === true
    var q = (text !== undefined && text !== null) ? String(text) : String(root.promptText || "")
    var keepDraft = !!approveId || !!denyId
    var fpath = (approveId || denyId) ? "" : (opts.filePath !== undefined ? String(opts.filePath) : root.attachedFilePath)
    var scr = (approveId || denyId) ? false : (opts.screen !== undefined ? !!opts.screen : root.screenContextEnabled)
    var sit = (approveId || denyId) ? false : (opts.situation !== undefined ? !!opts.situation : root.situationContextEnabled)
    if (!q.trim() && !fpath && !scr && !sit) return

    var args = ["ask"]
    if (fpath) { args.push(root.attachedFileIsImage ? "--image" : "--file"); args.push(fpath) }
    if (scr) args.push("--screen")
    if (sit) args.push("--situation")
    if (bypass) {
      args.push("--bypass-sandbox")
      if (approveId) { args.push("--approve-id"); args.push(approveId) }
    }
    if (denyId) { args.push("--deny-id"); args.push(denyId) }
    var tok = root.newStdinToken()
    args.push("--query-stdin"); args.push("--stdin-end"); args.push(tok)
    root.askPendingPayload = q + "\n" + tok + "\n"
    askProc.command = ["python3", "-m", "botty_backend"].concat(args)
    askProc.workingDirectory = root.pluginDir
    askProc.running = true

    root.rawStatus = Object.assign({}, root.rawStatus, { state: "working", headline: "Thinking…", last_query: q, last_error: "" })
    if (!keepDraft) {
      root.setPromptText("")
      root.attachedFilePath = ""
      root.attachedFileName = ""
      root.attachedFileSize = ""
      root.attachedFileIsImage = false
      root.screenContextEnabled = false
      root.situationContextEnabled = false
      root.situationData = null
      root.lastCaptureInfo = null
    }
    var h = root.historyData || { session_id: "botty-widget", messages: [] }
    var msgs = (h.messages || []).slice()
    if (!approveId)
      msgs.push({ id: "local_" + Date.now(), role: "user", content: q, timestamp: Math.floor(Date.now() / 1000), attachments: [], sandbox_request: false })
    root.historyData = Object.assign({}, h, { messages: msgs })
    root.scrollChatToEnd()
    Qt.callLater(function () {
      root.scrollChatToEnd()
      if (root.opened && root.currentView === "chat") root.focusPrompt()
    })
  }

  function onAskFinished(data) {
    if (data && data.ok === false && data.error) root.showToast(String(data.error))
    root.rawStatus = Object.assign({}, root.rawStatus, { state: "idle", headline: "" })
    root.refresh()
    root.scrollChatToEnd()
    if (root.opened && root.currentView === "chat") root.focusPrompt()
  }

  // ── Context actions ───────────────────────────────────────────────────────
  function attachFileNow(path) {
    if (!path) return
    root.runBackend(["inspect-file", "--", String(path)], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (!d || !d.ok) { root.showToast((d && d.error) || "Cannot attach file."); return }
        root.attachedFilePath = String(d.path || path)
        root.attachedFileName = String(d.filename || "")
        root.attachedFileSize = String(d.size_str || "")
        root.attachedFileIsImage = d.is_image === true
        root.screenContextEnabled = false
      } catch (e) { root.showToast("Cannot attach file.") }
    })
  }
  function pickFile() {
    root.runBackend(["pick-file"], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok && d.path) root.attachFileNow(d.path)
      } catch (e) {}
    })
  }
  function attachClipboardImage() {
    root.runBackend(["clip-image"], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (!d || !d.ok) { root.showToast((d && d.error) || "Clipboard image unavailable."); return }
        root.attachedFilePath = String(d.image_path || "")
        root.attachedFileName = String(d.filename || "clipboard.png")
        root.attachedFileSize = ""
        root.attachedFileIsImage = true
        root.screenContextEnabled = false
      } catch (e) { root.showToast("Clipboard image unavailable.") }
    })
  }
  function toggleScreenshot() {
    root.screenContextEnabled = !root.screenContextEnabled
    if (root.screenContextEnabled) {
      root.attachedFilePath = ""
      root.attachedFileName = ""
      root.attachedFileSize = ""
      root.attachedFileIsImage = false
    }
  }
  function toggleSituationContext(forceOn) {
    var on = (forceOn === undefined) ? !root.situationContextEnabled : !!forceOn
    if (!on) { root.situationContextEnabled = false; root.situationData = null; return }
    root.situationContextEnabled = true
    root.runBackend(["situation-context"], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok) root.situationData = d
        else { root.situationContextEnabled = false; root.situationData = null; root.showToast((d && d.error) || "Desktop context failed.") }
      } catch (e) { root.situationContextEnabled = false; root.situationData = null }
    })
  }
  function toggleSandboxMode() {
    root.sandboxMode = !root.sandboxMode
    root.rawStatus = Object.assign({}, root.rawStatus, { sandbox_mode: root.sandboxMode })
    root.runBackend(["set-sandbox", root.sandboxMode ? "true" : "false"], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok) {
          root.sandboxMode = d.sandbox_mode === true
          root.rawStatus = Object.assign({}, root.rawStatus, {
            sandbox_mode: root.sandboxMode,
            hermes_enforcement: d.hermes_enforcement || root.rawStatus.hermes_enforcement
          })
          return
        }
      } catch (e) {}
      root.refresh()
    })
  }
  function copyText(text) {
    if (!text) return
    var tok = root.newStdinToken()
    root.runBackend(["copy", "--text-stdin", "--stdin-end", tok], null, String(text) + "\n" + tok + "\n")
  }
  function clearChat() {
    if (root.isProcessing) return
    root.runBackend(["clear"], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok === false && d.error) { root.showToast(String(d.error)); root.refresh(); return }
        if (d && d.ok) {
          root.historyData = { session_id: "botty-widget", messages: [] }
          root.rawStatus = Object.assign({}, root.rawStatus, { state: "idle", headline: "Ready", last_query: "", last_error: "" })
          return
        }
      } catch (e) {}
      root.refresh()
    })
  }

  // ── Settings and memories ─────────────────────────────────────────────────
  function setEngine(engineId) {
    root.runBackend(["set-engine", String(engineId)], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok) {
          root.rawStatus = Object.assign({}, root.rawStatus, {
            active_engine: d.active_engine,
            resolved_engine: d.resolved_engine,
            active_model: d.active_model || "",
            active_provider: d.active_provider || ""
          })
          if (d.resolved_engine === "hermes" && (!root.modelProviders || root.modelProviders.length === 0))
            root.refresh()
          return
        }
      } catch (e) {}
      root.refresh()
    })
  }
  function setModelFromValue(v) {
    var s = String(v || "")
    var i = s.indexOf("|")
    if (i <= 0) return
    root.runBackend(["set-model", s.substring(i + 1), "--provider", s.substring(0, i)], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok) {
          root.rawStatus = Object.assign({}, root.rawStatus, {
            active_model: d.model || "",
            active_provider: d.provider || ""
          })
          return
        }
      } catch (e) {}
      root.refresh()
    })
  }
  function makeOmarchyDefault(agent) {
    if (!agent) return
    root.runBackend(["set-omarchy-default", String(agent)], function (out) {
      try {
        var d = JSON.parse(out || "{}")
        if (d && d.ok === false) root.showToast(d.error || "Could not change the Omarchy default.")
      } catch (e) {}
      root.refresh()
    })
  }
  function setNotificationPref(key) {
    var cur = Object.assign({}, root.notificationConfig || {})
    var newVal = !(cur[key] !== false)
    cur[key] = newVal
    root.notificationConfig = cur
    var flag = key === "enabled" ? "--enabled"
      : key === "on_complete" ? "--complete"
      : key === "on_blocked" ? "--blocked" : "--error"
    root.runBackend(["set-notifications", flag, newVal ? "true" : "false"], null)
  }
  function testNotification() {
    root.runBackend(["test-notification", "--event", "complete"], null)
  }
  function addMemory(text, isUser) {
    var clean = String(text || "").trim()
    if (!clean) return
    var tok = root.newStdinToken()
    var args = ["add-memory"]
    if (isUser) args.push("--user")
    args.push("--text-stdin"); args.push("--stdin-end"); args.push(tok)
    root.runBackend(args, function () { root.refresh() }, clean + "\n" + tok + "\n")
  }
  function deleteMemory(memId, isUser) {
    if (!memId) return
    var args = ["delete-memory"]
    if (isUser) args.push("--user")
    args.push(String(memId))
    root.runBackend(args, function () { root.refresh() })
  }

  // ── IPC verb helpers ──────────────────────────────────────────────────────
  function ipcOpen() {
    root.currentView = "chat"
    if (!root.opened) root.open()
    focusTimer.start()
    Qt.callLater(root.focusPrompt)
  }
  function ipcToggle() {
    root.toggle()
    if (root.opened) { root.currentView = "chat"; focusTimer.start(); Qt.callLater(root.focusPrompt) }
  }
  function ipcAsk(q, withSituation) {
    root.currentView = "chat"
    if (!root.opened) root.open()
    root.sendQuery(String(q || ""), { situation: withSituation === true })
  }
  function ipcSituation() {
    root.currentView = "chat"
    if (root.opened && root.situationContextEnabled) root.toggleSituationContext(false)
    else { root.toggleSituationContext(true); if (!root.opened) root.open() }
    focusTimer.start()
    Qt.callLater(root.focusPrompt)
  }
  function ipcScreenshot() {
    root.currentView = "chat"
    root.toggleScreenshot()
    if (!root.opened) root.open()
    focusTimer.start()
    Qt.callLater(root.focusPrompt)
  }

  Timer {
    id: focusTimer
    interval: 30
    repeat: false
    onTriggered: root.focusPrompt()
  }
  Timer {
    id: expiryTick
    interval: 30000
    repeat: true
    running: root.hasPendingPermissionCandidate
    onRunningChanged: if (running) root.nowTick = Date.now()
    onTriggered: root.nowTick = Date.now()
  }
  Timer {
    id: toastTimer
    interval: 6000
    repeat: false
    onTriggered: root.toastText = ""
  }
  Timer {
    id: askWatchdog
    repeat: false
    interval: Math.max(60000, (Number(root.rawStatus.request_timeout_seconds) || 600) * 1000 + 60000)
    running: askProc.running
    onTriggered: {
      askProc.signal(9)
      askProc.running = false
      root.rawStatus = Object.assign({}, root.rawStatus, { state: "idle", headline: "" })
      root.refresh()
    }
  }

  SequentialAnimation on pulseOpacity {
    running: root.rawStatus.state === "working" && (root.opened || root.showStatusInBar)
    loops: Animation.Infinite
    NumberAnimation { to: 0.35; duration: 700; easing.type: Easing.InOutQuad }
    NumberAnimation { to: 1.0; duration: 700; easing.type: Easing.InOutQuad }
  }

  onOpenedChanged: {
    if (opened) {
      root.currentView = "chat"
      root.refresh()
      root.toastText = ""
      focusTimer.start()
      Qt.callLater(function () { if (root.currentView === "chat" && promptInput) promptInput.forceActiveFocus() })
    } else {
      root.releasePromptFocus()
    }
  }
  onCurrentViewChanged: {
    if (currentView === "chat") { focusTimer.start(); Qt.callLater(root.focusPrompt) }
    else root.releasePromptFocus()
  }
  onIsProcessingChanged: {
    if (!root.isProcessing && root.opened && root.currentView === "chat") {
      focusTimer.start()
      Qt.callLater(root.focusPrompt)
    }
  }

  // ── File watchers (no polling processes) ──────────────────────────────────
  FileView {
    id: statusFileView
    path: root.bottyDataDir + "/status.json"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: {
      try {
        var d = JSON.parse(text() || "{}")
        if (d && d.ok) {
          root.rawStatus = Object.assign({}, root.rawStatus, d)
          if (d.sandbox_mode !== undefined) root.sandboxMode = d.sandbox_mode === true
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
        var raw = text() || ""
        if (raw.length > 4000000) return
        var d = JSON.parse(raw)
        if (d && Array.isArray(d.messages)) {
          var h = root.clampHistory(d)
          if (root.applyHistoryIfChanged(h))
            Qt.callLater(root.scrollChatToEnd)
        }
      } catch (e) {}
    }
  }

  // ── Generic one-shot backend runner ───────────────────────────────────────
  Component {
    id: runnerComp
    Process {
      id: runnerProc
      property string stdinPayload: ""
      property var doneCb: null
      property bool finished: false
      property int timeoutMs: 300000
      workingDirectory: root.pluginDir
      function finishRun(out) {
        if (runnerProc.finished) return
        runnerProc.finished = true
        var cb = runnerProc.doneCb
        runnerProc.doneCb = null
        Qt.callLater(function () { if (cb) cb(out); runnerProc.destroy() })
      }
      onStarted: {
        if (stdinPayload.length > 0) {
          runnerProc.write(stdinPayload)
          runnerProc.stdinPayload = ""
        }
      }
      stdout: StdioCollector {
        waitForEnd: false
        onTextChanged: {
          if (text.length > 4000000) {
            runnerProc.signal(9)
            runnerProc.running = false
            runnerProc.finishRun("")
          }
        }
        onStreamFinished: {
          runnerProc.finishRun(text || "")
        }
      }
      stderr: StdioCollector {
        waitForEnd: false
        onTextChanged: {
          if (text.length > 200000) {
            runnerProc.signal(9)
            runnerProc.running = false
            runnerProc.finishRun("")
          }
        }
      }
      property Timer watchdog: Timer {
        interval: runnerProc.timeoutMs
        running: runnerProc.running
        repeat: false
        onTriggered: {
          if (runnerProc.running) {
            runnerProc.signal(9)
            runnerProc.running = false
            runnerProc.finishRun("")
          }
        }
      }
    }
  }

  // Long-running ask process: streams result only at the end, owns stdin.
  Process {
    id: askProc
    stdinEnabled: true
    workingDirectory: root.pluginDir
    onStarted: {
      if (root.askPendingPayload.length > 0) {
        askProc.write(root.askPendingPayload)
        root.askPendingPayload = ""
      }
    }
    stdout: StdioCollector {
      waitForEnd: false
      onTextChanged: {
        if (text.length > 4000000) { askProc.signal(9); askProc.running = false }
      }
      onStreamFinished: {
        var data = null
        try { data = JSON.parse(text || "{}") } catch (e) {}
        root.onAskFinished(data)
      }
    }
    stderr: StdioCollector {
      waitForEnd: false
      onTextChanged: { if (text.length > 200000) { askProc.signal(9); askProc.running = false } }
    }
  }

  // ── IPC handlers ──────────────────────────────────────────────────────────
  IpcHandler {
    enabled: true
    target: root.ipcTarget
    function open(): void { root.ipcOpen() }
    function close(): void { root.close() }
    function toggle(): void { root.ipcToggle() }
    function refresh(): void { root.refresh() }
    function ask(query: string): void { root.ipcAsk(query, false) }
    function captureAndAsk(query: string): void { root.ipcAsk(query, true) }
    function situationContext(): void { root.ipcSituation() }
    function captureWindowContext(): void { root.ipcSituation() }
    function captureScreenshot(): void { root.ipcScreenshot() }
    function attach(path: string): void { root.attachFileNow(path) }
    function clear(): void { root.clearChat() }
  }
  IpcHandler {
    enabled: true
    target: "botty"
    function open(): void { root.ipcOpen() }
    function close(): void { root.close() }
    function toggle(): void { root.ipcToggle() }
    function refresh(): void { root.refresh() }
    function ask(query: string): void { root.ipcAsk(query, false) }
    function captureAndAsk(query: string): void { root.ipcAsk(query, true) }
    function situationContext(): void { root.ipcSituation() }
    function captureWindowContext(): void { root.ipcSituation() }
    function captureScreenshot(): void { root.ipcScreenshot() }
    function attach(path: string): void { root.attachFileNow(path) }
    function clear(): void { root.clearChat() }
  }

  // ── Bar widget ────────────────────────────────────────────────────────────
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

    onPressed: function (buttonCode) {
      if (buttonCode === Qt.RightButton) {
        if (root.situationContextEnabled) root.toggleSituationContext(false)
        else root.toggleSituationContext(true)
        root.ipcOpen()
      } else {
        root.toggle()
      }
    }

    Rectangle {
      id: iconDot
      visible: root.showStatusInBar && (root.pendingPermissionId !== ""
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

  Item {
    id: dataButton
    anchors.fill: parent
    visible: root.barShowsText

    function triggerPress(buttonCode) {
      if (root.bar) root.bar.hideTooltip(dataButton)
      if (buttonCode === Qt.RightButton) {
        if (root.situationContextEnabled) root.toggleSituationContext(false)
        else root.toggleSituationContext(true)
        root.ipcOpen()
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
        visible: root.showStatusInBar && (root.pendingPermissionId !== ""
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
      onClicked: function (mouse) { dataButton.triggerPress(mouse.button) }
      onContainsMouseChanged: {
        if (!root.bar) return
        if (containsMouse) root.bar.showTooltip(dataButton,
          Model.getTooltipText(root.rawStatus, root.pendingPermissionId !== ""))
        else root.bar.hideTooltip(dataButton)
      }
      Component.onCompleted: if (root.bar && root.bar.registerClickTarget) root.bar.registerClickTarget(dataButton)
      Component.onDestruction: if (root.bar && root.bar.unregisterClickTarget) root.bar.unregisterClickTarget(dataButton)
    }
  }

  // ── Popup ─────────────────────────────────────────────────────────────────
  KeyboardPanel {
    id: popup
    anchorItem: root.barShowsText ? dataButton : button
    bar: root.bar
    owner: root
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: Style.space(560)
    contentHeight: Math.min(Style.space(660), popup.availableCardHeight > 0 ? popup.availableCardHeight : Style.space(780))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: (root.opened && root.currentView === "chat" && promptInput && promptInput.activeFocus)
        || (root.opened && root.currentView === "memories" && memoriesLoader.item && memoriesLoader.item.activeInputFocus)
        || (root.opened && root.currentView === "settings" && settingsLoader.item && settingsLoader.item.dropdownOpen)
      onMoveRequested: function (dx, dy) { if (root.currentView === "chat" && dy !== 0) root.scrollChat(dy > 0 ? 1 : -1) }
      onCloseRequested: root.close()
      onTextKey: function (t) {
        if (!root.opened) return
        if (root.currentView === "chat" && promptInput) {
          root.focusPrompt()
          promptInput.insert(promptInput.cursorPosition, t)
        } else if (root.currentView === "memories" && memoriesLoader.item) {
          memoriesLoader.item.typeKey(t)
        }
      }

      ColumnLayout {
        anchors.fill: parent
        anchors.margins: Style.space(6)
        spacing: Style.space(8)

        // ── Header ──────────────────────────────────────────────────────────
        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(10)

          BorderSurface {
            implicitWidth: Style.space(36)
            implicitHeight: Style.space(36)
            radius: Style.space(18)
            color: root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.15)
            borderSpec: Border.controlSpec("normal", root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.4), root.accent)
            Text {
              anchors.centerIn: parent
              textFormat: Text.PlainText
              text: Model.statusIcon(root.rawStatus.state)
              color: Model.statusColor(root.rawStatus.state, root.foreground, root.accent, root.urgent, root.warning)
              font.family: root.fontFamily
              font.pixelSize: Style.space(18)
              opacity: root.rawStatus.state === "working" ? root.pulseOpacity : 1.0
            }
          }

          ColumnLayout {
            Layout.fillWidth: true
            spacing: 1
            RowLayout {
              spacing: Style.space(6)
              Text {
                text: "Botty"
                textFormat: Text.PlainText
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
              }
              Rectangle {
                radius: Style.space(4)
                color: root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.2)
                border.width: 1
                border.color: root.alpha(Model.statusColor(root.rawStatus.state, root.accent, root.accent, root.urgent, root.warning), 0.5)
                implicitWidth: statusText.implicitWidth + Style.space(8)
                implicitHeight: statusText.implicitHeight + Style.space(3)
                Text {
                  id: statusText
                  anchors.centerIn: parent
                  text: Model.statusBadgeText(root.rawStatus.state,
                            root.pendingPermissionId !== "" ? "Permission Required" : "")
                  textFormat: Text.PlainText
                  color: Model.statusColor(root.rawStatus.state, root.foreground, root.accent, root.urgent, root.warning)
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(9)
                  font.bold: true
                }
              }
            }
            Text {
              text: root.engineSummary()
              textFormat: Text.PlainText
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              Layout.fillWidth: true
            }
          }

          RowLayout {
            spacing: Style.space(2)
            Button {
              iconText: "󰭹"
              tooltipText: "Chat"
              selected: root.currentView === "chat"
              implicitWidth: Style.space(30)
              implicitHeight: Style.space(30)
              onClicked: root.currentView = "chat"
            }
            Button {
              iconText: "󰋚"
              tooltipText: "Memories & Skills"
              selected: root.currentView === "memories"
              implicitWidth: Style.space(30)
              implicitHeight: Style.space(30)
              onClicked: { root.currentView = "memories"; root.refresh() }
            }
            Button {
              iconText: "󰒓"
              tooltipText: "Settings"
              selected: root.currentView === "settings"
              implicitWidth: Style.space(30)
              implicitHeight: Style.space(30)
              onClicked: { root.currentView = "settings"; root.refresh() }
            }
            Rectangle {
              Layout.alignment: Qt.AlignVCenter
              Layout.leftMargin: Style.space(4)
              Layout.rightMargin: Style.space(4)
              Layout.preferredWidth: 1
              Layout.preferredHeight: Style.space(14)
              color: root.alpha(root.foreground, 0.14)
            }
            Button {
              id: clearChatBtn
              iconText: "󰆴"
              tooltipText: "Clear chat"
              enabled: root.currentView === "chat" && !root.isProcessing
              opacity: enabled ? 1.0 : 0.35
              Behavior on opacity { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }
              implicitWidth: Style.space(30)
              implicitHeight: Style.space(30)
              onClicked: root.clearChat()
            }
            Button {
              iconText: "󰅖"
              tooltipText: "Close"
              implicitWidth: Style.space(30)
              implicitHeight: Style.space(30)
              onClicked: root.close()
            }
          }
        }

        Rectangle {
          Layout.fillWidth: true
          height: 1
          color: root.alpha(root.foreground, 0.10)
        }

        Item {
          id: viewHost
          Layout.fillWidth: true
          Layout.fillHeight: true

          // ── CHAT ──────────────────────────────────────────────────────────
          Item {
            id: chatViewItem
            anchors.fill: parent
            visible: root.currentView === "chat"

            MouseArea {
              anchors.fill: parent
              z: -1
              onClicked: root.focusPrompt()
            }

            ColumnLayout {
              anchors.fill: parent
              spacing: Style.space(6)

              Flickable {
                id: chatFlick
                Layout.fillWidth: true
                Layout.fillHeight: true
                contentWidth: width
                contentHeight: chatCol.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: ThemedScrollBar {
                  policy: ScrollBar.AsNeeded
                  active: true
                  anchors.right: parent.right
                  anchors.rightMargin: -Style.space(4)
                }

                Column {
                  id: chatCol
                  width: chatFlick.width - Style.space(12)
                  spacing: Style.space(14)

                  RowLayout {
                    visible: root.hiddenMessageCount() > 0
                    width: parent.width
                    spacing: Style.space(6)
                    Text {
                      textFormat: Text.PlainText
                      text: root.hiddenMessageCount() + " older messages"
                      color: root.muted
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }
                    Button {
                      text: "Show older"
                      implicitHeight: Style.space(22)
                      fontSize: Style.space(10)
                      onClicked: root.chatWindow += 40
                    }
                    Item { Layout.fillWidth: true }
                  }

                  Repeater {
                    model: root.chatVisibleMessages()
                    delegate: Item {
                      id: msgDelegate
                      readonly property bool isUser: modelData.role === "user"
                      readonly property string bodyText: isUser
                        ? String(modelData.content || "")
                        : Model.stripReasoning(String(modelData.content || ""))
                      readonly property real maxBubbleWidth: chatCol.width * 0.78
                      readonly property real bubbleWidth: Math.min(maxBubbleWidth,
                        Math.max(Style.space(56), Math.ceil(measureText.implicitWidth) + Style.space(24)))
                      width: chatCol.width
                      height: msgCol.implicitHeight + (approvalLoader.active && approvalLoader.item ? approvalLoader.item.height + Style.space(4) : 0)

                      // Natural single-line width hint for the user bubble only;
                      // assistant turns stay flat and full-width for readable prose.
                      Text {
                        id: measureText
                        visible: false
                        text: msgDelegate.isUser
                          ? (msgDelegate.bodyText.length > 600
                            ? msgDelegate.bodyText.slice(0, 600)
                            : msgDelegate.bodyText)
                          : ""
                        textFormat: Text.PlainText
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.body
                        wrapMode: Text.NoWrap
                      }

                      Column {
                        id: msgCol
                        width: parent.width
                        spacing: Style.space(4)

                        RowLayout {
                          width: parent.width
                          spacing: Style.space(6)

                          Item { visible: msgDelegate.isUser; Layout.fillWidth: true }
                          Text {
                            textFormat: Text.PlainText
                            text: msgDelegate.isUser ? "You" : "Botty"
                            color: root.alpha(root.foreground, 0.72)
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            font.bold: true
                          }
                          Text {
                            textFormat: Text.PlainText
                            text: Model.formatTime(modelData.timestamp || 0)
                            color: root.alpha(root.foreground, 0.58)
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(9)
                          }
                          Item { visible: !msgDelegate.isUser; Layout.fillWidth: true }
                          Button {
                            visible: !msgDelegate.isUser && msgDelegate.bodyText.length > 0
                            iconText: "󰆏"
                            tooltipText: "Copy answer"
                            implicitWidth: Style.space(22)
                            implicitHeight: Style.space(22)
                            fontSize: Style.space(9)
                            onClicked: root.copyText(msgDelegate.bodyText)
                          }
                        }

                        // User turn: right-aligned tinted bubble, width fitted to content.
                        Item {
                          visible: msgDelegate.isUser && msgDelegate.bodyText.length > 0
                          width: parent.width
                          height: visible ? userBubble.implicitHeight : 0

                          BorderSurface {
                            id: userBubble
                            anchors.right: parent.right
                            width: msgDelegate.bubbleWidth
                            radius: Style.space(12)
                            color: root.alpha(root.accent, 0.14)
                            implicitHeight: userEdit.implicitHeight + Style.space(18)
                            height: implicitHeight
                            TextEdit {
                              id: userEdit
                              x: Style.space(12)
                              y: Style.space(9)
                              width: parent.width - Style.space(24)
                              height: implicitHeight
                              text: msgDelegate.bodyText
                              textFormat: TextEdit.PlainText
                              wrapMode: TextEdit.Wrap
                              readOnly: true
                              selectByMouse: true
                              mouseSelectionMode: TextEdit.SelectCharacters
                              cursorVisible: false
                              activeFocusOnPress: false
                              color: root.foreground
                              font.family: root.fontFamily
                              font.pixelSize: Style.font.body
                              selectionColor: root.alpha(root.accent, 0.4)
                              selectedTextColor: root.foreground
                            }
                          }
                        }

                        // Assistant turn: left-aligned flat prose, no card chrome.
                        TextEdit {
                          id: answerEdit
                          visible: !msgDelegate.isUser && msgDelegate.bodyText.length > 0
                          width: parent.width
                          height: implicitHeight
                          text: msgDelegate.bodyText
                          textFormat: TextEdit.PlainText
                          wrapMode: TextEdit.Wrap
                          readOnly: true
                          selectByMouse: true
                          mouseSelectionMode: TextEdit.SelectCharacters
                          cursorVisible: false
                          activeFocusOnPress: false
                          color: root.foreground
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.body
                          selectionColor: root.alpha(root.accent, 0.4)
                          selectedTextColor: root.foreground
                        }
                      }

                      // Sandbox approval card (lazy: only instantiated for request turns)
                      Loader {
                        id: approvalLoader
                        active: modelData.sandbox_request === true
                        y: msgCol.implicitHeight + Style.space(4)
                        width: Math.min(msgDelegate.width, Style.space(460))
                        sourceComponent: Component {
                          BorderSurface {
                            id: approvalCard
                            width: approvalLoader.width
                            radius: Style.space(10)
                            color: root.alpha(root.warning, 0.08)
                            borderSpec: Border.controlSpec("normal", root.warning, root.accent)
                            implicitHeight: approvalCol.implicitHeight + Style.space(16)
                            height: implicitHeight

                            ColumnLayout {
                              id: approvalCol
                              anchors.left: parent.left
                              anchors.right: parent.right
                              anchors.top: parent.top
                              anchors.margins: Style.space(8)
                              spacing: Style.space(5)

                              Text {
                                textFormat: Text.PlainText
                                text: (modelData.sandbox_mode === true)
                                  ? "Sandbox write permission requested"
                                  : (modelData.sandbox_mode === false)
                                    ? "Write permission requested"
                                    : "Permission requested"
                                color: root.warning
                                font.family: root.fontFamily
                                font.pixelSize: Style.font.body
                                font.bold: true
                                Layout.fillWidth: true
                              }
                              Text {
                                visible: modelData.sandbox_profile === "botty"
                                  || modelData.sandbox_profile === "default"
                                textFormat: Text.PlainText
                                text: "Hermes profile: " + (modelData.sandbox_profile || "")
                                  + " — approval runs only on this profile."
                                wrapMode: Text.Wrap
                                color: root.dim
                                font.family: root.fontFamily
                                font.pixelSize: Style.space(10)
                                Layout.fillWidth: true
                              }
                              Text {
                                visible: !!modelData.sandbox_scope
                                text: modelData.sandbox_scope || ""
                                textFormat: Text.PlainText
                                wrapMode: Text.Wrap
                                color: root.foreground
                                font.family: root.fontFamily
                                font.pixelSize: Style.space(10)
                                Layout.fillWidth: true
                              }
                              Text {
                                text: ((modelData.sandbox_mode === true)
                                  ? "Writes are blocked while Sandbox Mode is active. "
                                  : (modelData.sandbox_mode === false)
                                    ? "Sandbox Mode is off; the engine's own gate refused this write. "
                                    : "This card does not record which sandbox mode was in force. ")
                                  + "Approving starts ONE unrestricted run scoped only by the proposal above. Verify every path and command yourself."
                                textFormat: Text.PlainText
                                wrapMode: Text.Wrap
                                color: root.foreground
                                font.family: root.fontFamily
                                font.pixelSize: Style.space(10)
                                Layout.fillWidth: true
                              }
                              RowLayout {
                                Layout.fillWidth: true
                                spacing: Style.space(6)

                                Button {
                                  visible: root.cardIsApprovable(modelData)
                                  iconText: "󰄬"
                                  text: (modelData.sandbox_mode === true) ? "Approve & bypass sandbox" : "Approve & run once"
                                  selected: true
                                  implicitHeight: Style.space(28)
                                  fontSize: Style.space(10)
                                  enabled: !root.isProcessing
                                  onClicked: root.approveSandboxBypass(String(modelData.id || ""))
                                }
                                Button {
                                  visible: !modelData.sandbox_approved_at && !modelData.sandbox_denied_at
                                  iconText: "󰅖"
                                  text: (modelData.sandbox_mode === true) ? "Deny (keep sandboxed)" : "Deny"
                                  implicitHeight: Style.space(28)
                                  fontSize: Style.space(10)
                                  enabled: !root.isProcessing
                                  onClicked: root.denySandboxRequest(String(modelData.id || ""))
                                }
                                Item { Layout.fillWidth: true }
                              }
                              Text {
                                visible: !!modelData.sandbox_denied_at
                                text: "Denied — re-run the task for a fresh card."
                                textFormat: Text.PlainText
                                wrapMode: Text.Wrap
                                color: root.dim
                                font.family: root.fontFamily
                                font.pixelSize: Style.space(10)
                                Layout.fillWidth: true
                              }
                              Text {
                                visible: !!modelData.sandbox_approved_at
                                text: "Approval already used — re-run the task for a fresh card."
                                textFormat: Text.PlainText
                                wrapMode: Text.Wrap
                                color: root.dim
                                font.family: root.fontFamily
                                font.pixelSize: Style.space(10)
                                Layout.fillWidth: true
                              }
                              Text {
                                visible: !!modelData.sandbox_request && !modelData.sandbox_approved_at
                                  && !modelData.sandbox_denied_at && !root.cardIsApprovable(modelData)
                                text: "This card cannot be approved (incomplete or older than 30 minutes). Re-run the task sandboxed for a fresh card."
                                textFormat: Text.PlainText
                                wrapMode: Text.Wrap
                                color: root.warning
                                font.family: root.fontFamily
                                font.pixelSize: Style.space(10)
                                Layout.fillWidth: true
                              }
                            }
                          }
                        }
                      }
                    }
                  }

                  RowLayout {
                    visible: root.isProcessing
                    width: parent.width
                    spacing: Style.space(6)
                    Text {
                      textFormat: Text.PlainText
                      text: "󰑐"
                      color: root.accent
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(12)
                      opacity: root.pulseOpacity
                    }
                    Text {
                      textFormat: Text.PlainText
                      text: root.rawStatus.headline || "Thinking…"
                      color: root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                    }
                  }
                }
              }

              // Error / toast banner
              BorderSurface {
                visible: root.toastText.length > 0
                  || (root.rawStatus.state === "error" && String(root.rawStatus.last_error || "").length > 0)
                Layout.fillWidth: true
                radius: Style.space(6)
                color: root.alpha(root.urgent, 0.08)
                borderSpec: Border.controlSpec("normal", root.urgent, root.accent)
                implicitHeight: bannerText.implicitHeight + Style.space(10)
                Text {
                  id: bannerText
                  x: Style.space(6)
                  y: Style.space(5)
                  width: parent.width - Style.space(12)
                  text: root.toastText.length > 0 ? root.toastText : String(root.rawStatus.last_error || "")
                  textFormat: Text.PlainText
                  wrapMode: Text.Wrap
                  color: root.urgent
                  font.family: root.fontFamily
                  font.pixelSize: Style.space(10)
                }
              }

              // ── Composer: floating card, multiline input, action bar ────────
              Rectangle {
                id: promptInputContainer
                Layout.fillWidth: true
                Layout.leftMargin: Style.space(10)
                Layout.rightMargin: Style.space(10)
                Layout.bottomMargin: Style.space(10)
                radius: Math.max(Style.space(14), Style.cornerRadius)
                color: promptInput.activeFocus ? root.composerFocusSurface
                  : composerHover.hovered ? ActiveMark.mix(root.panelSurface, root.foreground, 0.05)
                  : root.composerSurface
                border.width: 1
                border.color: promptInput.activeFocus ? root.alpha(root.accent, 0.72)
                  : composerHover.hovered ? root.alpha(root.foreground, 0.24)
                  : root.alpha(root.foreground, 0.14)
                implicitHeight: composerBody.implicitHeight + Style.space(12) + Style.space(10)
                Behavior on color { ColorAnimation { duration: Style.duration(120) } }
                Behavior on border.color { ColorAnimation { duration: Style.duration(120) } }

                HoverHandler { id: composerHover }

                ColumnLayout {
                  id: composerBody
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.leftMargin: Style.space(14)
                  anchors.rightMargin: Style.space(14)
                  anchors.topMargin: Style.space(12)
                  spacing: Style.space(8)

                  // Zone 1: active attachment / screen / situation context pills
                  RowLayout {
                    id: activePills
                    readonly property int activeCount: (root.attachedFilePath.length > 0 ? 1 : 0)
                      + (root.screenContextEnabled ? 1 : 0)
                      + (root.situationContextEnabled ? 1 : 0)
                    readonly property real pillMaxWidth: Math.max(Style.space(96),
                      (composerBody.width - Style.space(6) * Math.max(0, activeCount - 1)) / Math.max(1, activeCount))
                    visible: activeCount > 0
                    Layout.fillWidth: true
                    // Nested RowLayouts otherwise cap their width at their
                    // implicit content width instead of spanning the card.
                    Layout.maximumWidth: 100000
                    spacing: Style.space(6)

                    Rectangle {
                      id: filePill
                      visible: root.attachedFilePath.length > 0
                      Layout.preferredHeight: Style.space(24)
                      Layout.preferredWidth: Math.min(Style.space(8) + filePillIcon.implicitWidth
                        + Style.space(4) + Math.ceil(filePillMetrics.advanceWidth) + Style.space(4)
                        + Style.space(4) + filePillClose.implicitWidth + Style.space(4),
                        activePills.pillMaxWidth)
                      Layout.maximumWidth: activePills.pillMaxWidth
                      radius: Style.space(8)
                      color: root.alpha(root.accent, 0.12)
                      border.width: 1
                      border.color: root.alpha(root.accent, 0.28)

                      TextMetrics {
                        id: filePillMetrics
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        text: (root.attachedFileName || "attachment")
                          + (root.attachedFileSize ? " · " + root.attachedFileSize : "")
                      }

                      RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: Style.space(8)
                        anchors.rightMargin: Style.space(4)
                        spacing: Style.space(4)

                        Text {
                          id: filePillIcon
                          Layout.alignment: Qt.AlignVCenter
                          textFormat: Text.PlainText
                          text: root.attachedFileIsImage ? "󰋩" : "󰈙"
                          color: root.activePillInk
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.body
                        }
                        Text {
                          Layout.alignment: Qt.AlignVCenter
                          Layout.fillWidth: true
                          Layout.minimumWidth: 0
                          textFormat: Text.PlainText
                          text: (root.attachedFileName || "attachment")
                            + (root.attachedFileSize ? " · " + root.attachedFileSize : "")
                          color: root.activePillInk
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.caption
                          elide: Text.ElideRight
                        }
                        Button {
                          id: filePillClose
                          Layout.alignment: Qt.AlignVCenter
                          implicitWidth: Style.space(16)
                          implicitHeight: Style.space(16)
                          horizontalPadding: 0
                          verticalPadding: 0
                          radius: Style.space(8)
                          iconText: "󰅖"
                          iconSize: Style.space(9)
                          tooltipText: "Remove attachment"
                          foreground: root.activePillInk
                          onClicked: {
                            root.attachedFilePath = ""
                            root.attachedFileName = ""
                            root.attachedFileSize = ""
                            root.attachedFileIsImage = false
                          }
                        }
                      }
                    }

                    Rectangle {
                      id: screenPill
                      visible: root.screenContextEnabled
                      Layout.preferredHeight: Style.space(24)
                      Layout.preferredWidth: Math.min(Style.space(8) + screenPillIcon.implicitWidth
                        + Style.space(4) + Math.ceil(screenPillMetrics.advanceWidth) + Style.space(4)
                        + Style.space(4) + screenPillClose.implicitWidth + Style.space(4),
                        activePills.pillMaxWidth)
                      Layout.maximumWidth: activePills.pillMaxWidth
                      radius: Style.space(8)
                      color: root.alpha(root.accent, 0.12)
                      border.width: 1
                      border.color: root.alpha(root.accent, 0.28)

                      TextMetrics {
                        id: screenPillMetrics
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        text: "Screen"
                      }

                      RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: Style.space(8)
                        anchors.rightMargin: Style.space(4)
                        spacing: Style.space(4)

                        Text {
                          id: screenPillIcon
                          Layout.alignment: Qt.AlignVCenter
                          textFormat: Text.PlainText
                          text: "󰄀"
                          color: root.activePillInk
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.body
                        }
                        Text {
                          Layout.alignment: Qt.AlignVCenter
                          Layout.fillWidth: true
                          Layout.minimumWidth: 0
                          textFormat: Text.PlainText
                          text: "Screen"
                          color: root.activePillInk
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.caption
                          elide: Text.ElideRight
                        }
                        Button {
                          id: screenPillClose
                          Layout.alignment: Qt.AlignVCenter
                          implicitWidth: Style.space(16)
                          implicitHeight: Style.space(16)
                          horizontalPadding: 0
                          verticalPadding: 0
                          radius: Style.space(8)
                          iconText: "󰅖"
                          iconSize: Style.space(9)
                          tooltipText: "Remove screenshot"
                          foreground: root.activePillInk
                          onClicked: root.screenContextEnabled = false
                        }
                      }
                    }

                    Rectangle {
                      id: contextPill
                      visible: root.situationContextEnabled
                      Layout.preferredHeight: Style.space(24)
                      Layout.preferredWidth: Math.min(Style.space(8) + contextPillIcon.implicitWidth
                        + Style.space(4) + Math.ceil(contextPillMetrics.advanceWidth) + Style.space(4)
                        + Style.space(4) + contextPillClose.implicitWidth + Style.space(4),
                        activePills.pillMaxWidth)
                      Layout.maximumWidth: activePills.pillMaxWidth
                      radius: Style.space(8)
                      color: root.alpha(root.accent, 0.12)
                      border.width: 1
                      border.color: root.alpha(root.accent, 0.28)

                      TextMetrics {
                        id: contextPillMetrics
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        text: root.situationData
                          ? Model.formatSituationSummary(root.situationData).title
                          : "Capturing context…"
                      }

                      RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: Style.space(8)
                        anchors.rightMargin: Style.space(4)
                        spacing: Style.space(4)

                        Text {
                          id: contextPillIcon
                          Layout.alignment: Qt.AlignVCenter
                          textFormat: Text.PlainText
                          text: "󰅩"
                          color: root.activePillInk
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.body
                        }
                        Text {
                          Layout.alignment: Qt.AlignVCenter
                          Layout.fillWidth: true
                          Layout.minimumWidth: 0
                          textFormat: Text.PlainText
                          text: root.situationData
                            ? Model.formatSituationSummary(root.situationData).title
                            : "Capturing context…"
                          color: root.activePillInk
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.caption
                          elide: Text.ElideRight
                        }
                        Button {
                          id: contextPillClose
                          Layout.alignment: Qt.AlignVCenter
                          implicitWidth: Style.space(16)
                          implicitHeight: Style.space(16)
                          horizontalPadding: 0
                          verticalPadding: 0
                          radius: Style.space(8)
                          iconText: "󰅖"
                          iconSize: Style.space(9)
                          tooltipText: "Remove context"
                          foreground: root.activePillInk
                          onClicked: root.toggleSituationContext(false)
                        }
                      }
                    }

                    Item { Layout.fillWidth: true }
                  }

                  // Zone 2: multiline input, auto-growing 1..4 lines then scrolling
                  Item {
                    id: inputBox
                    Layout.fillWidth: true
                    Layout.preferredHeight: Math.min(Style.space(96), Math.max(Style.space(24), promptInput.contentHeight))

                    Flickable {
                      id: promptFlick
                      anchors.fill: parent
                      contentWidth: width
                      contentHeight: promptInput.height
                      clip: true
                      boundsBehavior: Flickable.StopAtBounds
                      interactive: contentHeight > height
                      flickableDirection: Flickable.VerticalFlick

                      function keepCursorVisible() {
                        if (contentHeight <= height) { contentY = 0; return }
                        var top = promptInput.cursorRectangle.y
                        var bottom = top + promptInput.cursorRectangle.height
                        if (top < contentY) contentY = Math.max(0, top - 2)
                        else if (bottom > contentY + height) contentY = Math.min(contentHeight - height, bottom - height + 2)
                      }

                      TextEdit {
                        id: promptInput
                        width: promptFlick.width
                        height: Math.max(Style.space(24), contentHeight)
                        textFormat: TextEdit.PlainText
                        wrapMode: TextEdit.Wrap
                        selectByMouse: true
                        mouseSelectionMode: TextEdit.SelectCharacters
                        color: root.foreground
                        selectionColor: Style.selectionFillFor(root.foreground, root.accent)
                        selectedTextColor: root.foreground
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.body + 1
                        leftPadding: 0
                        rightPadding: 0
                        topPadding: 0
                        bottomPadding: 0
                        onTextChanged: root.promptText = text
                        onCursorRectangleChanged: Qt.callLater(promptFlick.keepCursorVisible)

                        Keys.onPressed: function (event) {
                          if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                            if (event.modifiers & Qt.ShiftModifier) {
                              promptInput.insert(promptInput.cursorPosition, "\n")
                            } else if (!root.isProcessing && root.canSend) {
                              root.sendQuery(promptInput.text, { screen: root.screenContextEnabled, situation: root.situationContextEnabled })
                            }
                            event.accepted = true
                          } else if (event.key === Qt.Key_Escape) {
                            root.close()
                            event.accepted = true
                          } else if (event.key === Qt.Key_PageUp) {
                            root.scrollChat(-4)
                            event.accepted = true
                          } else if (event.key === Qt.Key_PageDown) {
                            root.scrollChat(4)
                            event.accepted = true
                          }
                        }
                      }
                    }

                    Text {
                      visible: promptInput.text.length === 0
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.top: parent.top
                      textFormat: Text.PlainText
                      text: root.isProcessing ? "Botty is thinking…"
                        : root.screenContextEnabled ? "Ask about the screen…"
                        : "Ask Botty…"
                      color: root.quietLabelInk
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body + 1
                      elide: Text.ElideRight
                    }
                  }

                  // Zone 3: borderless bottom action bar
                  RowLayout {
                    id: composerToolbar
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.space(30)
                    spacing: Style.space(4)
                    opacity: root.isProcessing ? 0.45 : 1.0
                    Behavior on opacity { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }

                    Button {
                      id: attachBtn
                      Layout.alignment: Qt.AlignVCenter
                      Layout.preferredWidth: Style.space(28)
                      Layout.preferredHeight: Style.space(28)
                      implicitWidth: Style.space(28)
                      implicitHeight: Style.space(28)
                      radius: Style.space(8)
                      horizontalPadding: 0
                      verticalPadding: 0
                      iconText: "󰁦"
                      iconSize: Style.font.icon
                      tooltipText: "Attach file (right-click: clipboard image)"
                      enabled: !root.isProcessing
                      readonly property bool attached: root.attachedFilePath.length > 0
                      foreground: attached ? root.activePillInk : (attachBtn.hot ? root.foreground : root.quietIconInk)
                      color: attached ? root.alpha(root.accent, attachBtn.hot ? 0.22 : 0.15)
                        : attachBtn.hot ? root.alpha(root.foreground, 0.06) : "transparent"
                      borderSpec: Border.flat(attached ? root.alpha(root.accent, 0.42) : "transparent", attached ? 1 : 0)
                      onClicked: root.pickFile()
                      onRightClicked: root.attachClipboardImage()
                    }

                    Button {
                      id: screenshotBtn
                      Layout.alignment: Qt.AlignVCenter
                      Layout.preferredWidth: Style.space(28)
                      Layout.preferredHeight: Style.space(28)
                      implicitWidth: Style.space(28)
                      implicitHeight: Style.space(28)
                      radius: Style.space(8)
                      horizontalPadding: 0
                      verticalPadding: 0
                      iconText: "󰄀"
                      iconSize: Style.font.icon
                      tooltipText: "Include screenshot"
                      enabled: !root.isProcessing
                      readonly property bool shot: root.screenContextEnabled
                      foreground: shot ? root.activePillInk : (screenshotBtn.hot ? root.foreground : root.quietIconInk)
                      color: shot ? root.alpha(root.accent, screenshotBtn.hot ? 0.22 : 0.15)
                        : screenshotBtn.hot ? root.alpha(root.foreground, 0.06) : "transparent"
                      borderSpec: Border.flat(shot ? root.alpha(root.accent, 0.42) : "transparent", shot ? 1 : 0)
                      onClicked: root.toggleScreenshot()
                    }

                    Rectangle {
                      Layout.alignment: Qt.AlignVCenter
                      Layout.leftMargin: Style.space(2)
                      Layout.rightMargin: Style.space(2)
                      Layout.preferredWidth: 1
                      Layout.preferredHeight: Style.space(14)
                      color: root.alpha(root.foreground, 0.14)
                    }

                    Button {
                      id: contextBtn
                      Layout.alignment: Qt.AlignVCenter
                      implicitHeight: Style.space(26)
                      radius: Style.space(13)
                      horizontalPadding: Style.space(9)
                      verticalPadding: 0
                      iconText: "󰅩"
                      iconSize: Style.font.iconSmall
                      text: "Context"
                      fontSize: Style.font.bodySmall
                      tooltipText: "Include active window and workspace context"
                      enabled: !root.isProcessing
                      readonly property bool situationOn: root.situationContextEnabled
                      foreground: situationOn ? root.activePillInk : (contextBtn.hot ? root.foreground : root.quietLabelInk)
                      color: situationOn ? root.alpha(root.accent, contextBtn.hot ? 0.22 : 0.15)
                        : contextBtn.hot ? root.alpha(root.foreground, 0.06) : "transparent"
                      borderSpec: Border.flat(situationOn ? root.alpha(root.accent, 0.42) : "transparent", situationOn ? 1 : 0)
                      onClicked: root.toggleSituationContext()
                    }

                    Button {
                      id: sandboxBtn
                      Layout.alignment: Qt.AlignVCenter
                      implicitHeight: Style.space(26)
                      radius: Style.space(13)
                      horizontalPadding: Style.space(9)
                      verticalPadding: 0
                      iconText: root.sandboxMode ? "󰒃" : "󰒄"
                      iconSize: Style.font.iconSmall
                      text: "Sandbox"
                      fontSize: Style.font.bodySmall
                      tooltipText: "Sandbox mode: on/off"
                      enabled: !root.isProcessing
                      readonly property bool sandboxOn: root.sandboxMode
                      foreground: sandboxOn ? root.activePillInk : (sandboxBtn.hot ? root.foreground : root.quietLabelInk)
                      color: sandboxOn ? root.alpha(root.accent, sandboxBtn.hot ? 0.22 : 0.15)
                        : sandboxBtn.hot ? root.alpha(root.foreground, 0.06) : "transparent"
                      borderSpec: Border.flat(sandboxOn ? root.alpha(root.accent, 0.42) : "transparent", sandboxOn ? 1 : 0)
                      onClicked: root.toggleSandboxMode()
                    }

                    Item { Layout.fillWidth: true }

                    Rectangle {
                      id: sendBtn
                      Layout.alignment: Qt.AlignVCenter
                      Layout.preferredWidth: Style.space(30)
                      Layout.preferredHeight: Style.space(30)
                      implicitWidth: Style.space(30)
                      implicitHeight: Style.space(30)
                      radius: Style.space(15)
                      color: root.canSend ? root.accent : root.alpha(root.foreground, 0.08)
                      scale: sendMouse.pressed && root.canSend ? 0.94 : 1.0
                      enabled: root.canSend
                      Behavior on color { ColorAnimation { duration: Style.duration(100) } }
                      Behavior on scale { NumberAnimation { duration: Style.duration(100); easing.type: Easing.OutCubic } }

                      Text {
                        anchors.centerIn: parent
                        textFormat: Text.PlainText
                        text: root.isProcessing ? "󰑐" : "↑"
                        color: root.canSend ? root.sendInk : root.quietIconInk
                        font.family: root.fontFamily
                        font.pixelSize: root.isProcessing ? Style.font.icon : Style.font.title
                        font.bold: !root.isProcessing
                        opacity: root.isProcessing ? root.pulseOpacity : 1.0
                        Behavior on color { ColorAnimation { duration: Style.duration(100) } }
                      }

                      MouseArea {
                        id: sendMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        enabled: sendBtn.enabled
                        cursorShape: sendBtn.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                        onClicked: {
                          if (root.canSend)
                            root.sendQuery(promptInput.text, { screen: root.screenContextEnabled, situation: root.situationContextEnabled })
                        }
                      }

                      ToolTip {
                        visible: sendMouse.containsMouse && sendBtn.enabled
                        text: "Send (Enter · Shift+Enter for newline)"
                        delay: 400
                        padding: 0
                        background: BorderSurface {
                          color: Commons.Color.tooltip.background
                          borderSpec: Border.flat(Commons.Color.tooltip.border, 1)
                          radius: Style.space(6)
                        }
                        contentItem: Text {
                          textFormat: Text.PlainText
                          text: "Send (Enter · Shift+Enter for newline)"
                          color: Commons.Color.tooltip.text
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.bodySmall
                          leftPadding: Style.space(8)
                          rightPadding: Style.space(8)
                          topPadding: Style.space(4)
                          bottomPadding: Style.space(4)
                        }
                      }
                    }
                  }
                }
              }
            }
          }

          // ── MEMORIES (lazy) ───────────────────────────────────────────────
          Loader {
            id: memoriesLoader
            anchors.fill: parent
            active: root.currentView === "memories"
            sourceComponent: memoriesComponent
          }
          Component {
            id: memoriesComponent
            Item {
              id: memoriesRoot
              property bool userFact: false
              readonly property bool activeInputFocus: memInput.activeFocus
              function typeKey(t) {
                memInput.forceActiveFocus()
                memInput.insert(memInput.cursorPosition, t)
              }
              anchors.fill: parent

              ColumnLayout {
                anchors.fill: parent
                spacing: Style.space(8)

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(6)

                  TextField {
                    id: memInput
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.space(30)
                    placeholderText: "Add a memory…"
                    placeholderTextColor: Qt.darker(root.foreground, 1.6)
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    selectionColor: Style.selectionFillFor(root.foreground, root.accent)
                    selectedTextColor: root.foreground
                    selectByMouse: true
                    background: Rectangle {
                      radius: Style.space(6)
                      color: Style.controlFill(memInput.activeFocus, false, root.foreground, root.accent)
                      border.width: 1
                      border.color: root.alpha(root.foreground, 0.22)
                    }
                    Keys.onReturnPressed: function (event) {
                      if (memInput.text.trim().length > 0) {
                        root.addMemory(memInput.text, memoriesRoot.userFact)
                        memInput.text = ""
                      }
                      event.accepted = true
                    }
                  }
                  Button {
                    text: "User fact"
                    selected: memoriesRoot.userFact
                    implicitHeight: Style.space(30)
                    fontSize: Style.space(9)
                    onClicked: memoriesRoot.userFact = !memoriesRoot.userFact
                  }
                  Button {
                    text: "Save"
                    implicitHeight: Style.space(30)
                    fontSize: Style.space(10)
                    enabled: memInput.text.trim().length > 0
                    onClicked: {
                      root.addMemory(memInput.text, memoriesRoot.userFact)
                      memInput.text = ""
                    }
                  }
                }

                Flickable {
                  id: memFlick
                  Layout.fillWidth: true
                  Layout.fillHeight: true
                  contentWidth: width
                  contentHeight: memCol.implicitHeight
                  clip: true
                  boundsBehavior: Flickable.StopAtBounds
                  ScrollBar.vertical: ThemedScrollBar {
                    policy: ScrollBar.AsNeeded
                    anchors.right: parent.right
                    anchors.rightMargin: -Style.space(4)
                  }

                  ColumnLayout {
                    id: memCol
                    width: memFlick.width - Style.space(10)
                    spacing: Style.space(6)

                    Text {
                      textFormat: Text.PlainText
                      text: "Memories (" + root.memoriesData.length + ")"
                      color: root.accent
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(11)
                      font.bold: true
                      Layout.fillWidth: true
                    }
                    Text {
                      visible: root.memoriesData.length === 0
                      text: "No memories yet."
                      textFormat: Text.PlainText
                      color: root.muted
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      Layout.fillWidth: true
                    }
                    Repeater {
                      model: root.memoriesData
                      delegate: BorderSurface {
                        Layout.fillWidth: true
                        radius: Style.space(6)
                        color: root.alpha(root.foreground, 0.03)
                        borderSpec: Border.controlSpec("normal", root.foreground, root.accent)
                        implicitHeight: memRow.implicitHeight + Style.space(12)

                        RowLayout {
                          id: memRow
                          anchors.left: parent.left
                          anchors.right: parent.right
                          anchors.top: parent.top
                          anchors.margins: Style.space(6)
                          spacing: Style.space(6)

                          Text {
                            textFormat: Text.PlainText
                            text: modelData.type === "user" ? "USER" : "MEM"
                            color: root.accent
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(8)
                            font.bold: true
                            Layout.alignment: Qt.AlignTop
                          }
                          TextEdit {
                            text: String(modelData.text || "")
                            textFormat: TextEdit.PlainText
                            wrapMode: TextEdit.Wrap
                            readOnly: true
                            selectByMouse: true
                            cursorVisible: false
                            activeFocusOnPress: false
                            color: root.foreground
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            selectionColor: root.alpha(root.accent, 0.4)
                            selectedTextColor: root.foreground
                            Layout.fillWidth: true
                          }
                          Button {
                            iconText: "󰆴"
                            tooltipText: "Delete memory"
                            implicitWidth: Style.space(22)
                            implicitHeight: Style.space(22)
                            fontSize: Style.space(9)
                            Layout.alignment: Qt.AlignTop
                            onClicked: root.deleteMemory(String(modelData.id || ""), modelData.type === "user")
                          }
                        }
                      }
                    }

                    Rectangle {
                      Layout.fillWidth: true
                      height: 1
                      color: root.alpha(root.foreground, 0.1)
                    }

                    Text {
                      textFormat: Text.PlainText
                      text: "Skills (" + root.skillsData.length + ")"
                      color: root.accent
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(11)
                      font.bold: true
                      Layout.fillWidth: true
                    }
                    Text {
                      visible: root.skillsData.length === 0
                      text: "No skills found."
                      textFormat: Text.PlainText
                      color: root.muted
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      Layout.fillWidth: true
                    }
                    Repeater {
                      model: root.skillsData
                      delegate: RowLayout {
                        Layout.fillWidth: true
                        spacing: Style.space(6)
                        Text {
                          textFormat: Text.PlainText
                          text: "󰘦"
                          color: root.accent
                          font.family: root.fontFamily
                          font.pixelSize: Style.space(11)
                          Layout.alignment: Qt.AlignTop
                        }
                        ColumnLayout {
                          Layout.fillWidth: true
                          spacing: 0
                          Text {
                            textFormat: Text.PlainText
                            text: String(modelData.name || "")
                            color: root.foreground
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(10)
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                          }
                          Text {
                            textFormat: Text.PlainText
                            text: String(modelData.description || "")
                            color: root.muted
                            font.family: root.fontFamily
                            font.pixelSize: Style.space(9)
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

          // ── SETTINGS (lazy) ───────────────────────────────────────────────
          Loader {
            id: settingsLoader
            anchors.fill: parent
            active: root.currentView === "settings"
            sourceComponent: settingsComponent
          }
          Component {
            id: settingsComponent
            Item {
              id: settingsRoot
              property bool dropdownOpen: engineDropdown.popupOpen || modelDropdown.popupOpen
              anchors.fill: parent

              Flickable {
                anchors.fill: parent
                contentWidth: width
                contentHeight: settingsCol.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: ThemedScrollBar {
                  policy: ScrollBar.AsNeeded
                  anchors.right: parent.right
                  anchors.rightMargin: -Style.space(4)
                }

                ColumnLayout {
                  id: settingsCol
                  width: settingsRoot.width - Style.space(10)
                  spacing: Style.space(8)

                  Text {
                    textFormat: Text.PlainText
                    text: "AGENT"
                    color: root.accent
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    font.bold: true
                    Layout.fillWidth: true
                  }

                  Dropdown {
                    id: engineDropdown
                    Layout.fillWidth: true
                    label: "Engine"
                    options: root.engineOptions
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onChanged: function (v) { root.setEngine(v) }
                    Binding {
                      target: engineDropdown
                      property: "value"
                      value: root.rawStatus.active_engine || "omarchy-default"
                    }
                  }

                  RowLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(6)

                    Text {
                      textFormat: Text.PlainText
                      text: "Omarchy default: " + (root.rawStatus.omarchy_default_agent || "unset")
                        + "  ·  Botty runs: " + (root.rawStatus.resolved_engine || "hermes")
                      color: root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.space(10)
                      elide: Text.ElideRight
                      Layout.fillWidth: true
                    }
                    Button {
                      visible: ["hermes", "omp", "opencode", "pi", "claude", "codex"]
                        .indexOf(root.rawStatus.resolved_engine || "") !== -1
                        && (root.rawStatus.omarchy_default_agent || "") !== (root.rawStatus.resolved_engine || "")
                      text: "Make " + (root.rawStatus.resolved_engine || "") + " Omarchy default"
                      implicitHeight: Style.space(26)
                      fontSize: Style.space(9)
                      onClicked: root.makeOmarchyDefault(root.rawStatus.resolved_engine || "")
                    }
                  }

                  Dropdown {
                    id: modelDropdown
                    visible: (root.rawStatus.resolved_engine || "hermes") === "hermes" && root.modelOptions.length > 0
                    Layout.fillWidth: true
                    label: "Model"
                    options: root.modelOptions
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onChanged: function (v) { root.setModelFromValue(v) }
                    Binding {
                      target: modelDropdown
                      property: "value"
                      value: (root.rawStatus.active_provider || "") + "|" + (root.rawStatus.active_model || "")
                    }
                  }

                  Text {
                    visible: (root.rawStatus.resolved_engine || "hermes") === "hermes" && root.modelOptions.length === 0
                    textFormat: Text.PlainText
                    text: "Model: " + (root.rawStatus.active_model || "default")
                      + (root.rawStatus.active_provider ? " (" + root.rawStatus.active_provider + ")" : "")
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                  }

                  Rectangle { Layout.fillWidth: true; height: 1; color: root.alpha(root.foreground, 0.1) }

                  Text {
                    textFormat: Text.PlainText
                    text: "SANDBOX"
                    color: root.accent
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    font.bold: true
                    Layout.fillWidth: true
                  }

                  Toggle {
                    Layout.fillWidth: true
                    label: "Sandbox mode"
                    description: root.sandboxMode
                      ? "Writes are denied until you approve them."
                      : "Sandbox off — the engine's own gate still applies."
                    checked: root.sandboxMode
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onClicked: root.toggleSandboxMode()
                  }

                  Text {
                    visible: root.sandboxMode && (root.rawStatus.resolved_engine || "hermes") !== "hermes"
                    textFormat: Text.PlainText
                    text: "Sandbox is only technically enforced on Hermes. Switch the engine to Hermes or turn Sandbox off."
                    wrapMode: Text.Wrap
                    color: root.warning
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    Layout.fillWidth: true
                  }

                  Text {
                    visible: root.sandboxMode && (root.rawStatus.hermes_enforcement || "enforced") !== "enforced"
                      && (root.rawStatus.hermes_enforcement || "") !== "off"
                    textFormat: Text.PlainText
                    text: "Warning — Hermes approval gate weakened: " + (root.rawStatus.hermes_enforcement || "")
                    wrapMode: Text.Wrap
                    color: root.warning
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    Layout.fillWidth: true
                  }

                  Rectangle { Layout.fillWidth: true; height: 1; color: root.alpha(root.foreground, 0.1) }

                  Text {
                    textFormat: Text.PlainText
                    text: "NOTIFICATIONS"
                    color: root.accent
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(10)
                    font.bold: true
                    Layout.fillWidth: true
                  }

                  Toggle {
                    Layout.fillWidth: true
                    label: "Desktop notifications"
                    description: "Native alerts while the widget is closed."
                    checked: root.notificationConfig.enabled !== false
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onClicked: root.setNotificationPref("enabled")
                  }
                  Toggle {
                    Layout.fillWidth: true
                    label: "Task completed"
                    checked: root.notificationConfig.on_complete !== false
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onClicked: root.setNotificationPref("on_complete")
                  }
                  Toggle {
                    Layout.fillWidth: true
                    label: "Permission required"
                    checked: root.notificationConfig.on_blocked !== false
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onClicked: root.setNotificationPref("on_blocked")
                  }
                  Toggle {
                    Layout.fillWidth: true
                    label: "Error / timeout"
                    checked: root.notificationConfig.on_error !== false
                    foreground: root.foreground
                    accent: root.accent
                    fontFamily: root.fontFamily
                    onClicked: root.setNotificationPref("on_error")
                  }
                  Button {
                    iconText: "󰂚"
                    text: "Send test notification"
                    implicitHeight: Style.space(26)
                    fontSize: Style.space(9)
                    onClicked: root.testNotification()
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
