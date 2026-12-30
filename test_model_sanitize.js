// Host-static sanitizer tests for Model.js sanitizeTextForMarkdown (F5).
// Run: node test_model_sanitize.js   (pure JS, no Qt needed)
const fs = require('fs');
const vm = require('vm');

let src = fs.readFileSync(__dirname + '/Model.js', 'utf8')
  .replace(/^\s*\.pragma\s+library\s*$/m, '');
// Model.js is a QML JS library (no Qt imports); evaluate it and capture functions.
const sandbox = {};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const sanitize = sandbox.sanitizeTextForMarkdown;
if (typeof sanitize !== 'function') { console.error('sanitizeTextForMarkdown not found'); process.exit(1); }

let failures = 0;
function check(name, input, mustNotContain, mustContain) {
  const out = sanitize(input);
  const bad = (mustNotContain || []).filter(x => out.includes(x));
  const missing = (mustContain || []).filter(x => !out.includes(x));
  const ok = !bad.length && !missing.length;
  if (!ok) failures++;
  console.log((ok ? 'ok  ' : 'FAIL') + ' ' + name);
  if (!ok) {
    console.log('   input:    ' + JSON.stringify(input));
    console.log('   output:   ' + JSON.stringify(out));
    if (bad.length) console.log('   contains: ' + JSON.stringify(bad));
    if (missing.length) console.log('   missing:  ' + JSON.stringify(missing));
  }
}

// Raw HTML including <a>/<img> must be escaped to literal text (no tag pass-through).
// The escaped text may still CONTAIN strings like "javascript:" — that is the fix:
// they render as inert visible text, never as a parsed link/handler.
check('raw img tag left as literal text', 'hi <img src="https://evil/x.png"> there',
      [], ['<img src="https://evil/x.png">']);
check('raw anchor tag left as literal text', '<a href="javascript:alert(1)">click</a>',
      [], ['<a href="javascript:alert(1)">']);
check('self-closing img left as literal text', '<img src="https://evil/x.png"/>',
      [], ['<img src="https://evil/x.png"/>']);
// Inline + reference-style markdown images stripped (remote-image fetch vector)
check('inline md image stripped', 'look ![puppy](https://evil/p.png) here', ['![puppy](', 'https://evil/p.png)'], ['image removed']);
check('ref md image stripped', '![puppy][pic]\n\n[pic]: https://evil/p.png', ['![puppy][pic]'], ['image removed']);
// Bracketed alt/label text defeated the old `[^\]]*` class: it stopped at the inner
// `]`, the pattern failed, and the image reached the renderer (remote fetch on
// display). Labels are now walked with a depth counter instead of a pattern.
check('bracketed alt image stripped', '![build [beta]](https://evil/x.png)',
      ['![build', 'https://evil/x.png'], ['image removed']);
check('nested bracketed alt stripped', '![a [b] c](https://evil/v.png)',
      ['![a [b]', 'https://evil/v.png'], ['image removed']);
check('parens inside image url stripped', '![x](https://evil/a(1).png)',
      ['https://evil/a(1).png'], ['image removed']);
check('plain bracket text kept', 'see [note] then [docs](https://example.com)',
      [], ['[note]', '[docs](https://example.com)']);
// The label is NOT re-emitted (it used to be): an image nested inside the label
// came back as a live node after sanitizing — a real bypass found in review.
check('nested image in label stripped',
      '![![z](https://evil/nested.png)](https://evil/outer.png)',
      ['nested.png', 'outer.png', '![z]('], ['image removed']);
check('reference image nested in label stripped',
      '![![z](https://evil/n3.png)][ref]', ['n3.png', '![z]('], ['image removed']);

// Pathological input: thousands of unclosed "![" made the label walk quadratic
// (4.5 s at 80k chars, ~19 s at 160k) — one crafted answer could freeze the
// panel. Past the threshold every "!" is escaped in a single linear pass.
(function () {
  const BS = String.fromCharCode(92);
  const out = sanitize('!['.repeat(40000));
  const total = out.split('![').length - 1;
  const escaped = out.split(BS + '![').length - 1;
  const ok = total === escaped;
  if (!ok) failures++;
  console.log((ok ? 'ok  ' : 'FAIL') + ' pathological openers neutralised (linear escape)');
})();
// Shortcut references (V2): "![label]" alone is an image when a matching
// definition line exists anywhere in the text, in either order.
check('shortcut reference image stripped', '![shot]\n\n[shot]: https://evil/shot.png',
      ['![shot]'], ['image removed']);
check('shortcut reference stripped, definition first',
      '[shot]: https://evil/s.png\n\n![shot]', ['![shot]', 's.png)'], ['image removed']);
check('bare bracket label kept when no definition exists', 'see ![note] here',
      [], ['![note]']);
// Batch mode must not manufacture an opener out of an already-escaped one (V1).
check('escaped opener stays inert in batch mode',
      '![a]'.repeat(200) + ' \\![p](https://evil/live.png)', ['![p]('], []);
