#Requires -Version 7.6
# bounded_process.ps1 -- Kindprozess mit harter Frist auf eigener Uhr. Dot-sourcen. Nutzer: scripts/dev/watch_bounded.ps1 (Waechter-Starter),
# scripts/check_ci_status.ps1 (-Wait laeuft als beaufsichtigtes Kind). Die Frist steht nicht im Befehlstext, sondern hier: eine Stopwatch
# im Elternprozess; ist sie abgelaufen, endet das Kind samt ALLEN Nachkommen, auch wenn darin ein Aufruf haengt.
# Unter Windows haengt das Kind in einem Job-Objekt (Kill-on-close): Auch ein Nachkomme, der sich selbst neu startet oder abgekoppelt
# gestartet wird, endet mit dem Job; ein einmaliges Beenden des Prozessbaums liesse einen frisch gestarteten durchrutschen. Das Job-Objekt
# endet auch beim normalen Ende des Kindes (liegengebliebene Nachkommen, die eine Wache nie verlaengern duerfen). Scheitert das Job-Objekt
# (z. B. Linux, Sonderfall der Umgebung), bleibt Process.Kill($true) auf den Prozessbaum.
# Ausgabe: je Zeile der OnLine-Block (Standard Write-Host) im Elternprozess; stdout und stderr werden ohne Ereignis-Handler gelesen
# (ReadLineAsync im Abfrage-Takt, ein Delegat aus einem Skriptblock liefe auf einem Thread ohne Runspace).
# Rueckgabe: @{ TimedOut; ExitCode; Seconds; Last = letzte Zeilen; Job = $true wenn das Job-Objekt hielt }. Bei Ablauf ist ExitCode $null.
# Test: scripts/dev/watch_bounded_test.ps1.

if ($IsWindows -and -not ('BoundedProcessJob' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
public static class BoundedProcessJob {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr attrs, string name);
    [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint len);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] static extern bool TerminateJobObject(IntPtr job, uint exitCode);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [StructLayout(LayoutKind.Sequential)] struct BASIC { public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags; public UIntPtr MinWorkingSet; public UIntPtr MaxWorkingSet; public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass; }
    [StructLayout(LayoutKind.Sequential)] struct IOC { public ulong A, B, C, D, E, F; }
    [StructLayout(LayoutKind.Sequential)] struct EXTENDED { public BASIC Basic; public IOC Io; public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit; public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed; }
    // Job mit Kill-on-close; $null (IntPtr.Zero), wenn es nicht klappt.
    public static IntPtr Create() {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) return IntPtr.Zero;
        EXTENDED ext = new EXTENDED();
        ext.Basic.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int len = Marshal.SizeOf(typeof(EXTENDED));
        IntPtr p = Marshal.AllocHGlobal(len);
        try { Marshal.StructureToPtr(ext, p, false); if (!SetInformationJobObject(job, 9, p, (uint)len)) { CloseHandle(job); return IntPtr.Zero; } }
        finally { Marshal.FreeHGlobal(p); }
        return job;
    }
    public static bool Assign(IntPtr job, Process proc) { return job != IntPtr.Zero && AssignProcessToJobObject(job, proc.Handle); }
    public static void Terminate(IntPtr job) { if (job != IntPtr.Zero) TerminateJobObject(job, 1); }
    public static void Close(IntPtr job) { if (job != IntPtr.Zero) CloseHandle(job); }
}
'@
}

function Invoke-BoundedProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory)][double]$MaxSeconds,
        [scriptblock]$OnLine = { param($l) Write-Host $l },
        [int]$KeepLines = 15
    )
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $psi = New-Object System.Diagnostics.ProcessStartInfo($FilePath)
    foreach ($a in $ArgumentList) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8; $psi.StandardErrorEncoding = $utf8
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = [System.Diagnostics.Process]::Start($psi)
    $job = [IntPtr]::Zero; $inJob = $false
    if ($IsWindows) {
        try { $job = [BoundedProcessJob]::Create(); $inJob = [BoundedProcessJob]::Assign($job, $p) } catch { $inJob = $false }
    }
    $last = New-Object System.Collections.Generic.List[string]
    $tasks = @{ out = $p.StandardOutput.ReadLineAsync(); err = $p.StandardError.ReadLineAsync() }
    $readers = @{ out = $p.StandardOutput; err = $p.StandardError }
    $timedOut = $false; $exitSeen = $null
    function Pump {
        foreach ($k in @($tasks.Keys)) {
            $t = $tasks[$k]
            if ($null -eq $t -or -not $t.IsCompleted) { continue }
            $line = $t.Result
            if ($null -eq $line) { $tasks[$k] = $null; continue }
            $last.Add($line); if ($last.Count -gt $KeepLines) { $last.RemoveAt(0) }
            & $OnLine $line
            $tasks[$k] = $readers[$k].ReadLineAsync()
        }
    }
    try {
        while ($true) {
            Pump
            $eof = ($null -eq $tasks.out) -and ($null -eq $tasks.err)
            if ($p.HasExited) {
                # Ein Nachkomme kann die Rohre offen halten: nach dem Ende des Kindes nur noch kurz auf den Rest warten.
                if ($null -eq $exitSeen) { $exitSeen = $sw.Elapsed.TotalSeconds }
                if ($eof -or ($sw.Elapsed.TotalSeconds - $exitSeen) -ge 1.0) { break }
            } elseif ($sw.Elapsed.TotalSeconds -ge $MaxSeconds) {
                $timedOut = $true
                if ($inJob) { [BoundedProcessJob]::Terminate($job) }
                try { $p.Kill($true) } catch { }
                break
            }
            Start-Sleep -Milliseconds 100
        }
        if ($timedOut) { [void]$p.WaitForExit(5000); Start-Sleep -Milliseconds 200; Pump }
        else { Pump }
    } finally {
        if (-not $p.HasExited) { try { $p.Kill($true) } catch { } }
        # Kill-on-close: was das Kind noch gestartet und liegengelassen hat, endet jetzt.
        if ($IsWindows -and $job -ne [IntPtr]::Zero) { try { [BoundedProcessJob]::Close($job) } catch { } }
    }
    $code = if ($timedOut) { $null } else { $p.ExitCode }
    return [pscustomobject]@{ TimedOut = $timedOut; ExitCode = $code; Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1); Last = @($last); Job = $inJob }
}
