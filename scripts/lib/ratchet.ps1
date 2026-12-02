#Requires -Version 7.6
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
    # Ein Wurzel-Array zaehlt ConvertFrom-Json auf (ein Einzelelement kaeme als Skalar); als Eigenschaft eingepackt bleibt es eine Liste.
    $obj = ConvertFrom-Json ('{"root":' + $Json + '}')
    Add-RatchetLeaves $obj.root '' $leaves
    return $leaves
}

# Umzug statt Anhebung: Ein Listen-Element, dessen Texte (Kennung und Unterwerte, ohne Begruendungen) alle in Zeilen stehen, die
# derselbe Stand aus Skript-Code entfernt, war vorher eine Inline-Ausnahme und ist keine neue (scripts/lib/lint_allowlist.ps1).
# Ein neuer Eintrag ohne Gegenstueck im entfernten Code bleibt Wachstum.
function Get-RatchetTokens([string]$Key) {
    $out = @()
    foreach ($m in [regex]::Matches($Key, '\[([^\[\]]*)\]')) {
        foreach ($part in ($m.Groups[1].Value -split ',')) {
            $v = if ($part -match '^[^=]+=(.*)$') { $Matches[1] } else { $part }
            if ($v -and $v -ne '?') { $out += $v }
        }
    }
    # Ohne Komma: die Aufrufer sammeln mit @(); ein verpacktes Array kaeme dort als ein Element an und wuerde zu einem Text verklebt.
    return $out
}

function Test-RatchetMoved([string]$Key, [hashtable]$Leaves, [string]$Removed) {
    if (-not $Removed) { return $false }
    $tokens = @(Get-RatchetTokens $Key)
    foreach ($k in $Leaves.Keys) { if ($k.StartsWith("$Key.") -or $k.StartsWith("$Key[")) { $tokens += @(Get-RatchetTokens $k.Substring($Key.Length)) } }
    if (-not $tokens.Count) { return $false }
    # Als Literal: in Anfuehrungszeichen oder als nackter Tabellen-Schluessel am Zeilenanfang, nicht irgendwo als Teilwort.
    foreach ($t in $tokens) {
        $lit = $Removed.Contains("'$t'") -or $Removed.Contains("`"$t`"") -or ($Removed -match ('(?m)^\s*' + [regex]::Escape($t) + '\s*='))
        if (-not $lit) { return $false }
    }
    return $true
}

# Entfernter Code, der einen Umzug in scripts/build/<lint>_allowlist.json belegen darf: nur aus dem Lint selbst
# (scripts/<lint>.ps1, scripts/lib/<lint>_*.ps1), ohne das '-' davor, und ohne Zeilen, die derselbe Stand wieder einfuegt.
# $DiffLines: Ausgabe von git diff -U0 ueber diese Dateien.
function Get-RatchetRemovedCode([string[]]$DiffLines) {
    $added = @{}
    foreach ($l in $DiffLines) { if ($l.StartsWith('+') -and -not $l.StartsWith('+++')) { $k = $l.Substring(1); $added[$k] = 1 + [int]$added[$k] } }
    $out = @()
    foreach ($l in $DiffLines) {
        if (-not $l.StartsWith('-') -or $l.StartsWith('---')) { continue }
        $k = $l.Substring(1)
        if ([int]$added[$k] -gt 0) { $added[$k]--; continue }
        $out += $k
    }
    return ($out -join "`n")
}
# Entfernte Regel-Zeilen der Root-CLAUDE.md aus git diff -U0: entfernt und nicht wieder eingefuegt, ohne Leerzeilen. Ein Umstellen
# innerhalb der Datei ist so keine Entfernung; ein geaenderter Satz schon (die alte Fassung fehlt).
function Get-RatchetRuleRemovals([string[]]$DiffLines) {
    $gone = Get-RatchetRemovedCode $DiffLines
    if (-not $gone) { return @() }
    return @(($gone -split "`n") | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_.Trim() })
}
function Get-RatchetLintSources([string]$JsonPath) {
    if ($JsonPath -notmatch '^scripts/build/(.+)_allowlist\.json$') { return @() }
    return @("scripts/$($Matches[1]).ps1", "scripts/lib/$($Matches[1])_*.ps1")
}

# Elemente einer neuen Datei: je Liste auf oberster Ebene ihre Elemente. Opaque = eine Eigenschaft mit Inhalt, die keine Liste von
# Elementen ist (dann ist ein Umzug nicht belegbar).
function Get-RatchetNewFileElements([string]$Json) {
    $leaves = Get-RatchetLeaves $Json
    $elements = @(); $opaque = $false
    foreach ($top in @($leaves.Keys | Where-Object { $_ -notmatch '[\.\[]' })) {
        $kids = @($leaves.Keys | Where-Object { $_ -match ('^' + [regex]::Escape($top) + '\[[^\[\]]*\]$') })
        $deeper = @($leaves.Keys | Where-Object { $_.StartsWith("$top.") })
        if ($kids.Count) { $elements += $kids } elseif ($deeper.Count -or $leaves[$top] -is [double]) { $opaque = $true }
    }
    return @{ Elements = $elements; Leaves = $leaves; Opaque = $opaque }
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