// W1: a run of "!" must not leave a live opener behind in batch mode.
check('batch mode: double bang cannot rebuild an opener',
      '![a]'.repeat(200) + ' !![p](https://evil/x.png)', ['![p]('], []);
check('batch mode: triple bang cannot rebuild an opener',
      '![a]'.repeat(200) + ' !!![p](https://evil/x.png)', ['![p]('], []);
// W3: definitions also register inside blockquote/list items, never in a fence.
check('definition inside a blockquote resolves',
      '> [shot]: https://evil/b.png\n\n![shot]', ['![shot]'], ['image removed']);
check('definition inside a list item resolves',
      '- [shot]: https://evil/l.png\n\n![shot]', ['![shot]'], ['image removed']);
check('definition inside a code fence does not resolve',
      '```\n[shot]: https://evil/f.png\n```\n\n![shot]', [], ['![shot]']);
// X7: a definition indented 4+ spaces is an INDENTED CODE BLOCK in CommonMark,
// where it is literal text and must not register.
check('definition in an indented code block does not resolve',
      '    [shot]: https://evil/i.png\n\n![shot]', [], ['![shot]']);
check('definition indented 3 spaces still resolves',
      '   [shot]: https://evil/t.png\n\n![shot]', ['![shot]'], ['image removed']);
// Legitimate text markdown survives
check('text link preserved', 'see [docs](https://example.com)', [], ['[docs](https://example.com)']);
check('bold italic preserved', '**bold** and *italic*', [], ['**bold**', '*italic*']);
check('inline code preserved', 'run `echo hello` now', [], ['echo hello']);
// Angle-bracket comparisons render as literal text via entities (never a tag)
check('comparison stays text', 'check x < 3 and y > 2', ['<img', '<a '], ['x < 3']);

