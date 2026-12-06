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

Guard-deletion map — EXECUTABLE, do not edit prose here: `tools/guard_sweep.py`
deletes each guard in a scratch copy, runs the NAMED test individually, and
asserts that test failed (tests-run next to tests-collected). This docstring
is a summary; the harness is the gate. Guards covered:

- file-backed capture store (store deleted -> capture never on disk):
  test_situation_context_then_ask_with_its_capture_succeeds_and_replay_fails
- consume-unlink (single-use; replay refused):
  test_capture_ledger_file_is_consumed_on_read
- hash binding (stored text checked against sha256):
  test_tampered_capture_file_is_refused
- no-selection refusal (empty snapshot):
  test_no_staged_selection_refuses_and_does_not_reach_the_model
- mismatch refusal (a REAL minted id carrying different text):
  test_real_id_with_different_text_is_refused
- no-reread (submit envelope reads with capture_selection=False):
  test_submit_path_never_rereads_the_primary_selection
- pop-last ordering (a text-less submit must not burn the capture):
  test_textless_submit_does_not_burn_the_capture
- fstat mode gate (0644 capture file refused):
  test_world_readable_capture_file_is_refused
- O_NOFOLLOW + pre-open lstat (symlink/FIFO planted at the name refused):
  test_symlinked_capture_file_is_refused
- TTL prune (expired capture refused): test_expired_capture_is_pruned_and_refused
- live-capture cap (stuck widget cannot fill the dir):
  test_live_capture_count_is_capped
- include reply echoes the include request id (a late reply cannot be bound):
  test_situation_context_reply_echoes_the_include_request_id
- capture id validated before it becomes a filename:
  test_cancel_capture_rejects_non_hex_id_before_path_use
- cancel-capture unlinks without reading the text:
  test_cancel_capture_unlinks_without_reading_the_text
- cancel-capture missing file is success:
  test_cancel_capture_missing_file_and_double_cancel_are_not_errors
- cancel-capture reports a real unlink failure:
  test_cancel_capture_reports_a_real_unlink_failure
- include stores under the widget capture id (so close can cancel it):
  test_include_time_capture_uses_the_widget_capture_id
