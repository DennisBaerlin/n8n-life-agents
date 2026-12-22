#Requires -Version 7.6
# sprint_evidence.ps1 -- Belege der Pruefungen eines Arbeitspakets, abgelegter Plan, Freigabe des Owners, Pruefung vor dem
# Einspielen und Bericht. Dot-sourcen. Bedienung: scripts/dev/sprint_way.ps1, sprint_evidence.ps1, sprint_approval.ps1,
# sprint_report.ps1, sprint_merge_check.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
#
# Alles liegt im Haupt-Checkout (gitignored ueber .claude/*), gelesen wird immer von dort, gleich von wo der Aufruf kommt:
#   .claude/plans/<sprint>/plan-<paket>.md                  neueste abgelegte Fassung des Plans  comment-lint: ok Ablage-Pfad, kein Plan-Verweis
#   .claude/sprint/belege/<sprint>/<paket>/
#     plan-fassung-<sha12>.md                               jede abgelegte Fassung, unveraenderlich, Name = Fingerabdruck
#     <pruefung>-<commit>.json (+ .md)                      Beleg einer Code-Pruefung fuer den Bereich von..bis (bis = Dateiname)
#     plan-<sha12>-<runde>.json (+ .md)                     Beleg der Pruefung Plan fuer eine abgelegte Fassung
#     freigabe-<sha12>.json                                 Ja des Owners zu genau dieser Fassung
#     deferred-<stand12>-<nr>.json                          Meldung <nr> des Belegs code <stand12> auf der Liste (nur die Leitung)
#     request-<kopf12>.md                                   Text der Anfrage nach main mit den Eintraegen auf der Liste (sprint_merge.ps1)
#     repro.json                                            Nachstellung eines Fehler-Pakets (Brief mit cause: bug), der neueste Satz zaehlt
#     testrun-<stand12>-<n>.json                            Beleg "Fall gelaufen": Lauf am Stand, Ende, Inhalt (Blob) je genannter Testdatei
# Ein Beleg gilt fuer genau einen Stand (wie ein Pruefstempel je Commit): Belege einer Code-Pruefung bilden eine Kette von
# start.commit des Briefs bis zum Kopf; aendert ein Commit danach Dateien dieser Pruefung, fehlt der Beleg fuer den neuen Stand.
# Die Session startet die Skripte, die hier schreiben; ob eine Pruefung wirklich lief, sieht kein Skript, geprueft werden nur Stand
# und Zahlen ihres Ergebnis-Texts. Offene Funde wandern die Kette entlang: Ein Folge-Beleg traegt sie weiter, bis sein Ergebnis-Text
# sie mit Erledigt: <Zahl> als behoben nennt oder eine Meldung sie mit '-> begruendet aus Vorrunde <stand12>/<nr>: <Grund>' ablehnt (Text der Zeile wie in der Meldung dort; Kopfzeile
# Abgelehnt aus Vorrunde: <Zahl>, eigene Zahl, weder in Funde noch in Abgelehnt); vergisst er beides, bleiben sie offen und die Pruefung vor dem
# Einspielen lehnt ab. Die Schranke sieht bei einem Verweis nur, dass Stand, Nummer und ein Grund dastehen und die Nummer ein offener Fund der
# Kette ist, nicht ob der Grund stimmt (wie beim '-> begruendet:' der ersten Runde). Ebenso ist Erledigt ohne Verweise nur eine Zahl: Dass
# eine '-> behoben'-Zeile einen offenen Fund trifft, prueft kein Skript; Obergrenze sind die offenen Funde, und mit Verweisen im selben
# Ergebnis-Text muss die Zahl der behoben-Zeilen zu Erledigt passen.

. (Join-Path $PSScriptRoot 'sprint_start.ps1')
. (Join-Path $PSScriptRoot 'sprint_way.ps1')
. (Join-Path $PSScriptRoot 'backlog.ps1')   # Get-BacklogFile, Read-BacklogEntries: Eintraege auf der Liste
. (Join-Path $PSScriptRoot 'github_public.ps1')   # Invoke-GitHubPublic: Lauf bei GitHub ohne Anmeldung (Fall gelaufen)

# Pruefungen, die nur die Beleg-Form kennen (noch kein Schritt in way.evidence verlangt sie). recherche: Ob ein Plan neue Technik
# bringt, erkennt kein Datei-Muster; ein when in way.evidence wuerde den Beleg immer oder nie verlangen.
$SprintFormOnlyChecks = @('bezahlt', 'recherche')

# --- git ---

# Ausgabe ohne stderr; scheitert git, nennt der Fehler die ersten Zeilen von stderr (die Ursache, etwa eine Sperr-Datei).
function Invoke-SprintGit([string]$Dir, [string[]]$GitArgs) {
    $all = @(& git -C $Dir -c core.quotepath=false @GitArgs 2>&1)
    $code = $LASTEXITCODE
    $out = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
    if ($code -ne 0) {
        $why = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | Select-Object -First 2 | ForEach-Object { "$_".Trim() }) -join ' | '
        throw "git $($GitArgs -join ' ') fehlgeschlagen (Exit $code)$(if ($why) { ": $why" } else { '.' })"
    }
    return $out
}

function Test-SprintAncestor([string]$Dir, [string]$Old, [string]$New) {
    & git -C $Dir merge-base --is-ancestor $Old $New 2>$null
    if ($LASTEXITCODE -eq 0) { return $true }; if ($LASTEXITCODE -eq 1) { return $false }; throw "git merge-base --is-ancestor $Old $New fehlgeschlagen (Exit $LASTEXITCODE)."
}

# --no-renames: Eine Umbenennung zaehlt als geloeschter alter und neuer Pfad, beide muessen im Brief stehen.
function Get-SprintChanged([string]$Dir, [string]$From, [string]$To) {
    $z = @(((Invoke-SprintGit $Dir @('diff', '--name-status', '-z', '--no-renames', $From, $To)) -join "`n") -split "`0" | Where-Object { $_ -ne '' })
    return @(for ($i = 0; $i + 1 -lt $z.Count; $i += 2) { [pscustomobject]@{ Status = $z[$i].Substring(0, 1); Path = $z[$i + 1] } })
}

# Ein Beleg kann auf einen Commit zeigen, den git nicht mehr kennt (Zweig neu geschrieben, alte Commits aufgeraeumt): zaehlt nicht.
function Test-SprintCommit([string]$Dir, [string]$Commit) { & git -C $Dir cat-file -e "$Commit^{commit}" 2>$null; return ($LASTEXITCODE -eq 0) }

function Get-SprintDistance([string]$Dir, [string]$Commit) { return [int]("$(Invoke-SprintGit $Dir @('rev-list', '--count', $Commit))".Trim()) }

# Kopf von main, gegen den eine Anfrage geprueft wird: origin/main (den Stand bei GitHub, scripts/dev/sprint_merge.ps1 holt ihn vorher),
# ohne Remote der lokale main. Rueckgabe @{ Ref; Head }; Head '' ohne beide.
function Get-SprintMainHead([string]$Dir) {
    foreach ($ref in 'refs/remotes/origin/main', 'refs/heads/main') {
        $h = "$(& git -C $Dir rev-parse --verify --quiet "$ref^{commit}" 2>$null)".Trim(); if ($LASTEXITCODE -eq 0 -and $h -match '^[0-9a-f]{40}$') { return [pscustomobject]@{ Ref = $ref; Head = $h } }
    }
    return [pscustomobject]@{ Ref = ''; Head = '' }
}

# --- Paket, Plan, Belege ---

function Get-SprintPlanPath([string]$Main, [string]$Sprint, [string]$Paket) { return (Join-Path $Main ".claude\plans\$Sprint\plan-$Paket.md") }
function Get-SprintMainDef([string]$Main) { return (Get-ProcessDef (Join-Path $Main 'config\process.json')) }

# Paket aus dem Register des Haupt-Checkouts samt Zustand des Briefs. -Strict wirft, wenn der Brief nicht als Grundlage taugt.
function Get-SprintPackage([string]$MainRoot, [string]$Sprint, [string]$Paket, [switch]$Strict) {
    if ($Sprint -cnotmatch '^s[0-9]{1,3}\z') { throw "Sprint '$Sprint' ungueltig (erwartet s<Zahl>)." }
    if ($Paket -cnotmatch '^[a-z0-9][a-z0-9-]{0,11}\z') { throw "Paket '$Paket' ungueltig." }
    $main = Get-SprintMainRoot $MainRoot
    $entry = Get-SprintEntry (Read-SprintRegister $main $Sprint) $Paket
    if (-not $entry) { throw "Paket $Paket steht nicht im Register von $Sprint." }
    $path = Join-Path $main $entry.brief
    $form = Test-SprintBrief $path
    $same = $form -and (Test-SprintEntryUnchanged $main $entry)
    $brief = if ($form) { Read-SprintBrief $path } else { $null }
    if ($Strict) {
        if (-not $form) { throw "Brief von Hand geändert oder unlesbar: $path." }
        if (-not $same) { throw "Fingerabdruck des Briefs weicht vom Register ab: $path." }
        if (-not $brief.start) { throw "Brief ohne Abzweig (Paket $Paket noch nicht belegt)." }
    }
    return [pscustomobject]@{ Main = $main; Sprint = $Sprint; Paket = $Paket; Entry = $entry; BriefPath = $path; BriefForm = $form; BriefSame = $same; Brief = $brief
        Dir = (Get-SprintEvidenceDir $main $Sprint $Paket); PlanPath = (Get-SprintPlanPath $main $Sprint $Paket)
    }
}

function Get-SprintSha256Text([string]$Text) { return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($SprintUtf8.GetBytes($Text))).ToLowerInvariant() }

# Abgelegte Fassungen; eine Datei, deren Inhalt nicht zu ihrem Namen passt, zaehlt nicht.
function Get-SprintPlanVersions($Pk) {
    if (-not [System.IO.Directory]::Exists($Pk.Dir)) { return @() }
    return @(foreach ($f in [System.IO.Directory]::GetFiles($Pk.Dir, 'plan-fassung-*.md')) {
            $sha = Get-SprintFileSha256 $f; if ([System.IO.Path]::GetFileName($f) -ceq "plan-fassung-$($sha.Substring(0, 12)).md") { [pscustomobject]@{ Sha = $sha; Path = $f } } })
}

# Neueste abgelegte Fassung: Fingerabdruck von plan-<paket>.md, nicht die Uhrzeit einer Datei.
function Get-SprintCurrentPlan($Pk, $Def) {
    if (-not [System.IO.File]::Exists($Pk.PlanPath)) { return $null }
    $sha = Get-SprintFileSha256 $Pk.PlanPath
    $filed = [bool]@(Get-SprintPlanVersions $Pk | Where-Object { $_.Sha -ceq $sha }).Count
    $lines = Get-SprintPlanLines (Read-SprintText $Pk.PlanPath) $Def
    return [pscustomobject]@{ Sha = $sha; Filed = $filed; Lines = $lines; CardByLines = [bool]@($lines.Values | Where-Object { -not (Test-SprintPlanLineNone "$_") }).Count }
}

function Get-SprintEvidenceList($Pk, [string]$Pattern) {
    if (-not [System.IO.Directory]::Exists($Pk.Dir)) { return @() }
    return @(foreach ($f in [System.IO.Directory]::GetFiles($Pk.Dir, '*.json')) { if ([System.IO.Path]::GetFileName($f) -cmatch $Pattern) { Read-SprintJson $f } })
}

