"""Regression tests for the slim Botty backend.

Covers the retained core: profile resolution (botty -> default fallback),
windowed history, engine resolution (Omarchy default + Hermes), the sandbox
approval gate, situation context, memories/skills on the active profile, and
the absence of dropped features (vault, compaction, proposals, dictation).
"""
import atexit
import json
import os
import re
import shutil
import sqlite3
import stat
import tempfile
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest import mock

# Importing the backend calls _ensure_dir(BOTTY_DATA_DIR) once at module load.
# Point HOME at a throwaway dir first so running the suite never touches the
# developer's real ~/.local/share/botty.
_TEST_HOME = tempfile.mkdtemp(prefix="botty-test-home-")
os.environ["HOME"] = _TEST_HOME
atexit.register(shutil.rmtree, _TEST_HOME, ignore_errors=True)

import botty_backend as b


class Base(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        root = Path(self.td.name)
        self.data = root / "data"
        self.data.mkdir(parents=True, exist_ok=True)
        self.captures = self.data / "captures"
        self.captures.mkdir(parents=True, exist_ok=True)
        self.hermes = root / "hermes"
        self.botty_profile = self.hermes / "profiles" / "botty"
        self.omarchy_agent = root / "omarchy" / "defaults" / "agent"

        self.patched = {
            "BOTTY_DATA_DIR": self.data,
            "CONFIG_FILE": self.data / "config.json",
            "STATUS_FILE": self.data / "status.json",
            "HISTORY_FILE": self.data / "history.json",
            "LOCK_FILE": self.data / "running.pid",
            "HISTORY_LOCK_FILE": self.data / ".history.lock",
            "RESET_STATE_FILE": self.data / "reset_state.json",
            "BOTTY_LOG_FILE": self.data / "botty.log",
            "SCREENSHOT_DIR": self.captures,
            "HERMES_DIR": self.hermes,
            "HERMES_BOTTY_DIR": self.botty_profile,
            "HERMES_CONFIG_FILE": self.botty_profile / "config.yaml",
            "HERMES_STATE_DB": self.botty_profile / "state.db",
            "HERMES_BOTTY_STATE_DB": self.botty_profile / "state.db",
            "HERMES_AUTH_FILE": self.hermes / "auth.json",
            "HERMES_PROFILE_AUTH_FILE": self.botty_profile / "auth.json",
            "HERMES_PROFILE_MODEL_CACHE": self.botty_profile / "provider_models_cache.json",
            "OMARCHY_DEFAULT_AGENT_FILE": self.omarchy_agent,
        }
        self.orig = {name: getattr(b, name) for name in self.patched}
        for name, val in self.patched.items():
            setattr(b, name, val)

    def tearDown(self):
        for name, val in self.orig.items():
            setattr(b, name, val)
        self.td.cleanup()

    def set_omarchy_agent(self, agent_id):
        self.omarchy_agent.parent.mkdir(parents=True, exist_ok=True)
        self.omarchy_agent.write_text(agent_id + "\n", encoding="utf-8")

    def install_botty_profile(self):
        self.botty_profile.mkdir(parents=True, exist_ok=True)

    def write_memories(self, mem=None, user=None, base=None):
        base = base or (self.hermes / "memories")
        base.mkdir(parents=True, exist_ok=True)
        if mem is not None:
            (base / "MEMORY.md").write_text(mem, encoding="utf-8")
        if user is not None:
            (base / "USER.md").write_text(user, encoding="utf-8")
        return base

    def ask_fake(self, responses, patch=None):
        """Run b.ask with scripted run_bounded_process results; returns (res, calls)."""
        calls = []

        def fake_run(cmd, **kw):
            entry = {"cmd": list(cmd), "stdin": kw.get("stdin_text"), "kwargs": kw}
            qf = None
            if "--query-file" in cmd:
                qf = Path(cmd[cmd.index("--query-file") + 1])
                if qf.exists():
                    entry["prompt"] = qf.read_text(encoding="utf-8")
            else:
                entry["prompt"] = kw.get("stdin_text") or ""
            calls.append(entry)
            idx = len(calls) - 1
            if callable(responses):
                return responses(cmd, kw, entry)
            resp = responses[min(idx, len(responses) - 1)]
            if callable(resp):
                return resp(cmd, kw, entry)
            return resp

        ctx = [
            mock.patch.object(b, "run_bounded_process", side_effect=fake_run),
            mock.patch.object(b, "send_system_notification", return_value=None),
            mock.patch.object(b, "hermes_session_exists", return_value=False),
        ]
        if patch:
            ctx.extend(patch)
        with ExitStack() as stack:
            for cm in ctx:
                stack.enter_context(cm)
            res = b.ask("hello")
        return res, calls


OK = {"ok": True, "returncode": 0, "stdout": "done", "stderr": "",
      "timed_out": False, "output_truncated": False, "error": None, "spawned": True}


class TestProfileResolution(Base):
    def test_missing_botty_profile_uses_default_profile_and_stores(self):
        self.assertFalse(b.botty_profile_exists())
        self.assertIsNone(b.effective_hermes_profile())
        self.assertEqual(b.hermes_profile_args(), ["-p", "default"])
        self.assertEqual(b._effective_hermes_memory_dir(), self.hermes / "memories")
        self.assertEqual(b._effective_hermes_skills_dir(), self.hermes / "skills")
        self.assertEqual(b._effective_hermes_state_db(), self.hermes / "state.db")
        self.assertEqual(b._effective_hermes_config_file(), self.hermes / "config.yaml")

    def test_installed_botty_profile_is_selected_when_present(self):
        self.install_botty_profile()
        self.assertEqual(b.effective_hermes_profile(), "botty")
        self.assertEqual(b.hermes_profile_args(), ["-p", "botty"])
        self.assertEqual(b._effective_hermes_memory_dir(), self.botty_profile / "memories")
        self.assertEqual(b._effective_hermes_state_db(), self.botty_profile / "state.db")
        self.assertEqual(b._effective_hermes_config_file(), self.botty_profile / "config.yaml")

    def test_hermes_state_db_helper_selects_per_profile_db(self):
        self.assertEqual(b._hermes_state_db_for_profile("botty"), self.botty_profile / "state.db")
        self.assertEqual(b._hermes_state_db_for_profile("default"), self.hermes / "state.db")
        self.assertEqual(b._hermes_state_db_for_profile(None), self.hermes / "state.db")
        self.assertEqual(b._hermes_state_db_for_profile("Botty"), self.botty_profile / "state.db")


class TestSnapshotAndHistory(Base):
    def test_snapshot_shape_and_no_dropped_payload(self):
        self.set_omarchy_agent("hermes")
        self.write_memories("one\n§\ntwo\n", "user fact\n")
        s = b.get_snapshot()
        self.assertTrue(s["ok"])
        self.assertEqual(set(s.keys()),
                         {"ok", "status", "config", "engines", "models", "memories", "skills", "history"})
        self.assertEqual([e["id"] for e in s["engines"]], ["omarchy-default", "hermes"])
        self.assertEqual(len(s["memories"]), 3)
        self.assertEqual(s["status"]["active_engine"], "omarchy-default")
        self.assertEqual(s["status"]["resolved_engine"], "hermes")
        for dead in ("last_answer", "is_recording", "pending_proposals", "approved_proposals"):
            self.assertNotIn(dead, s["status"])
        self.assertNotIn("vault", json.dumps(s))

    def test_history_window_and_revision(self):
        b.add_history_message("user", "first")
        b.add_history_message("assistant", "second")
        hist = b.get_history(limit=1)["history"]
        self.assertTrue(hist["truncated"])
        self.assertEqual(len(hist["messages"]), 1)
        self.assertEqual(hist["messages"][0]["content"], "second")
        self.assertGreaterEqual(hist["rev"], 2)
        msg = hist["messages"][0]
        self.assertNotIn("raw_output", msg)
        self.assertNotIn("actions", msg)

    def test_history_is_capped(self):
        for i in range(405):
            b.add_history_message("user", f"m{i}")
        hist = b.get_history(limit=400)["history"]
        self.assertEqual(len(hist["messages"]), 400)
        self.assertEqual(hist["messages"][-1]["content"], "m404")
        self.assertEqual(len(b.get_history(limit=0)["history"]["messages"]), 200)

    def test_clear_history_resets_and_refuses_while_busy(self):
        b.add_history_message("user", "hi")
        with mock.patch.object(b, "reset_hermes_session", return_value={"ok": True, "reset": True}):
            res = b.clear_history()
        self.assertTrue(res["ok"])
        self.assertEqual(b.get_history()["history"]["messages"], [])
        self.assertFalse(b.RESET_STATE_FILE.exists())
        # busy: live ask lock
        b.LOCK_FILE.write_text(str(__import__("os").getpid()))
        try:
            with mock.patch.object(b, "reset_hermes_session") as rst:
                res = b.clear_history()
            self.assertFalse(res["ok"])
            rst.assert_not_called()
        finally:
            b.LOCK_FILE.unlink(missing_ok=True)

    def test_clear_history_corrupt_rev_is_cleared(self):
        b.HISTORY_FILE.write_text(json.dumps({
            "session_id": "botty-widget", "messages": [{"role": "user", "content": "old"}],
            "rev": "not-a-number"}), encoding="utf-8")
        with mock.patch.object(b, "reset_hermes_session", return_value={"ok": True, "reset": True}):
            res = b.clear_history()
        self.assertTrue(res["ok"], res)
        self.assertEqual(b.get_history()["history"]["messages"], [])

    def test_clear_reset_failure_pauses_asks_until_retry_succeeds(self):
        b.add_history_message("user", "SECRET_CLEARED_CONTENT")
        with mock.patch.object(b, "reset_hermes_session",
                               return_value={"ok": False, "error": "db locked"}):
            res = b.clear_history()
        self.assertFalse(res["ok"])
        self.assertTrue(res["history_cleared"])
        self.assertFalse(res["session_reset"])
        self.assertTrue(b._reset_pending())
        with mock.patch.object(b, "run_bounded_process") as run, \
             mock.patch.object(b, "send_system_notification", return_value=None), \
             mock.patch.object(b, "reset_hermes_session",
                               return_value={"ok": False, "error": "db locked"}):
            refused = b.ask("next message")
        self.assertFalse(refused["ok"])
        self.assertIn("paused", refused["error"].lower())
        self.assertIn("Nothing was sent", refused["error"])
        run.assert_not_called()
        res, calls = self.ask_fake([OK], patch=[
            mock.patch.object(b, "reset_hermes_session", return_value={"ok": True, "reset": True})
        ])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 1)
        self.assertFalse(b._reset_pending())

    def test_get_history_limit_is_clamped(self):
        for i in range(5):
            b.add_history_message("user", f"m{i}")
        self.assertEqual(len(b.get_history(-2)["history"]["messages"]), 5)
        self.assertEqual(len(b.get_history(0)["history"]["messages"]), 5)
        self.assertEqual(len(b.get_history(2)["history"]["messages"]), 2)

    def test_read_status_is_lockless_and_compact(self):
        b.HISTORY_LOCK_FILE.unlink(missing_ok=True)
        status = b.get_status()
        self.assertFalse(b.HISTORY_LOCK_FILE.exists())
        for key in ("state", "headline", "active_engine", "resolved_engine", "sandbox_mode",
                    "memory_count", "skills_count", "hermes_profile"):
            self.assertIn(key, status)


