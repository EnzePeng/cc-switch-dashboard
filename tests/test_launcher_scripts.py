from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / "manage-dashboard.ps1"
WRAPPER = ROOT / "dashboard-task.bat"


class LauncherScriptTests(unittest.TestCase):
    def test_launcher_validate_returns_expected_configuration(self) -> None:
        completed = subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(MANAGER),
                "-Action",
                "validate",
                "-Json",
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=20,
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        payload = json.loads(completed.stdout)
        self.assertTrue(payload["valid"])
        self.assertEqual(payload["taskName"], "CCSwitchUsageDashboard")
        self.assertEqual(payload["port"], 8787)
        self.assertFalse(payload["automaticTrigger"])
        self.assertTrue(payload["noWindowTaskAction"])
        self.assertTrue(payload["scheduledTaskCmdlets"])
        self.assertTrue(Path(payload["serverScript"]).is_file())
        self.assertTrue(Path(payload["pythonExecutable"]).is_file())
        self.assertTrue(Path(payload["hiddenLauncher"]).is_file())

    def test_launcher_uses_on_demand_task_without_logon_trigger(self) -> None:
        script = MANAGER.read_text(encoding="utf-8")
        wrapper = WRAPPER.read_text(encoding="utf-8")
        self.assertIn("New-ScheduledTaskPrincipal", script)
        self.assertIn("-LogonType Interactive", script)
        self.assertIn("Register-ScheduledTask", script)
        self.assertIn("Start-ScheduledTask", script)
        self.assertIn("Stop-ScheduledTask", script)
        self.assertIn("Unregister-ScheduledTask", script)
        self.assertIn("MultipleInstances IgnoreNew", script)
        self.assertIn("Compile-DashboardHiddenLauncher", script)
        self.assertIn('dashboard-run "{0}"', script)
        self.assertNotIn("New-ScheduledTaskTrigger", script)
        self.assertIn("manage-dashboard.ps1", wrapper)


if __name__ == "__main__":
    unittest.main()
