#Requires -Version 7.6
# rule_guards.ps1 -- Sperren fuer Shell-Befehle zu den Regeln der Root-CLAUDE.md: Claude merkt am Ort des Fehlers, was fehlt.
# Schutz gegen Vergessen, nicht gegen Absicht; Textabgleich wie alle Shell-Waechter.
#   R13 Einspielen: eine Anfrage nach main kommt nur ueber scripts/dev/pr_merge.ps1 -Pr <n> -Head <sha40> hinein. Das Skript prueft
#                 selbst: Owner-Ja an genau diesem Kopf, clean, kein Entwurf. gh pr merge nach main ist gesperrt (gh spielt auch bei
#                 unstable ein), --auto erst recht (GitHub spielte nach Nachschub und neuem Ja einen ungeprueften Kopf ein); frei
#                 bleibt nur --disable-auto. Ein lokales git merge in main (Vorspulen des Haupt-Ordners) bleibt frei: Den Push nach
#                 main sperrt R12b.
#   R6 Gates:     --no-verify samt Abkuerzungen (commit/push/merge/pull/am/rebase), git commit -n, core.hooksPath umstellen (-c, config, Umgebung), SKIP=<hook> vor commit/push/merge/pull
#                 -> immer gesperrt.
#   R12b Push:    git push nach main/master oder eines Tags -> Owner-Vermerk push fuer genau diesen Commit; --tags/--all/--mirror
#                 gesperrt (Tags einzeln). Arbeits-Branches bleiben frei (stehende Owner-Freigabe).
#   R14 Proxmox:  ssh/scp/sftp/rsync/plink/pscp auf eine Adresse aus .local/proxmox_hosts.txt nur aus der Session in
#                 .local/proxmox_operator_session.txt. Ohne Adresse in der Liste ist jeder Befehl mit einem dieser Programme gesperrt.
#   R15 Zweige:   Ein Zweig aus .local/protected-branches.txt wird nie hochgeladen (auch nicht unter anderem Namen oder als Teil eines
#                 anderen Zweigs), geloescht, umbenannt oder ueberschrieben. Ohne lesbare Liste kein Hochladen und kein Loeschen.
#                 Den Weg ueber scripts/dev/push_branch.ps1 prueft das Skript selbst.
# Fehlt eine Liste, sperren R14 und R15 nur auf der Owner-Maschine (Test-OwnerMachine): Mitwirkende und CI haben keine.
# Die Pruef-Funktionen bekommen Git-Abfragen als Scriptblocks (testbar ohne Repo); Invoke-RuleGuards baut die echten.
# Verdrahtung: .claude/hooks/enforce_owner_rules.ps1 im Shell-Waechter-Verteiler (.claude/hooks/lib/guard_dispatch.ps1).
# Tests: scripts/dev/rule_guards_test.ps1 (Regeln), scripts/dev/owner_rules_hook_test.ps1 (Weg ueber das Tor).

. (Join-Path $PSScriptRoot 'owner_vermerk.ps1')
. (Join-Path $PSScriptRoot 'owner_machine.ps1')
. (Join-Path $PSScriptRoot 'ui_text_review.ps1')
. (Join-Path $PSScriptRoot 'github_runs.ps1')

$script:ProtectedMergeTarget = '^(main|master)$'

# Nutzer-Oberflaeche: was der Owner sieht. Alle Nutzer-Texte (Test-UiTextPath) und dazu Stile und Bilder von Mini-App, Wizard
# und Desktop, App-Funktionen und die Doku-Site.
function Test-UiSurfacePath([string]$Path) {
    $p = $Path -replace '\\', '/'
    if (Test-UiTextPath $p) { return $true }
    if ($p -match '^packages/[^/]+/build/app/') { return $true }
    if ($p -match '^packages/[^/]+/db/migrations/R__fn_app_[^/]+\.sql$') { return $true }
    if ($p -match '^provisioning/wizard/(ui/|flow\.js$)') { return $true }
    if ($p -match '^provisioning/desktop/ui/') { return $true }
    return ($p -match '^docs/site/(content|layouts|static|assets)/')
}

