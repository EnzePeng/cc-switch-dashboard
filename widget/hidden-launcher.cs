using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;

internal static class HiddenLauncher
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Length == 0)
        {
            return 2;
        }

        try
        {
            string root = Path.GetDirectoryName(
                System.Reflection.Assembly.GetExecutingAssembly().Location
            );
            string windowsDirectory = Environment.GetFolderPath(
                Environment.SpecialFolder.Windows
            );
            string powerShell = Path.Combine(
                windowsDirectory,
                @"System32\WindowsPowerShell\v1.0\powershell.exe"
            );

            string mode = args[0].ToLowerInvariant();
            string scriptPath;
            var powerShellArguments = new List<string>();
            bool useSta = false;
            string logRoot;

            switch (mode)
            {
                case "widget":
                    scriptPath = Path.Combine(root, "widget.ps1");
                    useSta = true;
                    logRoot = WidgetLogRoot();
                    powerShellArguments.Add("-TaskHost");
                    break;
                case "supervisor":
                    scriptPath = Path.Combine(root, "widget-supervisor.ps1");
                    logRoot = WidgetLogRoot();
                    powerShellArguments.Add("-TaskHost");
                    break;
                case "dashboard-start":
                    if (args.Length < 2)
                    {
                        return 3;
                    }
                    scriptPath = args[1];
                    logRoot = WidgetLogRoot();
                    powerShellArguments.Add("-Action");
                    powerShellArguments.Add("start");
                    break;
                case "dashboard-run":
                    if (args.Length < 4)
                    {
                        return 4;
                    }
                    scriptPath = args[1];
                    logRoot = DashboardLogRoot();
                    powerShellArguments.Add("-Action");
                    powerShellArguments.Add("run");
                    powerShellArguments.Add("-Port");
                    powerShellArguments.Add(args[2]);
                    powerShellArguments.Add("-BindHost");
                    powerShellArguments.Add(args[3]);
                    break;
                case "full-shutdown":
                    if (args.Length < 2)
                    {
                        return 9;
                    }
                    scriptPath = args[1];
                    logRoot = WidgetLogRoot();
                    powerShellArguments.Add("-Action");
                    powerShellArguments.Add("full-shutdown");
                    break;
                case "supervisor-test":
                    if (args.Length < 6)
                    {
                        return 5;
                    }
                    scriptPath = Path.Combine(root, "widget-supervisor.ps1");
                    logRoot = args[2];
                    powerShellArguments.Add("-TaskHost");
                    powerShellArguments.Add("-ProcessNameOverride");
                    powerShellArguments.Add(args[1]);
                    powerShellArguments.Add("-PollMilliseconds");
                    powerShellArguments.Add("200");
                    powerShellArguments.Add("-MaxIterations");
                    powerShellArguments.Add(args[4]);
                    powerShellArguments.Add("-StateRootOverride");
                    powerShellArguments.Add(args[2]);
                    powerShellArguments.Add("-MutexNameOverride");
                    powerShellArguments.Add(args[3]);
                    powerShellArguments.Add("-WidgetTaskNameOverride");
                    powerShellArguments.Add(args[5]);
                    powerShellArguments.Add("-SkipTaskControl");
                    break;
                default:
                    return 6;
            }

            if (!File.Exists(scriptPath))
            {
                return 7;
            }
            if (!Directory.Exists(logRoot))
            {
                Directory.CreateDirectory(logRoot);
            }

            var commandArguments = new StringBuilder();
            commandArguments.Append("-NoProfile -NonInteractive ");
            if (useSta)
            {
                commandArguments.Append("-STA ");
            }
            commandArguments.Append("-ExecutionPolicy Bypass -File ");
            commandArguments.Append(QuoteArgument(scriptPath));
            foreach (string argument in powerShellArguments)
            {
                commandArguments.Append(' ');
                commandArguments.Append(QuoteArgument(argument));
            }

            var startInfo = new ProcessStartInfo
            {
                FileName = powerShell,
                Arguments = commandArguments.ToString(),
                WorkingDirectory = root,
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };

            string outLog = Path.Combine(logRoot, "hidden-launcher.out.log");
            string errorLog = Path.Combine(logRoot, "hidden-launcher.err.log");
            using (var process = new Process())
            {
                process.StartInfo = startInfo;
                process.OutputDataReceived += (sender, eventArgs) =>
                {
                    if (eventArgs.Data != null)
                    {
                        AppendLog(outLog, "out " + eventArgs.Data);
                    }
                };
                process.ErrorDataReceived += (sender, eventArgs) =>
                {
                    if (eventArgs.Data != null)
                    {
                        AppendLog(errorLog, "err " + eventArgs.Data);
                    }
                };

                if (!process.Start())
                {
                    return 8;
                }
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        catch (Exception exception)
        {
            try
            {
                AppendLog(
                    Path.Combine(WidgetLogRoot(), "hidden-launcher.err.log"),
                    exception.ToString()
                );
            }
            catch
            {
            }
            return 1;
        }
    }

    private static string WidgetLogRoot()
    {
        return Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            @"CCSwitchUsageWidget\logs"
        );
    }

    private static string DashboardLogRoot()
    {
        return Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            @"CCSwitchDashboard\logs"
        );
    }

    private static void AppendLog(string path, string message)
    {
        try
        {
            File.AppendAllText(
                path,
                DateTime.UtcNow.ToString("o") + " " + message + Environment.NewLine,
                new UTF8Encoding(true)
            );
        }
        catch
        {
        }
    }

    private static string QuoteArgument(string value)
    {
        if (value.Length > 0 && value.IndexOfAny(new[] { ' ', '\t', '"' }) < 0)
        {
            return value;
        }

        var result = new StringBuilder();
        result.Append('"');
        int backslashes = 0;
        foreach (char character in value)
        {
            if (character == '\\')
            {
                backslashes += 1;
                continue;
            }
            if (character == '"')
            {
                result.Append('\\', (backslashes * 2) + 1);
                result.Append('"');
                backslashes = 0;
                continue;
            }
            result.Append('\\', backslashes);
            backslashes = 0;
            result.Append(character);
        }
        result.Append('\\', backslashes * 2);
        result.Append('"');
        return result.ToString();
    }
}
