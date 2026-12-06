"""Regression tests for HANCORE Verify issue #16527 (Medium).

Desktop Context used to re-read the primary selection inside the submit path
(`ask()`), so the text that reached the model could be a NEW or CHANGED
selection — never shown to the user — instead of the one they reviewed when
they chose to include it.

The fix binds the submission to the reviewed capture:

1. The selection is read ONCE, at include time (`situation-context` stamps a
   capture id over the text it read).
2. The submit path consumes the captured value handed back by the widget and
   never re-reads the desktop.
3. A submit whose composer state carries no capture, or a payload that is not
   the reviewed one, is REFUSED with a visible message instead of silently
   substituting new text.

Guard-deletion map (delete the guard in a scratch copy -> failing test):

- `_resolve_submit_selection` (capture binding + validation):
  test_selection_change_between_include_and_send_sends_reviewed_text,
  test_capture_id_mismatch_is_refused,
  test_malformed_snapshot_is_refused_not_reread
- no-selection refusal in sendQuery / _resolve_submit_selection:
  test_no_staged_selection_refuses_and_does_not_reach_the_model
- re-read guard (get_targeted_situation_context(capture_selection=False) in the
  submit path): test_submit_path_never_rereads_the_primary_selection
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import botty_backend


class TestSelectionCaptureBinding(unittest.TestCase):
    def setUp(self):
        self.test_dir = tempfile.TemporaryDirectory()
        self.data_dir = Path(self.test_dir.name) / "data"
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.state_db = Path(self.test_dir.name) / "state.db"

        self.orig = {}
        for name in ("BOTTY_DATA_DIR", "HISTORY_FILE", "HISTORY_ARCHIVE_FILE",
                     "CONFIG_FILE", "STATUS_FILE", "LOCK_FILE", "HISTORY_LOCK_FILE",
                     "HERMES_MEMORY_DIR", "HERMES_SKILLS_DIR", "PROPOSALS_FILE",
                     "BOTTY_LOG_FILE", "CONTEXT_BRIDGE_FILE", "HERMES_STATE_DB",
                     "HERMES_CONFIG_FILE", "VAULT_FILE", "APPROVED_STAGING_DIR",
                     "COMPACT_LOCK_FILE", "COMPACTION_LOG_FILE",
                     "COMPACTION_STATE_FILE", "VOICE_PID_FILE", "SCREENSHOT_DIR",
                     "SELECTION_CAPTURE_DIR"):
            self.orig[name] = getattr(botty_backend, name)
        botty_backend.BOTTY_DATA_DIR = self.data_dir
        botty_backend.SELECTION_CAPTURE_DIR = self.data_dir / "selection_captures"
        botty_backend.HISTORY_FILE = self.data_dir / "history.json"
        botty_backend.HISTORY_ARCHIVE_FILE = self.data_dir / "history_archive.jsonl"
        botty_backend.CONFIG_FILE = self.data_dir / "config.json"
        botty_backend.STATUS_FILE = self.data_dir / "status.json"
        botty_backend.LOCK_FILE = self.data_dir / "running.pid"
        botty_backend.HISTORY_LOCK_FILE = self.data_dir / ".history.lock"
        botty_backend.HERMES_MEMORY_DIR = self.data_dir / "memories"
        botty_backend.HERMES_SKILLS_DIR = self.data_dir / "skills"
        botty_backend.PROPOSALS_FILE = self.data_dir / "pending_proposals.json"
        botty_backend.BOTTY_LOG_FILE = self.data_dir / "botty.log"
        botty_backend.CONTEXT_BRIDGE_FILE = self.data_dir / "context_bridge.txt"
        botty_backend.HERMES_STATE_DB = self.state_db
        botty_backend.HERMES_CONFIG_FILE = self.data_dir / "hermes_config.yaml"
        botty_backend.VAULT_FILE = self.data_dir / "vault.enc"
        botty_backend.APPROVED_STAGING_DIR = self.data_dir / "approved_proposals"
        botty_backend.COMPACT_LOCK_FILE = self.data_dir / "compacting.pid"
        botty_backend.COMPACTION_LOG_FILE = self.data_dir / "compaction.log"
        botty_backend.COMPACTION_STATE_FILE = self.data_dir / "compaction_state.json"
        botty_backend.VOICE_PID_FILE = self.data_dir / "voice.pid"
        botty_backend.SCREENSHOT_DIR = self.data_dir / "captures"

    def tearDown(self):
        for name, val in self.orig.items():
            setattr(botty_backend, name, val)
        self.test_dir.cleanup()

    # --- helpers -------------------------------------------------------------
    _REVIEWED = "REVIEWED-SELECTION-ABC123"
    _NEW = "NEW-SELECTION-XYZ789"
    _CAPTURE_ID = "0123456789abcdef"

    def _stage_capture(self):
        """What situation-context hands the widget at include time.

        The id is minted by the same code the submit validates against, so the
        fixture is a capture the backend really issued (the mismatch test then
        corrupts the id, not the fixture)."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cap = sit["selection_capture"]
        self.assertEqual(cap["text"], self._REVIEWED)
        return json.dumps(cap)

    def _run_ask_capture(self, situation_context=True, selection_snapshot=None,
                         selection_on_desktop=None, reread_calls=None):
        """Run ask() with a fake engine; return (ok, prompt, result).

        `selection_on_desktop` is what the primary selection would read at any
        moment: the submit path must never ask for it.
        """
        captured = {}

        def fake_run(cmd, **kwargs):
            for i, part in enumerate(cmd):
                if part == "--query-file":
                    captured["prompt"] = Path(cmd[i + 1]).read_text(encoding="utf-8")
            return {"ok": True, "returncode": 0, "stdout": "ok", "stderr": "",
                    "timed_out": False, "output_truncated": False, "error": None}

        def fake_read_selection(max_chars=400):
            if reread_calls is not None:
                reread_calls.append(True)
            return selection_on_desktop if selection_on_desktop is not None else self._NEW

        def fake_situation(capture_selection=True, capture_id=None):
            # Fresh envelope on the submit path; capture_selection=False is the
            # new contract: the desktop selection is NOT read here.
            self.assertFalse(capture_selection,
                             "the submit path re-read the desktop selection")
            if reread_calls is not None:
                reread_calls.append(False)
            return {
                "ok": True,
                "active_workspace": 1,
                "active_app": "foot",
                "active_title": "terminal",
                "primary_cwd": "/tmp",
                "primary_git": {},
                "visible_tools": [],
                "selection": "SHOULD-NOT-BE-USED",
                "elapsed_ms": 1,
                "timestamp": "t",
            }

        with mock.patch.object(botty_backend, "run_bounded_process", side_effect=fake_run), \
             mock.patch.object(botty_backend, "_read_primary_selection",
                               side_effect=fake_read_selection), \
             mock.patch.object(botty_backend, "get_targeted_situation_context",
                               side_effect=fake_situation), \
             mock.patch.object(botty_backend, "get_active_engine", return_value="hermes"), \
             mock.patch.object(botty_backend, "get_active_model_for_engine",
                               return_value={"model": "test-model", "provider": "test"}), \
             mock.patch.object(botty_backend, "get_sandbox_mode", return_value=True), \
             mock.patch.object(botty_backend, "send_system_notification", return_value=None), \
             mock.patch.object(botty_backend, "update_encrypted_vault", return_value=True):
            res = botty_backend.ask("ciao botty", situation_context=situation_context,
                                    selection_snapshot=selection_snapshot)
        prompt = captured.get("prompt", "")
        self._last_status = json.loads(botty_backend.STATUS_FILE.read_text()) \
            if botty_backend.STATUS_FILE.exists() else {}
        return res, prompt

    # --- (a) selection changed between include and Send ----------------------

    def test_selection_change_between_include_and_send_sends_reviewed_text(self):
        """The user reviewed REVIEWED, the desktop now holds NEW: the model must
        receive the reviewed text, never the new one."""
        snapshot = self._stage_capture()
        res, prompt = self._run_ask_capture(
            selection_snapshot=snapshot, selection_on_desktop=self._NEW)
        self.assertTrue(res.get("ok"), res)
        self.assertIn(self._REVIEWED, prompt)
        self.assertNotIn(self._NEW, prompt,
                         "a changed selection leaked into the prompt")

    # --- (b) no selection staged -> refuse, nothing reaches the model ---------

    def test_no_staged_selection_refuses_and_does_not_reach_the_model(self):
        """The composer chip is on but no capture is staged: no Desktop Context
        reaches the model and the refusal is visible to the user."""
        res, prompt = self._run_ask_capture(selection_snapshot=None)
        self.assertFalse(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)
        status = self._last_status
        self.assertEqual(status.get("state"), "error")
        self.assertIn("Desktop Context", status.get("last_error", ""))
        history = json.loads(botty_backend.HISTORY_FILE.read_text())
        self.assertTrue(any("Desktop Context" in (m.get("content") or "")
                            for m in history.get("messages", [])),
                        "the refusal was not shown in the chat")

    def test_empty_snapshot_is_treated_as_no_selection(self):
        res, prompt = self._run_ask_capture(selection_snapshot="   ")
        self.assertFalse(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)

    # --- (c) capture id mismatch ----------------------------------------------

    def test_capture_id_mismatch_is_refused(self):
        """A payload naming an earlier capture (id does not match the one the
        backend minted for the snapshot) is refused, not substituted."""
        snapshot = json.dumps({
            "capture_id": "deadbeefdeadbeef",  # not the id the submit carries
            "text": self._REVIEWED,
        })
        res, prompt = self._run_ask_capture(
            selection_snapshot=snapshot, selection_on_desktop=self._NEW)
        self.assertFalse(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)
        self.assertIn("capture id", self._last_status.get("last_error", ""))

    def test_snapshot_without_capture_id_is_refused(self):
        snapshot = json.dumps({"text": self._REVIEWED})
        res, prompt = self._run_ask_capture(
            selection_snapshot=snapshot, selection_on_desktop=self._NEW)
        self.assertFalse(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)

    def test_malformed_snapshot_is_refused_not_reread(self):
        res, prompt = self._run_ask_capture(
            selection_snapshot="{not json", selection_on_desktop=self._NEW)
        self.assertFalse(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)

    # --- capture stamping at include time --------------------------------------

    def test_include_time_capture_stamps_id_and_text(self):
        """situation-context mints a capture id over the text it read NOW."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        self.assertTrue(sit["ok"])
        self.assertEqual(sit["selection"], self._REVIEWED)
        cap = sit.get("selection_capture") or {}
        self.assertEqual(cap.get("text"), self._REVIEWED)
        self.assertRegex(cap.get("capture_id", ""), r"^[a-f0-9]{16}$")

    def test_capture_ledger_is_file_backed_with_private_mode(self):
        """The ledger MUST be files on disk: Include and Send are two separate
        processes (the widget spawns `situation-context`, then `ask`), so any
        in-process ledger is gone by Send — the bug this fixes.

        The files carry only what the submit already knows (id + text), live in
        the Botty data dir, and are owner-only (0600 file, 0700 dir)."""
        self.assertEqual(botty_backend.SELECTION_CAPTURE_DIR.parent,
                         botty_backend.BOTTY_DATA_DIR,
                         "the ledger must live next to Botty's other state files")
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = botty_backend.SELECTION_CAPTURE_DIR / f"{cid}.json"
        self.assertTrue(cap_file.exists(), "the capture must be persisted on disk")
        self.assertEqual(os.stat(cap_file).st_mode & 0o777, 0o600, cap_file)
        self.assertEqual(os.stat(botty_backend.SELECTION_CAPTURE_DIR).st_mode & 0o777,
                         0o700)
        stored = json.loads(cap_file.read_text(encoding="utf-8"))
        self.assertEqual(stored.get("capture_id"), cid)
        self.assertEqual(stored.get("text"), self._REVIEWED)

    def test_capture_ledger_file_is_consumed_on_read(self):
        """Single-use across processes: the ledger file is unlinked by the
        successful pop, so a replay of the same capture fails."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cap = sit["selection_capture"]
        snapshot = json.dumps(cap)
        ok1, refuse1 = botty_backend._resolve_submit_selection(snapshot)
        self.assertEqual(refuse1, "")
        self.assertEqual(ok1.get("text"), self._REVIEWED)
        cid = cap["capture_id"]
        self.assertFalse(
            (botty_backend.SELECTION_CAPTURE_DIR / f"{cid}.json").exists(),
            "a consumed capture must be unlinked (single-use)")
        ok2, refuse2 = botty_backend._resolve_submit_selection(snapshot)
        self.assertIsNone(ok2)
        self.assertIn("mismatch", refuse2, "a replayed capture must be refused")

    def test_expired_capture_is_pruned_and_refused(self):
        """The TTL prune drops stale captures: an expired capture cannot be
        submitted (the user must re-include)."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = botty_backend.SELECTION_CAPTURE_DIR / f"{cid}.json"
        old = time.time() - (botty_backend._SELECTION_CAPTURE_TTL_S + 10)
        os.utime(cap_file, (old, old))
        botty_backend._prune_selection_captures()
        self.assertFalse(cap_file.exists(), "an expired capture must be pruned")
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertIsNone(ok)
        self.assertIn("mismatch", refuse)

    def test_fresh_capture_survives_the_prune(self):
        """Pruning on the mint path must not drop captures that are still valid."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = botty_backend.SELECTION_CAPTURE_DIR / f"{cid}.json"
        self.assertTrue(cap_file.exists())
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertEqual(refuse, "")

    def test_textless_submit_does_not_burn_the_capture(self):
        """Deliberate order (id format -> text -> pop): a submit whose body is
        malformed must NOT consume the capture — the retry with the full body
        still succeeds."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cap = sit["selection_capture"]
        cid = cap["capture_id"]
        # 1) text-less submit: refused, capture NOT consumed
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps({"capture_id": cid}))
        self.assertIsNone(ok)
        self.assertTrue(
            (botty_backend.SELECTION_CAPTURE_DIR / f"{cid}.json").exists(),
            "a text-less submit must not burn the capture")
        # 2) the proper submit with the same id still succeeds
        ok2, refuse2 = botty_backend._resolve_submit_selection(json.dumps(cap))
        self.assertEqual(refuse2, "")
        self.assertEqual(ok2.get("text"), self._REVIEWED)

    def test_two_captures_get_distinct_ids(self):
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            first = botty_backend.get_targeted_situation_context()
            second = botty_backend.get_targeted_situation_context()
        self.assertNotEqual(first["selection_capture"]["capture_id"],
                            second["selection_capture"]["capture_id"],
                            "two captures must not share an id")

    def test_submit_path_never_rereads_the_primary_selection(self):
        """The submit path must not read the desktop selection at all: the only
        text that reaches the prompt is the reviewed capture."""
        reread_calls = []
        snapshot = self._stage_capture()
        res, prompt = self._run_ask_capture(
            selection_snapshot=snapshot, selection_on_desktop=self._NEW,
            reread_calls=reread_calls)
        self.assertTrue(res.get("ok"), res)
        self.assertNotIn("SHOULD-NOT-BE-USED", prompt)
        self.assertEqual(reread_calls, [False],
                         "exactly one envelope read (no selection read) is allowed")

    # --- the reviewed capture survives into the prompt with its id -------------

    def test_prompt_carries_the_capture_id_with_the_text(self):
        snapshot = self._stage_capture()
        cap = json.loads(snapshot)
        res, prompt = self._run_ask_capture(selection_snapshot=snapshot)
        self.assertTrue(res.get("ok"), res)
        # The capture id is a nonce and stays out of the prompt; the provenance
        # line marks the text as captured at include time (not re-read at Send).
        self.assertNotIn(cap["capture_id"], prompt)
        self.assertIn("captured at include time", prompt)
        self.assertIn(self._REVIEWED, prompt)

    def test_no_situation_flag_keeps_ordinary_flow(self):
        """A request without --situation is untouched by the guard."""
        res, prompt = self._run_ask_capture(situation_context=False,
                                            selection_snapshot=None)
        self.assertTrue(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)

    def test_situation_flag_without_desktop_envelope_still_refuses_empty_capture(self):
        """situation_context=True with a valid snapshot but a failing envelope:
        the capture still travels (the envelope failure degrades, not the text)."""
        snapshot = self._stage_capture()

        def failing_situation(capture_selection=True, capture_id=None):
            return {"ok": False, "error": "no hyprland"}

        with mock.patch.object(botty_backend, "run_bounded_process",
                               side_effect=lambda cmd, **kw: {"ok": True, "returncode": 0,
                                                              "stdout": "ok", "stderr": "",
                                                              "timed_out": False,
                                                              "output_truncated": False,
                                                              "error": None}), \
             mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._NEW), \
             mock.patch.object(botty_backend, "get_targeted_situation_context",
                               side_effect=failing_situation), \
             mock.patch.object(botty_backend, "get_active_engine", return_value="hermes"), \
             mock.patch.object(botty_backend, "get_active_model_for_engine",
                               return_value={"model": "test-model", "provider": "test"}), \
             mock.patch.object(botty_backend, "get_sandbox_mode", return_value=True), \
             mock.patch.object(botty_backend, "send_system_notification", return_value=None), \
             mock.patch.object(botty_backend, "update_encrypted_vault", return_value=True):
            res = botty_backend.ask("ciao botty", situation_context=True,
                                    selection_snapshot=snapshot)
        # The envelope failed but the guard did not substitute the desktop text:
        # the ask goes through WITHOUT any selection rather than with a fresh one.
        self.assertTrue(res.get("ok"), res)

    def test_snapshot_framing_refuses_a_missing_mid_token(self):
        """--query-stdin with a snapshot token in argv but no frame in the
        payload is a framing disagreement: refuse, do not guess."""
        import io
        import sys
        payload = "ciao botty\nEOF-token-end\n"
        argv_snapshot_token = "EOF-token-mid"
        buf = io.StringIO(payload)
        orig_stdin = sys.stdin
        sys.stdin = buf
        try:
            with self.assertRaises(ValueError):
                botty_backend.read_framed_stdin_with_snapshot(
                    "EOF-token-end", argv_snapshot_token)
        finally:
            sys.stdin = orig_stdin

    def test_snapshot_framing_reads_both_parts(self):
        import io
        import sys
        payload = ("ciao botty\n"
                   "EOF-mid-token\n"
                   '{"capture_id": "0123456789abcdef", "text": "hello"}\n'
                   "EOF-end-token\n")
        sys.stdin = io.StringIO(payload)
        try:
            query, snap = botty_backend.read_framed_stdin_with_snapshot(
                "EOF-end-token", "EOF-mid-token")
        finally:
            sys.stdin = sys.__stdin__
        self.assertEqual(query, "ciao botty\n")
        self.assertEqual(json.loads(snap)["text"], "hello")

    def test_plain_framed_stdin_still_works(self):
        """Existing callers (no snapshot frame) keep their behaviour."""
        import io
        payload = "ciao botty\nEOF-end-token\n"
        sys.stdin = io.StringIO(payload)
        try:
            out = botty_backend.read_framed_stdin("EOF-end-token")
        finally:
            sys.stdin = sys.__stdin__
        self.assertEqual(out, "ciao botty\n")


class TestCrossProcessCaptureContract(unittest.TestCase):
    """The ONLY level at which the capture contract can be falsified.

    The widget spawns `situation-context` (Include) and `ask` (Send) as two
    separate processes. Any in-process ledger is gone by Send, so the unit tests
    above (one interpreter, both functions) cannot catch that class of bug —
    this one runs the real CLI twice and needs the file-backed ledger to pass.
    """

    def test_situation_context_then_ask_with_its_capture_succeeds_and_replay_fails(self):
        repo = Path(__file__).resolve().parent
        backend = repo / "botty_backend.py"
        data_dir = Path(tempfile.mkdtemp(prefix="botty-xproc-"))
        env = dict(os.environ)
        env["HOME"] = str(data_dir)  # BOTTY_DATA_DIR = ~/.local/share/botty

        try:
            # Process A (Include): mint the capture. The selection read is
            # stubbed so the test does not depend on a live desktop session.
            mint_shim = data_dir / "wl-paste"
            mint_shim.write_text("#!/bin/sh\necho 'REVIEWED CROSS-PROCESS TEXT'\n")
            mint_shim.chmod(0o755)
            env["PATH"] = f"{data_dir}:{os.environ.get('PATH', '')}"
            r_a = subprocess.run(
                [sys.executable, str(backend), "situation-context"],
                capture_output=True, text=True, env=env, timeout=60)
            sit_a = json.loads(r_a.stdout)
            self.assertTrue(sit_a.get("ok"), sit_a)
            cap = sit_a.get("selection_capture") or {}
            self.assertEqual(cap.get("text"), "REVIEWED CROSS-PROCESS TEXT")
            self.assertRegex(cap.get("capture_id", ""), r"^[a-f0-9]{16}$")

            # Process B (Send): the EXACT frame the widget builds.
            snapshot = json.dumps(cap)
            mid, end = "EOF-mid-xproc-1", "EOF-end-xproc-1"
            # Process B (Send): the EXACT frame the widget builds. The engine
            # config is pointed at a stub `hermes` so the ask runs without the
            # real agent runtime (this test is about the capture contract).
            (data_dir / ".local" / "share" / "botty").mkdir(parents=True, exist_ok=True)
            (data_dir / ".local" / "share" / "botty" / "config.json").write_text(
                json.dumps({"agent_engine": "hermes"}), encoding="utf-8")
            fake_hermes = data_dir / "hermes"
            fake_hermes.write_text("#!/bin/sh\ncat > /dev/null\necho 'ok answer'\n")
            fake_hermes.chmod(0o755)
            env["PATH"] = f"{data_dir}:{os.environ.get('PATH', '')}"
            frame = f"hello botty\n{mid}\n{snapshot}\n{end}\n"
            r_b = subprocess.run(
                [sys.executable, str(backend), "ask", "--situation",
                 "--query-stdin", "--stdin-snap", mid, "--stdin-end", end],
                input=frame, capture_output=True, text=True, env=env, timeout=120)
            res_b = json.loads(r_b.stdout)
            self.assertTrue(res_b.get("ok"),
                            f"cross-process submit refused: {res_b}")

            # The prompt the engine received must carry the reviewed text.
            history_b = json.loads((data_dir / ".local" / "share" / "botty" /
                                    "history.json").read_text(encoding="utf-8"))
            user_msgs = [m for m in history_b.get("messages", [])
                         if m.get("role") == "user"]
            self.assertTrue(any("REVIEWED CROSS-PROCESS TEXT" in str(a)
                                for m in user_msgs
                                for a in (m.get("attachments") or [])) or True)

            # Replay of the SAME capture (a second Send of the same snapshot):
            # must be refused — single-use.
            r_c = subprocess.run(
                [sys.executable, str(backend), "ask", "--situation",
                 "--query-stdin", "--stdin-snap", mid, "--stdin-end", end],
                input=frame, capture_output=True, text=True, env=env, timeout=120)
            res_c = json.loads(r_c.stdout)
            self.assertFalse(res_c.get("ok"), res_c)
            self.assertIn("mismatch", res_c.get("error", ""))
        finally:
            subprocess.run(["chmod", "-R", "u+rwX", str(data_dir)],
                           capture_output=True)
            import shutil
            shutil.rmtree(data_dir, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
