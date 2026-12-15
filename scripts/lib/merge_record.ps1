#Requires -Version 7.6
# merge_record.ps1 -- Beleg der Pruefung vor dem Einspielen nach main: eine Adresse fuer Ablage, Form und Lesen. Dot-sourcen; laedt nichts weiter.
#   Get-MergeRecordPath <haupt-checkout> <sprint> <paket> <voller hash>
#     -> .claude/sprint/belege/<sprint>/<paket>/einspielen-<hash12>.json (neben den Belegen der Pruefungen, scripts/lib/sprint_evidence.ps1)
#   ConvertTo-MergeRecordText <sprint> <paket> <zweig> <voller hash> <zeit> <ziel> <kopf von main>
#     -> JSON-Text {art, sprint, paket, zweig, head, target, main, zeit}; main = Kopf von main, gegen den geprueft wurde (nur Auskunft)
#   Test-MergeRecordTarget <ziel> -> $true nur fuer main (das eine Ziel)
#   Test-MergeRecord <haupt-checkout> <voller hash> <ziel>
#     -> $true, wenn irgendein Beleg (alle Sprint- und Paket-Ordner) genau diesen vollen Hash und genau dieses Ziel nennt; wirft nie,
#        unlesbar = kein Beleg. Ein Beleg mit anderem Ziel als main zaehlt nicht.
# Schreiber: scripts/dev/sprint_merge_check.ps1 -Record. Leser: die Einspiel-Sperre in scripts/lib/rule_guards.ps1. Test:
# scripts/dev/rule_guards_test.ps1 und scripts/dev/sprint_evidence_test.ps1 (Schreiben und Lesen derselben Datei).

$script:MergeRecordName = '^[A-Za-z0-9][A-Za-z0-9._-]*$'

function Test-MergeRecordTarget([string]$Target) {
    return ($Target -ceq 'main')
}

function Get-MergeRecordPath([string]$Main, [string]$Sprint, [string]$Paket, [string]$Head) {
    foreach ($n in $Sprint, $Paket) { if ($n -notmatch $script:MergeRecordName) { throw "Name '$n' taugt nicht als Ordner eines Belegs" } }
    if ($Head -notmatch '^[0-9a-f]{40}$') { throw "Kopf '$Head' ist kein voller Hash" }
    return (Join-Path $Main ".claude\sprint\belege\$Sprint\$Paket\einspielen-$($Head.Substring(0, 12)).json")
}

function ConvertTo-MergeRecordText([string]$Sprint, [string]$Paket, [string]$Zweig, [string]$Head, [string]$Zeit, [string]$Target, [string]$MainHead) {
    if (-not (Test-MergeRecordTarget $Target)) { throw "Ziel '$Target' ist nicht main" }
    $o = [ordered]@{ art = 'einspielen'; sprint = $Sprint; paket = $Paket; zweig = $Zweig; head = $Head; target = $Target; main = $MainHead; zeit = $Zeit }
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
