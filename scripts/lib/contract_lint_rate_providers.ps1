#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, Read-Manifest, $errors): Pruefung (46).
# ---------------------------------------------------------------
# (46) WECHSELKURS-ANBIETER (docs/package-contract.md §3.14): der rate_providers-Block ist ein Objekt { rate_fn }; rate_fn zeigt
#     ins eigene Paket-Schema und hat eine R__fn-Datei (fremdes Schema: der Seeder ueberspringt mit Warnung und core.rate_providers
#     lehnt es per CHECK ab; fehlende Datei: der Seeder legt die Zeile an und warnt nur). Hoechstens ein Anbieter je Paket (package ist PK). Selbst-Asserts am Ende.
# ---------------------------------------------------------------
function Get-RateProviderIssues([string]$Pkg, $Block, [scriptblock]$HasFile) {
    $out = New-Object System.Collections.Generic.List[string]
    $ctx = "RATE-PROVIDER: packages/$Pkg/manifest.json rate_providers"
    if ($Block -isnot [System.Management.Automation.PSCustomObject]) { $out.Add("${ctx}: muss ein Objekt { rate_fn } sein."); return , $out }
    $fn = [string]$Block.rate_fn
    if ($fn -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { $out.Add("${ctx}: rate_fn fehlt/ungueltig (schema.fn erwartet).") }
    elseif ($Matches[1] -ne $Pkg) { $out.Add("${ctx}: rate_fn '$fn' liegt nicht im eigenen Schema (Boundary wie callback_handlers).") }
    elseif (-not (& $HasFile $Pkg $Matches[2])) { $out.Add("${ctx}: rate_fn '$fn' hat keine Datei packages/$Pkg/db/migrations/R__$($Matches[2]).sql.") }
    return , $out
}

$hasRateFile = { param($pkg, $fname) Test-Path (Join-Path $pkgDir "$pkg\db\migrations\R__$fname.sql") }
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.rate_providers) { continue }
    foreach ($i in (Get-RateProviderIssues $pdir.Name $mf.rate_providers $hasRateFile)) { $errors.Add($i) }
}

# Selbst-Asserts: ein gueltiger Eintrag ist still, jede Verletzung meldet genau einen Fehler.
$rpYes = { param($pkg, $fname) $true }
$rpNo  = { param($pkg, $fname) $false }
foreach ($sa in @(
    @{ n = 'gueltig';        b = '{"rate_fn":"zz.fn_rate"}';   f = $rpYes; want = 0 },
    @{ n = 'fremdes Schema'; b = '{"rate_fn":"core.fn_rate"}'; f = $rpYes; want = 1 },
    @{ n = 'ohne Datei';     b = '{"rate_fn":"zz.fn_rate"}';   f = $rpNo;  want = 1 },
    @{ n = 'ohne rate_fn';   b = '{"x":1}';                    f = $rpYes; want = 1 },
    @{ n = 'kein Objekt';    b = '"zz.fn_rate"';               f = $rpYes; want = 1 })) {
    $got = (Get-RateProviderIssues 'zz' ($sa.b | ConvertFrom-Json) $sa.f).Count
    if ($got -ne $sa.want) { $errors.Add("RATE-PROVIDER SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 46 ist defekt.") }
}
