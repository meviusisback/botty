#!/usr/bin/env python3
"""Executable guard-deletion sweep for the Desktop Context capture binding.

For each guard -> test pair: copy the repo to a scratch dir, delete the guard
in the copy, run the NAMED test individually, and assert THAT test failed.
A missing or skipped named test reads as caught by nothing, so the harness
also reports tests-run next to tests-collected for every individual run.

This is the executable form of the docstring map in test_selection_capture.py:
the prose can drift; a deleted guard whose named test still passes is a green
light for the exact failure mode this project keeps hitting.

Usage: python3 tools/guard_sweep.py
Exit code 0 = every guard deletion fails its named test.
"""
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BACKEND = "botty_backend.py"
TESTS = "test_selection_capture.py"
DICTATION_TESTS = "test_dictation_recording.py"
DICTATION_GUARD_TEST_NAMES = {
    "test_stop_uses_the_recorded_directory_and_removes_that_file",
    "test_stop_removes_the_recording_when_transcription_fails",
    "test_abort_removes_the_recording_without_transcribing",
    "test_start_refuses_when_no_private_capture_path_resolves",
}

# guard name -> (old snippet, replacement, test that MUST fail)
GUARDS = [
    ("capture-store (file-backed store deleted: capture never lands on disk)",
     'fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)',
     'return False  # GUARD-DELETED',
     "test_situation_context_then_ask_with_its_capture_succeeds_and_replay_fails"),

    ("consume-unlink (single-use: replay of the same capture succeeds)",
     """        # The name is consumed NOW: from here the capture is spendable once.
        try:
            os.unlink(path)
        except OSError:
            pass
        raw = os.read(fd""",
     """        raw = os.read(fd""",
     "test_capture_ledger_file_is_consumed_on_read"),

    ("hash-binding (stored text no longer checked against its hash)",
     'or cap.get("sha256") != hashlib.sha256(cap["text"].encode("utf-8")).hexdigest()):',
     'or False):',
     "test_tampered_capture_file_is_refused"),

    ("no-selection refusal (empty snapshot no longer refuses)",
     '''    if snapshot_arg is None or not str(snapshot_arg).strip():
        return None, ("Desktop Context not sent: no highlighted text is staged. "
                      "Select the text and click Include again, then send.")''',
     '''    if snapshot_arg is None or not str(snapshot_arg).strip():
        return None, ""  # GUARD-DELETED''',
     "test_no_staged_selection_refuses_and_does_not_reach_the_model"),

    ("mismatch refusal (real id carrying different text accepted)",
     '''    if staged.get("text") != text:
        return None, "Desktop Context refused: capture mismatch."''',
     '''    if False:
        return None, "Desktop Context refused: capture mismatch."  # GUARD-DELETED''',
     "test_real_id_with_different_text_is_refused"),

    ("no-reread (submit envelope reads the selection again)",
     "sit = get_targeted_situation_context(capture_selection=False)",
     "sit = get_targeted_situation_context()  # GUARD-DELETED",
     "test_submit_path_never_rereads_the_primary_selection"),

    ("pop-last ordering (text-less submit burns the capture)",
     '''    cid = snap.get("capture_id")
    if not isinstance(cid, str) or not _SELECTION_CAPTURE_ID_RE.match(cid):
        return None, "Desktop Context refused: the selection snapshot has no valid capture id."
    text = snap.get("text")''',
     '''    cid = snap.get("capture_id")
    if not isinstance(cid, str) or not _SELECTION_CAPTURE_ID_RE.match(cid):
        return None, "Desktop Context refused: the selection snapshot has no valid capture id."
    staged = _pop_selection_capture(cid)  # GUARD-REORDERED
    text = snap.get("text")''',
     "test_textless_submit_does_not_burn_the_capture"),

    ("world-readable capture refused (fstat mode gate deleted)",
     '''        if (not stat.S_ISREG(st.st_mode)
                or st.st_uid != os.getuid()
                or stat.S_IMODE(st.st_mode) != 0o600
                or st.st_nlink != 1):''',
     '''        if (not stat.S_ISREG(st.st_mode)
                or st.st_uid != os.getuid()
                or st.st_nlink != 1):''',
     "test_world_readable_capture_file_is_refused"),

    ("symlink/FIFO refused (O_NOFOLLOW + pre-open lstat deleted)",
     '''        st0 = path.lstat()
        if not stat.S_ISREG(st0.st_mode):
            return None
        # O_NONBLOCK: a FIFO swapped in after the lstat would otherwise block
        # on open; the fstat gate below refuses everything not regular/0600.
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)''',
     '''        fd = os.open(path, os.O_RDONLY)  # GUARD-DELETED''',
     "test_symlinked_capture_file_is_refused"),

    ("TTL-on-consume (expired capture consumable when the prune has not run)",
     '''        if time.time() - st.st_mtime > _SELECTION_CAPTURE_TTL_S:
            try:
                os.unlink(path)
            except OSError:
                pass
            return None''',
     '''        # GUARD-DELETED: TTL not enforced on consume''',
     "test_expired_capture_is_refused_on_consume"),

    ("TTL prune (expired captures stay on disk)",
     "if age > _SELECTION_CAPTURE_TTL_S:",
     "if False:  # GUARD-DELETED",
     "test_expired_capture_is_pruned_and_refused"),

    ("store-failure stderr note (failed store silently reports a capture)",
     '''        if not _check_capture_dir(root):
            print(f"botty: could not persist the selection capture: ledger dir "''',
     '''        if not _check_capture_dir(root):
            pass  # GUARD-DELETED (note removed)
            print(f"botty: never-reached: ledger dir "''',
     "test_failed_capture_store_reports_on_stderr"),

    ("live-capture cap (stuck widget can fill the ledger dir)",
     '''        if len(files) > _MAX_LIVE_SELECTION_CAPTURES:''',
     '''        if False:  # GUARD-DELETED''',
     "test_live_capture_count_is_capped"),

    # --- round-two guards (request binding and recorded dictation path) ------
    ("include reply request id echo (late reply cannot be matched)",
     '''    if request_id:
        out["request_id"] = str(request_id)''',
     '''    if False:  # GUARD-DELETED
        out["request_id"] = str(request_id)''',
     "test_situation_context_reply_echoes_the_include_request_id"),

    ("recorded dictation path stored at start (stop re-resolves fallback)",
     '''        _store_recorded_voice_path(wav)''',
     '''        pass  # GUARD-DELETED (path not recorded)''',
     "test_stop_uses_the_recorded_directory_and_removes_that_file"),

    ("stop uses the recorded path (stop re-resolves the fallback)",
     '''def dictate_stop() -> Dict[str, Any]:
    had_pid = VOICE_PID_FILE.exists()
    wav = _load_recorded_voice_path()''',
     '''def dictate_stop() -> Dict[str, Any]:
    had_pid = VOICE_PID_FILE.exists()
    wav = _voice_wav_file()  # GUARD-DELETED''',
     "test_stop_uses_the_recorded_directory_and_removes_that_file"),

    ("stop removes the recording on every path (failed stop leaves a wav)",
     '''    finally:
        # The recording is transient on EVERY stop path: empty, failed or
        # transcribed. A leftover wav is a bug, not a retry.
        _unlink_quiet(wav)
        _cleanup_dictation_dir(wav)''',
     '''    finally:
        pass  # GUARD-DELETED (recording left behind)''',
     "test_stop_removes_the_recording_when_transcription_fails"),

    ("dictation abort deletes the recording",
     '''    if wav is not None:
        _unlink_quiet(wav)
        _cleanup_dictation_dir(wav)
    return {"ok": True, "cancelled": True}''',
     '''    return {"ok": True, "cancelled": True}  # GUARD-DELETED''',
     "test_abort_removes_the_recording_without_transcribing"),

    ("dictation start refuses when no private path resolves",
     '''    try:
        wav = Path(_voice_wav_file()).absolute()
    except Exception as e:
        return {"ok": False, "error": f"Cannot start recording: {e}"}''',
     '''    wav = Path(_voice_wav_file()).absolute()  # GUARD-DELETED''',
     "test_start_refuses_when_no_private_capture_path_resolves"),]


