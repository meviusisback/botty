// Model.js - Helper functions and data parsers for Botty Agent QML UI.

/**
 * Returns color corresponding to the agent state.
 */
function statusColor(state, fg, accent, urgent, warning) {
  var s = String(state || "").toLowerCase()
  if (s === "working" || s === "busy" || s === "running" || s === "thinking") {
    return accent || fg
  }
  if (s === "waiting" || s === "prompt" || s === "input") {
    return warning || accent || fg
  }
  if (s === "error" || s === "failed") {
    return urgent || fg
  }
  if (s === "done" || s === "completed") {
    return accent || fg
  }
  return fg || accent
}

/**
 * WCAG relative luminance of one 0..1 colour channel.
 */
function _linearChannel(value) {
  var c = Number(value)
  if (!isFinite(c)) return 0
  c = Math.max(0, Math.min(1, c))
  return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4)
}

/**
 * The r/g/b of a QML colour (an object with r/g/b) or a "#rgb"/"#rrggbb"/
 * "#rrggbbaa" string, as 0..1 channels. Null when it is neither.
 */
function _colorChannels(color) {
  if (typeof color === "string") {
    var s = color.trim()
    if (s.charAt(0) !== "#") return null
    if (s.length === 4)
      return [parseInt(s.charAt(1) + s.charAt(1), 16) / 255,
              parseInt(s.charAt(2) + s.charAt(2), 16) / 255,
              parseInt(s.charAt(3) + s.charAt(3), 16) / 255]
    if (s.length === 7 || s.length === 9)
      return [parseInt(s.substr(1, 2), 16) / 255,
              parseInt(s.substr(3, 2), 16) / 255,
              parseInt(s.substr(5, 2), 16) / 255]
    return null
  }
  if (!color) return null
  return [Number(color.r), Number(color.g), Number(color.b)]
}

/**
 * "#rrggbb" for 0..1 channels, rounded to the bytes that will be painted, so
 * the colour that was measured is the colour that reaches the screen.
 */
function _colorHex(channels) {
  var out = "#"
  for (var i = 0; i < 3; i++) {
    var v = Math.round(Math.max(0, Math.min(1, Number(channels[i]))) * 255)
    out += (v < 16 ? "0" : "") + v.toString(16)
  }
  return out
}

/**
 * WCAG contrast ratio between two colours, 1..21. 0 when either is not a colour.
 */
function contrastRatio(a, b) {
  var ca = _colorChannels(a)
  var cb = _colorChannels(b)
  if (!ca || !cb) return 0
  var la = 0.2126 * _linearChannel(ca[0]) + 0.7152 * _linearChannel(ca[1]) + 0.0722 * _linearChannel(ca[2])
  var lb = 0.2126 * _linearChannel(cb[0]) + 0.7152 * _linearChannel(cb[1]) + 0.0722 * _linearChannel(cb[2])
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)
}

// WCAG AA for normal text. The bar's marks are held to the same floor so a state
// reads at a glance rather than only under a colour meter.
var CONTRAST_FLOOR = 4.5

/**
 * The accent as it can be painted on the bar. The theme accent is chosen against
 * the theme background, so on a pale bar it can sit under the floor (rose-pine
 * 3.14:1, japan-night 2.57:1) and a mark carrying a state disappears. Keep the
 * accent's hue and walk it toward the bar ink in 1% steps, returning the first
 * colour that clears the floor; when nothing clears, the ink is the only legible
 * mark and the state rides on the glyph or its dot instead.
 */
function barAccent(accent, surface, ink) {
  var a = _colorChannels(accent)
  var k = _colorChannels(ink)
  if (!a || !_colorChannels(surface) || !k) return accent
  var own = _colorHex(a)
  if (contrastRatio(own, surface) >= CONTRAST_FLOOR) return own
  for (var step = 1; step <= 100; step++) {
    var t = step / 100
    var mixed = _colorHex([a[0] + (k[0] - a[0]) * t,
                           a[1] + (k[1] - a[1]) * t,
                           a[2] + (k[2] - a[2]) * t])
    if (contrastRatio(mixed, surface) >= CONTRAST_FLOOR) return mixed
  }
  return _colorHex(k)
}

/**
 * Returns Panda icon for the bar and headers.
 */