# Zerlegt einen Befehlstext in Teilbefehle (; & && || | ( ) Block-Klammern und Zeilenende ausserhalb von Anfuehrungszeichen) und diese
# in Woerter. Ein Befehl als Text fuer eine weitere Shell (pwsh -c "...", bash -lc '...', cmd /c "...", eval, iex) wird mit zerlegt.
# Eine geschweifte Klammer trennt nur als Block-Anfang: HEAD@{1}, ${x}, x^{commit} und {} bleiben Teil ihres Worts.
$script:GuardBlockStart = '(?<![@$^\w/.\-:{])\{(?!\})'
# Klammer-Ersetzung $( ) mit beliebig tiefen Klammern; in doppelter Anfuehrung darf sie selbst Anfuehrungszeichen enthalten.
$script:GuardSubst = '\$\((?<sub>(?>[^()]+|\((?<d>)|\)(?<-d>))*(?(d)(?!)))\)'
$script:GuardTokens = '"(?>' + $script:GuardSubst + '|[^"])*"|''[^'']*''|&&|\|\||[;|\n&()]|' + $script:GuardBlockStart + '|(?:(?!' + $script:GuardBlockStart + ')[^\s;|"''&()])+'
function Split-GuardCommand([string]$Command, [int]$Depth = 0) {
    $out = @(); $cur = @(); $prev = $null; $skipTarget = $false
    # Fortsetzungszeile (\ in bash, Backtick in PowerShell) und Umleitung auf einen anderen Kanal (2>&1) trennen keinen Befehl. Ein \ ohne
    # Leerraum davor ist das Ende eines Windows-Pfads. Die Ersetzung durch den aktuellen Zweig ist fuer git dasselbe wie HEAD.
    $here = '\$\(\s*git\s+(?:branch\s+--show-current|rev-parse\s+--abbrev-ref\s+HEAD)\s*\)'
    $text = $Command -replace '(?<=\s)\\\r?\n|`\r?\n', ' ' -replace '[\d*]?>&\d', ' ' -replace "`"$here`"|$here", 'HEAD'
    foreach ($m in [regex]::Matches($text, $script:GuardTokens)) {
        $v = $m.Value
        if ($v -in @('&&', '||', ';', '|', "`n", '&', '(', ')', '{')) { if ($cur.Count) { $out += , $cur }; $cur = @(); $prev = $null; $skipTarget = $false; continue }
        if ($skipTarget) { $skipTarget = $false; continue }
        $quoted = $v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))
        if ($quoted) { $v = $v.Substring(1, $v.Length - 2) }
        else {
            # Umleitung in eine Datei gehoert nicht zu den Argumenten; das Ziel steht am selben oder am naechsten Wort.
            if ($v -match '^([^>]*)>>?(.*)$' -or $v -match '^()<(?!<)(.*)$') { $v = $Matches[1] -replace '^[\d*]$', ''; $skipTarget = -not $Matches[2] }
            if ($v -notmatch '\{') { $v = $v.TrimEnd('}') }
            if (-not $v) { continue }
        }
        # Doppelte Anfuehrung fuehrt $( ) aus. Mit Heredoc darin ist der Inhalt Text (Commit-Nachricht), kein Befehl.
        if ($m.Value[0] -eq '"' -and $quoted -and $Depth -lt 2 -and $v -notmatch '<<') {
            foreach ($sub in [regex]::Matches($v, $script:GuardSubst)) { foreach ($inner in (Split-GuardCommand $sub.Groups['sub'].Value ($Depth + 1))) { $out += , $inner } }
        }
        if ($quoted -and $Depth -lt 2 -and $prev -match '^(/c|-command|-[a-z]{0,3}c|eval|iex|Invoke-Expression)$') {
            foreach ($inner in (Split-GuardCommand $v ($Depth + 1))) { $out += , $inner }
        }
        $cur += $v; $prev = $v
    }
    if ($cur.Count) { $out += , $cur }
    # Komma: sonst rollt PowerShell eine Liste mit nur einem Teilbefehl in dessen Woerter auf.
    return , $out
}

# git-Aufruf in einem Teilbefehl: @{Sub; Args; Config} oder $null. Globale Optionen (-C <dir>, -c <k=v>) vor dem Unterbefehl.
function Get-GitInvocation([string[]]$Tokens) {
    $i = 0
    while ($i -lt $Tokens.Count -and $Tokens[$i] -notmatch '^(.*[\\/])?git(\.exe)?$') { $i++ }
    if ($i -ge $Tokens.Count) { return $null }
    $i++; $config = @(); $dir = $null; $gitDir = $false
    while ($i -lt $Tokens.Count) {
        $t = $Tokens[$i]
        if ($t -match '^--git-dir(=|$)') { $gitDir = $true }
        # -c (Einstellung) und -C (Ordner) unterscheiden sich nur in der Schreibweise: Vergleiche mit -cin/-ceq.
        if ($t -cin @('-C', '-c', '--git-dir', '--work-tree', '--namespace')) {
            if ($t -ceq '-c' -and $i + 1 -lt $Tokens.Count) { $config += $Tokens[$i + 1] }
            if ($t -ceq '-C' -and $i + 1 -lt $Tokens.Count) { $dir = $Tokens[$i + 1] }
            $i += 2; continue
        }
        if ($t -match '^--(git-dir|work-tree|namespace)=') { $i++; continue }
        if ($t.StartsWith('-')) { $i++; continue }
        break
    }
    if ($i -ge $Tokens.Count) { return $null }
    return @{ Sub = $Tokens[$i]; Args = @($Tokens | Select-Object -Skip ($i + 1)); Config = $config; Dir = $dir; GitDir = $gitDir }
}

