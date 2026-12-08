// Host-static theme-colour tests: chrome colours come from the Omarchy palette.
// Run: node test_theme_colours.js   (pure JS, no Qt needed)
const fs = require('fs');
const vm = require('vm');
const path = require('path');

const failures = [];
function ok(name) { console.log('ok   ' + name); }
function bad(name, detail) { failures.push(name); console.log('FAIL ' + name + (detail ? ' — ' + detail : '')); }

const src = fs.readFileSync(path.join(__dirname, 'Model.js'), 'utf8');
const sandbox = {};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

// ---- statusColor maps states to the palette roles its caller supplies -------
const FG = 'foreground', AC = 'accent', UR = 'urgent', WA = 'warning';
const statusColor = sandbox.statusColor;
if (typeof statusColor !== 'function') {
  bad('statusColor exists');
} else {
  const cases = [
    ['working', AC], ['busy', AC], ['running', AC], ['thinking', AC],
    ['waiting', WA], ['prompt', WA], ['input', WA],
    ['error', UR], ['failed', UR],
    ['done', AC], ['completed', AC],
    ['idle', FG], ['', FG],
  ];
  for (const [state, expected] of cases) {
    const got = statusColor(state, FG, AC, UR, WA);
    if (got === expected) ok('statusColor(' + JSON.stringify(state) + ') -> ' + expected);
    else bad('statusColor(' + JSON.stringify(state) + ')', 'expected ' + expected + ', got ' + got);
  }
  // The waiting state must follow the warning role, not a hardcoded amber.
  if (statusColor('waiting', FG, AC, UR, 'warningRole') === 'warningRole') ok('statusColor waiting honours the warning argument');
  else bad('statusColor waiting honours the warning argument');
  if (statusColor('waiting', FG, AC, UR) === AC) ok('statusColor waiting falls back to accent when warning is absent');
  else bad('statusColor waiting falls back to accent when warning is absent');
}

// ---- no hex literals left in the status helper ------------------------------
const fnStart = src.indexOf('function statusColor');
const fnEnd = src.indexOf('\n}', fnStart);
const fnSrc = fnStart === -1 ? '' : src.slice(fnStart, fnEnd);
if (fnSrc && !/"#[0-9a-fA-F]{3,8}"/.test(fnSrc)) ok('statusColor holds no colour literal');
else bad('statusColor holds no colour literal', fnStart === -1 ? 'function not found' : 'literal found');

// ---- Panel.qml chrome has no colour literal left ---------------------------
const panel = fs.readFileSync(path.join(__dirname, 'Panel.qml'), 'utf8');
const panelLiterals = panel.match(/"#[0-9a-fA-F]{3,8}"/g) || [];
if (panelLiterals.length === 0) ok('Panel.qml has 0 colour literals');
else bad('Panel.qml has 0 colour literals', panelLiterals.length + ' found: ' + panelLiterals.join(', '));

// The role the palette provides must be declared and used for caution states.
if (/readonly property color warning: Commons\.Color\.warning/.test(panel)) ok('Panel.qml declares the palette warning role');
else bad('Panel.qml declares the palette warning role');
if ((panel.match(/root\.warning/g) || []).length > 0) ok('Panel.qml paints caution states with root.warning');
else bad('Panel.qml paints caution states with root.warning');

// ---- brand marks stay literal on purpose (the colour IS the content) --------
if (/"#[0-9a-fA-F]{3,8}"/.test(src)) ok('Model.js keeps brand-mark literals only in the logo helpers');
else bad('Model.js keeps brand-mark literals — expected the logo helpers to hold them');

