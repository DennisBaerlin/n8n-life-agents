#Requires -Version 7.6
# sprint_collect.ps1 -- Sammel-Zweig eines Sprints (config/process.json collect, Weg work.8): Pakete werden nach ihrer Pruefung per
# Merge eingespielt, am Sprint-Ende geht der Sammel-Zweig mit einer Anfrage und einem Ja des Owners nach main. Dot-sourcen (bringt
# scripts/lib/sprint_evidence.ps1 und merge_record.ps1 mit). Bedienung: scripts/dev/sprint_merge.ps1 (-Text, -Rebuild, -Final) und
# scripts/dev/sprint_merge_check.ps1 -Final. Test: scripts/dev/sprint_collect_test.ps1, Ablauf in scripts/dev/sprint_merge_test.ps1.
#
# Namen: der erste Sammel-Zweig heisst wie collect.branch (integ/<sprint>), jeder Neu-Aufbau <name>-<k> (k = 2, 3, ...); der aktuelle
# ist der mit dem groessten k. Ein Neu-Aufbau legt einen neuen Zweig an statt den alten umzuschreiben: kein Force-Push, und der Zweig
# traegt nur Merges, die ratchet_guard gegen alle Eltern prueft (ein git revert waere ein Commit mit Regel-Zeilen und verlangte je
# Ruecknahme ein neues Owner-Wort).
# Jeder Commit der ersten Eltern-Linie seit main ist ein Merge mit der Zeile "Collect-Package: <sprint>-<paket> <kopf40>"; daraus liest
# alles hier, welche Pakete mit welchem Kopf drin sind (ein wieder eingespieltes Paket zaehlt mit seinem letzten Kopf).
# Gemerged wird im Ordner <Haupt-Checkout>\.claude\worktrees\lead-collect, losgeloest (detached): Der Zweig bekommt seinen neuen Kopf erst
# per update-ref, wenn Merge und Nachtrag gelungen sind; scheitert ein Schritt, bleibt der Zweig, wie er war.
# Ablage je Paket in .claude/sprint/belege/<sprint>/<paket>/: collect-<kopf12>.json (Beleg des Einspielens) und collect-text-<kopf12>.md
# (Satz heute -> kuenftig der Leitung). Der Sammel-Zweig selbst hat den Ordner collect.branch (Paket-Namen haben keinen Punkt):
# einspielen-<kopf12>.json mit Ziel main (scripts/lib/merge_record.ps1, die Einspiel-Sperre R13 liest jeden Ordner) und
# request-<kopf12>.md (Text der Anfrage). Liegt dort ein Beleg mit Ziel main, ist der Sprint eingefroren: Es kommt kein Paket mehr
# hinein, das noch nie eingespielt war; ein herausgenommenes darf repariert zurueck.

. (Join-Path $PSScriptRoot 'sprint_evidence.ps1')
. (Join-Path $PSScriptRoot 'merge_record.ps1')

$SprintCollectDirName = 'collect.branch'
$SprintCollectTrailerRx = '(?m)^Collect-Package: (?<sprint>s[0-9]{1,3})-(?<paket>[a-z0-9][a-z0-9-]{0,11}) (?<head>[0-9a-f]{40})\s*$'
$SprintCollectNotCheckedRx = '^(Nicht geprüft|Nicht gelesen):'

# $null, solange der Sprint vor collect.from_sprint liegt (alter Weg: je Paket eine Anfrage nach main); sonst der Grundname des Zweigs.
function Get-SprintCollectBase($Def, [string]$Sprint) {
    $c = $Def.collect
    if (-not $c -or $Sprint -cnotmatch '^s(?<n>[0-9]{1,3})\z') { return $null }
    if ([int]$Matches.n -lt [int]$c.from_sprint) { return $null }
    return ("$($c.branch)".Replace('<sprint>', $Sprint))
}

