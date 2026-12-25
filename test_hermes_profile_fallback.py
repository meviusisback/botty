"""Hermes profile fallback regressions.

Botty normally runs Hermes with `-p botty`. When that profile does not exist,
Botty must run against the default profile instead of erroring; when the
botty run dies at startup (profile gone mid-flight, process terminated),
the same prompt is replayed once on the default profile. A turn that
already produced output, or timed out, is never replayed.
"""
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import botty_backend


class _HermesProfileCase(unittest.TestCase):
    """Isolates every backend path; hermes_dir/state/config start absent."""

    def setUp(self):
        self.test_dir = tempfile.TemporaryDirectory()
        root = Path(self.test_dir.name)
        self.data_dir = root / "data"
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.hermes_dir = root / ".hermes"
        self.botty_dir = self.hermes_dir / "profiles" / "botty"
        self.mem_dir = root / "memories"
        self.mem_dir.mkdir(parents=True, exist_ok=True)

        self.orig = {}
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
        for name, value in patched.items():
            self.orig[name] = getattr(botty_backend, name)
            setattr(botty_backend, name, value)

    def tearDown(self):
        for name, value in self.orig.items():
            setattr(botty_backend, name, value)
        self.test_dir.cleanup()

    def _install_botty_profile(self):
        self.botty_dir.mkdir(parents=True, exist_ok=True)

    def _ask_with_runs(self, runs):
        """Run ask() against scripted run_bounded_process results; return (res, cmds)."""
        cmds = []

        def fake_run(cmd, **_kwargs):
            cmds.append(list(cmd))
            return runs[min(len(cmds) - 1, len(runs) - 1)]

        with mock.patch.object(botty_backend, "run_bounded_process", side_effect=fake_run), \
             mock.patch.object(botty_backend, "get_active_engine", return_value="hermes"), \
             mock.patch.object(botty_backend, "get_active_model_for_engine",
                               return_value={"model": "m1", "provider": "p1"}), \
             mock.patch.object(botty_backend, "get_sandbox_mode", return_value=True), \
             mock.patch.object(botty_backend, "send_system_notification", return_value=None), \
             mock.patch.object(botty_backend, "update_encrypted_vault", return_value=True):
            res = botty_backend.ask("ciao botty")
        return res, cmds


OK_RUN = {"ok": True, "returncode": 0, "stdout": "fatto", "stderr": "",
          "timed_out": False, "output_truncated": False, "error": None,
          "spawned": True}


class TestProfileResolution(_HermesProfileCase):
    def test_missing_profile_resolves_to_default(self):
        self.assertFalse(botty_backend.botty_profile_exists())
        self.assertIsNone(botty_backend.effective_hermes_profile())
        self.assertEqual(botty_backend.hermes_profile_args(), [])
        self.assertEqual(botty_backend._effective_hermes_state_db(),
                         self.hermes_dir / "state.db")
        self.assertEqual(botty_backend._effective_hermes_config_file(),
                         self.hermes_dir / "config.yaml")

    def test_installed_profile_resolves_to_botty(self):
        self._install_botty_profile()
        self.assertTrue(botty_backend.botty_profile_exists())
        self.assertEqual(botty_backend.effective_hermes_profile(), "botty")
        self.assertEqual(botty_backend.hermes_profile_args(), ["-p", "botty"])
        self.assertEqual(botty_backend._effective_hermes_state_db(),
                         self.botty_dir / "state.db")

    def test_status_reports_effective_profile(self):
        self.assertEqual(botty_backend.get_status()["hermes_profile"], "default")
        self._install_botty_profile()
        self.assertEqual(botty_backend.get_status()["hermes_profile"], "botty")


class TestAskProfileFallback(_HermesProfileCase):
    def test_missing_profile_runs_default_from_the_start(self):
        res, cmds = self._ask_with_runs([OK_RUN])
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(len(cmds), 1)
        self.assertNotIn("-p", cmds[0])
        self.assertNotIn("botty", cmds[0])
        self.assertIn("--continue", cmds[0])

    def test_profile_error_replays_once_on_default(self):
        self._install_botty_profile()
        dead = {"ok": False, "returncode": 2, "stdout": "",
                "stderr": "Error: profile 'botty' does not exist",
                "timed_out": False, "output_truncated": False, "error": None,
                "spawned": True}
        res, cmds = self._ask_with_runs([dead, OK_RUN])
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(len(cmds), 2)
        self.assertEqual(cmds[0][1:3], ["-p", "botty"])
        self.assertNotIn("-p", cmds[1])

    def test_terminated_process_replays_on_default(self):
        self._install_botty_profile()
        killed = {"ok": False, "returncode": -9, "stdout": "", "stderr": "",
                  "timed_out": False, "output_truncated": False, "error": None,
                  "spawned": True}
        res, cmds = self._ask_with_runs([killed, OK_RUN])
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(len(cmds), 2)
        self.assertNotIn("-p", cmds[1])

    def test_never_spawned_replays_on_default(self):
        self._install_botty_profile()
        unspawned = {"ok": False, "returncode": None, "stdout": "", "stderr": "",
                     "timed_out": False, "output_truncated": False,
                     "error": "Command not found: hermes"}
        res, cmds = self._ask_with_runs([unspawned, OK_RUN])
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(len(cmds), 2)

    def test_no_replay_after_output_produced(self):
        self._install_botty_profile()
        partial = {"ok": False, "returncode": -9, "stdout": "parziale", "stderr": "",
                   "timed_out": False, "output_truncated": False, "error": None,
                   "spawned": True}
        res, cmds = self._ask_with_runs([partial, OK_RUN])
        self.assertEqual(len(cmds), 1)

    def test_no_replay_on_timeout(self):
        self._install_botty_profile()
        timed_out = {"ok": False, "returncode": -9, "stdout": "", "stderr": "",
                     "timed_out": True, "output_truncated": False, "error": None,
                     "spawned": True}
        res, cmds = self._ask_with_runs([timed_out, OK_RUN])
        self.assertFalse(res.get("ok"), res)
        self.assertEqual(len(cmds), 1)


if __name__ == "__main__":
    unittest.main()
