#Requires -Version 7.6
# role_call_pairs.ps1 -- Bausteine der Rollen-Luecken-Pruefung (Zweig D von scripts/role_test_lint.ps1, Test:
# scripts/dev/role_gap_lint_test.ps1). Per Dot-Sourcing laden.
#   Get-RoleCallPairs   (Rolle, schema.fn)-Paare: Postgres-Knoten gebauter Workflows unter __CRED_POSTGRES_<ROLLE>_(RO|RW)__
#                       (WRITE = Owner-Rolle, ausgenommen), jedes schema.fn_x( der Query ohne SQL-Kommentare; dazu Get-KernRoleCalls.
#   Get-KernRoleCalls   @{Role; Fn; Where} eines Pakets im Dienst kern: SQL-Texte und fn-Namen hinter db.as('<rolle>') und jedes
#                       { fn: '...', role: '...' } und alsoWrites: [...]; Rolle host = Owner-Rolle, ausgenommen. Fn = $null: Aufruf nicht lesbar -> Fehler in
#                       role_test_lint, damit kein Paar still fehlt.
#   Get-RoleTestedFns   schema.fn_x in einem SET-ROLE-Segment irgendeines tests/db/**/*.sql (Segment endet an RESET ROLE,
#                       dem naechsten SET ROLE, ROLLBACK, COMMIT oder Dateiende; ein SET LOCAL gilt bis dahin). Segmente mit
#                       insufficient_privilege sind Negativ-Tests (Aufruf muss scheitern) und zaehlen nicht; ein
#                       EXECUTE format('SET LOCAL ROLE %I') ist unsichtbar (die fn gilt dann als ungetestet).
#   Compare-RoleGap     jede aufgerufene fn hat einen Rollen-Test oder steht mit Grund in der Liste; Orphan = Fehler,
#                       mehr als MaxEntries Eintraege (Standard 0) = Fehler.
#   Get-RoleCatalogBlock  die Paare als SQL-VALUES-Zeilen fuer tests/db/cross/test_role_catalog_exec.sql.
# Grenze: nur Aufrufe in parameters.query der Postgres-Knoten; Aufrufe in Code-Knoten oder im Koerper anderer fns fehlen.
# Getestet zaehlt je fn-Name, nicht je Rolle (die Ausfuehrungsrechte je Paar prueft test_role_catalog_exec.sql).

. (Join-Path $PSScriptRoot 'config_reads.ps1')

function Remove-SqlComments([string]$Sql) {
    $s = [regex]::Replace($Sql, '(?s)/\*.*?\*/', ' ')
    return [regex]::Replace($s, '--[^\r\n]*', '')
}

