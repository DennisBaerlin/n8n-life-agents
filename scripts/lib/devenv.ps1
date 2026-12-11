#Requires -Version 7.6
# Geteilte Helfer der Dev-Umgebungs-Einrichtung (dot-source-only, keine Seiteneffekte beim Laden).
#
# Inhalt: gepinnte Toolchain-Versionen ($DevEnvPins; doc_lint Check 11 liest sie textuell), Aufloesung von prek (Resolve-Prek),
# Hinweis auf die Windows-Skriptsperre (Get-ExecutionPolicyHint) und Fingerprint der Anforderungs-Liste fuer den
# Frisch-System-Marker (Get-DevEnvRequirementHash). Nutzer: per Grep nach devenv.ps1 (Skripte und .claude/hooks).
#
# Die gepinnten Binary-Versionen sind hier die Source of Truth; doc_lint Check 11 haelt sie
# driftfrei gegen die externen Zweitquellen (ci.yml fuer gitleaks/squawk, build_site.ps1 fuer Hugo).

# Gepinnte Toolchain-Versionen (Drift-gegatet via doc_lint Check 11).
$script:DevEnvPins = [ordered]@{
    gitleaks      = '8.30.1'   # == .github/workflows/ci.yml (gitleaks-Job)
    squawk        = '2.70.0'   # == .github/workflows/ci.yml (squawk-Install)
    dotenv_linter = '4.0.0'    # local-only (CI: SKIP=dotenv-linter) -> keine externe Zweitquelle
    hugo          = '0.168.0'  # == scripts/build_site.ps1 $PinnedHugoVersion (nur -Site)
    pwsh_min      = '7.6.0'    # PowerShell 7 LTS: aeltere gelten als fehlend
    pwsh_install  = '7.6.10'   # installierte Version (== setup.cmd); ab 7.7 liefert winget kein MSI mehr, nur MSIX
}

# 3-stufige prek-Aufloesung: PATH -> winget-Links-Shim
# -> Packages-Scan. Gibt den Pfad oder $null zurueck; der Aufrufer entscheidet ueber throw/Install
# (install_git_hooks wirft, setup_dev_env installiert erst via winget und ruft dann erneut).
function Resolve-Prek {
    $p = (Get-Command prek -ErrorAction SilentlyContinue).Source
    if ($p) { return $p }
    $cand = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\prek.exe'
    if (Test-Path $cand) { return $cand }
    $pkg = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages') -Recurse -Filter prek.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pkg) { return $pkg.FullName }
    return $null
}

# Windows sperrt PowerShell-Skripte im Terminal des Owners, solange keine passende Richtlinie gesetzt ist (Symptom:
# Abbruch beim Signieren). Die Prozess-Ebene zaehlt nicht: Hooks und Tools laufen mit -ExecutionPolicy Bypass, das Terminal
# nicht. Gelesen wird die Richtlinie von pwsh: in pwsh laufen Aufrufer und das Terminal der Desktop-App. Gibt den Hinweis
# zurueck oder $null. Setzt nie etwas: die Sicherheitseinstellung bleibt beim Owner.
function Get-ExecutionPolicyHint {
    foreach ($scope in 'MachinePolicy', 'UserPolicy', 'CurrentUser', 'LocalMachine') {
        $policy = "$(Get-ExecutionPolicy -Scope $scope)"
        if ($policy -eq 'Undefined') { continue }
        if ($policy -in 'RemoteSigned', 'Unrestricted', 'Bypass') { return $null }
        break
    }
    return 'Windows sperrt hier PowerShell-Skripte im Terminal (z. B. grant_owner_window, new_release_key). Der Owner fuehrt selbst aus: Set-ExecutionPolicy -Scope CurrentUser RemoteSigned'
}

# $true, wenn die ;-getrennte Pfadliste den Ordner enthaelt (Gross-/Kleinschreibung und ein Backslash am Ende zaehlen nicht).
# setup_dev_env 5b: pwsh frisch von setup.cmd installiert = im gespeicherten PATH, im laufenden Prozess noch nicht. Test:
# scripts/dev/devenv_test.ps1.
function Test-PathListHasFolder([string]$PathList, [string]$Folder) {
    if (-not $Folder) { return $false }
    return [bool]@($PathList -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ieq $Folder.TrimEnd('\') }).Count
}

# Stabiler, sortierter Fingerprint der Anforderungs-Liste (Tool-Namen + Pins) -> deterministisch.
# setup_dev_env.ps1 schreibt MD5(davon) in .local/devenv_state.json; check_dev_env.ps1 vergleicht.
# Jeder Pin-Bump / jedes hinzugefuegte/entfernte Tool aendert den String -> Marker wird stale ->
# Reminder. Bewusst nur die Anforderungs-Liste, nicht der Ist-Zustand (kein TTL -- ein spaeter
# manuell deinstalliertes Tool wird nicht re-erkannt; diese Grenze steht in CONTRIBUTING.md *Setup*).
function Get-DevEnvRequirementFingerprint {
    $tokens = New-Object System.Collections.Generic.List[string]
    foreach ($k in $script:DevEnvPins.Keys) { $tokens.Add("pin:$k=$($script:DevEnvPins[$k])") }
    foreach ($t in @('winget', 'git-identity', 'developer-mode', 'junction-probe', 'docker',
                     'psql17', 'prek', 'pwsh', 'psscriptanalyzer', 'localbin-path', 'dotenv-file')) {
        $tokens.Add("tool:$t")
    }
    return (($tokens | Sort-Object) -join "`n")
}

function Get-DevEnvRequirementHash {
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $bytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes((Get-DevEnvRequirementFingerprint)))
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLower()
}
