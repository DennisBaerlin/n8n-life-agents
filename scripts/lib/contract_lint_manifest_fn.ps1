#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, Read-Manifest, $errors): Pruefungen (45) und (46), beide: ein Manifest-Block nennt
# eine fn des eigenen Pakets.
# ---------------------------------------------------------------
# (45) PROMPT-ARTEN (docs/package-contract.md §2 prompt_kinds): jeder Eintrag ist ein Objekt {answer_fn, on_reply}; answer_fn
#     zeigt ins eigene Paket-Schema und hat eine R__fn-Datei (sonst ueberspringt der Seeder still mit Warnung); on_reply ist
#     resend oder supersede (gleiche Regel als CHECK prompt_kinds_on_reply_check); die Art ist paket-uebergreifend eindeutig
#     (core.prompt_kinds.kind ist PK, der Seeder haengte sonst still um). Selbst-Asserts am Ende.
# ---------------------------------------------------------------
function Get-PromptKindIssues([string]$Pkg, $Block, [scriptblock]$HasFile) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Block.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        $ctx = "PROMPT-KIND: packages/$Pkg/manifest.json prompt_kinds '$($p.Name)'"
        if ($p.Name -notmatch '^[a-z][a-z0-9_]*$') { $out.Add("${ctx}: Art muss ^[a-z][a-z0-9_]*$ sein.") }
        $v = $p.Value
        if ($v -isnot [System.Management.Automation.PSCustomObject]) { $out.Add("${ctx}: muss ein Objekt { answer_fn, on_reply } sein."); continue }
        $fn = [string]$v.answer_fn
        if ($fn -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { $out.Add("${ctx}: answer_fn fehlt/ungueltig (schema.fn erwartet).") }
        elseif ($Matches[1] -ne $Pkg) { $out.Add("${ctx}: answer_fn '$fn' liegt nicht im eigenen Schema (Boundary wie callback_handlers).") }
        elseif (-not (& $HasFile $Pkg $Matches[2])) { $out.Add("${ctx}: answer_fn '$fn' hat keine Datei packages/$Pkg/db/migrations/R__$($Matches[2]).sql.") }
        if (@('resend', 'supersede') -notcontains [string]$v.on_reply) { $out.Add("${ctx}: on_reply muss resend oder supersede sein.") }
    }
    return , $out
}

$promptKindOwner = @{}
$hasRFile = { param($pkg, $fname) Test-Path (Join-Path $pkgDir "$pkg\db\migrations\R__$fname.sql") }
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.prompt_kinds) { continue }
    foreach ($i in (Get-PromptKindIssues $pdir.Name $mf.prompt_kinds $hasRFile)) { $errors.Add($i) }
    foreach ($p in $mf.prompt_kinds.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        if ($promptKindOwner.ContainsKey($p.Name)) {
            $errors.Add("PROMPT-KIND: packages/$($pdir.Name)/manifest.json prompt_kinds '$($p.Name)': Art schon von Paket '$($promptKindOwner[$p.Name])' belegt.")
        } else { $promptKindOwner[$p.Name] = $pdir.Name }
    }
}

# Selbst-Asserts: ein gueltiger Eintrag ist still, jede Verletzung meldet genau einen Fehler.
$pkYes = { param($pkg, $fname) $true }
$pkNo  = { param($pkg, $fname) $false }
foreach ($sa in @(
    @{ n = 'gueltig';        b = '{"k":{"answer_fn":"zz.fn_a","on_reply":"supersede"}}'; f = $pkYes; want = 0 },
    @{ n = 'fremdes Schema'; b = '{"k":{"answer_fn":"core.fn_a","on_reply":"resend"}}';  f = $pkYes; want = 1 },
    @{ n = 'ohne Datei';     b = '{"k":{"answer_fn":"zz.fn_a","on_reply":"resend"}}';    f = $pkNo;  want = 1 },
    @{ n = 'on_reply';       b = '{"k":{"answer_fn":"zz.fn_a","on_reply":"keep"}}';      f = $pkYes; want = 1 },
    @{ n = 'kein Objekt';    b = '{"k":"zz.fn_a"}';                                      f = $pkYes; want = 1 })) {
    $got = (Get-PromptKindIssues 'zz' ($sa.b | ConvertFrom-Json) $sa.f).Count
    if ($got -ne $sa.want) { $errors.Add("PROMPT-KIND SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 45 ist defekt.") }
}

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

foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.rate_providers) { continue }
    foreach ($i in (Get-RateProviderIssues $pdir.Name $mf.rate_providers $hasRFile)) { $errors.Add($i) }
}

# Selbst-Asserts: ein gueltiger Eintrag ist still, jede Verletzung meldet genau einen Fehler.
foreach ($sa in @(
    @{ n = 'gueltig';        b = '{"rate_fn":"zz.fn_rate"}';   f = $pkYes; want = 0 },
    @{ n = 'fremdes Schema'; b = '{"rate_fn":"core.fn_rate"}'; f = $pkYes; want = 1 },
    @{ n = 'ohne Datei';     b = '{"rate_fn":"zz.fn_rate"}';   f = $pkNo;  want = 1 },
    @{ n = 'ohne rate_fn';   b = '{"x":1}';                    f = $pkYes; want = 1 },
    @{ n = 'kein Objekt';    b = '"zz.fn_rate"';               f = $pkYes; want = 1 })) {
    $got = (Get-RateProviderIssues 'zz' ($sa.b | ConvertFrom-Json) $sa.f).Count
    if ($got -ne $sa.want) { $errors.Add("RATE-PROVIDER SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 46 ist defekt.") }
}
