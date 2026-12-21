#Requires -Version 7.6
# sprint_start.ps1 -- Bibliothek fuer den Sprint-Anfang: Anmeldung der Sprint-Leitung, Register der Arbeitspakete mit Zaehler
# fuer die Hoechstzahl (limits.max_sessions der Ablauf-Datei), Brief schreiben, lesen und pruefen, Abzweig neuer Arbeitsordner.
# Dot-sourcen. Bedienung: scripts/dev/sprint_lead.ps1, sprint_lead_release.ps1, sprint_brief.ps1, sprint_slot.ps1.
# Test: scripts/dev/sprint_start_test.ps1.
#
# lead.json ist die eine Quelle dafuer, wer Leitung ist; das Register dafuer, welche Session als Arbeits-Session laeuft. Die Sperren
# lesen beides ueber scripts/lib/session_role.ps1 (eigener Leser, weil sie je Werkzeug-Aufruf laden).
#
# Ablage im Haupt-Checkout, gitignored ueber .claude/*: .claude/sprint/lead.json (Kennung, Sprint, seit), .claude/sprint/<sprint>.json
# (Register je Sprint: Paket, Zustand bereit|belegt|laeuft|fertig, Zeitstempel je Zustand als Rohdaten fuer die Messung am
# Sprint-Ende); Briefe .claude/plans/<sprint>/brief-<paket>.md.  comment-lint: ok Ablage-Pfad der Briefe, kein Plan-Verweis
#
# Schnittstelle Brief (die Pruefung vor dem Einspielen liest sie): Der ganze Text ist eine reine Funktion des Blocks mit der Kopfzeile
# $SprintBriefFence (ConvertTo-SprintBriefText); Test-SprintBrief erzeugt ihn neu und vergleicht Byte fuer Byte, so faellt eine
# einseitige Hand-Aenderung auf. Ab version 2 stehen Wortlaut, Aufgabe und Weg nur im Block: eine Aenderung dort sieht der Vergleich
# nicht, sie faengt allein der Fingerabdruck; bei version 1 gilt das fuer eine an Text und Block gleiche Aenderung (etwa am Wortlaut):
# Jedes Schreiben durch diese Skripte (Brief, Belegen) legt den sha256 des Briefs als brief_sha256 ins Register;
# Test-SprintBriefUnchanged vergleicht (Aufrufer: das Belegen; die Pruefung vor dem Einspielen und die Sperren kommen dazu).
# Felder: files = repo-relative Muster wie in config/process.json (scripts/lib/glob.ps1); protected_files = die einzeln
# (ohne * und ?) genannten Dateien der geschuetzten Zone, ein Muster oeffnet die Zone nie; start.commit = Abzweig, Bezug fuer
# "nur Dateien aus dem Brief" (git diff --name-only <start.commit>..<Zweig>); start ist bis zum Belegen null.

. (Join-Path $PSScriptRoot 'process.ps1')
. (Join-Path $PSScriptRoot 'substrate_reservations.ps1')

$SprintBriefFence = '```json sprint-brief'
$SprintWaySkill = 'build-feature'
$SprintPackageSkill = 'sprint-package'
$SprintLockWaitMs = 3000
$SprintUtf8 = New-Object System.Text.UTF8Encoding($false)

function Get-SprintMainRoot([string]$MainRoot) {
    if ($MainRoot) { return (Resolve-Path -LiteralPath $MainRoot).Path }
    $common = "$(git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $common) { throw 'Haupt-Checkout nicht gefunden (git rev-parse --git-common-dir).' }
    return (Split-Path $common -Parent)
}

function Get-SprintDir([string]$Main) { return (Join-Path $Main '.claude\sprint') }
function Get-SprintNow { return [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) }

# -DateKind String: ConvertFrom-Json machte ISO-Zeiten sonst zu DateTime, und der neu erzeugte Text wiche vom alten ab.
function Read-SprintJson([string]$Path) {
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    return ((Read-SprintText $Path) | ConvertFrom-Json -DateKind String)
}

# Liest mit FileShare Delete: Das atomare Ersetzen (Write-SprintFile) einer offenen Datei scheiterte sonst unter Windows mit
# "Zugriff verweigert".
function Read-SprintText([string]$Path) {
    $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
    try { $sr = [System.IO.StreamReader]::new($fs, $SprintUtf8); return $sr.ReadToEnd() } finally { $fs.Dispose() }
}

