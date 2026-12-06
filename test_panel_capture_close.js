// Behavioural harness for the widget half of the Desktop Context consent gate.
//
// It does not emulate QML. It lifts the real functions and signal handlers out
// of Panel.qml (brace-matched, not retyped) and runs them against a small state
// object, so "close the panel with a capture in flight, then deliver the reply"
// exercises the shipping code rather than a copy of it.
//
// Run: node test_panel_capture_close.js [path/to/Panel.qml]
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const panelPath = process.argv[2]
  ? path.resolve(process.argv[2])
  : path.join(__dirname, 'Panel.qml');
const src = fs.readFileSync(panelPath, 'utf8');
const integration = !!process.env.BOTTY_TEST_BACKEND;

// --- source extraction -----------------------------------------------------

// Index of the `}` matching the `{` at openIndex. Strings and comments are
// skipped so braces in prose or literals cannot end the block early.
function matchingBrace(text, openIndex) {
  if (text[openIndex] !== '{') throw new Error('not a brace at ' + openIndex);
  let depth = 0;
  let mode = 'code';
  for (let i = openIndex; i < text.length; i++) {
    const ch = text[i];
    const next = text[i + 1];
    if (mode === 'line') {
      if (ch === '\n') mode = 'code';
      continue;
    }
    if (mode === 'block') {
      if (ch === '*' && next === '/') { mode = 'code'; i++; }
      continue;
    }
    if (mode === 'single' || mode === 'double' || mode === 'template') {
      if (ch === '\\') { i++; continue; }
      if (mode === 'single' && ch === "'") mode = 'code';
      else if (mode === 'double' && ch === '"') mode = 'code';
      else if (mode === 'template' && ch === '`') mode = 'code';
      continue;
    }
    if (ch === '/' && next === '/') { mode = 'line'; i++; continue; }
    if (ch === '/' && next === '*') { mode = 'block'; i++; continue; }
    if (ch === "'") { mode = 'single'; continue; }
    if (ch === '"') { mode = 'double'; continue; }
    if (ch === '`') { mode = 'template'; continue; }
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) return i;
    }
  }
  throw new Error('unbalanced braces from ' + openIndex);
}

function functionSource(name) {
  const marker = 'function ' + name + '(';
  const start = src.indexOf(marker);
  if (start < 0) throw new Error('function not found: ' + name);
  const open = src.indexOf('{', start);
  return src.slice(start, matchingBrace(src, open) + 1);
}

function handlerBody(marker, afterIndex) {
  const from = afterIndex === undefined ? 0 : afterIndex;
  const at = src.indexOf(marker, from);
  if (at < 0) throw new Error('handler not found: ' + marker);
  const open = src.indexOf('{', at);
  const end = matchingBrace(src, open);
  return src.slice(open + 1, end);
}

const FUNCTIONS = [
  'newCaptureRequestId',
  'newCaptureId',
  'cancelCaptureNow',
  'captureReplyMatches',
  'cancelPendingCaptureRequest',
  'endCaptureConsent',
  'fetchSituationContext',
  'resolveSubmittedSnapshot',
  'sendQuery'
];

const situationId = src.indexOf('id: situationProc');
if (situationId < 0) throw new Error('situationProc not found');
const onOpened = handlerBody('onOpenedChanged: {');
const situationReply = handlerBody('onStreamFinished', situationId);

const harnessSource = [
  FUNCTIONS.map(functionSource).join('\n\n'),
  'function __onOpenedChanged() { var opened = root.opened; ' + onOpened + '\n}',
  'function __deliverSituationReply(text) {' + situationReply + '\n}',
  'return {' + FUNCTIONS.join(', ') + ', __onOpenedChanged, __deliverSituationReply};'
].join('\n\n');

// --- a tiny world the extracted code can drive -----------------------------