function statusIcon(state) {
  var s = String(state || "").toLowerCase()
  if (s === "working" || s === "busy" || s === "running" || s === "thinking") {
    return "󰑐" // Spinner / thinking
  }
  if (s === "waiting" || s === "prompt" || s === "input") {
    return "󰌵" // Lightbulb / prompt
  }
  if (s === "error" || s === "failed") {
    return "󰅚" // Alert / error
  }
  return "🐼" // Panda Emoji (guaranteed Panda face on all fonts)
}

/**
 * Returns human-readable status badge string.
 */
function statusBadgeText(state, headline) {
  var s = String(state || "").toLowerCase()
  // A card waiting for the user is written as idle + a headline by the backend;
  // without this the bar said ONLINE exactly when an approval was pending.
  if (String(headline || "").toLowerCase().indexOf("permission required") >= 0) return "APPROVE"
  if (s === "working" || s === "busy" || s === "thinking") return "THINKING…"
  if (s === "waiting") return "PROMPT"
  if (s === "error") return "ERROR"
  if (s === "done") return "DONE"
  return "ONLINE"
}

/**
 * Strips reasoning / internal monologue tags (handles both closed and unclosed tags).
 */
function stripReasoning(text) {
  if (!text) return ""
  var t = String(text)
  t = t.replace(/<think>[\s\S]*?(?:<\/think>|$)/gi, "")
  t = t.replace(/<thought>[\s\S]*?(?:<\/thought>|$)/gi, "")
  t = t.replace(/<reasoning>[\s\S]*?(?:<\/reasoning>|$)/gi, "")
  t = t.replace(/<antThinking>[\s\S]*?(?:<\/antThinking>|$)/gi, "")
  t = t.replace(/<scratchpad>[\s\S]*?(?:<\/scratchpad>|$)/gi, "")
  t = t.replace(/<reflection>[\s\S]*?(?:<\/reflection>|$)/gi, "")
  t = t.replace(/^(?:Thinking Process|Thought|Reasoning):\s*[\s\S]*?(?=\n\n|\n[A-Z]|$)/gi, "")
  return t.trim()
}

/**
 * Sanitizes message text before display. Agent output is rendered as PLAIN TEXT
 * by the panel; this keeps the visible text tidy and is a second layer.
 *
 * Security policy (marketplace review F5):
 * - NO raw HTML passes through: every `<...>` tag (including `<a>` and `<img>`,
 *   which the old allowlist kept) is escaped to literal text. Raw `<img>` would
 *   make MarkdownText fetch remote images on display (tracking/exfiltration
 *   beacon); raw `<a href=...>` could carry javascript:/file: handlers.
 * - Markdown image syntax is stripped: inline `![alt](url)` and reference-style
 *   `![alt][ref]` both load remote images on render and are removed. Ordinary
 *   links `[text](url)` stay — they fire only on explicit user click, and
 * Agent output is rendered as PLAIN TEXT (Panel.qml), so nothing here is a
 * rendering control any more: this keeps the visible text tidy and stays a
 * second layer. The panel's guard test fails if markdown rendering returns.
 */
/**
 * Removes every markdown image form, including alt/label text with BALANCED
 * brackets. A bracketed alt (`![build [beta]](url)`) defeats a `[^\]]*` regex:
 * the class stops at the inner `]`, the whole pattern fails, and the image
 * reaches the renderer — which then fetches the remote URL on display. So the
 * label is walked with a depth counter instead of matched by pattern.
 * Escapes are honoured so `\]` cannot end the label early.
 */
function _normalizeRefLabel(label) {
  return String(label || "").trim().toLowerCase().replace(/\s+/g, " ")
}

function _refDefinitionLabels(text) {
  // Shortcut references resolve against any definition, in either order.
  // CommonMark also registers a definition that opens a blockquote or a list
  // item, and never registers one inside a fenced code block.
  var defs = {}
  var re = /^(?:[ \t]{0,3}>[ \t]?)*[ \t]{0,3}(?:[-*+][ \t]+|\d+[.)][ \t]+)?\[([^\]\n]+)\]:/gm
  // Match against the text with fenced blocks removed: a "definition" inside a
  // code fence is literal text, not a definition.
  var scan = String(text).replace(/```[\s\S]*?(?:```|$)/g, "")
  var m
  while ((m = re.exec(scan)) !== null) {
    defs[_normalizeRefLabel(m[1])] = true
  }
  return defs
}

