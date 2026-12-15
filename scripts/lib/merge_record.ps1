#Requires -Version 7.6
# merge_record.ps1 -- Beleg der Pruefung vor dem Einspielen: eine Adresse fuer Ablage, Form und Lesen. Dot-sourcen; laedt nichts weiter.
#   Get-MergeRecordPath <haupt-checkout> <sprint> <paket> <voller hash>
#     -> .claude/sprint/belege/<sprint>/<paket>/einspielen-<hash12>.json (neben den Belegen der Pruefungen, scripts/lib/sprint_evidence.ps1)
#   ConvertTo-MergeRecordText <sprint> <paket> <zweig> <voller hash> <zeit> <ziel> -> JSON-Text {art, sprint, paket, zweig, head, target, zeit}
#   Test-MergeRecordTarget <ziel> -> $true nur fuer einen Sammel-Zweig integ/<name>[/<name>...] (das eine Muster dafuer)
#   Test-MergeRecord <haupt-checkout> <voller hash> <ziel>
#     -> $true, wenn irgendein Beleg (alle Sprint- und Paket-Ordner) genau diesen vollen Hash und genau dieses Ziel nennt; wirft nie,
#        unlesbar = kein Beleg. Das Ziel kommt beim Schreiben aus dem Register (integ_branch), beim Lesen aus dem Zweig, in den
#        eingespielt wird; aus einem Namen gebaut wird es nirgends (ein Sammel-Zweig heisst nicht immer integ/<sprint>).
# Schreiber: scripts/dev/sprint_merge_check.ps1 -Record. Leser: R13 in scripts/lib/rule_guards.ps1. Test: scripts/dev/rule_guards_test.ps1
# und scripts/dev/sprint_evidence_test.ps1 (Schreiben und Lesen derselben Datei).

$script:MergeRecordName = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
$script:MergeRecordTarget = '^integ/[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$'

# Das eine Muster fuer den Sammel-Zweig: Beleg, sprint_merge_check -Record und die Sperre R13 (Register-Feld integ_branch) fragen hier.
function Test-MergeRecordTarget([string]$Target) {
    return ($Target -cmatch $script:MergeRecordTarget -and $Target -notmatch '\.\.')
}

function Get-MergeRecordPath([string]$Main, [string]$Sprint, [string]$Paket, [string]$Head) {
    foreach ($n in $Sprint, $Paket) { if ($n -notmatch $script:MergeRecordName) { throw "Name '$n' taugt nicht als Ordner eines Belegs" } }
    if ($Head -notmatch '^[0-9a-f]{40}$') { throw "Kopf '$Head' ist kein voller Hash" }
    return (Join-Path $Main ".claude\sprint\belege\$Sprint\$Paket\einspielen-$($Head.Substring(0, 12)).json")
}

function ConvertTo-MergeRecordText([string]$Sprint, [string]$Paket, [string]$Zweig, [string]$Head, [string]$Zeit, [string]$Target) {
    if (-not (Test-MergeRecordTarget $Target)) { throw "Ziel '$Target' ist kein Sammel-Zweig integ/..." }
    $o = [ordered]@{ art = 'einspielen'; sprint = $Sprint; paket = $Paket; zweig = $Zweig; head = $Head; target = $Target; zeit = $Zeit }
    return (($o | ConvertTo-Json -Depth 3).Replace("`r`n", "`n") + "`n")
}

function Test-MergeRecord([string]$Main, [string]$Head, [string]$Target) {
    try {
        if (-not (Test-MergeRecordTarget $Target) -or $Head -notmatch '^[0-9a-f]{40}$' -or -not $Main) { return $false }
        $dir = Join-Path $Main '.claude\sprint\belege'
        if (-not [System.IO.Directory]::Exists($dir)) { return $false }
        $name = "einspielen-$($Head.Substring(0, 12)).json"
        foreach ($sp in [System.IO.Directory]::GetDirectories($dir)) {
            foreach ($pk in [System.IO.Directory]::GetDirectories($sp)) {
                $f = Join-Path $pk $name
                if (-not [System.IO.File]::Exists($f)) { continue }
                try { $r = [System.IO.File]::ReadAllText($f, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json -DateKind String } catch { continue }
                if ("$($r.art)" -ceq 'einspielen' -and "$($r.head)" -ceq $Head -and "$($r.target)" -ceq $Target -and
                    "$($r.sprint)" -ceq [System.IO.Path]::GetFileName($sp) -and "$($r.paket)" -ceq [System.IO.Path]::GetFileName($pk)) { return $true }
            }
        }
        return $false
    } catch { return $false }
}
