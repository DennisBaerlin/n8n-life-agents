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
# Ein Beleg gilt fuer genau einen Stand (wie ein Pruefstempel je Commit): Belege einer Code-Pruefung bilden eine Kette von
# start.commit des Briefs bis zum Kopf; aendert ein Commit danach Dateien dieser Pruefung, fehlt der Beleg fuer den neuen Stand.
# Die Session startet die Skripte, die hier schreiben; ob eine Pruefung wirklich lief, sieht kein Skript, geprueft werden nur Stand
# und Zahlen ihres Ergebnis-Texts. Offene Funde wandern die Kette entlang: Ein Folge-Beleg traegt sie weiter, bis sein Ergebnis-Text
# sie mit Erledigt: <Zahl> als behoben nennt; vergisst er die Zeile, bleiben sie offen und die Pruefung vor dem Einspielen lehnt ab.

. (Join-Path $PSScriptRoot 'sprint_start.ps1')
. (Join-Path $PSScriptRoot 'sprint_way.ps1')
. (Join-Path $PSScriptRoot 'process_words.ps1')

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
    if ($LASTEXITCODE -eq 0) { return $true }
    if ($LASTEXITCODE -eq 1) { return $false }
    throw "git merge-base --is-ancestor $Old $New fehlgeschlagen (Exit $LASTEXITCODE)."
}

# --no-renames: Eine Umbenennung zaehlt als geloeschter alter und neuer Pfad, beide muessen im Brief stehen.
function Get-SprintChanged([string]$Dir, [string]$From, [string]$To) {
    $z = @(((Invoke-SprintGit $Dir @('diff', '--name-status', '-z', '--no-renames', $From, $To)) -join "`n") -split "`0" | Where-Object { $_ -ne '' })
    $out = for ($i = 0; $i + 1 -lt $z.Count; $i += 2) { [pscustomobject]@{ Status = $z[$i].Substring(0, 1); Path = $z[$i + 1] } }
    return @($out)
}

# Ein Beleg kann auf einen Commit zeigen, den git nicht mehr kennt (Zweig neu geschrieben, alte Commits aufgeraeumt): zaehlt nicht.
function Test-SprintCommit([string]$Dir, [string]$Commit) {
    & git -C $Dir cat-file -e "$Commit^{commit}" 2>$null
    return ($LASTEXITCODE -eq 0)
}

function Get-SprintDistance([string]$Dir, [string]$Commit) { return [int]("$(Invoke-SprintGit $Dir @('rev-list', '--count', $Commit))".Trim()) }

