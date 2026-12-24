#Requires -Version 7.6
# push_branch.ps1 -- Push eines Arbeits-Branches (Skill /merge Abschnitt 2).
# Pusht nur aus <Haupt-Checkout>\.claude\worktrees\lead-push (legt den Ordner an, stellt ihn losgeloest auf den Branch-Kopf).
# Verweigert (Exit 2), wenn lead-push uncommittete Aenderungen hat, dort schon ein Push laeuft (Sperrdatei
# <git-dir>/push_branch.lock mit PID), die Push-Sperre liegt (.claude/no_push.txt in lead-push oder im Haupt-Checkout), der Stempel
# der Modell-Pruefung oder der Laien-Pruefstempel fuer Nutzer-Texte fehlt (scripts/privacy_outgoing.ps1 -Check) oder das Ziel main bzw. ein Tag ist. Ebenso
# einen Zweig aus .local/protected-branches.txt, einen Stand mit dessen unveroeffentlichten Commits und, auf der Owner-Maschine, jeden Zweig ohne lesbare Liste. Grund: Die Wachter in
# .claude/hooks/ sehen nur den Befehlstext `git push`; dieses Skript pusht selbst und muss deren Pruefungen fuer Branches selbst
# tragen. Nach main fuehrt nur eine Anfrage; Tags gehen nicht ueber dieses Skript (Skill /release).
# Setzt eigene DBTEST_*/N8NTEST_* fuer den Pre-Push-db_test (gesetzte Werte bleiben; DB-Port ueber die Reservierung),
# schreibt die Push-Ausgabe ungekuerzt in eine Log-Datei und startet die GitHub-Laeufe nur nach erfolgreichem Push.
# Hochladen und Laeufe starten nur ueber Claudes App-Kennung (scripts/lib/github_app.ps1): git bekommt das Installations-Token als
# Kopfzeile und einen leeren Credential-Helfer, gh das Token als GH_TOKEN. Fehlt der App-Schluessel, verweigert das Skript (Exit 2);
# einen Rueckfall auf den Owner-Zugang gibt es nicht. Ein GitHub-Remote per SSH wird verweigert (dort griffe der Schluessel des Owners).
# Das Token steht in keiner Ausgabe und keinem Log (Hide-GitHubAppToken); ein Remote ausserhalb von github.com braucht kein Token.
# Welche Laeufe: jeder Zweig nur ci; den grossen Lauf (free-gates, genericity) bringt seine Anfrage nach main. -All startet
# alle drei schon vor der Anfrage.
# Steht der Kopf schon auf GitHub, laedt git nichts hoch: `--porcelain` druckt dann keine Zeile <Kennung><Tab>... (sprachunabhaengig, anders
# als der Text "Everything up-to-date"). Das Skript startet dann keinen Lauf, auch nicht mit -All, und nennt den Handstart.
# Einen selbst angelegten DB-Test-Container baut es danach ab (scripts/bootstrap_test_db.ps1 -Down, gibt auch den Port frei):
# Der Pre-Push-db_test laesst ihn sonst stehen, und mehrere stehende Test-DBs fuellten den Speicher. -KeepDb behaelt ihn fuer
# mehrere Pushs hintereinander (Wiederverwendung nach Schema-Hash).
#
# Usage:  .\scripts\dev\push_branch.ps1 -Branch feat/thema [-Remote origin] [-NoRuns] [-KeepDb]
#         .\scripts\dev\push_branch.ps1 -Branch feat/thema -All
#         -RepoDir, -StampScript, -GhScript, -DbDownScript, -LogDir, -ReservationsFile, -InUsePorts, -AppDir, -TokenScript nur fuer den Test
#         (scripts/dev/push_branch_test.ps1; -TokenScript gibt statt der App ein erfundenes Token aus).
# Exit-Code 0 = gepusht (und Laeufe gestartet) oder nichts hochzuladen (kein Lauf), 1 = Push gescheitert (Log nennt den Grund), 2 = verweigert, 3 = Lauf-Start gescheitert.
param(
    [Parameter(Mandatory)][string]$Branch,
    [string]$Remote = 'origin',
    [switch]$All, [switch]$NoRuns, [switch]$KeepDb,
    [string]$RepoDir, [string]$StampScript, [string]$GhScript, [string]$DbDownScript, [string]$LogDir, [string]$ReservationsFile, [string]$InUsePorts,
    [string]$AppDir, [string]$TokenScript
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\substrate_reservations.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_app.ps1')
. (Join-Path $PSScriptRoot '..\lib\owner_machine.ps1')

# Haelt das Skript die Sperrdatei schon, gibt eine Verweigerung sie wieder frei.
$script:heldLock = $null
function Stop-Refused([string]$why) {
    if ($script:heldLock) { Remove-Item -LiteralPath $script:heldLock -Force -ErrorAction SilentlyContinue }
    Write-Output "VERWEIGERT: $why"; exit 2
}

# Native Aufrufe: git schreibt Fortschritt nach stderr; stdout und stderr kommen zusammen zurueck. $envs gilt nur fuer diesen Aufruf;
# ist ein App-Token geholt, wird es aus jeder Zeile geschwaerzt.
$script:appToken = $null
function Invoke-Native([string]$exe, [string[]]$argList, [System.Collections.IDictionary]$envs) {
    $saved = @{}
    if ($envs) { foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); Set-Item "Env:$k" $envs[$k] } }
    try { $o = @(& $exe @argList 2>&1 | ForEach-Object { Hide-GitHubAppToken "$_" $script:appToken }); $c = $LASTEXITCODE }
    finally { foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] } }
    @{ out = $o; code = $c }
}

