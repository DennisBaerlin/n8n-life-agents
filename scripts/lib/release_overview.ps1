#Requires -Version 7.6
# release_overview.ps1 -- Urteile des Jobs uebersicht in .github/workflows/version.yml, getrennt von git und Netz, damit
# scripts/dev/release_overview_test.ps1 sie an erfundenen Laeufen prueft. Aufruf: scripts/release_overview.ps1. Dot-sourcen.
. (Join-Path $PSScriptRoot 'ci_wait.ps1')
. (Join-Path $PSScriptRoot 'release_tag.ps1')

# Get-VersionInputProblems <version> <prerelease 'true'|'false'> -> Liste (leer = Eingabe gilt). Format allein aus release_tag.ps1;
# die Eingabe "Vorab" muss zur Form der Marke passen, damit ein Versehen nicht als stabile Version erscheint (oder umgekehrt).
function Get-VersionInputProblems([string]$Version, [string]$Prerelease) {
    $p = @()
    try { $kind = Get-ReleaseTagKind $Version } catch { return @($_.Exception.Message) }
    if ($Prerelease -notin @('true', 'false')) { return @("Eingabe prerelease '$Prerelease' ist weder true noch false.") }
    if ($Prerelease -eq 'true' -and $kind -ne 'prerelease') { $p += "Vorab-Version verlangt, aber $Version hat keinen Suffix (z. B. $Version-rc.1)." }
    if ($Prerelease -eq 'false' -and $kind -ne 'stable') { $p += "Stabile Version verlangt, aber $Version hat einen Suffix (Vorab-Form)." }
    return $p
}

# Get-ReleaseStandProblems -> Liste (leer = Stand gilt): $Head ist der Kopf von main auf GitHub (leer = nicht lesbar), $TagExists die
# Marke gibt es schon, $NotesExist docs/releases/<version>.md liegt im Stand.
function Get-ReleaseStandProblems([string]$Version, [string]$Sha, [string]$Head, [bool]$TagExists, [bool]$NotesExist) {
    $p = @()
    if ($TagExists) { $p += "Die Marke $Version gibt es schon; eine Marke wird nie verschoben, also neue Nummer." }
    if (-not $Head) { $p += 'Kopf von main auf GitHub nicht lesbar.' }
    elseif ($Head -ne $Sha) { $p += "Der Stand $Sha ist nicht der Kopf von main ($Head). Auf main neu starten." }
    if (-not $NotesExist) { $p += "Versions-Text docs/releases/$Version.md fehlt (per Anfrage nach main bringen)." }
    return $p
}

# Get-ReleaseRunRows -Runs -Sha -Tree -FetchJobs -> @{ Rows; Problems }. Je Workflow der festen Liste eine Zeile mit dem Urteil aus
# Get-ReleaseVerdicts (ci_wait.ps1, dieselbe Rechnung wie release_ready.ps1) und dem Lauf, der es traegt. Jedes Urteil ausser green ist
# ein Problem, auch ein fehlender voller Lauf (die Leitung startet ihn mit scripts/dev/workflow_run.ps1).
function Get-ReleaseRunRows([object[]]$Runs, [string]$Sha, [string]$Tree, [scriptblock]$FetchJobs) {
    $rows = @(); $problems = @()
    $verdicts = Get-ReleaseVerdicts $Runs $Sha $Tree $FetchJobs
    foreach ($wf in $verdicts.Keys) {
        $v = $verdicts[$wf]
        $rows += [pscustomobject]@{ Workflow = $wf; Verdict = "$($v.verdict)"; Run = $v.run }
        if ("$($v.verdict)" -ne 'green') {
            $word = switch ("$($v.verdict)") {
                'red' { 'rot' } 'pending' { 'laeuft noch' } 'skipped' { 'kein voller Lauf (Pruef-Teil uebersprungen)' } default { 'kein Lauf' }
            }
            $problems += "${wf}: $word"
        }
    }
    return [pscustomobject]@{ Rows = $rows; Problems = $problems }
}

# Format-ReleaseOverview -> Markdown fuer die Zusammenfassung der Lauf-Seite (das sieht der Owner vor "Approve and deploy").
# $Paid: Zeile zu den bezahlten Tests.
function Format-ReleaseOverview([string]$Version, [string]$Sha, [object[]]$Rows, [string[]]$Problems, [string]$Paid) {
    $short = $Sha.Substring(0, [Math]::Min(12, $Sha.Length))
    $out = @("## Version $Version auf main $short", '', 'Pflicht-Laeufe auf genau diesem Stand oder demselben Inhalt (je ein voller Lauf):', '',
        '| Workflow | Urteil | Lauf | Zeit (UTC) |', '|---|---|---|---|')
    foreach ($r in $Rows) {
        $run = if ($r.Run) { "[#$([long]$r.Run.run_number)]($($r.Run.html_url))" } else { '-' }
        # Invoke-RestMethod macht ISO-Zeiten zu DateTime (.claude/rules/powershell.md), erfundene Laeufe im Test bringen Text.
        $u = if ($r.Run) { $r.Run.updated_at } else { $null }
        $at = if ($u -is [datetime]) { $u.ToUniversalTime().ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } elseif ($u) { "$u" } else { '-' }
        $out += "| $($r.Workflow) | $($r.Verdict) | $run | $at |"
    }
    $out += @('', "Bezahlte Tests: $Paid", '')
    if ($Problems.Count) { $out += @('**Nicht freigabefaehig:**', '') + @($Problems | ForEach-Object { "- $_" }) }
    else { $out += 'Alles gruen: Die Freigabe baut Abbild, Verweis-Commit, Marke und Release.' }
    return ($out -join "`n")
}
