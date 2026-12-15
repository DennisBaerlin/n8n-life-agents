#Requires -Version 7.6
# rule_guards.ps1 -- Sperren fuer Shell-Befehle aus der Owner-Charta (Root-CLAUDE.md): Claude merkt am Ort des Fehlers, was fehlt.
# Schutz gegen Vergessen, nicht gegen Absicht (Owner-Charta, Root-CLAUDE.md); Textabgleich wie alle Shell-Waechter.
#   R1 Abnahme:   git merge, pull, cherry-pick, rebase und gh pr merge nach integ*/main eines Stands, der Nutzer-Oberflaeche
#                 aendert -> Owner-Vermerk abnahme fuer dessen Commit. Nicht pruefbar (pull ohne bekannten Stand, PR nicht lesbar)
#                 -> gesperrt. Nicht erkannt: git am, git apply, Datei-Kopien; deren Commit faengt scripts/app_window_commit_guard.ps1
#                 nur fuer die Mini-App ab.
#   R13 Gruen:    dieselben Befehle nach integ/*: der eingehende Commit (Merge-Kopf, bei cherry-pick der gepickte) braucht auf GitHub
#                 einen abgeschlossenen ci-Lauf mit success (free-gates und genericity laufen an der Anfrage integ/* -> main), sonst Owner-Vermerk merge-ungeprueft fuer genau diesen Commit. GitHub nicht erreichbar -> gesperrt. Schon in
#                 HEAD enthaltene Staende und Ziele ausser integ/* (main: main_push_guard) bleiben frei. Dazu, auch mit Vermerk, der
#                 Beleg der Pruefung vor dem Einspielen fuer genau diesen Kopf (scripts/lib/merge_record.ps1); frei davon nur ein Kopf,
#                 den origin/main enthaelt. git merge --continue im Sammel-Zweig nur bei offenem Merge. R13 trifft nur merge und
#                 cherry-pick; eine Reparatur als direkter Commit auf dem Sammel-Zweig bleibt moeglich, integ sperrt sich also nicht
#                 selbst aus. Der Beleg ist eine gewoehnliche Datei: Er schuetzt vor einem vergessenen Pruefschritt, nicht vor einem
#                 gefaelschten.
#   R1/R13 Skript: scripts/dev/sprint_merge.ps1 in Aufruf-Position zaehlt als Einspielen nach integ/<sprint> (Zweig aus -Branch
#                 oder Register); nur die angemeldete Leitung ruft es. Der Text einer weiteren Shell wird nachgelesen; nennt ein
#                 Befehl den Namen weder als Aufruf noch zum Lesen (Variable, Block, Hueller), ist er gesperrt (Get-ScriptCalls).
#   R6 Gates:     --no-verify samt Abkuerzungen (commit/push/merge/pull/am/rebase), git commit -n, core.hooksPath umstellen (-c, config, Umgebung), SKIP=<hook> vor commit/push/merge/pull
#                 -> immer gesperrt.
#   R12a Push:    Unter-Session (CLAUDE_CODE_HOST_SESSION_ID ungleich der Leitung, oder als Arbeits-Session gefuehrt;
#                 scripts/lib/session_role.ps1) pusht nie (git push, push_branch.ps1). Ist nicht eindeutig, wer Leitung ist
#                 (Quellen widersprechen sich oder sind unlesbar), pusht niemand. Ohne Leitung und ohne Kennung offen: dann
#                 laeuft kein Sprint mit Unter-Sessions.
#   R12b Push:    git push nach main/master oder eines Tags -> Owner-Vermerk push fuer genau diesen Commit; --tags/--all/--mirror
#                 gesperrt (Tags einzeln). integ und Arbeits-Branches bleiben frei (stehende Owner-Freigabe).
#   R12c Push-Ort: Die Leitung pusht nur aus .claude/worktrees/lead-push (git -C, cd/Set-Location oder Session-Ordner).
#   R14 Proxmox:  ssh/scp/sftp/rsync auf eine Adresse aus .local/proxmox_hosts.txt nur aus der Session in
#                 .local/proxmox_operator_session.txt. Ohne Adressliste offen (das Repo kennt keine Adressen).
# Die Pruef-Funktionen bekommen Git-Abfragen als Scriptblocks (testbar ohne Repo); Invoke-RuleGuards baut die echten.
# Verdrahtung: .claude/hooks/enforce_owner_rules.ps1 im Shell-Waechter-Verteiler (.claude/hooks/lib/guard_dispatch.ps1).
# Tests: scripts/dev/rule_guards_test.ps1 (Regeln), scripts/dev/owner_rules_hook_test.ps1 (Weg ueber das Tor).

. (Join-Path $PSScriptRoot 'owner_vermerk.ps1')
. (Join-Path $PSScriptRoot 'ui_text_review.ps1')
. (Join-Path $PSScriptRoot 'ci_wait.ps1')
. (Join-Path $PSScriptRoot 'github_runs.ps1')
. (Join-Path $PSScriptRoot 'session_role.ps1')
. (Join-Path $PSScriptRoot 'merge_record.ps1')

$script:ProtectedMergeTarget = '^(main|master|integ(/.+)?)$'
# Erkennen bewusst breit (alles, was wie integ aussieht, wird geprueft); als Ziel gueltig ist nur Test-MergeRecordTarget.
$script:IntegMergeTarget = '^integ(/.+)?$'
# Vor integ nur der schnelle Lauf: free-gates und genericity laufen gebuendelt an der Anfrage Sammel-Zweig -> main,
# dort sind sie Pflicht-Checks (config/process.json github_gate).
$script:IntegIncomingWorkflows = @('ci')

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

# Zerlegt einen Befehlstext in Teilbefehle (; && || | Zeilenende ausserhalb von Anfuehrungszeichen) und diese in Woerter.
# Ein Befehl als Text fuer eine weitere Shell (pwsh -c "...", bash -c '...', cmd /c "...") wird mit zerlegt.
function Split-GuardCommand([string]$Command, [int]$Depth = 0) {
    $out = @(); $cur = @(); $prev = $null
    foreach ($m in [regex]::Matches($Command, '"[^"]*"|''[^'']*''|&&|\|\||[;|\n]|[^\s;|"'']+')) {
        $v = $m.Value
        if ($v -in @('&&', '||', ';', '|', "`n")) { if ($cur.Count) { $out += , $cur }; $cur = @(); $prev = $null; continue }
        $quoted = $v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))
        if ($quoted) { $v = $v.Substring(1, $v.Length - 2) }
        if ($quoted -and $Depth -lt 2 -and $prev -in @('-c', '-Command', '-command', '/c', '/C')) {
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
    $i++; $config = @(); $dir = $null
    while ($i -lt $Tokens.Count) {
        $t = $Tokens[$i]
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
    return @{ Sub = $Tokens[$i]; Args = @($Tokens | Select-Object -Skip ($i + 1)); Config = $config; Dir = $dir }
}

# Wie Get-GitCalls, mit WorkDir je Aufruf: git -C <pfad>, sonst der zuletzt per cd/Set-Location/Push-Location gesetzte Ordner, sonst
# $Cwd (Arbeitsordner der Session). Unbekannter Ordner (kein $Cwd und relativer Pfad) = '' (die Abfragen nehmen dann den Standard).
function Get-GitCallsAt([string]$Command, [string]$Cwd) {
    $cur = $Cwd; $calls = @()
    foreach ($tokens in (Split-GuardCommand $Command)) {
        if ($tokens.Count -ge 2 -and $tokens[0] -in @('cd', 'Set-Location', 'sl', 'Push-Location', 'pushd', 'chdir')) {
            $arg = @($tokens | Select-Object -Skip 1 | Where-Object { $_ -notin @('-Path', '-LiteralPath') } | Select-Object -First 1)
            if ($arg.Count) { $cur = if ([System.IO.Path]::IsPathRooted($arg[0]) -or $cur) { Resolve-GuardPath $arg[0] $cur } else { '' } }
            continue
        }
        $g = Get-GitInvocation $tokens
        if (-not $g) { continue }
        $g.WorkDir = if ($g.Dir) { if ([System.IO.Path]::IsPathRooted($g.Dir) -or $cur) { Resolve-GuardPath $g.Dir $cur } else { '' } } else { $cur }
        $calls += , $g
    }
    return $calls
}

function Get-GitCalls([string]$Command) {
    $calls = @()
    foreach ($t in (Split-GuardCommand $Command)) { $g = Get-GitInvocation $t; if ($g) { $calls += , $g } }
    return $calls
}

function Test-NoVerifyRule([string]$Command) {
    $calls = @(Get-GitCalls $Command)
    # prek/pre-commit lassen per SKIP=<hook-id> oder PREK_SKIP (prek) einzelne Pruefungen aus (bash-Praefix oder $env:... vor dem
    # git-Aufruf); merge und pull loesen pre-merge-commit aus.
    if (@($calls | Where-Object { $_.Sub -in @('commit', 'push', 'merge', 'pull') }).Count -and $Command -match '(^|[\s;&|(])((PREK_)?SKIP=|\$env:(PREK_)?SKIP\s*=)') {
        return 'GATE-SPERRE: SKIP=<hook> laesst Commit-, Merge- und Push-Pruefungen aus. Ein rotes Gate wird gefixt, nicht umgangen (Owner-Charta: Grenzen nie aufweichen).'
    }
    $hooksOff = 'GATE-SPERRE: core.hooksPath umzustellen schaltet die Commit-/Push-Pruefungen ab. Ein rotes Gate wird gefixt, nicht umgangen (Owner-Charta: Grenzen nie aufweichen).'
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
        if ($skip) { return "GATE-SPERRE: git $($g.Sub) --no-verify ueberspringt die Pruefungen. Ein rotes Gate wird gefixt, nicht umgangen (Owner-Charta: Grenzen nie aufweichen)." }
    }
    return $null
}