# Mit $ResolveDir { param($path, $base) -> voller Pfad oder $false } traegt jeder Aufruf WorkDir: den Ordner nach cd/Set-Location und -C,
# $null = Arbeitsordner der Session, $false = nicht erkennbar (Variable, fehlender Ordner, --git-dir).
function Get-GitCalls([string]$Command, [scriptblock]$ResolveDir) {
    $calls = @(); $cwd = $null
    foreach ($t in (Split-GuardCommand $Command)) {
        if ($ResolveDir -and $t[0] -in @('cd', 'chdir', 'sl', 'Set-Location', 'pushd', 'Push-Location')) {
            $to = @($t | Select-Object -Skip 1 | Where-Object { -not $_.StartsWith('-') }) | Select-Object -Last 1
            $cwd = if ($to) { & $ResolveDir $to $cwd } else { $false }
            continue
        }
        $g = Get-GitInvocation $t
        if (-not $g) { continue }
        if ($ResolveDir) { $g.WorkDir = if ($g.GitDir) { $false } elseif ($g.Dir) { & $ResolveDir $g.Dir $cwd } else { $cwd } }
        $calls += , $g
    }
    return $calls
}

# Ziele eines git push: @{ Bulk; Delete; Remote; Specs = @(@{ Src; Dst }) }. Ohne Refspec gilt HEAD; Src leer heisst loeschen.
function Get-PushSpecs($Git) {
    $r = @{ Bulk = $null; Delete = $false; Remote = 'origin'; Specs = @() }
    $pos = @(); $skipNext = $false
    foreach ($a in $Git.Args) {
        if ($skipNext) { $skipNext = $false; continue }
        if ($a -in @('--tags', '--all', '--branches', '--mirror', '--follow-tags')) { $r.Bulk = $a; return $r }
        if ($a -ceq '-d' -or (Test-LongFlag $a '--delete')) { $r.Delete = $true; continue }
        if ($a -in @('--repo', '-o', '--push-option', '--receive-pack', '--exec')) { $skipNext = $true; continue }
        if ($a.StartsWith('-')) { continue }
        $pos += $a
    }
    if ($pos.Count) { $r.Remote = $pos[0] }
    $specs = if ($pos.Count -gt 1) { @($pos | Select-Object -Skip 1) } elseif ($r.Delete) { @() } else { @('HEAD') }
    foreach ($spec in $specs) {
        $s = $spec.TrimStart('+')
        if ($s -match '^(.*?):(.*)$') { $src = $Matches[1]; $dst = $Matches[2] } else { $src = $s; $dst = $s }
        if ($r.Delete) { $dst = $src; $src = '' }
        $r.Specs += @{ Src = $src; Dst = $dst }
    }
    return $r
}

# git nimmt jede eindeutige Abkuerzung einer langen Option an; kuerzer als --xx ist bei keiner der hier gesuchten eindeutig.
function Test-LongFlag([string]$Arg, [string]$Full) {
    return $Arg.Length -ge 4 -and $Full.StartsWith($Arg, [StringComparison]::Ordinal)
}

function Test-NoVerifyRule([string]$Command) {
    $calls = @(Get-GitCalls $Command)
    # prek/pre-commit lassen per SKIP=<hook-id> oder PREK_SKIP (prek) einzelne Pruefungen aus (bash-Praefix oder $env:... vor dem
    # git-Aufruf); merge und pull loesen pre-merge-commit aus.
    if (@($calls | Where-Object { $_.Sub -in @('commit', 'push', 'merge', 'pull') }).Count -and $Command -match '(^|[\s;&|(])((PREK_)?SKIP=|\$env:(PREK_)?SKIP\s*=)') {
        return 'GATE-SPERRE: SKIP=<hook> laesst Commit-, Merge- und Push-Pruefungen aus. Ein rotes Gate wird gefixt, nicht umgangen.'
    }
    $hooksOff = 'GATE-SPERRE: core.hooksPath umzustellen schaltet die Commit-/Push-Pruefungen ab. Ein rotes Gate wird gefixt, nicht umgangen.'
    # Dieselbe Einstellung ueber die Umgebung (GIT_CONFIG_KEY_<n>, GIT_CONFIG_PARAMETERS) oder --config-env; git vergleicht den Namen ohne Gross/Klein.
    if ($calls.Count -and $Command -match '(?i)(GIT_CONFIG_(KEY_\d+|PARAMETERS)\b[^;|\n]*|--config-env=)core\.hookspath') { return $hooksOff }
    foreach ($g in $calls) {
        if (@($g.Config | Where-Object { $_ -match '^core\.hooksPath=' }).Count) { return $hooksOff }
        # Dauerhaft setzen: git config [--local|-f <datei>|...] core.hooksPath <wert>, also der Name mit einem Wert-Wort dahinter.
        # Lesen (--get, nur der Name) und --unset bleiben frei.
        if ($g.Sub -eq 'config' -and $g.Args -notcontains '--get' -and $g.Args -notcontains '--unset') {
            $plain = @($g.Args | Where-Object { -not $_.StartsWith('-') -and $_ -ne 'set' })
            $at = [Array]::FindIndex([string[]]$plain, [Predicate[string]] { param($x) $x -match '^core\.hooksPath$' })
            if ($at -ge 0 -and $at -lt $plain.Count - 1) { return $hooksOff }
        }
        if ($g.Sub -notin @('commit', 'push', 'merge', 'pull', 'am', 'rebase', 'cherry-pick', 'revert')) { continue }
        $skip = $false; $valueNext = $false
        foreach ($a in $g.Args) {
            if ($valueNext) { $valueNext = $false; continue }
            # git nimmt jede eindeutige Abkuerzung einer langen Option an (--no-veri); --no-verbose ist kein Anfang davon.
            if ($a.Length -ge 6 -and $a.StartsWith('--no-v') -and '--no-verify'.StartsWith($a)) { $skip = $true }
            # Bei commit ist -n = --no-verify, auch in Buendeln (-an); der Wert nach -m/-F/-C/-c/-t ist Text, kein Schalter.
            if ($g.Sub -eq 'commit' -and $a -cin @('-m', '-F', '-C', '-c', '-t', '--author', '--date', '--file', '--message')) { $valueNext = $true; continue }
            if ($g.Sub -eq 'commit' -and $a -cmatch '^-[a-zA-Z]*n[a-zA-Z]*$') { $skip = $true }
        }
        if ($skip) { return "GATE-SPERRE: git $($g.Sub) --no-verify ueberspringt die Pruefungen. Ein rotes Gate wird gefixt, nicht umgangen." }
    }
    return $null
}

