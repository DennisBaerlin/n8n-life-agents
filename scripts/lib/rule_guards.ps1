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
#   R14 Proxmox:  ssh/scp/sftp/rsync auf eine Adresse aus .local/proxmox_hosts.txt nur aus der Session in
#                 .local/proxmox_operator_session.txt. Ohne Adressliste offen (das Repo kennt keine Adressen).
# Die Pruef-Funktionen bekommen Git-Abfragen als Scriptblocks (testbar ohne Repo); Invoke-RuleGuards baut die echten.
# Verdrahtung: .claude/hooks/enforce_owner_rules.ps1 im Shell-Waechter-Verteiler (.claude/hooks/lib/guard_dispatch.ps1).
# Tests: scripts/dev/rule_guards_test.ps1 (Regeln), scripts/dev/owner_rules_hook_test.ps1 (Weg ueber das Tor).

. (Join-Path $PSScriptRoot 'owner_vermerk.ps1')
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
        return "PROXMOX-SPERRE: Proxmox nur ueber die $who; Auftrag per SendMessage, schreibende Schritte bestaetigt der Owner dort (CLAUDE.md)."
    }
    return $null
}

function Read-FirstLine([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $l = @([System.IO.File]::ReadAllLines($Path, [System.Text.UTF8Encoding]::new($false)) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($l.Count) { return $l[0] } else { return $null }
}

# Alle Regeln gegen echten Zustand. -RepoDir: Arbeitsordner des Befehls; Haupt-Checkout fuer Vermerke und Proxmox-Liste.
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
    # Anfrage-Daten ueber die App (Get-PullRequestInfo, github_runs.ps1): Funktion als Verweis wie $tov unten (im Closure sind die
    # Funktionen dieser Datei nicht sichtbar). Fehlt sie oder scheitert der Abruf, bleibt $null und die Sperre sagt "nicht pruefbar".
    $gpi = ${function:Get-PullRequestInfo}
    $prInfo = { param($sel) if (-not $gpi) { return $null }; try { return (& $gpi $sel) } catch { return $null } }.GetNewClosure()
    $main = $MainRoot
    # Funktion als Verweis: Ein GetNewClosure-Block sieht nur globale Funktionen, nicht die des Hook-Skripts, das diese Datei laedt.
    $tov = ${function:Test-OwnerVermerk}
    $has = { param($art, $ref) & $tov $main $art $ref }.GetNewClosure()

    $r = Test-NoVerifyRule $Command; if ($r) { return $r }
    $r = Test-ProtectedPushRule $Command $resolve $isTag $branch $has; if ($r) { return $r }
    $r = Test-MainMergeRule $Command $prInfo; if ($r) { return $r }
    if ($MainRoot) {
        $hostFile = Join-Path $MainRoot '.local\proxmox_hosts.txt'
        $hosts = if (Test-Path -LiteralPath $hostFile) { @([System.IO.File]::ReadAllLines($hostFile)) } else { @() }
        $r = Test-ProxmoxRule $Command $hosts $SessionId (Read-FirstLine (Join-Path $MainRoot '.local\proxmox_operator_session.txt'))
        if ($r) { return $r }
    }
    return $null
}