"""
import hashlib
import io
import json
import os
import shutil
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
        # The ledger root prefers XDG_RUNTIME_DIR at call time. The ambient env
        # may point it somewhere unusable on this host (or not exist); the tests
        # own this path the way they own every other state dir, so a host
        # whose XDG_RUNTIME_DIR is unwritable cannot fail the fixtures.
        self.orig_xdg = os.environ.get("XDG_RUNTIME_DIR")
        os.environ["XDG_RUNTIME_DIR"] = str(self.data_dir / "xdg-run")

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
        # Restore the ambient XDG_RUNTIME_DIR the fixtures took over.
        if self.orig_xdg is None:
            os.environ.pop("XDG_RUNTIME_DIR", None)
        else:
            os.environ["XDG_RUNTIME_DIR"] = self.orig_xdg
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
        """A payload with an id NOBODY minted (forged/unknown) is refused, not
        substituted. The stronger case — a REAL minted id carrying different
        text — is test_real_id_with_different_text_is_refused."""
        snapshot = json.dumps({
            "capture_id": "deadbeefdeadbeefdeadbeefdeadbeef",  # forged: not minted
            "text": self._REVIEWED,
        })
        res, prompt = self._run_ask_capture(
            selection_snapshot=snapshot, selection_on_desktop=self._NEW)
        self.assertFalse(res.get("ok"), res)
        self.assertNotIn("Mouse Highlighted Text", prompt)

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

    def _capture_file(self, cid):
        return botty_backend._capture_file_path(cid)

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
        self.assertRegex(cap.get("capture_id", ""), r"^[0-9a-f]{32}$")

    def test_situation_context_reply_echoes_the_include_request_id(self):
        """The reply carries the request id the widget minted, so the widget can
        prove this capture belongs to the include action it is waiting on."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend._situation_context_payload("capture-request-A")
        self.assertTrue(sit.get("ok"), sit)
        self.assertEqual(sit.get("request_id"), "capture-request-A")

    def test_include_time_capture_uses_the_widget_capture_id(self):
        """The widget mints the 32-hex ledger id at include time and passes it
        to situation-context, so a close knows which file to unlink even while
        the reply is in flight."""
        rid = "capture-request-fixture-1"
        cid = "12" * 16
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend._situation_context_payload(rid, cid)
        self.assertEqual(sit["selection_capture"]["capture_id"], cid)
        cap_file = self._capture_file(cid)
        self.assertTrue(cap_file.exists())
        result = botty_backend._cancel_selection_capture(cid)
        self.assertEqual(result, {"ok": True, "removed": True})
        self.assertFalse(cap_file.exists())

    def test_situation_context_failure_reply_still_echoes_request_id(self):
        """A failed include is also bound to its request: the widget must be
        able to tell this failure belongs to the include it is waiting on."""
        with mock.patch.object(botty_backend, "get_targeted_situation_context",
                               side_effect=RuntimeError("no desktop")):
            sit = botty_backend._situation_context_payload("capture-request-B")
        self.assertFalse(sit.get("ok"), sit)
        self.assertEqual(sit.get("request_id"), "capture-request-B")
        self.assertIn("Desktop Context", sit.get("error", ""))

    def test_capture_ledger_is_file_backed_with_private_mode(self):
        """The ledger MUST be files on disk: Include and Send are two separate
        processes (the widget spawns `situation-context`, then `ask`), so any
        in-process ledger is gone by Send — the bug this fixes.

        The files carry only what the submit already knows (id + text + hash),
        live under XDG_RUNTIME_DIR when set (per-user tmpfs, cleared at logout)
        with BOTTY_DATA_DIR as fallback, and are owner-only (0600 file, 0700
        dir)."""
        self.assertEqual(botty_backend.SELECTION_CAPTURE_DIR.parent,
                         botty_backend.BOTTY_DATA_DIR,
                         "the fallback ledger must live next to Botty's other state files")
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        self.assertTrue(cap_file.exists(), "the capture must be persisted on disk")
        self.assertEqual(os.stat(cap_file).st_mode & 0o777, 0o600, cap_file)
        self.assertEqual(os.stat(cap_file.parent).st_mode & 0o777, 0o700)
        stored = json.loads(cap_file.read_text(encoding="utf-8"))
        self.assertEqual(stored.get("capture_id"), cid)
        self.assertEqual(stored.get("text"), self._REVIEWED)
        self.assertEqual(stored.get("sha256"),
                         hashlib.sha256(self._REVIEWED.encode("utf-8")).hexdigest(),
                         "the stored text must be hash-bound")

    def test_ledger_prefers_xdg_runtime_dir(self):
        """XDG_RUNTIME_DIR (per-user tmpfs, cleared at logout) is the primary
        ledger home; BOTTY_DATA_DIR is only the fallback."""
        xdg_root = self.data_dir / "xdg-run"
        with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(xdg_root)}):
            self.assertEqual(botty_backend._selection_capture_root(),
                             xdg_root / "meviusisback.botty" / "selection_captures")
            with mock.patch.object(botty_backend, "_read_primary_selection",
                                   return_value=self._REVIEWED), \
                 mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
                sit = botty_backend.get_targeted_situation_context()
            cid = sit["selection_capture"]["capture_id"]
            self.assertTrue((xdg_root / "meviusisback.botty" / "selection_captures" / f"{cid}.json").exists())
            # ...and the submit consumes from the SAME root.
            ok, refuse = botty_backend._resolve_submit_selection(
                json.dumps(sit["selection_capture"]))
            self.assertEqual(refuse, "")
            self.assertFalse((xdg_root / "meviusisback.botty" / "selection_captures" / f"{cid}.json").exists())

    def test_ledger_falls_back_to_data_dir_without_xdg(self):
        env = {k: v for k, v in os.environ.items() if k != "XDG_RUNTIME_DIR"}
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(botty_backend._selection_capture_root(),
                             botty_backend.SELECTION_CAPTURE_DIR)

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
            self._capture_file(cid).exists(),
            "a consumed capture must be unlinked (single-use)")
        ok2, refuse2 = botty_backend._resolve_submit_selection(snapshot)
        self.assertIsNone(ok2)
        self.assertIn("already used", refuse2, "a replayed capture must be refused")

    def test_real_id_with_different_text_is_refused(self):
        """The mismatch case that matters: a REAL minted capture submitted with
        different text than the one stored under that id (not the forged-id
        case). The hash binding makes this a refusal."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cap = dict(sit["selection_capture"])
        cap["text"] = "TAMPERED-TEXT"
        ok, refuse = botty_backend._resolve_submit_selection(json.dumps(cap))
        self.assertIsNone(ok)
        self.assertIn("mismatch", refuse)

    def test_expired_capture_is_refused_on_consume(self):
        """TTL enforced ON THE CONSUME PATH, not only by the prune: an expired
        capture that the prune has not reached yet is refused (and unlinked) by
        the consume attempt itself — a capture from hours ago cannot be sent
        with no Include in between. The refusal text names expiry."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        # Age the file PAST the TTL but do NOT run the prune: the consume path
        # must enforce the TTL itself (this is what distinguishes the real
        # guard from "prune happened to run").
        old = time.time() - (botty_backend._SELECTION_CAPTURE_TTL_S + 10)
        os.utime(cap_file, (old, old))
        # Isolate the consume path: the prune running at the start of the pop
        # would delete the file on its own, which would hide a missing TTL
        # check inside _pop_selection_capture. With the prune disabled here,
        # only the consume-time TTL can refuse the aged capture.
        with mock.patch.object(botty_backend, "_prune_selection_captures"):
            ok, refuse = botty_backend._resolve_submit_selection(
                json.dumps(sit["selection_capture"]))
        self.assertIsNone(ok)
        self.assertIn("expired", refuse)
        self.assertFalse(cap_file.exists(),
                         "an expired capture must be unlinked, not left to linger")

    def test_expired_capture_is_pruned_and_refused(self):
        """The TTL prune drops stale captures so they never accumulate."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        old = time.time() - (botty_backend._SELECTION_CAPTURE_TTL_S + 10)
        os.utime(cap_file, (old, old))
        botty_backend._prune_selection_captures()
        self.assertFalse(cap_file.exists(), "an expired capture must be pruned")
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertIsNone(ok)
        self.assertIn("expired", refuse)

    def test_fresh_capture_survives_the_prune(self):
        """Pruning on the mint path must not drop captures that are still valid."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        self.assertTrue(cap_file.exists())
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertEqual(refuse, "")

    def test_cancel_capture_unlinks_without_reading_the_text(self):
        """cancel-capture removes the file by name; its contents are never
        parsed, so even a non-JSON file at the ledger name is unlinked."""
        cid = "ab" * 16
        cap_file = self._capture_file(cid)
        cap_file.parent.mkdir(parents=True, exist_ok=True)
        cap_file.write_bytes(b"NOT JSON AND MUST NEVER BE READ")
        os.chmod(cap_file, 0o600)
        result = botty_backend._cancel_selection_capture(cid)
        self.assertEqual(result, {"ok": True, "removed": True})
        self.assertFalse(cap_file.exists())

    def test_cancel_capture_rejects_non_hex_id_before_path_use(self):
        """An id must be 32 lowercase hex before it becomes a filename; a
        traversal/other form is refused with a fixed message."""
        for bad in ("../../etc/passwd", "abc", "AB" * 16, "g" * 32):
            result = botty_backend._cancel_selection_capture(bad)
            self.assertFalse(result.get("ok"), (bad, result))
            self.assertEqual(result.get("error"),
                             "Invalid capture id: expected 32 hexadecimal characters.")

    def test_cancel_capture_missing_file_and_double_cancel_are_not_errors(self):
        """Double close, or a Send that already consumed the capture, must not
        read as a failure: a missing file is success."""
        cid = "cd" * 16
        stderr = io.StringIO()
        with mock.patch.object(sys, "stderr", stderr):
            first = botty_backend._cancel_selection_capture(cid)
            second = botty_backend._cancel_selection_capture(cid)
        self.assertEqual(first, {"ok": True, "removed": False})
        self.assertEqual(second, {"ok": True, "removed": False})
        self.assertEqual(stderr.getvalue(), "")

        # Already consumed by Send: resolve pops the file, a later cancel is
        # still a clean no-op.
        self.assertTrue(botty_backend._store_selection_capture(cid, self._REVIEWED))
        ok, refuse = botty_backend._resolve_submit_selection(json.dumps({
            "capture_id": cid, "text": self._REVIEWED}))
        self.assertEqual(refuse, "")
        self.assertEqual(botty_backend._cancel_selection_capture(cid),
                         {"ok": True, "removed": False})

    def test_cancel_capture_reports_a_real_unlink_failure(self):
        """A real unlink failure (a directory at the ledger name) is the one
        case that says something, and it stays on stderr."""
        cid = "ef" * 16
        cap_file = self._capture_file(cid)
        cap_file.parent.mkdir(parents=True, exist_ok=True)
        cap_file.mkdir()
        stderr = io.StringIO()
        with mock.patch.object(sys, "stderr", stderr):
            result = botty_backend._cancel_selection_capture(cid)
        self.assertFalse(result.get("ok"), result)
        self.assertIn("could not cancel the selection capture", stderr.getvalue())
        cap_file.rmdir()

    def test_tampered_capture_file_is_refused(self):
        """A capture whose text does not match its stored hash (edited on disk)
        is refused: the hash is what binds the id to the text."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        tampered = json.loads(cap_file.read_text(encoding="utf-8"))
        tampered["text"] = "SWAPPED-ON-DISK"
        cap_file.write_text(json.dumps(tampered), encoding="utf-8")
        os.chmod(cap_file, 0o600)
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps({"capture_id": cid, "text": "SWAPPED-ON-DISK"}))
        self.assertIsNone(ok)

    def test_world_readable_capture_file_is_refused(self):
        """A 0644 capture file does not pass the fstat gate (mode, uid, nlink):
        the capture is treated as not found, never consumed."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        os.chmod(cap_file, 0o644)
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertIsNone(ok)
        self.assertIn("already used, expired, or not found", refuse)

    def test_symlinked_capture_file_is_refused(self):
        """A symlink planted at the capture name must not be followed
        (O_NOFOLLOW): the capture reads as not found."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        target = cap_file.parent / f"{cid}.target"
        target.write_text(json.dumps({
            "capture_id": cid, "text": self._REVIEWED,
            "sha256": hashlib.sha256(self._REVIEWED.encode()).hexdigest()}),
            encoding="utf-8")
        # The target is otherwise a perfectly consumable capture; only the
        # symlink at the ledger name must refuse it. Leaving it 0644 would
        # refuse for the OTHER reason (mode gate) and hide a missing NOFOLLOW.
        os.chmod(target, 0o600)
        cap_file.unlink()
        cap_file.symlink_to(target)
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertIsNone(ok)

    def test_fifo_capture_file_is_refused(self):
        """A FIFO planted at the capture name is not a regular file: the fstat
        gate refuses it (and the read blocks on nothing)."""
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        cid = sit["selection_capture"]["capture_id"]
        cap_file = self._capture_file(cid)
        cap_file.unlink()
        os.mkfifo(cap_file)
        ok, refuse = botty_backend._resolve_submit_selection(
            json.dumps(sit["selection_capture"]))
        self.assertIsNone(ok)

    def test_live_capture_count_is_capped(self):
        """A stuck widget looping Include must not fill the ledger dir: the NEXT
        mint prunes down to the cap (the just-written file always survives)."""
        ids = []
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            for _ in range(botty_backend._MAX_LIVE_SELECTION_CAPTURES + 3):
                sit = botty_backend.get_targeted_situation_context()
                ids.append(sit["selection_capture"]["capture_id"])
        # The last mint wrote one file; the prune of the NEXT mint would leave
        # at most the cap. Verify by pruning once more.
        botty_backend._prune_selection_captures()
        live = list(botty_backend._selection_capture_root().glob("*.json"))
        self.assertLessEqual(len(live), botty_backend._MAX_LIVE_SELECTION_CAPTURES)
        # And the newest id is still consumable.
        ok, refuse = botty_backend._resolve_submit_selection(json.dumps({
            "capture_id": ids[-1], "text": self._REVIEWED}))
        self.assertEqual(refuse, "")

    def test_failed_capture_store_reports_on_stderr(self):
        """A store failure is NOT silent: a stderr line names the problem and
        the location, so a later 'capture not found' refusal is debuggable as a
        storage failure rather than a mystery."""
        # Point the ledger at an unwritable location (a file where the dir
        # should be) and include: the store must fail AND say so.
        blocker = self.data_dir / "not-a-dir"
        blocker.write_text("i am a file", encoding="utf-8")
        stderr = io.StringIO()
        with mock.patch.object(botty_backend, "_selection_capture_root",
                               return_value=blocker), \
             mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}), \
             mock.patch.object(sys, "stderr", stderr):
            sit = botty_backend.get_targeted_situation_context()
        cap = sit["selection_capture"]
        # The mint returned a capture, but the file cannot exist: submit refuses.
        ok, refuse = botty_backend._resolve_submit_selection(json.dumps(cap))
        self.assertIsNone(ok)
        self.assertIn("already used, expired, or not found", refuse)
        # The store failure itself is on stderr, naming the problem and path.
        note = stderr.getvalue()
        self.assertIn("could not persist the selection capture", note)
        self.assertIn(str(blocker), note)

    def test_capture_store_location_is_reported(self):
        """The situation-context payload names which ledger location is in
        force (XDG primary, data-dir fallback) — no silent whichever-exists."""
        xdg = os.environ.get("XDG_RUNTIME_DIR")
        with mock.patch.object(botty_backend, "_read_primary_selection",
                               return_value=self._REVIEWED), \
             mock.patch.object(botty_backend, "hypr_ipc_query", return_value={}):
            sit = botty_backend.get_targeted_situation_context()
        self.assertEqual(sit.get("capture_store"),
                         str(botty_backend._selection_capture_root()))
        self.assertEqual(sit["capture_store"],
                         str(botty_backend._selection_capture_root()))
        if xdg:
            # With XDG_RUNTIME_DIR set, that is the primary location.
            self.assertEqual(sit["capture_store"],
                             str(Path(xdg) / "meviusisback.botty" / "selection_captures"))
        else:
            # Without it, the fallback is used AND named as such.
            self.assertEqual(sit["capture_store"],
                             str(botty_backend.SELECTION_CAPTURE_DIR))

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
            self._capture_file(cid).exists(),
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

    def test_situation_flag_without_desktop_envelope_still_carries_reviewed_text(self):
        """situation_context=True with a valid snapshot but a failing envelope:
        the REVIEWED capture still reaches the prompt (the envelope failure
        degrades, it never mints or drops the reviewed text)."""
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
            captured = {}

            def fake_run(cmd, **kwargs):
                for i, part in enumerate(cmd):
                    if part == "--query-file":
                        captured["prompt"] = Path(cmd[i + 1]).read_text(encoding="utf-8")
                return {"ok": True, "returncode": 0, "stdout": "ok", "stderr": "",
                        "timed_out": False, "output_truncated": False, "error": None}

            with mock.patch.object(botty_backend, "run_bounded_process",
                                   side_effect=fake_run):
                res = botty_backend.ask("ciao botty", situation_context=True,
                                        selection_snapshot=snapshot)
        # The envelope failed but the guard did not substitute the desktop text:
        # the ask goes through WITH the reviewed capture, never a fresh read.
        self.assertTrue(res.get("ok"), res)
        prompt = captured.get("prompt", "")
        self.assertIn(self._REVIEWED, prompt,
                      "the reviewed capture must reach the ask, not be dropped")
        self.assertNotIn(self._NEW, prompt,
                         "the envelope failure must not mint the desktop text")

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
        # The subprocess pair must use THE SAME private ledger: the ambient
        # XDG_RUNTIME_DIR may point somewhere unusable on this host (read-only
        # home), so the test owns it like it owns HOME.
        env["XDG_RUNTIME_DIR"] = str(data_dir / "xdg-run")

        try:
            # Process A (Include): mint the capture. The selection read is
            # stubbed so the test does not depend on a live desktop session.
            # The stub returns DIFFERENT text per call: the Include read sees
            # REVIEWED, any LATER read (a submit-path reread) would see NEW —
            # so a prompt carrying NEW is a caught regression, not a pass.
            mint_shim = data_dir / "wl-paste"
            mint_shim.write_text(
                "#!/bin/sh\n"
                "if [ -f " + str(data_dir / ".included") + " ]; then\n"
                "  echo 'NEW-SELECTION-CHANGED-AFTER-INCLUDE'\n"
                "else\n"
                "  touch " + str(data_dir / ".included") + "\n"
                "  echo 'REVIEWED CROSS-PROCESS TEXT'\n"
                "fi\n")
            mint_shim.chmod(0o755)
            env["PATH"] = f"{data_dir}:{os.environ.get('PATH', '')}"
            r_a = subprocess.run(
                [sys.executable, str(backend), "situation-context"],
                capture_output=True, text=True, env=env, timeout=60)
            sit_a = json.loads(r_a.stdout)
            self.assertTrue(sit_a.get("ok"), sit_a)
            cap = sit_a.get("selection_capture") or {}
            self.assertEqual(cap.get("text"), "REVIEWED CROSS-PROCESS TEXT")
            self.assertRegex(cap.get("capture_id", ""), r"^[0-9a-f]{32}$")

            # Process B (Send): the EXACT frame the widget builds.
            snapshot = json.dumps(cap)
            mid, end = "EOF-mid-xproc-1", "EOF-end-xproc-1"
            # Process B (Send): the EXACT frame the widget builds. The engine
            # config is pointed at a stub `hermes` that DUMPS ITS STDIN (the
            # prompt) to a file, so the test can assert what the model would
            # actually have received.
            (data_dir / ".local" / "share" / "botty").mkdir(parents=True, exist_ok=True)
            (data_dir / ".local" / "share" / "botty" / "config.json").write_text(
                json.dumps({"agent_engine": "hermes"}), encoding="utf-8")
            prompt_file = data_dir / "prompt.txt"
            fake_hermes = data_dir / "hermes"
            # The backend hands the prompt over as `--query-file <path>` (never
            # argv/stdin), so the stub copies THAT file — what the engine would
            # actually have read — into the probe file.
            fake_hermes.write_text(
                "#!/bin/sh\n"
                'for i in "$@"; do case "$prev" in --query-file) cat "$i" > '
                + str(prompt_file) + " ;; esac; prev=\"$i\"; done\n"
                "echo 'ok answer'\n")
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

            # The prompt the engine ACTUALLY received must carry the reviewed
            # text (not the current desktop selection) — the half of the
            # contract the finding is about. This assertion is falsifiable:
            # the stub writes the real stdin the engine would have consumed.
            prompt_b = prompt_file.read_text(encoding="utf-8")
            self.assertIn("REVIEWED CROSS-PROCESS TEXT", prompt_b,
                          "the reviewed capture never reached the model prompt")
            self.assertNotIn("NEW-SELECTION-CHANGED-AFTER-INCLUDE", prompt_b,
                             "the submit path re-read the changed desktop selection")

            # Replay of the SAME capture (a second Send of the same snapshot):
            # must be refused — single-use.
            r_c = subprocess.run(
                [sys.executable, str(backend), "ask", "--situation",
                 "--query-stdin", "--stdin-snap", mid, "--stdin-end", end],
                input=frame, capture_output=True, text=True, env=env, timeout=120)
            res_c = json.loads(r_c.stdout)
            self.assertFalse(res_c.get("ok"), res_c)
            self.assertIn("already used", res_c.get("error", ""))
        finally:
            subprocess.run(["chmod", "-R", "u+rwX", str(data_dir)],
                           capture_output=True)
            import shutil
            shutil.rmtree(data_dir, ignore_errors=True)


class TestQMLSubmitPathWiring(unittest.TestCase):
    """The widget half of the contract, as far as statics can reach.

    Panel.qml cannot run headless here, but the failure mode of the FIRST
    review round — a revert of sendQuery keeping the suite green — is catchable
    structurally: the staged capture must exist, the send must carry it, the
    chip-without-capture send must be refused locally (durably), and both IPC
    verbs must stage before sending. Each assertion names the wiring it pins.
    """

    @classmethod
    def setUpClass(cls):
        cls.src = (Path(botty_backend.__file__).resolve().parent / "Panel.qml").read_text(encoding="utf-8")

    def test_selection_capture_is_staged_from_the_situation_collector(self):
        # Include-time staging: the collector stores {capture_id, text}.
        self.assertIn("property var selectionCapture: null", self.src)
        self.assertIn("data.selection_capture.capture_id", self.src)
        self.assertIn("root.selectionCapture = {", self.src)

    def test_send_carries_the_staged_capture_over_stdin(self):
        # The submit builds the snapshot from the staged capture...
        self.assertIn("function resolveSubmittedSnapshot", self.src)
        self.assertIn("JSON.stringify({ capture_id:", self.src)
        # ...and ships it behind a mid-token on the SAME stdin frame (never argv).
        self.assertIn("--stdin-snap", self.src)
        self.assertIn("stdinPayload += snapToken", self.src)

    def test_send_consumes_the_staged_capture(self):
        # After a send the capture is spent: a stale one must not ride a later
        # request.
        self.assertIn("root.selectionCapture = null", self.src)
        self.assertGreaterEqual(self.src.count("root.selectionCapture = null"), 9,
                                "the capture must be dropped on send AND on every chip toggle-off")

    def test_chipless_send_is_refused_locally_and_durably(self):
        # The composer chip on with no staged capture: refuse BEFORE spawning
        # the ask, and persist the refusal (toast alone was replaced by the
        # next status poll — the silent-drop reading).
        self.assertIn("if (sit && !snapshotPayload) {", self.src)
        self.assertIn("local-refusal", self.src)
        self.assertIn("refuseProc", self.src)

    def test_ipc_capture_verbs_stage_a_capture_before_sending(self):
        # Both IPC handlers (meviusisback.botty and botty targets): captureAndAsk
        # stages the include-time capture first, then sends with the composer
        # flag on — it must not send with no capture (that would refuse).
        self.assertEqual(self.src.count("root.pendingIpcQuery = String(query || \"\")"), 2,
                         "both IPC captureAndAsk verbs must stage the query")
        self.assertIn("if (root.pendingIpcQuery.length > 0) {", self.src)

    # --- round-two finding (a): stale/failed includes must not reach Send ----

    def test_include_reply_is_bound_to_the_request_that_started_it(self):
        # A request id is minted for every include and passed to the backend...
        self.assertIn('property string pendingCaptureRequestId: ""', self.src)
        self.assertIn('var rid = root.newCaptureRequestId()', self.src)
        self.assertIn('"--request-id", rid', self.src)
        # ...and a reply is adopted only when it echoes the pending id.
        self.assertIn("function captureReplyMatches(data)", self.src)
        self.assertIn('String(data.request_id || "") === String(root.pendingCaptureRequestId)',
                      self.src)

    def test_a_reply_for_an_earlier_include_is_discarded_before_adoption(self):
        # Order matters: the mismatch return is BEFORE the only assignment that
        # can stage a capture. Reply A arriving after include B started cannot
        # overwrite B's pending composer state.
        check = self.src.index("if (!root.captureReplyMatches(data)) return")
        adopt = self.src.index("root.selectionCapture = {", check)
        self.assertLess(check, adopt,
                        "a mismatched request id must return before staging its capture")

    def test_new_include_clears_the_earlier_capture_and_ipc_query(self):
        # Starting include B drops A's staged capture immediately; a manual
        # include also drops an IPC query whose capture never came back.
        self.assertIn('root.selectionCapture = null\n'
                      '    root.stagedCaptureRequestId = ""\n'
                      '    if (isIpc !== true) {', self.src)
        self.assertIn('root.pendingIpcQuery = ""\n'
                      '      root.pendingIpcRequestId = ""', self.src)

    def test_failed_include_clears_the_capture_and_is_visible(self):
        # Failure is not a silent no-op: it clears the pending capture/IPC query
        # and persists a refusal the user can see.
        self.assertIn("Desktop Context not captured: the include request failed.",
                      self.src)
        self.assertIn('root.pendingIpcQuery = ""', self.src)
        self.assertIn('root.pendingIpcRequestId = ""', self.src)
        self.assertIn('refuseProc.command = ["python3", root.scriptPath(), '
                      '"local-refusal", "--message", refusal]', self.src)

    def test_send_requires_a_capture_from_an_include_request(self):
        # resolveSubmittedSnapshot refuses a capture with no request id or one
        # that is not the staged include request.
        self.assertIn('String(cap.request_id) !== String(root.stagedCaptureRequestId || "")',
                      self.src)
        self.assertIn("request_id: rid", self.src)
        self.assertIn('root.stagedCaptureRequestId = rid', self.src)

    # --- round-three finding: closing the panel ends capture consent --------

    def test_close_with_a_capture_in_flight_discards_the_late_reply(self):
        """Executable close-late-reply-reopen-include cycle (class 1).

        The harness lifts the real functions and signal handlers out of
        Panel.qml and drives them: close while the include reply is in flight,
        deliver it afterwards, reopen, try to send, then Include afresh. It
        fails on the pre-fix tree, where the pending request survived the close.
        """
        node = shutil.which("node") or "/usr/bin/node"
        self.assertTrue(os.path.exists(node), "node is required for the QML harness")
        script = Path(__file__).with_name("test_panel_capture_close.js")
        panel = Path(__file__).with_name("Panel.qml")
        result = subprocess.run([node, str(script), str(panel)],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0,
                         "capture-close harness failed:\n" + result.stdout + result.stderr)

    def test_close_and_dismissal_end_capture_consent(self):
        # Both the close button/IPC and outside-click/Escape dismissal flip the
        # same opened transition, so consent must end there, not only in a
        # close-specific path.
        close_handler = self.src[self.src.index("onOpenedChanged:"):
                                 self.src.index("onIsProcessingChanged:")]
        self.assertIn("root.endCaptureConsent()", close_handler)
        self.assertIn("function endCaptureConsent()", self.src)
        end = self.src[self.src.index("function endCaptureConsent()"):
                       self.src.index("function fetchSituationContext")]
        # The pending request id (via the existing cancel helper), the staged
        # capture and the Include chip's state all go with the close.
        self.assertIn("root.cancelPendingCaptureRequest()", end)
        self.assertIn("root.situationContextEnabled = false", end)
        self.assertIn("root.situationData = null", end)
        cancel = self.src[self.src.index("function cancelPendingCaptureRequest()"):
                          self.src.index("function endCaptureConsent()")]
        self.assertIn('root.pendingCaptureRequestId = ""', cancel)
        self.assertIn('root.stagedCaptureRequestId = ""', cancel)
        self.assertIn("root.selectionCapture = null", cancel)


class TestQMLCloseUnlinksStoredCapture(unittest.TestCase):
    """The amended class-1 gate, end to end: Panel.qml close + real ledger.

    One scenario, three steps: close with a capture in flight, deliver the late
    reply, reopen and Send. The Panel half is the real code lifted by the JS
    harness; the stored-capture half is the real backend CLI, so the file that
    the include minted must be gone after the close.
    """

    def test_three_step_close_late_reply_reopen_send(self):
        node = shutil.which("node") or "/usr/bin/node"
        self.assertTrue(os.path.exists(node), "node is required for the QML harness")
        script = Path(__file__).with_name("test_panel_capture_close.js")
        panel = Path(__file__).with_name("Panel.qml")
        backend = Path(botty_backend.__file__).resolve()

        with tempfile.TemporaryDirectory() as td:
            scratch = Path(td)
            old_xdg = os.environ.get("XDG_RUNTIME_DIR")
            old_dir = botty_backend.SELECTION_CAPTURE_DIR
            os.environ["XDG_RUNTIME_DIR"] = str(scratch / "xdg-run")
            botty_backend.SELECTION_CAPTURE_DIR = scratch / "fallback-captures"
            try:
                rid = "capture-qml-three-step"
                cid = "ac" * 16
                text = "REVIEWED-THREE-STEP-TEXT"
                self.assertTrue(botty_backend._store_selection_capture(cid, text))
                cap_file = botty_backend._capture_file_path(cid)
                self.assertTrue(cap_file.exists())

                env = dict(os.environ)
                env["BOTTY_TEST_BACKEND"] = str(backend)
                env["BOTTY_TEST_REQUEST_ID"] = rid
                env["BOTTY_TEST_CAPTURE_ID"] = cid
                env["BOTTY_TEST_CAPTURE_FILE"] = str(cap_file)
                result = subprocess.run([node, str(script), str(panel)],
                                        capture_output=True, text=True,
                                        timeout=60, env=env)
                self.assertEqual(result.returncode, 0,
                                 "three-step capture-close harness failed:\n"
                                 + result.stdout + result.stderr)
                self.assertIn("step 1 close removes the stored capture file",
                              result.stdout)
                self.assertIn("step 2 late reply stages nothing",
                              result.stdout)
                self.assertIn("step 3 Send without a fresh Include still refuses",
                              result.stdout)
                # The close really removed the ledger file.
                self.assertFalse(cap_file.exists())

                # Double close after the file is already gone is a clean no-op.
                self.assertEqual(botty_backend._cancel_selection_capture(cid),
                                 {"ok": True, "removed": False})

                # A capture already consumed by a successful Send also cancels
                # as a no-op, never as an error.
                self.assertTrue(botty_backend._store_selection_capture(cid, text))
                ok, refuse = botty_backend._resolve_submit_selection(json.dumps({
                    "capture_id": cid, "text": text}))
                self.assertEqual(refuse, "")
                self.assertEqual(botty_backend._cancel_selection_capture(cid),
                                 {"ok": True, "removed": False})
            finally:
                botty_backend.SELECTION_CAPTURE_DIR = old_dir
                if old_xdg is None:
                    os.environ.pop("XDG_RUNTIME_DIR", None)
                else:
                    os.environ["XDG_RUNTIME_DIR"] = old_xdg


if __name__ == "__main__":
    unittest.main()
