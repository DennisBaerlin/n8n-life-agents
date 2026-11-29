#Requires -Version 5.1
# ps51_env.ps1 -- per Dot-Sourcing als Erstes in jedes Skript, das ein Commit-Haken in Windows PowerShell 5.1 startet.
# Startet git aus pwsh (git push -> prek -> Haken), erbt 5.1 den PSModulePath von pwsh, findet dort zuerst dessen Module, kann sie
# nicht laden und meldet "Get-FileHash wurde nicht als Name eines Cmdlet erkannt". Die Modul-Ordner von pwsh fallen hier heraus;
# Kindprozesse erben den bereinigten Pfad. Unter pwsh geschieht nichts. Waechter: scripts/hook_path_lint.ps1, Regel (G).
# Test: scripts/dev/ps51_env_test.ps1
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $env:PSModulePath = @($env:PSModulePath -split ';' | Where-Object { $_ -and $_ -notmatch '\\PowerShell\\(7[^\\]*\\)?Modules' }) -join ';'
}