# Atomar (temp + Rename): Ein Abbruch mitten im Schreiben hinterlaesst nie eine halbe Datei. Haelt ein fremder Leser (Editor,
# Virenscanner) das Ziel ohne FileShare Delete offen, scheitert das Ersetzen kurz: darum einige Versuche, dann der echte Fehler.
function Write-SprintFile([string]$Path, [string]$Text) {
    $dir = Split-Path $Path -Parent
    if (-not [System.IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $Text, $SprintUtf8)
    for ($i = 1; ; $i++) {
        try { [System.IO.File]::Move($tmp, $Path, $true); return } catch {
            $ex = $_.Exception
            while ($ex.InnerException -and $ex -isnot [System.IO.IOException] -and $ex -isnot [System.UnauthorizedAccessException]) { $ex = $ex.InnerException }
            if ($i -ge 20 -or ($ex -isnot [System.IO.IOException] -and $ex -isnot [System.UnauthorizedAccessException])) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}

# ConvertTo-Json bricht mit Environment.NewLine um (Windows CRLF): auf LF, sonst hinge der Text am Betriebssystem des Schreibers.
function ConvertTo-SprintJsonText($Obj) { return (($Obj | ConvertTo-Json -Depth 20).Replace("`r`n", "`n")) }

function Write-SprintJson([string]$Path, $Obj) { Write-SprintFile $Path ((ConvertTo-SprintJsonText $Obj) + "`n") }

# Mutex-Name je Haupt-Checkout.
function Get-SprintLockName([string]$Main) {
    $full = [System.IO.Path]::GetFullPath($Main).TrimEnd('\', '/').ToLowerInvariant()
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($full))
    return 'Global\lifeagents-sprint-' + [System.Convert]::ToHexString($hash).Substring(0, 16).ToLowerInvariant()
}

# Sperre des Registers: benannter Mutex (wie die Reservierungs-Liste, scripts/lib/substrate_reservations.ps1). Stirbt der Halter,
# gibt das Betriebssystem den Mutex frei (verlassen oder, ohne weiteren Wartenden, ganz geloescht): Eine tote Sperre blockiert nie.
# Damit sie nicht still uebergangen wird, liegt waehrend der Aktion die Merk-Datei register.busy mit der PID des Halters; findet der
# naechste Halter sie, meldet er die tote Sperre laut. Eine Sperr-Datei mit PID allein (wie in scripts/dev/push_branch.ps1) kennt
# dagegen wiederverwendete PIDs, eine ungenaue Startzeit ausserhalb von Windows und den Wettlauf zweier Sessions um eine tote Datei.
# Lebt der Halter, Ablehnung nach $SprintLockWaitMs. Die Aktion laeuft im Bereich des Aufrufers (dynamischer Bereich): darum tragen
# die Variablen hier den Vorsatz lk.
function Use-SprintLock([string]$Main, [scriptblock]$Action) {
    $lkName = Get-SprintLockName $Main
    $lkMutex = New-Object System.Threading.Mutex($false, $lkName)
    $lkHeld = $false
    try {
        $lkAbandoned = $false
        try { $lkHeld = $lkMutex.WaitOne($SprintLockWaitMs) } catch {
            $lkEx = $_.Exception
            while ($lkEx -and $lkEx -isnot [System.Threading.AbandonedMutexException]) { $lkEx = $lkEx.InnerException }
            if (-not $lkEx) { throw }
            $lkHeld = $true; $lkAbandoned = $true
        }
        if (-not $lkHeld) { throw "Register gesperrt: Eine andere Session schreibt gerade daran ($lkName). Gleich noch einmal versuchen." }
        $lkDir = Get-SprintDir $Main
        if (-not [System.IO.Directory]::Exists($lkDir)) { New-Item -ItemType Directory -Force $lkDir | Out-Null }
        $lkBusy = Join-Path $lkDir 'register.busy'
        if ($lkAbandoned -or [System.IO.File]::Exists($lkBusy)) {
            $lkWho = if ([System.IO.File]::Exists($lkBusy)) { "PID $([System.IO.File]::ReadAllText($lkBusy, $SprintUtf8).Trim())" } else { 'unbekannt' }
            Write-Host "Tote Sperre übernommen: Der letzte Halter ($lkWho) endete mitten im Schreiben. Register mit -Zeigen und den Brief prüfen." -ForegroundColor Yellow
        }
        [System.IO.File]::WriteAllText($lkBusy, "$PID", $SprintUtf8)
        # Eine Ausnahme der Aktion ist ein normales Ende (finally); nur ein toter Prozess laesst die Merk-Datei liegen.
        try { return (& $Action) } finally { [System.IO.File]::Delete($lkBusy) }
    } finally {
        if ($lkHeld) { $lkMutex.ReleaseMutex() }
        $lkMutex.Dispose()
    }
}

function Assert-SprintSessionId([string]$Id) {
    if ($Id -cnotmatch '^local_[0-9a-f-]+\z') { throw "Unerwartete Session-Kennung '$Id' (erwartet local_...)." }
}

# --- Sprint-Leitung ---

function Get-SprintLead([string]$MainRoot) { return (Read-SprintJson (Join-Path (Get-SprintDir (Get-SprintMainRoot $MainRoot)) 'lead.json')) }

# Abfrage fuer die kuenftige Sperre "bis zur Anmeldung gebunden" (noch kein Aufrufer).
function Test-SprintLeadSession([string]$Id, [string]$MainRoot) {
    $l = Get-SprintLead $MainRoot
    return [bool]($l -and $Id -and $l.id -eq $Id)
}

function Get-SprintLeadFor([string]$Main, [string]$SessionId) {
    $l = Get-SprintLead $Main
    if (-not $l -or -not $SessionId -or $l.id -ne $SessionId) { throw "Diese Session ('$SessionId') ist nicht als Sprint-Leitung angemeldet (scripts/dev/sprint_lead.ps1 -Anmelden)." }
    return $l
}

# Erste Zeile jeder Aktion unter der Sperre: Zwischen der Pruefung davor und der Sperre kann die Leitung ausgetragen und neu
# angemeldet worden sein; ein verspaeteter Aufruf schriebe sonst fuer eine alte Leitung in ihren Sprint.
function Assert-SprintLeadUnchanged([string]$Main, $Lead) {
    $now = Get-SprintLead $Main
    if (-not $now -or $now.id -ne $Lead.id -or $now.sprint -ne $Lead.sprint -or $now.since -ne $Lead.since) {
        throw "Die Sprint-Leitung hat inzwischen gewechselt ($(if ($now) { "$($now.id), Sprint $($now.sprint)" } else { 'keine angemeldet' })); nichts geaendert."
    }
}

function Register-SprintLead([string]$MainRoot, [string]$Id, [string]$Sprint) {
    Assert-SprintSessionId $Id
    if ($Sprint -cnotmatch '^s[0-9]{1,3}\z') { throw "Sprint '$Sprint' ungueltig (erwartet s<Zahl>, z. B. s13)." }
    $main = Get-SprintMainRoot $MainRoot
    return (Use-SprintLock $main {
        $cur = Get-SprintLead $main
        if ($cur -and $cur.id -ne $Id) {
            throw "Schon angemeldet ist die Sprint-Leitung $($cur.id) (Sprint $($cur.sprint), seit $($cur.since)); eine zweite Anmeldung wird abgelehnt. Ist sie abgestuerzt: scripts/dev/sprint_lead_release.ps1 -Id $($cur.id)"
        }
        if ($cur -and $cur.sprint -ne $Sprint) { throw "Diese Session ist schon Leitung von Sprint $($cur.sprint); ein neuer Sprint beginnt mit einer neuen Leitung." }
        if ($cur) { return $cur }
        $new = [ordered]@{ id = $Id; sprint = $Sprint; since = (Get-SprintNow) }
        Write-SprintJson (Join-Path (Get-SprintDir $main) 'lead.json') $new
        return [pscustomobject]$new
    })
}

# -Foreign: eine abgestuerzte Leitung austragen (eigene Datei sprint_lead_release.ps1, darauf liegt die Erlauben-Karte).
# Ohne -Foreign meldet sich nur die angemeldete Leitung selbst ab, und nur ohne belegten Platz.
function Unregister-SprintLead([string]$MainRoot, [string]$Id, [switch]$Foreign) {
    Assert-SprintSessionId $Id
    $main = Get-SprintMainRoot $MainRoot
    Use-SprintLock $main {
        $cur = Get-SprintLead $main
        if (-not $cur) { throw 'Keine Sprint-Leitung angemeldet.' }
        if ($cur.id -ne $Id) {
            if ($Foreign) { throw "Angemeldet ist $($cur.id), nicht ${Id}: nichts ausgetragen." }
            throw "Nur die angemeldete Leitung $($cur.id) meldet sich selbst ab; eine abgestuerzte traegt scripts/dev/sprint_lead_release.ps1 aus."
        }
        if (-not $Foreign) {
            $busy = @(Get-SprintBusyAll $main)
            if ($busy.Count) { throw "Noch belegt: $(@($busy.label) -join ', '). Erst mit sprint_slot.ps1 -Fertig freigeben." }
        }
        Remove-Item -LiteralPath (Join-Path (Get-SprintDir $main) 'lead.json') -Force
    }
}

# --- Register der Arbeitspakete ---

function Get-SprintRegisterPath([string]$Main, [string]$Sprint) { return (Join-Path (Get-SprintDir $Main) "$Sprint.json") }

function Read-SprintRegister([string]$Main, [string]$Sprint) {
    $r = Read-SprintJson (Get-SprintRegisterPath $Main $Sprint)
    if (-not $r) { return [pscustomobject]@{ sprint = $Sprint; pakete = @() } }
    return [pscustomobject]@{ sprint = $r.sprint; pakete = @($r.pakete) }
}

function Write-SprintRegister([string]$Main, $Reg) {
    Write-SprintJson (Get-SprintRegisterPath $Main $Reg.sprint) ([ordered]@{ sprint = $Reg.sprint; pakete = @($Reg.pakete) })
}

function Get-SprintBusy($Reg) { return @($Reg.pakete | Where-Object { $_.state -in 'belegt', 'laeuft' }) }

# Belegte Plaetze ueber alle Register: Laeuft noch ein Paket eines frueheren Sprints (abgestuerzte Leitung), zaehlt es weiter mit.
function Get-SprintBusyAll([string]$Main) {
    $dir = Get-SprintDir $Main
    if (-not [System.IO.Directory]::Exists($dir)) { return @() }
    $out = foreach ($f in [System.IO.Directory]::GetFiles($dir, 's*.json')) {
        $r = Read-SprintJson $f
        foreach ($p in @(Get-SprintBusy $r)) { [pscustomobject]@{ sprint = $r.sprint; paket = $p.paket; label = "$($r.sprint)/$($p.paket)" } }
    }
    return @($out)
}

function Get-SprintEntry($Reg, [string]$Paket) { return @($Reg.pakete | Where-Object { $_.paket -eq $Paket })[0] }

# --- Ablauf-Datei ---

# Angezeigter Name: der kuenftige, sobald es .claude/skills/<name> gibt, sonst der heutige aus "today".
function Get-SprintSkillShow($Def, [string]$Name, [string]$RepoRoot) {
    $s = @($Def.skills | Where-Object { $_.name -eq $Name })[0]
    if (-not $s) { throw "Skill '$Name' steht nicht in der Ablauf-Datei." }
    $today = @($s.today | Where-Object { $_ })
    if (-not $today.Count -or [System.IO.Directory]::Exists((Join-Path $RepoRoot ".claude\skills\$Name"))) { return "``/$Name``" }
    return "``/$($today[0])`` (künftig ``$Name``)"
}

function Get-SprintAddonNames($Def) {
    $build = @($Def.skills | Where-Object { $_.group -eq 'build' } | ForEach-Object { $_.name })
    if ($build -notcontains $SprintWaySkill) { throw "Ablauf-Datei ohne Weg-Skill '$SprintWaySkill' in der Gruppe build." }
    return @($build | Where-Object { $_ -ne $SprintWaySkill })
}

function Get-SprintRole($Def, [string]$Role) {
    $names = @($Def.roles.PSObject.Properties.Name | Where-Object { $_ -like 'work_*' })
    if ($Role -cnotin $names) { throw "Rolle '$Role' ungueltig; erlaubt: $($names -join ', ') (config/process.json)." }
    $r = Get-ProcessRole $Role $Def
    if (-not $r.model -or -not $r.effort) { throw "Rolle '$Role' ohne Modell oder Denkstufe in der Ablauf-Datei." }
    return $r
}

# --- Brief ---

# Komma-Listen (ein string[] kommt bei -File-Aufrufen nicht als Liste an), Rueckstriche zu '/', Reihenfolge bleibt.
function ConvertTo-SprintFileList([string[]]$Items) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($raw in @($Items -split ',')) {
        $f = "$raw".Trim() -replace '\\', '/'
        if (-not $f) { continue }
        $parts = @($f -split '/')
        if ([System.IO.Path]::IsPathRooted($f) -or $f.StartsWith('/') -or $f.Contains(':') -or $parts -contains '..' -or $parts -contains '.' -or $parts -contains '') {
            throw "Datei-Muster '$raw' ungueltig: repo-relativ, ohne '..', '.' und Laufwerk."
        }
        if (-not $out.Contains($f)) { $out.Add($f) }
    }
    return , $out.ToArray()
}

function Read-SprintInputText([string]$File, [string]$What) {
    if (-not $File -or -not [System.IO.File]::Exists($File)) { throw "$What fehlt: Datei angeben (Wortlaut und Aufgabe kommen als Datei, typografische Anfuehrungszeichen braechen ein PowerShell-Literal)." }
    $text = [System.IO.File]::ReadAllText($File, $SprintUtf8).Replace("`r`n", "`n").TrimEnd("`n")
    if (-not $text.Trim()) { throw "$What ist leer ($File)." }
    if (@($text -split "`n") -ccontains $SprintBriefFence) { throw "$What enthaelt die Kopfzeile des Maschinenteils ($SprintBriefFence). Der Wortlaut wird nicht geaendert; kein Brief geschrieben." }
    return $text
}

# Nachschau-Punkt jedes Pakets (review_point in config/process.json): work_hours und quota_points, je eine positive ganze Zahl.
function Get-SprintReviewPoint($Def) {
    $rp = if ($Def.PSObject.Properties['review_point']) { $Def.review_point }
    $ok = { param($v) "$v" -cmatch '^[1-9][0-9]{0,3}\z' }
    if (-not $rp -or -not (& $ok $rp.work_hours) -or -not (& $ok $rp.quota_points)) {
        throw 'Ablauf-Datei ohne gueltigen review_point (work_hours und quota_points, je eine positive ganze Zahl): Nachschau-Punkt unbekannt, kein Brief.'
    }
    return [ordered]@{ work_hours = [int]$rp.work_hours; quota_points = [int]$rp.quota_points }
}

function ConvertTo-SprintBriefText($Data) {
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add("# Brief: $($Data.sprint)-$($Data.paket)"); $L.Add('')
    $L.Add('Bei Widerspruch gilt die geschützte Zone.'); $L.Add('')
    $L.Add('## Start'); $L.Add('')
    $L.Add("- Sprint $($Data.sprint), Paket $($Data.paket), Rolle ``$($Data.role)``: Modell $($Data.model), Denkstufe $($Data.effort) (aus ``config/process.json``).")
    $L.Add("- Leitung: ``$($Data.lead)``. Fragen und Bericht per ``SendMessage`` an diese Kennung, nie direkt an den Owner.")
    # Briefe von vor dem Nachschau-Punkt tragen das Feld nicht und bleiben gueltig (Test-SprintBrief rechnet den Text aus dem Maschinenteil).
    if ($Data.review_point) {
        $L.Add("- Nachschau-Punkt: $($Data.review_point.work_hours) Stunden seit dem Start ohne Warten auf das Ja des Owners zum Plan oder $($Data.review_point.quota_points) Prozentpunkte Wochen-Kontingent, was zuerst kommt (Weg, Schritt 11). Start ist der Eintrag der Leitung beim Start.")
    }
    # Briefe der Form 2 tragen kein cause und bleiben gueltig (Uebergang; Test-SprintMerge prueft Nachstellung und Fall-Beleg nur ab Form 3).
    if ($Data.PSObject.Properties['cause']) {
        $L.Add($(if ("$($Data.cause)" -ceq 'bug') { '- Anlass laut Leitung: Fehler (`cause: bug`). Das Paket kommt nur mit der Zeile Nachstellung weiter (Weg, Schritt 4; `scripts/dev/sprint_evidence.ps1 -Repro`).' } else { '- Anlass laut Leitung: Auftrag (`cause: task`), kein Fehler-Paket.' }))
    }
    if ($null -eq $Data.start) {
        $L.Add('- Abzweig und eigene Container fehlen noch: Sie kommen mit `scripts/dev/sprint_slot.ps1 -Belegen`; vorher startet keine Session.')
    } else {
        $s = $Data.start
        $L.Add("- Abzweig: ``$($s.branch)`` bei ``$($s.commit)``. Zuerst ``git log -1``; steht der Arbeitsordner woanders: ``git merge --ff-only $($s.commit)``.")
        $L.Add("- Eigene Container: ``DBTEST_CONTAINER=$($s.db_container)``, ``DBTEST_PG_PORT=$($s.db_port)``, ``N8NTEST_CONTAINER=$($s.n8n_container)``, ``N8NTEST_PORT=$($s.n8n_port)``; in jedem Aufruf setzen.")
    }
    $L.Add("- Lade zuerst den Skill $($Data.package_skill)."); $L.Add('')
    # Briefe der Form 1 tragen Wortlaut, Aufgabe und Weg im Text und im Maschinenteil (bleiben byte-gleich lesbar); ab Form 2 steht jedes nur im Maschinenteil.
    if ($Data.PSObject.Properties['version'] -and [int]$Data.version -ge 2) {
        $L.Add('## Wortlaut, Aufgabe und Weg'); $L.Add('')
        $L.Add("Der Wortlaut des Owners (unverändert, Feld ``wortlaut``), die Aufgabe (``aufgabe``, samt dem Fertig-wenn) und die Schritte des Wegs (``way``, Skill $($Data.way_skill)) stehen nur im Maschinenteil am Ende dieses Briefs; lies sie dort vollständig, bevor du anfängst."); $L.Add('')
    } else {
        $L.Add('## Wortlaut des Owners (unverändert)'); $L.Add(''); $L.Add($Data.wortlaut); $L.Add('')
        $L.Add('## Aufgabe'); $L.Add(''); $L.Add($Data.aufgabe); $L.Add('')
        $L.Add('## Weg'); $L.Add('')
        $L.Add("Skill $($Data.way_skill). Die Schritte aus der Ablauf-Datei:"); $L.Add('')
        $n = 0
        foreach ($st in @($Data.way)) { $n++; $L.Add("$n. $($st.text)") }
        $L.Add('')
    }
    $L.Add('## Zusatz'); $L.Add('')
    $addons = @($Data.addons)
    if ($addons.Count) { foreach ($a in $addons) { $L.Add("- $($a.show)") } } else { $L.Add('- keiner') }
    $L.Add(''); $L.Add('## Dateien'); $L.Add('')
    $prot = @($Data.protected_files)
    foreach ($f in @($Data.files)) { $L.Add("- ``$f``" + $(if ($prot -ccontains $f) { ' (geschützte Zone, vom Brief genannt)' } else { '' })) }
    $L.Add('')
    $L.Add('Diese Dateien gehören in diesem Sprint nur diesem Arbeitspaket. Einen Fehler darin behebst du sofort; liegt er in einer anderen Datei, meldest du ihn als Fund ins Backlog und änderst sie nicht. Ein Muster mit `*` öffnet die geschützte Zone nie; eine Datei der Zone gilt nur, wenn sie hier einzeln steht.')
    $L.Add(''); $L.Add('## Maschinenteil'); $L.Add('')
    $L.Add($SprintBriefFence); $L.Add((ConvertTo-SprintJsonText $Data)); $L.Add('```')
    return (($L -join "`n") + "`n")
}

function Read-SprintBrief([string]$Path) {
    $lines = @((Read-SprintText $Path).Replace("`r`n", "`n") -split "`n")
    $starts = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -ceq $SprintBriefFence) { $i } })
    if ($starts.Count -ne 1) { throw "Brief ohne genau einen Maschinenteil ($SprintBriefFence): $Path" }
    $end = -1
    for ($i = $starts[0] + 1; $i -lt $lines.Count; $i++) { if ($lines[$i] -ceq '```') { $end = $i; break } }
    if ($end -lt 0) { throw "Maschinenteil ohne Ende: $Path" }
    return (($lines[($starts[0] + 1)..($end - 1)] -join "`n") | ConvertFrom-Json -DateKind String)
}