# Kopf von main, gegen den eine Anfrage geprueft wird: origin/main (den Stand bei GitHub, scripts/dev/sprint_merge.ps1 holt ihn vorher),
# ohne Remote der lokale main. Rueckgabe @{ Ref; Head }; Head '' ohne beide.
function Get-SprintMainHead([string]$Dir) {
    foreach ($ref in 'refs/remotes/origin/main', 'refs/heads/main') {
        $h = "$(& git -C $Dir rev-parse --verify --quiet "$ref^{commit}" 2>$null)".Trim()
        if ($LASTEXITCODE -eq 0 -and $h -match '^[0-9a-f]{40}$') { return [pscustomobject]@{ Ref = $ref; Head = $h } }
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
    $out = foreach ($f in [System.IO.Directory]::GetFiles($Pk.Dir, 'plan-fassung-*.md')) {
        $sha = Get-SprintFileSha256 $f
        if ([System.IO.Path]::GetFileName($f) -ceq "plan-fassung-$($sha.Substring(0, 12)).md") { [pscustomobject]@{ Sha = $sha; Path = $f } }
    }
    return @($out)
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
    $out = foreach ($f in [System.IO.Directory]::GetFiles($Pk.Dir, '*.json')) {
        if ([System.IO.Path]::GetFileName($f) -cmatch $Pattern) { Read-SprintJson $f }
    }
    return @($out)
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
    $missing = @((Get-SprintPlanLines $text $def).GetEnumerator() | Where-Object { $null -eq $_.Value } | ForEach-Object { "$($_.Key):" })
    if ($missing.Count) { throw "Plan ohne Zeile $($missing -join ' und '): nichts abgelegt. Jeder Plan nennt sie, auch mit ""keine""." }
    $sha = Get-SprintSha256Text $text
    Use-SprintLock $pk.Main {
        $ver = Join-Path $pk.Dir "plan-fassung-$($sha.Substring(0, 12)).md"
        if (-not [System.IO.File]::Exists($ver)) { Write-SprintFile $ver $text }
        Write-SprintFile $pk.PlanPath $text
    }
    return [pscustomobject]@{ Sha = $sha; Path = $pk.PlanPath; Lines = (Get-SprintPlanLines $text $def) }
}

# Ergebnis-Text einer Pruefung: je genau eine Zeile Stand:, Funde:, Abgelehnt:; hoechstens eine Zeile Erledigt: (offene Funde des
# Belegs davor, die dieser Lauf als behoben gesehen hat; fehlt sie, 0).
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
    $stand = (& $get 'Stand' '^[0-9a-fA-F]{12,64}$').ToLowerInvariant()
    $funde = [int](& $get 'Funde' '^[0-9]{1,4}$')
    $abg = [int](& $get 'Abgelehnt' '^[0-9]{1,4}$')
    $done = [int](& $get 'Erledigt' '^[0-9]{1,4}$' '0')
    if ($abg -gt $funde) { throw "Abgelehnt ($abg) groesser als Funde ($funde); kein Beleg." }
    return [pscustomobject]@{ Stand = $stand; Funde = $funde; Abgelehnt = $abg; Erledigt = $done; Text = $text; Sha = (Get-SprintSha256Text $text) }
}