$roleCallRx = [regex]'\b([a-z][a-z0-9_]*)\.(fn_[a-z0-9_]+)\s*\('
function Get-KernRoleCalls([string]$PkgDir) {
    foreach ($src in (Get-KernSources $PkgDir)) {
        $code = $src.Text; $mask = Get-TsMask $code; $lits = @(Get-TsLiterals $code)
        # fns in den Texten von $From bis $To; ein Name darin steht fuer die Texte seiner Konstante in derselben Datei.
        $fnsIn = { param([int]$From, [int]$To, [bool]$Follow)
            foreach ($l in $lits) {
                if ($l.Start -lt $From -or $l.End -gt $To) { continue }
                if ($l.Text -cmatch '^[a-z][a-z0-9_]*\.fn_[a-z0-9_]+$') { $l.Text }
                foreach ($m in $roleCallRx.Matches((Remove-SqlComments $l.Text))) { "$($m.Groups[1].Value).$($m.Groups[2].Value)" }
            }
            if (-not $Follow) { return }
            foreach ($w in ([regex]::Matches($code.Substring($From, $To - $From), '[A-Za-z_]\w*').Value | Select-Object -Unique)) {
                foreach ($d in [regex]::Matches($mask, "\bconst\s+$w\b[^=;]*=(?!>)")) { & $fnsIn ($d.Index + $d.Length) $mask.IndexOf(';', $d.Index) $false }
            }
        }
        foreach ($m in [regex]::Matches($code, "\bfn:\s*([^,{}]+),\s*role:\s*'([a-z_]+_(?:ro|rw))'")) {
            $fns = @([regex]::Matches($m.Groups[1].Value, "'([a-z0-9_]+\.fn_[a-z0-9_]+)'") | ForEach-Object { $_.Groups[1].Value })
            if (-not $fns.Count) { @{ Role = $m.Groups[2].Value; Fn = $null; Where = $src.Rel } }
            foreach ($f in $fns) { @{ Role = $m.Groups[2].Value; Fn = $f; Where = $src.Rel } }
        }
        # Zweite Schreib-Funktion eines Werkzeugs: laeuft unter der Rolle seines Pakets.
        foreach ($m in [regex]::Matches($mask, '\balsoWrites:\s*(?=\[)')) {
            $role = "$(Split-Path $PkgDir -Leaf)_rw"; $from = $m.Index + $m.Length + 1; $end = Find-Close $mask ($from - 1) '[]'
            foreach ($entry in [regex]::Matches($mask.Substring($from, $end - $from), '[^,\s][^,]*')) {
                $fns = @(& $fnsIn ($from + $entry.Index) ($from + $entry.Index + $entry.Length) $true)
                if (-not $fns.Count) { @{ Role = $role; Fn = $null; Where = $src.Rel } }
                foreach ($f in $fns) { @{ Role = $role; Fn = $f; Where = $src.Rel } }
            }
        }
        foreach ($m in [regex]::Matches($mask, '\.(?:as|tx)\(')) {
            $end = Find-Close $mask ($m.Index + $m.Length - 1)
            $given = Get-Span $code (Get-ArgSpans $mask ($m.Index + $m.Length - 1))[0]   # tx nimmt dahinter noch die Arbeit
            $role = [regex]::Match($given, "^'([a-z_]+)'$").Groups[1].Value
            if ($role -ceq 'host') { continue }
            # Der Rahmen reicht die Rolle des Aufrufers weiter; gezaehlt wird an dessen Stelle.
            if ($src.Rel -like 'provisioning/kern/src/*' -and $given -cmatch '^([\w.]+\.)?role$') { continue }
            # .many|one|fn<...>( direkt dahinter oder an dem Namen, der die Rolle haelt: const db = ...as(..) bzw. (ctx) => ...as(..)
            $call = '\s*\.(?:many|one|fn)\b(?:<[^()]*>)?\('
            $at = @([regex]::new("\G$call").Match($mask, $end + 1) | Where-Object Success)
            $name = [regex]::Match($mask.Substring(0, $m.Index), '\bconst\s+(\w+)\s*=\s*(?:\([^()]*\)\s*=>\s*)?[\w.]*$').Groups[1].Value
            if (-not $at.Count -and $name) { $at = @([regex]::Matches($mask, "\b$name(?:\([^()]*\))?$call")) }
            $open = -not $role -or -not $at.Count
            $fns = @(foreach ($c in $at) {
                    $arg = (Get-ArgSpans $mask ($c.Index + $c.Length - 1))[0]; & $fnsIn $arg.start $arg.end $true
                    # Weder Text noch Konstante dieser Datei: das SQL kommt von woanders.
                    $text = Get-Span $mask $arg
                    if ($text -notmatch '["''`]' -and $mask -notmatch "\bconst\s+$([regex]::Match($text, '^\w+').Value)\b[^=;]*=(?!>)") { $open = $true }
                })
            if ($open) { @{ Role = $role; Fn = $null; Where = $src.Rel } }
            if ($role) { foreach ($f in $fns) { @{ Role = $role; Fn = $f; Where = $src.Rel } } }
        }
    }
}

function Get-RoleCallPairs {
    param([Parameter(Mandatory)][string]$Root)
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $seen = @{}
    $files = @(Get-ChildItem (Join-Path $Root 'packages') -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $d = Join-Path $_.FullName 'workflows'
        if (Test-Path $d) { Get-ChildItem $d -Filter '*.json' -File }
    })
    foreach ($f in $files) {
        $wf = [System.IO.File]::ReadAllText($f.FullName, $u8) | ConvertFrom-Json
        foreach ($n in @($wf.nodes)) {
            if (-not $n.credentials -or -not $n.credentials.postgres) { continue }
            if ([string]$n.credentials.postgres.id -notmatch '^__CRED_POSTGRES_([A-Z0-9_]+)_(RO|RW)__$') { continue }
            $role = ($Matches[1] + '_' + $Matches[2]).ToLower()
            $q = Remove-SqlComments ([string]$n.parameters.query)
            foreach ($m in $roleCallRx.Matches($q)) {
                $fn = "$($m.Groups[1].Value).$($m.Groups[2].Value)"
                $seen["$role|$fn"] = [pscustomobject]@{ Role = $role; Fn = $fn }
            }
        }
    }
    foreach ($d in (Get-ChildItem (Join-Path $Root 'packages') -Directory -ErrorAction SilentlyContinue)) {
        foreach ($c in (Get-KernRoleCalls $d.FullName)) { if ($c.Fn) { $seen["$($c.Role)|$($c.Fn)"] = [pscustomobject]@{ Role = $c.Role; Fn = $c.Fn } } }
    }
    return @($seen.Values | Sort-Object Role, Fn)
}

