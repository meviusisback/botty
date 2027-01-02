"""Regression tests for Botty 1.1.4 structured plan execution.

Covers the strict botty-plan schema, canonical hash / legacy binding, direct
execution of exec and write_file steps without --yolo or a Hermes spawn,
stop-on-first-failure, the Hermes v1.1.2 top-level command_allowlist fix, and
the Panel.qml approval-card gate.
"""
import hashlib
import json
import os
import re
import shlex
import stat
import sys
import time
import unittest
from pathlib import Path
from unittest import mock

from test_slim_backend import Base, OK

import botty_backend as b


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class PlanBase(Base):
    def mint_card(self, plan, raw_text=None):
        state = {}

        def respond(cmd, kw, entry):
            prompt = entry.get("prompt", "")
            m = re.search(r"SANDBOX PERMISSION REQUIRED \[([0-9a-f]+)\]", prompt)
            token = m.group(1) if m else ""
            state["token"] = token
            state["prompt"] = prompt
            if raw_text is not None:
                text = raw_text.replace("<TOKEN>", token)
            else:
                text = (b._PERMISSION_MARKER + " [" + token + "]\n"
                        "```botty-plan\n" + json.dumps(plan) + "\n```")
            return dict(OK, stdout=text)

        res, calls = self.ask_fake([respond])
        hist = b.get_history()["history"]["messages"]
        card = [m for m in hist if m["role"] == "assistant"][-1] if hist else {}
        return res, card, state

    def mutate_card(self, card_id, mutator):
        hist = json.loads(b.HISTORY_FILE.read_text(encoding="utf-8"))
        for m in hist["messages"]:
            if m.get("id") == card_id:
                mutator(m)
        b.HISTORY_FILE.write_text(json.dumps(hist), encoding="utf-8")

    def approve(self, card_id):
        with mock.patch.object(b, "run_bounded_process") as run, \
             mock.patch.object(b, "send_system_notification", return_value=None):
            res = b.ask("I approve this action.", bypass_sandbox=True, approve_id=card_id)
        return res, run