function makeWorld() {
  const flags = {
    toasts: [],
    historyFetches: 0,
    scrolls: 0,
    focuses: 0,
    sendAttempts: 0,
    cancelCommands: []
  };
  const situationProc = { running: false, command: null };
  const captureProc = { running: false, command: null };
  const askProc = { running: false, command: null };
  const refuseProc = { running: false, command: null };
  const promptInput = { text: '', focus: false };
  const Qt = {
    callLater: function(fn) { fn(); },
    md5: function(s) { return crypto.createHash('md5').update(String(s)).digest('hex'); }
  };
  const focusTimer = { start: function() {}, stop: function() {} };
  const backendPath = process.env.BOTTY_TEST_BACKEND || '';
  const cancelCaptureProc = {
    _running: false,
    command: null,
    get running() { return this._running; },
    set running(value) {
      this._running = value;
      if (!value || !this.command) return;
      flags.cancelCommands.push(this.command.slice());
      // Integration mode: run the real backend cancel command so the test
      // covers the stored capture file, not just the widget state.
      if (backendPath) {
        const res = require('child_process').spawnSync(this.command[0], this.command.slice(1),
                                                       { encoding: 'utf8' });
        if (res.status !== 0) {
          throw new Error('cancel-capture failed: ' + (res.stderr || res.stdout));
        }
      }
    }
  };

  const root = {
    opened: false,
    currentView: 'chat',
    historyData: { session_id: 'test', messages: [] },
    unreadCount: 0,
    lastReadMessageCount: 0,
    rawStatus: { state: 'idle', last_error: '', headline: '', request_timeout_seconds: 600 },
    situationContextEnabled: false,
    situationData: null,
    selectionCapture: null,
    captureRequestSeq: 0,
    pendingCaptureRequestId: '',
    pendingCaptureId: '',
    pendingIpcRequestId: '',
    stagedCaptureRequestId: '',
    pendingIpcQuery: '',
    screenContextEnabled: false,
    lastCaptureInfo: null,
    attachedFilePath: '',
    attachedFileIsImage: false,
    keepDraftOnSend: false,
    promptText: '',
    pendingStdinPayload: '',
    maxCollectorChars: 4000000,
    procTimeoutMs: 300000,
    procWatch: [],
    scriptPath: function() { return backendPath || '/tmp/botty-test'; },
    newStdinToken: function() { return 'EOF-test-token'; },
    showToast: function(msg) { flags.toasts.push(msg); },
    fetchHistory: function() { flags.historyFetches++; },
    scrollChatToEnd: function() { flags.scrolls++; },
    focusPrompt: function() { flags.focuses++; },
    releasePromptFocus: function() {},
    procWatchStart: function() {},
    procWatchStop: function() {},
    procOutputOverflow: function() {}
  };

  const api = new Function(
    'root', 'situationProc', 'captureProc', 'askProc', 'refuseProc',
    'cancelCaptureProc', 'promptInput', 'Qt', 'focusTimer',
    harnessSource
  )(root, situationProc, captureProc, askProc, refuseProc, cancelCaptureProc,
    promptInput, Qt, focusTimer);

  FUNCTIONS.forEach(function(name) { root[name] = api[name]; });
  if (process.env.BOTTY_TEST_REQUEST_ID) {
    // Integration mode pins the first include request so the Python test can
    // mint the matching stored capture before the harness runs.
    const fixedRid = process.env.BOTTY_TEST_REQUEST_ID;
    let fixedUsed = false;
    root.newCaptureRequestId = function() {
      if (!fixedUsed) { fixedUsed = true; return fixedRid; }
      return api.newCaptureRequestId();
    };
  } else {
    root.newCaptureRequestId = api.newCaptureRequestId;
  }
  if (process.env.BOTTY_TEST_CAPTURE_ID) {
    const fixedCid = process.env.BOTTY_TEST_CAPTURE_ID;
    let fixedCidUsed = false;
    root.newCaptureId = function() {
      if (!fixedCidUsed) { fixedCidUsed = true; return fixedCid; }
      return api.newCaptureId();
    };
  } else {
    root.newCaptureId = api.newCaptureId;
  }
  const extractedSend = api.sendQuery;
  root.sendQuery = function() {
    flags.sendAttempts++;
    return extractedSend.apply(null, arguments);
  };
  return { root: root, api: api, flags: flags, situationProc: situationProc,
           captureProc: captureProc, askProc: askProc, refuseProc: refuseProc,
           cancelCaptureProc: cancelCaptureProc, promptInput: promptInput };
}

// --- checks ----------------------------------------------------------------