// Permission-marker hardening: fenced/quoted/loose markers must not mint cards.
const detect = sandbox.detectPermissionRequest;
const strip = sandbox.stripFencedCode;
function pcheck(name, input, expectPerm) {
  const got = detect(input).isPermission;
  const ok = got === expectPerm;
  if (!ok) failures++;
  console.log((ok ? 'ok  ' : 'FAIL') + ' ' + name);
}
function scheck(name, input, mustNotContain) {
  const out = strip(input);
  const bad = (mustNotContain || []).filter(x => out.includes(x));
  if (bad.length) failures++;
  console.log((!bad.length ? 'ok  ' : 'FAIL') + ' ' + name);
}
pcheck('plain marker mints card', '🔒 SANDBOX PERMISSION REQUIRED: rm -rf /tmp/x', true);
pcheck('fenced marker no card', '```\n🔒 SANDBOX PERMISSION REQUIRED: rm -rf /tmp/x\n```', false);
pcheck('unclosed fence no card', '```\n🔒 SANDBOX PERMISSION REQUIRED: rm -rf /tmp/x', false);
pcheck('quoted marker no card', '> 🔒 SANDBOX PERMISSION REQUIRED: rm -rf /tmp/x', false);
pcheck('comment marker no card', '<!-- 🔒 SANDBOX PERMISSION REQUIRED: x -->', false);
pcheck('emoji-less marker no card', 'SANDBOX PERMISSION REQUIRED: rm -rf /tmp/x', false);
pcheck('lookalike no card', '🔓 SANDBOX PERMISSION REQUIRED: rm -rf /tmp/x', false);
scheck('strip closed fence', 'a ```\ncode\n``` b', ['code']);
scheck('strip unclosed fence', 'a ```\ncode tail', ['code tail']);
if (typeof strip !== 'function') { failures++; console.log('FAIL stripFencedCode missing'); }
// Panel.qml must stay plain text: no markdown/rich-text renderers or links.
(function () {
  const panel = fs.readFileSync(__dirname + '/Panel.qml', 'utf8');
  const forbidden = ['MarkdownText', 'Text.RichText', 'Text.StyledText',
                     'Text.AutoText', 'onLinkActivated'];
  const found = forbidden.filter(t => panel.includes(t));
  const textEdits = (panel.match(/\bTextEdit\s*\{/g) || []).length;
  const plainTextEdits = (panel.match(/textFormat:\s*TextEdit\.PlainText/g) || []).length;
  const textNodes = (panel.match(/(^|[^A-Za-z])Text\s*\{/g) || []).length;
  const plainTexts = (panel.match(/textFormat:\s*Text\.PlainText/g) || []).length;
  const ok = !found.length && textEdits === plainTextEdits && textNodes <= plainTexts;
  if (!ok) failures++;
  console.log((ok ? 'ok  ' : 'FAIL') + ' Panel plain-text guard (no MarkdownText/RichText; explicit PlainText)');
  if (!ok) console.log('   forbidden=' + JSON.stringify(found)
    + ' textEdits=' + textEdits + ' plainTextEdits=' + plainTextEdits
    + ' Text=' + textNodes + ' plainTexts=' + plainTexts);
})();
// QML object-scope guard: a duplicate property binding, property declaration,
// or signal handler on the same object fails at runtime with "Property value
// set multiple times" on the second assignment, and qmllint does not report it.
// Blank comments/strings/regex literals (keeping newlines), then collect keys at
// the top level of every QML object body (brace preceded by an identifier).
function findDuplicateQmlAssignments(src) {
  let clean = '';
  let last = '';
  for (let i = 0; i < src.length;) {
    const c = src[i], d = src[i + 1];
    if (c === '/' && d === '/') {
      while (i < src.length && src[i] !== '\n') { clean += ' '; i++; }
    } else if (c === '/' && d === '*') {
      clean += '  '; i += 2;
      while (i < src.length && !(src[i] === '*' && src[i + 1] === '/')) {
        clean += src[i] === '\n' ? '\n' : ' '; i++;
      }
      clean += '  '; i += 2;
    } else if (c === '"' || c === "'" || c === '`') {
      clean += c; i++;
      while (i < src.length && src[i] !== c) {
        if (src[i] === '\\') { clean += '  '; i += 2; continue; }
        clean += src[i] === '\n' ? '\n' : ' '; i++;
      }
      if (i < src.length) { clean += c; i++; }
      last = c;
    } else if (c === '/' && '=(,:[!&|?{};+~-*%^<>'.includes(last)) {
      clean += ' '; i++;
      let inClass = false;
      while (i < src.length && src[i] !== '\n' && (inClass || src[i] !== '/')) {
        if (src[i] === '\\') { clean += '  '; i += 2; continue; }
        if (src[i] === '[') inClass = true;
        else if (src[i] === ']') inClass = false;
        clean += ' '; i++;
      }
      if (i < src.length && src[i] === '/') { clean += ' '; i++; }
      last = '/';
    } else {
      clean += c;
      if (!/\s/.test(c)) last = c;
      i++;
    }
  }
  const toks = [];
  const re = /\n|[A-Za-z_$][\w$]*|=>|\.\.\.|[{}()\[\]:;,.?=<>!+\-*\/%&|^~]/g;
  let m, line = 1;
  while ((m = re.exec(clean))) {
    if (m[0] === '\n') { line++; continue; }
    toks.push({ t: m[0], line });
  }
  const JS_KEYWORDS = new Set(['else', 'try', 'finally', 'do', 'return', 'throw',
    'case', 'typeof', 'new', 'in', 'of', 'yield', 'await', 'function', 'switch',
    'catch', 'const', 'let', 'var', 'if', 'for', 'while', 'with']);
  const isIdent = t => /^[A-Za-z_$][\w$]*$/.test(t);
  let depth = 0, pdepth = 0;
  const stack = [];
  const objects = [];
  for (let i = 0; i < toks.length; i++) {
    const tk = toks[i];
    if (tk.t === '(' || tk.t === '[') pdepth++;
    else if (tk.t === ')' || tk.t === ']') pdepth--;
    if (tk.t === '{') {
      const prev = toks[i - 1] ? toks[i - 1].t : '';
      const isObj = isIdent(prev) && !JS_KEYWORDS.has(prev);
      depth++;
      const sc = { isObj, depth, pdepth, line: tk.line, keys: new Map() };
      stack.push(sc);
      if (isObj) objects.push(sc);
      continue;
    }
    if (tk.t === '}') { stack.pop(); depth--; continue; }
    const cur = stack[stack.length - 1];
    if (!cur || !cur.isObj || depth !== cur.depth || pdepth !== cur.pdepth) continue;
    const prevT = toks[i - 1];
    const startsLine = !prevT || prevT.line !== tk.line;
    const record = (key, atLine) => {
      if (!cur.keys.has(key)) cur.keys.set(key, []);
      cur.keys.get(key).push(atLine);
    };
    if ((startsLine || prevT.t === ';') && isIdent(tk.t) && toks[i + 1] && toks[i + 1].t === ':')
      record(tk.t, tk.line);
    if (tk.t === 'property') {
      let j = i + 1, name = null;
      while (j < toks.length && toks[j].line === tk.line && toks[j].t !== ':' && toks[j].t !== ';') {
        if (isIdent(toks[j].t)) name = toks[j];
        j++;
      }
      if (name) record(name.t, name.line);
    }
  }
  const dups = [];
  for (const sc of objects) {
    for (const [key, lines] of sc.keys) {
      if (lines.length > 1) dups.push({ scopeLine: sc.line, key, lines });
    }
  }
  return dups;
}
(function () {
  for (const file of ['Panel.qml', 'ThemedScrollBar.qml']) {
    const dups = findDuplicateQmlAssignments(fs.readFileSync(__dirname + '/' + file, 'utf8'));
    const ok = dups.length === 0;
    if (!ok) failures++;
    console.log((ok ? 'ok  ' : 'FAIL') + ' ' + file + ' has no duplicate property/handler assignments per QML object');
    for (const d of dups) console.log('   ' + file + ':' + d.lines.join(',') + ' sets "' + d.key + '" multiple times on object at line ' + d.scopeLine);
  }
})();
process.exit(failures ? 1 : 0);