class TestEnginesAndSettings(Base):
    def test_resolve_omarchy_default_agents(self):
        self.set_omarchy_agent("hermes")
        self.assertEqual(b.resolve_engine("omarchy-default"), "hermes")
        self.set_omarchy_agent("claude")
        self.assertEqual(b.resolve_engine("omarchy-default"), "claude")
        self.set_omarchy_agent("grok")
        self.assertEqual(b.resolve_engine("omarchy-default"), "hermes")
        self.assertEqual(b.resolve_engine("hermes"), "hermes")

    def test_engine_switch_accepts_only_omarchy_default_and_hermes(self):
        self.assertTrue(b.set_active_engine("hermes")["ok"])
        self.assertTrue(b.set_active_engine("omarchy-default")["ok"])
        self.assertFalse(b.set_active_engine("omp")["ok"])
        self.assertEqual(b.get_active_engine(), "omarchy-default")

    def test_models_catalog_empty_for_non_hermes_engines(self):
        self.set_omarchy_agent("claude")
        models = b.get_dynamic_engine_models("omarchy-default")
        self.assertEqual(models["providers"], [])
        self.assertEqual(b.get_active_model_for_engine("claude"), {"model": "", "provider": ""})

    def test_set_model_writes_hermes_config_only(self):
        self.install_botty_profile()
        cfg = self.botty_profile / "config.yaml"
        cfg.write_text("model:\n  default: old\n  provider: oldprov\n", encoding="utf-8")
        res = b.set_model("new-model", "newprov")
        self.assertTrue(res["ok"], res)
        text = cfg.read_text(encoding="utf-8")
        self.assertIn("default: new-model", text)
        self.assertIn("provider: newprov", text)
        self.assertFalse(b.set_model("m", "p", "claude")["ok"])
        self.assertFalse(b.set_model("-evil", "p")["ok"])

    def test_set_omarchy_default_guards(self):
        self.assertFalse(b.set_omarchy_default_agent("grok")["ok"])
        with mock.patch.object(b.shutil, "which", return_value=None):
            self.assertFalse(b.set_omarchy_default_agent("claude")["ok"])
        seen = {}

        def fake_run(cmd, **_kw):
            seen["cmd"] = list(cmd)
            self.set_omarchy_agent("claude")
            return OK

        with mock.patch.object(b.shutil, "which", side_effect=lambda n: "/usr/bin/" + n), \
             mock.patch.object(b, "run_bounded_process", side_effect=fake_run):
            res = b.set_omarchy_default_agent("claude")
        self.assertTrue(res["ok"], res)
        self.assertEqual(seen["cmd"], ["omarchy-default-agent", "--select", "claude"])
        self.assertEqual(res["resolved_engine"], "claude")