function Test-SprintBrief([string]$Path) {
    try {
        $data = Read-SprintBrief $Path
        return ((ConvertTo-SprintBriefText $data) -ceq (Read-SprintText $Path))
    } catch { return $false }
}

# Ueber JSON und zurueck, bevor der Text entsteht: So erzeugt Test-SprintBrief aus dem gelesenen Block denselben Text.
function Write-SprintBrief([string]$Path, $Data) {
    $norm = (ConvertTo-SprintJsonText $Data) | ConvertFrom-Json -DateKind String
    Write-SprintFile $Path (ConvertTo-SprintBriefText $norm)
}

function New-SprintBrief {
    param([string]$MainRoot, [string]$SessionId, [string]$Paket, [string]$Role, [string]$WortlautFile, [string]$AufgabeFile,
        [string[]]$Files, [string[]]$Addons, [string]$ProcessFile, [string]$RepoRoot = (Join-Path $PSScriptRoot '..\..'), [string]$Cause)
    if ($Paket -cnotmatch '^[a-z0-9][a-z0-9-]{0,11}\z') { throw "Paket '$Paket' ungueltig: 1-12 Zeichen a-z, 0-9, Bindestrich." }
    # Ohne -Cause entsteht noch Form 2 (Test-Helfer rufen die Bibliothek direkt); sprint_brief.ps1 verlangt -Cause. Ende: Backlog-Story "Übergang Brief Form 2 beenden".
    if ($Cause -and $Cause -cnotin 'bug', 'task') { throw "cause '$Cause' ungueltig: bug (Fehler-Paket) oder task (Auftrag)." }
    $main = Get-SprintMainRoot $MainRoot
    $def = if ($ProcessFile) { Get-ProcessDef $ProcessFile } else { Get-ProcessDef }
    $lead = Get-SprintLeadFor $main $SessionId
    $wort = Read-SprintInputText $WortlautFile 'Owner-Wortlaut'
    $auf = Read-SprintInputText $AufgabeFile 'Aufgabe'
    $r = Get-SprintRole $def $Role
    $rp = Get-SprintReviewPoint $def
    $fileList = ConvertTo-SprintFileList $Files
    if (-not $fileList.Count) { throw 'Dateien fehlen: Ein Brief nennt die Dateien seines Arbeitspakets.' }
    $allowed = Get-SprintAddonNames $def
    $addonList = @(@($Addons -split ',') | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    foreach ($a in $addonList) { if ($a -cnotin $allowed) { throw "Zusatz '$a' ungueltig; erlaubt: $($allowed -join ', ') (Gruppe build der Ablauf-Datei ohne $SprintWaySkill)." } }
    $data = [ordered]@{
        version = 2; sprint = $lead.sprint; paket = $Paket; role = $Role; model = $r.model; effort = $r.effort; lead = $lead.id
        review_point = $rp
        package_skill = (Get-SprintSkillShow $def $SprintPackageSkill $RepoRoot)
        way_skill = (Get-SprintSkillShow $def $SprintWaySkill $RepoRoot)
        way = @(@(($def.phases | Where-Object { $_.id -eq 'work' }).steps) | ForEach-Object { [ordered]@{ id = $_.id; text = $_.text } })
        addons = @($addonList | ForEach-Object { [ordered]@{ name = $_; show = (Get-SprintSkillShow $def $_ $RepoRoot) } })
        wortlaut = $wort; aufgabe = $auf
        files = @($fileList)
        protected_files = @($fileList | Where-Object { $_ -notmatch '[*?]' -and (Test-ProtectedPath $_ $def) })
        start = $null
    }
    if ($Cause) {
        $data.version = 3
        $data.Insert(([array]$data.Keys).IndexOf('review_point') + 1, 'cause', $Cause)
    }
    if (-not @($data.way).Count) { throw 'Ablauf-Datei ohne Schritte der Phase work.' }
    $rel = ".claude/plans/$($lead.sprint)/brief-$Paket.md"
    $path = Join-Path $main $rel
    return (Use-SprintLock $main {
        Assert-SprintLeadUnchanged $main $lead
        $reg = Read-SprintRegister $main $lead.sprint
        $entry = Get-SprintEntry $reg $Paket
        if ($entry -and $entry.state -ne 'bereit') { throw "Paket $Paket ist schon $($entry.state); sein Brief bleibt, wie er ist." }
        if (-not $entry -and [System.IO.File]::Exists($path)) { throw "Es gibt schon einen Brief, den das Register nicht kennt: $path. Er wird nicht ueberschrieben." }
        Write-SprintBrief $path $data
        if ($entry) {
            $entry.role = $Role; $entry.model = $r.model; $entry.effort = $r.effort
            $entry | Add-Member -NotePropertyName brief_sha256 -NotePropertyValue (Get-SprintFileSha256 $path) -Force
        } else {
            $reg.pakete = @($reg.pakete) + [pscustomobject][ordered]@{
                paket = $Paket; state = 'bereit'; brief = $rel; role = $Role; model = $r.model; effort = $r.effort; session = $null; start = $null
                brief_sha256 = (Get-SprintFileSha256 $path)
                bereit_at = (Get-SprintNow); belegt_at = $null; laeuft_at = $null; fertig_at = $null
            }
        }
        Write-SprintRegister $main $reg
        return $path
    })
}

# Liest mit FileShare Delete wie Read-SprintText.
function Get-SprintFileSha256([string]$Path) {
    $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
    try { return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($fs)).ToLowerInvariant() } finally { $fs.Dispose() }
}

