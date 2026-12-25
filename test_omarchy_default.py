"""Omarchy-default engine regressions.

Botty's default engine is the `omarchy-default` pseudo-engine: it resolves
through ~/.config/omarchy/defaults/agent at run time. Unsupported or unset
Omarchy defaults fall back to Hermes. Settings may promote the resolved
engine to the Omarchy default via `omarchy-default-agent --select`, but only
for installed, Botty-runnable agents (a missing agent would otherwise open
Omarchy's floating-terminal installer).
"""
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import botty_backend


class _OmarchyCase(unittest.TestCase):
    def setUp(self):
        self.test_dir = tempfile.TemporaryDirectory()
        root = Path(self.test_dir.name)
        self.data_dir = root / "data"
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.hermes_dir = root / ".hermes"
        self.botty_dir = self.hermes_dir / "profiles" / "botty"
        self.omarchy_agent_file = root / "omarchy" / "defaults" / "agent"
        self.mem_dir = root / "memories"
        self.mem_dir.mkdir(parents=True, exist_ok=True)

        patched = {
            "BOTTY_DATA_DIR": self.data_dir,
            "HISTORY_FILE": self.data_dir / "history.json",
            "HISTORY_ARCHIVE_FILE": self.data_dir / "history_archive.jsonl",
            "CONFIG_FILE": self.data_dir / "config.json",
            "STATUS_FILE": self.data_dir / "status.json",
            "LOCK_FILE": self.data_dir / "running.pid",
            "HISTORY_LOCK_FILE": self.data_dir / ".history.lock",
            "HERMES_DIR": self.hermes_dir,
            "HERMES_BOTTY_DIR": self.botty_dir,
            "HERMES_BOTTY_STATE_DB": self.botty_dir / "state.db",
            "HERMES_STATE_DB": self.botty_dir / "state.db",
            "HERMES_CONFIG_FILE": self.botty_dir / "config.yaml",
            "OMARCHY_DEFAULT_AGENT_FILE": self.omarchy_agent_file,
            "HERMES_MEMORY_DIR": self.mem_dir,
            "HERMES_SKILLS_DIR": root / "skills",
            "PROPOSALS_FILE": self.data_dir / "pending_proposals.json",
            "BOTTY_LOG_FILE": self.data_dir / "botty.log",
            "CONTEXT_BRIDGE_FILE": self.data_dir / "context_bridge.txt",
            "VAULT_FILE": self.data_dir / "vault.enc",
            "APPROVED_STAGING_DIR": self.data_dir / "approved_proposals",
            "COMPACT_LOCK_FILE": self.data_dir / "compacting.pid",
            "COMPACTION_LOG_FILE": self.data_dir / "compaction.log",
            "COMPACTION_STATE_FILE": self.data_dir / "compaction_state.json",
            "VOICE_PID_FILE": self.data_dir / "voice.pid",
            "SCREENSHOT_DIR": self.data_dir / "captures",
        }
        (self.data_dir / "approved_proposals").mkdir(parents=True, exist_ok=True)
        self.orig = {}
        for name, value in patched.items():
            self.orig[name] = getattr(botty_backend, name)
            setattr(botty_backend, name, value)

    def tearDown(self):
        for name, value in self.orig.items():
            setattr(botty_backend, name, value)
        self.test_dir.cleanup()

    def _set_omarchy_default(self, agent_id):
        self.omarchy_agent_file.parent.mkdir(parents=True, exist_ok=True)
        self.omarchy_agent_file.write_text(agent_id + "\n", encoding="utf-8")

    def _ask(self):
        cmds = []

        def fake_run(cmd, **_kwargs):
            cmds.append(list(cmd))
            return {"ok": True, "returncode": 0, "stdout": "fatto", "stderr": "",
                    "timed_out": False, "output_truncated": False, "error": None,
                    "spawned": True}

        with mock.patch.object(botty_backend, "run_bounded_process", side_effect=fake_run), \
             mock.patch.object(botty_backend, "get_active_model_for_engine",
                               return_value={"model": "m1", "provider": "p1"}), \
             mock.patch.object(botty_backend, "get_sandbox_mode", return_value=False), \
             mock.patch.object(botty_backend, "send_system_notification", return_value=None), \
             mock.patch.object(botty_backend, "update_encrypted_vault", return_value=True):
            res = botty_backend.ask("ciao botty")
        return res, cmds