function stripMarkdownImages(text) {
  var defs = _refDefinitionLabels(text)
  var out = ""
  var n = text.length
  var i = 0
  while (i < n) {
    if (text.charAt(i) === "!" && text.charAt(i + 1) === "[") {
      var j = i + 2
      var depth = 1
      while (j < n && depth > 0) {
        var ch = text.charAt(j)
        if (ch === "\\") { j += 2; continue }
        if (ch === "[") depth++
        else if (ch === "]") depth--
        j++
      }
      if (depth !== 0) { out += text.charAt(i); i++; continue }
      var label = text.slice(i + 2, j - 1)

      // Inline form ![alt](url) — the destination itself may hold parens.
      if (text.charAt(j) === "(") {
        var k = j + 1
        var pdepth = 1
        while (k < n && pdepth > 0) {
          var c = text.charAt(k)
          if (c === "\\") { k += 2; continue }
          if (c === "(") pdepth++
          else if (c === ")") pdepth--
          k++
        }
        if (pdepth === 0) { out += "(image removed)"; i = k; continue }
      }

      // Reference form ![alt][ref] (the definition line stays inert).
      if (text.charAt(j) === "[") {
        var k2 = j + 1
        var rdepth = 1
        while (k2 < n && rdepth > 0) {
          if (text.charAt(k2) === "]") rdepth--
          k2++
        }
        if (rdepth === 0) { out += "(image removed)"; i = k2; continue }
      }

      // Shortcut form ![label]: an image whenever a matching definition exists
      // (the old regexes and the walk both fell through here, so it rendered).
      if (defs[_normalizeRefLabel(label)]) {
        out += "(image removed)"
        i = j
        continue
      }
    }
    out += text.charAt(i)
    i++
  }
  return out
}