function Test-SprintEntryUnchanged([string]$Main, $Entry) {
    if (-not $Entry.PSObject.Properties['brief_sha256'] -or -not $Entry.brief_sha256) { throw "Paket $($Entry.paket) hat keinen Fingerabdruck im Register; Brief mit scripts/dev/sprint_brief.ps1 neu schreiben." }
    $path = Join-Path $Main $Entry.brief
    if (-not [System.IO.File]::Exists($path)) { return $false }
    return ((Get-SprintFileSha256 $path) -ceq $Entry.brief_sha256)
}

# Stimmt der Brief Byte fuer Byte mit dem Stand ueberein, den die Skripte zuletzt geschrieben haben (nach dem Belegen: Stand beim
# Belegen)? $false = geaendert oder geloescht. Kein Paket oder kein Fingerabdruck wirft: Das ist kein "unveraendert".
function Test-SprintBriefUnchanged([string]$MainRoot, [string]$Sprint, [string]$Paket) {
    if ($Sprint -cnotmatch '^s[0-9]{1,3}\z') { throw "Sprint '$Sprint' ungueltig (erwartet s<Zahl>)." }
    $main = Get-SprintMainRoot $MainRoot
    $entry = Get-SprintEntry (Read-SprintRegister $main $Sprint) $Paket
    if (-not $entry) { throw "Paket $Paket steht nicht im Register von ${Sprint}: kein Fingerabdruck." }
    return (Test-SprintEntryUnchanged $main $entry)
}

