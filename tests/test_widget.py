from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TEST_SCRIPT = ROOT / "tests" / "widget_common_test.ps1"
MASCOT_TEST_SCRIPT = ROOT / "tests" / "widget_mascot_test.ps1"
WIDGET_SCRIPT = ROOT / "widget" / "widget.ps1"
WIDGET_MANAGER = ROOT / "widget" / "manage-widget.ps1"
WIDGET_SUPERVISOR = ROOT / "widget" / "widget-supervisor.ps1"
LIFECYCLE_COMMON = ROOT / "widget" / "lifecycle-common.ps1"
HIDDEN_LAUNCHER = ROOT / "widget" / "hidden-launcher.cs"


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

    def test_widget_mascot_active_and_filter_states(self) -> None:
        completed = subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(MASCOT_TEST_SCRIPT),
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=60,
            check=False,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        payload = json.loads(completed.stdout)
        self.assertGreaterEqual(len(payload["passed"]), 3)
        self.assertEqual(payload["failed"], [])

    def test_widget_uses_api_and_separate_scheduled_task(self) -> None:
        widget = WIDGET_SCRIPT.read_text(encoding="utf-8")
        common = (ROOT / "widget" / "widget-common.ps1").read_text(encoding="utf-8")
        manager = WIDGET_MANAGER.read_text(encoding="utf-8")
        supervisor = WIDGET_SUPERVISOR.read_text(encoding="utf-8")
        lifecycle = LIFECYCLE_COMMON.read_text(encoding="utf-8")
        launcher = HIDDEN_LAUNCHER.read_text(encoding="utf-8")
        self.assertIn("/api/usage?start=$today&end=$today", widget)
        self.assertIn('Width="168"', widget)
        self.assertIn('Height="58"', widget)
        self.assertIn('CornerRadius="14"', widget)
        for mascot in ("MascotDs", "MascotClaude", "MascotGpt", "MascotGrok", "MascotGemini"):
            self.assertIn(f'x:Name="{mascot}"', widget)
            self.assertIn(f'x:Name="{mascot}Glow"', widget)
            self.assertIn(f'x:Name="{mascot}Select"', widget)
        mascot_order = [
            widget.index(f'x:Name="{mascot}Glow"')
            for mascot in ("MascotDs", "MascotClaude", "MascotGpt", "MascotGrok", "MascotGemini")
        ]
        self.assertEqual(mascot_order, sorted(mascot_order), "mascot order changed")
        self.assertIn("ActivePlate", widget)
        self.assertIn("ActiveRing", widget)
        self.assertIn("MascotGptBody", widget)
        self.assertIn("Refresh-WidgetActivity", widget)
        self.assertIn("/api/activity?window=$script:WidgetActivityWindowSeconds", widget)
        self.assertIn("WidgetActivityWindowSeconds = 60", common)
        self.assertIn("ConvertFrom-WidgetActivityJson", common)
        self.assertIn("Get-WidgetRecentFamilies", common)
        self.assertNotIn("Get-WidgetActiveFamilies", common)
        self.assertNotIn("$usage.ActiveFamilies", widget)
        self.assertIn("最近 1 分钟有请求", widget)
        self.assertIn("最近 1 分钟无请求", widget)
        self.assertNotIn("正在使用", widget)
        self.assertNotIn("未使用", widget)
        self.assertIn("Toggle-WidgetModelFilter", widget)
        self.assertIn("family=$filterFamilies", widget)
        self.assertIn("模型筛选", widget)
        self.assertIn('Margin="0"', widget)
        self.assertNotIn("DropShadowEffect", widget)
        self.assertIn("SetWindowCompositionAttribute", widget)
        self.assertIn("translucent-fallback", widget)
        self.assertNotIn("LinearGradientBrush", widget)
        self.assertIn("GetDpiForWindow", widget)
        self.assertIn("Select-WidgetScreenForPoint", widget)
        self.assertNotIn("cc-switch.db", widget)
        self.assertNotIn("sqlite", widget.lower())
        self.assertIn("CCSwitchUsageWidget", manager)
        self.assertIn("MultipleInstances IgnoreNew", manager)
        self.assertIn('"CCSwitchUsageDashboard"', manager)
        self.assertIn("CCSwitchUsageWidgetSupervisor", manager)
        self.assertIn("enable-autofollow", manager)
        self.assertIn("disable-autofollow", manager)
        self.assertIn("lifecycle-status", manager)
        self.assertIn("New-ScheduledTaskTrigger -AtLogOn", manager)
        self.assertIn("Local\\CCSwitchUsageWidgetSupervisor", supervisor)
        self.assertIn("$processName", supervisor)
        self.assertIn('"cc-switch"', lifecycle)
        self.assertIn("CreateNoWindow = true", launcher)
        self.assertIn('case "widget":', launcher)
        self.assertIn('case "supervisor":', launcher)
        self.assertIn('case "dashboard-start":', launcher)
        self.assertIn('case "dashboard-run":', launcher)
        self.assertIn("Compile-HiddenLauncher", manager)
        self.assertIn("/target:winexe", manager)
        self.assertIn("visibleConsoleWindowCount", manager)
        self.assertIn("helperVisibleWindowCount", manager)
        self.assertIn("visibleWidgetWindowCount", manager)
        self.assertIn("hide-widget", manager)
        self.assertIn("show-widget", manager)
        self.assertIn("full-shutdown", manager)
        self.assertIn("隐藏悬浮框（看板继续运行）", widget)
        self.assertIn("显示悬浮框", widget)
        self.assertIn("完全关闭看板后台", widget)
        self.assertIn("自动跟随 CC Switch", widget)
        self.assertNotIn('"退出悬浮框"', widget)
        self.assertNotIn('-FilePath "powershell.exe"', widget)

    def test_lifecycle_command_contract(self) -> None:
        completed = subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(WIDGET_MANAGER),
                "-Action",
                "validate",
                "-Json",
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
        self.assertTrue(payload["valid"])
        self.assertEqual(payload["supervisorTaskName"], "CCSwitchUsageWidgetSupervisor")
        self.assertEqual(payload["lifecycleProcessName"], "cc-switch")
        self.assertEqual(payload["launchMode"], "winexe-create-no-window")
        self.assertTrue(payload["launcherSourceExists"])
        self.assertEqual(payload["launcherSubsystem"], 2)
        self.assertEqual(
            payload["lifecycleCommands"],
            [
                "enable-autofollow",
                "disable-autofollow",
                "lifecycle-status",
                "hide-widget",
                "show-widget",
                "full-shutdown",
            ],
        )


if __name__ == "__main__":
    unittest.main()