# Vorhandene Sammel-Zweige des Sprints, aeltester zuerst: Name, K, Head.
function Get-SprintCollectBranches([string]$Main, [string]$Base) {
    $rows = @(Invoke-SprintGit $Main @('for-each-ref', '--format=%(refname:short)%09%(objectname)', "refs/heads/$Base", "refs/heads/$Base-*"))
    $out = foreach ($r in $rows) {
        $name, $sha = "$r".Split("`t")
        $k = if ($name -ceq $Base) { 1 } elseif ($name.StartsWith("$Base-", [StringComparison]::Ordinal) -and $name.Substring($Base.Length + 1) -cmatch '^[1-9][0-9]{0,2}\z') { [int]$name.Substring($Base.Length + 1) } else { 0 }
        if ($k -ge 1) { [pscustomobject]@{ Name = $name; K = $k; Head = $sha } }
    }
    return @($out | Sort-Object K)
}

function Get-SprintCollectNextName([string]$Base, [object[]]$Branches) {
    if (-not $Branches.Count) { return $Base }
    return "$Base-$([int]$Branches[-1].K + 1)"
}

# Commits der ersten Eltern-Linie von $Tip seit $MainHead, aeltester zuerst. Packages: je Paket der letzte Kopf (Reihenfolge des ersten
# Einspielens); Bad: Commits ohne Merge oder ohne Zeile Collect-Package.
function Get-SprintCollectPackages([string]$Main, [string]$Tip, [string]$MainHead) {
    $raw = @(Invoke-SprintGit $Main @('log', '--first-parent', '--reverse', '--format=%H%x1f%P%x1f%B%x1e', $Tip, "^$MainHead")) -join "`n"
    $pk = [ordered]@{}; $bad = [System.Collections.Generic.List[string]]::new(); $all = [System.Collections.Generic.List[object]]::new()
    foreach ($rec in $raw.Split([char]0x1e)) {
        $parts = $rec.Trim("`r", "`n").Split([char]0x1f)
        if ($parts.Count -lt 3 -or $parts[0] -cnotmatch '^[0-9a-f]{40}\z') { continue }
        $m = [regex]::Match($parts[2], $SprintCollectTrailerRx)
        if (@($parts[1].Trim().Split(' ')).Count -lt 2 -or -not $m.Success) { $bad.Add($parts[0]); continue }
        $o = [pscustomobject]@{ Sprint = $m.Groups['sprint'].Value; Paket = $m.Groups['paket'].Value; Head = $m.Groups['head'].Value; Merge = $parts[0] }
        $all.Add($o); $pk[$o.Paket] = $o
    }
    return [pscustomobject]@{ Packages = @($pk.Values); All = $all.ToArray(); Bad = $bad.ToArray() }
}

function Get-SprintCollectRecordDir([string]$Main, [string]$Sprint) { return (Get-SprintEvidenceDir $Main $Sprint $SprintCollectDirName) }
function Get-SprintCollectEvidencePath([string]$Main, [string]$Sprint, [string]$Paket, [string]$Head, [string]$Kind = 'collect') {
    $ext = if ($Kind -ceq 'collect-text') { 'md' } else { 'json' }
    return (Join-Path (Get-SprintEvidenceDir $Main $Sprint $Paket) "$Kind-$($Head.Substring(0, 12)).$ext")
}

# Eingefroren, sobald fuer einen Sammel-Zweig des Sprints ein Beleg mit Ziel main liegt (Anfrage vorbereitet).
function Test-SprintCollectFrozen([string]$Main, [string]$Sprint) {
    $d = Get-SprintCollectRecordDir $Main $Sprint
    return ([System.IO.Directory]::Exists($d) -and @([System.IO.Directory]::GetFiles($d, 'einspielen-*.json')).Count -gt 0)
}
function Test-SprintCollectEverIn([string]$Main, [string]$Sprint, [string]$Paket) {
    $d = Get-SprintEvidenceDir $Main $Sprint $Paket
    return ([System.IO.Directory]::Exists($d) -and @([System.IO.Directory]::GetFiles($d, 'collect-*.json')).Count -gt 0)
}

