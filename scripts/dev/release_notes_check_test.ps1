#Requires -Version 7.6
# release_notes_check_test.ps1 - gratis Test von scripts\release_notes_check.ps1 (kein Docker, kein n8n).
# Liest die gemeinsamen Faelle aus tests\fixtures\release_notes\ (<fall>.md + <fall>.<lang>.expected.txt = erwartete
# Kurzfassung) und prueft Exit-Code und Meldung; Grenzfaelle der Laenge (Umlaute, Emoji = ein Codepoint) entstehen
# im Test. Dieselben Faelle stehen inline in tests\db\core\test_fn_release_card.sql (Abschnitt 9) - Aenderungen an beiden Stellen.
# Dazu das Mitschreiben der bezahlten Laeufe (docs/releases/<tag>.paid.json) in einem Wegwerf-Repo mit Haupt- und Arbeitsordner.
# Usage:  .\scripts\dev\release_notes_check_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$Check = Join-Path (Join-Path $RepoRoot 'scripts') 'release_notes_check.ps1'
$Fix = Join-Path (Join-Path (Join-Path $RepoRoot 'tests') 'fixtures') 'release_notes'
$PsExe = (Get-Process -Id $PID).Path
$Utf8 = [Text.UTF8Encoding]::new($false)
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("rnc_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null

function Invoke-Check([string]$Path, [string[]]$More = @()) {
    $out = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Check -File $Path @More 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Code = $code; Text = (($out | ForEach-Object { "$_" }) -join "`n") }
}
function Assert-Case([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Name - $Detail" -ForegroundColor Red; $script:failed++ }
}

try {
    Write-Host "release_notes_check_test"

    # --- Fixtures: in Ordnung + erwartete Kurzfassungen -------------------------------------------------------------
    $r = Invoke-Check (Join-Path $Fix 'ok.md')
    Assert-Case 'ok.md besteht' ($r.Code -eq 0) "Exit $($r.Code): $($r.Text)"
    foreach ($exp in Get-ChildItem -LiteralPath $Fix -Filter '*.expected.txt') {
        $parts = $exp.Name -split '\.'          # <fall>.<lang>.expected.txt
        $case = $parts[0]; $lang = $parts[1]
        $want = [IO.File]::ReadAllText($exp.FullName, $Utf8).Trim()
        $p = Invoke-Check (Join-Path $Fix "$case.md") @('-Print', $lang)
        Assert-Case "$case Kurzfassung $lang" ($p.Text.Trim() -ceq $want) "erwartet '$want', bekommen '$($p.Text.Trim())'"
    }

    # --- Fixtures: muessen scheitern, mit passender Meldung ----------------------------------------------------------
    $bad = [ordered]@{
        'ohne_ko.md'            = 'summary:ko fehlt'
        'ohne_de.md'            = 'summary:de fehlt'
        'nur_en.md'             = 'summary:de fehlt'
        'marker_im_intro.md'    = 'Einleitungsabsatz enthaelt'
        'schliesser_im_text.md' = 'passt nicht'
        'unbekannte_sprache.md' = 'nicht im Manifest'
        'leerer_marker.md'      = 'summary:de ist leer'
        'marker_nach_4000.md'   = 'endet nach Zeichen 4000'
    }
    foreach ($name in $bad.Keys) {
        $r = Invoke-Check (Join-Path $Fix $name)
        Assert-Case "$name scheitert" ($r.Code -eq 1 -and $r.Text.Contains($bad[$name])) "Exit $($r.Code), Text: $($r.Text)"
    }

    # --- Zaehlung: Codepoints, nicht UTF-16-Einheiten ---------------------------------------------------------------
    $ko = "`n`n<!-- summary:ko`n" + [string][char]0xD55C + "`n-->`n"
    $make = {
        param($de, $intro = 'English intro.')
        $f = Join-Path $tmp ([guid]::NewGuid().ToString('N') + '.md')
        [IO.File]::WriteAllText($f, "$intro`n`n<!-- summary:de`n$de`n-->$ko", $Utf8)
        $f
    }
    $ae = [string][char]0xE4
    $emoji = [char]::ConvertFromUtf32(0x1F600)
    $r = Invoke-Check (& $make ($ae * 300))
    Assert-Case '300 Umlaute bestehen' ($r.Code -eq 0) "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Check (& $make ($ae * 301))
    Assert-Case '301 Umlaute scheitern' ($r.Code -eq 1 -and $r.Text.Contains('301 Zeichen')) "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Check (& $make (($emoji * 150) + ($ae * 150)))
    Assert-Case '150 Emoji + 150 Umlaute = 300 Codepoints bestehen' ($r.Code -eq 0) "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Check (& $make 'Kurz.' ('x' * 301))
    Assert-Case 'Intro mit 301 Zeichen scheitert' ($r.Code -eq 1 -and $r.Text.Contains('Einleitungsabsatz ist 301')) "Exit $($r.Code): $($r.Text)"
    $p = Invoke-Check (& $make ($ae * 400)) @('-Print', 'de')
    Assert-Case '-Print kuerzt auf 299 + Auslassung' ($p.Text.Trim().Length -eq 300 -and $p.Text.Trim().EndsWith([string][char]0x2026)) "Laenge $($p.Text.Trim().Length)"

    # --- Mitschreiben der bezahlten Laeufe --------------------------------------------------------------------------
    Clear-GitEnvironment
    $ghBefore = $env:GITHUB_ACTIONS
    Remove-Item Env:GITHUB_ACTIONS -ErrorAction SilentlyContinue
    $pair = New-ScriptCheckoutPair (Join-Path $tmp 'repo') @('scripts/release_notes_check.ps1', 'scripts/release_overview.ps1')
    $manifest = Join-Path $RepoRoot 'packages/core/manifest.json'
    $tag = 'v1.0.0'   # erfunden; die Pfade entstehen daraus
    $notes = Join-Path 'docs' 'releases' "$tag.md"
    foreach ($d in $pair.Main, $pair.Worktree) {
        New-Item -ItemType Directory -Force (Join-Path $d 'docs/releases') | Out-Null
        Copy-Item -LiteralPath (Join-Path $Fix 'ok.md') -Destination (Join-Path $d $notes)
    }
    # Aufruf wie in der Anleitung: aus dem Ordner des Checkouts mit relativem Pfad.
    function Invoke-Sandbox([string]$Dir, [string]$Path, [string[]]$More = @()) {
        Push-Location $Dir
        try {
            $out = & $PsExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Dir 'scripts/release_notes_check.ps1') -File $Path -Manifest $manifest @More 2>&1
            return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (($out | ForEach-Object { "$_" }) -join "`n") }
        } finally { Pop-Location }
    }
    $paidWt = Join-Path $pair.Worktree 'docs' 'releases' "$tag.paid.json"
    $paidMain = Join-Path $pair.Main 'docs' 'releases' "$tag.paid.json"

    $r = Invoke-Sandbox $pair.Worktree $notes
    Assert-Case 'ohne Liste: Text-Pruefung bleibt gruen, Warnung, keine Datei' ($r.Code -eq 0 -and $r.Text -match 'nicht mitgeschrieben' -and -not (Test-Path -LiteralPath $paidWt)) "Exit $($r.Code): $($r.Text)"

    foreach ($d in @(@($pair.Main, 'e2e_test'), @($pair.Worktree, 'multiturn_test'))) {
        New-Item -ItemType Directory -Force (Join-Path $d[0] '.local') | Out-Null
        [IO.File]::WriteAllText((Join-Path $d[0] '.local/llm_cost_log.jsonl'), ('{"t":"2026-01-02T08:00:00Z","label":"' + $d[1] + '"}' + "`n"), $Utf8)
    }
    $env:GITHUB_ACTIONS = 'true'
    $r = Invoke-Sandbox $pair.Worktree $notes
    Remove-Item Env:GITHUB_ACTIONS
    Assert-Case 'auf GitHub: nichts geschrieben' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $paidWt)) "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Sandbox $pair.Worktree $notes @('-Print', 'de')
    Assert-Case '-Print: nichts geschrieben, nur die Kurzfassung' ($r.Code -eq 0 -and $r.Text -notmatch 'paid' -and -not (Test-Path -LiteralPath $paidWt)) "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Sandbox $pair.Worktree $notes @('-NoRecord')
    Assert-Case '-NoRecord: nichts geschrieben' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $paidWt)) "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Sandbox $pair.Worktree (Join-Path $Fix 'ok.md')
    Assert-Case 'Datei ausserhalb von docs/releases: nichts geschrieben' ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $paidWt)) "Exit $($r.Code): $($r.Text)"

    $r = Invoke-Sandbox $pair.Worktree $notes
    Assert-Case 'Versions-Text am Rechner: schreibt mit und nennt den Pfad' ($r.Code -eq 0 -and (Test-Path -LiteralPath $paidWt) -and $r.Text -match 'Geschrieben: .*wt.+v1\.0\.0\.paid\.json') "Exit $($r.Code): $($r.Text)"
    $r = Invoke-Sandbox $pair.Main $notes
    $same = (Test-Path -LiteralPath $paidMain) -and (Test-Path -LiteralPath $paidWt) -and ([IO.File]::ReadAllText($paidMain, $Utf8) -ceq [IO.File]::ReadAllText($paidWt, $Utf8))
    Assert-Case 'Arbeitsordner und Haupt-Checkout schreiben dasselbe' ($r.Code -eq 0 -and $same -and [IO.File]::ReadAllText($paidMain, $Utf8) -match 'e2e_test' -and [IO.File]::ReadAllText($paidMain, $Utf8) -match 'multiturn_test') "Exit $($r.Code): $($r.Text)"

    $old = 'v0.9.0'   # erfunden, mit Marke: diese Version gibt es schon
    Invoke-SandboxGit @('tag', $old) $pair.Main
    Copy-Item -LiteralPath (Join-Path $Fix 'ok.md') -Destination (Join-Path $pair.Worktree 'docs' 'releases' "$old.md")
    $r = Invoke-Sandbox $pair.Worktree (Join-Path 'docs' 'releases' "$old.md")
    Assert-Case 'schon veroeffentlichte Version: nichts geschrieben, mit Hinweis' ($r.Code -eq 0 -and $r.Text -match 'gibt es schon' -and $r.Text -match 'nicht mitgeschrieben' -and -not (Test-Path -LiteralPath (Join-Path $pair.Worktree 'docs' 'releases' "$old.paid.json"))) "Exit $($r.Code): $($r.Text)"

    Remove-Item -LiteralPath $paidWt, $paidMain -ErrorAction SilentlyContinue
    $r = Invoke-Sandbox $pair.Main (Join-Path $pair.Worktree $notes)
    Assert-Case 'Text aus einem anderen Checkout: nichts geschrieben, mit Hinweis' ($r.Code -eq 0 -and $r.Text -match 'nicht mitgeschrieben' -and -not (Test-Path -LiteralPath $paidWt) -and -not (Test-Path -LiteralPath $paidMain)) "Exit $($r.Code): $($r.Text)"

    [IO.File]::WriteAllText((Join-Path $pair.Worktree $notes), "nur englisch`n", $Utf8)
    $r = Invoke-Sandbox $pair.Worktree $notes
    Assert-Case 'fehlerhafter Text bleibt rot, die Laeufe werden trotzdem mitgeschrieben' ($r.Code -eq 1 -and (Test-Path -LiteralPath $paidWt)) "Exit $($r.Code): $($r.Text)"
    if ($ghBefore) { $env:GITHUB_ACTIONS = $ghBefore }
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
if ($failed -eq 0) { Write-Host "release_notes_check_test: alle Faelle gruen" -ForegroundColor Green } else { Write-Host "release_notes_check_test: $failed Fehler" -ForegroundColor Red }
exit $failed
