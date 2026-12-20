"""Run the native watcher against disposable databases. No real keyboard or Skydive calls."""
import json
import os
import re
from pathlib import Path
import select
import sqlite3
import subprocess
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / "skydive-control/scripts"
TEXT = "只测试：中文 'hello' $HOME"


class BundledCLITests(unittest.TestCase):
    def test_universal_cli_runs_without_setup(self):
        cli = SCRIPTS / "skylive"
        subprocess.run(["lipo", cli, "-verify_arch", "arm64", "x86_64"], check=True)
        subprocess.run(["codesign", "--verify", "--strict", "--all-architectures", cli],
                       check=True)
        with tempfile.TemporaryDirectory() as folder:
            result = subprocess.run([cli, "--version"], cwd=folder, env={"HOME": folder},
                                    capture_output=True, text=True, check=True, timeout=5)
        self.assertRegex(result.stdout.strip(), r"^skylive \d+\.\d+\.\d+$")
        self.assertEqual(result.stderr, "")


class FeedbackTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        cls.mock = Path(cls.temp.name) / "mock"
        subprocess.run(["swiftc", "-D", "SKYDIVE_TEST_INPUT", SCRIPTS / "skylive.swift",
                        "-o", cls.mock], check=True)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "tasks.sqlite3"
        self.env = dict(os.environ, SKYDIVE_TASK_DB=str(self.path))
        self.writer = sqlite3.connect(self.path)
        self.addCleanup(self.writer.close)
        self.writer.execute("PRAGMA journal_mode=WAL")
        self.writer.execute("CREATE TABLE tasks(id INTEGER PRIMARY KEY, record BLOB NOT NULL)")
        self.insert(1, state="done", reason="success")

    def insert(self, n, **overrides):
        row = dict(id=n, source="typed", created=time.time(), state="active",
                   submission_id=f"receipt-{n}", request=TEXT)
        row.update(overrides)
        self.writer.execute("INSERT OR REPLACE INTO tasks VALUES (?,?)",
                            (n, json.dumps(row).encode()))

    def call(self, *args, status=0, binary=None, data=""):
        result = subprocess.run([binary or SCRIPTS / "skylive", *args], env=self.env,
                                text=True, input=data, capture_output=True, timeout=3)
        self.assertEqual(result.returncode, status, result.stderr + result.stdout)
        self.assertNotIn(TEXT, result.stdout)
        if binary != self.mock:
            self.assertNotIn(TEXT, result.stderr)
        return [json.loads(line) for line in result.stdout.splitlines()]

    def start(self, timeout="2", *, title=False, delegated=False):
        title = title or delegated
        flags = [] if title else ["--status-only"]
        action = "delegate" if delegated else "send"
        process = subprocess.Popen([self.mock, action, *flags, "--timeout", timeout],
                                   env=self.env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def cleanup():
            if process.poll() is None:
                process.kill()
            process.wait()
            process.stdout.close()
            process.stderr.close()
        self.addCleanup(cleanup)
        process.stdin.write((TEXT+"\n").encode())
        process.stdin.close()
        if not delegated:
            self.assertEqual(self.event(process)["event"], "return_sent")
        self.assertTrue(select.select([process.stderr], [], [], 3)[0])
        process.prompt = process.stderr.readline().decode().rstrip("\n")
        if title:
            self.assertTrue(process.prompt.startswith(TEXT + " "))
            process.marker = re.search(r'OK <result> ([0-9A-F]{8})"', process.prompt)[1]
            self.assertIn(f'NO <reason> {process.marker}"', process.prompt)
        else:
            self.assertEqual(process.prompt, TEXT)
        return process

    def event(self, process):
        self.assertTrue(select.select([process.stdout], [], [], 3)[0])
        line = process.stdout.readline()
        self.assertNotIn(TEXT.encode(), line)
        return json.loads(line)

    def test_match_then_follow_bound_id_without_changed(self):
        p = self.start()
        with self.writer:
            self.insert(2, source="spoken_summary")
            self.insert(3, request="unrelated")
            self.insert(4, created=1)
            self.insert(5)
        accepted = self.event(p)
        self.assertEqual((accepted["event"], accepted["task_id"], accepted["outcome"]),
                         ("accepted", 5, "pending"))
        with self.writer:
            self.insert(6, state="done", reason="paused")
            self.insert(5, state="done", reason="success")
        final = self.event(p)
        self.assertEqual((final["task_id"], final["outcome"]), (5, "success"))
        self.assertEqual(p.wait(2), 0)

    def test_ambiguous(self):
        p = self.start()
        with self.writer:
            self.insert(2)
            self.insert(3)
        self.assertEqual(self.event(p)["event"], "unknown")
        self.assertEqual(p.wait(2), 3)

    def test_changed_identity(self):
        p = self.start()
        with self.writer:
            self.insert(2)
        self.assertEqual(self.event(p)["task_id"], 2)
        with self.writer:
            self.insert(2, submission_id="replaced", state="done")
        self.assertEqual(self.event(p)["event"], "unknown")
        self.assertEqual(p.wait(2), 3)

    def test_status_and_wait(self):
        for index, (state, reason, expected) in enumerate([
                ("done", None, "ended_unverified"), ("done", "paused", "paused"),
                ("done", "success", "success"), ("done", "other", "ended_unverified"),
                ("failed", None, "failed"), ("cancelled", None, "cancelled"),
                ("active", None, "pending")], 2):
            with self.writer:
                self.insert(index, state=state, reason=reason)
            event = self.call("status", str(index))[0]
            self.assertEqual(event["outcome"], expected)
        self.call("status", "999", status=2)
        self.assertEqual(self.call("wait", "8", "--timeout", ".08", status=3)[-1]["task_id"], 8)
        self.assertEqual(self.call("wait", "1")[0]["outcome"], "success")

    def test_missing_database_is_not_created(self):
        missing = self.path.with_name("missing.sqlite3")
        self.env["SKYDIVE_TASK_DB"] = str(missing)
        self.call("status", "1", status=2)
        self.assertEqual(self.call("send", TEXT, binary=self.mock, status=3)[0]["event"],
                         "feedback_unavailable")
        self.assertFalse(missing.exists())

    def test_timeout_and_lock(self):
        p = self.start(".35")
        self.call("send", TEXT, binary=self.mock, status=2)
        self.assertEqual(self.event(p)["event"], "timeout")
        self.assertEqual(p.wait(2), 3)

    def test_input_rejected_before_ui(self):
        for text in ("", "a\nb", "x" * 8193, "x" * 8192):
            self.call("send", binary=self.mock, data=text, status=2)
        self.call("send", "--timeout", "nan", binary=self.mock, data=TEXT, status=2)

    def test_v3_roundtrip_and_query(self):
        p = self.start(title=True)
        with self.writer:
            self.insert(2, request=TEXT, state="done", reason="success")
            self.insert(3, request=p.prompt, title=f"OK too soon {p.marker}")
        first = self.event(p)
        self.assertEqual(first["task_id"], 3)
        self.assertNotIn("result", first)
        with self.writer:
            self.insert(3, request=p.prompt, title=f"OK 结果为 56,088 {p.marker}", state="done", reason="success")
        result = self.event(p)
        self.assertEqual(p.wait(2), 0)
        self.assertEqual(result["outcome"], "success")
        self.assertEqual(result["result"], "结果为 56,088")
        self.assertNotIn(p.marker, json.dumps(result))
        for action in ["status", "wait"]:
            self.assertEqual(self.call(action, "3")[0], result)

    def test_title_after_done(self):
        p = self.start(title=True)
        with self.writer:
            self.insert(2, request=p.prompt, state="done", title="", reason="success")
        time.sleep(.15)
        with self.writer:
            self.insert(2, request=p.prompt, state="done", title=f"OK 56088 {p.marker}", reason="success")
        self.assertEqual(self.event(p)["result"], "56088")
        self.assertEqual(p.wait(2), 0)

    def test_missing_or_invalid_never_reports_success(self):
        p = self.start(".25", title=True)
        with self.writer:
            self.insert(2, request=p.prompt, state="done", reason="success")
        self.assertEqual(self.event(p)["reply_status"], "missing")
        self.assertEqual(p.wait(2), 3)
        for bad in ["", "OK 42", "OK 42 BADTOKEN", "普通摘要", f"OK {p.marker}",
                    f"OK 42 {p.marker} extra", f"OK <result> {p.marker}", f"OK abc\nxyz {p.marker}",
                    f"OK {p.marker} NO conflict {p.marker}", f"OK  {p.marker}"]:
            with self.subTest(bad=bad), self.writer:
                self.insert(2, request=p.prompt, title=bad, state="done", reason="success")
            event = self.call("status", "2", status=3)[0]
            self.assertEqual(event["outcome"], "ended_unverified")
            self.assertNotIn("result", event)
            self.assertNotIn("blocked_reason", event)

    def test_blocked_or_conflicting_state(self):
        p = self.start(title=True)
        with self.writer:
            self.insert(2, request=p.prompt, state="done", title=f"NO 窗口不可用 {p.marker}", reason="success")
        event = self.event(p)
        self.assertEqual(p.wait(2), 0)
        self.assertEqual(event["outcome"], "blocked")
        self.assertEqual(event["blocked_reason"], "窗口不可用")
        for reason in ["paused", "failed", "cancelled"]:
            with self.writer:
                self.insert(2, request=p.prompt, state="done", title=f"OK 已完成 {p.marker}", reason=reason)
            result = self.call("status", "2")[0]
            self.assertEqual(result["outcome"], reason)
            self.assertNotIn("result", result)

    def test_unique_marker_and_unrelated_titles(self):
        first = self.start(title=True)
        with self.writer:
            self.insert(2, request=first.prompt, state="done", title=f"OK a {first.marker}")
        self.assertEqual(first.wait(2), 0)
        second = self.start(title=True)
        self.assertNotEqual(first.marker, second.marker)
        with self.writer:
            self.insert(3, request=first.prompt, state="done", title=f"OK stale {first.marker}")
            self.insert(4, request=second.prompt, state="done", title=f"OK b {second.marker}")
            self.insert(5, request=TEXT, state="done", title=f"OK other {second.marker}")
        self.assertEqual(self.event(second)["result"], "b")
        self.assertEqual(second.wait(2), 0)
        self.assertNotIn("result", self.call("status", "5")[0])

    def test_original_calculator_receipt(self):
        # Exercise the legacy title format without a real user's task history.
        prompt = (
            'Calculate 6 × 7. Finish the current task with a visible, non-hidden task title '
            'exactly "OK <number> ABCD1234". Replace <number> with the displayed result in '
            'digits only, no commas. If blocked use title "NO <reason> ABCD1234". '
            'No annotation, speech or extra text.'
        )
        with self.writer:
            self.insert(2, request=prompt, state="done", reason="success", title="OK 42 ABCD1234")
        self.assertEqual(self.call("status", "2")[0]["result"], "42")

    def test_delegate_only_accepts_its_own_completed_answer(self):
        p = self.start(delegated=True)
        with self.writer:
            self.insert(2, state="done", reason="success", title=f"OK stale {p.marker}")
            self.insert(3, request=p.prompt, title=f"OK early {p.marker}")
        ack = self.event(p)
        self.assertEqual((ack["event"], ack["task_id"]), ("accepted", 3))
        self.assertFalse(ack["answer_ready"])
        self.assertNotIn("result", ack)
        self.assertIsNone(p.poll())
        with self.writer:
            self.insert(3, request=p.prompt, state="done", reason="success", title="")
        self.assertFalse(select.select([p.stdout], [], [], 0.15)[0])
        with self.writer:
            self.insert(3, request=p.prompt, state="done", title=f"OK 来自本次任务 {p.marker}")
        reply = self.event(p)
        self.assertEqual(reply["event"], "completed")
        self.assertEqual(reply["result"], "来自本次任务")
        self.assertTrue(reply["answer_ready"])
        self.assertEqual(p.wait(2), 0)

    def test_delegate_no_fallback_if_store_unavailable(self):
        self.env["SKYDIVE_TASK_DB"] = str(self.path.with_name("no-database.sqlite3"))
        proc = subprocess.run([self.mock, "delegate"], input=TEXT, env=self.env,
                              text=True, capture_output=True, timeout=3)
        self.assertEqual(proc.returncode, 2)
        self.assertNotIn(TEXT, proc.stderr)
        self.assertFalse(proc.stdout)
        self.assertIn("未提交", proc.stderr)

    def test_delegate_never_returns_local_answer(self):
        self.call("delegate", "--status-only", binary=self.mock, status=2, data=TEXT)
        for reason, title, status in [
                ("success", "OK 123 WRONG", 3), ("success", "", 3),
                ("success", "NO 无法操作 {marker}", 4), ("paused", "OK 123 {marker}", 4),
                ("failed", "OK 123 {marker}", 4), ("cancelled", "", 4)]:
            with self.subTest(reason=reason, title=title):
                p = self.start(".25", delegated=True)
                with self.writer:
                    self.insert(self.writer.execute("select max(id)+1 from tasks").fetchone()[0],
                                request=p.prompt, state="done", title=title.format(marker=p.marker), reason=reason)
                event = self.event(p)
                self.assertFalse(event["answer_ready"])
                self.assertNotIn("result", event)
                self.assertEqual(p.wait(2), status)

    def test_delegate_timeout_retains_task_for_wait(self):
        p = self.start(".25", delegated=True)
        with self.writer:
            self.insert(2, request=p.prompt, title="")
        self.assertEqual(self.event(p)["event"], "accepted")
        timeout = self.event(p)
        self.assertEqual((timeout["event"], timeout["task_id"]), ("timeout", 2))
        self.assertFalse(timeout["answer_ready"])
        self.assertEqual(p.wait(2), 3)
        with self.writer:
            self.insert(2, request=p.prompt, state="done", title=f"OK late {p.marker}")
        self.assertEqual(self.call("wait", "2")[0]["result"], "late")


if __name__ == "__main__":
    unittest.main()