# Ordner lead-collect losgeloest auf $Commit; legt ihn an. Wirft, wenn er uncommittete Aenderungen hat: Dort arbeitet niemand von Hand.
function Initialize-SprintCollectWorktree([string]$Main, [string]$Commit) {
    $wt = [System.IO.Path]::GetFullPath((Join-Path $Main '.claude\worktrees\lead-collect'))
    $known = @(Invoke-SprintGit $Main @('worktree', 'list', '--porcelain') | Where-Object { "$_" -match '^worktree (.+)$' -and [System.IO.Path]::GetFullPath($Matches[1]) -eq $wt }).Count
    if (-not $known) {
        if ([System.IO.Directory]::Exists($wt)) { throw "Ordner $wt liegt da, ist aber kein Arbeitsordner von git: prüfen, dann entfernen." }
        $null = Invoke-SprintGit $Main @('worktree', 'prune')
        $null = Invoke-SprintGit $Main @('worktree', 'add', '-q', '--detach', $wt, $Commit)
        return $wt
    }
    $dirty = @(Invoke-SprintGit $wt @('status', '--porcelain'))
    if ($dirty.Count) { throw "Sammel-Ordner $wt hat $($dirty.Count) uncommittete Änderung(en); dort wird nie von Hand gearbeitet: prüfen, dann git -C $wt reset --hard" }
    $null = Invoke-SprintGit $wt @('checkout', '-q', '--detach', $Commit)
    return $wt
}

# Spielt $Head im Ordner $Wt (losgeloest) per --no-ff ein; Haken laufen. Haben Haken nach dem Merge Dateien geaendert (post-merge
# erzeugt Kataloge neu), kommen sie per --amend in denselben Merge. Ergebnis: Ok, Commit oder Reason; bei Fehler steht der Ordner
# wieder auf dem Stand davor.
function Invoke-SprintCollectMerge([string]$Wt, [string]$Head, [string]$Message) {
    $before = "$(Invoke-SprintGit $Wt @('rev-parse', 'HEAD'))".Trim()
    $fail = { param($Why)
        $null = & git -C $Wt rev-parse -q --verify MERGE_HEAD 2>$null
        if ($LASTEXITCODE -eq 0) { $null = & git -C $Wt merge --abort 2>&1 }
        $null = & git -C $Wt reset -q --hard $before 2>&1
        return [pscustomobject]@{ Ok = $false; Commit = $null; Reason = $Why; Added = @() }
    }
    # Ohne diese Pruefung meldete git "Already up to date" mit Exit 0, und ein Beleg zeigte auf einen Merge, den es nicht gibt.
    if (Test-SprintAncestor $Wt $Head $before) { return [pscustomobject]@{ Ok = $false; Commit = $null; Reason = "Kopf $($Head.Substring(0, 12)) ist schon enthalten"; Added = @() } }
    $out = @(& git -C $Wt merge -q --no-ff --log -m $Message $Head 2>&1 | ForEach-Object { "$_" })
    $mergeExit = $LASTEXITCODE
    if ($mergeExit -ne 0) {
        $conf = @(& git -C $Wt diff --name-only --diff-filter=U 2>$null)
        $why = if ($conf.Count) { "Konflikt in $($conf -join ', ')" } else { "git merge Exit $mergeExit`: $(@($out | Select-Object -First 3) -join ' | ')" }
        return (& $fail $why)
    }
    # Den Nachtrag nennt der Aufrufer Datei fuer Datei: Was ein Haken ausser neu erzeugten Katalogen hinterlaesst, faellt so auf, und
    # -Final lehnt eine Datei ausserhalb jedes Briefs ohnehin ab (Punkt dateien).
    $added = @()
    $dirty = @(& git -C $Wt status --porcelain 2>$null)
    if ($dirty.Count) {
        $null = & git -C $Wt add -A 2>&1
        $added = @(& git -C $Wt diff --cached --name-only 2>$null)
        $a = @(& git -C $Wt commit -q --amend --no-edit 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -ne 0) { return (& $fail "Nachtrag der neu erzeugten Dateien abgelehnt (git commit --amend Exit $LASTEXITCODE): $(@($a | Select-Object -First 3) -join ' | ')") }
        $left = @(& git -C $Wt status --porcelain 2>$null)
        if ($left.Count) { return (& $fail 'Ordner nach dem Nachtrag nicht sauber') }
    }
    return [pscustomobject]@{ Ok = $true; Commit = "$(Invoke-SprintGit $Wt @('rev-parse', 'HEAD'))".Trim(); Reason = $null; Added = $added }
}