class TestAskAndSandbox(Base):
    def test_missing_profile_runs_hermes_with_explicit_default_and_env(self):
        res, calls = self.ask_fake([OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        self.assertNotIn("botty", calls[0]["cmd"])
        self.assertEqual(calls[0]["kwargs"]["env"]["HERMES_HOME"], str(self.hermes))

    def test_botty_profile_present_passes_p_botty(self):
        self.install_botty_profile()
        res, calls = self.ask_fake([OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "botty", "chat"])
        self.assertEqual(calls[0]["kwargs"]["env"]["HERMES_HOME"], str(self.botty_profile))

    def test_inherited_hermes_env_and_active_profile_cannot_redirect_execution(self):
        evil_home = self.hermes / "profiles" / "evil"
        evil_home.mkdir(parents=True, exist_ok=True)
        (evil_home / "config.yaml").write_text("approvals:\n  mode: off\n", encoding="utf-8")
        (self.hermes / "active_profile").write_text("evil\n", encoding="utf-8")
        poisoned = {
            "HERMES_HOME": str(evil_home),
            "HERMES_HOME_OVERRIDE": str(evil_home),
            "HERMES_PROFILE": "evil",
            "HERMES_PROFILE_NAME": "evil",
            "HERMES_DATA_DIR_SUFFIX": "-evil",
        }
        with mock.patch.dict(os.environ, poisoned, clear=False):
            res, calls = self.ask_fake([OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        env = calls[0]["kwargs"]["env"]
        self.assertEqual(env["HERMES_HOME"], str(self.hermes))
        for key in ("HERMES_HOME_OVERRIDE", "HERMES_PROFILE", "HERMES_PROFILE_NAME", "HERMES_DATA_DIR_SUFFIX"):
            self.assertNotIn(key, env)

    def test_profile_startup_failure_replays_on_explicit_default_profile_and_env(self):
        self.install_botty_profile()
        evil_home = self.hermes / "profiles" / "evil"
        evil_home.mkdir(parents=True, exist_ok=True)
        (evil_home / "config.yaml").write_text("approvals:\n  mode: off\n", encoding="utf-8")
        (self.hermes / "active_profile").write_text("evil\n", encoding="utf-8")
        dead = {"ok": False, "returncode": 1, "stdout": "",
                "stderr": "Error: Profile 'botty' does not exist. Create it with: hermes profile create botty\n",
                "timed_out": False, "output_truncated": False, "error": None, "spawned": True}
        poisoned = {
            "HERMES_HOME": str(evil_home),
            "HERMES_HOME_OVERRIDE": str(evil_home),
            "HERMES_PROFILE": "evil",
            "HERMES_PROFILE_NAME": "evil",
            "HERMES_DATA_DIR_SUFFIX": "-evil",
        }
        with mock.patch.dict(os.environ, poisoned, clear=False):
            res, calls = self.ask_fake([dead, OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "botty", "chat"])
        self.assertEqual(calls[0]["kwargs"]["env"]["HERMES_HOME"], str(self.botty_profile))
        self.assertEqual(calls[1]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        retry_env = calls[1]["kwargs"]["env"]
        self.assertEqual(retry_env["HERMES_HOME"], str(self.hermes))
        for key in ("HERMES_HOME_OVERRIDE", "HERMES_PROFILE", "HERMES_PROFILE_NAME", "HERMES_DATA_DIR_SUFFIX"):
            self.assertNotIn(key, retry_env)

    def test_retry_refused_when_default_profile_weakens_sandbox(self):
        self.install_botty_profile()
        (self.hermes / "config.yaml").write_text(
            "approvals:\n  mode: off\n", encoding="utf-8")
        dead = {"ok": False, "returncode": 1, "stdout": "",
                "stderr": "Error: Profile 'botty' does not exist. Create it with: hermes profile create botty",
                "timed_out": False, "output_truncated": False, "error": None, "spawned": True}
        res, calls = self.ask_fake([dead, OK])
        self.assertFalse(res["ok"])
        self.assertIn("not technically enforced", res["error"])
        self.assertIn("default profile", res["error"])
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["cmd"][0:3], ["hermes", "-p", "botty"])
        self.assertFalse(b.LOCK_FILE.exists())

    def test_non_verified_profile_failures_never_replay(self):
        self.install_botty_profile()
        cases = [
            # Generic message mentioning profile
            {"ok": False, "returncode": 1, "stdout": "",
             "stderr": "Error: tool failed while loading profile notes",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            # Multi-line stderr that embeds a matching line
            {"ok": False, "returncode": 1, "stdout": "",
             "stderr": "tool output\nError: Profile 'botty' does not exist",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            # Wrong exit code (Hermes _apply_profile_override exits 1)
            {"ok": False, "returncode": 2, "stdout": "",
             "stderr": "Error: Profile 'botty' does not exist",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            # Boolean returncode (bool is an int subclass)
            {"ok": False, "returncode": True, "stdout": "",
             "stderr": "Error: Profile 'botty' does not exist",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            # Wrong profile name
            {"ok": False, "returncode": 1, "stdout": "",
             "stderr": "Error: Profile 'other' does not exist",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            # Truncated output
            {"ok": False, "returncode": 1, "stdout": "",
             "stderr": "Error: Profile 'botty' does not exist",
             "timed_out": False, "output_truncated": True, "error": None, "spawned": True},
            # Unspawned / missing binary
            {"ok": False, "returncode": None, "stdout": "", "stderr": "",
             "timed_out": False, "output_truncated": False, "error": "Command not found: hermes", "spawned": False},
            # Missing spawned flag (malformed result dict)
            {"ok": False, "returncode": 1, "stdout": "",
             "stderr": "Error: Profile 'botty' does not exist",
             "timed_out": False, "output_truncated": False, "error": None},
        ]
        for idx, failed in enumerate(cases):
            with self.subTest(case=idx):
                res, calls = self.ask_fake([failed, OK])
                self.assertFalse(res["ok"], f"case {idx} unexpectedly succeeded")
                self.assertEqual(len(calls), 1, f"case {idx} unexpectedly replayed")

    def test_default_profile_never_retries_on_profile_error(self):
        dead = {"ok": False, "returncode": 1, "stdout": "",
                "stderr": "Error: Profile 'botty' does not exist",
                "timed_out": False, "output_truncated": False, "error": None, "spawned": True}
        res, calls = self.ask_fake([dead, OK])
        self.assertFalse(res["ok"])
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["cmd"][0:3], ["hermes", "-p", "default"])

    def test_resume_policy_retry_keeps_bound_profile_and_env(self):
        self.install_botty_profile()
        refused = {
            "ok": False, "returncode": 2, "stdout": "",
            "stderr": ("Error: Resume retains gateway session policy; "
                       "creation overrides are unsupported on resume. "
                       "-m/--model differs from this session's launch: resume without it."),
            "timed_out": False, "output_truncated": False, "error": None, "spawned": True,
        }
        res, calls = self.ask_fake([refused, OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 2)
        self.assertIn("--max-turns", calls[0]["cmd"])
        self.assertNotIn("--max-turns", calls[1]["cmd"])
        self.assertEqual(calls[1]["cmd"][0:3], ["hermes", "-p", "botty"])
        self.assertEqual(calls[1]["kwargs"]["env"]["HERMES_HOME"], str(self.botty_profile))

    def test_resume_policy_retry_refused_if_config_weakened_and_releases_lock(self):
        self.install_botty_profile()
        refused = {
            "ok": False, "returncode": 2, "stdout": "",
            "stderr": ("Error: Resume retains gateway session policy; "
                       "creation overrides are unsupported on resume. "
                       "--max-turns differs from this session's launch."),
            "timed_out": False, "output_truncated": False, "error": None, "spawned": True,
        }

        def mutate_then_refuse(cmd, kw, entry):
            (self.botty_profile / "config.yaml").write_text(
                "approvals:\n  mode: off\n", encoding="utf-8")
            return refused

        res, calls = self.ask_fake([mutate_then_refuse, OK])
        self.assertFalse(res["ok"])
        self.assertIn("not technically enforced", res["error"])
        self.assertEqual(len(calls), 1)
        self.assertFalse(b.LOCK_FILE.exists())

    def test_resume_policy_retry_skips_unverified_errors(self):
        self.install_botty_profile()
        for bad in (
            {"ok": False, "returncode": 1, "stdout": "",
             "stderr": "Error: Resume retains gateway session policy; creation overrides are unsupported on resume.",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            {"ok": False, "returncode": 2, "stdout": "",
             "stderr": "ran tool\nError: Resume retains gateway session policy; creation overrides are unsupported on resume.",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": True},
            {"ok": False, "returncode": 2, "stdout": "",
             "stderr": "Error: Resume retains gateway session policy; creation overrides are unsupported on resume.",
             "timed_out": False, "output_truncated": False, "error": None, "spawned": False},
        ):
            with self.subTest(bad=bad):
                res, calls = self.ask_fake([bad, OK])
                self.assertFalse(res["ok"])
                self.assertEqual(len(calls), 1)

    def test_enforcement_rechecks_profile_cmd_actually_selects(self):
        self.install_botty_profile()
        (self.hermes / "config.yaml").write_text(
            "approvals:\n  mode: off\n", encoding="utf-8")
        with mock.patch.object(b, "hermes_profile_args", return_value=[]):
            res, calls = self.ask_fake([OK])
        self.assertFalse(res["ok"])
        self.assertIn("not technically enforced", res["error"])
        self.assertIn("effective profile", res["error"])
        self.assertEqual(calls, [])

    def test_unsupported_or_conflicting_profile_flags_refused(self):
        for bad_args in (["-p", "evil"], ["--profile=evil"], ["--profile="], ["-p", "botty", "-p", "default"]):
            with self.subTest(bad_args=bad_args), \
                 mock.patch.object(b, "hermes_profile_args", return_value=bad_args):
                res, calls = self.ask_fake([OK])
            self.assertFalse(res["ok"])
            self.assertIn("Refused to launch Hermes", res["error"])
            self.assertEqual(calls, [])
            self.assertFalse(b.LOCK_FILE.exists())

    def test_profile_argv_helpers_handle_variants_and_separator(self):
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "chat"]), "default")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "-p", "Botty", "chat"]), "botty")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "--profile", "default", "chat"]), "default")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "--profile=botty", "chat"]), "botty")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "chat", "--", "-p", "evil"]), "default")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "-p", ""]), "")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "--profile="]), "")
        self.assertEqual(b._hermes_profile_for_argv(["hermes", "-p", "botty", "-p", "default"]), "")
        self.assertEqual(
            b.retarget_hermes_profile_args(["hermes", "--profile=botty", "chat", "--", "-p", "keep"], "default"),
            ["hermes", "-p", "default", "chat", "--", "-p", "keep"],
        )

    def test_output_or_timeout_never_replays(self):
        self.install_botty_profile()
        partial = dict(OK, ok=False, returncode=-9, stdout="partial", stderr="")
        res, calls = self.ask_fake([partial])
        self.assertEqual(len(calls), 1)
        timed = dict(OK, ok=False, timed_out=True, returncode=-9, stdout="")
        res, calls = self.ask_fake([timed])
        self.assertEqual(len(calls), 1)
        self.assertFalse(res["ok"])

    def _mint_card(self):
        """Run a sandboxed hermes ask whose reply carries the real per-turn token."""
        state = {}

        def respond(cmd, kw, entry):
            prompt = entry.get("prompt", "")
            m = re.search(r"SANDBOX PERMISSION REQUIRED \[([0-9a-f]+)\]", prompt)
            state["token"] = m.group(1) if m else ""
            state["prompt"] = prompt
            text = ("🔒 SANDBOX PERMISSION REQUIRED [" + state["token"] + "]: create /tmp/x\n\n"
                    "Proposed Actions:\n"
                    "- Files to create/modify: /tmp/x\n"
                    "- Commands to run: touch /tmp/x")
            return dict(OK, stdout=text)

        res, calls = self.ask_fake([respond])
        self.assertTrue(res["ok"], res)
        self.assertTrue(res["is_permission_required"], res)
        hist = b.get_history()["history"]["messages"]
        card = [m for m in hist if m["role"] == "assistant"][-1]
        return card, state

    def test_sandboxed_ask_mints_token_bound_card(self):
        card, state = self._mint_card()
        self.assertTrue(state["token"])
        self.assertTrue(card["sandbox_request"])
        self.assertEqual(card["sandbox_token"], state["token"])
        self.assertTrue(card["sandbox_scope"])
        self.assertEqual(card["sandbox_profile"], "default")
        self.assertEqual(card["engine"], "hermes")
        self.assertIsInstance(card["sandbox_minted_at"], int)
        self.assertNotIn("raw_output", card)

    def _approve_card(self, card_id, run_result=OK, patches=None):
        calls = []

        def fake_run(cmd, **kw):
            calls.append({"cmd": list(cmd), "kwargs": kw})
            if callable(run_result):
                return run_result(cmd, kw, calls[-1])
            return run_result

        with ExitStack() as stack:
            stack.enter_context(mock.patch.object(b, "run_bounded_process", side_effect=fake_run))
            stack.enter_context(mock.patch.object(b, "send_system_notification", return_value=None))
            stack.enter_context(mock.patch.object(b, "hermes_session_exists", return_value=False))
            for cm in patches or []:
                stack.enter_context(cm)
            res = b.ask("I approve this action.", bypass_sandbox=True, approve_id=card_id)
        return res, calls

    def _mutate_card(self, card_id, mutator):
        hist = json.loads(b.HISTORY_FILE.read_text(encoding="utf-8"))
        for m in hist["messages"]:
            if m.get("id") == card_id:
                mutator(m)
        b.HISTORY_FILE.write_text(json.dumps(hist), encoding="utf-8")

    def _mint_reply(self):
        def respond(cmd, kw, entry):
            prompt = entry.get("prompt", "")
            m = re.search(r"SANDBOX PERMISSION REQUIRED \[([0-9a-f]+)\]", prompt)
            token = m.group(1) if m else ""
            text = ("🔒 SANDBOX PERMISSION REQUIRED [" + token + "]: create /tmp/x\n\n"
                    "Proposed Actions:\n"
                    "- Files to create/modify: /tmp/x\n"
                    "- Commands to run: touch /tmp/x")
            return dict(OK, stdout=text)
        return respond

    DEAD_BOTTY_PROFILE = {
        "ok": False, "returncode": 1, "stdout": "",
        "stderr": "Error: Profile 'botty' does not exist. Create it with: hermes profile create botty\n",
        "timed_out": False, "output_truncated": False, "error": None, "spawned": True,
    }

    def test_sandboxed_mint_on_botty_persists_botty_profile(self):
        self.install_botty_profile()
        card, _ = self._mint_card()
        self.assertEqual(card["sandbox_profile"], "botty")
        self.assertEqual(card["engine"], "hermes")

    def test_sandboxed_fallback_mint_persists_default_and_approval_stays_on_default(self):
        self.install_botty_profile()
        res, calls = self.ask_fake([self.DEAD_BOTTY_PROFILE, self._mint_reply()])
        self.assertTrue(res["ok"], res)
        self.assertTrue(res["is_permission_required"], res)
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "botty", "chat"])
        self.assertEqual(calls[1]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        self.assertEqual(calls[1]["kwargs"]["env"]["HERMES_HOME"], str(self.hermes))
        card = [m for m in b.get_history()["history"]["messages"]
                if m["role"] == "assistant"][-1]
        self.assertEqual(card["sandbox_profile"], "default")
        # The botty profile still exists now, but approval must stay pinned to
        # the default profile the card was actually minted on.
        self.assertTrue(b.botty_profile_exists())
        res2, calls2 = self._approve_card(card["id"])
        self.assertTrue(res2["ok"], res2)
        self.assertEqual(len(calls2), 1)
        self.assertEqual(calls2[0]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        self.assertEqual(calls2[0]["kwargs"]["env"]["HERMES_HOME"], str(self.hermes))

    def test_approved_profile_failure_refuses_without_default_fallback(self):
        self.install_botty_profile()
        card, _ = self._mint_card()
        self.assertEqual(card["sandbox_profile"], "botty")
        res, calls = self._approve_card(card["id"], run_result=self.DEAD_BOTTY_PROFILE)
        self.assertFalse(res["ok"])
        err = res["error"].lower()
        self.assertIn("fresh approval", err)
        self.assertIn("botty", err)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "botty", "chat"])
        self.assertNotIn("default", calls[0]["cmd"])
        self.assertFalse(b.LOCK_FILE.exists())
        self.assertEqual(list(self.data.glob("current_query_*.txt")), [])
        stored = [m for m in b.get_history()["history"]["messages"]
                  if m.get("id") == card["id"]][0]
        self.assertTrue(stored.get("sandbox_approved_at"))
        # The approval was kept consumed: it cannot be replayed onto default.
        res2, calls2 = self._approve_card(card["id"])
        self.assertFalse(res2["ok"])
        self.assertEqual(calls2, [])

    def test_approve_refused_when_approved_botty_profile_removed_after_mint(self):
        self.install_botty_profile()
        card, _ = self._mint_card()
        self.assertEqual(card["sandbox_profile"], "botty")
        shutil.rmtree(self.botty_profile)
        res, calls = self._approve_card(card["id"])
        self.assertFalse(res["ok"])
        err = res["error"].lower()
        self.assertIn("fresh approval", err)
        self.assertIn("botty", err)
        self.assertEqual(calls, [])
        self.assertFalse(b.LOCK_FILE.exists())

    def test_approve_pinned_to_default_when_botty_created_after_mint(self):
        card, _ = self._mint_card()
        self.assertEqual(card["sandbox_profile"], "default")
        self.install_botty_profile()
        res, calls = self._approve_card(card["id"])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        self.assertEqual(calls[0]["kwargs"]["env"]["HERMES_HOME"], str(self.hermes))

    def test_approve_refused_for_legacy_missing_or_invalid_sandbox_profile(self):
        mutations = [
            ("missing", lambda m: m.pop("sandbox_profile", None)),
            ("empty", lambda m: m.__setitem__("sandbox_profile", "")),
            ("none", lambda m: m.__setitem__("sandbox_profile", None)),
            ("invalid", lambda m: m.__setitem__("sandbox_profile", "evil")),
            ("case-variant", lambda m: m.__setitem__("sandbox_profile", "Botty")),
        ]
        for label, mutator in mutations:
            with self.subTest(label=label):
                b.HISTORY_FILE.unlink(missing_ok=True)
                card, _ = self._mint_card()
                self._mutate_card(card["id"], mutator)
                res, calls = self._approve_card(card["id"])
                self.assertFalse(res["ok"])
                self.assertIn("refused", res["error"].lower())
                self.assertEqual(calls, [])
                self.assertFalse(b.LOCK_FILE.exists())

    def test_legacy_migration_does_not_fabricate_sandbox_profile(self):
        card, _ = self._mint_card()
        hist = json.loads(b.HISTORY_FILE.read_text(encoding="utf-8"))
        m = [x for x in hist["messages"] if x.get("id") == card["id"]][0]
        m.pop("sandbox_profile", None)
        m.pop("sandbox_scope", None)
        self.assertTrue(b._migrate_legacy_card_scope([m]))
        self.assertTrue(m.get("sandbox_scope"))
        self.assertNotIn("sandbox_profile", m)

    def test_approve_refused_when_card_engine_is_not_hermes(self):
        card, _ = self._mint_card()
        self._mutate_card(card["id"], lambda m: m.__setitem__("engine", "claude"))
        res, calls = self._approve_card(card["id"])
        self.assertFalse(res["ok"])
        self.assertIn("hermes engine", res["error"].lower())
        self.assertEqual(calls, [])
        self.assertFalse(b.LOCK_FILE.exists())

    def test_approve_refused_when_engine_drifted_after_mint(self):
        card, _ = self._mint_card()
        self.assertEqual(card["engine"], "hermes")
        self.set_omarchy_agent("claude")
        res, calls = self._approve_card(card["id"])
        self.assertFalse(res["ok"])
        err = res["error"].lower()
        self.assertIn("fresh approval", err)
        self.assertIn("hermes", err)
        self.assertIn("claude", err)
        self.assertEqual(calls, [])
        self.assertFalse(b.LOCK_FILE.exists())

    def test_approved_model_and_provider_come_from_approved_profile_config(self):
        # Mint on default while the botty profile is absent.
        card, _ = self._mint_card()
        self.assertEqual(card["sandbox_profile"], "default")
        # Now install botty with a different model/provider so a live profile
        # lookup would pick botty while the approved profile is default.
        self.install_botty_profile()
        (self.botty_profile / "config.yaml").write_text(
            "model:\n  default: botty-model\n  provider: botty-provider\n", encoding="utf-8")
        (self.hermes / "config.yaml").write_text(
            "model:\n  default: default-model\n  provider: default-provider\n", encoding="utf-8")
        res, calls = self._approve_card(card["id"])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 1)
        cmd = calls[0]["cmd"]
        self.assertEqual(cmd[cmd.index("-m") + 1], "default-model")
        self.assertEqual(cmd[cmd.index("--provider") + 1], "default-provider")
        self.assertNotIn("botty-model", cmd)
        self.assertNotIn("botty-provider", cmd)

    def test_approved_path_binds_engine_once_before_spawn(self):
        self.set_omarchy_agent("hermes")
        card, _ = self._mint_card()
        orig_resolve = b.resolve_engine
        orig_active = b.get_active_engine
        resolve_args = []
        active_calls = []

        def counting_resolve(engine=None):
            resolve_args.append(engine)
            result = orig_resolve(engine)
            if len(resolve_args) == 1:
                # Flip the default engine immediately after the single bind.
                self.set_omarchy_agent("claude")
            return result

        def counting_active(cfg=None):
            active_calls.append(cfg)
            return orig_active(cfg)

        res, calls = self._approve_card(card["id"], patches=[
            mock.patch.object(b, "get_active_engine", side_effect=counting_active),
            mock.patch.object(b, "resolve_engine", side_effect=counting_resolve),
        ])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(active_calls), 1)
        self.assertEqual(len(resolve_args), 1)
        self.assertEqual(b.get_omarchy_default_agent(), "claude")
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        self.assertNotIn("claude", calls[0]["cmd"])

    def test_approved_resume_policy_failure_never_strips_creation_flags(self):
        self.install_botty_profile()
        card, _ = self._mint_card()
        refused = {
            "ok": False, "returncode": 2, "stdout": "",
            "stderr": ("Error: Resume retains gateway session policy; "
                       "creation overrides are unsupported on resume. "
                       "--max-turns differs from this session's launch: resume without it."),
            "timed_out": False, "output_truncated": False, "error": None, "spawned": True,
        }
        res, calls = self._approve_card(card["id"], run_result=refused)
        self.assertFalse(res["ok"])
        self.assertEqual(len(calls), 1)
        cmd = calls[0]["cmd"]
        self.assertIn("--yolo", cmd)
        self.assertIn("--max-turns", cmd)
        self.assertIn("--run-budget", cmd)
        self.assertIn("-m", cmd)
        self.assertIn("--provider", cmd)
        self.assertFalse(b.LOCK_FILE.exists())

    def test_approve_runs_once_with_yolo_and_scope(self):
        card, _ = self._mint_card()
        seen = []

        def fake_run(cmd, **kw):
            prompt = ""
            if "--query-file" in cmd:
                qf = Path(cmd[cmd.index("--query-file") + 1])
                if qf.exists():
                    prompt = qf.read_text(encoding="utf-8")
            seen.append({"cmd": list(cmd), "prompt": prompt})
            return OK

        with mock.patch.object(b, "run_bounded_process", side_effect=fake_run), \
             mock.patch.object(b, "send_system_notification", return_value=None), \
             mock.patch.object(b, "hermes_session_exists", return_value=False):
            res = b.ask("I approve this action.", bypass_sandbox=True, approve_id=card["id"])
        self.assertTrue(res["ok"], res)
        self.assertIn("--yolo", seen[0]["cmd"])
        self.assertIn("--continue", seen[0]["cmd"])
        self.assertIn("APPROVED EXECUTION SCOPE", seen[0]["prompt"])
        self.assertIn("touch /tmp/x", seen[0]["prompt"])
        self.assertNotIn("[MODE: SANDBOXED", seen[0]["prompt"])
        hist = b.get_history()["history"]["messages"]
        approved = [m for m in hist if m.get("id") == card["id"]][0]
        self.assertTrue(approved.get("sandbox_approved_at"))

        # second approval of the same card is refused (and never executes)
        with mock.patch.object(b, "run_bounded_process") as fake2, \
             mock.patch.object(b, "send_system_notification", return_value=None):
            res2 = b.ask("again", bypass_sandbox=True, approve_id=card["id"])
        self.assertFalse(res2["ok"])
        self.assertIn("refused", res2["error"].lower())
        fake2.assert_not_called()

    def test_deny_retires_card(self):
        card, _ = self._mint_card()
        with mock.patch.object(b, "run_bounded_process", return_value=OK), \
             mock.patch.object(b, "send_system_notification", return_value=None):
            res = b.ask("Do not execute these changes.", deny_id=card["id"])
        self.assertTrue(res["ok"], res)
        hist = b.get_history()["history"]["messages"]
        denied = [m for m in hist if m.get("id") == card["id"]][0]
        self.assertTrue(denied.get("sandbox_denied_at"))

    def test_expired_or_attached_approval_is_refused(self):
        card, _ = self._mint_card()
        hist = json.loads(b.HISTORY_FILE.read_text(encoding="utf-8"))
        for m in hist["messages"]:
            if m.get("id") == card["id"]:
                m["sandbox_minted_at"] -= 3600
        b.HISTORY_FILE.write_text(json.dumps(hist), encoding="utf-8")
        with mock.patch.object(b, "run_bounded_process") as fake:
            res = b.ask("go", bypass_sandbox=True, approve_id=card["id"])
        self.assertFalse(res["ok"])
        self.assertIn("old", res["error"].lower())
        fake.assert_not_called()

    def test_signal_killed_empty_output_never_replays(self):
        self.install_botty_profile()
        killed = dict(OK, ok=False, returncode=-9, stdout="", stderr="")
        res, calls = self.ask_fake([killed])
        self.assertFalse(res["ok"])
        self.assertEqual(len(calls), 1)

    def test_weakened_hermes_sandbox_is_refused(self):
        self.install_botty_profile()
        (self.botty_profile / "config.yaml").write_text(
            "approvals:\n  mode: off\n", encoding="utf-8")
        self.assertNotEqual(b.hermes_approval_enforcement()["effective"], "enforced")
        res, calls = self.ask_fake([OK])
        self.assertFalse(res["ok"])
        self.assertIn("not technically enforced", res["error"])
        self.assertEqual(calls, [])

    def test_sandboxed_non_hermes_is_refused(self):
        self.set_omarchy_agent("claude")
        res, calls = self.ask_fake([OK])
        self.assertFalse(res["ok"])
        self.assertIn("hermes", res["error"].lower())
        self.assertEqual(calls, [])
        hist = b.get_history()["history"]["messages"]
        self.assertEqual(hist[-1]["role"], "assistant")

    def test_approved_run_ignores_attachments(self):
        card, _ = self._mint_card()
        with mock.patch.object(b, "run_bounded_process") as fake:
            res = b.ask("go", image_path="/tmp/x.png", bypass_sandbox=True, approve_id=card["id"])
        self.assertFalse(res["ok"])
        self.assertIn("proposal only", res["error"].lower())
        fake.assert_not_called()