if ($Branch -match '^(refs/heads/)?(main|master)$' -or $Branch -match '^(refs/tags/|v\d)') {
    Stop-Refused "Ziel '$Branch': nach main fuehrt nur eine Anfrage, Tags gehen nicht ueber dieses Skript (Skill /release)."
}
$Branch = $Branch -replace '^refs/heads/', ''
if (-not $RepoDir) { $RepoDir = $PSScriptRoot }
if (-not $StampScript) { $StampScript = Join-Path $PSScriptRoot '..\privacy_outgoing.ps1' }

# Ein Push-Weg, ein Ort: gepusht wird nur aus <Haupt-Checkout>\.claude\worktrees\lead-push, losgeloest auf dem Branch-Kopf; dort
# laufen die Pre-Push-Hooks. Aus dem Ordner einer Session wuerde der Pre-Push-Lauf deren ungestagte Arbeit beiseitelegen. Fehlt der Ordner, legt das Skript ihn an.
$gc = Invoke-Native 'git' @('-C', $RepoDir, 'rev-parse', '--path-format=absolute', '--git-common-dir')
if ($gc.code -ne 0 -or -not $gc.out) { Stop-Refused "$RepoDir ist kein git-Ordner." }
$main = Split-Path -Parent ([IO.Path]::GetFullPath("$($gc.out[0])".Trim()))
$guardList = Read-GuardList (Join-Path $main '.local\protected-branches.txt')
if (-not $guardList -and (Test-OwnerMachine $main)) { Stop-Refused (Get-ProtectedBranchText 'nolist') }
if ($guardList -and (Test-ProtectedName $guardList.Names $Branch)) { Stop-Refused (Get-ProtectedBranchText 'upload') }
$hv = Invoke-Native 'git' @('-C', $main, 'rev-parse', '--verify', '--quiet', "refs/heads/$Branch^{commit}")
if ($hv.code -ne 0 -or -not $hv.out) { Stop-Refused "Branch '$Branch' gibt es lokal nicht." }
$head = "$($hv.out[0])".Trim()
if ($guardList -and (Test-UnpublishedShare $main $head $guardList.Names $Remote)) { Stop-Refused (Get-ProtectedBranchText 'share') }
$wt = [IO.Path]::GetFullPath((Join-Path $main '.claude\worktrees\lead-push'))