// ---- every statusColor call site passes the warning role --------------------
// The helper takes five roles; a call site that drops the fifth argument would
// silently fall back to accent, so pin the shape of every call, not just the
// behaviour of the helper.
function callArgs(text, callee) {
  const out = [];
  let i = 0;
  while ((i = text.indexOf(callee, i)) !== -1) {
    let j = i + callee.length;
    let depth = 1;
    let arg = '';
    const args = [];
    while (j < text.length && depth > 0) {
      const ch = text[j];
      if (ch === '(') { depth++; arg += ch; }
      else if (ch === ')') { depth--; if (depth > 0) arg += ch; }
      else if (ch === ',' && depth === 1) { args.push(arg.trim()); arg = ''; }
      else arg += ch;
      j++;
    }
    if (arg.trim()) args.push(arg.trim());
    out.push(args);
    i = j;
  }
  return out;
}
const statusCalls = callArgs(panel, 'Model.statusColor(');
if (statusCalls.length === 10) ok('found 10 Model.statusColor call sites');
else bad('found 10 Model.statusColor call sites', statusCalls.length + ' found');
let badCalls = 0;
statusCalls.forEach((args, idx) => {
  if (args.length !== 5 || args[4] !== 'root.warning') {
    badCalls++;
    console.log('     call site ' + (idx + 1) + ' has args ' + JSON.stringify(args));
  }
});
if (statusCalls.length > 0 && badCalls === 0) ok('every Model.statusColor call site passes root.warning as its fifth role');
else bad('every Model.statusColor call site passes root.warning as its fifth role',
         badCalls + ' call site(s) do not');

// ---- state words are foreground, the role rides on a mark -------------------
// A state caption painted in its semantic role is unreadable on the themes where
// that role sits under 4.5:1 against its own background (accent 7/33, warning
// 8/33). The split: the words stay foreground, the state is carried by the
// coloured tint/border of the row. These checks pin both halves, so undoing the
// split fails here instead of only showing up in a contrast table.
if (!panel.includes('color: isSummary ? root.warning')) ok('compaction words are not warning-coloured');
else bad('compaction words moved back to warning', 'the caption must stay foreground (Panel.qml:2493)');

const stagingWindow = (panel.split('text: "Saved to staging (outside Hermes)"')[1] || '').slice(0, 260);
if (stagingWindow.includes('color: root.foreground')) ok('saved-to-staging words are foreground');
else bad('saved-to-staging words are not foreground', 'expected root.foreground near Panel.qml:3988');

if (!panel.includes('modelData.role === "tool" ? root.accent')) ok('trace role label words are not role-coloured');
else bad('trace role label moved back to accent', 'the label must stay foreground (Panel.qml:5138)');

const splitMarks = [
  ['compaction card tint (warning)', 'isSummary ? root.alpha(root.warning, 0.08)'],
  ['compaction card border (warning)', 'isSummary ? root.alpha(root.warning, 0.3)'],
  ['approved proposal border (accent)', '? Border.controlSpec("normal", root.alpha(root.accent, 0.35), root.accent)'],
  ['tool-call card tint and border (accent)',
   'color: root.alpha(root.accent, 0.08)\n                              borderSpec: Border.controlSpec("normal", root.alpha(root.accent, 0.3), root.accent)'],
];
for (const [name, needle] of splitMarks) {
  if (panel.includes(needle)) ok('role still on the ' + name);
  else bad('role lost on the ' + name, 'the mark carrying the state is gone');
}

// ---- the bar slot paints the bar's ink, panel text keeps the theme foreground
// Panel.qml serves both the bar slot (manifest entryPoints.barWidget) and Botty's
// popup. The slot must paint with the bar's own contrast-aware colour, which is
// what every stock widget uses; reading bar.foreground there painted the glyph in
// the theme text colour, which is light-on-light on a light bar. Panel text does
// not sit on the bar, so it keeps the theme foreground.
if (/readonly property color foreground: Commons\.Color\.foreground/.test(panel)) ok('panel text takes the theme foreground');
else bad('panel text takes the theme foreground', 'the local foreground still follows the bar surface');

if (/readonly property color barForeground: bar \? bar\.barForeground : Commons\.Color\.foreground/.test(panel)) ok('the slot ink mirrors WidgetButton (bar.barForeground)');
else bad('the slot ink mirrors WidgetButton (bar.barForeground)', 'no barForeground property reading bar.barForeground');

const slotStart = panel.indexOf('// ------------------------------------------------------------- Bar Button (Icon Mode)');
const slotEnd = panel.indexOf('// ------------------------------------------------------------- Main Popup Card');
const slotSrc = slotStart === -1 || slotEnd <= slotStart ? '' : panel.slice(slotStart, slotEnd);
const popupSrc = slotEnd === -1 ? '' : panel.slice(slotEnd);
if (slotSrc) ok('the bar slot section is locatable');
else bad('the bar slot section is locatable', 'the section markers moved');
if (slotSrc && !/root\.foreground/.test(slotSrc)) ok('the bar slot never paints with root.foreground');
else bad('the bar slot never paints with root.foreground', 'the slot reads the panel colour');
const slotInk = (slotSrc.match(/root\.barForeground/g) || []).length;
if (slotInk >= 5) ok('the bar slot paints glyph and label with root.barForeground');
else bad('the bar slot paints glyph and label with root.barForeground', slotInk + ' read(s) found');
if (popupSrc && /color: root\.foreground/.test(popupSrc)) ok('panel text still paints with root.foreground');
else bad('panel text still paints with root.foreground', 'the popup lost its theme foreground');

