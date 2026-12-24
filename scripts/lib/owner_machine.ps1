#Requires -Version 7.6
# owner_machine.ps1 -- erkennt die Owner-Maschine: private Denylist oder echte Chat-ID in der .env des Haupt-Checkouts.
# Sperren, die nur dort gelten (Pruefstempel scripts/privacy_outgoing.ps1 -Check, Release-Pin scripts/release_pin_guard.ps1,
# main-Push-Sperre scripts/main_push_guard.ps1),
# fragen hier: Beitraege von aussen und die CI haben beides nicht und werden nie blockiert.
# Dazu der Testbetrieb von Skripten mit Test-Schaltern:
#   Get-TestOnlySwitchReason -Switch <name> -MainRoot <ziel-ordner> (-ScriptRoot <ordner des Skripts> | -OwnRepo) -Instead <text>
#     -> $null im Testbetrieb, sonst die Meldung; der Aufrufer gibt sie aus und endet mit Exit 2.
# Und die privaten Listen der Sperren unter .local/ (proxmox_hosts.txt, protected-branches.txt) samt Urteil "gehoert dieser Stand zu einem
# geschuetzten Zweig", gemeinsam fuer scripts/lib/rule_guards.ps1 und scripts/dev/push_branch.ps1.

# Je Zeile "<name> | <grund>" (Grund optional), Zeilen mit # sind Kommentar. -> Names, oder $null, wenn die Liste fehlt, nicht lesbar ist,
# keinen Namen nennt oder eine Zeile ohne Namen hat: Aufrufer sperren dann auf der Owner-Maschine. Bewusst leer (Names ohne Eintrag)
# ist nur eine Liste mit der Zeile "# keine"; eine uebrig gebliebene Kopfzeile zaehlt nicht. Ein Objekt, weil eine leere Liste sonst als
# $null ankaeme.
function Read-GuardList([string]$File) {
    try { $text = [System.IO.File]::ReadAllText($File) } catch { return $null }
    $lines = @($text -split "\r?\n" | ForEach-Object { $_.Trim([char]0xFEFF).Trim() } | Where-Object { $_ })
    $names = @(); $none = $false
    foreach ($l in $lines) {
        if ($l.StartsWith('#')) { if ($l -match '^#\s*keine$') { $none = $true }; continue }
        $n = ($l -split '\|', 2)[0].Trim()
        if (-not $n) { return $null }
        $names += $n
    }
    if (-not $names.Count -and -not $none) { return $null }
    return [pscustomobject]@{ Names = $names }
}

# git vergleicht Zweignamen unter Windows ohne Gross/Klein (Datei-Refs), darum auch hier.
function Test-ProtectedName([string[]]$Names, [string]$Ref) {
    return @($Names) -contains ($Ref.TrimStart('+') -replace '^(refs/)?heads/', '')
}

# Hat $Commit Commits mit einem geschuetzten Zweig gemeinsam, die auf $Remote noch nicht stehen? Zweig gibt es in $Dir nicht: nein.
# origin/main zaehlt immer als veroeffentlicht, sonst waere jeder Push zu einem noch nie abgerufenen Remote gesperrt ([m]: ohne Platzhalter
# haengte git an das Muster /* an).
# Ein git-Fehler zaehlt als ja. Umgeschriebene Kopien (cherry-pick, rebase, squash) haben neue Hashes und fallen nicht auf.
function Test-UnpublishedShare([string]$Dir, [string]$Commit, [string[]]$Names, [string]$Remote = 'origin') {
    foreach ($n in $Names) {
        $tips = @(& git -C $Dir for-each-ref --ignore-case '--format=%(objectname)' "refs/heads/$n" 2>$null)
        if ($LASTEXITCODE -ne 0) { return $true }
        foreach ($tip in $tips) {
            $base = @(& git -C $Dir merge-base --all $Commit $tip 2>$null)
            if ($LASTEXITCODE -eq 1) { continue }
            if ($LASTEXITCODE -ne 0) { return $true }
            $new = @(& git -C $Dir rev-list --max-count=1 @base --not "--remotes=$Remote" '--remotes=origin/[m]ain' 2>$null)
            if ($LASTEXITCODE -ne 0 -or $new.Count) { return $true }
        }
    }
    return $false
}

# Meldungen der Zweig-Sperre; nie mit dem Namen, weil Ausgaben in Protokolle und Anfragen wandern koennen.
function Get-ProtectedBranchText([ValidateSet('upload', 'delete', 'share', 'unnamed', 'folder', 'variable', 'nolist')][string]$Kind) {
    $why = switch ($Kind) {
        'upload' { 'Dieser Zweig steht in .local/protected-branches.txt und wird nie hochgeladen (Owner-Wort). Nicht umgehen, den Owner fragen.' }
        'delete' { 'Dieser Zweig steht in .local/protected-branches.txt und wird nie geloescht, umbenannt oder ueberschrieben (Owner-Wort). Nicht umgehen, den Owner fragen.' }
        'share' { 'Der Stand enthaelt unveroeffentlichte Commits eines geschuetzten Zweigs (.local/protected-branches.txt) und wird nicht hochgeladen. Den Owner fragen.' }
        'unnamed' { 'Der Befehl nennt den Zweig nicht ausgeschrieben. Zweige einzeln mit Namen loeschen.' }
        'folder' { 'Der Befehl nennt keinen Zweig, und der Ordner ist nicht erkennbar. Zum Hochladen den Zweig ausgeschrieben nennen.' }
        'variable' { 'Der Befehl nennt den Zweig nicht ausgeschrieben. Zum Hochladen den Zweig mit Namen nennen.' }
        'nolist' { '.local/protected-branches.txt fehlt oder ist leer; ohne sie wird kein Zweig hochgeladen oder geloescht. Den Owner fragen.' }
    }
    return "ZWEIG-SPERRE: $why"
}