class TestPlanSchema(PlanBase):
    def test_valid_exec_and_write_file_plan(self):
        plan = {
            "version": 1,
            "steps": [
                {"type": "exec", "argv": ["/bin/echo", "hi there"], "cwd": "/tmp"},
                {"type": "write_file", "path": "/tmp/out.txt", "content": "a\nb",
                 "expected_sha256": None},
            ],
        }
        validated = b._validate_approved_plan(plan)
        self.assertEqual(validated, plan)
        normalized = b._normalize_approved_plan(plan)
        self.assertEqual(normalized["steps"][0]["cwd"], os.path.realpath("/tmp"))
        self.assertEqual(normalized["steps"][1]["expected_sha256"], None)
        scope = b.render_approved_plan_scope(normalized)
        self.assertIn("1. EXEC (cwd=" + os.path.realpath("/tmp") + "): /bin/echo 'hi there'", scope)
        self.assertIn("2. WRITE /tmp/out.txt (3 bytes, new file):", scope)
        self.assertIn("----- BEGIN EXACT CONTENT -----\na\nb\n----- END EXACT CONTENT -----", scope)
        self.assertEqual(len(b._plan_sha256(normalized)), 64)

        hexsha = "a" * 64
        plan2 = {"version": 1, "steps": [
            {"type": "write_file", "path": "/tmp/out.txt", "content": "x",
             "expected_sha256": hexsha}]}
        scope2 = b.render_approved_plan_scope(b._validate_approved_plan(plan2))
        self.assertIn("sha256=aaaaaaaaaaaa...", scope2)
        # Format controls in argv are rejected at validation, not silently stripped.
        bidi_plan = {"version": 1, "steps": [{"type": "exec",
                                              "argv": ["/bin/echo", "a\u202eb"]}]}
        with self.assertRaises(ValueError):
            b._validate_approved_plan(bidi_plan)

    def test_rejects_bad_plans(self):
        base_exec = {"type": "exec", "argv": ["/bin/true"]}
        bad_plans = {
            "not-dict": [],
            "unknown-top-key": {"version": 1, "steps": [base_exec], "extra": 1},
            "wrong-version": {"version": 2, "steps": [base_exec]},
            "bool-version": {"version": True, "steps": [base_exec]},
            "empty-steps": {"version": 1, "steps": []},
            "too-many-steps": {"version": 1, "steps": [base_exec] * 13},
            "unknown-step-type": {"version": 1, "steps": [{"type": "shell", "command": "ls"}]},
            "extra-step-key": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"],
                                                        "extra": 1}]},
            "string-argv": {"version": 1, "steps": [{"type": "exec", "argv": "/bin/true"}]},
            "empty-argv": {"version": 1, "steps": [{"type": "exec", "argv": []}]},
            "empty-argv0": {"version": 1, "steps": [{"type": "exec", "argv": ["", "x"]}]},
            "non-str-argv": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true", 1]}]},
            "nul-argv": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/tr\x00ue"]}]},
            "too-many-args": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"] + ["x"] * 64}]},
            "huge-arg": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true", "x" * 4097]}]},
            "relative-cwd": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"], "cwd": "tmp"}]},
            "dotdot-cwd": {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"], "cwd": "/tmp/.."}]},
            "missing-sha": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/x", "content": "x"}]},
            "relative-path": {"version": 1, "steps": [{"type": "write_file", "path": "tmp/x", "content": "",
                                                       "expected_sha256": None}]},
            "dotdot-path": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/../x",
                                                     "content": "", "expected_sha256": None}]},
            "nul-path": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/x\x00y",
                                                  "content": "", "expected_sha256": None}]},
            "non-str-content": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/x",
                                                         "content": 1, "expected_sha256": None}]},
            "oversize-content": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/x",
                                                          "content": "a" * (16 * 1024 + 1),
                                                          "expected_sha256": None}]},
            "oversize-total": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/x1", "content": "a" * 12000,
                 "expected_sha256": None},
                {"type": "write_file", "path": "/tmp/x2", "content": "b" * 12000,
                 "expected_sha256": None},
                {"type": "write_file", "path": "/tmp/x3", "content": "c" * 12000,
                 "expected_sha256": None},
            ]},
            "uppercase-sha": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/x",
                                                       "content": "x", "expected_sha256": "A" * 64}]},
            "short-sha": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/x",
                                                   "content": "x", "expected_sha256": "a" * 63}]},
            "bidi-path": {"version": 1, "steps": [{"type": "write_file", "path": "/tmp/a\u202eb",
                                                   "content": "x", "expected_sha256": None}]},
        }
        for label, plan in bad_plans.items():
            with self.subTest(label=label):
                with self.assertRaises(ValueError):
                    b._validate_approved_plan(plan)

    def test_extract_rejects_duplicate_keys_and_oversize_json(self):
        token = "abc123def456"
        dup = (b._PERMISSION_MARKER + " [" + token + "]\n"
               "```botty-plan\n"
               '{"version": 1, "version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"]}]}\n'
               "```")
        with self.assertRaises(ValueError):
            b._extract_approved_plan(dup, token)
        big = (b._PERMISSION_MARKER + " [" + token + "]\n"
               "```botty-plan\n" + (" " * (65 * 1024)) +
               '{"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"]}]}\n```')
        with self.assertRaises(ValueError):
            b._extract_approved_plan(big, token)

    def test_prose_only_marker_mints_no_approvable_card(self):
        raw = (b._PERMISSION_MARKER + " [<TOKEN>]: create /tmp/x\n\n"
               "Proposed Actions:\n- Files to create/modify: /tmp/x\n- Commands to run: touch /tmp/x")
        res, card, _state = self.mint_card(None, raw_text=raw)
        self.assertTrue(res["ok"], res)
        self.assertFalse(res["is_permission_required"])
        self.assertFalse(card["sandbox_request"])
        self.assertIsNone(card["sandbox_plan"])
        self.assertEqual(card["sandbox_plan_sha256"], "")
        self.assertEqual(card["sandbox_scope"], "")
        self.assertIn("did not create an approval card", card["content"])
        self.assertIn("No command or file was executed", card["content"])
        self.assertIn("did not create an approval card", res["response"])
        hist = b.get_history()["history"]["messages"]
        self.assertEqual([m for m in hist if m.get("sandbox_request")], [])

    def test_marker_with_trailing_summary_mints_no_card(self):
        raw = (b._PERMISSION_MARKER + " [<TOKEN>]: create /tmp/x\n"
               "```botty-plan\n"
               '{"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"]}]}\n```')
        res, card, _state = self.mint_card(None, raw_text=raw)
        self.assertTrue(res["ok"], res)
        self.assertFalse(res["is_permission_required"])
        self.assertFalse(card["sandbox_request"])
        self.assertIn("did not create an approval card", card["content"])

    def test_prompt_teaches_structured_plan_format(self):
        mode = b.build_mode_line(True, token="abcdef123456")
        self.assertIn(b._PERMISSION_MARKER + " [abcdef123456]\n", mode)
        self.assertIn("```botty-plan", mode)
        self.assertIn("expected_sha256", mode)
        self.assertNotIn("Proposed Actions", mode)
        envelope = b.build_approval_envelope_line("abcdef123456")
        self.assertIn(b._PERMISSION_MARKER + " [abcdef123456]\n", envelope)
        self.assertIn("```botty-plan", envelope)
        self.assertIn("expected_sha256", envelope)
        self.assertNotIn("Proposed Actions", envelope)