# $ResolveCommit: { param($rev) -> voller Hash oder $null }; $IsTag: { param($name) -> bool }; $CurrentBranch: { -> Name };
# $HasVermerk: { param($art, $ref) -> bool }.
function Test-ProtectedPushRule([string]$Command, [scriptblock]$ResolveCommit, [scriptblock]$IsTag, [scriptblock]$CurrentBranch, [scriptblock]$HasVermerk) {
    foreach ($g in (Get-GitCalls $Command)) {
        if ($g.Sub -ne 'push') { continue }
        $push = Get-PushSpecs $g
        if ($push.Bulk) { return "PUSH-SPERRE: git push $($push.Bulk) schiebt mehrere Refs auf einmal. Tags und main einzeln pushen, jeweils mit Owner-Vermerk push." }
        foreach ($spec in $push.Specs) {
            $src = $spec.Src; $dst = $spec.Dst
            if ($dst -eq 'HEAD') { $dst = & $CurrentBranch }
            $isTagDst = $dst -match '^refs/tags/' -or ($dst -notmatch '^refs/' -and (& $IsTag $dst))
            $dstName = $dst -replace '^refs/(heads|tags)/', ''
            if (-not $isTagDst -and $dstName -notin @('main', 'master')) { continue }
            if (-not $src) { return "PUSH-SPERRE: Loeschen von $dstName auf dem Remote ist gesperrt." }
            $rev = if ($isTagDst -and $src -notmatch '^refs/') { "refs/tags/$($src -replace '^refs/tags/', '')" } else { $src }
            $hash = & $ResolveCommit $rev
            if (-not $hash) { return "PUSH-SPERRE: '$src' laesst sich nicht aufloesen; Push nach $dstName nur mit Owner-Vermerk push fuer einen bekannten Commit." }
            if (-not (& $HasVermerk 'push' $hash)) {
                return "PUSH-SPERRE: Push nach $dstName ($($hash.Substring(0, 8))) ohne Owner-Wort. Erst den Owner fragen; nach seinem Ja: $(Get-OwnerVermerkHint 'push' $hash)"
            }
        }
    }
    return $null
}