# --- Plaetze ---

# Abzweig: immer main, und zwar origin/main (Stand bei GitHub, so weit zuletzt geholt), ohne Remote der lokale main, auch ab
# collect.from_sprint: Das Paket geht dann in den Sammel-Zweig, sonst und mit -Ahead als eigene Anfrage nach main (config/process.json
# work.8). Grenze: kein Abruf hier; hinkt origin/main hinter GitHub her, holt die Session main vor dem Einspielen
# herein (Punkt main der Pruefung, scripts/lib/sprint_evidence.ps1). Branch ist immer 'main', denn er wird source_branch von
# start_session und muss ein Zweigname sein ('origin/main' ist keiner); wie die App schneidet: docs/reference/sessions.md *Brief*.
function Get-SprintBase([string]$Main, [string]$Sprint) {
    foreach ($b in @(@{ Ref = 'refs/remotes/origin/main'; Name = 'main' }, @{ Ref = 'refs/heads/main'; Name = 'main' })) {
        $commit = "$(& git -C $Main rev-parse --verify --quiet "$($b.Ref)^{commit}" 2>$null)".Trim()
        if ($LASTEXITCODE -eq 0 -and $commit -match '^[0-9a-f]{40}$') { return [pscustomobject]@{ Branch = $b.Name; Commit = $commit } }
    }
    throw 'Weder origin/main noch main lesbar.'
}