def run_test(workdir: Path, test_name: str, test_file: str = TESTS) -> tuple[bool, str, int, int]:
    """Run ONE test in the scratch copy; return (failed, tail, ran, collected)."""
    env = {"PATH": "/usr/bin:/bin", "TMPDIR": "/tmp"}
    env.update({k: v for k, v in __import__("os").environ.items()
                if k in ("HOME", "LANG", "LC_ALL")})
    module = Path(test_file).stem
    r = subprocess.run(
        [sys.executable, "-m", "unittest", f"{module}.{test_name}"],
        capture_output=True, text=True, timeout=300, cwd=workdir, env=env)
    out = r.stdout + r.stderr
    ran = collected = 0
    m = re.search(r"Ran (\d+) tests?", out)
    if m:
        ran = collected = int(m.group(1))
    failed = ("FAILED" in out) or ("ERROR" in out)
    skipped = "skipped" in out
    return (failed and not skipped), out, ran, collected


def main() -> int:
    results = []
    all_ok = True
    for name, old, new, test_name in GUARDS:
        tmp = Path(tempfile.mkdtemp(prefix="guard-sweep-"))
        test_file = DICTATION_TESTS if test_name in DICTATION_GUARD_TEST_NAMES else TESTS
        try:
            shutil.copy(REPO / BACKEND, tmp / BACKEND)
            shutil.copy(REPO / test_file, tmp / test_file)
            src = (tmp / BACKEND).read_text(encoding="utf-8")
            if old not in src:
                results.append((name, test_name, False, "GUARD SNIPPET NOT FOUND (drift)", 0, 0))
                all_ok = False
                continue
            (tmp / BACKEND).write_text(src.replace(old, new), encoding="utf-8")
            failed, out, ran, collected = run_test(tmp, test_name, test_file)
            ok = failed
            all_ok = all_ok and ok
            # The named test must be the one that ran (not skipped, not zero).
            if ran != collected or ran == 0:
                ok = False
                all_ok = False
            tail = [l for l in out.splitlines() if l.strip()][-1:] or [""]
            results.append((name, test_name, ok, tail[0][:80], ran, collected))
        except subprocess.TimeoutExpired:
            results.append((name, test_name, False, "TIMEOUT", 0, 0))
            all_ok = False
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    print(f"{'guard':<70} {'test':<62} {'ok':<5} ran/collected  last line")
    for name, test_name, ok, tail, ran, collected in results:
        status = "PASS" if ok else "FAIL"
        print(f"{name:<70.70} {test_name:<62.62} {status:<5} {ran}/{collected}   {tail}")
    print()
    print("SWEEP:", "every guard deletion fails its named test" if all_ok
          else "SOME GUARDS NOT CAUGHT")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