function Get-SprintCollectMessage([string]$Sprint, [string]$Paket, [string]$Zweig, [string]$Head) {
    return "Collect: $Sprint-$Paket ($Zweig)`n`nCollect-Package: $Sprint-$Paket $Head"
}

# Pruefung des Sammel-Zweigs vor der Anfrage nach main. Ergebnis wie Test-SprintMerge: Results (Punkt, Ok, Grund, Note), Ok, Branch,
# Head, MainHead, Packages, Changed.
function Test-SprintCollect([string]$MainRoot, [string]$Sprint) {
    $res = [System.Collections.Generic.List[object]]::new()
    $add = { param($P, $Grund, $Note) $res.Add([pscustomobject]@{ Punkt = $P; Ok = -not $Grund; Grund = $Grund; Note = $Note }) }
    $o = [pscustomobject]@{ Results = $null; Ok = $false; Branch = $null; Head = $null; MainHead = ''; Packages = @(); Changed = @() }
    $done = { $o.Results = $res.ToArray(); $o.Ok = -not @($res | Where-Object { -not $_.Ok }).Count; $o }
    $main = Get-SprintMainRoot $MainRoot
    $def = Get-SprintMainDef $main
    $base = Get-SprintCollectBase $def $Sprint
    if (-not $base) { & $add 'sammel' "Sprint $Sprint liegt vor collect.from_sprint ($($def.collect.from_sprint)); dort geht jedes Paket einzeln nach main"; return (& $done) }
    $br = @(Get-SprintCollectBranches $main $base)
    if (-not $br.Count) { & $add 'sammel' "kein Sammel-Zweig $base"; return (& $done) }
    $o.Branch = $br[-1].Name; $o.Head = $br[-1].Head
    $mh = Get-SprintMainHead $main
    $o.MainHead = $mh.Head
    if (-not $mh.Head) { & $add 'main' 'weder origin/main noch main gefunden'; return (& $done) }
    & $add 'main' $(if (-not (Test-SprintAncestor $main $mh.Head $o.Head)) { "$($o.Branch) enthält den Kopf von main ($($mh.Head.Substring(0, 12)), $($mh.Ref)) nicht; neu aufbauen: .\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Rebuild" })
    $c = Get-SprintCollectPackages $main $o.Head $mh.Head
    $o.Packages = $c.Packages
    $foreign = @($c.All | Where-Object { $_.Sprint -cne $Sprint } | ForEach-Object { "$($_.Sprint)-$($_.Paket)" })
    & $add 'kette' $(if ($c.Bad.Count) { "kein Skript-Merge (Zeile Collect-Package fehlt oder kein Merge): $(@($c.Bad | ForEach-Object { $_.Substring(0, 12) }) -join ', ')" } elseif ($foreign.Count) { "Paket eines anderen Sprints: $($foreign -join ', ')" })
    if (-not $c.Packages.Count) { & $add 'pakete' 'kein Paket eingespielt'; return (& $done) }
    $miss = @(foreach ($p in $c.Packages) {
            foreach ($k in 'collect', 'collect-text') { if (-not [System.IO.File]::Exists((Get-SprintCollectEvidencePath $main $Sprint $p.Paket $p.Head $k))) { "$($p.Paket) ($k-$($p.Head.Substring(0, 12)))" } }
        })
    & $add 'pakete' $(if ($miss.Count) { "Beleg oder Text des Einspielens fehlt: $($miss -join ', ')" })

    $mb = "$(Invoke-SprintGit $main @('merge-base', $o.Head, $mh.Head))".Trim()
    $o.Changed = @(Get-SprintChanged $main $mb $o.Head)
    $briefs = @(foreach ($p in $c.Packages) { try { (Get-SprintPackage $main $Sprint $p.Paket).Brief } catch { $null } })
    $rx = @($briefs | Where-Object { $_ } | ForEach-Object { $_.files } | ForEach-Object { ConvertTo-CiGlobRegex "$_" })
    $named = @($briefs | Where-Object { $_ } | ForEach-Object { $_.protected_files })
    $outside = @($o.Changed | Where-Object { $p = $_.Path; -not @($rx | Where-Object { $p -cmatch $_ }).Count } | ForEach-Object { $_.Path })
    & $add 'dateien' $(if ($outside.Count) { "in keinem Brief eines eingespielten Pakets: $($outside -join ', ')" })
    $unnamed = @($o.Changed | Where-Object { (Test-ProtectedPath $_.Path $def) -and $named -cnotcontains $_.Path } | ForEach-Object { $_.Path })
    & $add 'zone' $(if ($unnamed.Count) { "geschützte Zone ohne Nennung in einem Brief: $($unnamed -join ', ')" })
    return (& $done)
}

