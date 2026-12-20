"""仅操作临时报告，禁止触发真实桌面截图。"""

import io
import json
import subprocess as sp
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import run


class ReportTest(unittest.TestCase):
    def test_private_arguments(self):
        args = ["driver", "--text", "private_sample"]
        for error in (
            sp.TimeoutExpired(args, 5),
            sp.CalledProcessError(3, args, stderr=b"private_sample"),
            FileNotFoundError(2, "missing", "/home/private_sample"),
        ):
            with self.subTest(error=type(error).__name__):
                self.assertNotIn("private_sample", run.failure_reason(error))

    @patch.object(run, "capture")
    def test_failed_submission(self, capture):
        with (
            tempfile.TemporaryDirectory() as root,
            redirect_stdout(io.StringIO()) as stdout,
        ):
            out = Path(root)
            session = run.Session(
                SimpleNamespace(
                    out=out, bundle=out, worker="x11", text="private_sample"
                )
            )

            def fail():
                session.stage = "submit"
                session.row.update(trace_id="123", diagnostic="route.blocked")
                raise sp.TimeoutExpired(["driver", "private_sample"], 5)

            session.case("custom", fail)
            capture.assert_called_once()
            self.assertEqual(run.report(out, session.rows, system="Linux"), 1)
            data = json.loads((out / "results.json").read_text())
            self.assertEqual(data["tests"][0]["stage"], "submit")
            self.assertEqual(data["summary"]["failed"], 1)
            report = (out / "report.md").read_text()
            self.assertIn("route.blocked", report)
            self.assertIn("123", report)
            for file in out.iterdir():
                self.assertNotIn("private_sample", file.read_text())
            self.assertNotIn("private_sample", stdout.getvalue())