let failures = 0;
function check(name, ok, detail) {
  if (!ok) failures++;
  console.log((ok ? 'ok   ' : 'FAIL ') + name);
  if (!ok && detail !== undefined) console.log('     ' + JSON.stringify(detail));
}

function openPanel(world) {
  world.root.opened = true;
  world.api.__onOpenedChanged();
}

// The helper function creates a real staged capture (the shape the backend
// returns), keyed to whatever request the widget has pending.
function deliverInclude(world, requestId, text, captureId) {
  // The real backend stores under the widget-minted capture id; use the
  // pending id whenever there is one so adoption (which now verifies it) works.
  const cid = world.root.pendingCaptureId || captureId;
  world.api.__deliverSituationReply(JSON.stringify({
    ok: true,
    request_id: requestId,
    selection: text,
    selection_capture: { capture_id: cid, text: text }
  }));
}

// 1. close/dismiss while the include reply is still in flight. The late reply
//    must not be adopted, must not stage a capture, must not reach ask, and
//    must not touch the composer or history.
if (!integration) {
(function closeDuringFlight() {
  const w = makeWorld();
  openPanel(w);
  w.root.fetchSituationContext(false);
  const rid = w.root.pendingCaptureRequestId;
  check('include starts a pending request and turns the chip on',
        rid !== '' && w.root.situationContextEnabled === true && w.root.selectionCapture === null,
        { rid: rid, chip: w.root.situationContextEnabled });
  check('include mints and hands the ledger id to situation-context',
        /^[0-9a-f]{32}$/.test(w.root.pendingCaptureId) &&
        w.situationProc.command.indexOf('--capture-id') !== -1 &&
        w.situationProc.command.indexOf(w.root.pendingCaptureId) !== -1,
        { cid: w.root.pendingCaptureId, command: w.situationProc.command });

  w.root.opened = false;
  w.api.__onOpenedChanged();

  check('close clears the request id, staged capture and Include chip',
        w.root.pendingCaptureRequestId === '' &&
        w.root.stagedCaptureRequestId === '' &&
        w.root.selectionCapture === null &&
        w.root.situationContextEnabled === false &&
        w.root.situationData === null,
        { pending: w.root.pendingCaptureRequestId,
          staged: w.root.stagedCaptureRequestId,
          capture: w.root.selectionCapture,
          chip: w.root.situationContextEnabled });

  const historyBefore = JSON.stringify(w.root.historyData);
  const composerBefore = w.promptInput.text;
  const sendsBefore = w.flags.sendAttempts;
  deliverInclude(w, rid, 'LATE-SECRET-SELECTION', 'late-capture-1');

  check('late reply after close is discarded, not staged',
        w.root.selectionCapture === null && w.root.stagedCaptureRequestId === '',
        { capture: w.root.selectionCapture, staged: w.root.stagedCaptureRequestId });
  check('late reply after close sends nothing',
        w.flags.sendAttempts === sendsBefore &&
        w.askProc.command === null && w.askProc.running === false,
        { sends: w.flags.sendAttempts, command: w.askProc.command });
  check('late reply after close leaves history and composer untouched',
        JSON.stringify(w.root.historyData) === historyBefore &&
        w.promptInput.text === composerBefore,
        { history: w.root.historyData, composer: w.promptInput.text });
})();
}