# Aenderung an einem geschuetzten Zweig durch einen git-Aufruf ausser push: 'delete' (auch umbenannt, ueberschrieben), 'unnamed' (Loeschen
# ohne ausgeschriebenen Namen), 'nolist' oder $null. $HeadOf { -> @{ Name; Rev } oder $false, wenn der aktuelle Zweig nicht erkennbar ist }.
function Get-BranchChange($Git, [string[]]$Names, [bool]$NoList, [scriptblock]$ResolveCommit, [scriptblock]$HeadOf) {
    $dir = if ($Git.WorkDir) { $Git.WorkDir } else { '' }
    # Der Wert einer Option ist weder Zweig noch Schalter (--sort -committerdate, --onto <neu>).
    $valued = switch ($Git.Sub) { 'branch' { '--sort', '--format' }; 'rebase' { '--onto', '-X', '-s', '-x', '--strategy', '--strategy-option', '--exec' }; 'update-ref' { '-m' } }
    $a = @(); $skipNext = $false
    foreach ($x in $Git.Args) { if ($skipNext) { $skipNext = $false } elseif ($x -cin $valued) { $skipNext = $true } else { $a += $x } }
    $pos = @($a | Where-Object { -not $_.StartsWith('-') })
    # HEAD steht hier fuer die Ersetzung durch den aktuellen Zweig (Split-GuardCommand); nicht erkennbar zaehlt als Variable.
    if ($Git.Sub -eq 'branch' -and $pos -ccontains 'HEAD') { $h = & $HeadOf; $pos = @($pos | ForEach-Object { if ($_ -cne 'HEAD') { $_ } elseif ($h) { $h.Name } else { '$' } }) }
    $opt = @($a | Where-Object { $_.StartsWith('-') })
    $has = { param($letters, $long) [bool]@($opt | Where-Object { $_ -cmatch "^-[a-zA-Z]*[$letters]" -or ($long -and (Test-LongFlag $_ $long)) }).Count }
    $hit = { param($refs) [bool]@($refs | Where-Object { $_ -and (Test-ProtectedName $Names $_) }).Count }
    # Ein nicht erkennbarer Zweig sperrt hier nicht: Nach "cd $x" waere sonst jedes git reset zu.
    $onIt = { $h = & $HeadOf; $h -and (& $hit @($h.Name)) }
    $remove = $false; $touched = @()
    switch ($Git.Sub) {
        'branch' {
            if (& $has 'dD' '--delete') { $remove = $true; $touched = $pos }
            elseif (& $has 'mM' '--move') { $touched = $pos; if ($pos.Count -eq 1 -and (& $onIt)) { return 'delete' } }
            elseif (& $has 'cC' '--copy') { $touched = @($pos | Select-Object -Last 1) }
            elseif (& $has 'f' '--force') { $touched = @($pos | Select-Object -First 1) }
        }
        'update-ref' {
            $touched = @($pos | Select-Object -First 1)
            $remove = (& $has 'd' $null) -or $opt -contains '--stdin'
        }
        { $_ -in @('checkout', 'switch', 'worktree') } {
            $letter = if ($Git.Sub -eq 'switch') { 'C' } else { 'B' }
            for ($i = 0; $i -lt $a.Count; $i++) {
                if ($a[$i] -cmatch "^-[a-zA-Z]*$letter(.*)$") { $touched += $(if ($Matches[1]) { $Matches[1] } elseif ($i + 1 -lt $a.Count) { $a[$i + 1] }) }
                elseif ($Git.Sub -eq 'switch' -and $a[$i] -match '^(--force-c[a-z]*)(?:=(.+))?$') { $touched += $(if ($Matches[2]) { $Matches[2] } elseif ($i + 1 -lt $a.Count) { $a[$i + 1] }) }
            }
        }
        { $_ -in @('fetch', 'pull') } { $touched = @($pos | Where-Object { $_ -match ':' } | ForEach-Object { ($_ -split ':')[-1] }) }
        'reset' {
            if (& $onIt) {
                $rev = (& $HeadOf).Rev
                $to = if ($pos.Count) { & $ResolveCommit ($pos[0] -replace '^(HEAD|@)(?=$|[~^])', $rev) $dir }
                if ($to -and $to -ne (& $ResolveCommit $rev $dir)) { return 'delete' }
            }
        }
        'rebase' {
            if (@($opt | Where-Object { $_ -in @('--abort', '--continue', '--quit', '--skip', '--show-current-patch') }).Count) { return $null }
            if ($pos.Count -lt 2 -and (& $onIt)) { return 'delete' }
            $touched = @($pos | Select-Object -Skip 1 -First 1)
        }
    }
    if ($remove -and $NoList) { return 'nolist' }
    if (& $hit $touched) { return 'delete' }
    if ($remove -and -not $NoList -and $Names.Count -and (-not $touched.Count -or @($touched | Where-Object { $_ -match '[$*?%`\[{]' }).Count)) { return 'unnamed' }
    return $null
}

# Zweig nach einem checkout/switch fuer die folgenden Aufrufe desselben Befehls: @{ Name; Rev }, $false = nicht erkennbar (Variable),
# $null = bleibt (Dateien, unbekannter Name).
function Get-NextHead($Git, [scriptblock]$ResolveCommit, [scriptblock]$HeadOf, [scriptblock]$CurrentBranch) {
    $a = @($Git.Args); if ($a -contains '--') { return $null }
    $dir = if ($Git.WorkDir) { $Git.WorkDir } else { '' }
    $create = if ($Git.Sub -eq 'switch') { '^(-[a-zA-Z]*[cC]|--create|--force-create|--orphan)$' } else { '^(-[a-zA-Z]*[bB]|--orphan)$' }
    $new = $null; $pos = @()
    for ($i = 0; $i -lt $a.Count; $i++) {
        if ($a[$i] -cmatch $create -and $i + 1 -lt $a.Count) { $new = $a[++$i] }
        elseif ($a[$i] -eq '-') { $pos += '@{-1}' }
        elseif (-not $a[$i].StartsWith('-')) { $pos += $a[$i] }
    }
    if (@(@($new) + $pos | Where-Object { $_ -match '[$`]' }).Count) { return $false }
    if ($new) {
        if ($pos.Count) { return @{ Name = $new; Rev = $pos[0] } }
        $h = & $HeadOf
        if ($h) { return @{ Name = $new; Rev = $h.Rev } } else { return $false }
    }
    if ($pos.Count -ne 1 -or -not (& $ResolveCommit $pos[0] $dir)) { return $null }
    $name = if (@($a | Where-Object { $_ -in @('-d', '--detach') }).Count) { '' } elseif ($pos[0] -eq '@{-1}') { [string](& $CurrentBranch $dir '@{-1}') } else { $pos[0] }
    return @{ Name = $name; Rev = $pos[0] }
}