class TestApprovalArgParity(PlanBase):
    def test_exhaustive_format_controls_are_rejected(self):
        controls = b._format_controls()
        for cp in range(0x110000):
            ch = chr(cp)
            if ch.translate(controls) != ch:
                with self.subTest(cp=cp):
                    self.assertTrue(
                        b._approved_has_disallowed_chars(ch, allow_lf_tab=False))
                    self.assertTrue(
                        b._approved_has_disallowed_chars(ch, allow_lf_tab=True))

    def test_exec_argv_rejects_disallowed_chars(self):
        bad_chars = ["\u202e", "\u200b", "\u034f", "\u00a0", "\u3000", "\n",
                     "\r", "\t", "\x1b", "\u2028", "\u2029", "\x00", "\ud800"]
        for ch in bad_chars:
            for position, argv in (("argv0", ["/bin/tr" + ch + "ue"]),
                                   ("argv1", ["/bin/echo", "a" + ch + "b"])):
                with self.subTest(ch=repr(ch), position=position):
                    plan = {"version": 1, "steps": [{"type": "exec", "argv": argv}]}
                    with self.assertRaises(ValueError):
                        b._validate_approved_plan(plan)

    def test_exec_argv_renders_losslessly(self):
        args = ["/bin/echo", "two words", "café", "日本語", "a'b", 'a"b', "a\\b"]
        plan = {"version": 1, "steps": [{"type": "exec", "argv": args}]}
        validated = b._validate_approved_plan(plan)
        rendered = b.render_approved_plan_scope(validated)
        prefix = "1. EXEC (cwd=" + shlex.quote(b._default_approved_cwd()) + "): "
        self.assertTrue(rendered.startswith(prefix), rendered)
        self.assertEqual(shlex.split(rendered[len(prefix):]), args)

    def test_cwd_and_path_reject_hidden_and_non_ascii_space_chars(self):
        plans = {
            "cgj-path": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/a\u034fb", "content": "x",
                 "expected_sha256": None}]},
            "nbsp-path": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/a\u00a0b", "content": "x",
                 "expected_sha256": None}]},
            "ideographic-space-path": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/a\u3000b", "content": "x",
                 "expected_sha256": None}]},
            "cgj-cwd": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/true"], "cwd": "/tmp/a\u034fb"}]},
            "nbsp-cwd": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/true"], "cwd": "/tmp/a\u00a0b"}]},
            "ideographic-space-cwd": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/true"], "cwd": "/tmp/a\u3000b"}]},
        }
        for label, plan in plans.items():
            with self.subTest(label=label):
                with self.assertRaises(ValueError):
                    b._validate_approved_plan(plan)

    def test_normalize_rejects_symlink_cwd_resolving_to_disallowed_name(self):
        root = Path(os.path.realpath(self.td.name))
        for label, ch in (("nbsp", "\u00a0"), ("cgj", "\u034f")):
            with self.subTest(label=label):
                real = root / ("hidden" + ch + "dir")
                real.mkdir()
                link = root / ("clean-" + label)
                os.symlink(str(real), str(link))
                plan = {"version": 1, "steps": [
                    {"type": "exec", "argv": ["/bin/true"], "cwd": str(link)}]}
                with self.assertRaises(ValueError):
                    b._normalize_approved_plan(plan)

    def test_cwd_with_metacharacters_is_quoted_in_scope(self):
        plan = {"version": 1, "steps": [
            {"type": "exec", "argv": ["/bin/rm", "-rf", "/tmp/x"],
             "cwd": "/tmp/foo): /bin/rm"}]}
        scope = b.render_approved_plan_scope(plan)
        self.assertIn(
            "1. EXEC (cwd='/tmp/foo): /bin/rm'): /bin/rm -rf /tmp/x", scope)

    def test_write_file_content_rejection_and_acceptance(self):
        bad_chars = ["\x00", "\u202e", "\u200b", "\u034f", "\u00a0", "\u3000",
                     "\r", "\x1b", "\x08", "\u2028", "\u2029", "\ud800"]
        for ch in bad_chars:
            with self.subTest(ch=repr(ch)):
                plan = {"version": 1, "steps": [
                    {"type": "write_file", "path": "/tmp/x",
                     "content": "a" + ch + "b", "expected_sha256": None}]}
                with self.assertRaises(ValueError):
                    b._validate_approved_plan(plan)
        ok = {"version": 1, "steps": [
            {"type": "write_file", "path": "/tmp/x",
             "content": "café\n\tline2\n", "expected_sha256": None}]}
        validated = b._validate_approved_plan(ok)
        self.assertEqual(validated, ok)
        scope = b.render_approved_plan_scope(validated)
        self.assertIn("café\n\tline2\n", scope)

    def test_expected_sha256_rejects_trailing_newline(self):
        plan = {"version": 1, "steps": [
            {"type": "write_file", "path": "/tmp/x", "content": "x",
             "expected_sha256": "a" * 64 + "\n"}]}
        with self.assertRaises(ValueError):
            b._validate_approved_plan(plan)

    def test_render_boundary_rejects_unvalidated_hidden_characters(self):
        cases = {
            "argv-bidi": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/echo", "a\u202eb"]}]},
            "argv-nbsp": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/echo", "a\u00a0b"]}]},
            "cwd-bidi": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/true"], "cwd": "/tmp/a\u202eb"}]},
            "cwd-nbsp": {"version": 1, "steps": [
                {"type": "exec", "argv": ["/bin/true"], "cwd": "/tmp/a\u00a0b"}]},
            "path-bidi": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/a\u202eb", "content": "x",
                 "expected_sha256": None}]},
            "path-nbsp": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/a\u00a0b", "content": "x",
                 "expected_sha256": None}]},
            "content-bidi": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/x", "content": "a\u202eb",
                 "expected_sha256": None}]},
            "content-nbsp": {"version": 1, "steps": [
                {"type": "write_file", "path": "/tmp/x", "content": "a\u00a0b",
                 "expected_sha256": None}]},
        }
        for label, plan in cases.items():
            with self.subTest(label=label):
                with self.assertRaises(ValueError):
                    b.render_approved_plan_scope(plan)