# -IsWork: die Session ist als Arbeits-Session gefuehrt (pusht nie, auch ohne bekannte Leitung). -LeadUnclear: Grund, warum offen
# ist, wer Leitung ist (Quellen widersprechen sich oder sind unlesbar, scripts/lib/session_role.ps1); dann pusht niemand.
function Test-SubSessionPushRule([string]$Command, [string]$SessionId, [string]$LeadId, [bool]$IsWork = $false, [string]$LeadUnclear = '') {
    if (-not $SessionId) { return $null }
    if (-not $IsWork -and -not $LeadUnclear -and (-not $LeadId -or $SessionId -eq $LeadId)) { return $null }
    $isPush = @(Get-GitCalls $Command | Where-Object { $_.Sub -eq 'push' }).Count -gt 0
    if (-not $isPush -and $Command -notmatch 'push_branch\.ps1') { return $null }
    if ($LeadUnclear -and -not $IsWork) {
        return "PUSH-SPERRE: Es ist nicht eindeutig, wer die Leitung ist ($LeadUnclear). Bis das geklaert ist, pusht keine Session; der Leitung bzw. dem Owner melden, nicht umgehen."
    }
    return "PUSH-SPERRE: Unter-Sessions pushen nie (Leitung ist $(if ($LeadId) { $LeadId } else { 'nicht eindeutig' })). Commit-Hash und Stempel per SendMessage an die Leitung; sie pusht (Owner-Charta 9, Skill /sprint-package)."
}

# Ordner, in dem jeder git push des Befehls laeuft: git -C <pfad>, sonst der zuletzt per cd/Set-Location/Push-Location gesetzte
# Ordner, sonst $Cwd (Arbeitsordner der Session). Relative Pfade gegen den jeweils aktuellen Ordner.
function Get-PushDirs([string]$Command, [string]$Cwd) {
    $cur = $Cwd; $dirs = @()
    foreach ($tokens in (Split-GuardCommand $Command)) {
        if ($tokens.Count -ge 2 -and $tokens[0] -in @('cd', 'Set-Location', 'sl', 'Push-Location', 'pushd', 'chdir')) {
            $arg = @($tokens | Select-Object -Skip 1 | Where-Object { $_ -notin @('-Path', '-LiteralPath') } | Select-Object -First 1)
            if ($arg.Count) { $cur = Resolve-GuardPath $arg[0] $cur }
            continue
        }
        $g = Get-GitInvocation $tokens
        if ($g -and $g.Sub -eq 'push') { $dirs += $(if ($g.Dir) { Resolve-GuardPath $g.Dir $cur } else { $cur }) }
    }
    return , $dirs
}