# Geschuetzte Zweige (R15). $List: Ergebnis von Read-GuardList, $null = keine lesbare Liste. $ResolveDir wie in Get-GitCalls;
# $CurrentBranch { param($dir, $rev = HEAD) -> Name }; $ResolveCommit { param($rev, $dir) -> Hash oder $null }; $Shares { param($hash, $dir, $remote) -> bool }.
function Test-ProtectedBranchRule([string]$Command, $List, [scriptblock]$ResolveDir, [scriptblock]$ResolveCommit, [scriptblock]$CurrentBranch, [scriptblock]$Shares) {
    $noList = $null -eq $List
    $names = @(if (-not $noList) { $List.Names })
    if (-not $noList -and -not $names.Count) { return $null }
    $parts = Split-GuardCommand $Command
    # Der Name irgendwo im selben Befehl zaehlt beim Hochladen mit: "git checkout <zweig>; git push" laedt ihn hoch, ohne ihn dort zu nennen.
    $mentioned = [bool]@(foreach ($p in $parts) { foreach ($w in $p) { foreach ($x in ($w -split ':')) { if (Test-ProtectedName $names $x) { $x } } } }).Count
    $heads = @{}; $mixed = @()
    foreach ($g in (Get-GitCalls $Command $ResolveDir)) {
        $dir = if ($g.WorkDir) { $g.WorkDir } else { '' }
        $headOf = {
            if ($g.WorkDir -eq $false) { $false } elseif ($heads.ContainsKey($dir)) { $heads[$dir] } else { @{ Name = [string](& $CurrentBranch $dir); Rev = 'HEAD' } }
        }
        if ($g.Sub -ne 'push') {
            $change = Get-BranchChange $g $names $noList $ResolveCommit $headOf
            if ($change) { return (Get-ProtectedBranchText $change) }
            if ($g.Sub -in @('checkout', 'switch') -and $g.WorkDir -ne $false) { $next = Get-NextHead $g $ResolveCommit $headOf $CurrentBranch; if ($null -ne $next) { $heads[$dir] = $next } }
            # Was derselbe Befehl vor dem Hochladen in einen Zweig holt, steht beim Pruefen noch nicht darin.
            $refs = @($g.Args | Where-Object { -not $_.StartsWith('-') })
            if ($g.Sub -in @('merge', 'reset') -or ($g.Sub -eq 'branch' -and $refs.Count -eq 2 -and -not @($g.Args | Where-Object { $_ -cmatch '^-[dDmM]|^--(d|mo)' }).Count)) {
                $mixed += @($refs | ForEach-Object { & $ResolveCommit $_ $dir } | Where-Object { $_ })
            }
            continue
        }
        if ($noList) { return (Get-ProtectedBranchText 'nolist') }
        $push = Get-PushSpecs $g
        if ($push.Delete -and -not $push.Specs.Count) { return (Get-ProtectedBranchText 'unnamed') }
        if (-not $push.Delete -and @($mixed | Where-Object { & $Shares $_ $dir $push.Remote }).Count) { return (Get-ProtectedBranchText 'share') }
        foreach ($s in $push.Specs) {
            if (-not $s.Src -and $s.Dst) {
                if ($s.Dst -ceq 'HEAD') { $h = & $headOf; $s.Dst = if ($h) { $h.Name } else { '$' } }
                if (Test-ProtectedName $names $s.Dst) { return (Get-ProtectedBranchText 'delete') }
                if ($s.Dst -match '[$*?%`\[{]') { return (Get-ProtectedBranchText 'unnamed') }
                continue
            }
            if ($mentioned) { return (Get-ProtectedBranchText 'upload') }
            if (($s.Src -replace '[@^]\{[^}]*\}', '') -match '[$*?%`\[{]') { return (Get-ProtectedBranchText 'variable') }
            $isHead = $s.Src -match '^(HEAD|@)(?<rest>[~^].*)?$'; $rest = if ($isHead) { [string]$Matches['rest'] } else { '' }
            if ($isHead -and $g.WorkDir -eq $false) { return (Get-ProtectedBranchText 'folder') }
            $hash = if ($s.Src -and -not $isHead) { & $ResolveCommit $s.Src $dir }
            # Einen Namen, den es noch nicht gibt, legt ein checkout -b im selben Befehl an: Er zeigt dann auf den aktuellen Stand.
            if (-not $hash -and $s.Src -and $g.WorkDir -ne $false) {
                $h = & $headOf
                if (-not $h) { return (Get-ProtectedBranchText 'variable') }
                if (Test-ProtectedName $names $h.Name) { return (Get-ProtectedBranchText 'upload') }
                $hash = & $ResolveCommit "$($h.Rev)$rest" $dir
            }
            if ($hash -and (& $Shares $hash $dir $push.Remote)) { return (Get-ProtectedBranchText 'share') }
        }
    }
    # GitHub ohne git: gh und die REST-Schnittstelle, der Name dort auch kodiert (feat%2Fx).
    $api = $Command -match '(?i)api\.github\.com'
    foreach ($p in $parts) {
        if (-not $api -and -not @($p | Where-Object { $_ -match '^(.*[\\/])?gh(\.exe)?$' }).Count) { continue }
        $text = [uri]::UnescapeDataString($(if ($api) { $Command } else { $p -join ' ' }))
        $deletes = $text -match '(?i)\bDELETE\b'
        if ($deletes -and $noList -and $text -match '(?i)refs/heads') { return (Get-ProtectedBranchText 'nolist') }
        foreach ($n in $names) {
            if ($text -match "(?i)(?<![\w.-])$([regex]::Escape($n))(?![\w-]|[./]\w)") { return (Get-ProtectedBranchText $(if ($deletes) { 'delete' } else { 'upload' })) }
        }
        if ($deletes -and -not $noList -and $text -match '(?i)refs/heads(/[^\s"'']*[$*%{]|/?["'']?(\s|$))') { return (Get-ProtectedBranchText 'unnamed') }
    }
    return $null
}