# Push-Sperre: im Haupt-Checkout, in lead-push, im Ordner des Aufrufers und in jedem Ordner, der den Branch ausgecheckt hat.
$lockDirs = @($main, $wt, $RepoDir); $known = $false
$wl = Invoke-Native 'git' @('-C', $main, 'worktree', 'list', '--porcelain')
if ($wl.code -ne 0) { Stop-Refused "Worktree-Liste nicht lesbar: $($wl.out -join ' ')" }
$cur = $null
foreach ($l in $wl.out) {
    if ($l -match '^worktree (.+)$') { $cur = [IO.Path]::GetFullPath($Matches[1]); if ($cur -eq $wt) { $known = $true } }
    elseif ($l -eq "branch refs/heads/$Branch" -and $cur) { $lockDirs += $cur }
}
foreach ($d in $lockDirs) {
    if ($d -and (Test-Path -LiteralPath (Join-Path $d '.claude\no_push.txt'))) { Stop-Refused "Push-Sperre liegt ($d\.claude\no_push.txt); aufheben kann nur der Owner im Terminal." }
}

if ($known -and -not (Test-Path -LiteralPath $wt)) {
    # Eingetragen, aber der Ordner fehlt (von Hand geloescht): Eintrag aufraeumen und neu anlegen.
    [void](Invoke-Native 'git' @('-C', $main, 'worktree', 'prune'))
    $known = $false
}
if (-not $known) {
    if (Test-Path -LiteralPath $wt) { Stop-Refused "$wt ist kein git-Worktree; Ordner pruefen und entfernen, dann neu aufrufen." }
    $add = Invoke-Native 'git' @('-C', $main, 'worktree', 'add', '--detach', $wt, $head)
    if ($add.code -ne 0) { Stop-Refused "Push-Ordner lead-push nicht angelegt: $($add.out -join ' ')" }
}

$gd = Invoke-Native 'git' @('-C', $wt, 'rev-parse', '--absolute-git-dir')
if ($gd.code -ne 0 -or -not $gd.out) { Stop-Refused "lead-push nicht lesbar: $($gd.out -join ' ')" }
$lock = Join-Path "$($gd.out[0])".Trim() 'push_branch.lock'
# Sperre atomar vor jedem Schritt in lead-push: Ein zweiter Aufruf darf den Ordner nicht unter einem laufenden Push umstellen.
for ($try = 0; $try -lt 2 -and -not $script:heldLock; $try++) {
    try {
        $fs = [IO.File]::Open($lock, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
        try { $b = $Utf8.GetBytes("$PID"); $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() }
        $script:heldLock = $lock
    } catch [System.IO.IOException] {
        $old = 0; [void][int]::TryParse(([IO.File]::ReadAllText($lock, $Utf8)).Trim(), [ref]$old)
        if ($old -and (Get-Process -Id $old -ErrorAction SilentlyContinue)) { Stop-Refused "In lead-push laeuft schon ein Push (PID $old); erst dessen Ende abwarten." }
        Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
    }
}
if (-not $script:heldLock) { Stop-Refused 'Sperrdatei in lead-push nicht anlegbar.' }

$st = Invoke-Native 'git' @('-C', $wt, 'status', '--porcelain', '--untracked-files=no')
if ($st.code -ne 0) { Stop-Refused "lead-push nicht lesbar: $($st.out -join ' ')" }
$dirty = @($st.out | Where-Object { $_.Trim() })
if ($dirty.Count) { Stop-Refused "Push-Ordner lead-push hat $($dirty.Count) uncommittete Aenderung(en); dort wird nie gearbeitet: pruefen, dann git -C $wt checkout -- ." }
$co = Invoke-Native 'git' @('-C', $wt, 'checkout', '--detach', '--quiet', $head)
if ($co.code -ne 0) { Stop-Refused "lead-push nicht auf $Branch gestellt: $($co.out -join ' ')" }
Push-Location $wt
try { $stamp = Invoke-Native (Get-Process -Id $PID).Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $StampScript, '-Check', '-Ref', $Branch, '-Remote', $Remote, '-DestRef', $Branch) }
finally { Pop-Location }
if ($stamp.code -ne 0) { Stop-Refused "Pruefstempel fehlt oder ist nicht pruefbar (Exit $($stamp.code)): $($stamp.out -join ' ') Datenschutz: /merge; Nutzer-Texte: /check (Laien-Pruefstempel)." }