# Kette einer Code-Pruefung bis $Head: start.commit, dann jeder Beleg, dessen von schon erreicht ist und dessen bis Vorfahre von
# $Head ist. Ende = der erreichte Punkt am naechsten zum Kopf; ohne Beleg start.commit.
function Get-SprintChainEnd([string]$Main, [string]$Start, [string]$Head, [object[]]$Belege) {
    $usable = @($Belege | Where-Object { $_ -and (Test-SprintCommit $Main $_.von) -and (Test-SprintCommit $Main $_.bis) -and (Test-SprintAncestor $Main $_.bis $Head) })
    $reach = [ordered]@{ $Start = $null }
    do {
        $more = $false
        foreach ($b in $usable) { if ($reach.Contains($b.von) -and -not $reach.Contains($b.bis)) { $reach[$b.bis] = $b; $more = $true } }
    } while ($more)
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
        if ($same -and $rep.Funde -lt [int]$same.funde) {
            throw "Am Stand $($head.Substring(0, 12)) meldete der Lauf davor $($same.funde) Funde, dieser $($rep.Funde): Funde verschwinden nicht durch einen zweiten Lauf. Am selben Stand Funde: $($same.funde) mit Abgelehnt: <Zahl> und Grund je Fund belegen, oder beheben, committen und neu pruefen; kein Beleg."
        }
        $von = if ($same) { $same.von } else { (Get-SprintChainEnd $pk.Main $start $head $list).Commit }
        $prev = if ($von -cne $start) { @($list | Where-Object { $_.bis -ceq $von })[0] }
        $carried = if ($prev) { [int]$prev.offen } else { 0 }
        if ($rep.Erledigt -gt $carried) { throw "Erledigt ($($rep.Erledigt)) groesser als die offenen Funde des Belegs davor ($carried); kein Beleg." }
        $obj = $common + [ordered]@{ von = $von; bis = $head; funde = $rep.Funde; abgelehnt = $rep.Abgelehnt; offen_vorher = $carried; erledigt = $rep.Erledigt
            offen = $carried - $rep.Erledigt + $rep.Funde - $rep.Abgelehnt; bericht_sha256 = $rep.Sha; geschrieben = (Get-SprintNow) }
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

# --- Pruefung vor dem Einspielen ---

# Deckt die Kette einer Code-Pruefung den Kopf? Ende der Kette ohne offene Funde, danach keine Datei dieser Pruefung geaendert, die
# auch die Anfrage aendert ($Own: Pfade aus merge-base(Kopf, main)..Kopf). Was danach nur ueber main hereinkam, prueft die Anfrage nicht.
function Test-SprintCovered($Pk, $Def, [string]$Check, [string]$Start, [string]$Head, [string[]]$Own) {
    $list = @(Get-SprintCodeEvidence $Pk $Check)
    $end = Get-SprintChainEnd $Pk.Main $Start $Head $list
    if ($end.Beleg -and [int]$end.Beleg.offen -gt 0) { return "letzter Beleg (bis $($end.Commit.Substring(0, 12))) hat $($end.Beleg.offen) offene Funde" }
    $touched = @(Get-SprintChanged $Pk.Main $end.Commit $Head | Where-Object { $Own -ccontains $_.Path -and (Test-SprintCheckFile $Def $Check $_.Path) } | ForEach-Object { $_.Path })
    if (-not $touched.Count) { return $null }
    if (-not $end.Beleg) { return "kein Beleg für den Stand $($Head.Substring(0, 12))$(if ($list.Count) { ' (die vorhandenen gehören nicht zur Kette dieses Zweigs)' })" }
    return "Beleg nur bis $($end.Commit.Substring(0, 12)); danach geändert: $(@($touched | Select-Object -First 5) -join ', ')"
}

# Ergebnis: Results (Punkt, Ok, Grund), Ok, Way, Changed, Head, MainHead, Pk. Liest Register, Brief, Ablauf-Datei, Plan und Belege nur aus
# dem Haupt-Checkout; vom Zweig nur seine Commits (die Zonen-Liste eines Zweigs, der config/process.json aendert, zaehlt nicht).
# Die Datei-Punkte rechnen ab merge-base(Kopf, main): Was der Zweig aus main hereingeholt hat, ist nicht Teil der Anfrage.
function Test-SprintMerge([string]$MainRoot, [string]$Sprint, [string]$Paket, [string]$Zweig) {
    $res = [System.Collections.Generic.List[object]]::new()
    $add = { param($P, $Grund) $res.Add([pscustomobject]@{ Punkt = $P; Ok = -not $Grund; Grund = $Grund }) }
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
    if ($way.Normal) { & $add 'plan' $(if (-not $plan -or -not $plan.Filed) { "normaler Weg ($(@($way.Kinds | ForEach-Object Name) -join ', ')) ohne abgelegten Plan" }) }
    foreach ($c in $way.Checks) {
        if ($c -ceq $SprintPlanCheck) {
            $shas = @(Get-SprintPlanVersions $pk | ForEach-Object Sha)
            $ok = @(Get-SprintPlanEvidence $pk | Where-Object { $shas -ccontains $_.plan_sha256 }).Count
            & $add "beleg $c" $(if (-not $ok) { 'kein Beleg der Prüfung Plan zu einer abgelegten Fassung' })
        } else { & $add "beleg $c" (Test-SprintCovered $pk $def $c $start $head $own) }
    }
    if ($way.PlanCard -or ($plan -and $plan.CardByLines)) {
        $why = @($(if ($way.PlanCard) { "riskant ($($way.RiskyKinds -join ', '))" }), $(if ($plan -and $plan.CardByLines) { 'Kosten oder Abweichung' }) | Where-Object { $_ }) -join ', '
        $fr = if ($plan) { Read-SprintJson (Join-Path $pk.Dir "freigabe-$($plan.Sha.Substring(0, 12)).json") }
        & $add 'freigabe' $(if (-not $plan -or -not $plan.Filed) { "Ja des Owners nötig ($why), aber kein abgelegter Plan" } elseif (-not $fr -or $fr.plan_sha256 -cne $plan.Sha) { "Ja des Owners zur Fassung $($plan.Sha.Substring(0, 12)) fehlt ($why)" })
    }
    $wissen = @(Get-KnowledgeFindings -RepoDir $pk.Main -Range "$base..$head" -Def $def)
    & $add 'wissen' $(if ($wissen.Count) { "neuer Satz zum Ablauf in Wissen (gehört in die Zone): $(@($wissen | Select-Object -First 5 | ForEach-Object { "$($_.File):$($_.Line) '$($_.Word)'" }) -join ', ')" })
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
    $plan = Get-SprintCurrentPlan $pk $def
    $L.Add("- Plan: $(if ($plan) { "``$((Resolve-Path -LiteralPath $pk.PlanPath).Path)``, Fassung $($plan.Sha.Substring(0, 12))" } else { 'keiner abgelegt' })")
    $L.Add(''); $L.Add('## Weg'); $L.Add('')
    if ($m.Way) { foreach ($x in (Format-SprintWay $m.Way)) { $L.Add($x) } } else { $L.Add('nicht berechenbar (siehe Vorschau)') }
    $L.Add(''); $L.Add('## Belege'); $L.Add('')
    $any = $false
    foreach ($c in @((Get-SprintWayDef $def).evidence | ForEach-Object { "$($_.check)" }) + $SprintFormOnlyChecks) {
        if ($c -ceq $SprintPlanCheck) {
            $pl = @(Get-SprintPlanEvidence $pk | Sort-Object { [int]$_.runde })
            foreach ($b in $pl) { $any = $true; $L.Add("- plan Runde $($b.runde): Fassung $($b.plan_sha256.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), offen $($b.offen) ($($b.geschrieben))") }
            if ($pl.Count -gt 2) { $L.Add("- plan: $($pl.Count) Runden, mehr als zwei") }
            continue
        }
        foreach ($b in @(Get-SprintCodeEvidence $pk $c)) { $any = $true; $L.Add("- $c $($b.von.Substring(0, 12))..$($b.bis.Substring(0, 12)): Funde $($b.funde), abgelehnt $($b.abgelehnt), erledigt $([int]$b.erledigt) von $([int]$b.offen_vorher), offen $($b.offen) ($($b.geschrieben))") }
    }
    foreach ($f in @(Get-SprintEvidenceList $pk '^freigabe-[0-9a-f]{12}\.json\z')) { $any = $true; $L.Add("- Freigabe des Owners: Fassung $($f.plan_sha256.Substring(0, 12)) ($($f.geschrieben))") }
    if (-not $any) { $L.Add('keine') }
    $L.Add(''); $L.Add('## Geänderte Dateien'); $L.Add('')
    if ($m.Changed.Count) { foreach ($c in $m.Changed) { $L.Add("- $($c.Status) $($c.Path)") } } else { $L.Add('keine') }
    $L.Add(''); $L.Add('## Vorschau, nicht die Prüfung der Leitung (Code aus dem Arbeitsordner)'); $L.Add('')
    foreach ($r in $m.Results) { $L.Add("- $($r.Punkt): $(if ($r.Ok) { 'würde durchgehen' } else { "würde abgelehnt: $($r.Grund)" })") }
    $L.Add(''); $L.Add('## Offen'); $L.Add('')
    $offen = if ($OffenFile) {
        if (-not [System.IO.File]::Exists($OffenFile)) { throw "Datei für Offen fehlt: $OffenFile" }
        [System.IO.File]::ReadAllText($OffenFile, $SprintUtf8).Replace("`r`n", "`n").TrimEnd("`n")
    }
    $L.Add($(if ("$offen".Trim()) { $offen } else { 'nichts' }))
    return (($L -join "`n") + "`n")
}
