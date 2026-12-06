"""Regression tests for the HANCORE round-two dictation finding.

The recorder used to resolve its capture directory twice: once in
`dictate_start` and again in `dictate_stop`. When the private fallback
(`tempfile.mkdtemp`) was in force, the second call returned a DIFFERENT
directory, so stop looked where no recording existed, left the real wav behind
and reported "empty audio".

The fix records the absolute path once at start (a 0600 sidecar), reuses it at
stop and abort, and deletes the recording on every stop/abort path. If no
private capture path can be resolved at start, the recording is refused with a
visible message instead of falling through to a second directory.
"""
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import botty_backend


class _DummyProc:
    pid = 4242

    def __init__(self):
        self.terminated = False

    def poll(self):
        return None

    def terminate(self):
        self.terminated = True

    def wait(self, timeout=None):
        return 0


class TestDictationRecordingLifecycle(unittest.TestCase):
    def setUp(self):
        self.test_dir = tempfile.TemporaryDirectory()
        self.data_dir = Path(self.test_dir.name) / "data"
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self._orig = {
            "BOTTY_DATA_DIR": botty_backend.BOTTY_DATA_DIR,
            "VOICE_PID_FILE": botty_backend.VOICE_PID_FILE,
        }
        botty_backend.BOTTY_DATA_DIR = self.data_dir
        botty_backend.VOICE_PID_FILE = self.data_dir / "voice.pid"

    def tearDown(self):
        for name, value in self._orig.items():
            setattr(botty_backend, name, value)
        self.test_dir.cleanup()

    # --- helpers -------------------------------------------------------------
    def _fallback_wav(self, suffix="one"):
        d = self.data_dir / f"botty-dictation-{suffix}"
        d.mkdir(parents=True, exist_ok=True)
        os.chmod(d, 0o700)
        return d / "dictation.wav"

    def _start(self, wav):
        with mock.patch.object(botty_backend, "_voice_wav_file", return_value=wav), \
             mock.patch.object(botty_backend.subprocess, "Popen",
                               return_value=_DummyProc()):
            return botty_backend.dictate_start()

    def _state_file(self):
        return botty_backend._voice_recording_path_file()

    # --- start records the path; stop reuses it -------------------------------

    def test_stop_uses_the_recorded_directory_and_removes_that_file(self):
        """Start in the mkdtemp fallback, then stop with a resolver that would
        return a DIFFERENT dir: the start-created file is the one read and
        removed, and the stop path never calls the resolver again."""
        start_wav = self._fallback_wav("one")
        res = self._start(start_wav)
        self.assertTrue(res.get("ok"), res)
        self.assertTrue(start_wav.exists(), "start did not create the recording")
        start_wav.write_bytes(b"RIFF" + b"\0" * 2000)
        self.assertEqual(self._state_file().read_text(encoding="utf-8").strip(),
                         str(start_wav))
        self.assertEqual(os.stat(self._state_file()).st_mode & 0o777, 0o600)

        # A second resolution would land in a different mkdtemp directory. Stop
        # must not even ask: the spied resolver raises if it is called.
        resolve_again = mock.Mock(
            side_effect=AssertionError("stop re-resolved the fallback directory"))
        with mock.patch.object(botty_backend, "_voice_wav_file", resolve_again), \
             mock.patch.object(botty_backend, "_pid_is_ffmpeg", return_value=False), \
             mock.patch.object(botty_backend.subprocess, "run",
                               return_value=mock.Mock(stdout="hello from the mic\n",
                                                      stderr="")):
            stop = botty_backend.dictate_stop()

        resolve_again.assert_not_called()
        self.assertTrue(stop.get("ok"), stop)
        self.assertEqual(stop.get("text"), "hello from the mic")
        self.assertFalse(start_wav.exists(), "the recording was not removed")
        self.assertFalse(self._state_file().exists(),
                         "the recorded-path sidecar was left behind")
        self.assertFalse(botty_backend.VOICE_PID_FILE.exists(),
                         "the PID file was left behind")
        self.assertFalse(start_wav.parent.exists(),
                         "the private fallback dir was left behind")

    def test_stop_removes_the_recording_when_transcription_fails(self):
        """A failed transcription is still a stop: the audio is transient on
        every stop path, never a leftover retry file."""
        wav = self._fallback_wav("fail")
        self.assertTrue(self._start(wav).get("ok"))
        wav.write_bytes(b"RIFF" + b"\0" * 2000)
        with mock.patch.object(botty_backend, "_pid_is_ffmpeg", return_value=False), \
             mock.patch.object(botty_backend.subprocess, "run",
                               side_effect=RuntimeError("voxtype exploded")):
            res = botty_backend.dictate_stop()
        self.assertFalse(res.get("ok"), res)
        self.assertFalse(wav.exists(), "a failed stop left the recording behind")
        self.assertFalse(self._state_file().exists())
        self.assertFalse(botty_backend.VOICE_PID_FILE.exists())

    # --- abort path -----------------------------------------------------------

    def test_abort_removes_the_recording_without_transcribing(self):
        wav = self._fallback_wav("abort")
        self.assertTrue(self._start(wav).get("ok"))
        with mock.patch.object(botty_backend, "_pid_is_ffmpeg", return_value=False), \
             mock.patch.object(botty_backend.subprocess, "run") as run:
            res = botty_backend.dictate_cancel()
        self.assertTrue(res.get("ok"), res)
        self.assertTrue(res.get("cancelled"))
        run.assert_not_called()
        self.assertFalse(wav.exists(), "abort left the recording behind")
        self.assertFalse(self._state_file().exists())
        self.assertFalse(botty_backend.VOICE_PID_FILE.exists())

    # --- start refusal and failure cleanup ------------------------------------

    def test_start_refuses_when_no_private_capture_path_resolves(self):
        """No private path -> refuse visibly; do not fall back to a second dir
        and do not launch ffmpeg."""
        with mock.patch.object(botty_backend, "_voice_wav_file",
                               side_effect=RuntimeError("no private directory")), \
             mock.patch.object(botty_backend.subprocess, "Popen") as popen:
            res = botty_backend.dictate_start()
        self.assertFalse(res.get("ok"), res)
        self.assertIn("recording", res.get("error", "").lower())
        self.assertIn("no private directory", res.get("error", ""))
        popen.assert_not_called()
        self.assertFalse(self._state_file().exists())
        self.assertFalse(botty_backend.VOICE_PID_FILE.exists())

    def test_start_failure_after_file_creation_removes_the_recording(self):
        """ffmpeg failing to spawn must not leave the just-created wav or the
        recorded-path sidecar behind."""
        wav = self._fallback_wav("spawnfail")
        with mock.patch.object(botty_backend, "_voice_wav_file", return_value=wav), \
             mock.patch.object(botty_backend.subprocess, "Popen",
                               side_effect=RuntimeError("ffmpeg missing")):
            res = botty_backend.dictate_start()
        self.assertFalse(res.get("ok"), res)
        self.assertFalse(wav.exists(), "a failed start left the recording behind")
        self.assertFalse(self._state_file().exists())
        self.assertFalse(botty_backend.VOICE_PID_FILE.exists())

    def test_abort_without_a_recording_is_refused(self):
        res = botty_backend.dictate_cancel()
        self.assertFalse(res.get("ok"), res)
        self.assertIn("No active recording", res.get("error", ""))


class TestQMLDictationRefusalVisibility(unittest.TestCase):
    """The backend refusal must reach the user, not just stdout."""

    @classmethod
    def setUpClass(cls):
        cls.src = (Path(botty_backend.__file__).resolve().parent / "Panel.qml").read_text(
            encoding="utf-8")

    def test_start_failure_sets_state_and_shows_a_toast(self):
        self.assertIn('if (!data || !data.ok || !data.recording) {', self.src)
        self.assertIn('"Could not start voice recording."', self.src)
        self.assertIn('root.showToast(msg, true)', self.src)


if __name__ == "__main__":
    unittest.main()