# Zugang ueber die App, vor dem Pre-Push-Lauf: fehlt er, soll niemand Minuten auf einen Push warten, der dann scheitert.
$ru = Invoke-Native 'git' @('-C', $main, 'remote', 'get-url', $Remote)
$remoteUrl = "$($ru.out | Select-Object -First 1)".Trim()
if ($ru.code -ne 0 -or -not $remoteUrl) { Stop-Refused "Remote '$Remote' nicht lesbar." }
# Hochgeladen wird an die Push-Adressen (pushurl, pushInsteadOf), nicht an die Abruf-Adresse: jede, die github.com nennt, muss https sein.
$pu = Invoke-Native 'git' @('-C', $main, 'remote', 'get-url', '--push', '--all', $Remote)
$pushUrls = @($pu.out | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
if ($pu.code -ne 0 -or -not $pushUrls.Count) { Stop-Refused "Push-Adresse von Remote '$Remote' nicht lesbar." }
$gitApp = @(); $gitEnv = $null; $ghEnv = $null
$ghUrls = @(@($pushUrls) + @($remoteUrl) | Where-Object { $_ -match 'github\.com' })
if ($ghUrls.Count) {
    $httpsRe = '^https://(?:[^@/]+@)?github\.com/([^/]+)/([^/]+?)(?:\.git)?/?$'
    foreach ($u in $ghUrls) { if ($u -notmatch $httpsRe) { Stop-Refused "Remote '$Remote' ($u): Hochladen nur per https ueber Claudes App-Kennung, nicht per SSH." } }
    $null = $ghUrls[0] -match $httpsRe
    $slug = "$($Matches[1])/$($Matches[2])"
    try {
        $script:appToken = if ($TokenScript) { "$(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $TokenScript)".Trim() }
                           elseif ($AppDir) { Get-GitHubAppToken -Slug $slug -Dir $AppDir } else { Get-GitHubAppToken -Slug $slug }
    } catch { Stop-Refused "Kein Zugang ueber Claudes App-Kennung: $($_.Exception.Message)" }
    if (-not $script:appToken) { Stop-Refused 'Kein Zugang ueber Claudes App-Kennung: leeres Token.' }
    $gitApp = @(Get-GitHubAppGitArgs); $gitEnv = Get-GitHubAppGitEnv $script:appToken
    $ghEnv = [ordered]@{ GH_TOKEN = $script:appToken; GH_PROMPT_DISABLED = '1' }
}

$slug = (($Branch.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'))
if ($slug.Length -gt 24) { $slug = $slug.Substring(0, 24).Trim('-') }
$inUse = if ($PSBoundParameters.ContainsKey('InUsePorts')) { @($InUsePorts -split ',' | Where-Object { $_.Trim() } | ForEach-Object { [int]$_ }) } else { @(Get-DockerHostPorts) }
if (-not $ReservationsFile) { $ReservationsFile = Get-SlotReservationFile }
$ownDb = -not $env:DBTEST_CONTAINER
if ($ownDb) {
    $env:DBTEST_CONTAINER = "push-$slug-dbtest"
    $p = Add-DbPortReservation -File $ReservationsFile -By $env:DBTEST_CONTAINER -InUse $inUse
    if (-not $p) { Stop-Refused 'Kein freier DB-Test-Port (55432..55471).' }
    $env:DBTEST_PG_PORT = "$p"
}
if (-not $env:N8NTEST_CONTAINER) {
    $env:N8NTEST_CONTAINER = "push-$slug-n8ntest"
    $env:N8NTEST_PORT = "$(@(5681..5720 | Where-Object { $inUse -notcontains $_ })[0])"
}
$envLine = "DBTEST_CONTAINER=$env:DBTEST_CONTAINER DBTEST_PG_PORT=$env:DBTEST_PG_PORT N8NTEST_CONTAINER=$env:N8NTEST_CONTAINER N8NTEST_PORT=$env:N8NTEST_PORT"

if (-not $LogDir) { $LogDir = Join-Path ([IO.Path]::GetTempPath()) 'push_branch' }
New-Item -ItemType Directory -Force $LogDir | Out-Null
$logFile = Join-Path $LogDir ('{0}-{1}.log' -f $slug, (Get-Date -Format 'yyyyMMdd-HHmmss'))

try {
    Write-Output "Push $Branch ($($head.Substring(0, 12))) aus $wt nach $Remote; $envLine"
    # Genau den geprueften Stand: Der Branch kann waehrend der minutenlangen Pre-Push-Laeufe weiterwachsen.
    $push = Invoke-Native 'git' (@('-C', $wt) + $gitApp + @('push', '--porcelain', $Remote, "${head}:refs/heads/$Branch")) $gitEnv
    [IO.File]::WriteAllLines($logFile, [string[]](@("# git push $Remote $Branch", "# $envLine", "# Exit $($push.code)") + $push.out), $Utf8)
} finally {
    Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue; $script:heldLock = $null
    if ($ownDb -and -not $KeepDb) {
        if (-not $DbDownScript) { $DbDownScript = Join-Path $PSScriptRoot '..\bootstrap_test_db.ps1' }
        $down = Invoke-Native (Get-Process -Id $PID).Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $DbDownScript, '-Down')
        if ($down.code -ne 0) { Write-Output "Test-DB $env:DBTEST_CONTAINER nicht abgebaut (Exit $($down.code)); von Hand: .\scripts\bootstrap_test_db.ps1 -Down" }
        # -Down gibt den Port nur frei, wenn ein Container lief; ohne db_test-Lauf (Doku-Push, frueherer Hook rot) bliebe er reserviert.
        [void](Remove-SlotReservation -File $ReservationsFile -Container (Get-DbPortEntryName ([int]$env:DBTEST_PG_PORT)))
    }
}

$key = @($push.out | Where-Object { $_ -match '->|rejected|error|fatal|FAIL|Failed|hook|^[ +*=!-]\t' })
if (-not $key.Count) { $key = @($push.out | Select-Object -Last 10) }
$key | Select-Object -Last 15 | ForEach-Object { Write-Output "  $_" }
Write-Output "Log: $logFile"
if ($push.code -ne 0) { Write-Output "PUSH ROT (Exit $($push.code)); keine GitHub-Laeufe gestartet."; exit 1 }

# Hochgeladen heisst: mindestens eine Porcelain-Zeile mit Kennung (Leerzeichen, +, *, -) und Tab; eine Zeile des Pre-Push-Hakens hat keinen Tab.
if (-not @($push.out | Where-Object { $_ -match '^[ +*-]\t' }).Count) {
    Write-Output "Nichts hochgeladen ($Branch steht schon so auf $Remote); kein Lauf gestartet. Falls ein Lauf fehlt: .\scripts\dev\workflow_run.ps1 -Workflow ci -Ref $Branch"
    exit 0
}
if ($NoRuns) { Write-Output 'Gepusht; Laeufe nicht gestartet (-NoRuns).'; exit 0 }
$Workflows = @('ci')
if ($All) { $Workflows = @('ci', 'free-gates', 'genericity'); $why = '-All' }
else { $why = 'free-gates und genericity laufen an der Anfrage nach main' }
Write-Output "Laeufe: $($Workflows -join ', ') ($why)"
$bad = 0
foreach ($wf in $Workflows) {
    $r = if ($GhScript) { Invoke-Native (Get-Process -Id $PID).Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $GhScript, 'workflow', 'run', "$wf.yml", '--ref', $Branch) $ghEnv }
         else { Invoke-Native 'gh' @('workflow', 'run', "$wf.yml", '--ref', $Branch) $ghEnv }
    if ($r.code -ne 0) { $bad++; Write-Output "Lauf $wf nicht gestartet: $($r.out -join ' ')" }
    else { Write-Output "Warten als Hintergrund-Befehl: .\scripts\check_ci_status.ps1 -Wait $wf -Sha $head" }
}
if ($bad) { exit 3 }
exit 0