// 2. reopen after the close: the old reply is still not adoptable, a Send
//    without a fresh Include refuses, and a fresh Include then works.
if (!integration) {
(function reopenThenFreshInclude() {
  const w = makeWorld();
  openPanel(w);
  w.root.fetchSituationContext(false);
  const ridOld = w.root.pendingCaptureRequestId;
  deliverInclude(w, ridOld, 'BEFORE-CLOSE-SELECTION', 'before-close-capture');
  check('a completed include stages the reviewed capture',
        w.root.selectionCapture && w.root.selectionCapture.text === 'BEFORE-CLOSE-SELECTION' &&
        w.root.stagedCaptureRequestId === ridOld,
        w.root.selectionCapture);

  w.root.opened = false;
  w.api.__onOpenedChanged();
  check('close drops a capture that had already been staged',
        w.root.selectionCapture === null && w.root.stagedCaptureRequestId === '' &&
        w.root.pendingCaptureRequestId === '',
        { capture: w.root.selectionCapture, staged: w.root.stagedCaptureRequestId });

  openPanel(w);
  check('reopening does not resurrect the earlier capture',
        w.root.selectionCapture === null && w.root.stagedCaptureRequestId === '' &&
        w.root.situationContextEnabled === false,
        { capture: w.root.selectionCapture, chip: w.root.situationContextEnabled });

  // The pre-close reply arriving again after the panel is visible must still be
  // refused by the request-id binding, not by the panel being hidden.
  deliverInclude(w, ridOld, 'BEFORE-CLOSE-SELECTION', 'before-close-capture');
  check('a pre-close reply cannot be adopted by the reopened panel',
        w.root.selectionCapture === null && w.root.stagedCaptureRequestId === '',
        { capture: w.root.selectionCapture, staged: w.root.stagedCaptureRequestId });

  const sendsBeforeRefusal = w.flags.sendAttempts;
  w.root.sendQuery('hello', '', false, true);
  check('Send without a fresh Include refuses before spawning ask',
        w.flags.sendAttempts === sendsBeforeRefusal + 1 &&
        w.askProc.command === null && w.askProc.running === false &&
        w.flags.toasts.length > 0,
        { command: w.askProc.command, running: w.askProc.running, toasts: w.flags.toasts });

  w.root.fetchSituationContext(false);
  const ridNew = w.root.pendingCaptureRequestId;
  check('a fresh Include after reopening mints a new request id',
        ridNew !== '' && ridNew !== ridOld, { old: ridOld, fresh: ridNew });
  deliverInclude(w, ridNew, 'AFTER-REOPEN-SELECTION', 'after-reopen-capture');
  const snapshot = w.root.resolveSubmittedSnapshot(true);
  check('a fresh Include after reopening stages its own capture',
        snapshot !== null && JSON.parse(snapshot).text === 'AFTER-REOPEN-SELECTION' &&
        w.root.stagedCaptureRequestId === ridNew,
        { snapshot: snapshot, staged: w.root.stagedCaptureRequestId });

  w.root.sendQuery('hello', '', false, true);
  check('a Send after a fresh Include carries that capture',
        w.askProc.running === true &&
        Array.isArray(w.askProc.command) &&
        w.askProc.command.indexOf('--situation') !== -1 &&
        w.askProc.command.indexOf('--stdin-snap') !== -1 &&
        w.root.pendingStdinPayload.indexOf('AFTER-REOPEN-SELECTION') !== -1,
        { command: w.askProc.command, stdin: w.root.pendingStdinPayload });
})();
}

