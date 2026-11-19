// Launcher for the PDB Archiver settings window.
// Starts Archiver-Setup.ps1 (next to this program) with the Windows PowerShell that is part of Windows, without a
// console window, and shows a message box if it cannot start or stops with an error. Source for PdbArchiver-Setup.exe.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("PDB Archiver - settings window launcher")]
[assembly: AssemblyDescription("Starts Archiver-Setup.ps1 from the same folder with Windows PowerShell")]
[assembly: AssemblyProduct("PDB Archiver")]
[assembly: AssemblyVersion("1.0.0.0")]

static class SetupLauncher
{
    static void Fail(string text)
    {
        // PDB_LAUNCHER_TEST=1 is used by the automated tests: print instead of showing a message box.
        if (Environment.GetEnvironmentVariable("PDB_LAUNCHER_TEST") == "1") { Console.Error.WriteLine(text); return; }
        MessageBox.Show(text, "PDB Archiver", MessageBoxButtons.OK, MessageBoxIcon.Warning);
    }

    [STAThread]
    static int Main()
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "Archiver-Setup.ps1");
        if (!File.Exists(script))
        {
            Fail("Archiver-Setup.ps1 was not found next to this program:\r\n" + dir +
                 "\r\n\r\nExtract the WHOLE zip file into a folder first (right-click the zip, Extract All), then start this program " +
                 "from that folder. Do not start it from inside the zip.");
            return 1;
        }

        string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"System32\WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(ps)) { Fail("Windows PowerShell was not found at:\r\n" + ps); return 1; }

        ProcessStartInfo psi = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -STA -File \"" + script + "\"");
        psi.WorkingDirectory = dir;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        // A program without a console has no valid standard streams to hand on, so give PowerShell all three explicitly.
        psi.RedirectStandardInput = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        DateTime started = DateTime.Now;
        try
        {
            using (Process p = Process.Start(psi))
            {
                p.StandardInput.Close();
                p.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e) { };   // drained so PowerShell never blocks on it
                p.BeginOutputReadLine();
                string err = p.StandardError.ReadToEnd();   // returns when the window has been closed
                p.WaitForExit();
                bool early = (DateTime.Now - started).TotalSeconds < 20;
                if (p.ExitCode != 0 || (early && err.Trim().Length > 0))
                {
                    string shown = err.Trim();
                    if (shown.Length > 1500) shown = shown.Substring(0, 1500) + "...";
                    Fail("The settings window stopped with an error (code " + p.ExitCode + ").\r\n\r\n" +
                         (shown.Length > 0 ? shown : "(no details)") + "\r\n\r\nFolder: " + dir);
                    return p.ExitCode == 0 ? 1 : p.ExitCode;
                }
                return 0;
            }
        }
        catch (Exception ex)
        {
            Fail("Could not start Windows PowerShell:\r\n" + ex.Message);
            return 1;
        }
    }
}