# Beide Ports aus der Reservierungs-Liste (scripts/lib/substrate_reservations.ps1): Jede Funktion waehlt und
# traegt unter der Sperre der Liste ein und ersetzt keinen fremden Eintrag. Die aeussere Sperre (je Thread wiedereintrittsfaehig)
# haelt beide Schritte zusammen. Scheitert der n8n-Teil, faellt der schon eingetragene DB-Port heraus. $InUse = $null: belegte Ports
# einmal vor der Sperre lesen (wie Add-DbPortReservation ohne -InUse), nicht je Teil unter ihr.
function Add-SprintPorts([string]$Main, [string]$Name, $InUse) {
    $resFile = Join-Path $Main '.claude\substrate_reservations.txt'
    $db = "$Name-dbtest"; $n8n = "$Name-n8ntest"
    if ($null -eq $InUse) { $InUse = @(Get-DockerHostPorts) }
    $ports = @{ InUse = [int[]]@($InUse) }
    return (Use-SlotReservationLock {
        $dbPort = Add-DbPortReservation -File $resFile -By $db @ports
        if (-not $dbPort) { throw "Kein freier DB-Port in $(Get-DbPortRange)." }
        try {
            $n8nPort = Add-N8nPortReservation -File $resFile -By $n8n @ports
            if (-not $n8nPort) { throw 'Kein freier n8n-Port in 5681..5720.' }
        } catch {
            $null = Remove-SlotReservation -File $resFile -Container (Get-DbPortEntryName $dbPort)
            throw
        }
        [ordered]@{ db_container = $db; db_port = $dbPort; n8n_container = $n8n; n8n_port = $n8nPort }
    })
}

# Gibt nur die eigenen Reservierungen frei: Nach Ablauf der Frist kann derselbe Port schon einer anderen Session gehoeren.
function Remove-SprintPorts([string]$Main, $Start) {
    $resFile = Join-Path $Main '.claude\substrate_reservations.txt'
    $own = @(@{ c = (Get-DbPortEntryName ([int]$Start.db_port)); by = $Start.db_container }, @{ c = "n8nport-$($Start.n8n_port)"; by = $Start.n8n_container })
    Use-SlotReservationLock {
        $res = @(Read-SlotReservations -File $resFile)
        foreach ($o in $own) {
            if (@($res | Where-Object { $_.Container -eq $o.c -and $_.By -eq $o.by }).Count) { $null = Remove-SlotReservation -File $resFile -Container $o.c }
        }
    }
}

function Get-SprintMax($Def) {
    $max = [int]$Def.limits.max_sessions
    if ($max -lt 1) { throw 'Ablauf-Datei ohne Hoechstzahl (limits.max_sessions).' }
    return $max
}

function Add-SprintSlot {
    param([string]$MainRoot, [string]$SessionId, [string]$Paket, [string]$ProcessFile, $InUse = $null)
    $main = Get-SprintMainRoot $MainRoot
    $def = if ($ProcessFile) { Get-ProcessDef $ProcessFile } else { Get-ProcessDef }
    $lead = Get-SprintLeadFor $main $SessionId
    $max = Get-SprintMax $def
    return (Use-SprintLock $main {
        Assert-SprintLeadUnchanged $main $lead
        $reg = Read-SprintRegister $main $lead.sprint
        $entry = Get-SprintEntry $reg $Paket
        if (-not $entry) { throw "Paket $Paket hat keinen Brief (scripts/dev/sprint_brief.ps1)." }
        if ($entry.state -ne 'bereit') { throw "Paket $Paket ist $($entry.state), nicht bereit." }
        $busy = @(Get-SprintBusyAll $main)
        if ($busy.Count -ge $max) { throw "Höchstzahl erreicht: $($busy.Count) von $max Plätzen belegt ($(@($busy.label) -join ', ')). Erst ein Paket mit -Fertig freigeben." }
        $path = Join-Path $main $entry.brief
        if (-not (Test-SprintBrief $path)) { throw "Brief von Hand geändert oder unlesbar: $path. Mit scripts/dev/sprint_brief.ps1 neu schreiben." }
        if (-not (Test-SprintEntryUnchanged $main $entry)) { throw "Fingerabdruck weicht ab: Brief nach dem Schreiben geändert ($path). Mit scripts/dev/sprint_brief.ps1 neu schreiben." }
        $base = Get-SprintBase $main $lead.sprint
        $ports = Add-SprintPorts $main "$($lead.sprint)-$Paket" $InUse
        $start = [ordered]@{ branch = $base.Branch; commit = $base.Commit }
        foreach ($k in $ports.Keys) { $start[$k] = $ports[$k] }
        $briefBytes = [System.IO.File]::ReadAllBytes($path)
        try {
            $data = Read-SprintBrief $path
            $data.start = $start
            Write-SprintBrief $path $data
            $entry.state = 'belegt'; $entry.start = $start; $entry.belegt_at = (Get-SprintNow)
            $entry | Add-Member -NotePropertyName brief_sha256 -NotePropertyValue (Get-SprintFileSha256 $path) -Force
            Write-SprintRegister $main $reg
        } catch {
            # Brief ohne Start-Werte zurueck: Er nennte sonst Ports, deren Reservierung gleich entfaellt.
            [System.IO.File]::WriteAllBytes($path, $briefBytes)
            Remove-SprintPorts $main $start
            throw
        }
        return [pscustomobject]@{ Entry = $entry; Path = $path; Busy = $busy.Count + 1; Max = $max }
    })
}

