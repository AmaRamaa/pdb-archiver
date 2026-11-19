// Launcher for the PDB Archiver updater.
// Runs Update-Archiver.ps1 (next to this program) in this console window with the Windows PowerShell that is part of Windows,
// and always keeps the window open at the end so the result can be read. Source for PdbArchiver-Update.exe.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;

[assembly: AssemblyTitle("PDB Archiver - update launcher")]
[assembly: AssemblyDescription("Runs Update-Archiver.ps1 from the same folder with Windows PowerShell")]
[assembly: AssemblyProduct("PDB Archiver")]
[assembly: AssemblyVersion("1.0.0.0")]

static class UpdateLauncher
{
    static int Pause(int code)
    {
        Console.WriteLine();
        Console.WriteLine("Press Enter to close this window.");
        try { Console.ReadLine(); } catch { }
        return code;
    }

    static string Quote(string a)
    {
        return a.IndexOf(' ') >= 0 ? "\"" + a + "\"" : a;
    }

    static int Main(string[] args)
    {
        try { Console.Title = "PDB Archiver - update"; } catch { }
        Console.CancelKeyPress += delegate(object sender, ConsoleCancelEventArgs e) { e.Cancel = true; };

        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "Update-Archiver.ps1");
        if (!File.Exists(script))
        {
            Console.WriteLine("Update-Archiver.ps1 was not found next to this program:");
            Console.WriteLine(dir);
            Console.WriteLine();
            Console.WriteLine("Extract the WHOLE zip file into a folder first (right-click the zip, Extract All),");
            Console.WriteLine("then start this program from that folder. Do not start it from inside the zip.");
            return Pause(1);
        }

        string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"System32\WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(ps)) { Console.WriteLine("Windows PowerShell was not found at: " + ps); return Pause(1); }

        string extra = "";
        foreach (string a in args) extra += " " + Quote(a);
        ProcessStartInfo psi = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"" + extra);
        psi.WorkingDirectory = dir;
        psi.UseShellExecute = false;      // the child shares this console window
        try
        {
            using (Process p = Process.Start(psi))
            {
                p.WaitForExit();
                return Pause(p.ExitCode);
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine("Could not start Windows PowerShell: " + ex.Message);
            return Pause(1);
        }
    }
}