// ---- a slot mark is derived for the surface it is painted on ----------------
// Copied from ente-auth 062144b: ActiveMark.js is byte-identical to the
// reference, and Panel.qml carries its BarWidget.qml:37-38 surface expression.
// The theme accent is chosen against the theme background, so on a pale bar it
// can sit under 4.5:1 and the mark carrying a state disappears. The reference
// walks it toward the bar ink and answers with the ink whenever the surface
// cannot be sampled (a clear bar, or a bar whose own background alpha is under 1).
function wcagChannel(v) {
  return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}
function lum(color) {
  const ch = typeof color === 'string'
    ? [0, 2, 4].map(i => parseInt(color.replace('#', '').substr(i, 2), 16) / 255)
    : [color.r, color.g, color.b];
  return 0.2126 * wcagChannel(ch[0]) + 0.7152 * wcagChannel(ch[1]) + 0.0722 * wcagChannel(ch[2]);
}
function ratio(a, b) {
  const la = lum(a);
  const lb = lum(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}
function colour(hex) {
  const h = hex.replace('#', '');
  return { r: parseInt(h.substr(0, 2), 16) / 255, g: parseInt(h.substr(2, 2), 16) / 255, b: parseInt(h.substr(4, 2), 16) / 255, a: 1 };
}
function bytes(color) {
  return typeof color === 'string'
    ? [0, 2, 4].map(i => parseInt(color.replace('#', '').substr(i, 2), 16))
    : [color.r * 255, color.g * 255, color.b * 255];
}

// ".pragma library" is a QML directive, not JavaScript; strip it so node can
// evaluate the same bytes the shell runs. Qt.rgba is the only QML global the
// file touches.
const markSandbox = { Qt: { rgba: function (r, g, b, a) { return { r: r, g: g, b: b, a: a === undefined ? 1 : a }; } } };
vm.createContext(markSandbox);
vm.runInContext(fs.readFileSync(path.join(__dirname, 'ActiveMark.js'), 'utf8').replace(/^\s*\.pragma\s+library\s*$/m, ''), markSandbox);
const derive = markSandbox.derive;
if (typeof derive === 'function') ok('ActiveMark.derive is loadable (ente-auth 062144b)');
else bad('ActiveMark.derive is loadable', 'ActiveMark.js did not evaluate');
if (markSandbox.CONTRAST_FLOOR === 4.5 && markSandbox.MIX_STEPS === 20) ok('ActiveMark keeps the reference constants (4.5 floor, 20 steps)');
else bad('ActiveMark keeps the reference constants', 'floor ' + markSandbox.CONTRAST_FLOOR + ', steps ' + markSandbox.MIX_STEPS);

const failingSurfaces = [
  ['rose-pine (light)', '#56949f', '#faf4ed', '#575279', 3.14],
  ['catppuccin-latte (light)', '#1e66f5', '#eff1f5', '#4c4f69', 4.34],
  ['miasma (dark)', '#78824b', '#222222', '#c2c2b0', 3.86],
  ['japan-night (dark)', '#2b5e8f', '#0b1b2b', '#b9b6a7', 2.57],
];
if (typeof derive === 'function') {
  for (const [name, accent, surface, ink, measuredBefore] of failingSurfaces) {
    const before = ratio(accent, surface);
    const derived = derive(colour(accent), colour(ink), colour(surface));
    const after = ratio(derived, surface);
    if (Math.abs(before - measuredBefore) < 0.02 && after >= 4.5 && after > before)
      ok('the mark clears 4.5:1 on ' + name + ' (' + before.toFixed(2) + ' -> ' + after.toFixed(2) + ')');
    else bad('the mark clears 4.5:1 on ' + name, 'before ' + before.toFixed(2) + ', after ' + after.toFixed(2));

    const a = bytes(accent), k = bytes(ink), d = bytes(derived);
    const onSegment = d.every((v, i) => v >= Math.min(a[i], k[i]) - 1 && v <= Math.max(a[i], k[i]) + 1);
    if (onSegment) ok('the mark stays on ' + name + "'s accent-to-ink segment");
    else bad('the mark stays on the accent-to-ink segment', name + ' left it: ' + JSON.stringify(d));
  }

  const unchanged = derive(colour('#89b4fa'), colour('#cdd6f4'), colour('#1e1e2e'));
  if (bytes(unchanged).every((v, i) => Math.abs(v - bytes('#89b4fa')[i]) <= 1)) ok('an accent that already clears comes back unchanged (catppuccin 7.79:1)');
  else bad('an accent that already clears comes back unchanged', 'returned ' + JSON.stringify(bytes(unchanged)));

  const ink = colour('#d4d5d9');
  const unsampleable = [
    ['clear bar (alpha 0)', { r: 0, g: 0, b: 0, a: 0 }],
    ['themed translucent bar (alpha 0.35)', { r: 0.06, g: 0.09, b: 0.11, a: 0.35 }],
    ['no surface at all', null],
  ];
  for (const [label, surface] of unsampleable) {
    const got = derive(colour('#9bb0c2'), ink, surface);
    if (got === ink) ok('an unsampleable surface (' + label + ') returns the bar ink');
    else bad('an unsampleable surface returns the bar ink', label + ' returned ' + JSON.stringify(bytes(got)));
  }

  const farInk = colour('#909090');
  const walked = derive(colour('#808080'), farInk, colour('#808080'));
  if (walked === farInk) ok('a walk that cannot clear ends on the bar ink');
  else bad('a walk that cannot clear ends on the bar ink', 'returned ' + JSON.stringify(bytes(walked)));
}

// The bar slot is the only place that needs the derived ink; the popup keeps
// the theme accent, which is chosen against its own surface.
if (/import "ActiveMark\.js" as ActiveMark/.test(panel)) ok('Panel.qml imports ActiveMark');
else bad('Panel.qml imports ActiveMark', 'no ActiveMark import');
if (/readonly property color barSurface:\s*\n\s*bar && !bar\.transparent && bar\.background\.a >= 0\.99 \? bar\.background : "transparent"/.test(panel)) ok("the surface gate is the reference's (transparent bar or alpha under 0.99 is unsampleable)");
else bad("the surface gate is the reference's", 'both bar.transparent and the 0.99 alpha gate must be present');
if (/readonly property color activeInk: ActiveMark\.derive\(accent, barForeground, barSurface\)/.test(panel)) ok('activeInk is derive() over the accent, the bar ink and the bar surface');
else bad('activeInk is derive() over the accent, the bar ink and the bar surface', 'the call or its argument order changed');
if (slotSrc && !/root\.accent/.test(slotSrc)) ok('the bar slot paints no raw root.accent');
else bad('the bar slot paints no raw root.accent', 'the theme accent is back on the bar surface');
const slotMarkGlyphs = (slotSrc.match(/root\.barForeground, root\.activeInk/g) || []).length;
const slotMarkDots = (slotSrc.match(/root\.activeInk, root\.activeInk/g) || []).length;
const slotMarkReads = (slotSrc.match(/root\.activeInk/g) || []).length;
if (slotMarkGlyphs === 2) ok('both slot glyphs pass the derived ink as their accent role');
else bad('both slot glyphs pass the derived ink as their accent role', slotMarkGlyphs + ' found');
if (slotMarkDots === 2) ok('both status dots paint the derived ink');
else bad('both status dots paint the derived ink', slotMarkDots + ' found, expected 2');
if (slotMarkReads === 6) ok('every slot state mark reads the derived ink (two glyphs, two dots)');
else bad('every slot state mark reads the derived ink', slotMarkReads + ' read(s) found, expected 6');
if (popupSrc && /root\.accent/.test(popupSrc)) ok('panel chrome keeps the theme accent');
else bad('panel chrome keeps the theme accent', 'the popup lost its accent');

if (failures.length) {
  console.error('\ntheme colours: ' + failures.length + ' failure(s)');
  process.exit(1);
}
console.log('\ntheme colours: ok');
