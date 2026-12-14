#Requires -Version 7.6
# merge_record.ps1 -- Beleg der Pruefung vor dem Einspielen: eine Adresse fuer Ablage, Form und Lesen. Dot-sourcen; laedt nichts weiter.
#   Get-MergeRecordPath <haupt-checkout> <sprint> <paket> <voller hash>
#     -> .claude/sprint/belege/<sprint>/<paket>/einspielen-<hash12>.json (neben den Belegen der Pruefungen, scripts/lib/sprint_evidence.ps1)
#   ConvertTo-MergeRecordText <sprint> <paket> <zweig> <voller hash> <zeit> -> JSON-Text {art, sprint, paket, zweig, head, zeit}
#   Test-MergeRecord <haupt-checkout> <voller hash> <ziel integ/<sprint>>
#     -> $true, wenn ein Beleg dieses Sprints fuer genau diesen vollen Hash vorliegt (gleich welches Paket); wirft nie, unlesbar = kein Beleg.
# Schreiber: scripts/dev/sprint_merge_check.ps1 -Record. Leser: R13 in scripts/lib/rule_guards.ps1. Test: scripts/dev/rule_guards_test.ps1
# und scripts/dev/sprint_evidence_test.ps1 (Schreiben und Lesen derselben Datei).

$script:MergeRecordName = '^[A-Za-z0-9][A-Za-z0-9._-]*$'

function Get-MergeRecordPath([string]$Main, [string]$Sprint, [string]$Paket, [string]$Head) {
    foreach ($n in $Sprint, $Paket) { if ($n -notmatch $script:MergeRecordName) { throw "Name '$n' taugt nicht als Ordner eines Belegs" } }
    if ($Head -notmatch '^[0-9a-f]{40}$') { throw "Kopf '$Head' ist kein voller Hash" }
    return (Join-Path $Main ".claude\sprint\belege\$Sprint\$Paket\einspielen-$($Head.Substring(0, 12)).json")
}

function ConvertTo-MergeRecordText([string]$Sprint, [string]$Paket, [string]$Zweig, [string]$Head, [string]$Zeit) {
    $o = [ordered]@{ art = 'einspielen'; sprint = $Sprint; paket = $Paket; zweig = $Zweig; head = $Head; zeit = $Zeit }
    return (($o | ConvertTo-Json -Depth 3).Replace("`r`n", "`n") + "`n")
}

function Test-MergeRecord([string]$Main, [string]$Head, [string]$Target) {
    try {
        if ($Target -notmatch '^integ/(.+)$') { return $false }
        $sprint = $Matches[1]
        if ($sprint -notmatch $script:MergeRecordName -or $Head -notmatch '^[0-9a-f]{40}$' -or -not $Main) { return $false }
        $dir = Join-Path $Main ".claude\sprint\belege\$sprint"
        if (-not [System.IO.Directory]::Exists($dir)) { return $false }
        foreach ($pk in [System.IO.Directory]::GetDirectories($dir)) {
            $f = Join-Path $pk "einspielen-$($Head.Substring(0, 12)).json"
            if (-not [System.IO.File]::Exists($f)) { continue }
            try { $r = [System.IO.File]::ReadAllText($f, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json -DateKind String } catch { continue }
            if ("$($r.art)" -ceq 'einspielen' -and "$($r.head)" -ceq $Head -and "$($r.sprint)" -ceq $sprint -and
                "$($r.paket)" -ceq [System.IO.Path]::GetFileName($pk)) { return $true }
        }
        return $false
    } catch { return $false }
}