// 3. the amended class-1 gate, all three steps in ONE scenario:
//    close with a capture in flight -> deliver the late reply -> reopen and
//    Send with no fresh Include -> a fresh Include then works.
(function threeStepGate() {
  const w = makeWorld();
  const captureFile = process.env.BOTTY_TEST_CAPTURE_FILE || '';
  openPanel(w);
  w.root.fetchSituationContext(false);
  const rid = w.root.pendingCaptureRequestId;
  const cid = w.root.pendingCaptureId;
  if (captureFile) {
    check('stored capture exists while the include is in flight', fs.existsSync(captureFile));
  }

  // Step 1: close. The request identity itself must be invalidated, including
  // the backend-stored capture for that request.
  w.root.opened = false;
  w.api.__onOpenedChanged();
  check('step 1 close clears the request id, capture id, staged capture and chip',
        w.root.pendingCaptureRequestId === '' && w.root.pendingCaptureId === '' &&
        w.root.stagedCaptureRequestId === '' && w.root.selectionCapture === null &&
        w.root.situationContextEnabled === false,
        { pending: w.root.pendingCaptureRequestId, cid: w.root.pendingCaptureId,
          staged: w.root.stagedCaptureRequestId, capture: w.root.selectionCapture,
          chip: w.root.situationContextEnabled });
  const cancel = w.flags.cancelCommands[0] || [];
  check('step 1 close unlinks the stored capture by its id',
        cancel.indexOf('cancel-capture') !== -1 && cancel.indexOf('--id') !== -1 &&
        cancel.indexOf(cid) !== -1,
        { command: cancel, cid: cid });
  if (captureFile) {
    check('step 1 close removes the stored capture file', !fs.existsSync(captureFile),
          { file: captureFile });
  }

  // A double close has no pending id left, must not spawn another cancel, and
  // must not throw (the backend also treats a missing file as success).
  w.api.__onOpenedChanged();
  check('double close after the file is gone is a harmless no-op',
        w.flags.cancelCommands.length === 1,
        { commands: w.flags.cancelCommands });

  // Step 2: the reply for the invalidated request arrives late. It is discarded
  // without being read into the composer and nothing is sent.
  const sendsBefore = w.flags.sendAttempts;
  const historyBefore = JSON.stringify(w.root.historyData);
  const composerBefore = w.promptInput.text;
  deliverInclude(w, rid, 'THREE-STEP-LATE-SECRET', 'three-step-late-capture');
  check('step 2 late reply stages nothing, sends nothing, touches no composer/history',
        w.root.selectionCapture === null && w.root.stagedCaptureRequestId === '' &&
        w.root.situationData === null && w.flags.sendAttempts === sendsBefore &&
        w.askProc.command === null && w.askProc.running === false &&
        JSON.stringify(w.root.historyData) === historyBefore &&
        w.promptInput.text === composerBefore,
        { capture: w.root.selectionCapture, sends: w.flags.sendAttempts,
          command: w.askProc.command, composer: w.promptInput.text });

  // Step 3: reopen and try to Send with no fresh Include. Still nothing sent;
  // the old capture is not resurrected. Only a fresh Include then Send works.
  openPanel(w);
  check('step 3 reopen cannot resurrect the invalidated capture',
        w.root.selectionCapture === null && w.root.stagedCaptureRequestId === '' &&
        w.root.situationContextEnabled === false,
        { capture: w.root.selectionCapture, staged: w.root.stagedCaptureRequestId });
  const sendsBeforeRefusal = w.flags.sendAttempts;
  w.root.sendQuery('hello', '', false, true);
  check('step 3 Send without a fresh Include still refuses',
        w.flags.sendAttempts === sendsBeforeRefusal + 1 &&
        w.askProc.command === null && w.askProc.running === false,
        { command: w.askProc.command, running: w.askProc.running });

  w.root.fetchSituationContext(false);
  const freshRid = w.root.pendingCaptureRequestId;
  deliverInclude(w, freshRid, 'THREE-STEP-FRESH-SELECTION', 'three-step-fresh-capture');
  const snapshot = w.root.resolveSubmittedSnapshot(true);
  check('step 3 a fresh Include then stages and sends its own capture',
        freshRid !== rid && snapshot !== null &&
        JSON.parse(snapshot).text === 'THREE-STEP-FRESH-SELECTION',
        { old: rid, fresh: freshRid, snapshot: snapshot });
  w.root.sendQuery('hello', '', false, true);
  check('step 3 the fresh Send carries the fresh capture',
        w.askProc.running === true &&
        w.root.pendingStdinPayload.indexOf('THREE-STEP-FRESH-SELECTION') !== -1,
        { command: w.askProc.command });
})();

// 4. both ways the panel goes away drive the same opened-change transition.
//    The close button/IPC call root.close(); outside-click and Escape dismiss
//    by clearing panelController.open. Both set `opened` false.
if (!integration) {
(function closeAndDismissalBothEndConsent() {
  ['close', 'dismiss'].forEach(function(kind) {
    const w = makeWorld();
    openPanel(w);
    w.root.fetchSituationContext(false);
    const rid = w.root.pendingCaptureRequestId;
    // Both routes end at the same observable transition in the base Panel.
    w.root.opened = false;
    w.api.__onOpenedChanged();
    deliverInclude(w, rid, kind.toUpperCase() + '-SECRET', kind + '-capture');
    check(kind + ' ends capture consent and discards its reply',
          w.root.pendingCaptureRequestId === '' && w.root.selectionCapture === null &&
          w.root.situationContextEnabled === false && w.flags.sendAttempts === 0,
          { pending: w.root.pendingCaptureRequestId, capture: w.root.selectionCapture });
  });
})();
}

console.log('\n' + (failures === 0 ? 'capture close: ok' : 'capture close: ' + failures + ' failure(s)'));
process.exit(failures === 0 ? 0 : 1);