# Letzter Beleg je Pruefung eines Pakets samt Bericht (.md daneben): plan nach Runde, die anderen nach Schreibzeit.
function Get-SprintCollectChecks($Pk) {
    if (-not [System.IO.Directory]::Exists($Pk.Dir)) { return @() }
    $rows = foreach ($f in [System.IO.Directory]::GetFiles($Pk.Dir, '*.json')) {
        $n = [System.IO.Path]::GetFileName($f)
        if ($n -cmatch '^plan-[0-9a-f]{12}-[0-9]+\.json\z') { $check = 'plan' }
        elseif ($n -cmatch '^(?<c>[a-z0-9_-]+?)-[0-9a-f]{40}\.json\z') { $check = $Matches.c }
        else { continue }
        $j = Read-SprintJson $f
        $md = [System.IO.Path]::ChangeExtension($f, '.md')
        [pscustomobject]@{ Check = $check; Json = $j; Md = $(if ([System.IO.File]::Exists($md)) { $md }); At = "$($j.geschrieben)" }
    }
    return @($rows | Group-Object Check | Sort-Object Name | ForEach-Object { $_.Group | Sort-Object At | Select-Object -Last 1 })
}

# Text der Sammel-Anfrage nach main: oben der Zweig, darunter je Paket Satz heute -> kuenftig, Pruefungen, was nicht geprueft wurde,
# Liste und Vorrunde (Get-SprintRequestText); am Ende je Datei der Zone Zahl und Wortlaut der geaenderten Zeilen.
function Get-SprintCollectText([string]$MainRoot, [string]$Sprint, $Check) {
    $main = Get-SprintMainRoot $MainRoot
    $def = Get-SprintMainDef $main
    $L = [System.Collections.Generic.List[string]]::new()
    $in = @($Check.Packages | ForEach-Object Paket)
    # Herausgenommen = einmal eingespielt, jetzt nicht drin und auch nicht selbst nach main gegangen (-Ahead).
    $out = @((Read-SprintRegister $main $Sprint).pakete | Where-Object { $_ -and "$($_.paket)" -cnotin $in -and (Test-SprintCollectEverIn $main $Sprint "$($_.paket)") } |
            Where-Object { $h = "$((Get-SprintPackage $main $Sprint "$($_.paket)").Entry.branch)"; -not $h -or -not ($t = "$(& git -C $main rev-parse --verify --quiet "refs/heads/$h^{commit}" 2>$null)".Trim()) -or -not (Test-SprintAncestor $main $t $Check.MainHead) } |
            ForEach-Object { "$Sprint-$($_.paket)" })
    $L.Add("Sammel-Anfrage $Sprint`: $($Check.Branch) bei $($Check.Head.Substring(0, 12)), geprüft gegen main $($Check.MainHead.Substring(0, 12))")
    $L.Add("Pakete: $($in.Count); herausgenommen: $(if ($out.Count) { $out -join ', ' } else { 'keine' })")
    foreach ($p in $Check.Packages) {
        $pk = Get-SprintPackage $main $Sprint $p.Paket
        $ev = Read-SprintJson (Get-SprintCollectEvidencePath $main $Sprint $p.Paket $p.Head)
        $L.Add(''); $L.Add("## $Sprint-$($p.Paket)"); $L.Add('')
        $L.Add("- Zweig $($ev.zweig), Kopf $($p.Head.Substring(0, 12)), im Sammel-Zweig als $($p.Merge.Substring(0, 12))")
        $L.Add('- Heute → künftig:')
        foreach ($t in (Read-SprintText (Get-SprintCollectEvidencePath $main $Sprint $p.Paket $p.Head 'collect-text')).TrimEnd("`n").Split("`n")) { $L.Add("  $t") }
        $checks = @(Get-SprintCollectChecks $pk)
        $L.Add("- Prüfungen: $(if (-not $checks.Count) { 'keine Belege' })")
        foreach ($c in $checks) {
            $j = $c.Json
            $L.Add($(if ($c.Check -ceq 'plan') { "  - plan Runde $($j.runde): Funde $($j.funde), abgelehnt $($j.abgelehnt), offen $($j.offen)" }
                    else { "  - $($c.Check) bis $("$($j.bis)".Substring(0, 12)): Funde $($j.funde), abgelehnt $($j.abgelehnt), erledigt $([int]$j.erledigt), offen $($j.offen)" }))
        }
        $not = @(foreach ($c in $checks) { if ($c.Md) { foreach ($ln in (Read-SprintText $c.Md).Split("`n")) { if ($ln -cmatch $SprintCollectNotCheckedRx) { "  - $($c.Check): $($ln.Trim())" } } } })
        $L.Add("- Nicht geprüft:$(if (-not $not.Count) { ' nichts genannt' })"); foreach ($n in $not) { $L.Add($n) }
        foreach ($r in (Get-SprintRequestText $pk "$($pk.Brief.start.commit)" $p.Head).TrimEnd("`n").Split("`n")) { $L.Add("- $($r.TrimStart('- '))") }
    }
    $zone = @($Check.Changed | Where-Object { Test-ProtectedPath $_.Path $def })
    $L.Add(''); $L.Add('## Geschützte Zone: geänderte Zeilen'); $L.Add('')
    $mb = "$(Invoke-SprintGit $main @('merge-base', $Check.Head, $Check.MainHead))".Trim()
    foreach ($x in (Get-SprintCollectZoneLines $main $mb $Check.Head @($zone | ForEach-Object Path))) { $L.Add($x) }
    return (($L -join "`n") + "`n")
}

# Je Datei der Zone Zahl und Wortlaut der geaenderten Zeilen: Das eine Ja zu main soll nicht weniger zeigen als die Anfragen je Paket.
function Get-SprintCollectZoneLines([string]$Main, [string]$From, [string]$To, [string[]]$Paths) {
    if (-not $Paths.Count) { return @('keine') }
    return @(foreach ($p in $Paths) {
            $ns = "$(Invoke-SprintGit $Main @('diff', '--numstat', $From, $To, '--', $p))".Trim().Split("`t")
            "- $p (+$($ns[0]) −$($ns[1]))"
            # Erst ab dem ersten @@: Eine Zeile "-- x" erscheint entfernt als "--- x" und saehe sonst aus wie der Datei-Kopf.
            $body = $false
            $d = @(foreach ($x in @(Invoke-SprintGit $Main @('diff', '-U0', '--no-color', $From, $To, '--', $p))) {
                    if ("$x".StartsWith('@@', [StringComparison]::Ordinal)) { $body = $true } elseif ($body -and "$x" -cmatch '^[+-]') { "$x" }
                })
            if ($d.Count) { '  ```diff'; foreach ($x in $d) { "  $x" }; '  ```' }
        })
}