function Get-SprintCodeEvidence($Pk, [string]$Check) { return @(Get-SprintEvidenceList $Pk "^$([regex]::Escape($Check))-[0-9a-f]{40}\.json\z") }
function Get-SprintPlanEvidence($Pk) { return @(Get-SprintEvidenceList $Pk '^plan-[0-9a-f]{12}-[0-9]+\.json\z') }

# Plan ablegen: neueste Fassung neben den Brief, jede Fassung unveraenderlich in den Beleg-Ordner. Zeilenenden auf LF, damit der
# Fingerabdruck nicht am Editor haengt.
function Save-SprintPlan([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$PlanFile) {
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket -Strict
    $def = Get-SprintMainDef $pk.Main
    if (-not $PlanFile -or -not [System.IO.File]::Exists($PlanFile)) { throw "Plan-Datei fehlt: $PlanFile" }
    $text = [System.IO.File]::ReadAllText($PlanFile, $SprintUtf8).Replace("`r`n", "`n")
    $missing = @(Get-SprintPlanMissing $text $def | ForEach-Object { "${_}:" })
    if ($missing.Count) { throw "Plan ohne Zeile $($missing -join ' und '): nichts abgelegt. Jeder Plan nennt sie, auch ein kleiner in wenigen Sätzen; Kosten und Abweichung auch mit ""keine""." }
    $sha = Get-SprintSha256Text $text
    Use-SprintLock $pk.Main {
        $ver = Join-Path $pk.Dir "plan-fassung-$($sha.Substring(0, 12)).md"
        if (-not [System.IO.File]::Exists($ver)) { Write-SprintFile $ver $text }
        Write-SprintFile $pk.PlanPath $text
    }
    return [pscustomobject]@{ Sha = $sha; Path = $pk.PlanPath; Lines = (Get-SprintPlanLines $text $def) }
}

# Ergebnis-Text einer Pruefung: je genau eine Zeile Stand:, Funde:, Abgelehnt:; hoechstens eine Zeile Erledigt: (offene Funde des
# Belegs davor, die dieser Lauf als behoben gesehen hat; fehlt sie, 0) und hoechstens eine Zeile "Abgelehnt aus Vorrunde:" (offene Funde
# einer frueheren Runde, die dieser Lauf je mit Verweis und Grund ablehnt; fehlt sie, 0).
function Read-SprintCheckReport([string]$File) {
    if (-not $File -or -not [System.IO.File]::Exists($File)) { throw "Ergebnis-Text fehlt: $File" }
    $text = [System.IO.File]::ReadAllText($File, $SprintUtf8).Replace("`r`n", "`n")
    $get = {
        param($Key, $Rx, $Default)
        $m = @([regex]::Matches($text, "(?m)^${Key}:[ \t]*(\S+)[ \t]*$"))
        if ($null -ne $Default -and -not $m.Count) { return $Default }
        if ($m.Count -ne 1) { throw "Ergebnis-Text braucht genau eine Zeile ""${Key}: ..."" (gefunden: $($m.Count)); kein Beleg." }
        $v = $m[0].Groups[1].Value
        if ($v -cnotmatch $Rx) { throw "Zeile ${Key}: '$v' ungueltig; kein Beleg." }
        return $v
    }
    $stand = (& $get 'Stand' '^[0-9a-fA-F]{12,64}$').ToLowerInvariant(); $funde = [int](& $get 'Funde' '^[0-9]{1,4}$'); $abg = [int](& $get 'Abgelehnt' '^[0-9]{1,4}$')
    $done = [int](& $get 'Erledigt' '^[0-9]{1,4}$' '0'); $prior = [int](& $get 'Abgelehnt aus Vorrunde' '^[0-9]{1,4}$' '0')
    if ($abg -gt $funde) { throw "Abgelehnt ($abg) groesser als Funde ($funde); kein Beleg." }
    return [pscustomobject]@{ Stand = $stand; Funde = $funde; Abgelehnt = $abg; Erledigt = $done; RejectedPrior = $prior; Text = $text; Sha = (Get-SprintSha256Text $text) }
}

# Meldungs-Zeilen unter "Meldungen:" (Form: Abschnitt Ergebnis der Pruef-Skills, Mechanik im Kopf von scripts/dev/review_form_check.ps1).
# $Lines: alle Zeilen, $From: Index der Zeile nach "Meldungen:". -> Findings (No, Line, Text = Zeile ohne Endung, State open|rejected|done,
# End = Endung ab dem Zustandswort), Fails (Formfehler als Satz), None ("Keine Meldung." steht da).
$SprintFindingArrow = '(?:->|→)'
$SprintFindingTrailers = '^(Nicht geprüft|Geprüft|Trifft nicht zu|Nicht gelesen|Für den Weg|Nicht gefunden):'
$SprintFindingStateWord = '(?i)^(behoben|begr(ü|ue)ndet|wahl|erledigt|abgelehnt|offen)\s*:?\s*\.?$'
# Zitat-Spannen: '...', "...", `...` und deutsche Anfuehrung; die typografischen Zeichen ueber Codes, im Literal beendeten sie den String.
$SprintFindingQuoteSpan = "'[^']*'|" + '"[^"]*"|`[^`]*`|' + [char]0x201E + "[^$([string][char]0x201C + [char]0x201D)]*[$([string][char]0x201C + [char]0x201D)]"
function Read-SprintFindingLines([string[]]$Lines, [int]$From, [string]$Check) {
    $out = [pscustomobject]@{ Findings = [System.Collections.Generic.List[object]]::new(); Fails = [System.Collections.Generic.List[string]]::new(); None = $false }
    $closed = $false
    $add = { param($L, $No, $State, $Start, $EndAt, $Ref = '', $PrevNo = 0) $out.Findings.Add([pscustomobject]@{ No = $No; Line = $L; State = $State
                Text = $(if ($Start -ge 0) { $L.Substring(0, $Start).TrimEnd() } else { $L.TrimEnd() }); End = $(if ($Start -ge 0) { $L.Substring($EndAt) } else { '' })
                Ref = $Ref; PrevNo = $PrevNo }) }
    for ($i = $From; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]; $no = $i + 1
        if (-not $l.Trim()) { continue }
        if ($l -cmatch $SprintFindingTrailers) { $closed = $true; continue }
        if ($closed) { $out.Fails.Add("Zeile ${no}: steht nach dem Schluss (Zeilen wie 'Nicht geprüft:'); jede Meldung gehört über den Schluss, jede Schluss-Zeile steht in einer Zeile."); continue }
        if ($l -cmatch '^Keine Meldung\.\s*$') { $out.None = $true; continue }
        if ($l -notmatch '^- ') { $out.Fails.Add("Zeile ${no}: gehört zu keiner Meldung; unter 'Meldungen:' steht je Meldung eine Zeile '- ...' (keine Gruppen-Überschrift, kein Umbruch)."); continue }
        # Zitate gleich lang unkenntlich machen: Ein Pfeil in Anfuehrungszeichen oder Backticks ist Text, die Stellen bleiben gleich.
        $masked = [regex]::Replace($l, $SprintFindingQuoteSpan, { param($q) '_' * $q.Value.Length })
        $m = [regex]::Match($masked, "(?<=\s)($SprintFindingArrow)\s*(behoben\s*$|begr(ü|ue)ndet:\s*\S.*$|begr(?:ü|ue)ndet aus Vorrunde [0-9a-f]{12}/[1-9][0-9]{0,2}:\s*\S.*$|Wahl:\s*\S.*$)")
        if (-not $m.Success) {
            $last = [regex]::Match($masked, "(?<=\s)$SprintFindingArrow(?!.*$SprintFindingArrow)\s*(.*)$")
            $tail = if ($last.Success) { $l.Substring($last.Groups[1].Index).Trim() } else { '' }
            if ($tail -match $SprintFindingStateWord -or $tail -match '(?i)^(behoben|begr(ü|ue)ndet)\b') {
                $out.Fails.Add("Zeile ${no}: Endung '$tail' gibt es nicht; erlaubt sind keine (offen), '-> begründet: <Grund>', '-> behoben' (Folge-Lauf), '-> begründet aus Vorrunde <stand12>/<nr>: <Grund>' (Folge-Lauf, je Zeile genau ein offener Fund einer früheren Runde mit eigenem Grund) und bei sicht '-> Wahl: <Empfehlung>'.")
            }
            & $add $l $no 'open' -1; continue
        }
        $start = $m.Groups[1].Index; $endAt = $m.Groups[2].Index
        $end = $l.Substring($endAt)
        if ($end -cmatch '^behoben') {
            if ($Check -ceq 'plan') { $out.Fails.Add("Zeile ${no}: '-> behoben' gibt es bei plan nicht; die nächste Runde prüft die neue Fassung und meldet neu."); & $add $l $no 'open' $start $endAt }
            else { & $add $l $no 'done' $start $endAt }
        }
        elseif ($end -cmatch '^begr(ü|ue)ndet aus Vorrunde ') {
            if ($Check -ceq 'plan') { $out.Fails.Add("Zeile ${no}: '-> begründet aus Vorrunde' gibt es bei plan nicht; die nächste Runde prüft die neue Fassung und meldet neu."); & $add $l $no 'open' $start $endAt }
            else {
                $ref = [regex]::Match($end, '^begr(?:ü|ue)ndet aus Vorrunde ([0-9a-f]{12})/([1-9][0-9]{0,2}):')
                & $add $l $no 'rejectedprev' $start $endAt $ref.Groups[1].Value ([int]$ref.Groups[2].Value)
            }
        }
        elseif ($end -cmatch '^begr') { & $add $l $no 'rejected' $start $endAt }
        elseif ($Check -ceq 'sicht') { & $add $l $no 'open' $start $endAt }
        else { $out.Fails.Add("Zeile ${no}: '-> Wahl:' gibt es nur bei sicht; sonst keine Endung (offen) oder '-> begründet: <Grund>'."); & $add $l $no 'open' $start $endAt }
    }
    return $out
}

# Meldungen eines abgelegten Ergebnis-Texts (Text des Belegs, Datei <check>-<bis>.md); ohne Zeile "Meldungen:" keine.
function Get-SprintReportFindings([string]$Text, [string]$Check) {
    $lines = @($Text -split '\r?\n')
    $at = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^Meldungen:\s*$') { $i } })
    if ($at.Count -ne 1) { return @() }
    return @((Read-SprintFindingLines $lines ($at[0] + 1) $Check).Findings)
}

# Erreichte Punkte einer Code-Kette: start.commit, dann jeder Beleg, dessen von schon erreicht ist (mit $Head: und dessen bis Vorfahre
# von $Head ist). -> geordnet Commit -> Beleg ($null fuer start.commit).
function Get-SprintChainReach([string]$Main, [string]$Start, [string]$Head, [object[]]$Belege) {
    $usable = @($Belege | Where-Object { $_ -and (Test-SprintCommit $Main $_.von) -and (Test-SprintCommit $Main $_.bis) -and (-not $Head -or (Test-SprintAncestor $Main $_.bis $Head)) })
    $reach = [ordered]@{ $Start = $null }
    do { $more = $false; foreach ($b in $usable) { if ($reach.Contains($b.von) -and -not $reach.Contains($b.bis)) { $reach[$b.bis] = $b; $more = $true } } } while ($more)
    return $reach
}