# -State laeuft (mit -Id und -Branch) oder fertig. Fertig gibt den Platz und die Port-Reservierungen frei; auch ein nie gestartetes
# Paket. Der Zweig steht ab laeuft im Register: Die Pruefung vor dem Einspielen lehnt einen anderen ab (Test-SprintMerge, Punkt zweig).
# -Sprint: ein Paket eines frueheren Sprints (abgestuerzte Leitung) freigeben; sonst der Sprint der Leitung.
function Set-SprintSlotState {
    param([string]$MainRoot, [string]$SessionId, [string]$Paket, [string]$State, [string]$Id, [string]$Sprint, [string]$Branch)
    $main = Get-SprintMainRoot $MainRoot
    $lead = Get-SprintLeadFor $main $SessionId
    if ($State -eq 'laeuft') {
        Assert-SprintSessionId $Id
        if (-not $Branch) { throw '-Branch fehlt: der Zweig der Session (aus dem Ergebnis von start_session, sonst git worktree list).' }
        # for-each-ref statt rev-parse: Unter Windows findet rev-parse einen losen Zweig auch in anderer Gross-/Kleinschreibung, dann
        # entginge ein Zweig eines anderen Pakets dem Doppel-Vergleich unten.
        $refs = @(& git -C $main for-each-ref --format='%(refname)' "refs/heads/$Branch" 2>$null)
        if ($LASTEXITCODE -ne 0) { throw "git for-each-ref refs/heads/$Branch fehlgeschlagen (Exit $LASTEXITCODE)." }
        if ($refs -cnotcontains "refs/heads/$Branch") { throw "Zweig $Branch gibt es im Haupt-Checkout nicht, Schreibweise genau wie in git (git worktree list zeigt den Zweig der Session)." }
    }
    if (-not $Sprint) { $Sprint = $lead.sprint }
    if ($Sprint -cnotmatch '^s[0-9]{1,3}\z') { throw "Sprint '$Sprint' ungueltig (erwartet s<Zahl>)." }
    return (Use-SprintLock $main {
        Assert-SprintLeadUnchanged $main $lead
        $reg = Read-SprintRegister $main $Sprint
        $entry = Get-SprintEntry $reg $Paket
        if (-not $entry) { throw "Paket $Paket steht nicht im Register." }
        if ($State -eq 'laeuft') {
            if ($entry.state -ne 'belegt') { throw "Paket $Paket ist $($entry.state), nicht belegt." }
            # Ein falsch abgeschriebener Name (Zweig eines anderen Pakets) liesse sonst Punkt zweig fuer das falsche Paket gruen werden.
            # Auch nach fertig: Ein Ersatz-Paket auf dem alten Zweig truege dessen nicht eingespielte Arbeit in seine Messung. Ob der
            # Zweig den Abzweig enthaelt, prueft erst das Einspielen (Punkt abzweig): Eine frisch gestartete Session hat ihn hier
            # womoeglich noch nicht geholt.
            $other = @($reg.pakete | Where-Object { $_ -and "$($_.paket)" -cne $Paket -and "$($_.branch)" -ceq $Branch })
            if ($other.Count) { throw "Zweig $Branch steht schon bei Paket $($other[0].paket) im Register." }
            $entry.session = $Id; $entry.laeuft_at = (Get-SprintNow)
            $entry | Add-Member -NotePropertyName branch -NotePropertyValue $Branch -Force
        } else {
            if ($entry.state -eq 'fertig') { throw "Paket $Paket ist schon fertig." }
            if ($entry.start) { Remove-SprintPorts $main $entry.start }
            $entry.fertig_at = (Get-SprintNow)
        }
        $entry.state = $State
        Write-SprintRegister $main $reg
        return $entry
    })
}

# Belege der Pruefungen eines Pakets (scripts/lib/sprint_evidence.ps1).
function Get-SprintEvidenceDir([string]$Main, [string]$Sprint, [string]$Paket) { return (Join-Path $Main ".claude\sprint\belege\$Sprint\$Paket") }

# Offen: belegt oder laeuft, oder fertig und eingespielt (Anfrage nach main vorbereitet oder im Sammel-Zweig), aber noch nicht in main
# ($Prepared: Pakete mit Tagebuch-Zeile Einspielen, liest der Aufrufer aus scripts/lib/journal.ps1; Zweig im Register, lokal vorhanden und kein Vorfahre von $BaseCommit).
# Fertig ohne Zweig (nie gestartet) oder ohne Einspielen-Zeile (verworfen) ist nicht offen; ein geloeschter Zweig auch nicht.
function Test-SprintEntryOpen([string]$Main, $Entry, [string[]]$Prepared, [string]$BaseCommit) {
    if ($Entry.state -in 'belegt', 'laeuft') { return $true }
    if ($Entry.state -ne 'fertig' -or $Prepared -cnotcontains "$($Entry.paket)") { return $false }
    $b = if ($Entry.PSObject.Properties['branch']) { "$($Entry.branch)" } else { '' }
    if (-not $b) { return $false }
    $tip = "$(& git -C $Main rev-parse --verify --quiet "refs/heads/$b^{commit}" 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or $tip -notmatch '^[0-9a-f]{40}$') { return $false }
    $null = & git -C $Main merge-base --is-ancestor $tip $BaseCommit 2>$null
    if ($LASTEXITCODE -eq 0) { return $false }
    if ($LASTEXITCODE -ne 1) { throw "git merge-base --is-ancestor fehlgeschlagen (Exit $LASTEXITCODE)." }
    return $true
}