class TestPlanBinding(PlanBase):
    def _card_with(self, plan=None):
        plan = plan or {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/true"]}]}
        res, card, state = self.mint_card(plan)
        self.assertTrue(res["ok"], res)
        self.assertTrue(card["sandbox_request"], card)
        return card, state

    def test_plan_hash_tamper_is_rejected(self):
        card, _state = self._card_with()
        tampered = {"version": 1, "steps": [{"type": "exec", "argv": ["/bin/echo", "tampered"]}]}

        def mutate(m):
            m["sandbox_plan"] = tampered
            m["sandbox_scope"] = b.render_approved_plan_scope(tampered)

        self.mutate_card(card["id"], mutate)
        with mock.patch.object(
                b, "_execute_approved_plan",
                return_value=("report", {"ok": True, "failed_step": None, "steps": []})) as execute:
            res, run = self.approve(card["id"])
        self.assertFalse(res["ok"], res)
        self.assertIn("hash", res["error"].lower())
        execute.assert_not_called()
        run.assert_not_called()

    def test_tampered_plan_sha_scope_and_content_are_rejected(self):
        mutations = {
            "plan-sha": lambda m: m.__setitem__("sandbox_plan_sha256", "f" * 64),
            "scope": lambda m: m.__setitem__("sandbox_scope", m["sandbox_scope"] + "\nextra"),
            "content": lambda m: m.__setitem__(
                "content", m["content"].replace("/bin/true", "/bin/echo")),
            "content-removed": lambda m: m.__setitem__("content", "no plan here"),
        }
        for label, mutator in mutations.items():
            with self.subTest(label=label):
                b.HISTORY_FILE.unlink(missing_ok=True)
                card, _state = self._card_with()
                self.mutate_card(card["id"], mutator)
                with mock.patch.object(b, "_execute_approved_plan") as execute:
                    res, run = self.approve(card["id"])
                self.assertFalse(res["ok"], res)
                self.assertIn("refused", res["error"].lower())
                execute.assert_not_called()
                run.assert_not_called()

    def test_pre_1_1_4_card_without_structured_plan_is_rejected(self):
        mutations = {
            "no-plan-fields": lambda m: (m.pop("sandbox_plan", None),
                                         m.pop("sandbox_plan_sha256", None)),
            "legacy-prose": lambda m: (
                m.__setitem__("sandbox_plan", None),
                m.__setitem__("sandbox_plan_sha256", ""),
                m.__setitem__("sandbox_scope", "Proposed Actions:\n- touch /tmp/x"),
            ),
        }
        for label, mutator in mutations.items():
            with self.subTest(label=label):
                b.HISTORY_FILE.unlink(missing_ok=True)
                card, _state = self._card_with()
                self.mutate_card(card["id"], mutator)
                with mock.patch.object(b, "_execute_approved_plan") as execute:
                    res, run = self.approve(card["id"])
                self.assertFalse(res["ok"], res)
                self.assertIn("older botty", res["error"].lower())
                execute.assert_not_called()
                run.assert_not_called()


class TestApprovedExec(PlanBase):
    def test_exec_does_not_interpret_shell_metacharacters(self):
        work = os.path.realpath(self.td.name)
        marker = os.path.join(work, "shell-was-used")
        plan = {"version": 1, "steps": [
            {"type": "exec", "cwd": work,
             "argv": ["/bin/echo", "ok; touch " + marker]}]}
        report, summary = b._execute_approved_plan(b._normalize_approved_plan(plan))
        self.assertTrue(summary["ok"], report)
        self.assertIn("ok; touch " + marker, report)
        self.assertFalse(os.path.exists(marker))

    def test_exec_respects_cwd(self):
        work = os.path.realpath(self.td.name)
        plan = {"version": 1, "steps": [
            {"type": "exec", "cwd": work, "argv": ["/bin/pwd"]}]}
        report, summary = b._execute_approved_plan(b._normalize_approved_plan(plan))
        self.assertTrue(summary["ok"], report)
        self.assertIn("stdout: " + work, report)

    def test_exec_refuses_missing_or_changed_cwd(self):
        root = Path(os.path.realpath(self.td.name))
        work = root / "work"
        other = root / "other"
        work.mkdir()
        other.mkdir()
        out = root / "ran"
        plan = {"version": 1, "steps": [
            {"type": "exec", "cwd": str(work), "argv": ["/bin/touch", str(out)]}]}
        normalized = b._normalize_approved_plan(plan)
        # Missing directory.
        work.rmdir()
        report, summary = b._execute_approved_plan(normalized)
        self.assertFalse(summary["ok"], report)
        self.assertIn("cwd", report.lower())
        self.assertFalse(out.exists())
        # Directory replaced by a symlink to somewhere else.
        os.symlink(str(other), str(work))
        report2, summary2 = b._execute_approved_plan(normalized)
        self.assertFalse(summary2["ok"], report2)
        self.assertIn("cwd", report2.lower())
        self.assertFalse(out.exists())

    def test_exec_timeout_kills_process_group(self):
        root = Path(os.path.realpath(self.td.name))
        pidfile = root / "child.pid"
        code = (
            "import subprocess, sys, time; "
            "p = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)']); "
            f"open({json.dumps(str(pidfile))}, 'w').write(str(p.pid)); "
            "time.sleep(30)"
        )
        plan = {"version": 1, "steps": [
            {"type": "exec", "cwd": str(root), "argv": [sys.executable, "-c", code]}]}
        with mock.patch.object(b, "_APPROVED_EXEC_TIMEOUT_SECONDS", 1.0):
            started = time.time()
            report, summary = b._execute_approved_plan(b._normalize_approved_plan(plan))
            elapsed = time.time() - started
        self.assertLess(elapsed, 10)
        self.assertFalse(summary["ok"], report)
        self.assertIn("timed out", report)
        self.assertTrue(pidfile.exists(), "child pid was not written before timeout")
        child_pid = int(pidfile.read_text(encoding="utf-8").strip())

        def _alive(pid):
            try:
                with open(f"/proc/{pid}/stat", encoding="utf-8") as fh:
                    state = fh.read().rsplit(")", 1)[1].split()[0]
                return state != "Z"
            except FileNotFoundError:
                return False

        deadline = time.time() + 3
        while time.time() < deadline and _alive(child_pid):
            time.sleep(0.05)
        self.assertFalse(_alive(child_pid), "grandchild survived the process-group kill")

    def test_exec_truncates_and_redacts_output(self):
        root = os.path.realpath(self.td.name)
        code = (
            "import sys; "
            "print('sk-abcdefghijklmnopqrstuvwx'); "
            "print('A' * 40000); "
            "sys.stderr.write('E' * 40000)"
        )
        plan = {"version": 1, "steps": [
            {"type": "exec", "cwd": root, "argv": [sys.executable, "-c", code]}]}
        report, summary = b._execute_approved_plan(b._normalize_approved_plan(plan))
        self.assertTrue(summary["ok"], report)
        self.assertNotIn("sk-abcdefghijklmnopqrstuvwx", report)
        self.assertIn("…[REDACTED]", report)
        self.assertGreaterEqual(report.count("truncated: kept 16384"), 2)
        self.assertNotIn("A" * 20000, report)
        self.assertNotIn("E" * 20000, report)


class TestApprovedWrite(PlanBase):
    def setUp(self):
        super().setUp()
        self.root = Path(os.path.realpath(self.td.name))
        self.work = self.root / "work"
        self.work.mkdir()

    def _plan(self, path, content, expected):
        return b._normalize_approved_plan({"version": 1, "steps": [
            {"type": "write_file", "path": str(path), "content": content,
             "expected_sha256": expected}]})

    def _no_temps(self):
        return [p.name for p in self.work.iterdir() if p.name.startswith(".botty-plan-tmp-")]

    def test_write_file_creates_new_file_0600(self):
        target = self.work / "new.txt"
        report, summary = b._execute_approved_plan(self._plan(target, "hello\nworld", None))
        self.assertTrue(summary["ok"], report)
        self.assertEqual(target.read_text(encoding="utf-8"), "hello\nworld")
        self.assertEqual(stat.S_IMODE(os.lstat(target).st_mode), 0o600)
        self.assertIn("11 bytes created", report)
        self.assertEqual(self._no_temps(), [])

    def test_write_file_refuses_existing_when_expected_null(self):
        target = self.work / "exists.txt"
        target.write_text("keep", encoding="utf-8")
        report, summary = b._execute_approved_plan(self._plan(target, "new", None))
        self.assertFalse(summary["ok"], report)
        self.assertEqual(target.read_text(encoding="utf-8"), "keep")
        self.assertEqual(self._no_temps(), [])

    def test_write_file_overwrites_preserving_mode_when_hash_matches(self):
        target = self.work / "old.txt"
        old = b"old bytes"
        target.write_bytes(old)
        os.chmod(target, 0o640)
        report, summary = b._execute_approved_plan(
            self._plan(target, "new bytes", _sha256_bytes(old)))
        self.assertTrue(summary["ok"], report)
        self.assertEqual(target.read_text(encoding="utf-8"), "new bytes")
        self.assertEqual(stat.S_IMODE(os.lstat(target).st_mode), 0o640)
        self.assertEqual(self._no_temps(), [])

    def test_write_file_refuses_hash_mismatch_and_deleted_file(self):
        target = self.work / "drift.txt"
        target.write_bytes(b"original")
        wrong = _sha256_bytes(b"different")
        report, summary = b._execute_approved_plan(self._plan(target, "overwrite", wrong))
        self.assertFalse(summary["ok"], report)
        self.assertIn("expected_sha256", report)
        self.assertEqual(target.read_bytes(), b"original")
        self.assertEqual(self._no_temps(), [])

        target.unlink()
        report2, summary2 = b._execute_approved_plan(
            self._plan(target, "overwrite", _sha256_bytes(b"original")))
        self.assertFalse(summary2["ok"], report2)
        self.assertIn("does not exist", report2)
        self.assertFalse(target.exists())
        self.assertEqual(self._no_temps(), [])

    def test_write_file_refuses_symlink_leaf(self):
        victim = self.root / "victim.txt"
        victim.write_bytes(b"target")
        link = self.work / "link.txt"
        os.symlink(str(victim), str(link))
        report, summary = b._execute_approved_plan(
            self._plan(link, "pwned", _sha256_bytes(b"target")))
        self.assertFalse(summary["ok"], report)
        self.assertIn("symlink", report.lower())
        self.assertTrue(os.path.islink(link))
        self.assertEqual(victim.read_bytes(), b"target")
        self.assertEqual(self._no_temps(), [])

    def test_write_file_refuses_symlinked_parent_dir(self):
        real_parent = self.root / "real-parent"
        real_parent.mkdir()
        link_parent = self.root / "link-parent"
        os.symlink(str(real_parent), str(link_parent))
        target = link_parent / "file.txt"
        report, summary = b._execute_approved_plan(self._plan(target, "data", None))
        self.assertFalse(summary["ok"], report)
        self.assertIn("symlink", report.lower())
        self.assertFalse((real_parent / "file.txt").exists())
        self.assertEqual([p.name for p in real_parent.iterdir()], [])


class TestStopOnFirstFailure(PlanBase):
    def test_stop_on_first_failure_skips_remaining(self):
        root = Path(os.path.realpath(self.td.name))
        third = root / "third.txt"
        plan = {"version": 1, "steps": [
            {"type": "exec", "cwd": str(root), "argv": ["/bin/true"]},
            {"type": "exec", "cwd": str(root), "argv": ["/bin/false"]},
            {"type": "write_file", "path": str(third), "content": "should not run",
             "expected_sha256": None},
        ]}
        report, summary = b._execute_approved_plan(b._normalize_approved_plan(plan))
        self.assertFalse(summary["ok"], report)
        self.assertEqual([s["status"] for s in summary["steps"]],
                         ["ok", "failed", "skipped"])
        self.assertEqual(summary["failed_step"], 2)
        self.assertFalse(third.exists())
        self.assertIn("3. WRITE_FILE skipped (earlier step failed)", report)


class TestNoYoloOrHermesSpawn(PlanBase):
    def test_approved_run_never_spawns_hermes(self):
        root = Path(os.path.realpath(self.td.name))
        target = root / "direct.txt"
        plan = {"version": 1, "steps": [
            {"type": "write_file", "path": str(target), "content": "direct",
             "expected_sha256": None}]}
        res, card, _state = self.mint_card(plan)
        self.assertTrue(res["ok"], res)
        with mock.patch.object(b, "run_bounded_process") as run, \
             mock.patch.object(b.subprocess, "Popen") as popen, \
             mock.patch.object(b, "send_system_notification", return_value=None):
            res2 = b.ask("I approve this action.", bypass_sandbox=True, approve_id=card["id"])
        self.assertTrue(res2["ok"], res2)
        run.assert_not_called()
        popen.assert_not_called()
        self.assertEqual(target.read_text(encoding="utf-8"), "direct")
        self.assertNotIn("hermes", res2["response"].lower())

    def test_no_yolo_in_backend_source(self):
        source = Path(b.__file__).read_text(encoding="utf-8")
        self.assertNotIn("--yolo", source)
        self.assertNotIn("HERMES_YOLO_MODE", source)


class TestCommandAllowlist(PlanBase):
    def _write_config(self, text):
        self.install_botty_profile()
        (self.botty_profile / "config.yaml").write_text(text, encoding="utf-8")

    def test_top_level_command_allowlist_weakens_gate(self):
        self._write_config(
            "model: x\n"
            "command_allowlist:\n"
            "  - \"git *\"\n"
        )
        result = b.hermes_approval_enforcement()
        self.assertTrue(result["hermes_allowlist"], result)
        self.assertNotEqual(result["effective"], "enforced", result)
        self.assertIn("command_allowlist", result["effective"].lower())

    def test_top_level_command_allowlist_fallback_regex(self):
        self._write_config(
            "model: x\n"
            "command_allowlist: [\"git *\"]\n"
        )
        with mock.patch.dict(sys.modules, {"yaml": None}):
            result = b.hermes_approval_enforcement()
        self.assertTrue(result["hermes_allowlist"], result)
        self.assertNotEqual(result["effective"], "enforced", result)

    def test_approvals_command_allowlist_still_detected(self):
        self._write_config(
            "approvals:\n"
            "  command_allowlist:\n"
            "    - \"git *\"\n"
        )
        result = b.hermes_approval_enforcement()
        self.assertTrue(result["hermes_allowlist"], result)
        self.assertNotEqual(result["effective"], "enforced", result)

    def test_empty_allowlist_is_enforced(self):
        self._write_config(
            "approvals:\n"
            "  single_query_mode: deny\n"
            "command_allowlist: []\n"
        )
        result = b.hermes_approval_enforcement()
        self.assertFalse(result["hermes_allowlist"], result)
        self.assertEqual(result["effective"], "enforced", result)


class TestPanelQml(unittest.TestCase):
    def test_card_requires_plan_sha_and_new_wording(self):
        text = Path(__file__).with_name("Panel.qml").read_text(encoding="utf-8")
        self.assertIn("if (!m.sandbox_plan_sha256) return false", text)
        self.assertNotIn("unrestricted run scoped only by the proposal above", text)
        self.assertIn(
            "Approving executes ONLY the exact steps shown above directly in Botty "
            "(no shell interpretation, no agent --yolo run). Stops on the first failure.",
            text,
        )
        self.assertIn('"Approve & execute plan"', text)
        self.assertIn("textFormat: Text.PlainText", text)


if __name__ == "__main__":
    unittest.main()
