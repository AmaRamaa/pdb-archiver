// Launcher for the PDB Archiver live state console.
// Runs Archiver-Live.ps1 (next to this program) in this console window with the Windows PowerShell that is part of Windows,
// and keeps the window open with a readable message if something goes wrong. Source for PdbArchiver-Live.exe.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;

[assembly: AssemblyTitle("PDB Archiver - live console launcher")]
[assembly: AssemblyDescription("Runs Archiver-Live.ps1 from the same folder with Windows PowerShell")]
[assembly: AssemblyProduct("PDB Archiver")]
[assembly: AssemblyVersion("1.0.0.0")]

static class LiveLauncher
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
        try { Console.Title = "PDB Archiver - live state"; } catch { }
        try { Console.SetBufferSize(120, 300); Console.SetWindowSize(120, 42); } catch { }
        // Ctrl+C is meant for the live console; this launcher just waits for it to finish.
        Console.CancelKeyPress += delegate(object sender, ConsoleCancelEventArgs e) { e.Cancel = true; };

        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(dir, "Archiver-Live.ps1");
        if (!File.Exists(script))
        {
            Console.WriteLine("Archiver-Live.ps1 was not found next to this program:");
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
                int code = p.ExitCode;
                if (code != 0 && code != -1073741510)   // -1073741510 = the window was closed with Ctrl+C
                {
                    Console.WriteLine();
                    Console.WriteLine("The live console stopped with an error (code " + code + "). The messages above say why.");
                    return Pause(code);
                }
                return 0;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine("Could not start Windows PowerShell: " + ex.Message);
            return Pause(1);
        }
    }
}