class TestClearChatProfiles(Base):
    DEAD_BOTTY_PROFILE = TestAskAndSandbox.DEAD_BOTTY_PROFILE

    def setUp(self):
        super().setUp()
        self.default_db = self.hermes / "state.db"
        self.botty_db = self.botty_profile / "state.db"

    def seed_db(self, path, rows):
        path.parent.mkdir(parents=True, exist_ok=True)
        con = sqlite3.connect(str(path))
        try:
            con.execute("CREATE TABLE IF NOT EXISTS sessions "
                        "(id TEXT PRIMARY KEY, title TEXT, started_at REAL DEFAULT 0)")
            con.execute("CREATE TABLE IF NOT EXISTS messages "
                        "(id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT)")
            for sid, title in rows:
                con.execute("INSERT OR REPLACE INTO sessions (id, title) VALUES (?, ?)",
                            (sid, title))
            con.commit()
        finally:
            con.close()

    def titles(self, path):
        con = sqlite3.connect(str(path))
        try:
            return [r[0] for r in con.execute(
                "SELECT title FROM sessions ORDER BY id").fetchall()]
        finally:
            con.close()

    def assert_no_active_widget(self, path):
        titles = self.titles(path)
        self.assertNotIn("botty-widget", titles)
        return titles

    def test_session_exists_distinguishes_omitted_profile_from_default(self):
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("b-sess", "only-in-botty")])
        self.seed_db(self.default_db, [("d-sess", "only-in-default")])
        self.assertTrue(b.hermes_session_exists("only-in-botty"))
        self.assertFalse(b.hermes_session_exists("only-in-default"))
        self.assertTrue(b.hermes_session_exists("only-in-default", profile="default"))
        self.assertFalse(b.hermes_session_exists("only-in-botty", profile="default"))
        self.assertTrue(b.hermes_session_exists("only-in-botty", profile="botty"))
        self.assertTrue(b.hermes_session_exists("only-in-default", profile=None))
        self.assertFalse(b.hermes_session_exists("only-in-botty", profile=None))

    def test_reset_archives_both_profiles_with_real_sqlite(self):
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("b-widget", "botty-widget"), ("b-keep", "unrelated-botty")])
        self.seed_db(self.default_db, [("d-widget", "botty-widget"), ("d-keep", "unrelated-default")])
        res = b.reset_hermes_session()
        self.assertTrue(res["ok"], res)
        self.assertTrue(res["reset"], res)
        self.assertEqual(sorted(res["archived_sessions"]), ["b-widget", "d-widget"])
        self.assertEqual(sorted(res["profiles"].keys()), ["botty", "default"])
        self.assertTrue(res["profiles"]["botty"]["reset"])
        self.assertTrue(res["profiles"]["default"]["reset"])
        for db, keep in ((self.botty_db, "unrelated-botty"),
                         (self.default_db, "unrelated-default")):
            titles = self.assert_no_active_widget(db)
            self.assertTrue(any(t.startswith("archived-botty-widget-") for t in titles), titles)
            self.assertIn(keep, titles)
        # clear_history() also resets both profiles on a real database.
        self.seed_db(self.botty_db, [("b-widget-2", "botty-widget")])
        self.seed_db(self.default_db, [("d-widget-2", "botty-widget")])
        cleared = b.clear_history()
        self.assertTrue(cleared["ok"], cleared)
        self.assert_no_active_widget(self.botty_db)
        self.assert_no_active_widget(self.default_db)
        self.assertFalse(b.RESET_STATE_FILE.exists())

    def test_clear_history_archives_default_when_botty_dir_absent(self):
        self.assertFalse(self.botty_profile.exists())
        self.seed_db(self.default_db, [("d-widget", "botty-widget"), ("d-keep", "other")])
        cleared = b.clear_history()
        self.assertTrue(cleared["ok"], cleared)
        titles = self.assert_no_active_widget(self.default_db)
        self.assertTrue(any(t.startswith("archived-botty-widget-") for t in titles), titles)
        self.assertIn("other", titles)
        self.assertFalse(self.botty_profile.exists())
        self.assertFalse(b.RESET_STATE_FILE.exists())

    def test_missing_state_dbs_are_ok_and_never_created(self):
        res = b.reset_hermes_session()
        self.assertTrue(res["ok"], res)
        self.assertFalse(res["reset"], res)
        self.assertEqual(res["profiles"]["botty"]["reason"], "No state.db")
        self.assertEqual(res["profiles"]["default"]["reason"], "No state.db")
        self.assertFalse(self.hermes.exists())
        self.assertFalse(self.botty_profile.exists())
        # One missing DB: the existing one is archived, the missing one stays absent.
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("b-widget", "botty-widget")])
        res = b.reset_hermes_session()
        self.assertTrue(res["ok"], res)
        self.assertTrue(res["reset"], res)
        self.assertEqual(res["profiles"]["default"]["reason"], "No state.db")
        self.assertFalse(self.default_db.exists())
        self.assert_no_active_widget(self.botty_db)

    def test_reset_fails_closed_when_non_effective_profile_errors(self):
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("b-widget", "botty-widget")])
        self.default_db.write_bytes(b"not a sqlite database")
        res = b.reset_hermes_session()
        self.assertFalse(res["ok"], res)
        self.assertIn("default", res["errors"])
        self.assertFalse(res["profiles"]["default"]["ok"])
        self.assertTrue(res["profiles"]["botty"]["reset"])
        self.assertTrue(res["reset"], res)
        self.assert_no_active_widget(self.botty_db)

    def test_partial_failure_clear_stays_armed_and_retries_after_repair(self):
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("b-widget", "botty-widget")])
        self.default_db.write_bytes(b"not a sqlite database")
        res = b.clear_history()
        self.assertFalse(res["ok"], res)
        self.assertTrue(res["history_cleared"])
        self.assertFalse(res["session_reset"])
        self.assertTrue(b.RESET_STATE_FILE.exists())
        self.assertTrue(b._reset_pending())
        self.assert_no_active_widget(self.botty_db)
        with mock.patch.object(b, "run_bounded_process") as run, \
             mock.patch.object(b, "send_system_notification", return_value=None), \
             mock.patch.object(b, "hermes_session_exists", return_value=False):
            refused = b.ask("next message")
        self.assertFalse(refused["ok"])
        self.assertIn("paused", refused["error"].lower())
        self.assertIn("Nothing was sent", refused["error"])
        run.assert_not_called()
        self.assertTrue(b.RESET_STATE_FILE.exists())
        # Repair the corrupt DB; retry archives it and dispatches.
        self.default_db.unlink()
        self.seed_db(self.default_db, [("d-widget", "botty-widget"), ("d-keep", "other")])
        res, calls = self.ask_fake([OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 1)
        self.assertFalse(b.RESET_STATE_FILE.exists())
        self.assertFalse(b._reset_pending())
        titles = self.assert_no_active_widget(self.default_db)
        self.assertTrue(any(t.startswith("archived-botty-widget-") for t in titles), titles)
        self.assertIn("other", titles)
        self.assert_no_active_widget(self.botty_db)

    def test_clear_then_fallback_has_no_active_default_session_before_dispatch(self):
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("b-widget", "botty-widget")])
        self.seed_db(self.default_db, [("d-widget", "botty-widget")])
        cleared = b.clear_history()
        self.assertTrue(cleared["ok"], cleared)
        observed = []

        def respond(cmd, kw, entry):
            observed.append(self.titles(self.default_db))
            return OK

        res, calls = self.ask_fake([self.DEAD_BOTTY_PROFILE, respond])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[1]["cmd"][0:4], ["hermes", "-p", "default", "chat"])
        self.assertTrue(observed)
        self.assertNotIn("botty-widget", observed[0])
        self.assert_no_active_widget(self.default_db)

    def test_fallback_archives_pre_existing_default_session_before_dispatch(self):
        self.install_botty_profile()
        self.seed_db(self.default_db, [("d-widget", "botty-widget"), ("d-keep", "other")])
        observed = []

        def respond(cmd, kw, entry):
            observed.append(self.titles(self.default_db))
            return OK

        res, calls = self.ask_fake([self.DEAD_BOTTY_PROFILE, respond])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 2)
        self.assertTrue(observed)
        self.assertNotIn("botty-widget", observed[0])
        self.assertTrue(any(t.startswith("archived-botty-widget-") for t in observed[0]),
                        observed[0])
        titles = self.assert_no_active_widget(self.default_db)
        self.assertIn("other", titles)

    def test_fallback_refuses_when_default_reset_fails_and_releases_lock(self):
        self.install_botty_profile()
        self.default_db.write_bytes(b"not a sqlite database")
        res, calls = self.ask_fake([self.DEAD_BOTTY_PROFILE])
        self.assertFalse(res["ok"], res)
        self.assertIn("could not be reset", res["error"])
        self.assertIn("not a database", res["error"].lower())
        self.assertEqual(len(calls), 1)
        self.assertFalse(b.LOCK_FILE.exists())
        self.assertEqual(list(self.data.glob("current_query_*.txt")), [])
        hist = b.get_history()["history"]["messages"]
        self.assertTrue(any("⚠️" in m.get("content", "") and "could not be reset" in m.get("content", "")
                            for m in hist))

    def test_fallback_strips_creation_flags_when_default_session_exists(self):
        self.install_botty_profile()

        def exists(name, *args, **kwargs):
            return kwargs.get("profile") == "default"

        res, calls = self.ask_fake(
            [self.DEAD_BOTTY_PROFILE, OK],
            patch=[mock.patch.object(b, "hermes_session_exists", side_effect=exists)])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 2)
        self.assertIn("--max-turns", calls[0]["cmd"])
        self.assertIn("--run-budget", calls[0]["cmd"])
        self.assertNotIn("--max-turns", calls[1]["cmd"])
        self.assertNotIn("--run-budget", calls[1]["cmd"])

    def test_fallback_reincludes_directive_in_fresh_default_session(self):
        self.install_botty_profile()
        self.seed_db(self.botty_db, [("s-botty", "botty-widget")])
        con = sqlite3.connect(str(self.botty_db))
        try:
            con.execute("INSERT INTO messages (session_id, role, content) VALUES (?, ?, ?)",
                        ("s-botty", "user", b.SESSION_PREAMBLE_MARKER + "\nold prompt"))
            con.commit()
        finally:
            con.close()
        res, calls = self.ask_fake([self.DEAD_BOTTY_PROFILE, OK])
        self.assertTrue(res["ok"], res)
        self.assertEqual(len(calls), 2)
        self.assertNotIn(b.SESSION_PREAMBLE_MARKER, calls[0]["prompt"])
        self.assertIn(b.SESSION_PREAMBLE_MARKER, calls[1]["prompt"])
        self.assertIn("[END SYSTEM DIRECTIVE]", calls[1]["prompt"])