# Kette einer Code-Pruefung bis $Head (Get-SprintChainReach). Ende = der erreichte Punkt am naechsten zum Kopf; ohne Beleg start.commit.
function Get-SprintChainEnd([string]$Main, [string]$Start, [string]$Head, [object[]]$Belege) {
    $reach = Get-SprintChainReach $Main $Start $Head $Belege
    $end = $Start; $best = -1
    foreach ($c in $reach.Keys) { $d = Get-SprintDistance $Main $c; if ($d -gt $best) { $best = $d; $end = $c } }
    return [pscustomobject]@{ Commit = $end; Beleg = $reach[$end] }
}

# Beleg schreiben. Code-Pruefung: Stand = sauberer Kopf des Arbeitsordners $RepoDir. Pruefung Plan: Stand = eine abgelegte Fassung.
function Write-SprintEvidence {
    param([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$Check, [string]$ReportFile, [string]$RepoDir)
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket -Strict
    $def = Get-SprintMainDef $pk.Main
    $known = @(@((Get-SprintWayDef $def).evidence | ForEach-Object { "$($_.check)" }) + $SprintFormOnlyChecks)
    if ($Check -cnotin $known) { throw "Pruefung '$Check' unbekannt; erlaubt: $($known -join ', ')." }
    $rep = Read-SprintCheckReport $ReportFile
    $common = [ordered]@{ version = 1; sprint = $Sprint; paket = $Paket; check = $Check }
    if ($Check -ceq $SprintPlanCheck) {
        if ($rep.RejectedPrior) { throw "'Abgelehnt aus Vorrunde' gibt es bei plan nicht: Jede Runde prüft die neue Fassung und meldet neu; kein Beleg." }
        $ver = @(Get-SprintPlanVersions $pk | Where-Object { $_.Sha.StartsWith($rep.Stand) })
        if ($ver.Count -ne 1) { throw "Stand $($rep.Stand) nennt keine abgelegte Fassung des Plans (scripts/dev/sprint_way.ps1 -Plan); kein Beleg." }
        return (Use-SprintLock $pk.Main {
            $runde = @(Get-SprintPlanEvidence $pk).Count + 1
            $name = "plan-$($ver[0].Sha.Substring(0, 12))-$runde"
            $obj = $common + [ordered]@{ plan_sha256 = $ver[0].Sha; runde = $runde; funde = $rep.Funde; abgelehnt = $rep.Abgelehnt; offen = $rep.Funde - $rep.Abgelehnt; bericht_sha256 = $rep.Sha; geschrieben = (Get-SprintNow) }
            Write-SprintFile (Join-Path $pk.Dir "$name.md") $rep.Text
            Write-SprintJson (Join-Path $pk.Dir "$name.json") $obj
            [pscustomobject]$obj
        })
    }
    if (-not $RepoDir) { throw 'Arbeitsordner fehlt.' }
    $top = "$(Invoke-SprintGit $RepoDir @('rev-parse', '--show-toplevel'))".Trim()
    if (@(Invoke-SprintGit $top @('status', '--porcelain')).Count) { throw "Arbeitsordner nicht sauber ($top): erst committen, dann pruefen; kein Beleg." }
    $head = "$(Invoke-SprintGit $top @('rev-parse', 'HEAD'))".Trim()
    if (-not $head.StartsWith($rep.Stand)) { throw "Stand $($rep.Stand) ist nicht der Kopf des Arbeitsordners ($($head.Substring(0, 12))); kein Beleg." }
    $start = "$($pk.Brief.start.commit)"
    if (-not (Test-SprintAncestor $pk.Main $start $head)) { throw "Abzweig $($start.Substring(0, 12)) des Briefs ist kein Vorfahre von $($head.Substring(0, 12)); kein Beleg." }
    return (Use-SprintLock $pk.Main {
        $list = @(Get-SprintCodeEvidence $pk $Check)
        $same = @($list | Where-Object { $_.bis -ceq $head })[0]
        # Ein zweiter Lauf am selben Stand ersetzt den Beleg nur ohne weniger Funde: Ein Pruef-Agent antwortet nicht jedes Mal gleich,
        # und Funde verschwinden nur durch Ablehnen mit Grund oder einen Commit.
        # Neue Verweise auf Funde einer Vorrunde ersetzen nur Funde, die der Lauf davor schon als abgelehnt fuehrte (dieselbe Sache, jetzt am
        # richtigen Ort); ein offener Fund des Laufs davor verschwindet dadurch nicht. Weniger Verweise als im Lauf davor sind erlaubt: Die
        # Funde sind dann wieder offen (offen steigt).
        $converted = if ($same) { [Math]::Min([Math]::Max(0, $rep.RejectedPrior - [int]$same.rejected_prior), [int]$same.abgelehnt) } else { 0 }
        if ($same -and ($rep.Funde + $converted) -lt [int]$same.funde) {
            throw "Am Stand $($head.Substring(0, 12)) meldete der Lauf davor $($same.funde) Funde ($([int]$same.abgelehnt) abgelehnt), dieser $($rep.Funde) (dazu $converted vorher abgelehnte, jetzt als Verweis auf eine Vorrunde): Funde verschwinden nicht durch einen zweiten Lauf. Am selben Stand Funde: $($same.funde) mit Abgelehnt: <Zahl> und Grund je Fund belegen (nur ein schon abgelehnter Fund wird zum Verweis '-> begründet aus Vorrunde <stand12>/<nr>: <Grund>'), oder beheben, committen und neu pruefen; kein Beleg."
        }
        $von = if ($same) { $same.von } else { (Get-SprintChainEnd $pk.Main $start $head $list).Commit }
        $prev = if ($von -cne $start) { @($list | Where-Object { $_.bis -ceq $von })[0] }
        $carried = if ($prev) { [int]$prev.offen } else { 0 }
        if ($rep.Erledigt -gt $carried) { throw "Erledigt ($($rep.Erledigt)) groesser als die offenen Funde des Belegs davor ($carried); kein Beleg." }
        $listed = if ($Check -ceq $SprintDeferCheck) { @((Get-SprintListed $pk $start $head).Live) } else { @() }
        $before = @($listed | Where-Object { "$($_.stand)" -cne $head }).Count
        $refs = @()
        if ($rep.RejectedPrior -or $rep.Text -match '(?m)^- .*begr(ü|ue)ndet aus Vorrunde ') {
            $lines = @(Get-SprintReportFindings $rep.Text $Check)
            $refs = @($lines | Where-Object { $_.State -eq 'rejectedprev' })
            if ($refs.Count -ne $rep.RejectedPrior) {
                throw "Abgelehnt aus Vorrunde: $($rep.RejectedPrior) im Kopf, aber $($refs.Count) Meldungen mit '-> begründet aus Vorrunde <stand12>/<nr>: <Grund>' (je Meldung genau ein Verweis und ein eigener Grund, kein Sammel-Grund); kein Beleg."
            }
            $doneLines = @($lines | Where-Object { $_.State -eq 'done' }).Count
            if ($refs.Count -and $doneLines -ne $rep.Erledigt) {
                throw "Erledigt: $($rep.Erledigt) im Kopf, aber $doneLines Meldungen mit '-> behoben': Mit Verweisen auf eine Vorrunde nennt jede erledigte Meldung ihre Zeile, sonst lässt sich nicht prüfen, ob ein Verweis einen schon behobenen Fund trifft; kein Beleg."
            }
            $order = @((Get-SprintChainReach $pk.Main $start $head $list).Values | Where-Object { $_ -and "$($_.bis)" -cne $head })
            Assert-SprintPriorRejections $pk $Check $refs $order $listed @($lines | Where-Object { $_.State -eq 'done' })
            if ($rep.Erledigt + $rep.RejectedPrior -gt $carried - $before) {
                throw "Erledigt ($($rep.Erledigt)) und Abgelehnt aus Vorrunde ($($rep.RejectedPrior)) zusammen groesser als die offenen Funde des Belegs davor ohne die auf der Liste ($carried - $before); kein Beleg."
            }
        }
        if ($Check -ceq $SprintDeferCheck) {
            # Auf die Liste setzt nur die Leitung (Save-SprintDeferral); ein Fund dort ist weder behoben noch von der Session abgelehnt.
            $found = @(Get-SprintReportFindings $rep.Text $Check)
            if (@($found | Where-Object { $_.State -eq 'rejected' -and $_.End -match '^begr(ü|ue)ndet:\s*auf der Liste' }).Count) {
                throw "'-> begründet: auf der Liste' gibt es bei code nicht: Einen Fund außerhalb der Dateien des Briefs setzt nur die Leitung auf die Liste (sprint_evidence.ps1 -Defer); kein Beleg."
            }
            # $listed bis $head: Ein zweiter Lauf am selben Stand sieht auch die Eintraege zu diesem Stand.
            if ($rep.Erledigt -gt $carried - $before) { throw "Erledigt ($($rep.Erledigt)) groesser als die offenen Funde des Belegs davor ohne die auf der Liste ($carried - $before); kein Beleg." }
            $texts = @($listed | ForEach-Object { "$($_.finding_text)" })
            $hit = @($found | Where-Object { $_.State -ne 'open' -and $texts -ccontains $_.Text })
            if ($hit.Count) { throw "Zeile $($hit[0].No): Endung an einer Meldung, die auf der Liste steht; sie bleibt dort ohne Endung, bis die Leitung den Backlog-Eintrag löscht; kein Beleg." }
        }
        $obj = $common + [ordered]@{ von = $von; bis = $head; funde = $rep.Funde; abgelehnt = $rep.Abgelehnt; rejected_prior = $rep.RejectedPrior
            prior_refs = @($refs | ForEach-Object { "$($_.Ref)/$($_.PrevNo)" }); offen_vorher = $carried; erledigt = $rep.Erledigt
            offen = $carried - $rep.Erledigt - $rep.RejectedPrior + $rep.Funde - $rep.Abgelehnt; bericht_sha256 = $rep.Sha; geschrieben = (Get-SprintNow) }
        Write-SprintFile (Join-Path $pk.Dir "$Check-$head.md") $rep.Text
        Write-SprintJson (Join-Path $pk.Dir "$Check-$head.json") $obj
        [pscustomobject]$obj
    })
}

# Ja des Owners zur zuletzt abgelegten Fassung; -Plan nennt den Fingerabdruck, den der Owner gesehen hat (mindestens 12 Zeichen).
function Save-SprintApproval([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$Plan) {
    if ($Plan -cnotmatch '^[0-9a-f]{12,64}\z') { throw "-Plan '$Plan' ungueltig: Fingerabdruck des abgelegten Plans, mindestens 12 Zeichen." }
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket -Strict
    $def = Get-SprintMainDef $pk.Main
    $cur = Get-SprintCurrentPlan $pk $def
    if (-not $cur -or -not $cur.Filed) { throw "Kein abgelegter Plan für $Sprint-$Paket (scripts/dev/sprint_way.ps1 -Plan)." }
    if (-not $cur.Sha.StartsWith($Plan)) { throw "Der abgelegte Plan ist inzwischen eine andere Fassung ($($cur.Sha.Substring(0, 12))); nichts festgehalten." }
    $way = Get-SprintWay $def (Resolve-SprintBriefFiles $pk.Main $pk.Brief.start.commit @($pk.Brief.files))
    $gruende = @($way.RiskyKinds | ForEach-Object { "riskant: $_" }) + @($cur.Lines.GetEnumerator() | Where-Object { -not (Test-SprintPlanLineNone "$($_.Value)") } | ForEach-Object { "$($_.Key): $($_.Value)" })
    $obj = [ordered]@{ version = 1; sprint = $Sprint; paket = $Paket; plan_sha256 = $cur.Sha; gruende = @($gruende); geschrieben = (Get-SprintNow) }
    Use-SprintLock $pk.Main { Write-SprintJson (Join-Path $pk.Dir "freigabe-$($cur.Sha.Substring(0, 12)).json") $obj }
    return [pscustomobject]$obj
}

# Tagebuch-Zeile zu einer geschriebenen Datei, bevor der Aufrufer etwas ausgibt: Select-Object -First beendet ein Skript an der
# naechsten Ausgabezeile still. Rueckgabe: 0, oder 2 mit Meldung auf stderr ($Lost nennt, was schon steht). Der Aufrufer laedt
# scripts/lib/journal.ps1.
function Add-SprintJournalRow([string]$MainRoot, $Obj, [string]$Lost) {
    $row = $false; $why = ''
    try {
        $null = Add-JournalEvidence -Main (Get-SprintMainRoot $MainRoot) -Obj $Obj
        $row = $true
    } catch {
        $why = " $($_.Exception.Message)"
    } finally {
        # Auch bei Strg+C: finally laeuft dann ohne catch.
        if (-not $row) { [Console]::Error.WriteLine("$Lost, Tagebuch-Zeile fehlt.$why Nachtragen: .\scripts\dev\journal_add.ps1 -Nachtragen.") }
    }
    return $(if ($row) { 0 } else { 2 })
}

# --- Nachstellung und Fall gelaufen (Briefe ab Form 3: Feld cause, scripts/dev/sprint_brief.ps1 -Cause) ---
# Keine Pruefung mit Ergebnis-Text: nicht in way.evidence, keine Tagebuch-Zeile; gezeigt im Bericht, in der Anfrage und an den Punkten repro, testrun.
$SprintReproName = 'repro.json'; $SprintTestRunRx = '^testrun-[0-9a-f]{12}-[0-9]{1,4}\.json\z'; $SprintReproViaRx = '^über \S[^:]*: *\S'; $SprintReproNoneRx = '^nicht nachgestellt; neu lesen bei: *\S'
$SprintRunRedJobs = @('failure', 'cancelled', 'timed_out', 'action_required', 'startup_failure', 'stale') # macht einen Lauf rot; skipped steht mit Namen im Beleg

function Test-SprintBriefRule($Brief) { return [bool]($Brief -and $Brief.PSObject.Properties['cause'] -and [int]$Brief.version -ge 3) }
function Get-SprintTestRuns($Pk) { return @(Get-SprintEvidenceList $Pk $SprintTestRunRx) }
# Get-SprintCaseSuites <top> <datei> -> @{ Need = Suiten aus $Gates (scripts/dev/run_free_gates.ps1), '*' (irgendeine) oder 'db' (Job); Read = Dateien, aus denen
# das folgt }. Szenarien fahren jede Suite (Zwilling von Get-MockScenarioFile), eine Fall-Datei die Suiten mit ihr als CasesFile oder ohne CasesFile deren Treiber sie nennt
# (Teil zaehlt zur Haupt-Datei, Zwilling von Get-SuiteMainName), ein Treiber seine Suiten, tests/db nach Ordner und Filter von scripts/db_test.ps1 den Job db; Zwillinge, weil neue Ladezeilen kein Haken-Filter sieht.
function Get-SprintCaseSuites([string]$Top, [string]$File) { $caseAst = { param($caseRel) [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Top $caseRel), [ref]$null, [ref]$null) }; $caseAsg = { param($caseTree, $caseVar) $caseTree.Find({ param($a) $a -is [System.Management.Automation.Language.AssignmentStatementAst] -and "$($a.Left)" -ceq $caseVar }, $true).Right }
    $caseSrc = @('scripts/dev/run_free_gates.ps1'); $caseTab = try { (& $caseAsg (& $caseAst $caseSrc[0]) '$Gates').Find({ param($a) $a -is [System.Management.Automation.Language.HashtableAst] }, $true).SafeGetValue() } catch { $null }
    if (-not $caseTab) { throw "Suiten von free-gates nicht lesbar (`$Gates in $($caseSrc[0])); nichts festgehalten." }; $caseRows = @(foreach ($caseKey in $caseTab.Keys) { [pscustomobject]@{ Suite = "$caseKey"; Script = "$($caseTab[$caseKey].Script)" -replace '\\', '/'; Cases = "$($caseTab[$caseKey].Params.CasesFile)" -replace '\\', '/' } })
    if ($File -cmatch '^tests/mock_llm/scenarios(_[^/]+)?\.json\z') { return @{ Need = @('*'); Read = $caseSrc } }
    if ($File -cmatch '^(tests/agent/[^/]+/)(.+?_cases)(_[^/]+)?\.json\z') { $caseMain = "$($Matches[1])$($Matches[2]).json"; $caseNeed = @(foreach ($caseRow in $caseRows) {
                $caseNamed = if ($caseRow.Cases) { @($caseRow.Cases) } else { $caseSrc += $caseRow.Script; $casePath = Join-Path $Top $caseRow.Script; @(if ([System.IO.File]::Exists($casePath)) { [regex]::Matches((@([System.IO.File]::ReadAllLines($casePath) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"), 'tests[\\/]agent[\\/][\w*.\\/-]+\.json') | ForEach-Object { $_.Value -replace '\\', '/' } }) }
                if ($caseNamed.Count -and (Test-CiGlob $caseMain $caseNamed)) { $caseRow.Suite } }); return @{ Need = $caseNeed; Read = @($caseSrc | Select-Object -Unique) } }
    $caseNeed = @($caseRows | Where-Object { $_.Script -ceq $File } | ForEach-Object { $_.Suite }); if ($caseNeed.Count) { return @{ Need = $caseNeed; Read = $caseSrc } }
    $caseSrc += 'scripts/db_test.ps1'; $caseDb = & $caseAst $caseSrc[-1]; $caseDir = @((& $caseAsg $caseDb '$testDir').FindAll({ param($a) $a -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))[-1].Value -replace '\\', '/'
    $caseFilter = @($caseDb.ParamBlock.Parameters | Where-Object { "$($_.Name)" -ceq '$Filter' } | ForEach-Object { $_.DefaultValue.SafeGetValue() }); return @{ Need = @(if ($File.StartsWith("$caseDir/", [StringComparison]::Ordinal) -and @($caseFilter | Where-Object { (Split-Path $File -Leaf) -clike $_ }).Count) { 'db' }); Read = $caseSrc }
}

# Der Satz steht oeffentlich im Text der Anfrage: eine Zeile, ohne | (Trenner im Ablauf von sprint_merge.ps1), hoechstens 200 Zeichen.
function Save-SprintRepro([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$Text) {
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket -Strict
    if (-not (Test-SprintBriefRule $pk.Brief)) { throw "Brief von $Sprint-$Paket ist vor der Regel geschrieben (Form 2, ohne cause): Er verlangt keine Nachstellung; nichts festgehalten." }
    if ("$($pk.Brief.cause)" -cne 'bug') { throw "Paket $Paket ist laut Brief kein Fehler-Paket (cause: $($pk.Brief.cause)); nichts festgehalten." }
    $t = "$Text".Trim(); if (-not $t -or $t.Length -gt 200 -or $t -match '[\x00-\x1f\x7f|]') { throw '-Repro: ein Satz in einer Zeile, ohne |, höchstens 200 Zeichen; er steht öffentlich im Text der Anfrage. Nichts festgehalten.' }
    $form = if ($t -cmatch $SprintReproViaRx) { 'via' } elseif ($t -cmatch $SprintReproNoneRx) { 'none' }
    elseif ($t -cmatch '^nicht nachgestellt') { throw "-Repro nennt keinen Auslöser: 'nicht nachgestellt; neu lesen bei: <Auslöser>'. Nichts festgehalten." }
    else { throw "-Repro passt in keine der zwei Formen: 'über <Eingang>: <Fall>' oder 'nicht nachgestellt; neu lesen bei: <Auslöser>'. Nichts festgehalten." }
    $obj = [ordered]@{ version = 1; sprint = $Sprint; paket = $Paket; form = $form; text = $t; geschrieben = (Get-SprintNow) }
    Use-SprintLock $pk.Main { Write-SprintJson (Join-Path $pk.Dir $SprintReproName) $obj }; return [pscustomobject]$obj
}

# Beleg "Fall gelaufen" zu Testdateien der Art test-case, auch ein roter (rot vor gruen der Nachstellung). -Run startet das Skript im sauberen
# Arbeitsordner, erst wenn der Hook des Owner-Fensters den Befehl samt RunArgs erlaubt (-HookPath nur fuer den Test). -GitHubRun liest Lauf und Jobs
# ohne Anmeldung; Ablaeufe im Zweig unveraendert, sonst braechte der Zweig seinen eigenen Beweis mit. Fuhr kein gruener oder roter Job die Suiten jeder
# Datei (Get-SprintCaseSuites; abgebrochen zaehlt nicht), wird abgelehnt statt rot festgehalten: Ein roter Beleg zaehlte fuer rot vor gruen.
function Save-SprintTestRun {
    param([string]$MainRoot, [string]$Sprint, [string]$Paket, [string[]]$TestFiles, [string]$RepoDir, [string]$Run, [string[]]$RunArgs,
        [string]$GitHubRun, [string]$HookPath, [scriptblock]$Rest, [string]$Slug)
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket -Strict; $def = Get-SprintMainDef $pk.Main
    $files = @($TestFiles | ForEach-Object { "$_" -split ',' } | ForEach-Object { ConvertTo-SprintRepoPath $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    if (-not $files.Count) { throw '-TestFile fehlt: je neue oder geänderte Testdatei ihr Pfad im Repo (Komma-Liste).' }
    if ([bool]$Run -eq [bool]$GitHubRun) { throw 'Genau einer der Wege: -Run <skript.ps1> [-RunArgs ...] (startet den Lauf hier) oder -GitHubRun <id> (liest einen Lauf bei GitHub ab). Ein Lauf ohne sie hinterlässt keinen Beleg.' }
    $kind = @((Get-SprintWayDef $def).kinds | Where-Object { "$($_.name)" -ceq $SprintTestCaseKind })[0]; $notCase = @($files | Where-Object { -not $kind -or -not (Test-SprintKind $kind $_ $false $def) })
    if ($notCase.Count) { throw "Keine Fall-Datei (Art $SprintTestCaseKind, config/process.json): $($notCase -join ', '); nichts festgehalten." }
    if (-not $RepoDir) { throw 'Arbeitsordner fehlt.' }; $top = "$(Invoke-SprintGit $RepoDir @('rev-parse', '--show-toplevel'))".Trim()
    $head = "$(Invoke-SprintGit $top @('rev-parse', 'HEAD'))".Trim(); $start = "$($pk.Brief.start.commit)"; $obj = [ordered]@{ version = 1; sprint = $Sprint; paket = $Paket }
    if (-not (Test-SprintAncestor $top $start $head)) { throw "Abzweig $($start.Substring(0, 12)) des Briefs ist kein Vorfahre von $($head.Substring(0, 12)); nichts festgehalten." }
    if ($Run) {
        if (@(Invoke-SprintGit $top @('status', '--porcelain')).Count) { throw "Arbeitsordner nicht sauber ($top): erst committen, dann laufen lassen; nichts gestartet." }
        $stand = $head; $rel = ConvertTo-SprintRepoPath $Run; $script = Join-Path $top $rel
        if ($rel -notmatch '\.ps1\z' -or $rel -match '(^|/)\.\.(/|$)' -or -not [System.IO.File]::Exists($script)) { throw "-Run '$Run': ein .ps1-Skript im Arbeitsordner, Pfad ab der Wurzel des Repos; nichts gestartet." }
    } else {
        if ($GitHubRun -cnotmatch '^[1-9][0-9]{0,19}\z') { throw "-GitHubRun '$GitHubRun': die Nummer des Laufs bei GitHub (actions/runs/<id>)." }
        $r = Invoke-GitHubPublic "actions/runs/$GitHubRun" -Slug $Slug -Rest $Rest
        if (-not $r.Ok) { throw "Lauf $GitHubRun bei GitHub nicht lesbar ($($r.Reason)); nichts festgehalten." }
        $stand = "$($r.Data.head_sha)"
        if ($stand -notmatch '^[0-9a-f]{40}$' -or $stand -ceq $start -or -not (Test-SprintCommit $top $stand) -or -not (Test-SprintAncestor $top $start $stand) -or -not (Test-SprintAncestor $top $stand $head)) {
            throw "Kopf des Laufs $GitHubRun ($(if ($stand.Length -ge 12) { $stand.Substring(0, 12) } else { '?' })) liegt nicht im Zweig: nach dem Abzweig $($start.Substring(0, 12)), vor oder auf dem Kopf $($head.Substring(0, 12)); nichts festgehalten."
        }
        if ("$($r.Data.status)" -cne 'completed') { throw "Lauf $GitHubRun ist noch nicht fertig (Status $($r.Data.status)); nichts festgehalten." }
        $wf = @(Get-SprintChanged $top $start $stand | Where-Object { $_.Path.StartsWith('.github/workflows/', [StringComparison]::Ordinal) } | ForEach-Object { $_.Path })
        if ($wf.Count) { throw "Der Zweig ändert bis zum Kopf des Laufs die Abläufe bei GitHub ($(@($wf | Select-Object -First 3) -join ', ')); so ein Lauf belegt nichts. Den Fall über -Run festhalten; nichts festgehalten." }
        $j = Invoke-GitHubPublicAll "actions/runs/$GitHubRun/jobs" -Slug $Slug -Rest $Rest
        if (-not $j.Ok) { throw "Jobs des Laufs $GitHubRun nicht lesbar ($($j.Reason)); nichts festgehalten." }
        $red = @($j.Data | Where-Object { "$($_.conclusion)" -cin $SprintRunRedJobs } | ForEach-Object { "$($_.name)" }); $ran = @($j.Data | Where-Object { "$($_.conclusion)" -ceq 'success' }).Count
        $jobs = @($j.Data | Where-Object { "$($_.conclusion)" -cin 'success', 'failure' } | ForEach-Object { "$($_.name)" }); $suites = @($jobs | ForEach-Object { if ($_ -cmatch '^suite-compose \((.+)\)\z') { $Matches[1].Split(',').Trim() } })
        $c = @(foreach ($f in $files) { $s = Get-SprintCaseSuites $top $f; if (-not $s.Need.Count) { throw "Keine Suite von free-gates fährt $f; über -Run festhalten. Nichts festgehalten." }; [pscustomobject]@{ File = $f; Read = $s.Read; Lack = @($s.Need | Where-Object { if ($_ -ceq '*') { -not $suites.Count } elseif ($_ -ceq 'db') { $jobs -cnotcontains 'db' } else { $suites -cnotcontains $_ } }) } })
        $moved = @(@(Get-SprintChanged $top $stand $head | ForEach-Object { $_.Path }) + @(Invoke-SprintGit $top (@('status', '--porcelain', '--') + @($c.Read)) | ForEach-Object { "$_".Substring(3) }) | Where-Object { $_ -cin @($c.Read) } | Select-Object -Unique); if ($moved.Count) { throw "Nach dem Lauf $GitHubRun ändern Zweig oder Arbeitsordner, woraus die Suiten folgen ($($moved -join ', ')); den Lauf auf dem Kopf wiederholen oder über -Run festhalten. Nichts festgehalten." }
        $lack = @($c | Where-Object { $_.Lack.Count } | ForEach-Object { "$($_.File) ($(@($_.Lack -replace '^\*$', 'irgendeine Suite') -join ', '))" }); if ($lack.Count) { throw "Lauf $GitHubRun fuhr nicht jede Suite der Fall-Datei: $($lack -join '; '); nichts festgehalten." }
        $obj += [ordered]@{ where = 'github'; run_id = [long]$GitHubRun; workflow = "$($r.Data.name)"; conclusion = "$($r.Data.conclusion)"; ok = ("$($r.Data.conclusion)" -ceq 'success' -and -not $red.Count -and $ran -gt 0)
            red_jobs = $red; skipped_jobs = @($j.Data | Where-Object { "$($_.conclusion)" -ceq 'skipped' } | ForEach-Object { "$($_.name)" }) }
    }
    $blobs = @(foreach ($f in $files) {
            $b = "$(& git -C $top rev-parse --verify --quiet "${stand}:$f" 2>$null)".Trim()
            if ($LASTEXITCODE -ne 0 -or $b -notmatch '^[0-9a-f]{40}$') { throw "Testdatei $f gibt es am Stand $($stand.Substring(0, 12)) nicht; nichts festgehalten." } else { [ordered]@{ path = $f; blob = $b } }
        })
    if ($Run) {
        $cmd = (@($rel) + @($RunArgs | Where-Object { "$_" -ne '' })) -join ' '; $exe = (Get-Process -Id $PID).Path
        $hook = if ($HookPath) { $HookPath } else { Join-Path $top '.claude' 'hooks' 'enforce_owner_window.ps1' }; if (-not [System.IO.File]::Exists($hook)) { throw "Hook des Owner-Fensters fehlt ($hook); nichts gestartet." }
        $hout = (& $exe -NoProfile -ExecutionPolicy Bypass -File $hook -HookInput (@{ tool_name = 'PowerShell'; tool_input = @{ command = $cmd } } | ConvertTo-Json -Compress) 2>$null | Out-String).Trim()
        # Fail-closed: Jede Ausgabe des Hooks ist eine Entscheidung gegen den Befehl, ebenso ein Abbruch.
        if ($LASTEXITCODE -ne 0 -or $hout) {
            $why = try { "$(($hout | ConvertFrom-Json).hookSpecificOutput.permissionDecisionReason)" } catch { '' }
            throw "Der Hook des Owner-Fensters lässt '$cmd' nicht zu$(if ($why) { ": $why" } else { " (Exit $LASTEXITCODE)" }); nichts gestartet, kein Beleg."
        }
        Push-Location $top
        try { $out = @(& $exe -NoProfile -ExecutionPolicy Bypass -File $script @RunArgs 2>&1 | ForEach-Object { "$_" }); $code = $LASTEXITCODE } finally { Pop-Location }
        $after = "$(Invoke-SprintGit $top @('rev-parse', 'HEAD'))".Trim(); if ($after -cne $head) { throw "Der Kopf hat sich während des Laufs geändert ($($head.Substring(0, 12)) -> $($after.Substring(0, 12))); nichts festgehalten." }
        $tail = @($out | Select-Object -Last 20 | ForEach-Object { $l = $_ -replace '\x1b\[[0-9;]*[A-Za-z]', '' -replace '[\x00-\x08\x0b-\x1f\x7f]', ''; if ($l.Length -gt 300) { $l.Substring(0, 300) } else { $l } })
        $obj += [ordered]@{ where = 'local'; command = $cmd; exit_code = [int]$code; ok = ($code -eq 0); output_tail = $tail }
    }
    return (Use-SprintLock $pk.Main {
        $full = $obj + [ordered]@{ stand = $stand; files = $blobs; geschrieben = (Get-SprintNow) }
        Write-SprintJson (Join-Path $pk.Dir "testrun-$($stand.Substring(0, 12))-$(@(Get-SprintTestRuns $pk | Where-Object { "$($_.stand)" -ceq $stand }).Count + 1).json") $full
        [pscustomobject]$full })
}

# Gibt es zu einer Testdatei einen roten Fall-Beleg auf einem frueheren Stand und einen gruenen auf einem spaeteren, mit demselben Inhalt?
function Test-SprintRedBeforeGreen([string]$Dir, [object[]]$Runs) {
    foreach ($g in @($Runs | Where-Object { $_.ok })) {
        foreach ($r in @($Runs | Where-Object { -not $_.ok -and "$($_.stand)" -cne "$($g.stand)" -and (Test-SprintAncestor $Dir "$($_.stand)" "$($g.stand)") })) {
            foreach ($f in @($r.files)) { if (@($g.files | Where-Object { "$($_.path)" -ceq "$($f.path)" -and "$($_.blob)" -ceq "$($f.blob)" }).Count) { return $true } }
        }
    }
    return $false
}

# Fall-Belege, deren Stand git kennt und (mit $Head) im Zweig bis $Head liegt; dazu die Zeilen fuer Bericht und Anfrage.
function Get-SprintBranchRuns($Pk, [string]$Head) { return @(Get-SprintTestRuns $Pk | Where-Object { (Test-SprintCommit $Pk.Main "$($_.stand)") -and (-not $Head -or (Test-SprintAncestor $Pk.Main "$($_.stand)" $Head)) }) }
function Get-SprintReproLine($Pk) {
    if (-not (Test-SprintBriefRule $Pk.Brief)) { return 'Nachstellung: nicht verlangt, Brief vor der Regel (Form 2, ohne cause)' }
    if ("$($Pk.Brief.cause)" -cne 'bug') { return 'Nachstellung: kein Fehler-Paket laut Brief (cause: task)' }
    $rp = Read-SprintJson (Join-Path $Pk.Dir $SprintReproName); return $(if ($rp) { "Nachstellung: $($rp.text)" } else { 'Nachstellung: fehlt (Fehler-Paket laut Brief)' }) }
function Get-SprintTestRunLine($Pk, [string]$Head) {
    $runs = @(Get-SprintBranchRuns $Pk $Head); $gh = @($runs | Where-Object { "$($_.where)" -ceq 'github' }).Count; $green = @($runs | Where-Object { $_.ok }).Count
    return "Fälle gelaufen: $($runs.Count) (lokal $($runs.Count - $gh), bei GitHub $gh; grün $green, rot $($runs.Count - $green))" }

# --- Pruefung vor dem Einspielen ---

# Deckt die Kette einer Code-Pruefung den Kopf? Ende der Kette ohne offene Funde, danach keine Datei dieser Pruefung geaendert, die
# auch die Anfrage aendert ($Own: Pfade aus merge-base(Kopf, main)..Kopf). Was danach nur ueber main hereinkam, prueft die Anfrage nicht.
function Test-SprintCovered($Pk, $Def, [string]$Check, [string]$Start, [string]$Head, [string[]]$Own) {
    $list = @(Get-SprintCodeEvidence $Pk $Check)
    $end = Get-SprintChainEnd $Pk.Main $Start $Head $list
    if ($end.Beleg -and [int]$end.Beleg.offen -gt 0) {
        # Ein Eintrag auf der Liste zaehlt nur, solange er gilt (Get-SprintListed); sonst ist der Fund wieder offen.
        $listed = if ($Check -ceq $SprintDeferCheck) { @((Get-SprintListed $Pk $Start $Head).Live).Count } else { 0 }
        $open = [int]$end.Beleg.offen - $listed
        if ($open -gt 0) { return "letzter Beleg (bis $($end.Commit.Substring(0, 12))) hat $open offene Funde$(if ($listed) { " (dazu auf der Liste: $listed)" })" }
    }
    $touched = @(Get-SprintChanged $Pk.Main $end.Commit $Head | Where-Object { $Own -ccontains $_.Path -and (Test-SprintCheckFile $Def $Check $_.Path) } | ForEach-Object { $_.Path })
    if (-not $touched.Count) { return $null }
    if (-not $end.Beleg) { return "kein Beleg für den Stand $($Head.Substring(0, 12))$(if ($list.Count) { ' (die vorhandenen gehören nicht zur Kette dieses Zweigs)' })" }
    return "Beleg nur bis $($end.Commit.Substring(0, 12)); danach geändert: $(@($touched | Select-Object -First 5) -join ', ')"
}

# --- Auf der Liste: Nur die Leitung schliesst einen Fund der Pruefung Code, der ausserhalb der Dateien des Briefs liegt, mit Grund und
# Backlog-Eintrag (scripts/dev/sprint_evidence.ps1 -Defer). Der Eintrag mindert die offenen Funde der Kette, solange seine Backlog-Zeile
# steht, und steht von selbst im Text der Anfrage (request-<kopf12>.md, sprint_merge.ps1). Funde in Brief-Dateien bleiben rot.
$SprintDeferCheck = 'code'
$SprintDeferRx = '^deferred-[0-9a-f]{12}-[0-9]{1,3}\.json\z'
$SprintFileLineRx = '(?<![\w./\\-])([A-Za-z0-9_.][\w./\\-]*\.[A-Za-z0-9]+):([0-9]+)\b'
$SprintFilePathRx = '(?<![\w./\\-])([A-Za-z0-9_.][\w./\\-]*\.[A-Za-z0-9]+)'

# Pfad aus einer Meldung in der Form der Brief-Muster: / statt \, ohne fuehrendes ./ oder /.
function ConvertTo-SprintRepoPath([string]$Path) { return (($Path -replace '\\', '/') -replace '^(\./|/)+', '') }

# Listen-Eintraege der Kette bis $Head ($Head leer: die ganze Kette ab start.commit). -> Live, Gone, Reach. Live ist ein Eintrag, solange
# seine Backlog-Zeile steht und der Beleg an seinem Stand unter seiner Nummer noch dieselbe offene Meldung traegt (ein zweiter Lauf am
# selben Stand ersetzt den Beleg) und kein spaeterer Beleg sie mit Endung nennt; sonst ist der Fund wieder offen.
function Get-SprintListed($Pk, [string]$Start, [string]$Head) {
    $reach = Get-SprintChainReach $Pk.Main $Start $Head @(Get-SprintCodeEvidence $Pk $SprintDeferCheck)
    $order = @($reach.Values | Where-Object { $_ })
    $stands = @($order | ForEach-Object { "$($_.bis)" })
    $mine = @(Get-SprintEvidenceList $Pk $SprintDeferRx | Where-Object { $stands -ccontains "$($_.stand)" } | Sort-Object { "$($_.geschrieben)" })
    $have = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    # Je Beleg der Kette die Texte mit Endung; fuer einen Eintrag zaehlen nur die Belege nach seinem Stand (wie in Save-SprintDeferral).
    $ended = @(foreach ($b in $order) {
            $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $md = Join-Path $Pk.Dir "$SprintDeferCheck-$($b.bis).md"
            if ($mine.Count -and [System.IO.File]::Exists($md)) {
                foreach ($f in @(Get-SprintReportFindings (Read-SprintText $md) $SprintDeferCheck | Where-Object { $_.State -ne 'open' })) {
                    $null = $set.Add($f.Text)
                    if ($f.State -eq 'rejectedprev') { $null = $set.Add("$($f.Ref)/$($f.PrevNo)") }
                }
            }
            , $set
        })
    if ($mine.Count) {
        $file = Get-BacklogFile $Pk.Main
        if ([System.IO.File]::Exists($file)) { foreach ($e in @(Read-BacklogEntries $file)) { $null = $have.Add((Get-SprintSha256Text $e.Line)) } }
    }
    $live = {
        param($d)
        if (-not $have.Contains("$($d.backlog_sha256)")) { return $false }
        $at = @(for ($i = 0; $i -lt $order.Count; $i++) { if ("$($order[$i].bis)" -ceq "$($d.stand)") { $i } })
        if (-not $at.Count) { return $false }
        $refKey = "$("$($d.stand)".Substring(0, 12))/$([int]$d.finding)"
        for ($i = $at[0] + 1; $i -lt $order.Count; $i++) { if ($ended[$i].Contains("$($d.finding_text)") -or $ended[$i].Contains($refKey)) { return $false } }
        $f = Get-SprintEvidenceFinding $Pk $order[$at[0]] ([int]$d.finding)
        return [bool]($f -and $f.State -eq 'open' -and $f.Text -ceq "$($d.finding_text)")
    }
    $on = @($mine | Where-Object { & $live $_ })
    return [pscustomobject]@{ Live = $on; Gone = @($mine | Where-Object { $on -notcontains $_ }); Reach = $reach }
}

# Meldung <nr> (1 = erste Zeile unter "Meldungen:") des Belegs $Beleg; $null, wenn der Text fehlt oder die Zeile nicht da ist.
function Get-SprintEvidenceFinding($Pk, $Beleg, [int]$Nr, [string]$Check = $SprintDeferCheck) {
    $md = Join-Path $Pk.Dir "$Check-$($Beleg.bis).md"
    if (-not [System.IO.File]::Exists($md)) { return $null }
    $all = @(Get-SprintReportFindings (Read-SprintText $md) $Check)
    if ($Nr -lt 1 -or $Nr -gt $all.Count) { return $null }
    return $all[$Nr - 1]
}

# Verweise '-> begründet aus Vorrunde <stand12>/<nr>: <Grund>' eines Ergebnis-Texts gegen die Kette: $Order = Belege dieser Pruefung vor dem
# neuen (ohne den Beleg am selben Stand, den der Lauf ersetzt), $Live = Eintraege auf der Liste. Wirft beim ersten Verweis, der nicht gilt.
# Der Grund selbst wird nicht gelesen; hier steht nur, dass er da ist (die Endung verlangt ihn) und dass die Nummer einen offenen Fund trifft.
function Assert-SprintPriorRejections($Pk, [string]$Check, [object[]]$Refs, [object[]]$Order, [object[]]$Live, [object[]]$Done = @()) {
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($r in $Refs) {
        $where = "Zeile $($r.No): Meldung $($r.PrevNo) des Belegs $($r.Ref)"
        $at = @(for ($i = 0; $i -lt $Order.Count; $i++) { if ("$($Order[$i].bis)".StartsWith($r.Ref, [StringComparison]::Ordinal)) { $i } })
        if ($at.Count -ne 1) { throw "Zeile $($r.No): Vorrunde $($r.Ref) ist kein Beleg dieser Kette (oder nicht eindeutig); kein Beleg." }
        $b = $Order[$at[0]]
        if (-not $seen.Add("$($b.bis)/$($r.PrevNo)")) { throw "${where} steht zweimal als Verweis; je Meldung ein eigener Verweis mit eigenem Grund; kein Beleg." }
        $f = Get-SprintEvidenceFinding $Pk $b $r.PrevNo $Check
        if (-not $f) { throw "Zeile $($r.No): Beleg $($r.Ref) hat keine Meldung $($r.PrevNo); kein Beleg." }
        if ($f.State -ne 'open') { throw "${where} hat schon eine Endung ($($f.End)); abgelehnt wird nur ein offener Fund einer Vorrunde; kein Beleg." }
        if ($r.Text -cne $f.Text) { throw "${where}: Der Text der Zeile gleicht nicht der Meldung des Belegs davor (übernehmen, wie dort geschrieben); eine falsche Nummer würde einen fremden Fund schließen; kein Beleg." }
        if (@($Done | Where-Object { $_.Text -ceq $f.Text }).Count) { throw "${where} steht im selben Ergebnis-Text schon mit '-> behoben'; ein Fund wird einmal geschlossen; kein Beleg." }
        for ($i = $at[0] + 1; $i -lt $Order.Count; $i++) {
            $md = Join-Path $Pk.Dir "$Check-$($Order[$i].bis).md"
            if (-not [System.IO.File]::Exists($md)) { continue }
            $closed = @(Get-SprintReportFindings (Read-SprintText $md) $Check | Where-Object {
                    ($_.State -eq 'done' -and $_.Text -ceq $f.Text) -or ($_.State -eq 'rejectedprev' -and "$($b.bis)".StartsWith($_.Ref, [StringComparison]::Ordinal) -and $_.PrevNo -eq $r.PrevNo) })
            if ($closed.Count) { throw "${where} steht im späteren Beleg $("$($Order[$i].bis)".Substring(0, 12)) schon geschlossen (mit '-> behoben' oder als Verweis abgelehnt); kein Beleg." }
        }
        if (@($Live | Where-Object { "$($_.stand)" -ceq "$($b.bis)" -and [int]$_.finding -eq $r.PrevNo }).Count) {
            throw "${where} steht auf der Liste (Leitung, -Defer); sie wird nicht zusätzlich als Verweis abgelehnt; kein Beleg."
        }
    }
}

# Summe von rejected_prior ueber die Belege aller Pruefungen mit Ergebnis-Text, die zur Kette bis $Head gehoeren (Anfrage-Text).
function Get-SprintPriorRejected($Pk, [string]$Start, [string]$Head) {
    $def = Get-SprintMainDef $Pk.Main
    $names = @((@((Get-SprintWayDef $def).evidence | ForEach-Object { "$($_.check)" }) + $SprintFormOnlyChecks) | Where-Object { $_ -cne $SprintPlanCheck } | Select-Object -Unique)
    $sum = 0
    foreach ($c in $names) {
        foreach ($b in @((Get-SprintChainReach $Pk.Main $Start $Head @(Get-SprintCodeEvidence $Pk $c)).Values | Where-Object { $_ })) { $sum += [int]$b.rejected_prior }
    }
    return $sum
}

function Save-SprintDeferral([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$Ref, [string]$Reason, [string]$Entry, [string]$SessionId) {
    $main = Get-SprintMainRoot $MainRoot
    $null = Get-SprintLeadFor $main $SessionId
    if ($Ref -cnotmatch '^([0-9a-f]{12})/([1-9][0-9]{0,2})\z') { throw "-Defer '$Ref' ungültig: <stand12>/<nr> (die ersten 12 Zeichen des Stands eines Belegs code, Nummer der Meldung darin ab 1)." }
    $stand12 = $Matches[1]; $nr = [int]$Matches[2]
    $why = "$Reason".Trim()
    if (-not $why -or $why.Length -gt 300 -or $why -match '[\x00-\x1f|]') { throw '-Reason: ein Satz in einer Zeile, ohne |, höchstens 300 Zeichen. Er steht öffentlich im Text der Anfrage.' }
    if (-not "$Entry".Trim()) { throw '-Entry fehlt: ein Stück des Backlog-Eintrags (scripts/dev/backlog_add.ps1), das genau einen Eintrag trifft.' }
    $pk = Get-SprintPackage $main $Sprint $Paket -Strict
    $start = "$($pk.Brief.start.commit)"
    $chain = Get-SprintListed $pk $start ''
    $order = @($chain.Reach.Values | Where-Object { $_ })
    $idx = @(for ($i = 0; $i -lt $order.Count; $i++) { if ("$($order[$i].bis)".StartsWith($stand12, [StringComparison]::Ordinal)) { $i } })
    if ($idx.Count -ne 1) { throw "Kein Beleg code mit Stand $stand12 in der Kette von $Sprint-$Paket; nichts auf die Liste gesetzt." }
    $b = $order[$idx[0]]
    $f = Get-SprintEvidenceFinding $pk $b $nr
    if (-not $f) { throw "Beleg $stand12 hat keine Meldung $nr; nichts auf die Liste gesetzt." }
    if ($f.State -ne 'open') { throw "Meldung $nr hat schon eine Endung ($($f.End)); auf die Liste kommt nur ein offener Fund." }
    $places = @([regex]::Matches($f.Text, $SprintFileLineRx) | ForEach-Object { "$(ConvertTo-SprintRepoPath $_.Groups[1].Value):$($_.Groups[2].Value)" } | Select-Object -Unique)
    if (-not $places.Count) { throw "Meldung $nr nennt keine Datei:Zeile; ohne Ort lässt sich nicht prüfen, ob sie außerhalb der Dateien des Briefs liegt." }
    # Jede genannte Datei zaehlt, auch ohne Zeile: Eine Meldung, die eine Datei des Briefs nennt, gehoert zum Paket.
    $briefRx = @($pk.Brief.files | ForEach-Object { ConvertTo-CiGlobRegex "$_" })
    $named = @([regex]::Matches($f.Text, $SprintFilePathRx) | ForEach-Object { ConvertTo-SprintRepoPath $_.Groups[1].Value } | Select-Object -Unique)
    # Ein Name ohne vollen Pfad ("sprint_way.ps1:170") zaehlt, wenn eine Datei des Briefs so endet: jede Datei, die der Brief zum Start
    # nennt oder per Muster trifft, und jede passende, die der Zweig bis zum Ende der Kette angelegt hat.
    $known = @(@(Resolve-SprintBriefFiles $main $start @($pk.Brief.files) | Where-Object { -not $_.Glob } | ForEach-Object { $_.Path }) +
        @(Get-SprintChanged $main $start "$($order[-1].bis)" | ForEach-Object { $_.Path } | Where-Object { $q = $_; @($briefRx | Where-Object { $q -cmatch $_ }).Count }))
    $inBrief = @($named | Where-Object { $p = $_; @($briefRx | Where-Object { $p -cmatch $_ }).Count -or @($known | Where-Object { $_ -ceq $p -or $_.EndsWith("/$p", [StringComparison]::Ordinal) }).Count })
    if ($inBrief.Count) { throw "Meldung $nr betrifft eine Datei des Briefs ($($inBrief -join ', ')): Funde in den Dateien des Pakets werden behoben oder bleiben rot." }
    for ($i = $idx[0] + 1; $i -lt $order.Count; $i++) {
        $md = Join-Path $pk.Dir "$SprintDeferCheck-$($order[$i].bis).md"
        if (-not [System.IO.File]::Exists($md)) { continue }
        if (@(Get-SprintReportFindings (Read-SprintText $md) $SprintDeferCheck | Where-Object { $_.State -ne 'open' -and ($_.Text -ceq $f.Text -or ($_.State -eq 'rejectedprev' -and $_.Ref -ceq $stand12 -and $_.PrevNo -eq $nr)) }).Count) {
            throw "Meldung $nr steht im späteren Beleg $("$($order[$i].bis)".Substring(0, 12)) schon mit Endung; sie ist nicht mehr offen."
        }
    }
    $file = Get-BacklogFile $pk.Main
    $needle = "$Entry".Trim()
    $hits = @(if ([System.IO.File]::Exists($file)) { Read-BacklogEntries $file | Where-Object { $_.Line.Contains($needle) } })
    if ($hits.Count -ne 1) { throw "-Entry trifft $($hits.Count) Backlog-Einträge, nötig ist genau einer (erst mit scripts/dev/backlog_add.ps1 eintragen)." }
    return (Use-SprintLock $pk.Main {
        $path = Join-Path $pk.Dir "deferred-$stand12-$nr.json"
        $now = Get-SprintListed $pk $start ''
        # Ein Eintrag, dessen Backlog-Zeile geaendert oder geloescht ist, laesst sich neu setzen; die alte Tagebuch-Zeile bleibt.
        if (@($now.Live | Where-Object { "$($_.stand)" -ceq "$($b.bis)" -and [int]$_.finding -eq $nr }).Count) { throw "Meldung $nr des Belegs $stand12 steht schon auf der Liste." }
        $end = Get-SprintChainEnd $pk.Main $start '' @(Get-SprintCodeEvidence $pk $SprintDeferCheck)
        $open = if ($end.Beleg) { [int]$end.Beleg.offen } else { 0 }
        if ($now.Live.Count + 1 -gt $open) { throw "Die Kette hat $open offene Funde, $($now.Live.Count) davon stehen schon auf der Liste: Mehr Einträge als offene Funde gibt es nicht." }
        $obj = [ordered]@{ version = 1; sprint = $Sprint; paket = $Paket; check = $SprintDeferCheck; stand = "$($b.bis)"; finding = $nr; finding_text = $f.Text; places = @($places); reason = $why
            backlog_date = "$($hits[0].Date)"; backlog_sha256 = (Get-SprintSha256Text $hits[0].Line); lead = $SessionId; geschrieben = (Get-SprintNow) }
        Write-SprintJson $path $obj
        [pscustomobject]$obj
    })
}

# Text der Anfrage nach main: je Eintrag auf der Liste eine Zeile (Ort, Grund, Datum des Backlog-Eintrags; Quelle und Text des Backlogs
# bleiben privat), ohne Eintrag "auf der Liste: 0"; dazu die Zeilen Nachstellung und Faelle gelaufen. Die Leitung schreibt ihren Text dazu;
# gh pr create --body-file nimmt die Datei.
function Get-SprintRequestText($Pk, [string]$Start, [string]$Head) {
    $l = Get-SprintListed $Pk $Start $Head
    # Zweite Zeile: eigene Zahl, nicht in "Abgelehnt" eingerechnet; die Gruende stehen nur in den Ergebnis-Texten der Belege, nicht hier.
    $prior = Get-SprintPriorRejected $Pk $Start $Head
    $out = @("Auf der Liste: $($l.Live.Count) (Funde der Prüfung Code außerhalb der Dateien des Pakets, von der Leitung mit Grund ins Backlog gestellt)"
        "Abgelehnt aus Vorrunde: $prior (offene Funde früherer Runden, von der Session mit Grund abgelehnt$(if ($prior) { '; die Schranke prüft nur, dass je Nummer ein Grund dasteht, nicht ob er stimmt' }))")
    $out += @((Get-SprintReproLine $Pk), (Get-SprintTestRunLine $Pk $Head))
    foreach ($d in $l.Live) { $out += "- $(@($d.places) -join ', '): $($d.reason) (Backlog-Eintrag vom $($d.backlog_date))" }
    return (($out -join "`n") + "`n")
}

# Ergebnis: Results (Punkt, Ok, Grund, Note), Ok, Way, Changed, Head, MainHead, Pk. Liest Register, Brief, Ablauf-Datei, Plan und Belege nur aus
# dem Haupt-Checkout; vom Zweig nur seine Commits (die Zonen-Liste eines Zweigs, der config/process.json aendert, zaehlt nicht).
# Die Datei-Punkte rechnen ab merge-base(Kopf, main): Was der Zweig aus main hereingeholt hat, ist nicht Teil der Anfrage.
function Test-SprintMerge([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$Zweig) {
    $res = [System.Collections.Generic.List[object]]::new()
    $add = { param($P, $Grund, $Note) $res.Add([pscustomobject]@{ Punkt = $P; Ok = -not $Grund; Grund = $Grund; Note = $Note }) }
    $done = { [pscustomobject]@{ Results = $res.ToArray(); Ok = -not @($res | Where-Object { -not $_.Ok }).Count; Way = $way; Changed = $changed; Head = $head; MainHead = $mainHead; Pk = $pk } }
    $way = $null; $changed = @(); $head = $null; $mainHead = ''
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket
    $def = Get-SprintMainDef $pk.Main
    & $add 'brief' $(if (-not $pk.BriefForm) { "von Hand geändert oder unlesbar ($($pk.Entry.brief))" })
    & $add 'fingerabdruck' $(if ($pk.BriefForm -and -not $pk.BriefSame) { "Brief weicht vom Fingerabdruck im Register ab ($($pk.Entry.brief))" })
    if (-not $pk.BriefForm) { return (& $done) }
    if (-not $pk.Brief.start) { & $add 'abzweig' 'Brief ohne Abzweig (Paket nie belegt)'; return (& $done) }
    $start = "$($pk.Brief.start.commit)"
    $head = "$(& git -C $pk.Main rev-parse --verify --quiet "refs/heads/$Zweig^{commit}" 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or $head -notmatch '^[0-9a-f]{40}$') { & $add 'zweig' "Zweig $Zweig nicht gefunden"; return (& $done) }
    if ($pk.Entry.branch) { & $add 'zweig' $(if ("$($pk.Entry.branch)" -cne $Zweig) { "geprüft würde $Zweig, im Register steht $($pk.Entry.branch)" }) }
    else {
        # Ohne eigenen Eintrag (vor -Laeuft -Branch gestartet) darf es wenigstens nicht der Zweig eines anderen Pakets sein.
        $owner = @((Read-SprintRegister $pk.Main $Sprint).pakete | Where-Object { $_ -and "$($_.paket)" -cne $Paket -and "$($_.branch)" -ceq $Zweig })
        if ($owner.Count) { & $add 'zweig' "$Zweig steht im Register bei Paket $($owner[0].paket)" }
    }
    if (-not (Test-SprintAncestor $pk.Main $start $head)) { & $add 'abzweig' "Abzweig $($start.Substring(0, 12)) des Briefs ist kein Vorfahre von $Zweig"; return (& $done) }
    & $add 'abzweig' $null
    $mh = Get-SprintMainHead $pk.Main
    $mainHead = $mh.Head
    $base = $start
    if (-not $mainHead) { & $add 'main' 'weder origin/main noch main gefunden' }
    else {
        $short = $mainHead.Substring(0, 12)
        & $add 'main' $(if (-not (Test-SprintAncestor $pk.Main $mainHead $head)) { "$Zweig enthält den Kopf von main ($short, $($mh.Ref)) nicht; im Arbeitsordner hereinholen: git fetch origin main; git merge origin/main" })
        $base = "$(Invoke-SprintGit $pk.Main @('merge-base', $head, $mainHead))".Trim()
    }

    $changed = @(Get-SprintChanged $pk.Main $base $head)
    $own = @($changed | ForEach-Object { $_.Path })
    $briefRx = @($pk.Brief.files | ForEach-Object { ConvertTo-CiGlobRegex "$_" })
    $outside = @($changed | Where-Object { $p = $_.Path; -not @($briefRx | Where-Object { $p -cmatch $_ }).Count } | ForEach-Object { $_.Path })
    & $add 'dateien' $(if ($outside.Count) { "nicht im Brief: $($outside -join ', ')" })
    $zone = @($changed | Where-Object { Test-ProtectedPath $_.Path $def } | ForEach-Object { $_.Path })
    $unnamed = @($zone | Where-Object { @($pk.Brief.protected_files) -cnotcontains $_ })
    & $add 'zone' $(if ($unnamed.Count) { "geschützte Zone ohne Nennung im Brief: $($unnamed -join ', ')" })

    $way = Get-SprintWay $def $changed
    $plan = Get-SprintCurrentPlan $pk $def
    & $add 'plan' $(if (-not $plan -or -not $plan.Filed) { 'kein abgelegter Plan (jedes Paket legt vor dem Bau einen ab: scripts/dev/sprint_way.ps1 -Plan)' })
    foreach ($c in $way.Checks) {
        if ($c -ceq $SprintPlanCheck) {
            $shas = @(Get-SprintPlanVersions $pk | ForEach-Object Sha)
            $ok = @(Get-SprintPlanEvidence $pk | Where-Object { $shas -ccontains $_.plan_sha256 }).Count
            & $add "beleg $c" $(if (-not $ok) { 'kein Beleg der Prüfung Plan zu einer abgelegten Fassung' })
        } elseif ($c -ceq $SprintDeferCheck) {
            $l = Get-SprintListed $pk $start $head
            & $add "beleg $c" (Test-SprintCovered $pk $def $c $start $head $own) "auf der Liste: $($l.Live.Count)$(if ($l.Gone.Count) { ", $($l.Gone.Count) wieder offen (Backlog-Zeile oder Meldung geändert oder in einem späteren Beleg mit Endung)" })"
        } else { & $add "beleg $c" (Test-SprintCovered $pk $def $c $start $head $own) }
    }
    if ($way.PlanCard -or ($plan -and $plan.CardByLines)) {
        $why = @($(if ($way.PlanCard) { "riskant ($($way.RiskyKinds -join ', '))" }), $(if ($plan -and $plan.CardByLines) { 'Kosten oder Abweichung' }) | Where-Object { $_ }) -join ', '
        $fr = if ($plan) { Read-SprintJson (Join-Path $pk.Dir "freigabe-$($plan.Sha.Substring(0, 12)).json") }
        & $add 'freigabe' $(if (-not $plan -or -not $plan.Filed) { "Ja des Owners nötig ($why), aber kein abgelegter Plan" } elseif (-not $fr -or $fr.plan_sha256 -cne $plan.Sha) { "Ja des Owners zur Fassung $($plan.Sha.Substring(0, 12)) fehlt ($why)" })
    }
    # Nachstellung und Fall gelaufen nur ab Form 3; ein Brief vor der Regel laeuft ohne die Punkte zu Ende (Uebergang).
    if (-not (Test-SprintBriefRule $pk.Brief)) { foreach ($p in 'repro', 'testrun') { & $add $p $null 'Brief vor der Regel (Form 2, ohne cause), nicht geprüft' }; return (& $done) }
    $runs = @(Get-SprintBranchRuns $pk $head); $cases = @($way.Kinds | Where-Object { $_.Name -ceq $SprintTestCaseKind } | ForEach-Object { $_.Files })
    # Gefordert ist "einmal gelaufen" zum heutigen Inhalt: Ein Commit an anderem Code macht den Beleg nicht ungueltig.
    $unrun = @(foreach ($c in @($changed | Where-Object { $_.Status -cne 'D' -and $cases -ccontains $_.Path })) {
            $blob = "$(Invoke-SprintGit $pk.Main @('rev-parse', "${head}:$($c.Path)"))".Trim()
            if (-not @($runs | Where-Object { $_.ok -and @($_.files | Where-Object { "$($_.path)" -ceq $c.Path -and "$($_.blob)" -ceq $blob }).Count }).Count) { $c.Path } })
    & $add 'testrun' $(if ($unrun.Count) { "kein grüner Beleg Fall gelaufen zum heutigen Inhalt: $(@($unrun | Select-Object -First 5) -join ', ') (scripts/dev/sprint_evidence.ps1 -TestFile <datei> -Run <skript.ps1> oder -GitHubRun <id>)" }) (Get-SprintTestRunLine $pk $head)
    if ("$($pk.Brief.cause)" -ceq 'bug') {
        $rp = Read-SprintJson (Join-Path $pk.Dir $SprintReproName)
        $why = if (-not $rp) { "Fehler-Paket laut Brief ohne Nachstellung (scripts/dev/sprint_evidence.ps1 -Repro 'über <Eingang>: <Fall>' oder 'nicht nachgestellt; neu lesen bei: <Auslöser>')" }
        elseif ("$($rp.form)" -ceq 'via' -and -not (Test-SprintRedBeforeGreen $pk.Main $runs)) { 'Nachstellung über einen Eingang ohne roten Beleg Fall gelaufen vor einem grünen mit gleichem Inhalt der Testdatei: den Fall mit der Soll-Erwartung schreiben und committen, auf dem alten Stand über -Run fahren (rot), die Testdatei danach nicht ändern, nach dem Bau noch einmal (grün)' }
        & $add 'repro' $why (Get-SprintReproLine $pk)
    }
    return (& $done)
}

# --- Bericht ---

function Get-SprintReport([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$RepoDir, [string]$OffenFile) {
    $top = "$(Invoke-SprintGit $RepoDir @('rev-parse', '--show-toplevel'))".Trim()
    $branch = "$(Invoke-SprintGit $top @('rev-parse', '--abbrev-ref', 'HEAD'))".Trim()
    $m = Test-SprintMerge $MainRoot $Sprint $Paket $branch
    $pk = $m.Pk; $def = Get-SprintMainDef $pk.Main
    $L = [System.Collections.Generic.List[string]]::new()
    $L.Add("# Bericht $Sprint-$Paket"); $L.Add('')
    $L.Add("- Zweig: ``$branch`` bei ``$(if ($m.Head) { $m.Head.Substring(0, 12) } else { '?' })``")
    $rules = @($m.Changed | Where-Object { Test-ProtectedPath $_.Path $def })
    $L.Add("- aendert Regeln: $(if ($rules.Count) { "ja ($(@($rules | ForEach-Object Path) -join ', '))" } else { 'nein' })")
    # Grenz-Dateien (limit_files): Ihr Ja faellt bei GitHub, rule-changes zeigt sie in der Anfrage; der Bericht nennt sie vorab.
    $limits = @($m.Changed | Where-Object { Test-CiGlob $_.Path @(Get-LimitFiles $def) })
    $L.Add("- aendert Grenzen: $(if ($limits.Count) { "ja ($(@($limits | ForEach-Object Path) -join ', '))" } else { 'nein' })")
    $plan = Get-SprintCurrentPlan $pk $def
    $L.Add("- Plan: $(if ($plan) { "``$((Resolve-Path -LiteralPath $pk.PlanPath).Path)``, Fassung $($plan.Sha.Substring(0, 12))" } else { 'keiner abgelegt' })")
    if ($pk.BriefForm) { $L.Add("- $(Get-SprintReproLine $pk)"); $L.Add("- $(Get-SprintTestRunLine $pk $m.Head)") }
    $L.Add(''); $L.Add('## Weg'); $L.Add('')
    if ($m.Way) { foreach ($x in (Format-SprintWay $m.Way)) { $L.Add($x) } } else { $L.Add('nicht berechenbar (siehe Vorschau)') }
    $L.Add(''); $L.Add('## Belege'); $L.Add('')
    $any = $false
    foreach ($c in @((Get-SprintWayDef $def).evidence | ForEach-Object { "$($_.check)" }) + $SprintFormOnlyChecks) {
        if ($c -ceq $SprintPlanCheck) {
            $pl = @(Get-SprintPlanEvidence $pk | Sort-Object { [int]$_.runde })
            foreach ($b in $pl) { $any = $true; $L.Add("- plan Runde $($b.runde): Fassung $($b.plan_sha256.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), offen $($b.offen) ($($b.geschrieben))") }
            continue
        }
        foreach ($b in @(Get-SprintCodeEvidence $pk $c)) { $any = $true; $L.Add("- $c $($b.von.Substring(0, 12))..$($b.bis.Substring(0, 12)): Funde $($b.funde), abgelehnt $($b.abgelehnt), erledigt $([int]$b.erledigt) von $([int]$b.offen_vorher), offen $($b.offen), Abgelehnt aus Vorrunde: $([int]$b.rejected_prior) ($($b.geschrieben))") }
    }
    # Ehrlich zur Staerke der Schranke: Sie prueft bei einem Verweis nur, dass ein Grund dasteht.
    if ($pk.Brief -and $pk.Brief.start -and (Get-SprintPriorRejected $pk "$($pk.Brief.start.commit)" '') -gt 0) {
        $L.Add("- Abgelehnt aus Vorrunde, heute -> künftig: Heute schloss nur '-> behoben' (Kopfzeile Erledigt) einen offenen Fund einer Vorrunde; künftig auch ein Verweis mit Stand, Nummer und eigenem Grund. Die Schranke sieht nur, dass der Grund dasteht, nicht ob er stimmt; die Gründe liest, wer den Beleg vor der Anfrage liest (die Leitung), in den Ergebnis-Texten der Belege.")
    }
    foreach ($d in @(Get-SprintEvidenceList $pk $SprintDeferRx)) { $any = $true; $L.Add("- auf der Liste: $SprintDeferCheck $("$($d.stand)".Substring(0, 12)) Meldung $($d.finding) ($(@($d.places) -join ', ')): $($d.reason) ($($d.geschrieben))") }
    foreach ($f in @(Get-SprintEvidenceList $pk '^freigabe-[0-9a-f]{12}\.json\z')) { $any = $true; $L.Add("- Freigabe des Owners: Fassung $($f.plan_sha256.Substring(0, 12)) ($($f.geschrieben))") }
    foreach ($t in @(Get-SprintTestRuns $pk | Sort-Object { "$($_.geschrieben)" })) {
        $any = $true; $where = if ("$($t.where)" -ceq 'github') { "bei GitHub, Lauf $($t.run_id) ($($t.workflow))$(if (@($t.skipped_jobs).Count) { ", übersprungen: $(@($t.skipped_jobs) -join ', ')" })" } else { "lokal, $($t.command), Ende $($t.exit_code)" }
        $L.Add("- Fall gelaufen: $(if ($t.ok) { 'grün' } else { 'rot' }), $where, Stand $("$($t.stand)".Substring(0, 12)), Dateien $(@($t.files | ForEach-Object { $_.path }) -join ', ') ($($t.geschrieben))")
    }
    if (-not $any) { $L.Add('keine') }
    $L.Add(''); $L.Add('## Geänderte Dateien'); $L.Add('')
    if ($m.Changed.Count) { foreach ($c in $m.Changed) { $L.Add("- $($c.Status) $($c.Path)") } } else { $L.Add('keine') }
    $L.Add(''); $L.Add('## Vorschau, nicht die Prüfung der Leitung (Code aus dem Arbeitsordner)'); $L.Add('')
    foreach ($r in $m.Results) { $L.Add("- $($r.Punkt): $(if ($r.Ok) { 'würde durchgehen' } else { "würde abgelehnt: $($r.Grund)" })$(if ($r.Note) { " ($($r.Note))" })") }
    $L.Add(''); $L.Add('## Offen'); $L.Add('')
    $offen = if ($OffenFile) {
        if (-not [System.IO.File]::Exists($OffenFile)) { throw "Datei für Offen fehlt: $OffenFile" }
        [System.IO.File]::ReadAllText($OffenFile, $SprintUtf8).Replace("`r`n", "`n").TrimEnd("`n")
    }
    $L.Add($(if ("$offen".Trim()) { $offen } else { 'nichts' }))
    return (($L -join "`n") + "`n")
}
