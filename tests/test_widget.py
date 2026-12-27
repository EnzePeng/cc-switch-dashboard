from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TEST_SCRIPT = ROOT / "tests" / "widget_common_test.ps1"
WIDGET_SCRIPT = ROOT / "widget" / "widget.ps1"
WIDGET_MANAGER = ROOT / "widget" / "manage-widget.ps1"


class WidgetCommonTests(unittest.TestCase):
    def test_widget_common_contracts(self) -> None:
        completed = subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(TEST_SCRIPT),
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        payload = json.loads(completed.stdout)
        self.assertGreaterEqual(len(payload["passed"]), 10)
        self.assertEqual(payload["failed"], [])

    def test_widget_uses_api_and_separate_scheduled_task(self) -> None:
        widget = WIDGET_SCRIPT.read_text(encoding="utf-8")
        manager = WIDGET_MANAGER.read_text(encoding="utf-8")
        self.assertIn("/api/usage?start=$today&end=$today", widget)
        self.assertIn('Width="220"', widget)
        self.assertIn('Height="52"', widget)
        self.assertIn("GetDpiForWindow", widget)
        self.assertIn("Select-WidgetScreenForPoint", widget)
        self.assertNotIn("cc-switch.db", widget)
        self.assertNotIn("sqlite", widget.lower())
        self.assertIn("CCSwitchUsageWidget", manager)
        self.assertIn("MultipleInstances IgnoreNew", manager)
        self.assertIn('"CCSwitchUsageDashboard"', manager)


if __name__ == "__main__":
    unittest.main()