# Neues Muster $New gegen die Muster eines anderen Pakets: woertlicher Pfad gegen Muster (beide Richtungen) und gemeinsame versionierte
# Dateien von main. Zwei Muster ohne gemeinsame Datei in main kollidieren nicht. Rueckgabe: das getroffene Muster oder ''.
function Get-SprintFileClash([string]$New, [string[]]$Other, [string[]]$Tracked) {
    $newRx = ConvertTo-CiGlobRegex $New
    $newLiteral = $New -notmatch '[*?]'
    foreach ($o in $Other) {
        $oRx = ConvertTo-CiGlobRegex $o
        if (($newLiteral -and $New -cmatch $oRx) -or ($o -notmatch '[*?]' -and $o -cmatch $newRx)) { return $o }
        if (@($Tracked | Where-Object { $_ -cmatch $newRx -and $_ -cmatch $oRx } | Select-Object -First 1).Count) { return $o }
    }
    return ''
}

# Dateien eines offenen Pakets ergaenzen (Leitung): Brief und Fingerabdruck in einem Zug unter der Register-Sperre, bei Fehler Brief
# zurueck. Die Tagebuch-Zeile schreibt der Aufrufer (scripts/dev/sprint_brief.ps1). Rueckgabe: Pfad, neue Dateien, Sprint, Leitung.
function Expand-SprintBrief {
    param([string]$MainRoot, [string]$SessionId, [string]$Paket, [string[]]$Files, [string[]]$Prepared, [string]$ProcessFile)
    $main = Get-SprintMainRoot $MainRoot
    $def = if ($ProcessFile) { Get-ProcessDef $ProcessFile } else { Get-ProcessDef }
    $lead = Get-SprintLeadFor $main $SessionId
    $add = ConvertTo-SprintFileList $Files
    if (-not $add.Count) { throw '-Dateien fehlt: die Dateien, um die der Brief wachsen soll.' }
    return (Use-SprintLock $main {
        Assert-SprintLeadUnchanged $main $lead
        $reg = Read-SprintRegister $main $lead.sprint
        $entry = Get-SprintEntry $reg $Paket
        if (-not $entry) { throw "Paket $Paket steht nicht im Register." }
        $base = Get-SprintBase $main $lead.sprint
        if (-not (Test-SprintEntryOpen $main $entry $Prepared $base.Commit)) {
            throw "Paket $Paket ist nicht offen ($($entry.state)): erweitert wird nur ein belegtes, laufendes oder fertiges, das eingespielt (Anfrage nach main vorbereitet oder im Sammel-Zweig), aber noch nicht in main ist. Ein bereites Paket bekommt einen neuen Brief ohne -Extend."
        }
        $path = Join-Path $main $entry.brief
        if (-not (Test-SprintBrief $path)) { throw "Brief von Hand geändert oder unlesbar: $path." }
        if (-not (Test-SprintEntryUnchanged $main $entry)) { throw "Fingerabdruck weicht ab: Brief nach dem Schreiben geändert ($path)." }
        $data = Read-SprintBrief $path
        $new = @($add | Where-Object { @($data.files) -cnotcontains $_ })
        if (-not $new.Count) { throw "Alle Dateien stehen schon im Brief von $Paket; nichts geschrieben." }
        $tracked = @(& git -C $main -c core.quotepath=false ls-tree -r --name-only $base.Commit)
        if ($LASTEXITCODE -ne 0) { throw "git ls-tree $($base.Commit) fehlgeschlagen (Exit $LASTEXITCODE)." }
        # Ein bereites Paket hat seinen Brief schon und startet spaeter mit genau diesen Dateien: es zaehlt mit.
        foreach ($o in @($reg.pakete | Where-Object { $_ -and "$($_.paket)" -cne $Paket })) {
            if ($o.state -ne 'bereit' -and -not (Test-SprintEntryOpen $main $o $Prepared $base.Commit)) { continue }
            $oPath = Join-Path $main $o.brief
            if (-not [System.IO.File]::Exists($oPath)) { continue }
            if (-not (Test-SprintBrief $oPath)) {
                throw "Brief von Paket $($o.paket) ($($o.state)) von Hand geändert oder unlesbar: $oPath. Seine Dateien sind nicht prüfbar; nichts geschrieben. Ein bereites Paket neu schreiben (sprint_brief.ps1 -Paket $($o.paket)) oder schliessen (sprint_slot.ps1 -Fertig -Paket $($o.paket))."
            }
            $oFiles = @((Read-SprintBrief $oPath).files)
            foreach ($n in $new) {
                $hit = Get-SprintFileClash $n $oFiles $tracked
                if ($hit) { throw "$n gehört schon dem offenen Paket $($o.paket) (Muster $hit); nichts geschrieben." }
            }
        }
        $briefBytes = [System.IO.File]::ReadAllBytes($path)
        try {
            $all = @(@($data.files) + $new)
            $data.files = $all
            $data.protected_files = @($all | Where-Object { $_ -notmatch '[*?]' -and (Test-ProtectedPath $_ $def) })
            Write-SprintBrief $path $data
            $entry | Add-Member -NotePropertyName brief_sha256 -NotePropertyValue (Get-SprintFileSha256 $path) -Force
            Write-SprintRegister $main $reg
        } catch {
            [System.IO.File]::WriteAllBytes($path, $briefBytes)
            throw
        }
        return [pscustomobject]@{ Path = $path; New = $new; Sprint = $lead.sprint; Lead = $lead.id }
    })
}

# Freie Plaetze fuellen: nur Vorschlag, aendert nichts und startet nie eine Session.
function Get-SprintProposal {
    param([string]$MainRoot, [string]$SessionId, [string]$ProcessFile)
    $main = Get-SprintMainRoot $MainRoot
    $def = if ($ProcessFile) { Get-ProcessDef $ProcessFile } else { Get-ProcessDef }
    $lead = Get-SprintLeadFor $main $SessionId
    $max = Get-SprintMax $def
    $reg = Read-SprintRegister $main $lead.sprint
    $busy = @(Get-SprintBusyAll $main)
    $free = [math]::Max(0, $max - $busy.Count)
    # Aelteste zuerst, ordinal und stabil (Sort-Object ordnet kulturabhaengig, .claude/rules/powershell.md).
    $ready = [object[]]@($reg.pakete | Where-Object { $_.state -eq 'bereit' })
    $keys = [string[]]@(for ($i = 0; $i -lt $ready.Count; $i++) { '{0}|{1:D6}' -f $ready[$i].bereit_at, $i })
    [System.Array]::Sort($keys, $ready, [System.StringComparer]::Ordinal)
    return [pscustomobject]@{ Max = $max; Busy = $busy; Free = $free; Next = @($ready | Select-Object -First $free); Waiting = [math]::Max(0, $ready.Count - $free) }
}