function Resolve-GuardPath([string]$Path, [string]$Base) {
    if (-not $Path) { return $Base }
    $p = if ([System.IO.Path]::IsPathRooted($Path) -or -not $Base) { $Path } else { Join-Path $Base $Path }
    try { $p = [System.IO.Path]::GetFullPath($p) } catch { }
    return $p.TrimEnd('\', '/')
}

# Kurznamen (8.3, z. B. RUNNER~1 im TEMP des CI-Runners) in die Langform: GetFullPath laesst sie stehen, git liefert die Langform,
# ein Vergleich beider hielte denselben Ordner fuer fremd. Get-Item liefert die Langform (eine DirectoryInfo-Suche mit dem
# Kurznamen findet unter 7 nichts). Der laengste existierende Anfang wird aufgeloest, der Rest bleibt wie er ist.
function Get-GuardLongPath([string]$Path) {
    if (-not $Path -or $Path.IndexOf('~') -lt 0) { return $Path }
    try {
        $head = $Path; $tail = ''
        while ($head -and -not (Test-Path -LiteralPath $head)) {
            $tail = (Split-Path -Leaf $head) + $(if ($tail) { "\$tail" } else { '' })
            $head = Split-Path -Parent $head
        }
        if (-not $head) { return $Path }
        $long = (Get-Item -LiteralPath $head -Force).FullName.TrimEnd('\', '/')
        return $(if ($tail) { "$long\$tail" } else { $long })
    } catch { return $Path }
}

# Push-Ort (R12c): aus dem Ordner einer Session legt der Pre-Push-Lauf deren ungestagte Arbeit weg. lead-push liegt im
# Haupt-Checkout und steht detached auf dem Push-Stand.
function Test-PushLocationRule([string]$Command, [string]$Cwd, [string]$MainRoot, [string]$SessionId, [string]$LeadId) {
    if (-not $MainRoot -or -not $SessionId -or -not $LeadId -or $SessionId -ne $LeadId) { return $null }
    $lead = Get-GuardLongPath (Resolve-GuardPath (Join-Path $MainRoot '.claude\worktrees\lead-push') $null)
    foreach ($raw in (Get-PushDirs $Command $Cwd)) {
        $d = Get-GuardLongPath $raw
        if ($d -and ($d -ieq $lead -or $d.StartsWith("$lead\", [System.StringComparison]::OrdinalIgnoreCase))) { continue }
        return "PUSH-SPERRE: Push nur aus .claude/worktrees/lead-push: dort ``git checkout --detach <hash>``, dann pushen. Hier ($d) wuerde der Pre-Push-Lauf ungestagte Arbeit einer Session weglegen."
    }
    return $null
}

# $ResolveCommit: { param($rev) -> voller Hash oder $null }; $IsTag: { param($name) -> bool }; $CurrentBranch: { -> Name };
# $HasVermerk: { param($art, $ref) -> bool }.
function Test-ProtectedPushRule([string]$Command, [scriptblock]$ResolveCommit, [scriptblock]$IsTag, [scriptblock]$CurrentBranch, [scriptblock]$HasVermerk) {
    foreach ($g in (Get-GitCalls $Command)) {
        if ($g.Sub -ne 'push') { continue }
        $pos = @(); $skipNext = $false; $delete = $false
        foreach ($a in $g.Args) {
            if ($skipNext) { $skipNext = $false; continue }
            if ($a -in @('--tags', '--all', '--mirror', '--follow-tags')) {
                return "PUSH-SPERRE: git push $a schiebt mehrere Refs auf einmal. Tags und main einzeln pushen, jeweils mit Owner-Vermerk push."
            }
            if ($a -in @('-d', '--delete')) { $delete = $true; continue }
            if ($a -in @('--repo', '-o', '--push-option', '--receive-pack', '--exec')) { $skipNext = $true; continue }
            if ($a.StartsWith('-')) { continue }
            $pos += $a
        }
        $specs = if ($pos.Count -gt 1) { @($pos | Select-Object -Skip 1) } else { @('HEAD') }
        foreach ($spec in $specs) {
            $s = $spec.TrimStart('+')
            if ($s -match '^(.*?):(.*)$') { $src = $Matches[1]; $dst = $Matches[2] } else { $src = $s; $dst = $s }
            if ($delete) { $dst = $src; $src = '' }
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

# Positionale Argumente eines git-Aufrufs; $Values: Schalter, die den naechsten Wert nehmen (Gross-/Kleinschreibung zaehlt).
function Get-GitPositional([string[]]$GitArgs, [string[]]$Values) {
    $out = @(); $skipNext = $false
    foreach ($a in $GitArgs) {
        if ($skipNext) { $skipNext = $false; continue }
        if ($a -cin $Values) { $skipNext = $true; continue }
        if ($a.StartsWith('-')) { continue }
        $out += $a
    }
    return , $out
}

# Was ein Befehl in einen Branch bringt: Liste @{Target; Rev; Tip; Files} (Files = Scriptblock ohne Argument) oder ein Text, wenn
# der Stand nicht pruefbar ist. Abgedeckt: git merge, pull, cherry-pick, rebase, gh pr merge und scripts/dev/pr_merge.ps1.
# Abfragen: $CurrentBranch { param($dir) -> Name }; $ResolveCommit { param($rev, $dir) -> Hash }; $ChangedFiles { param($base, $rev, $dir) -> Pfade,
# die $rev gegenueber dem gemeinsamen Vorfahren mit $base aendert }; $CommitFiles { param($rev, $dir) -> Pfade dieses einen Commits bzw.
# Bereichs a..b }; $PrInfo { param($sel) -> @{Base; HeadOid; Files} oder $null }. $dir = Ordner, in dem der git-Aufruf des Befehls laeuft
# (Set-Location/cd/git -C im Befehl, sonst $Cwd; leer = Standard der Abfrage): Ein Merge im Worktree eines Sammel-Branchs wird gegen
# dessen HEAD und dessen Zweig geprueft, nicht gegen den Haupt-Checkout. Ohne $Cwd bleibt es beim Standard (Attrappen der Tests).
function Get-IncomingChanges([string]$Command, [scriptblock]$CurrentBranch, [scriptblock]$ResolveCommit, [scriptblock]$ChangedFiles,
    [scriptblock]$CommitFiles, [scriptblock]$PrInfo, [string]$Cwd = '') {
    $items = @()
    $control = @('--abort', '--continue', '--quit', '--skip', '--edit-todo', '--show-current-patch')
    foreach ($g in (Get-GitCallsAt $Command $Cwd)) {
        if ($g.Sub -notin @('merge', 'pull', 'cherry-pick', 'rebase')) { continue }
        if (@($g.Args | Where-Object { $_ -in $control }).Count) { continue }
        $wd = [string]$g.WorkDir
        $cur = & $CurrentBranch $wd
        switch ($g.Sub) {
            'merge' {
                foreach ($rev in (Get-GitPositional $g.Args @('-m', '-F', '-s', '-X', '--strategy', '--strategy-option', '--file', '--into-name'))) {
                    $r = $rev; $items += @{ Target = $cur; Rev = $r; Tip = $r; Dir = $wd; Files = { & $ChangedFiles 'HEAD' $r $wd }.GetNewClosure() }
                }
            }
            'pull' {
                $pos = Get-GitPositional $g.Args @('-s', '-X', '--strategy', '--strategy-option', '--depth', '--deepen', '--shallow-since', '--shallow-exclude', '-o', '--server-option', '--upload-pack')
                $revs = if ($pos.Count -ge 2) { @($pos | Select-Object -Skip 1 | ForEach-Object { "$($pos[0])/$(($_ -split ':')[0])" }) } else { @('@{u}') }
                foreach ($rev in $revs) {
                    $r = $rev
                    if ($cur -match $script:ProtectedMergeTarget -and -not (& $ResolveCommit $r $wd)) {
                        return "ABNAHME-SPERRE: git pull in $cur ist nicht pruefbar ($r unbekannt). Erst git fetch, dann git merge <remote>/<branch>."
                    }
                    $items += @{ Target = $cur; Rev = $r; Tip = $r; Dir = $wd; Files = { & $ChangedFiles 'HEAD' $r $wd }.GetNewClosure() }
                }
            }
            'cherry-pick' {
                foreach ($rev in (Get-GitPositional $g.Args @('-m', '--mainline', '-X', '--strategy', '--strategy-option', '-S'))) {
                    $r = $rev
                    $tip = if ($r -match '\.\.\.?(.+)$') { $Matches[1] } else { $r }
                    $items += @{ Target = $cur; Rev = $r; Tip = $tip; Dir = $wd; Files = { & $CommitFiles $r $wd }.GetNewClosure() }
                }
            }
            'rebase' {
                $onto = $null; $prevArg = $null
                foreach ($a in $g.Args) { if ($prevArg -eq '--onto') { $onto = $a }; if ($a -match '^--onto=(.+)$') { $onto = $Matches[1] }; $prevArg = $a }
                $pos = Get-GitPositional $g.Args @('--onto', '-s', '-X', '--strategy', '--strategy-option', '-x', '--exec')
                $target = if ($pos.Count -ge 2) { $pos[1] } else { $cur }
                $up = if ($onto) { $onto } elseif ($pos.Count -ge 1) { $pos[0] } else { '@{u}' }
                $t = $target; $u = $up
                $items += @{ Target = $t; Rev = $u; Tip = $u; Dir = $wd; Files = { & $ChangedFiles $t $u $wd }.GetNewClosure() }
            }
        }
    }
    foreach ($tokens in (Split-GuardCommand $Command)) {
        $i = [array]::IndexOf([string[]]$tokens, 'gh')
        if ($i -lt 0 -or $tokens.Count -lt $i + 3 -or $tokens[$i + 1] -ne 'pr' -or $tokens[$i + 2] -ne 'merge') { continue }
        $sel = @($tokens | Select-Object -Skip ($i + 3) | Where-Object { -not $_.StartsWith('-') } | Select-Object -First 1)
        $s = if ($sel.Count) { $sel[0] } else { '' }
        $info = & $PrInfo $s
        if (-not $info) { return "ABNAHME-SPERRE: gh pr merge $s ist nicht pruefbar (Ziel-Branch und Dateien nicht lesbar). Lokal per git merge zusammenfuehren." }
        $f = @($info.Files)
        $items += @{ Target = [string]$info.Base; Rev = "PR $s"; Tip = [string]$info.HeadOid; Dir = ''; Files = { $f }.GetNewClosure() }
    }
    # scripts/dev/pr_merge.ps1 spielt ueber die App ein, am Befehlstext ohne gh und git: geprueft wie gh pr merge. -Check liest nur.
    $pm = Get-ScriptCalls $Command 'pr_merge'
    if ($pm.Unresolved) { return 'ABNAHME-SPERRE: Der Befehl nennt pr_merge.ps1 weder als Aufruf noch zum Lesen (Variable, Ausdruck, Block, Hueller wie Invoke-Command oder eine weitere Shell); welche Anfrage eingespielt wird, ist nicht pruefbar. Aufruf woertlich und allein: .\scripts\dev\pr_merge.ps1 -Pr <n> -Head <sha40>; Datei aendern: mit dem Edit-Werkzeug.' }
    foreach ($words in $pm.Calls) {
        if ($null -eq $words) { return 'ABNAHME-SPERRE: pr_merge.ps1 ueber Start-Process ist nicht pruefbar (Argumente nicht lesbar). Aufruf woertlich: .\scripts\dev\pr_merge.ps1 -Pr <n> -Head <sha40>' }
        $a = ConvertFrom-ScriptArgs $words @('Pr', 'Head', 'Check', 'MainRoot', 'SessionId', 'Rest', 'TokenScript') @('Check')
        if ($a -is [string]) { return "ABNAHME-SPERRE: Aufruf von pr_merge.ps1 nicht pruefbar ($a). Aufruf woertlich: .\scripts\dev\pr_merge.ps1 -Pr <n> -Head <sha40>" }
        if ($a.Check) { continue }
        $n = [string]$a.Pr
        $info = if ($n -match '^\d+$') { & $PrInfo $n } else { $null }
        if (-not $info) { return "ABNAHME-SPERRE: pr_merge.ps1 -Pr $n ist nicht pruefbar (Nummer, Ziel-Branch oder Dateien nicht lesbar). Aufruf: .\scripts\dev\pr_merge.ps1 -Pr <n> -Head <sha40>" }
        $f = @($info.Files)
        $items += @{ Target = [string]$info.Base; Rev = "PR $n"; Tip = [string]$info.HeadOid; Dir = ''; Files = { $f }.GetNewClosure() }
    }
    return , $items
}

# Aufrufe des Repo-Skripts <$Name>.ps1 (Name ohne Endung) in Aufruf-Position: am Anfang eines Teilbefehls (auch nach $x =), nach & oder .,
# als Datei von pwsh/powershell (-File oder erstes Wort ohne Schalter) und bei Start-Process/saps/start. Den Text einer weiteren Shell
# (pwsh -Command/-c, -EncodedCommand, bash/sh -c, cmd /c) und jedes $( ... ) in einem Text liest die Funktion selbst nach, bis zur
# Tiefe 3. Ergebnis @{Calls; Unresolved}: Calls = Woerter nach dem Skript-Pfad je Aufruf ($null bei Start-Process: Argumente nicht
# lesbar). Unresolved (im Zweifel gesperrt):
# - ein Wort ohne Anfuehrungszeichen nennt den Namen, und das Befehlswort seiner Klammer ((...), $(...), {...}) bzw. des Teilbefehls ist
#   kein Befehl, der eine Datei nur als Datei nimmt ($script:ScriptCallReaders, dazu commit_checked.ps1 und die Lints scripts/*_lint.ps1;
#   die einzige Stelle, an der so ein Wort frei wird), z. B. Invoke-Command, Start-Job, ForEach-Object, if-Block, eine Methode, ein
#   unbekanntes Programm;
# - der Befehl nennt den Namen irgendwo und startet etwas ueber eine Variable, einen Ausdruck, Invoke-Expression, [scriptblock]::Create,
#   Invoke-Command/Start-Job oder pwsh -File/Start-Process mit Variable;
# - ein -EncodedCommand ist nicht lesbar.
# Text in Anfuehrungszeichen (Notiz, Ersetzung, Commit-Text) zaehlt nicht, ausser er ist genau der Skript-Pfad an Befehlsstelle.
$script:ScriptCallReaders = @('Get-Content', 'gc', 'cat', 'type', 'Select-String', 'sls', 'Test-Path', 'Get-Item', 'gi', 'Get-ChildItem', 'gci',
    'ls', 'dir', 'Resolve-Path', 'rvpa', 'Split-Path', 'Join-Path', 'Get-FileHash', 'git', 'rg', 'grep', 'findstr', 'Write-Host', 'Write-Output',
    'echo', 'head', 'tail', 'wc', 'sed', 'less', 'Set-Content', 'Add-Content', 'ac', 'Clear-Content', 'clc', 'Out-File', 'Copy-Item', 'cp', 'copy',
    'cpi', 'Move-Item', 'mv', 'move', 'mi', 'Remove-Item', 'rm', 'del', 'erase', 'ri', 'rd', 'rmdir', 'New-Item', 'ni', 'Rename-Item', 'ren', 'rni',
    'Format-Hex', 'fhx', 'touch', 'prek')
# Repo-Skripte, die eine Datei nur als Datei nehmen: der vorgeschriebene Commit-Weg und die Lints (Datei-Argument).
$script:ScriptCallFileScripts = '^(\.[\\/])?scripts[\\/](dev[\\/]commit_checked|[a-z0-9_]+_lint)\.ps1$'
function Get-ScriptCalls([string]$Command, [string]$Name, [int]$Depth = 0) {
    $file = "$Name.ps1"
    $rx = '(^|[\\/])' + [regex]::Escape($file) + '$'
    $calls = [System.Collections.Generic.List[object]]::new(); $state = @{ U = $false }
    $has = { param($s) ([string]$s).IndexOf($file, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }
    $anywhere = & $has $Command
    $inner = {
        param([string]$text)
        if (-not (& $has $text)) { return }
        if ($Depth -ge 3) { $state.U = $true; return }
        $r = Get-ScriptCalls $text $Name ($Depth + 1)
        foreach ($c in $r.Calls) { $calls.Add($c) }
        if ($r.Unresolved) { $state.U = $true }
    }
    # Woerter wie Split-GuardCommand, dazu je Wort, ob es in Anfuehrungszeichen stand. Escapes ('' und `" bzw. \" ) bleiben im Text,
    # sonst verrutschen die Grenzen (Ersetzungs-Befehle, Commit-Texte).
    $subs = @(); $cur = @()
    foreach ($m in [regex]::Matches($Command, '"(?:[^"`\\]|""|`.|\\.)*"|''(?:[^'']|'''')*''|&&|\|\||[;|\n]|[^\s;|"'']+')) {
        $v = $m.Value
        if ($v -in @('&&', '||', ';', '|', "`n")) { if ($cur.Count) { $subs += , $cur }; $cur = @(); continue }
        $q = $v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))
        $cur += , @{ V = $(if ($q) { $v.Substring(1, $v.Length - 2) } else { $v }); Q = $q; D = $q -and $v[0] -eq '"' }
    }
    if ($cur.Count) { $subs += , $cur }
    # Inhalt jedes $( ... ) in einem Text mit doppelten Anfuehrungszeichen (laeuft in der Shell).
    $spans = {
        param([string]$w)
        $out = @(); $at = 0
        while (($at = $w.IndexOf('$(', $at)) -ge 0) {
            $d = 0; $e = $at + 1
            for (; $e -lt $w.Length; $e++) { if ($w[$e] -eq '(') { $d++ } elseif ($w[$e] -eq ')') { $d--; if ($d -eq 0) { break } } }
            $out += $w.Substring($at + 2, [Math]::Max(0, [Math]::Min($e, $w.Length) - $at - 2)); $at += 2
        }
        return , $out
    }
    foreach ($s in $subs) {
        $t = @($s | ForEach-Object { [string]$_.V })
        $i = 0
        if ($t[0] -match '^\$[\w:]+$' -and $t.Count -gt 2 -and $t[1] -eq '=') { $i = 2 }
        elseif ($t[0] -match '^\$[\w:]+=$' -and $t.Count -gt 1) { $i = 1 }
        elseif ($t[0] -match '^\$[\w:]+=(.+)$') { $t[0] = $Matches[1]; $s[0] = @{ V = $t[0]; Q = $false; D = $false } }
        $value = $i -gt 0 -and $s[$i].Q   # $x = 'text': ein Wert, kein Befehlswort
        if ($i -lt $t.Count -and $t[$i] -in @('&', '.') -and -not $s[$i].Q) { $i++ }
        foreach ($k in 0..($t.Count - 1)) { if ($s[$k].D) { foreach ($x in (& $spans $t[$k])) { & $inner $x } } }
        if ($i -ge $t.Count) { continue }
        $head = $t[$i]
        if (($i -gt 0 -and $t[$i - 1] -in @('&', '.') -and $head -match '^[$(]') -or $head -in @('Invoke-Expression', 'iex', 'Invoke-Command', 'icm', 'Start-Job', 'sajb', 'Start-ThreadJob') -or
            @($t | Where-Object { $_ -match '(?i)scriptblock\]::Create' }).Count) {
            if ($anywhere) { $state.U = $true }; continue
        }
        if (-not $value -and $head -match '^(.*[\\/])?(pwsh|powershell)(\.exe)?$') {   # ps-edition: muster
            $j = $i + 1; $fileAt = $null; $text = $null
            while ($j -lt $t.Count) {
                if ($t[$j] -match '^-(f|fi|fil|file)$') { if ($j + 1 -lt $t.Count) { $fileAt = $j + 1 }; break }
                if ($t[$j] -match '^-(c|co|com|comm|comma|comman|command)$') { $text = (@($t | Select-Object -Skip ($j + 1)) -join ' '); break }
                if ($t[$j] -match '^-e(c|n|nc|nco|ncod|ncode|ncoded|ncodedc|ncodedco|ncodedcom|ncodedcomm|ncodedcomma|ncodedcomman|ncodedcommand)?$') {
                    try { $text = [System.Text.Encoding]::Unicode.GetString([System.Convert]::FromBase64String([string]$t[$j + 1])); if (-not $anywhere -and (& $has $text)) { $anywhere = $true } } catch { $state.U = $true }
                    break
                }
                if ($t[$j] -match '^-(ExecutionPolicy|ep|ex|WorkingDirectory|wd|w|Version|v|ConfigurationName|config|cf|SettingsFile|settings)$') { $j += 2; continue }
                if ($t[$j].StartsWith('-')) { $j++; continue }
                $fileAt = $j; break
            }
            if ($null -ne $fileAt) {
                if ($t[$fileAt] -match $rx) { $calls.Add(@($t | Select-Object -Skip ($fileAt + 1))) }
                elseif ((& $has $t[$fileAt]) -or ($anywhere -and $t[$fileAt] -match '^[$(]')) { $state.U = $true }
            } elseif ($null -ne $text) { & $inner $text }
            elseif (& $has (@($t) -join ' ')) { $state.U = $true }
            continue
        }
        if (-not $value -and $head -match '^(.*[\\/])?(bash|sh|cmd)(\.exe)?$') {
            $k = [array]::FindIndex([string[]]$t, [Predicate[string]] { param($x) $x -cin @('-c', '/c', '/C', '/k', '/K') })
            if ($k -gt $i) { & $inner ((@($t | Select-Object -Skip ($k + 1))) -join ' ') }
            elseif (& $has (@($t) -join ' ')) { $state.U = $true }
            continue
        }
        if (-not $value -and $head -in @('Start-Process', 'saps', 'start')) {
            if (@($t | Where-Object { & $has $_ }).Count) { $calls.Add($null) }
            elseif ($anywhere -and @($t | Select-Object -Skip ($i + 1) | Where-Object { $_ -match '^[$(]' }).Count) { $state.U = $true }
            continue
        }
        if (-not $value -and $head -match $rx) { $calls.Add(@($t | Select-Object -Skip ($i + 1))); continue }
        # Jedes weitere Wort mit dem Namen: Befehlswort seiner Klammer suchen (rueckwaerts bis zur offenen Klammer), sonst gilt der Kopf.
        for ($k = 0; $k -lt $t.Count; $k++) {
            if (-not (& $has $t[$k]) -or ($k -eq $i -and -not $value -and -not $s[$k].Q)) { continue }
            if ($s[$k].Q) {
                # Text zaehlt nur, wenn er genau der Pfad an Befehlsstelle einer Klammer oder nach & / . ist.
                $prev = if ($k -gt 0 -and -not $s[$k - 1].Q) { $t[$k - 1] } else { '' }
                if ($t[$k] -match $rx -and $k -ne $i -and ($prev -in @('&', '.') -or $prev -match '[({]\s*[&.]?$')) { $state.U = $true }
                continue
            }
            $w = $t[$k]; $pos = $w.IndexOf($file, [System.StringComparison]::OrdinalIgnoreCase)
            $cw = $null
            $own = $w.Substring(0, $pos); $o = $own.LastIndexOfAny([char[]]'({')
            if ($o -ge 0) { $cw = ($w.Substring($o + 1) -replace '^[&.\s]+', '') }
            else {
                $d = 0
                for ($j = $k - 1; $j -ge $i -and $null -eq $cw; $j--) {
                    if ($s[$j].Q) { continue }
                    $x = $t[$j]
                    for ($c = $x.Length - 1; $c -ge 0; $c--) {
                        if ($x[$c] -in @([char]')', [char]'}')) { $d++ }
                        elseif ($x[$c] -in @([char]'(', [char]'{')) {
                            $d--
                            if ($d -lt 0) {
                                $rest = $x.Substring($c + 1) -replace '^[&.\s]+', ''
                                if ($rest) { $cw = $rest } else {
                                    $n = $j + 1; while ($n -lt $k -and $t[$n] -in @('&', '.')) { $n++ }
                                    $cw = $t[$n]
                                }
                                break
                            }
                        }
                    }
                }
                if ($null -eq $cw) { $cw = if ($value) { '' } else { $head } }
            }
            $cw = ($cw -split '[\s)}]')[0]
            if ($cw -match $rx -or ($cw -notin $script:ScriptCallReaders -and $cw -notmatch $script:ScriptCallFileScripts)) { $state.U = $true }
        }
    }
    return @{ Calls = $calls.ToArray(); Unresolved = $state.U }
}
# Bindet Woerter an die Parameter eines Skripts wie PowerShell ohne CmdletBinding: -Name Wert, -Name:Wert, eindeutige Kurzform,
# Schalter ohne Wert, Woerter ohne Schalter der Reihe nach. Ergebnis Hashtable oder ein Text, wenn ein Wort nicht eindeutig ist oder
# ein Wert erst zur Laufzeit feststeht (Variable, Ausdruck).
function ConvertFrom-ScriptArgs([string[]]$Words, [string[]]$Params, [string[]]$Switches) {
    $bound = @{}; $free = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $Params) { if ($p -notin $Switches) { $free.Add($p) } }
    $k = 0
    while ($k -lt $Words.Count) {
        $w = $Words[$k]
        if ($w -match '^-([A-Za-z]+)(:(.*))?$') {
            $pre = $Matches[1]; $hasColon = [bool]$Matches[2]; $colonVal = $Matches[3]
            $hit = @($Params | Where-Object { $_ -ieq $pre }); if (-not $hit.Count) { $hit = @($Params | Where-Object { $_.StartsWith($pre, [System.StringComparison]::OrdinalIgnoreCase) }) }
            if ($hit.Count -ne 1) { return "Schalter $w nicht eindeutig" }
            $p = $hit[0]
            if ($p -in $Switches) { $bound[$p] = $true; $k++; continue }
            if ($hasColon) { $v = $colonVal; $k++ } elseif ($k + 1 -lt $Words.Count) { $v = $Words[$k + 1]; $k += 2 } else { return "Schalter $w ohne Wert" }
            if ($v -match '^[$(@]') { return "Wert von -$p steht erst zur Laufzeit fest ($v)" }
            $bound[$p] = $v; [void]$free.Remove($p); continue
        }
        if ($w -match '^[$(@]') { return "Wert $w steht erst zur Laufzeit fest" }
        $p = @($free | Where-Object { -not $bound.ContainsKey($_) })[0]
        if (-not $p) { return "Wort $w passt zu keinem Parameter" }
        $bound[$p] = $w; [void]$free.Remove($p); $k++
    }
    return $bound
}

# Einspielen ueber scripts/dev/sprint_merge.ps1 (fuehrt git merge selbst aus, R1 und R13 saehen es am Befehlstext nicht): Liste
# @{Target; Rev; Tip; Dir; Files; Sprint; Package; Script} je Aufruf oder ein Sperr-Text. Sprint, Paket und Zweig aus den Argumenten,
# der Zweig sonst aus dem Register-Eintrag (Feld branch); Target nur aus dem Register (integ_branch); nicht lesbar oder fehlt -> gesperrt. -MainRoot des Aufrufs zaehlt: Dort
# liest das Skript Register und Belege und spielt dort ein. $ReadRegister: { param($root, $sprint) -> Register-Objekt oder $null };
# wirft, wenn nicht lesbar.
function Get-SprintMergeItems([string]$Command, [string]$Cwd, [string]$MainRoot, [scriptblock]$ResolveCommit, [scriptblock]$ChangedFiles,
    [scriptblock]$ReadRegister) {
    $sc = Get-ScriptCalls $Command 'sprint_merge'
    if ($sc.Unresolved) { return 'EINSPIEL-SPERRE: Der Befehl nennt sprint_merge.ps1 weder als Aufruf noch zum Lesen (Variable, Ausdruck, Block, Hueller wie Invoke-Command oder eine weitere Shell); welches Skript laeuft, ist nicht sicher. Aufruf woertlich und allein: .\scripts\dev\sprint_merge.ps1 -Sprint <s> -Package <p>; Datei aendern: mit dem Edit-Werkzeug.' }
    $items = @()
    foreach ($words in $sc.Calls) {
        if ($null -eq $words) { return 'EINSPIEL-SPERRE: sprint_merge.ps1 ueber Start-Process ist nicht pruefbar (Argumente nicht lesbar). Aufruf woertlich: .\scripts\dev\sprint_merge.ps1 -Sprint <s> -Package <p>' }
        $a = ConvertFrom-ScriptArgs $words @('Sprint', 'Package', 'Branch', 'MainRoot', 'SessionId', 'NoFetch') @('NoFetch')
        if ($a -is [string]) { return "EINSPIEL-SPERRE: Aufruf von sprint_merge.ps1 nicht pruefbar ($a). Aufruf woertlich: .\scripts\dev\sprint_merge.ps1 -Sprint <s> -Package <p>" }
        if (-not $a.Sprint -or -not $a.Package) { return 'EINSPIEL-SPERRE: sprint_merge.ps1 ohne -Sprint oder -Package ist nicht pruefbar. Aufruf: .\scripts\dev\sprint_merge.ps1 -Sprint <s> -Package <p>' }
        $root = if ($a.MainRoot) { Resolve-GuardPath $a.MainRoot $Cwd } else { $MainRoot }
        try { $reg = & $ReadRegister $root $a.Sprint }
        catch { return "EINSPIEL-SPERRE: Register von $($a.Sprint) nicht lesbar ($($_.Exception.Message)); ohne Sammel-Zweig und Zweig keine Pruefung von $($a.Package)." }
        if ($null -eq $reg) { return "EINSPIEL-SPERRE: Register von $($a.Sprint) nicht gefunden (.claude\sprint\$($a.Sprint).json unter $root); ohne Register kein Sammel-Zweig und keine Pruefung von $($a.Package). Sprint-Namen pruefen." }
        # Ziel nur aus dem Register (integ_branch), nie aus dem Sprint-Namen gebaut: Der Sammel-Zweig heisst nicht immer integ/<sprint>.
        # Dasselbe Muster wie der Beleg: ein Wert, den der Beleg nie annaehme, sperrt schon hier (eine Meldung je Fehler).
        $t = [string]$reg.integ_branch
        if (-not (Test-MergeRecordTarget $t)) { return "EINSPIEL-SPERRE: Im Register von $($a.Sprint) steht kein Sammel-Zweig (integ_branch); ohne Ziel keine Pruefung. Nachtragen nur durch die Leitung: .\scripts\dev\sprint_integ_worktree.ps1 -Branch <sammel-zweig>." }
        $br = [string]$a.Branch
        if (-not $br) {
            $e = @($reg.pakete | Where-Object { $_ -and "$($_.paket)" -ceq $a.Package })
            if ($e.Count) { $br = [string]$e[0].branch }
            if (-not $br) { return "EINSPIEL-SPERRE: Zu $($a.Sprint)/$($a.Package) steht kein Zweig im Register und keiner im Aufruf (-Branch); ohne Zweig keine Pruefung." }
        }
        $b = $br; $d = $root
        $items += @{ Target = $t; Rev = $b; Tip = $b; Dir = $d; Root = $d; Sprint = [string]$a.Sprint; Package = [string]$a.Package; Script = $true
            Files = { & $ChangedFiles $t $b $d }.GetNewClosure() }
    }
    return , $items
}

# Nur die angemeldete Leitung spielt ueber sprint_merge.ps1 ein (wie R12a beim Hochladen); ohne bekannte Leitung niemand.
function Test-SprintMergeRoleRule([string]$Command, [string]$SessionId, [string]$LeadId) {
    $sc = Get-ScriptCalls $Command 'sprint_merge'
    if (-not $sc.Calls.Count -and -not $sc.Unresolved) { return $null }
    if ($SessionId -and $LeadId -and $SessionId -ceq $LeadId) { return $null }
    return "EINSPIEL-SPERRE: Nur die angemeldete Sprint-Leitung spielt ein (Leitung ist $(if ($LeadId) { $LeadId } else { 'nicht eindeutig' })). Commit-Hash und Stempel per SendMessage an die Leitung; sie spielt ein."
}

function Test-MergeAbnahmeRule([string]$Command, [scriptblock]$CurrentBranch, [scriptblock]$ResolveCommit, [scriptblock]$ChangedFiles,
    [scriptblock]$HasVermerk, [scriptblock]$CommitFiles = { param($r) @() }, [scriptblock]$PrInfo = { param($s) $null }, [string]$Cwd = '',
    [object]$ScriptItems = @()) {
    if ($ScriptItems -is [string]) { return $ScriptItems }
    $items = Get-IncomingChanges $Command $CurrentBranch $ResolveCommit $ChangedFiles $CommitFiles $PrInfo $Cwd
    if ($items -is [string]) { return $items }
    $items = @($items) + @($ScriptItems)
    foreach ($it in $items) {
        if ($it.Target -notmatch $script:ProtectedMergeTarget) { continue }
        try { $files = @(& $it.Files) }
        catch { return "ABNAHME-SPERRE: Dateien von $($it.Rev) fuer $($it.Target) nicht lesbar ($($_.Exception.Message)); ohne Dateiliste keine Pruefung. Erst git fetch, dann erneut." }
        $ui = @($files | Where-Object { $_ -and (Test-UiSurfacePath $_) })
        if (-not $ui.Count) { continue }
        $hash = if ($it.Tip -match '^[0-9a-f]{40}$') { $it.Tip } else { & $ResolveCommit $it.Tip $it.Dir }
        if ($hash -and (& $HasVermerk 'abnahme' $hash)) { continue }
        $shown = ($ui | Select-Object -First 5) -join ', '
        $more = if ($ui.Count -gt 5) { " und $($ui.Count - 5) weitere" } else { '' }
        $ref = if ($hash) { $hash } else { $it.Tip }
        return "ABNAHME-SPERRE: Owner hat $($it.Rev) ($(([string]$ref).Substring(0, [Math]::Min(8, ([string]$ref).Length)))) fuer $($it.Target) noch nicht abgenommen: $shown$more. Erst Vorher/Nachher vorlegen (Skill /build-ui), nach seinem Wort: $(Get-OwnerVermerkHint 'abnahme' $ref)"
    }
    return $null
}

# Gruen vor integ (R13). $GetRuns: { param($sha) -> Laeufe dieses vollen Hashs (wirft, wenn GitHub nicht antwortet) };
# $IsContained: { param($hash) -> bool, ob HEAD den Commit schon enthaelt }. Die Dateien der Eingehenden braucht nur R1.
# Dazu der Beleg der Pruefung vor dem Einspielen (sprint_merge_check.ps1 -Record) fuer genau den eingehenden Kopf, auch mit Vermerk
# merge-ungeprueft (der gilt nur dem Lauf): $HasRecord { param($hash, $target, $root) -> bool }; $root = -MainRoot eines
# sprint_merge-Aufrufs, sonst leer (dann der Haupt-Checkout). Ohne Beleg frei ist nur ein Kopf,
# den origin/main schon enthaelt ($OnMain { param($hash, $dir) -> bool }): Er kam durch die Sperren vor main.
# $HasMergeHead { param($dir) -> bool }: git merge --continue ohne offenen Merge setzt nichts fort, er waere nur eine andere
# Schreibweise eines Einspielens und bleibt im Sammel-Zweig gesperrt.
function Test-IntegGreenRule([string]$Command, [scriptblock]$CurrentBranch, [scriptblock]$ResolveCommit, [scriptblock]$HasVermerk,
    [scriptblock]$GetRuns, [scriptblock]$CommitFiles = { param($r) @() }, [scriptblock]$PrInfo = { param($s) $null },
    [scriptblock]$IsContained = { param($h) $false }, [string]$Cwd = '', [object]$ScriptItems = @(),
    [scriptblock]$HasRecord = { param($h, $t, $d) $false }, [scriptblock]$OnMain = { param($h, $d) $false },
    [scriptblock]$HasMergeHead = { param($d) $false }) {
    if ($ScriptItems -is [string]) { return $ScriptItems }
    foreach ($g in (Get-GitCallsAt $Command $Cwd)) {
        if ($g.Sub -ne 'merge' -or $g.Args -notcontains '--continue') { continue }
        $wd = [string]$g.WorkDir
        if ([string](& $CurrentBranch $wd) -match $script:IntegMergeTarget -and -not (& $HasMergeHead $wd)) {
            return 'EINSPIEL-SPERRE: git merge --continue ohne offenen Merge (kein MERGE_HEAD) setzt nichts fort. Einspielen in den Sammel-Zweig nur ueber .\scripts\dev\sprint_merge.ps1 -Sprint <s> -Package <p>.'
        }
    }
    $items = Get-IncomingChanges $Command $CurrentBranch $ResolveCommit { param($base, $rev) @() } $CommitFiles $PrInfo $Cwd
    if ($items -is [string]) { return $items }
    $items = @($items) + @($ScriptItems)
    foreach ($it in $items) {
        if ($it.Target -notmatch $script:IntegMergeTarget) { continue }
        $isPr = "$($it.Rev)" -like 'PR *'
        $hash = if ($it.Tip -match '^[0-9a-f]{40}$') { $it.Tip } else { & $ResolveCommit $it.Tip $it.Dir }
        if (-not $hash) { return "GRUEN-SPERRE: $($it.Rev) laesst sich nicht zu einem Commit aufloesen; ohne Hash keine Pruefung der GitHub-Laeufe fuer $($it.Target). Erst git fetch." }
        if (-not $isPr -and -not $it.Script) {
            $cur = [string](& $CurrentBranch $it.Dir)
            if ($it.Target -eq $cur -and (& $IsContained $hash $it.Dir)) { continue }
        }
        $r = Test-IntegIncomingRuns $it $hash $HasVermerk $GetRuns $isPr
        if ($r) { return $r }
        if ((& $HasRecord $hash $it.Target ([string]$it.Root)) -or (& $OnMain $hash $it.Dir)) { continue }
        $s = if ($it.Sprint) { $it.Sprint } else { '<sprint>' }
        $p = if ($it.Package) { $it.Package } else { '<paket>' }
        $z = if ($isPr -or "$($it.Rev)" -match '^[0-9a-f]{7,40}$') { '<zweig>' } else { "$($it.Rev)" -replace '^origin/', '' }
        return "EINSPIEL-SPERRE: Fuer $($it.Rev) ($(([string]$hash).Substring(0, 8))) nach $($it.Target) fehlt der Beleg der Pruefung vor dem Einspielen fuer genau diesen Stand. Weg (aus dem Haupt-Checkout): ``.\scripts\dev\sprint_merge_check.ps1 -Sprint $s -Paket $p -Zweig $z -Record``, dann ``.\scripts\dev\sprint_merge.ps1 -Sprint $s -Package $p``. Ein weiterer Commit auf dem Zweig braucht eine neue Pruefung."
    }
    return $null
}

# Lauf-Teil von R13 fuer einen eingehenden Kopf: Sperr-Text oder $null. Vermerk merge-ungeprueft erlaubt nur diesen Teil.
function Test-IntegIncomingRuns($it, [string]$hash, [scriptblock]$HasVermerk, [scriptblock]$GetRuns, [bool]$isPr) {
    if (& $HasVermerk 'merge-ungeprueft' $hash) { return $null }
    $short = ([string]$hash).Substring(0, 8)
    try { $runs = @(& $GetRuns $hash) }
    catch {
        return "GRUEN-SPERRE: GitHub-Laeufe fuer $($it.Rev) ($short) nicht abrufbar ($($_.Exception.Message)); ohne Antwort kein Merge nach $($it.Target). Netz oder Token pruefen, erneut versuchen. Nur mit Owner-Wort: $(Get-OwnerVermerkHint 'merge-ungeprueft' $hash)"
    }
    $missing = @()
    foreach ($wf in $script:IntegIncomingWorkflows) {
        $v = Get-CiWaitVerdict -Runs $runs -Workflow $wf -Sha $hash -IncludeBranchRuns
        if ($v.verdict -eq 'green') { continue }
        $state = switch ($v.verdict) { 'red' { 'nicht gruen' } 'pending' { 'laeuft noch' } default { 'kein Lauf' } }
        $missing += "$wf ($state)"
    }
    if (-not $missing.Count) { return $null }
    $branch = if ($isPr -or "$($it.Rev)" -match '^[0-9a-f]{7,40}$') { '<branch>' } else { "$($it.Rev)" -replace '^origin/', '' }
    return "GRUEN-SPERRE: $($it.Rev) ($short) hat auf GitHub keinen gruenen ci-Lauf: $($missing -join ', '). Nach $($it.Target) kommt nur, was ci gruen gesehen hat; der grosse Lauf folgt gebuendelt an der Anfrage Sammel-Zweig -> main. Weg: Branch pushen lassen (Leitung, startet ci), sonst ``.\scripts\dev\workflow_run.ps1 -Workflow ci -Ref $branch``, abwarten mit ``scripts\check_ci_status.ps1 -Wait ci -Sha $hash`` im Hintergrund. Nur mit Owner-Wort: $(Get-OwnerVermerkHint 'merge-ungeprueft' $hash)"
}

function Test-ProxmoxRule([string]$Command, [string[]]$Hosts, [string]$SessionId, [string]$OperatorId) {
    $hostList = @($Hosts | Where-Object { $_ -and $_.Trim() -and -not $_.Trim().StartsWith('#') } | ForEach-Object { $_.Trim() })
    if (-not $hostList.Count) { return $null }
    foreach ($tokens in (Split-GuardCommand $Command)) {
        $tool = @($tokens | Where-Object { $_ -match '^(.*[\\/])?(ssh|scp|sftp|rsync|plink|pscp)(\.exe)?$' })
        if (-not $tool.Count) { continue }
        $hit = $false
        foreach ($h in $hostList) {
            $esc = [regex]::Escape($h)
            if (@($tokens | Where-Object { $_ -match "(^|@)$esc(:|$)" }).Count) { $hit = $true }
        }
        if (-not $hit) { continue }
        if ($OperatorId -and $SessionId -eq $OperatorId) { return $null }
        $who = if ($OperatorId) { "Operator-Session $OperatorId" } else { 'Operator-Session (.local/proxmox_operator_session.txt fehlt)' }
        return "PROXMOX-SPERRE: Proxmox nur ueber die $who; Auftrag per SendMessage, schreibende Schritte bestaetigt der Owner dort (Owner-Charta)."
    }
    return $null
}

function Read-FirstLine([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $l = @([System.IO.File]::ReadAllLines($Path, [System.Text.UTF8Encoding]::new($false)) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($l.Count) { return $l[0] } else { return $null }
}

# Alle Regeln gegen echten Zustand. -RepoDir: Arbeitsordner des Befehls; Haupt-Checkout fuer Vermerke, Leitung, Proxmox-Liste.
# Rueckgabe: Sperr-Grund oder $null.
function Invoke-RuleGuards([string]$Command, [string]$RepoDir, [string]$SessionId, [string]$MainRoot) {
    if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $RepoDir }
    # $Dir: Ordner, in dem der Befehl wirklich laeuft; ein Ordner, den es nicht gibt (oder ein nicht aufloesbarer Ausdruck), bleibt der Arbeitsordner.
    $git = {
        param([string[]]$GitArgs, [string]$Dir)
        $d = if ($Dir -and (Test-Path -LiteralPath $Dir -PathType Container)) { $Dir } else { $RepoDir }
        $o = (& git -C $d @GitArgs 2>$null); if ($LASTEXITCODE -ne 0) { return $null }; return $o
    }.GetNewClosure()
    $resolve = { param($rev, $dir) $h = & $git @('rev-parse', '--verify', '--quiet', "$rev^{commit}") $dir; if ($h) { ([string]$h).Trim() } }.GetNewClosure()
    $isTag = { param($name) [bool](& $git @('rev-parse', '--verify', '--quiet', "refs/tags/$name")) }.GetNewClosure()
    $branch = { param($dir) $b = & $git @('rev-parse', '--abbrev-ref', 'HEAD') $dir; if ($b) { ([string]$b).Trim() } }.GetNewClosure()
    # Dateilisten werfen bei git-Fehler: $git gibt dann wie bei "keine Datei" $null zurueck, und eine leere Liste hiesse "frei".
    $diffNames = {
        param([string[]]$Range, [string]$Dir)
        $d = if ($Dir -and (Test-Path -LiteralPath $Dir -PathType Container)) { $Dir } else { $RepoDir }
        $o = @(& git -C $d diff --name-only @Range 2>$null); if ($LASTEXITCODE -ne 0) { throw "git diff $($Range -join ' '): Exit $LASTEXITCODE" }; $o
    }.GetNewClosure()
    $changed = { param($base, $rev, $dir) & $diffNames @("$base...$rev") $dir }.GetNewClosure()
    $commitFiles = {
        param($rev, $dir)
        if ($rev -match '\.\.') { & $diffNames @($rev) $dir } else { & $diffNames @("$rev^", $rev) $dir }
    }.GetNewClosure()
    # Anfrage-Daten ueber die App (Get-PullRequestInfo, github_runs.ps1): Funktion als Verweis wie $gwr unten (im Closure sind die
    # Funktionen dieser Datei nicht sichtbar). Fehlt sie oder scheitert der Abruf, bleibt $null und die Sperre sagt "nicht pruefbar".
    $gpi = ${function:Get-PullRequestInfo}
    $prInfo = { param($sel) if (-not $gpi) { return $null }; try { return (& $gpi $sel) } catch { return $null } }.GetNewClosure()
    # R1 und R13 fragen dieselbe PR-Info: einmal je Auswahl, nicht zweimal die API.
    $prMemo = @{}; $prInfoRaw = $prInfo
    $prInfo = { param($sel) $k = [string]$sel; if (-not $prMemo.ContainsKey($k)) { $prMemo[$k] = & $prInfoRaw $sel }; return $prMemo[$k] }.GetNewClosure()
    $contained = {
        param($hash, $dir)
        $d = if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) { $dir } else { $RepoDir }
        & git -C $d merge-base --is-ancestor $hash HEAD 2>$null | Out-Null; return ($LASTEXITCODE -eq 0)
    }.GetNewClosure()
    # Funktion als Verweis (wie Test-OwnerVermerk unten): im Closure sind die Funktionen dieser Datei nicht sichtbar.
    $gwr = ${function:Get-WorkflowRuns}
    $runsOf = { param($sha) @(& $gwr "head_sha=$sha&per_page=100") }.GetNewClosure()
    $main = $MainRoot
    # Funktion als Verweis: Ein GetNewClosure-Block sieht nur globale Funktionen, nicht die des Hook-Skripts, das diese Datei laedt.
    $tov = ${function:Test-OwnerVermerk}
    $has = { param($art, $ref) & $tov $main $art $ref }.GetNewClosure()

    $r = Test-NoVerifyRule $Command; if ($r) { return $r }
    $lead = $null; $isWork = $false; $leadUnclear = ''
    if ($MainRoot) {
        $sr = Get-SessionRole -MainRoot $MainRoot -SessionId $SessionId
        $lead = $sr.Lead; $isWork = $sr.Role -eq 'work'
        if (-not $lead -and ($sr.LeadIds.Count -or $sr.LeadError)) { $leadUnclear = $sr.Reason }
    }
    $r = Test-SubSessionPushRule $Command $SessionId $lead $isWork $leadUnclear; if ($r) { return $r }
    $r = Test-PushLocationRule $Command $RepoDir $MainRoot $SessionId $lead; if ($r) { return $r }
    $r = Test-ProtectedPushRule $Command $resolve $isTag $branch $has; if ($r) { return $r }
    $r = Test-SprintMergeRoleRule $Command $SessionId $lead; if ($r) { return $r }
    $rsr = ${function:Read-SessionRoleText}
    $readReg = {
        param($root, $sprint)
        $t = & $rsr (Join-Path $root ".claude\sprint\$sprint.json")
        if ($null -eq $t) { return $null }
        return ($t | ConvertFrom-Json -DateKind String)
    }.GetNewClosure()
    $scriptItems = Get-SprintMergeItems $Command $RepoDir $MainRoot $resolve $changed $readReg
    $ter = ${function:Test-MergeRecord}
    $hasRecord = { param($hash, $target, $root) & $ter $(if ($root) { $root } else { $main }) $hash $target }.GetNewClosure()
    $onMain = {
        param($hash, $dir)
        $d = if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) { $dir } else { $RepoDir }
        & git -C $d merge-base --is-ancestor $hash 'refs/remotes/origin/main' 2>$null | Out-Null; return ($LASTEXITCODE -eq 0)
    }.GetNewClosure()
    $mergeHead = {
        param($dir)
        $d = if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) { $dir } else { $RepoDir }
        $mh = (& git -C $d rev-parse --path-format=absolute --git-path MERGE_HEAD 2>$null)
        return ($LASTEXITCODE -eq 0 -and $mh -and (Test-Path -LiteralPath ([string]$mh).Trim() -PathType Leaf))
    }.GetNewClosure()
    $r = Test-MergeAbnahmeRule $Command $branch $resolve $changed $has $commitFiles $prInfo $RepoDir $scriptItems; if ($r) { return $r }
    $r = Test-IntegGreenRule $Command $branch $resolve $has $runsOf $commitFiles $prInfo $contained $RepoDir $scriptItems $hasRecord $onMain $mergeHead; if ($r) { return $r }
    if ($MainRoot) {
        $hostFile = Join-Path $MainRoot '.local\proxmox_hosts.txt'
        $hosts = if (Test-Path -LiteralPath $hostFile) { @([System.IO.File]::ReadAllLines($hostFile)) } else { @() }
        $r = Test-ProxmoxRule $Command $hosts $SessionId (Read-FirstLine (Join-Path $MainRoot '.local\proxmox_operator_session.txt'))
        if ($r) { return $r }
    }
    return $null
}
