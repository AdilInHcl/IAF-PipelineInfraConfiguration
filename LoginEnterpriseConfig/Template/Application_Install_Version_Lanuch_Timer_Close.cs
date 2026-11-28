// TARGET:{TargetPath}
// START_IN:{TargetPath}
using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using LoginPI.Engine.ScriptBase;
using LoginPI.Engine.ScriptBase.Components;
using System.Collections.Generic;

public class LaunchApplication_GetLaunchTime_Close : ScriptBase
{
    bool isPassed = false;
    int screenshotCounter = 0;
    string intuneAppVersion = "{intune_App_Version}";
    string processName = "{process_Name}";
    string intunePackageName = "{intune_Package_Name}";
    string intuneAppName = "{intune_App_Name}";


    void Execute()
    {
        string applicationPath = @"{App_ExePath}";
        string TC_Name = string.Empty;
        // IDs of every process running just before the app is launched - anything not in this set
        // afterwards was started by the launch (see CloseLaunchedApplication). Null until then.
        HashSet<int> preLaunchIds = null;

        // Process.GetProcessesByName/FindWindow match the OS process name, which never
        // includes ".exe" - if {process_Name} gets filled in with the extension (e.g.
        // "Chrome.exe" instead of "chrome"), every lookup below silently returns nothing,
        // the launch is reported as failed, and the failure screenshot is taken even though
        // the app actually opened. Normalize once so either form works.
        processName = Path.GetFileNameWithoutExtension(processName);

        // Wrap every TakeScreenshot call so a capture/upload failure can never crash the run -
        // it just gets logged instead of silently losing the rest of the script's evidence.
        void SafeScreenshot(string name, string description)
        {
            // TC_Name sometimes holds raw dynamic text (command lines, quoted strings) and gets
            // concatenated straight into this name - colon, quote, backslash and slash characters
            // are illegal in a Windows filename and make TakeScreenshot throw when it saves the
            // image (seen on Jenkins). Strip them here so every caller is protected, not just the
            // ones that happen to pass a clean name.
            // Also drop everything except letters/digits/underscore/hyphen, cap the length, and add a
            // sequence number: long command-line names, trailing dots ("... successfully.") and
            // repeated names made TakeScreenshot fail or overwrite, so no screenshot was attached.
            string cleaned = new string(name.Select(c => char.IsLetterOrDigit(c) || c == '-' ? c : '_').ToArray());
            if (cleaned.Length > 60) cleaned = cleaned.Substring(0, 60);
            string safeName = $"{++screenshotCounter:00}_{cleaned}";

            try
            {
                Log($"Taking screenshot '{safeName}': {description}");
                TakeScreenshot(safeName, description);
            }
            catch (Exception ex)
            {
                Log($"TakeScreenshot {safeName} failed: {ex.Message}");
            }
        }

        // Returns path with every existing segment in its real on-disk casing. FindWindow /
        // FindControl wildcards are case-sensitive, so a configured path such as
        // "...\mozilla firefox\firefox.lnk" would otherwise never match Explorer's
        // "Mozilla Firefox" window title or its "Firefox" item.
        string ResolveRealCase(string path)
        {
            try
            {
                string parent = Path.GetDirectoryName(path);
                string leaf = Path.GetFileName(path);
                if (string.IsNullOrEmpty(parent) || string.IsNullOrEmpty(leaf))
                {
                    return path;
                }

                string realParent = ResolveRealCase(parent);
                string match = Directory.Exists(realParent)
                    ? Directory.EnumerateFileSystemEntries(realParent, leaf).FirstOrDefault()
                    : null;
                return match ?? Path.Combine(realParent, leaf);
            }
            catch
            {
                return path;
            }
        }

        // Starts explorer.exe with a quoted path via Process.Start, not ShellExecute: the engine's
        // ShellExecute waits on the explorer.exe process it started, but that process hands off to
        // the already-running Explorer and exits at once - which intermittently crashed the run with
        // "Process has exited, so the requested information is not available".
        void StartExplorer(string path)
        {
            try
            {
                using (Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = false })) { }
            }
            catch (Exception ex)
            {
                Log($"Failed to start explorer.exe for '{path}': {ex.Message}");
            }
        }

        // Closes the launched application once its screenshot has been captured: every process named
        // processName, plus every process started after the launch that has a window - an app's
        // visible window can belong to a process with another name (e.g. LogMeIn Rescue's window
        // stayed open over the next scripts' screenshots because only "CallingCard" was closed).
        // Processes that were already running before the launch (the engine, Explorer, other
        // apps) are never touched. Each window is asked to close first, then force-killed.
        void CloseLaunchedApplication()
        {
            var shellProcesses = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            {
                "explorer", "SearchHost", "SearchApp", "StartMenuExperienceHost", "ShellExperienceHost",
                "TextInputHost", "ApplicationFrameHost", "RuntimeBroker", "dllhost", "conhost", "ctfmon", "sihost"
            };
            int selfId = Process.GetCurrentProcess().Id;

            foreach (var p in Process.GetProcesses())
            {
                try
                {
                    bool isApp = p.ProcessName.Equals(processName, StringComparison.OrdinalIgnoreCase);
                    bool startedByLaunch = preLaunchIds != null && !preLaunchIds.Contains(p.Id) &&
                                           p.Id != selfId && !shellProcesses.Contains(p.ProcessName) &&
                                           p.MainWindowHandle != IntPtr.Zero;
                    if (!isApp && !startedByLaunch)
                    {
                        continue;
                    }

                    Log($"Closing {p.ProcessName} (PID {p.Id})...");
                    if (p.MainWindowHandle != IntPtr.Zero && p.CloseMainWindow() && p.WaitForExit(3000))
                    {
                        continue;
                    }

                    p.Kill();
                    p.WaitForExit(10000);
                }
                catch (Exception ex)
                {
                    // Already exited, or access denied - nothing more to do for this one.
                    Log($"Could not close process {p.Id}: {ex.Message}");
                }
            }

            Log($"{intuneAppName} closed.");
        }

        // Returns a still-running process named processName (one with a main window if
        // requireWindow), or null - never throws. A matched process can exit at any moment:
        // Firefox's launcher firefox.exe exits as soon as it has started the real browser, and other
        // applications in the same run come and go. Reading MainWindowHandle of an exited process
        // throws "Process has exited, so the requested information is not available", so every
        // property read is guarded and the process list is re-queried instead of reusing one object.
        Process FindLiveProcess(bool requireWindow)
        {
            foreach (var p in Process.GetProcessesByName(processName))
            {
                try
                {
                    p.Refresh();
                    if (!p.HasExited && (!requireWindow || p.MainWindowHandle != IntPtr.Zero))
                    {
                        return p;
                    }
                }
                catch
                {
                    // Exited between the list and the check, or access denied - try the next one.
                }
            }

            return null;
        }

        // Opens File Explorer on folderPath and returns its window only once it is really showing
        // that folder (Explorer titles it "<folder name> - File Explorer"). Uses plain
        // "explorer.exe <path>" - "cmd /c ..." and "/select,<path>" got mangled by ShellExecute,
        // so Explorer opened on its default location (Documents) and the evidence screenshot
        // showed the wrong folder. If that still doesn't land on the folder, falls back to the
        // Run dialog (Win+R), which takes the path as typed text with no quoting involved.
        IWindow OpenExplorerAt(string folderPath)
        {
            if (!Directory.Exists(folderPath))
            {
                Log($"Folder does not exist, cannot open it in File Explorer: {folderPath}");
                return null;
            }

            string folderTitle = Path.GetFileName(folderPath.TrimEnd('\\'));
            string titlePattern = $"{folderTitle} - *";
            const string explorerClass = "Win32 Window:CabinetWClass";

            // FindWindow returns null when more than one window matches, so close any Explorer
            // window left open on this folder (e.g. by a previous run) first.
            try
            {
                foreach (var old in FindWindows(title: titlePattern, className: explorerClass, processName: "explorer", timeout: 1) ?? new IWindow[0])
                {
                    try { old.Close(); } catch { }
                }
            }
            catch { }

            Log($"Opening File Explorer at: {folderPath}");
            StartExplorer(folderPath);
            var window = FindWindow(title: titlePattern, className: explorerClass, processName: "explorer", continueOnError: true, timeout: 15);

            if (window == null)
            {
                Log($"File Explorer did not open on '{folderTitle}' - retrying through the Run dialog.");
                KeyDown(KeyCode.LWIN);
                Type("r");
                KeyUp(KeyCode.LWIN);
                Thread.Sleep(2000);
                Type(folderPath);
                Type("{ENTER}");
                window = FindWindow(title: titlePattern, className: explorerClass, processName: "explorer", continueOnError: true, timeout: 15);
            }

            if (window == null)
            {
                Log($"No File Explorer window titled '{titlePattern}' appeared.");
                return null;
            }

            window.Focus();
            window.Maximize();
            Thread.Sleep(2000);
            return window;
        }

        // Selects the shortcut inside the open Explorer window so it is highlighted in the
        // screenshot. Explorer always hides the .lnk extension, so the item title is the bare
        // name. Returns the item (null if UIA couldn't find it - it is then selected by
        // Explorer's type-ahead instead, and the caller opens it with Enter).
        IWindow SelectShortcutItem(IWindow explorerWindow, string shortcutName)
        {
            var item = explorerWindow.FindControl(className: "ListItem:UIItem", title: shortcutName, timeout: 5, continueOnError: true);
            if (item != null)
            {
                item.Click(continueOnError: true);
            }
            else
            {
                Log($"Shortcut item '{shortcutName}' not found in the Explorer view - selecting it by typing its name.");
                explorerWindow.Focus();
                Type(shortcutName);
            }

            Thread.Sleep(1000);
            return item;
        }

        // Opens Explorer at folderPath, screenshots it, then closes the window - the evidence
        // for the without-shortcut checks below. The description notes when Explorer could not
        // be opened on the folder, so the screenshot is never mistaken for that folder's view.
        void OpenExplorerAndScreenshot(string folderPath, string screenshotName, string description)
        {
            var window = OpenExplorerAt(ResolveRealCase(folderPath));
            if (window == null)
            {
                description += " (File Explorer could not be opened on this folder)";
            }

            SafeScreenshot(screenshotName, description);

            try { window?.Close(); } catch { }
        }

        try
        {
            // Kill any existing process
            var existing = Process.GetProcessesByName(processName);

            foreach (var proc in existing)
            {
                try
                {
                    Log($"Terminating existing {processName} process...");
                    proc.Kill();
                    proc.WaitForExit(10000);
                }
                catch (Exception ex)
                {
                    Log($"Unable to terminate process {proc.Id}: {ex.Message}");
                }
            }

            isPassed = checkPackageWithPackageName(intunePackageName);

            if (!isPassed)
            {
                Log("Installation check failed. Aborting script execution.");
                // Capture what's on screen even on this early exit - previously this path
                // returned with no visual evidence at all.
                TC_Name = "Installation_Check_Failed";
                SafeScreenshot("Failed_Testcase_" + TC_Name, $"Failed: {intuneAppName} installation check failed");
                Thread.Sleep(10000);
                return;
            }

            if (applicationPath == "No_shortcut_Available")
            {
                // Without shortcut (the only screenshot): the package has no shortcut, so open the
                // all-users Start Menu Programs folder in File Explorer as the evidence and stop -
                // the installation check above already passed, and there is nothing to launch.
                Log("No shortcut for this package - showing the Start Menu Programs folder.");
                TC_Name = "Shortcut_Not_Available";

                // C:\ProgramData\Microsoft\Windows\Start Menu\Programs - opened without the trailing
                // backslash (a trailing \ before the closing quote escapes it on the command line).
                string programsFolder = Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms).TrimEnd('\\');
                OpenExplorerAndScreenshot(
                    programsFolder,
                    "Passed_Testcase_" + TC_Name,
                    $"Passed: {intuneAppName} - No shortcut is present on {programsFolder}\\ path");

                Thread.Sleep(10000);
                return;
            }

            // With shortcut - Step 1 (screenshot 1 of 2): open the shortcut's own folder in File
            // Explorer and highlight the shortcut. Works for any applicationPath: quotes and
            // %VARIABLES% are handled, doubled backslashes (as written above) are collapsed, and
            // the casing is matched to disk. Pass = the .lnk exists AND Explorer is showing its folder.
            TC_Name = "Shortcut_Verification";
            string shortcutPath = ResolveRealCase(
                Environment.ExpandEnvironmentVariables(applicationPath.Trim().Trim('"')).Replace(@"\\", @"\"));
            string shortcutFolder = Path.GetDirectoryName(shortcutPath);
            string shortcutName = Path.GetFileNameWithoutExtension(shortcutPath);
            bool shortcutExists = File.Exists(shortcutPath);
            Log($"Shortcut '{shortcutPath}' exists: {shortcutExists}");

            var explorerWindow = OpenExplorerAt(shortcutFolder);
            IWindow shortcutItem = null;
            if (explorerWindow != null && shortcutExists)
            {
                shortcutItem = SelectShortcutItem(explorerWindow, shortcutName);
            }

            if (!shortcutExists)
            {
                SafeScreenshot("Failed_Testcase_" + TC_Name, $"Failed: {intuneAppName} shortcut '{shortcutName}' not found in the shortcut path: {shortcutFolder}");
                try { explorerWindow?.Close(); } catch { }
                Thread.Sleep(10000);
                return;
            }

            if (explorerWindow != null)
            {
                SafeScreenshot("Passed_Testcase_" + TC_Name, $"Passed: {intuneAppName} shortcut '{shortcutName}' is present in File Explorer. Shortcut path: {shortcutFolder}");
            }
            else
            {
                SafeScreenshot("Failed_Testcase_" + TC_Name, $"Failed: {intuneAppName} shortcut exists at {shortcutPath} but File Explorer could not be opened on the shortcut path: {shortcutFolder}");
            }

            Thread.Sleep(2000);

            // With shortcut - Step 2 (screenshot 2 of 2): open the shortcut from Explorer the way a
            // user does - double-click the item, or Enter on the type-ahead selection. Only if
            // Explorer never opened is the .lnk started directly, so step 2 still gets evidence.
            preLaunchIds = new HashSet<int>(Process.GetProcesses().Select(p => p.Id));
            StartTimer("Application_Launch_Timer");

            if (shortcutItem != null)
            {
                shortcutItem.DoubleClick(continueOnError: true);
            }
            else if (explorerWindow != null)
            {
                explorerWindow.Focus();
                Thread.Sleep(500);
                Type("{ENTER}");
            }
            else
            {
                Log("Explorer window not available - launching the shortcut directly.");
                StartExplorer(shortcutPath);
            }

            // Initial launch wait
            Thread.Sleep(2000);

            int elapsedTime = 0;
            int iterationCount = 0;
            int maxWaitTimeInSeconds = 15;
            int checkIntervalInMilliseconds = 100;
            int maxIterations =
                (maxWaitTimeInSeconds * 1000) /
                checkIntervalInMilliseconds;

            Process process = null;

            while (elapsedTime < maxWaitTimeInSeconds * 1000 &&
                   iterationCount < maxIterations)
            {
                process = FindLiveProcess(requireWindow: false);

                if (process != null)
                {
                    break;
                }

                Thread.Sleep(checkIntervalInMilliseconds);
                elapsedTime += checkIntervalInMilliseconds;
                iterationCount++;
            }

            // The launch has been dispatched - close Explorer so it doesn't sit over the app.
            try { explorerWindow?.Close(); } catch { }

            if (process != null)
            {
                string commandLine = GetCommandLine(process.Id);
                if (!string.IsNullOrEmpty(commandLine))
                {
                    Log($"Process launched with command line: '{commandLine.Trim()}'");
                }

                // Wait for UI window. Re-query by name each time: the process found above may be
                // a launcher that exits, while the window belongs to another process of that name.
                int windowWaitTime = 0;
                Process windowProcess = FindLiveProcess(requireWindow: true);

                while (windowProcess == null &&
                       windowWaitTime < 15000)
                {
                    Thread.Sleep(500);
                    windowWaitTime += 500;
                    windowProcess = FindLiveProcess(requireWindow: true);
                }

                StopTimer("Application_Launch_Timer");

                TC_Name = "Application_Launch";

                // Bring the launched window to the foreground and give it a moment to actually
                // paint before capturing - MainWindowHandle can go non-zero before the window
                // has rendered any real content, so screenshotting immediately can catch a
                // blank/white frame.
                IWindow appWindow = null;
                try
                {
                    appWindow = FindWindow(processName: processName, continueOnError: true, timeout: 5);
                }
                catch (Exception ex)
                {
                    Log($"FindWindow for '{processName}' failed: {ex.Message}");
                }

                if (appWindow != null)
                {
                    appWindow.Focus();
                    appWindow.Maximize();

                    appWindow.Focus();

                    TC_Name = $"{processName} launched successfully.";
                    Thread.Sleep(2000);
                }
                else
                {
                    Log($"Could not find an IWindow for process '{processName}' to focus before the screenshot.");
                    Thread.Sleep(2000);
                }

                // Single final evidence screenshot, always taken: Passed if the window appeared,
                // Failed if the process ran but never showed a window.
                if (appWindow != null || windowProcess != null)
                {
                    // The description carries the version pushed from Intune (intuneAppVersion).
                    SafeScreenshot(
                        "Passed_Testcase_Application_Launch",
                        $"Passed: {intuneAppName} launched from the shortcut. Intune app version: {intuneAppVersion}");
                }
                else
                {
                    TC_Name = "Application_Window_Not_Found";
                    SafeScreenshot("Failed_Testcase_" + TC_Name, $"Failed: {intuneAppName} process started but no window appeared");
                }

                Log($"{processName} launched successfully.");

                // Delay so TakeScreenshot's asynchronous upload has time to complete before
                // the script proceeds to close the application.
                Log("Waiting for screenshot capture...");
                Thread.Sleep(10000);
                Log("Screenshot capture delay completed.");

                Log($"Closing {processName}...");

                CloseLaunchedApplication();
            }
            else
            {
                StopTimer("Application_Launch_Timer");
                Log($"Failed to find {processName} process after launch.");

                // Capture the screen even on failure - shows whatever actually happened
                // (an error dialog, a UAC prompt, a blank desktop) instead of leaving the
                // run with no visual evidence at all.
                TC_Name = "Application_Launch_Failed";
                SafeScreenshot("Failed_Testcase_" + TC_Name, $"Failed: {intuneAppName} failed to launch");
                Thread.Sleep(10000);

                // The app may still have opened under a different process name - close whatever
                // the launch started so it doesn't cover the next scripts' screenshots.
                CloseLaunchedApplication();
            }
        }
        catch (Exception ex)
        {
            Log($"An error occurred: {ex.Message}");
            TC_Name = "Unhandled_Exception";
            SafeScreenshot("Failed_Testcase_" + TC_Name, $"Failed: {intuneAppName} - unhandled exception occurred");
            Thread.Sleep(10000);

            if (preLaunchIds != null)
            {
                try { CloseLaunchedApplication(); } catch { }
            }

            throw;
        }
    }

    private string GetCommandLine(int pid)
    {
        try
        {
            string psCommand =
                $"(Get-CimInstance Win32_Process -Filter \\\"ProcessId={pid}\\\").CommandLine";

            Log($"Executing PowerShell: {psCommand}");

            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-noprofile -command \"{psCommand}\"",
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };

            using (var proc = Process.Start(psi))
            {
                string result = proc.StandardOutput.ReadToEnd();
                proc.WaitForExit();
                return result.Trim();
            }
        }
        catch (Exception ex)
        {
            Log($"Failed to get command line via PowerShell: {ex.Message}");
            return null;
        }
    }

    // ABORT ends the run immediately, so capture the failure evidence before calling it.
    void FailShot(string label, string reason)
    {
        try
        {
            TakeScreenshot($"Failed_Testcase_{label}", $"Failed: {intuneAppName} - {reason}");
            Thread.Sleep(10000);
        }
        catch (Exception ex)
        {
            Log($"TakeScreenshot Failed_Testcase_{label} failed: {ex.Message}");
        }
    }

    bool checkPackageWithPackageName(string packageName)
    {
        bool isVersionMatched = false;
        bool isInstalled = false;

        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments =
                $"-NoProfile -ExecutionPolicy Bypass -Command \"& {{ " +
                $"$path = 'HKLM:\\SOFTWARE\\AllianzPackages\\{packageName}'; " +
                "$props = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue; " +
                "if ($props -ne $null) { " +
                "  $output = [PSCustomObject]@{ " +
                $"    PackageName = '{packageName}'; " +
                "    Installed = $props.Installed; " +
                "    PackageMode = $props.PackageMode; " +
                "    InstallDate = $props.InstallDate; " +
                "    Revision = $props.PackageRevision; " +
                "    Platform = $props.Platform; " +
                "    Version = $props.Version; " +
                "    PSADTVersion = $props.'PSADT Version' " +
                "  }; " +
                "  $output | ConvertTo-Json -Compress " +
                "} else { Write-Output '{\\\"Error\\\":\\\"Package not found\\\"}' } }\"",
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true
        };

        try
        {
            using (var process = Process.Start(psi))
            {
                if (process == null)
                {
                    Log("Failed to start PowerShell process.");
                    FailShot("PowerShell_Start_Failed", "could not start PowerShell for package check");
                    return false;
                }

                string output = process.StandardOutput.ReadToEnd();
                string error = process.StandardError.ReadToEnd();

                process.WaitForExit();

                Log(output);

                Dictionary<string, string> properties =
                    GetPackageProperties(output);

                if (properties.ContainsKey("Error"))
                {
                    Log(properties["Error"]);

                    CreateEvent(
                        title: $"Package Not Found for {intuneAppName}",
                        description: intunePackageName);

                    return false;
                }

                foreach (var kvp in properties)
                {
                    Log($"{kvp.Key}, {kvp.Value}");
                }

                properties.TryGetValue("PackageMode", out var PackageMode);
                properties.TryGetValue("Installed", out var Installed);
                properties.TryGetValue("Version", out var Version);

                if (PackageMode == "IAF" && Installed == "Yes")
                {
                    isInstalled = true;

                    Log("Application is installed. Installation check passed.");

                    if (!string.IsNullOrWhiteSpace(Version) &&
                        Version.Trim().Equals(
                            intuneAppVersion.Trim(),
                            StringComparison.OrdinalIgnoreCase))
                    {
                        isVersionMatched = true;
                        Log("Version check passed.");
                    }
                    else
                    {
                        Log("Version check failed.");
                    }
                }

                CreateEvent(
                    title: $"Current Version for {intuneAppName}",
                    description: Version);

                CreateEvent(
                    title: $"IAF Version Pushed from {intuneAppName}",
                    description: intuneAppVersion);

                if (!string.IsNullOrWhiteSpace(error))
                {
                    FailShot("PowerShell_Error", "PowerShell error during package check");
                    ABORT("PowerShell error: " + error);
                }

                if (string.IsNullOrWhiteSpace(output))
                {
                    FailShot("No_PowerShell_Output", "no output from package check");
                    ABORT("No output received from PowerShell.");
                }
            }

            return isInstalled && isVersionMatched;
        }
        catch (Exception ex)
        {
            FailShot("Package_Check_Exception", "exception during package check");
            ABORT("Exception occurred: " + ex.Message);
            return false;
        }
    }

    Dictionary<string, string> GetPackageProperties(string output)
    {
        Dictionary<string, string> properties =
            new Dictionary<string, string>();

        try
        {
            string jsonString = output.Trim().Trim('{', '}');
            string[] keyValuePairs = jsonString.Split(',');

            foreach (string pair in keyValuePairs)
            {
                string[] keyValue = pair.Split(':');

                if (keyValue.Length < 2)
                {
                    continue;
                }

                string key = keyValue[0].Trim().Trim('"');
                string value =
                    string.Join(":", keyValue.Skip(1))
                          .Trim()
                          .Trim('"');

                properties[key] = value;
            }
        }
        catch (Exception ex)
        {
            Log($"Error parsing package properties: {ex.Message}");
        }

        return properties;
    }
}