function sanitizeTextForMarkdown(text) {
  if (!text) return ""
  var t = String(text)

  // Protect inline code backticks `...`
  var inlineCodes = []
  t = t.replace(/`[^`\n]+`/g, function(m) {
    inlineCodes.push(m)
    return "__INLINE_CODE_" + (inlineCodes.length - 1) + "__"
  })

  // Strip markdown images: inline ![alt](url) and reference ![alt][ref], both by
  // depth-counted label walk so bracketed alt text cannot slip through.
  // The walk is O(n^2) on pathological input (thousands of unclosed "![" — a
  // crafted answer froze the panel for ~19 s at 160k chars), so past a threshold
  // every "!" is escaped in one linear pass: "\!" renders literally and can
  // never open an image.
  if (t.split("![").length - 1 > 200) {
    // Drop the opener itself rather than escaping "!": "\!" after a backslash
    // would become "\\!", which CommonMark reads as an escaped backslash plus a
    // real image opener (review finding V1).
    t = t.replace(/!+\[/g, "[")
  } else {
    t = stripMarkdownImages(t)
  }
  // Reference definitions `[id]: <url>` that remain are inert: with every
  // ![alt][id] form stripped above, no image node can reference them. They stay
  // so legitimate reference-style text links `[text][id]` keep working.

  // Restore inline codes
  t = t.replace(/__INLINE_CODE_(\d+)__/g, function(_, idx) {
    return inlineCodes[Number(idx)]
  })

  return t
}

/**
 * Parses message text into structured visual blocks (markdown text, code blocks).
 */
function parseBlocks(content) {
  if (!content) return []
  var raw = String(content)
  var clean = stripReasoning(raw)

  // If stripping reasoning left nothing, fallback to raw content or "✓ Done."
  if (!clean.length) {
    clean = raw.trim().length > 0 ? raw.trim() : "✓ Done."
  }

  var blocks = []
  var codeBlockRegex = /```([a-zA-Z0-9_-]*)\n([\s\S]*?)```/g
  var lastIndex = 0
  var match

  while ((match = codeBlockRegex.exec(clean)) !== null) {
    var preText = clean.substring(lastIndex, match.index).trim()
    if (preText.length > 0) {
      blocks.push({
        type: "text",
        text: sanitizeTextForMarkdown(preText)
      })
    }

    var lang = (match[1] || "").trim() || "bash"
    var code = match[2] || ""
    blocks.push({
      type: "code",
      language: lang,
      code: String(code || "").replace(/\s+$/, "")
    })

    lastIndex = match.index + match[0].length
  }

  var remaining = clean.substring(lastIndex).trim()
  if (remaining.length > 0) {
    blocks.push({
      type: "text",
      text: sanitizeTextForMarkdown(remaining)
    })
  }

  if (blocks.length === 0 && clean.length > 0) {
    blocks.push({
      type: "text",
      text: sanitizeTextForMarkdown(clean)
    })
  }

  return blocks
}

/**
 * Formats epoch timestamp (seconds) into local date and time string (e.g., 'Today, 14:30', '23 Aug, 11:29').
 */
function formatTimestamp(timestamp) {
  if (!timestamp) return ""
  var d = new Date(Number(timestamp) * 1000)
  if (isNaN(d.getTime())) return ""

  var now = new Date()
  var isToday = (d.toDateString() === now.toDateString())

  var yesterday = new Date()
  yesterday.setDate(yesterday.getDate() - 1)
  var isYesterday = (d.toDateString() === yesterday.toDateString())

  var h = ("0" + d.getHours()).slice(-2)
  var m = ("0" + d.getMinutes()).slice(-2)
  var timeStr = h + ":" + m

  if (isToday) {
    return "Today, " + timeStr
  } else if (isYesterday) {
    return "Yesterday, " + timeStr
  } else {
    var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    var day = d.getDate()
    var month = months[d.getMonth()]
    return day + " " + month + ", " + timeStr
  }
}

/**
 * Legacy alias for formatTimestamp.
 */
function formatTime(timestamp) {
  return formatTimestamp(timestamp)
}

/**
 * Truncates text with ellipsis if length exceeds maxLen.
 */
function truncateText(text, maxLen) {
  if (!text) return ""
  var str = String(text)
  var limit = Number(maxLen) || 40
  if (str.length <= limit) return str
  return str.substring(0, limit - 1) + "…"
}

/**
 * Formats status headline for the top bar widget.
 */
function getBarHeadline(status, maxLen) {
  if (!status) return "Botty"
  if (status.state === "working") return "Botty thinking…"
  if (status.state === "error") return "Botty: Error"
  if (status.last_query && status.last_query.length > 0) {
    return truncateText(status.last_query, maxLen || 24)
  }
  return "Botty"
}

/**
 * Generates bar tooltip text.
 */
function getTooltipText(status, pending) {
  if (!status) return "Botty 🐼 - Desktop Agent Assistant"
  var lines = ["Botty 🐼 - Desktop Agent Assistant"]
  // The headline is only rewritten on the next run, so APPROVE comes from the card
  // scan the chip and the badge use, never from a stale headline.
  lines.push("Status: " + (pending ? "APPROVE" : statusBadgeText(status.state, "")))
  if (status.active_model) lines.push("Model: " + status.active_model)
  if (status.memory_count !== undefined) lines.push("Memories: " + status.memory_count + " | Skills: " + (status.skills_count || 0))
  if (status.last_query) lines.push("Last: " + truncateText(status.last_query, 45))
  lines.push("Left-click: Open (Super+A) | Right-click: Screen Context (Super+Shift+A)")
  return lines.join("\n")
}

/**
 * Resolves the logo SVG, fallback icon, soft brand color, and display name for an agent engine.
 */
function agentLogoInfo(engineId) {
  var eng = String(engineId || "").toLowerCase()

  if (eng === "hermes") {
    return {
      svg: "assets/icons/models/hermes.svg",
      fallbackIcon: "☤",
      color: "#FBBF24", // Soft warm amber
      name: "Hermes"
    }
  }
  if (eng === "omp" || eng === "opencode") {
    return {
      svg: "assets/icons/models/opencode.svg",
      fallbackIcon: "⬡",
      color: "#2DD4BF", // Soft teal
      name: "OpenCode"
    }
  }
  if (eng === "claude") {
    return {
      svg: "assets/icons/models/claude.svg",
      fallbackIcon: "✳",
      color: "#E07A5F", // Soft terracotta
      name: "Claude"
    }
  }
  if (eng === "codex") {
    return {
      svg: "assets/icons/models/openai.svg",
      fallbackIcon: "✹",
      color: "#34D399", // Soft mint
      name: "Codex"
    }
  }
  return {
    svg: "assets/icons/panda.svg",
    fallbackIcon: "🐼",
    color: "#93C5FD", // Soft pastel blue
    name: eng ? (eng.charAt(0).toUpperCase() + eng.slice(1)) : "Botty"
  }
}

/**
 * Resolves the logo SVG, fallback icon, soft brand color, and display name for a model.
 */
function modelLogoInfo(modelId, engineId) {
  var s = String(modelId || "").toLowerCase()
  var eng = String(engineId || "").toLowerCase()

  if (s.includes("claude") || s.includes("anthropic") || eng === "claude") {
    return {
      svg: "assets/icons/models/claude.svg",
      fallbackIcon: "󰚩",
      color: "#E07A5F", // Soft warm terracotta
      name: "Claude",
      provider: "Anthropic"
    }
  }
  if (s.includes("gpt") || s.includes("openai") || s.includes("o1") || s.includes("o3") || s.includes("codex") || eng === "codex") {
    return {
      svg: "assets/icons/models/openai.svg",
      fallbackIcon: "󰘚",
      color: "#34D399", // Soft mint
      name: "OpenAI",
      provider: "OpenAI"
    }
  }
  if (s.includes("gemini") || s.includes("google") || s.includes("antigravity")) {
    return {
      svg: "assets/icons/models/gemini.svg",
      fallbackIcon: "✦",
      color: "#818CF8", // Soft periwinkle / lavender
      name: "Gemini",
      provider: "Google"
    }
  }
  if (s.includes("deepseek") || s.includes("r1")) {
    return {
      svg: "assets/icons/models/deepseek.svg",
      fallbackIcon: "🐋",
      color: "#38BDF8", // Soft sky cyan
      name: "DeepSeek",
      provider: "DeepSeek"
    }
  }
  if (s.includes("mistral") || s.includes("codestral") || s.includes("mixtral")) {
    return {
      svg: "assets/icons/models/mistral.svg",
      fallbackIcon: "󱢺",
      color: "#FB923C", // Soft peach
      name: "Mistral",
      provider: "Mistral"
    }
  }
  if (s.includes("llama") || s.includes("meta")) {
    return {
      svg: "assets/icons/models/meta.svg",
      fallbackIcon: "󰙯",
      color: "#60A5FA", // Soft pastel blue
      name: "Meta",
      provider: "Meta"
    }
  }
  if (s.includes("qwen") || s.includes("qwq") || s.includes("alibaba")) {
    return {
      svg: "assets/icons/models/qwen.svg",
      fallbackIcon: "󰚩",
      color: "#A78BFA", // Soft violet
      name: "Qwen",
      provider: "Qwen"
    }
  }
  if (s.includes("opencode") || eng === "omp") {
    return {
      svg: "assets/icons/models/opencode.svg",
      fallbackIcon: "⬡",
      color: "#2DD4BF", // Soft teal
      name: "OpenCode",
      provider: "OpenCode"
    }
  }
  if (s.includes("hermes") || s.includes("ox-") || s.includes("nous") || eng === "hermes") {
    return {
      svg: "assets/icons/models/hermes.svg",
      fallbackIcon: "☤",
      color: "#FBBF24", // Soft amber
      name: "Hermes",
      provider: "Hermes"
    }
  }
  return {
    svg: "assets/icons/models/hermes.svg",
    fallbackIcon: "󰚩",
    color: "#93C5FD", // Soft pastel blue
    name: "Model",
    provider: "AI"
  }
}

/**
 * Cleans up raw model IDs into human-readable badge labels.
 */
function cleanModelName(modelId) {
  if (!modelId) return ""
  var m = String(modelId).trim()
  m = m.replace(/^[^/]+\//, "")
  return m
}

/**
 * Formats situation context data into concise UI labels for the Context Strip.
 */
function formatSituationSummary(sitData) {
  if (!sitData) return { title: "Situation Context", subtitle: "Desktop environment aware" }
  var app = sitData.active_app || "Active App"
  var cwd = sitData.primary_cwd || ""
  var git = sitData.primary_git || {}
  var br = git.branch ? (" (" + git.branch + (git.changed_count ? ", " + git.changed_count + " modified" : "") + ")") : ""
  
  if (cwd) {
    cwd = cwd.replace(/^\/home\/[^/]+/, "~")
  }

  var mainTitle = app
  if (cwd) {
    mainTitle = app + " • " + cwd + br
  } else if (sitData.active_title) {
    mainTitle = app + " — " + truncateText(sitData.active_title, 38)
  }

  var count = (sitData.visible_tools && sitData.visible_tools.length) ? sitData.visible_tools.length : 1
  var subtitle = "Workspace " + (sitData.active_workspace !== undefined ? sitData.active_workspace : "1") + " • " + count + " tool" + (count > 1 ? "s" : "") + " visible on screen"
  // Whether a selection is actually staged is the composer's call (the capture
  // must be the one the user reviewed): the chip only reports a capture that
  // arrived WITH this snapshot (capture id + text both present).
  if (sitData.selection && sitData.selection_capture && sitData.selection_capture.capture_id) {
    subtitle += " • Text selection captured"
  }

  return {
    title: mainTitle,
    subtitle: subtitle
  }
}

/**
 * Detects if an assistant message contains a Sandbox Permission Request.
 */
function stripFencedCode(text) {
  return String(text || "").replace(/```[\s\S]*?(?:```|$)/g, "")
}

function detectPermissionRequest(text) {
  if (!text) return { isPermission: false, title: "", details: "" }
  // Mirror backend _strip_fenced_code plus quote/comment stripping, and
  // require the padlock form: looser matching here minted approval UX from
  // reflected untrusted text on legacy/hand-crafted history entries.
  var t = stripFencedCode(String(text))
  t = t.replace(/<!--[\s\S]*?-->/g, "")
  t = t.split("\n").filter(function(l) { return !/^\s{0,3}>/.test(l); }).join("\n")
  var hasHeader = t.includes("🔒 SANDBOX PERMISSION REQUIRED")
  if (!hasHeader) return { isPermission: false, title: "", details: "" }

  var lines = t.split("\n")
  var title = "Sandbox Permission Required"
  var details = ""
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i].trim()
    if (line.includes("SANDBOX PERMISSION REQUIRED:")) {
      title = line.replace(/^[🔒\s]*SANDBOX PERMISSION REQUIRED:\s*/i, "").trim()
    }
  }

  return {
    isPermission: true,
    title: title || "Permission needed to perform file / system write",
    raw: text
  }
}

/**
 * Returns icon and styling for Hermes tool executions.
 */
function formatToolBadge(toolName) {
  var t = String(toolName || "").toLowerCase()
  if (t.includes("terminal") || t.includes("exec") || t.includes("shell") || t.includes("bash")) {
    return { icon: "", name: "Terminal", color: "#38BDF8" }
  }
  if (t.includes("file") || t.includes("read") || t.includes("write") || t.includes("edit")) {
    return { icon: "󰈙", name: "File System", color: "#34D399" }
  }
  if (t.includes("memory")) {
    return { icon: "󰒃", name: "Memory", color: "#A78BFA" }
  }
  if (t.includes("skill")) {
    return { icon: "󰘦", name: "Skill", color: "#FBBF24" }
  }
  if (t.includes("web") || t.includes("search") || t.includes("browser") || t.includes("fetch")) {
    return { icon: "󰖟", name: "Web", color: "#60A5FA" }
  }
  if (t.includes("vision") || t.includes("image") || t.includes("screen")) {
    return { icon: "󰈟", name: "Vision", color: "#F472B6" }
  }
  return { icon: "󰚩", name: toolName || "Tool", color: "#94A3B8" }
}

/**
 * Formats epoch timestamp into clean local time string HH:MM:SS.
 */
function formatHermesTimestamp(ts) {
  if (!ts) return ""
  try {
    var d = new Date(typeof ts === "number" ? (ts > 1e11 ? ts : ts * 1000) : ts)
    var hh = String(d.getHours()).padStart(2, "0")
    var mm = String(d.getMinutes()).padStart(2, "0")
    var ss = String(d.getSeconds()).padStart(2, "0")
    return hh + ":" + mm + ":" + ss
  } catch (e) {
    return ""
  }
}


