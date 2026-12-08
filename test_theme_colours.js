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

if (failures.length) {
  console.error('\ntheme colours: ' + failures.length + ' failure(s)');
  process.exit(1);
}
console.log('\ntheme colours: ok');