function Test-OwnerMachine([string]$MainRoot) {
    if (Test-Path (Join-Path $MainRoot '.local\privacy_denylist.txt')) { return $true }
    $envPath = Join-Path $MainRoot '.env'
    if (-not (Test-Path $envPath)) { return $false }
    $u8 = New-Object System.Text.UTF8Encoding($false)
    return @([System.IO.File]::ReadAllLines($envPath, $u8) | Where-Object { $_ -match '^\s*[A-Z0-9_]*CHAT_ID\s*=\s*["'']?-?[0-9]{6,}["'']?\s*$' }).Count -gt 0
}

# Haupt-Checkout (nicht der Worktree): dort liegen .local/ und .env.
function Get-MainCheckoutRoot([string]$RepoRoot) {
    return Split-Path ([string](& git -C $RepoRoot rev-parse --path-format=absolute --git-common-dir)) -Parent
}

# Gemeinsame git-Verwaltung von $Dir oder $null; nur lesend, mit geleerten Umlenk-Variablen (unter einem Commit-Haken zeigte
# GIT_DIR sonst auf das Repo des Commits, nicht auf $Dir).
function Get-OwnGitCommonDir([string]$Dir) {
    $p = Get-OwnGitPaths $Dir
    if ($p) { return $p[0] } else { return $null }
}

# Gemeinsame git-Verwaltung und Haupt-Ordner von $Dir (@(common, toplevel)) oder $null, beide aus git: So vergleicht git-Pfad mit
# git-Pfad (ein Temp-Ordner in Kurzschreibweise wie RUNNER~1 waere gegen GetFullPath sonst verschieden).
function Get-OwnGitPaths([string]$Dir) {
    $redirect = 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE'
    $saved = @{}; foreach ($n in $redirect) { $saved[$n] = [Environment]::GetEnvironmentVariable($n); Set-Item "Env:$n" $null }
    try { $c = @(& git -C $Dir rev-parse --path-format=absolute --git-common-dir --show-toplevel 2>$null); $code = $LASTEXITCODE }
    catch { $code = 1 }
    finally { foreach ($n in $redirect) { Set-Item "Env:$n" $saved[$n] } }
    $c = @($c | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    if ($code -ne 0 -or $c.Count -ne 2) { return $null }
    return $c
}

# Testbetrieb: -MainRoot liegt im Temp-Ordner und, mit -ScriptRoot, weder im Haupt-Ordner des Skript-Repos noch in einem Repo mit
# dessen git-Verwaltung (auch kein Arbeitsordner davon). Ist das Skript-Repo nicht lesbar, gibt es keinen Testbetrieb.
# -OwnRepo statt -ScriptRoot: Das Skript liegt im geprueften Repo -MainRoot selbst (main_push_guard; der Test kopiert es in ein
# Wegwerf-Repo). Dann muss -MainRoot ein eigenstaendiges Repo sein (git-Verwaltung = <Haupt-Ordner>/.git): Ein per
# "git worktree add" unter Temp angelegter Arbeitsordner des echten Repos teilt dessen Haken und startet dort die Kopie im
# Temp-Ordner. Ein voller Klon mit von Hand eingerichteten Haken ist Absicht und endet am Tor bei GitHub.
# Die Meldung nennt bewusst nicht, was Testbetrieb ist: Eine abgelehnte Session soll daraus keinen Umweg lesen.
function Get-TestOnlySwitchReason([string]$Switch, [string]$MainRoot, [string]$ScriptRoot, [string]$Instead, [switch]$OwnRepo) {
    $msg = "-$Switch abgelehnt: $Instead Der Schalter gilt nur fuer Tests in einem Wegwerf-Repo."
    if (-not $MainRoot) { return $msg }
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $cmp = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    $norm = { param($p) [System.IO.Path]::GetFullPath($p).TrimEnd('\', '/') + $sep }
    $target = & $norm $MainRoot
    $temps = @(@([System.IO.Path]::GetTempPath(), $env:TEMP, $env:TMP) | Where-Object { $_ } | ForEach-Object { & $norm $_ })
    if (-not @($temps | Where-Object { $target.Length -gt $_.Length -and $target.StartsWith($_, $cmp) }).Count) { return $msg }
    if ($OwnRepo) {
        $p = Get-OwnGitPaths $MainRoot
        if (-not $p -or -not [string]::Equals((& $norm $p[0]), (& $norm (Join-Path $p[1] '.git')), $cmp)) { return $msg }
        return $null
    }
    if (-not $ScriptRoot) { return $msg }
    $own = Get-OwnGitCommonDir $ScriptRoot
    if (-not $own) { return $msg }
    if ($target.StartsWith((& $norm (Split-Path $own -Parent)), $cmp)) { return $msg }
    $t = Get-OwnGitCommonDir $MainRoot
    if ($t -and [string]::Equals((& $norm $t), (& $norm $own), $cmp)) { return $msg }
    return $null
}
