#Requires -Version 7.6
# rule_guards.ps1 -- Sperren fuer Shell-Befehle aus der Owner-Charta (Root-CLAUDE.md): Claude merkt am Ort des Fehlers, was fehlt.
# Schutz gegen Vergessen, nicht gegen Absicht (Owner-Charta, Root-CLAUDE.md); Textabgleich wie alle Shell-Waechter.
#   R1 Abnahme:   git merge, pull, cherry-pick, rebase und gh pr merge nach integ*/main eines Stands, der Nutzer-Oberflaeche
#                 aendert -> Owner-Vermerk abnahme fuer dessen Commit. Nicht pruefbar (pull ohne bekannten Stand, PR nicht lesbar)
#                 -> gesperrt. Nicht erkannt: git am, git apply, Datei-Kopien; deren Commit faengt scripts/app_window_commit_guard.ps1
#                 nur fuer die Mini-App ab.
#   R13 Gruen:    dieselben Befehle nach integ/*: der eingehende Commit (Merge-Kopf, bei cherry-pick der gepickte) braucht auf GitHub
#                 einen abgeschlossenen ci-Lauf mit success (free-gates und genericity laufen an der Anfrage integ/* -> main), sonst Owner-Vermerk merge-ungeprueft fuer genau diesen Commit. GitHub nicht erreichbar -> gesperrt. Schon in
#                 HEAD enthaltene Staende und Ziele ausser integ/* (main: main_push_guard) bleiben frei.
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

$script:ProtectedMergeTarget = '^(main|master|integ(/.+)?)$'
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
# der Stand nicht pruefbar ist. Abgedeckt: git merge, pull, cherry-pick, rebase und gh pr merge.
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
    return , $items
}

function Test-MergeAbnahmeRule([string]$Command, [scriptblock]$CurrentBranch, [scriptblock]$ResolveCommit, [scriptblock]$ChangedFiles,
    [scriptblock]$HasVermerk, [scriptblock]$CommitFiles = { param($r) @() }, [scriptblock]$PrInfo = { param($s) $null }, [string]$Cwd = '') {
    $items = Get-IncomingChanges $Command $CurrentBranch $ResolveCommit $ChangedFiles $CommitFiles $PrInfo $Cwd
    if ($items -is [string]) { return $items }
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
function Test-IntegGreenRule([string]$Command, [scriptblock]$CurrentBranch, [scriptblock]$ResolveCommit, [scriptblock]$HasVermerk,
    [scriptblock]$GetRuns, [scriptblock]$CommitFiles = { param($r) @() }, [scriptblock]$PrInfo = { param($s) $null },
    [scriptblock]$IsContained = { param($h) $false }, [string]$Cwd = '') {
    $items = Get-IncomingChanges $Command $CurrentBranch $ResolveCommit { param($base, $rev) @() } $CommitFiles $PrInfo $Cwd
    if ($items -is [string]) { return $items }
    foreach ($it in $items) {
        if ($it.Target -notmatch $script:IntegMergeTarget) { continue }
        $isPr = "$($it.Rev)" -like 'PR *'
        $hash = if ($it.Tip -match '^[0-9a-f]{40}$') { $it.Tip } else { & $ResolveCommit $it.Tip $it.Dir }
        if (-not $hash) { return "GRUEN-SPERRE: $($it.Rev) laesst sich nicht zu einem Commit aufloesen; ohne Hash keine Pruefung der GitHub-Laeufe fuer $($it.Target). Erst git fetch." }
        if (-not $isPr) {
            $cur = [string](& $CurrentBranch $it.Dir)
            if ($it.Target -eq $cur -and (& $IsContained $hash $it.Dir)) { continue }
        }
        if (& $HasVermerk 'merge-ungeprueft' $hash) { continue }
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
        if (-not $missing.Count) { continue }
        $branch = if ($isPr -or "$($it.Rev)" -match '^[0-9a-f]{7,40}$') { '<branch>' } else { "$($it.Rev)" -replace '^origin/', '' }
        return "GRUEN-SPERRE: $($it.Rev) ($short) hat auf GitHub keinen gruenen ci-Lauf: $($missing -join ', '). Nach $($it.Target) kommt nur, was ci gruen gesehen hat; der grosse Lauf folgt gebuendelt an der Anfrage Sammel-Zweig -> main. Weg: Branch pushen lassen (Leitung, startet ci), sonst ``.\scripts\dev\workflow_run.ps1 -Workflow ci -Ref $branch``, abwarten mit ``scripts\check_ci_status.ps1 -Wait ci -Sha $hash`` im Hintergrund. Nur mit Owner-Wort: $(Get-OwnerVermerkHint 'merge-ungeprueft' $hash)"
    }
    return $null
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
    $r = Test-MergeAbnahmeRule $Command $branch $resolve $changed $has $commitFiles $prInfo $RepoDir; if ($r) { return $r }
    $r = Test-IntegGreenRule $Command $branch $resolve $has $runsOf $commitFiles $prInfo $contained $RepoDir; if ($r) { return $r }
    if ($MainRoot) {
        $hostFile = Join-Path $MainRoot '.local\proxmox_hosts.txt'
        $hosts = if (Test-Path -LiteralPath $hostFile) { @([System.IO.File]::ReadAllLines($hostFile)) } else { @() }
        $r = Test-ProxmoxRule $Command $hosts $SessionId (Read-FirstLine (Join-Path $MainRoot '.local\proxmox_operator_session.txt'))
        if ($r) { return $r }
    }
    return $null
}
