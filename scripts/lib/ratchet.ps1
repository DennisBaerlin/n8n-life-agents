# ratchet.ps1 -- Vergleich zweier Staende einer Ratchet-Datei (Groessen-Decken, Ausnahmelisten): was waechst?
# Muster wie PHPStan-Baseline / ESLint-Suppressions: Eintraege und Zaehler duerfen nur sinken. Nutzer: scripts/ratchet_guard.ps1.
# Blaetter: jede Eigenschaft eines Objekts (Anwesenheit = 1, Zahl = Wert) unter ihrem Pfad. Ein Listen-Element wird ueber seine
# Text-Felder benannt (ohne Begruendungen), damit Umsortieren kein Wachstum ist. Begruendungs- und Kommentar-Felder zaehlen nie:
# Text darf sich aendern. Wachstum = neues Blatt oder groessere Zahl.

function Test-RatchetIgnoredName([string]$Name) { return ($Name -match '^_' -or $Name -match 'reason$') }

function Get-RatchetIdentity($Element) {
    $parts = @()
    foreach ($p in ($Element.PSObject.Properties | Sort-Object Name)) {
        if (Test-RatchetIgnoredName $p.Name) { continue }
        $v = $p.Value
        if ($v -is [string] -or $v -is [bool]) { $parts += "$($p.Name)=$v" }
    }
    if (-not $parts.Count) { return '?' }
    return ($parts -join ',')
}

function Add-RatchetLeaves($Value, [string]$Path, [hashtable]$Leaves) {
    if ($null -eq $Value) { return }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $Value.PSObject.Properties) {
            if (Test-RatchetIgnoredName $p.Name) { continue }
            $child = if ($Path) { "$Path.$($p.Name)" } else { $p.Name }
            if ($p.Value -is [int] -or $p.Value -is [long] -or $p.Value -is [double] -or $p.Value -is [decimal]) { $Leaves[$child] = [double]$p.Value }
            else { $Leaves[$child] = 1; Add-RatchetLeaves $p.Value $child $Leaves }
        }
        return
    }
    if ($Value -is [array]) {
        foreach ($e in $Value) {
            if ($e -is [System.Management.Automation.PSCustomObject]) {
                $child = "$Path[$(Get-RatchetIdentity $e)]"
                $Leaves[$child] = 1
                Add-RatchetLeaves $e $child $Leaves
            } elseif ($null -ne $e) { $Leaves["$Path[$e]"] = 1 }
        }
    }
}

function Get-RatchetKeyId([string]$Key) {
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try { $b = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Key)) } finally { $sha.Dispose() }
    return ('k' + (-join ($b[0..5] | ForEach-Object { $_.ToString('x2') })))
}

function Get-RatchetLeaves([string]$Json) {
    $leaves = @{}
    if (-not $Json -or -not $Json.Trim()) { return $leaves }
    # Ein Wurzel-Array kaeme bei ConvertFrom-Json in PS 5.1 aufgerollt an; als Eigenschaft eingepackt bleibt es eine Liste.
    $obj = ConvertFrom-Json ('{"root":' + $Json + '}')
    Add-RatchetLeaves $obj.root '' $leaves
    return $leaves
}

# Rueckgabe: Liste @{Key; Old; New} (Old $null = neu, New $null = entfernt). Unterblaetter eines neuen bzw. entfernten Elements
# werden nicht einzeln gemeldet. $LimitPattern: Pfade, die selbst Grenzen sind (size_budget: rules, sticky_chars, headroom_pct);
# dort lockert Entfernen, ein neuer Eintrag verschaerft nur. Sonst gilt umgekehrt: neu = Ausnahme dazu, entfernt = abgebaut.
function Compare-RatchetJson([string]$OldJson, [string]$NewJson, [string]$LimitPattern) {
    $old = Get-RatchetLeaves $OldJson
    $new = Get-RatchetLeaves $NewJson
    $isLimit = { param($k) $LimitPattern -and $k -match $LimitPattern }
    $growth = @(); $seen = @()
    $under = { param($k, $list) @($list | Where-Object { $k.StartsWith("$_.") -or $k.StartsWith("$_[") }).Count -gt 0 }
    foreach ($k in ($new.Keys | Sort-Object)) {
        if (& $under $k $seen) { continue }
        if (-not $old.ContainsKey($k)) {
            $seen += $k
            if (-not (& $isLimit $k)) { $growth += @{ Key = $k; Old = $null; New = $new[$k] } }
            continue
        }
        if ($new[$k] -gt $old[$k]) { $growth += @{ Key = $k; Old = $old[$k]; New = $new[$k] } }
    }
    $gone = @()
    foreach ($k in ($old.Keys | Sort-Object)) {
        if ($new.ContainsKey($k) -or (& $under $k $gone)) { continue }
        $gone += $k
        if (& $isLimit $k) { $growth += @{ Key = $k; Old = $old[$k]; New = $null } }
    }
    return , $growth
}