class TestResolve(_OmarchyCase):
    def test_unset_omarchy_default_is_hermes_and_botty_default(self):
        self.assertIsNone(botty_backend.get_omarchy_default_agent())
        self.assertEqual(botty_backend.resolve_engine("omarchy-default"), "hermes")
        self.assertEqual(botty_backend.get_active_engine(), "omarchy-default")

    def test_supported_ids_resolve(self):
        for omarchy_id, engine in (("claude", "claude"), ("codex", "codex"),
                                   ("omp", "omp"), ("oh-my-pi", "omp"),
                                   ("opencode", "opencode"), ("open-code", "opencode"),
                                   ("pi", "pi"), ("hermes", "hermes")):
            self._set_omarchy_default(omarchy_id)
            self.assertEqual(botty_backend.resolve_engine("omarchy-default"), engine, omarchy_id)

    def test_unsupported_omarchy_default_falls_back_to_hermes(self):
        self._set_omarchy_default("grok")
        self.assertEqual(botty_backend.resolve_engine("omarchy-default"), "hermes")

    def test_garbage_file_is_unset(self):
        self._set_omarchy_default("../../etc/passwd")
        self.assertIsNone(botty_backend.get_omarchy_default_agent())
        self.assertEqual(botty_backend.resolve_engine("omarchy-default"), "hermes")

    def test_concrete_engines_pass_through(self):
        self._set_omarchy_default("claude")
        self.assertEqual(botty_backend.resolve_engine("omp"), "omp")

    def test_engines_list_leads_with_omarchy_default(self):
        self._set_omarchy_default("claude")
        result = botty_backend.get_agent_engines()
        self.assertEqual(result["engines"][0]["id"], "omarchy-default")
        self.assertIn("claude", result["engines"][0]["name"])
        self.assertEqual(result["omarchy_default_agent"], "claude")
        self.assertEqual(result["resolved_engine"], "claude")
        self.assertEqual(result["active_engine"], "omarchy-default")

    def test_status_reports_omarchy_default(self):
        self._set_omarchy_default("pi")
        status = botty_backend.get_status()
        self.assertEqual(status["omarchy_default_agent"], "pi")
        self.assertEqual(status["resolved_engine"], "pi")


class TestAskFollowsOmarchyDefault(_OmarchyCase):
    def test_runs_omarchy_default_agent(self):
        self._set_omarchy_default("claude")
        res, cmds = self._ask()
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(cmds[0][0], "claude")

    def test_unsupported_default_runs_hermes_botty_profile(self):
        self.botty_dir.mkdir(parents=True, exist_ok=True)
        self._set_omarchy_default("grok")
        res, cmds = self._ask()
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(cmds[0][0], "hermes")
        self.assertEqual(cmds[0][1:3], ["-p", "botty"])


class TestSetOmarchyDefault(_OmarchyCase):
    def test_rejects_unsupported_agent_without_running(self):
        with mock.patch.object(botty_backend, "run_bounded_process") as fake:
            res = botty_backend.set_omarchy_default_agent("grok")
        self.assertFalse(res["ok"])
        fake.assert_not_called()

    def test_rejects_not_installed_agent_without_running(self):
        with mock.patch.object(botty_backend.shutil, "which", return_value=None), \
             mock.patch.object(botty_backend, "run_bounded_process") as fake:
            res = botty_backend.set_omarchy_default_agent("claude")
        self.assertFalse(res["ok"])
        self.assertIn("not installed", res["error"])
        fake.assert_not_called()

    def test_selects_installed_agent(self):
        seen = {}

        def fake_run(cmd, **_kwargs):
            seen["cmd"] = list(cmd)
            self._set_omarchy_default("claude")
            return {"ok": True, "returncode": 0, "stdout": "", "stderr": "",
                    "timed_out": False, "output_truncated": False, "error": None}

        with mock.patch.object(botty_backend.shutil, "which",
                               side_effect=lambda name: "/usr/bin/" + name), \
             mock.patch.object(botty_backend, "run_bounded_process", side_effect=fake_run):
            res = botty_backend.set_omarchy_default_agent("claude")
        self.assertTrue(res["ok"], res)
        self.assertEqual(seen["cmd"], ["omarchy-default-agent", "--select", "claude"])
        self.assertEqual(res["resolved_engine"], "claude")

    def test_cli_failure_surfaces_error(self):
        def fake_run(cmd, **_kwargs):
            return {"ok": False, "returncode": 1, "stdout": "", "stderr": "boom",
                    "timed_out": False, "output_truncated": False, "error": None}

        with mock.patch.object(botty_backend.shutil, "which",
                               side_effect=lambda name: "/usr/bin/" + name), \
             mock.patch.object(botty_backend, "run_bounded_process", side_effect=fake_run):
            res = botty_backend.set_omarchy_default_agent("codex")
        self.assertFalse(res["ok"])
        self.assertIn("boom", res["error"])


if __name__ == "__main__":
    unittest.main()