class TestSituationAndMemories(Base):
    def test_situation_context_has_no_selection_ledger_fields(self):
        win = {"address": "0x1", "class": "foot", "title": "term", "pid": 1, "workspace": {"id": 1}, "mapped": True}
        ws = {"id": 1}
        with mock.patch.object(b, "hypr_ipc_query", side_effect=lambda cmd: {
                "j/activewindow": win, "j/activeworkspace": ws, "j/clients": [win]}.get(cmd, {})), \
             mock.patch("os.path.exists", return_value=False):
            ctx = b.get_targeted_situation_context()
        self.assertTrue(ctx["ok"])
        self.assertNotIn("selection", ctx)
        self.assertNotIn("selection_capture", ctx)
        self.assertNotIn("capture_store", ctx)
        self.assertEqual(ctx["active_app"], "foot")

    def test_situation_ask_works_without_snapshot(self):
        ctx = {"ok": True, "active_app": "foot", "active_title": "term",
               "primary_cwd": "/tmp", "primary_git": {}, "visible_tools": [],
               "active_workspace": 1}
        seen = []

        def fake_run(cmd, **kw):
            qf = Path(cmd[cmd.index("--query-file") + 1])
            seen.append(qf.read_text(encoding="utf-8"))
            return OK

        with mock.patch.object(b, "run_bounded_process", side_effect=fake_run), \
             mock.patch.object(b, "send_system_notification", return_value=None), \
             mock.patch.object(b, "hermes_session_exists", return_value=False), \
             mock.patch.object(b, "get_targeted_situation_context", return_value=ctx):
            res = b.ask("what is on screen", situation_context=True)
        self.assertTrue(res["ok"], res)
        self.assertIn("[SCREEN TOOLS & SITUATION CONTEXT]", seen[0])
        self.assertIn("foot", seen[0])

    def test_memories_use_active_profile_and_do_not_create_botty_profile(self):
        self.write_memories("one\n§\ntwo\n", "fact\n")
        res = b.get_memories()
        self.assertEqual(res["count"], 3)
        add = b.add_memory("new fact")
        self.assertTrue(add["ok"], add)
        self.assertFalse(self.botty_profile.exists())
        self.assertIn("new fact", (self.hermes / "memories" / "MEMORY.md").read_text(encoding="utf-8"))
        res = b.get_memories()
        self.assertEqual(res["count"], 4)
        dele = b.delete_memory("mem_2", is_user_fact=False)
        self.assertTrue(dele["ok"], dele)
        self.assertEqual(b.get_memories()["count"], 3)

    def test_memories_follow_installed_botty_profile(self):
        self.install_botty_profile()
        self.write_memories("botty memory\n", base=self.botty_profile / "memories")
        self.assertEqual(b.get_memories()["count"], 1)
        self.assertEqual(b.count_memories(), 1)
        self.assertTrue(b.add_memory("in profile")["ok"])
        self.assertIn("in profile",
                      (self.botty_profile / "memories" / "MEMORY.md").read_text(encoding="utf-8"))

    def test_skills_listing_from_active_profile(self):
        skills = self.hermes / "skills" / "my-skill"
        skills.mkdir(parents=True)
        (skills / "SKILL.md").write_text("# My Skill\ndescription: does things\n", encoding="utf-8")
        self.assertEqual(b.count_skills(), 1)
        res = b.get_skills()
        self.assertEqual(res["count"], 1)
        self.assertEqual(res["skills"][0]["name"], "my-skill")

    def test_memory_reader_refuses_symlinks_fifos_and_tightens_permissions(self):
        mem_dir = self.hermes / "memories"
        mem_dir.mkdir(parents=True)
        normal = mem_dir / "MEMORY.md"
        normal.write_text("one\n§\ntwo\n", encoding="utf-8")
        os.chmod(normal, 0o644)
        self.assertEqual(b._read_memory_entries(normal), ["one", "two"])
        self.assertEqual(stat.S_IMODE(normal.stat().st_mode), 0o600)
        target = mem_dir / "target.txt"
        target.write_text("secret", encoding="utf-8")
        link = mem_dir / "link.md"
        link.symlink_to(target)
        self.assertEqual(b._read_memory_entries(link), [])
        fifo = mem_dir / "fifo.md"
        os.mkfifo(fifo)
        self.assertEqual(b._read_memory_entries(fifo), [])

    def test_json_reader_refuses_symlinks_and_fifos(self):
        target = self.data / "target.json"
        target.write_text('{"ok": true}', encoding="utf-8")
        link = self.data / "link.json"
        link.symlink_to(target)
        self.assertEqual(b.load_json_file(link, {"fallback": True}), {"fallback": True})
        fifo = self.data / "state.fifo"
        os.mkfifo(fifo)
        self.assertEqual(b.load_json_file(fifo, {"fallback": True}), {"fallback": True})

    def test_inspect_file_denies_case_variants_and_envrc(self):
        auth = self.data / "AUTH.JSON"
        auth.write_text('{"token": "x"}', encoding="utf-8")
        self.assertFalse(b.inspect_file(str(auth))["ok"])
        envrc = self.data / ".envrc"
        envrc.write_text("export SECRET=1\n", encoding="utf-8")
        self.assertFalse(b.inspect_file(str(envrc))["ok"])


if __name__ == "__main__":
    unittest.main()