function Get-RoleTestedFns {
    param([Parameter(Mandatory)][string]$Root)
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $segRx = [regex]'(?is)\bSET\s+(?:LOCAL\s+|SESSION\s+)?ROLE\s+\w+\s*;(.*?)(?:\bRESET\s+ROLE\b|\bSET\s+(?:LOCAL\s+|SESSION\s+)?ROLE\b|\bROLLBACK\b|\bCOMMIT\b|\z)'
    $fnRx = [regex]'\b([a-z][a-z0-9_]*)\.(fn_[a-z0-9_]+)\b'
    $dir = Join-Path $Root 'tests\db'
    $out = @{}
    if (-not (Test-Path $dir)) { return @() }
    foreach ($f in (Get-ChildItem $dir -Recurse -Filter '*.sql' -File)) {
        $code = Remove-SqlComments ([System.IO.File]::ReadAllText($f.FullName, $u8))
        foreach ($s in $segRx.Matches($code)) {
            if ($s.Groups[1].Value -match '(?i)insufficient_privilege') { continue }
            foreach ($m in $fnRx.Matches($s.Groups[1].Value)) { $out["$($m.Groups[1].Value).$($m.Groups[2].Value)"] = $true }
        }
    }
    return @($out.Keys | Sort-Object)
}

function Compare-RoleGap {
    # MaxEntries ist der Deckel der Liste: ohne ihn liesse sich jede neue ungetestete fn mit einem Satz Grund eintragen.
    param($Pairs, [string[]]$Tested, [hashtable]$Allow, [int]$MaxEntries = 0)
    $errors = New-Object System.Collections.Generic.List[string]
    if ($Allow.Count -gt $MaxEntries) {
        $errors.Add("role_test_gap_allowlist: $($Allow.Count) Eintraege, Hoechstzahl $MaxEntries -> Rollen-Test schreiben statt eintragen; die Liste darf nur schrumpfen")
    }
    $called = @($Pairs | ForEach-Object { $_.Fn } | Sort-Object -Unique)
    $roles = @{}
    foreach ($p in $Pairs) { if (-not $roles.ContainsKey($p.Fn)) { $roles[$p.Fn] = @() }; $roles[$p.Fn] += $p.Role }
    foreach ($fn in $called) {
        $isTested = $Tested -contains $fn
        if ($Allow.ContainsKey($fn)) {
            if (-not "$($Allow[$fn])".Trim()) { $errors.Add("role_test_gap_allowlist: Eintrag '$fn' ohne Grund (welcher Rollen-Test fehlt?)") }
            if ($isTested) { $errors.Add("role_test_gap_allowlist: '$fn' hat inzwischen einen SET-ROLE-Test -> Eintrag entfernen; die Liste darf nur schrumpfen") }
            continue
        }
        if (-not $isTested) {
            $errors.Add("$fn wird von einem Workflow oder im Dienst kern unter $(($roles[$fn] | Sort-Object -Unique) -join '/') aufgerufen, hat aber keinen SET-ROLE-Perspektiv-Test (tests/db) -> Rollen-Test schreiben (Muster: tests/db/cross/test_role_permissions.sql)")
        }
    }
    foreach ($k in $Allow.Keys) {
        if ($called -notcontains $k) { $errors.Add("role_test_gap_allowlist: '$k' wird nirgends unter enger Rolle mehr aufgerufen -> Eintrag entfernen; die Liste darf nur schrumpfen") }
    }
    return [pscustomobject]@{ Errors = @($errors) }
}

function Get-RoleCatalogBlock {
    param($Pairs)
    $rows = @($Pairs | Sort-Object Role, Fn | ForEach-Object { "  ('$($_.Role)', '$($_.Fn)')" })
    return ($rows -join ",`n")
}