# Einspielen nach main (R13). $PrInfo { param($sel) -> @{Base; HeadOid; Files} oder $null }. Eine Anfrage mit anderem Ziel bleibt frei;
# eine nicht lesbare zaehlt als main (im Zweifel gesperrt).
function Test-MainMergeRule([string]$Command, [scriptblock]$PrInfo) {
    $way = '.\scripts\dev\pr_merge.ps1 -Pr <n> -Head <sha40>'
    foreach ($tokens in (Split-GuardCommand $Command)) {
        $i = [array]::IndexOf([string[]]$tokens, 'gh')
        if ($i -lt 0 -or $tokens.Count -lt $i + 3 -or $tokens[$i + 1] -ne 'pr' -or $tokens[$i + 2] -ne 'merge') { continue }
        $rest = @($tokens | Select-Object -Skip ($i + 3))
        if (@($rest | Where-Object { $_ -ceq '--disable-auto' }).Count) { continue }
        $sel = @($rest | Where-Object { -not $_.StartsWith('-') } | Select-Object -First 1)
        $s = if ($sel.Count) { $sel[0] } else { '' }
        $info = & $PrInfo $s
        if ($info -and [string]$info.Base -notmatch $script:ProtectedMergeTarget) { continue }
        if (@($rest | Where-Object { $_ -ceq '--auto' }).Count) {
            return "EINSPIEL-SPERRE: gh pr merge --auto nach main ist gesperrt: GitHub spielte nach einem Nachschub und einem neuen Ja einen Stand ein, den niemand geprueft hat. Nach dem Ja des Owners spielt nur dieses Skript genau den geprueften Kopf ein: $way"
        }
        return "EINSPIEL-SPERRE: gh pr merge nach main ist gesperrt, auch mit --match-head-commit: gh spielt auch bei unstable ein (rote Pruefungen, die nicht Pflicht sind). Einziger Weg nach dem Ja des Owners: $way"
    }
    return $null
}

# Die Adresse zaehlt im ganzen Befehlstext, sobald ein ssh-Programm vorkommt: Sie kann in einer Variable, einer Option oder einem Tunnel
# stehen. Ohne Adresse in $Hosts ist nicht pruefbar, wohin der Befehl geht: gesperrt, auch fuer die Operator-Session.
function Test-ProxmoxRule([string]$Command, [string[]]$Hosts, [string]$SessionId, [string]$OperatorId) {
    $tool = @(foreach ($tokens in (Split-GuardCommand $Command)) { $tokens | Where-Object { $_ -match '^(.*[\\/])?(ssh|scp|sftp|rsync|plink|pscp)(\.exe)?$' } })
    if (-not $tool.Count) { return $null }
    $hostList = @($Hosts | Where-Object { $_ -and $_.Trim() -and -not $_.Trim().StartsWith('#') } | ForEach-Object { $_.Trim() })
    if (-not $hostList.Count) {
        return 'PROXMOX-SPERRE: Die Adressliste .local/proxmox_hosts.txt fehlt oder ist leer. Ohne sie ist nicht pruefbar, ob das Ziel der Proxmox-Server ist, darum ist jede Verbindung gesperrt. Den Owner nach den Adressen fragen, keine raten.'
    }
    if (-not @($hostList | Where-Object { $Command -match "(?<![\w.-])$([regex]::Escape($_))(?![\w-]|\.\w)" }).Count) { return $null }
    if ($OperatorId -and $SessionId -eq $OperatorId) { return $null }
    $who = if ($OperatorId) { "Operator-Session $OperatorId" } else { 'Operator-Session (.local/proxmox_operator_session.txt fehlt)' }
    return "PROXMOX-SPERRE: Proxmox nur ueber die $who; Auftrag per SendMessage, schreibende Schritte bestaetigt der Owner dort (CLAUDE.md)."
}

function Read-FirstLine([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $l = @([System.IO.File]::ReadAllLines($Path, [System.Text.UTF8Encoding]::new($false)) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($l.Count) { return $l[0] } else { return $null }
}

# Alle Regeln gegen echten Zustand. -RepoDir: Arbeitsordner des Befehls; -MainRoot: Haupt-Checkout fuer Vermerke und Listen. Ohne -MainRoot
# kommen die Listen aus dem Repo dieser Datei: Im Arbeitsordner einer fremden Ablage gaebe es keine, und die Sperren waeren offen.
# Rueckgabe: Sperr-Grund oder $null.
function Invoke-RuleGuards([string]$Command, [string]$RepoDir, [string]$SessionId, [string]$MainRoot) {
    $listRoot = if ($MainRoot) { $MainRoot } else { Get-OwnerMainRoot $PSScriptRoot }
    if (-not $listRoot) { $listRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent }
    if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $RepoDir }
    # $Dir: Ordner, in dem der Befehl wirklich laeuft; ein Ordner, den es nicht gibt (oder ein nicht aufloesbarer Ausdruck), bleibt der Arbeitsordner.
    $git = {
        param([string[]]$GitArgs, [string]$Dir)
        $d = if ($Dir -and (Test-Path -LiteralPath $Dir -PathType Container)) { $Dir } else { $RepoDir }
        $o = (& git -C $d @GitArgs 2>$null); if ($LASTEXITCODE -ne 0) { return $null }; return $o
    }.GetNewClosure()
    $resolve = { param($rev, $dir) $h = & $git @('rev-parse', '--verify', '--quiet', "$rev^{commit}") $dir; if ($h) { ([string]$h).Trim() } }.GetNewClosure()
    $isTag = { param($name) [bool](& $git @('rev-parse', '--verify', '--quiet', "refs/tags/$name")) }.GetNewClosure()
    $branch = { param($dir, $rev = 'HEAD') $b = & $git @('rev-parse', '--abbrev-ref', $rev) $dir; if ($b) { ([string]$b).Trim() } }.GetNewClosure()
    # Anfrage-Daten ueber die App (Get-PullRequestInfo, github_runs.ps1): Funktion als Verweis wie $tov unten (im Closure sind die
    # Funktionen dieser Datei nicht sichtbar). Fehlt sie oder scheitert der Abruf, bleibt $null und die Sperre sagt "nicht pruefbar".
    $gpi = ${function:Get-PullRequestInfo}
    $prInfo = { param($sel) if (-not $gpi) { return $null }; try { return (& $gpi $sel) } catch { return $null } }.GetNewClosure()
    $main = $MainRoot
    # Funktion als Verweis: Ein GetNewClosure-Block sieht nur globale Funktionen, nicht die des Hook-Skripts, das diese Datei laedt.
    $tov = ${function:Test-OwnerVermerk}
    $has = { param($art, $ref) & $tov $main $art $ref }.GetNewClosure()
    $ownerMachine = Test-OwnerMachine $listRoot
    $branchList = Read-GuardList (Join-Path $listRoot '.local\protected-branches.txt')
    $hostList = Read-GuardList (Join-Path $listRoot '.local\proxmox_hosts.txt')
    $share = ${function:Test-UnpublishedShare}
    $shares = { param($hash, $dir, $remote) & $share $(if ($dir) { $dir } else { $RepoDir }) $hash $branchList.Names $remote }.GetNewClosure()
    # Git-Bash-Pfade (/c/x) kennt .NET nicht; eine Variable oder ~ ist hier nicht aufloesbar.
    $resolveDir = {
        param($path, $base)
        if ($path -match '^~|[$`]') { return $false }
        $p = if ($IsWindows) { $path -replace '^/([A-Za-z])(/|$)', '$1:/' } else { $path }
        if (-not [System.IO.Path]::IsPathRooted($p)) { if ($base -eq $false) { return $false }; $p = Join-Path $(if ($base) { $base } else { $RepoDir }) $p }
        if (Test-Path -LiteralPath $p -PathType Container) { return $p } else { return $false }
    }.GetNewClosure()

    $r = Test-NoVerifyRule $Command; if ($r) { return $r }
    $r = Test-ProtectedPushRule $Command $resolve $isTag $branch $has; if ($r) { return $r }
    if ($branchList -or $ownerMachine) { $r = Test-ProtectedBranchRule $Command $branchList $resolveDir $resolve $branch $shares; if ($r) { return $r } }
    $r = Test-MainMergeRule $Command $prInfo; if ($r) { return $r }
    if (($hostList -and $hostList.Names) -or $ownerMachine) {
        $r = Test-ProxmoxRule $Command $hostList.Names $SessionId (Read-FirstLine (Join-Path $listRoot '.local\proxmox_operator_session.txt'))
        if ($r) { return $r }
    }
    return $null
}
