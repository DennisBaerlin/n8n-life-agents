#Requires -Version 5.1
# ratchet_guard_test.ps1 -- scripts/ratchet_guard.ps1 + scripts/lib/ratchet.ps1: Anheben einer Decke, neuer Ausnahme-Eintrag,
# hoeherer Zaehler und neue Ausnahmeliste sperren ohne Owner-Vermerk; Senken, Umsortieren und geaenderte Begruendungen nicht;
# ein Vermerk gilt nur fuer genau seinen Eintrag. Ein Eintrag, der 1:1 aus entferntem Skript-Code umzieht, ist keine Anhebung;
# ein versteckter neuer Eintrag beim Umzug schon. Eine geloeschte oder gekuerzte Zeile der Root-CLAUDE.md sperrt ohne Vermerk; neue
# Saetze, Umstellen und Unter-CLAUDE.md nicht. Reine Vergleiche plus ein Wegwerf-Repo. Kein Docker, kein Netz.
# Usage: .\scripts\dev\ratchet_guard_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\ratchet.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok) {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name" -ForegroundColor Red }
}
function Growth([string]$Old, [string]$New) { return @(Compare-RatchetJson $Old $New) }

Write-Host '(1) Vergleich'
$budget = '{"_comment":"x","headroom_pct":10,"files":[{"path":"a.ps1","lines":900,"_reason":"r"},{"path":"b.ps1","lines":500}]}'
Assert 'gleich = nichts' ((Growth $budget $budget).Count -eq 0)
Assert 'Decke gesenkt = nichts' ((Growth $budget ($budget -replace '"lines":900', '"lines":850')).Count -eq 0)
$g = Growth $budget ($budget -replace '"lines":900', '"lines":950')
Assert 'Decke angehoben' ($g.Count -eq 1 -and $g[0].Key -eq 'files[path=a.ps1].lines' -and $g[0].Old -eq 900 -and $g[0].New -eq 950)
Assert 'headroom angehoben' ((Growth $budget ($budget -replace '"headroom_pct":10', '"headroom_pct":20')).Count -eq 1)
$g = Growth $budget ($budget -replace '\]\}$', ',{"path":"c.ps1","lines":700}]}')
Assert 'neuer Decken-Eintrag als ein Fund' ($g.Count -eq 1 -and $g[0].Key -eq 'files[path=c.ps1]' -and $null -eq $g[0].Old)
Assert 'Eintrag entfernt = nichts' ((Growth $budget '{"_comment":"x","headroom_pct":10,"files":[{"path":"b.ps1","lines":500}]}').Count -eq 0)
Assert 'umsortiert = nichts' ((Growth $budget '{"headroom_pct":10,"files":[{"path":"b.ps1","lines":500},{"path":"a.ps1","lines":900}]}').Count -eq 0)
Assert 'Begruendung geaendert = nichts' ((Growth $budget ($budget -replace '"_reason":"r"', '"_reason":"anders"')).Count -eq 0)
$allow = '{"_comment":"c","allow":[{"file":"x.sql","literal":"cmp 4","count":1,"reason":"law"}]}'
Assert 'Zaehler steigt' ((Growth $allow ($allow -replace '"count":1', '"count":2')).Count -eq 1)
Assert 'Grund geaendert = nichts' ((Growth $allow ($allow -replace '"reason":"law"', '"reason":"law: neu"')).Count -eq 0)
$g = Growth $allow ($allow -replace '\]\}$', ',{"file":"y.sql","literal":"cmp 5","count":1,"reason":"x"}]}')
Assert 'neuer Ausnahme-Eintrag' ($g.Count -eq 1 -and $g[0].Key -like 'allow*y.sql*')
Assert 'Wurzel-Liste: neuer Eintrag' ((Growth '[{"fn":"a","reason":"r"}]' '[{"fn":"a","reason":"r"},{"fn":"b","reason":"r"}]').Count -eq 1)
Assert 'Woerterbuch: neuer Schluessel' ((Growth '{"entries":{}}' '{"entries":{"f.json|c1":"grund"}}').Count -eq 1)
Assert 'Text-Liste: neues Wort' ((Growth '{"patterns":["a"]}' '{"patterns":["a","b"]}').Count -eq 1)
$withRules = '{"sticky_chars":4000,"rules":[{"id":"scripts","include":"^scripts/","lines":800}],"files":[]}'
$limit = '^(rules\[|sticky_chars$|headroom_pct$)'
$g = Compare-RatchetJson $withRules '{"sticky_chars":4000,"rules":[],"files":[]}' $limit
Assert 'Grenz-Regel entfernt = gelockert' ($g.Count -eq 1 -and $null -eq $g[0].New -and $g[0].Key -like 'rules*scripts*')
Assert 'Einzelgrenze entfernt = gelockert' ((Compare-RatchetJson $withRules '{"rules":[{"id":"scripts","include":"^scripts/","lines":800}],"files":[]}' $limit).Count -eq 1)
Assert 'neue Grenz-Regel = verschaerft, kein Fund' ((Compare-RatchetJson $withRules ($withRules -replace '\],"files"', ',{"id":"docs","include":"^docs/","lines":300}],"files"') $limit).Count -eq 0)
Assert 'neue Byte-Grenze in Regel = verschaerft' ((Compare-RatchetJson $withRules ($withRules -replace '"lines":800', '"lines":800,"bytes":9000') $limit).Count -eq 0)
Assert 'Grenz-Regel angehoben = Fund' ((Compare-RatchetJson $withRules ($withRules -replace '"lines":800', '"lines":900') $limit).Count -eq 1)
Assert 'Kennung stabil und kurz' ((Get-RatchetKeyId 'files[path=a.ps1].lines') -match '^k[0-9a-f]{12}$' -and (Get-RatchetKeyId 'x') -eq (Get-RatchetKeyId 'x'))

$lv = Get-RatchetLeaves '{"m":[{"name":"upd_free","value":"p/doctor.sh","reason":"r"}]}'
$mk = @($lv.Keys | Where-Object { $_ -match '^m\[[^\]]*\]$' })[0]
Assert 'Umzug: Eintrag mit zwei Texten, beide im entfernten Code' (Test-RatchetMoved $mk $lv "-    'upd_free' = 'p/doctor.sh'")
Assert 'Umzug: nur einer der Texte entfernt = kein Umzug' (-not (Test-RatchetMoved $mk $lv "-    'upd_free' = 'x'"))
Assert 'Umzug: nichts entfernt = kein Umzug' (-not (Test-RatchetMoved $mk $lv ''))
Assert 'Umzug: Text nur als Teilwort (upd_free2) = kein Umzug' (-not (Test-RatchetMoved $mk $lv "    'upd_free2' = 'p/doctor.sh.bak'"))
Assert 'Umzug: nackter Tabellen-Schluessel zaehlt' (Test-RatchetMoved $mk $lv "    upd_free = 'p/doctor.sh'")
$rc = Get-RatchetRemovedCode @('--- a/x', "-    'a' = 'b'", "+    'a' = 'b'", "-    'c'")
Assert 'Entfernt und wieder eingefuegt zaehlt nicht' ($rc -eq "    'c'")
Assert 'Quellen einer Liste: nur ihr Lint' ((@(Get-RatchetLintSources 'scripts/build/privacy_lint_allowlist.json') -join ',') -eq 'scripts/privacy_lint.ps1,scripts/lib/privacy_lint_*.ps1' -and @(Get-RatchetLintSources 'tests/util/x_allowlist.json').Count -eq 0)  # lint-ignore: erfundener Pfad

Write-Host '(2) Wegwerf-Repo: Sperre und Owner-Vermerk'
$guard = Join-Path $PSScriptRoot '..\ratchet_guard.ps1'
$writer = Join-Path $PSScriptRoot 'owner_vermerk.ps1'
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ratchet_guard_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
function Invoke-Guard { & powershell.exe -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox *>&1 | Out-String }
try {
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'scripts/build/size_budget.json' $budget
    Write-SandboxFile 'scripts/build/demo_allowlist.json' $allow  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/build/other.json' '{"n":1}'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')

    $out = Invoke-Guard
    Assert 'unveraendert gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', '"lines":950')
    Write-SandboxFile 'scripts/build/other.json' '{"n":2}'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'angehobene Decke rot' ($LASTEXITCODE -eq 1 -and $out -match 'steigt 900 -> 950')
    Assert 'Meldung nennt Aufruf mit neuem Wert' ($out -match "owner_vermerk\.ps1 -Art decke -Ref 'scripts/build/size_budget\.json#k[0-9a-f]{12}=950'")
    Assert 'fremde JSON-Datei zaehlt nicht' ($out -notmatch 'other\.json')
    $ref = [regex]::Match($out, "scripts/build/size_budget\.json#k[0-9a-f]{12}=950").Value
    & powershell.exe -NoProfile -File $writer -Art decke -Ref $ref -MainRoot $sandbox -Wortlaut 'ja, anheben' | Out-Null
    $out = Invoke-Guard
    Assert 'mit Owner-Vermerk gruen' ($LASTEXITCODE -eq 0 -and $out -match '1 mit Owner-Vermerk')
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', '"lines":950' -replace '"lines":500', '"lines":600')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Vermerk deckt nur seinen Eintrag' ($LASTEXITCODE -eq 1 -and $out -match 'steigt 500 -> 600')
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', '"lines":2000')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Vermerk deckt keine spaetere hoehere Anhebung' ($LASTEXITCODE -eq 1 -and $out -match 'steigt 900 -> 2000')
    Write-SandboxFile 'scripts/build/size_budget.json' $budget
    Write-SandboxFile 'tests/util/new_allowlist.json' '{"entries":{}}'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neue Ausnahmeliste rot' ($LASTEXITCODE -eq 1 -and $out -match 'new_allowlist\.json')
    Invoke-SandboxGit @('commit', '-q', '-m', 'liste')
    $out = & powershell.exe -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Base 'HEAD~1' -Head 'HEAD' *>&1 | Out-String
    Assert 'Commit-Vergleich -Base/-Head' ($LASTEXITCODE -eq 1 -and $out -match 'new_allowlist\.json')

    Write-Host '(2b) Regeln der Root-CLAUDE.md'
    $rules = "# Regeln`n`n1. Erste Regel.`n2. Zweite Regel, z. B. Flyway.`n3. Dritte Regel.`n"
    Write-SandboxFile 'CLAUDE.md' $rules
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'regeln')
    Write-SandboxFile 'CLAUDE.md' ($rules + "4. Neue Regel.`n")
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neuer Satz gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile 'CLAUDE.md' "# Regeln`n`n3. Dritte Regel.`n1. Erste Regel.`n2. Zweite Regel, z. B. Flyway.`n`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'umgestellt und Leerzeile dazu gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile 'CLAUDE.md' ($rules -replace ', z\. B\. Flyway', '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'gekuerzter Satz rot, nennt ihn und den Aufruf' ($LASTEXITCODE -eq 1 -and $out -match 'Regel entfernt oder geaendert' -and $out -match 'Zweite Regel, z\. B\. Flyway' -and $out -match "-Art decke -Ref 'CLAUDE\.md#k[0-9a-f]{12}-entfernt'")
    $ref = [regex]::Match($out, "CLAUDE\.md#k[0-9a-f]{12}-entfernt").Value
    & powershell.exe -NoProfile -File $writer -Art decke -Ref $ref -MainRoot $sandbox -Wortlaut 'ja, kuerzen' | Out-Null
    $out = Invoke-Guard
    Assert 'mit Owner-Vermerk gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile 'CLAUDE.md' ($rules -replace '3\. Dritte Regel\.\n', '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Vermerk deckt keine andere Entfernung' ($LASTEXITCODE -eq 1 -and $out -match 'Dritte Regel')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile 'docs/CLAUDE.md' 'Unter-Regel.'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'sub')
    Write-SandboxFile 'docs/CLAUDE.md' 'Anders.'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Unter-CLAUDE.md zaehlt nicht' ($LASTEXITCODE -eq 0)
    Invoke-SandboxGit @('reset', '-q', '--hard')

    Write-Host '(3) Umzug einer Inline-Liste in eine JSON-Datei'
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = @('a.x', 'exec >`"`$f`" 2>&1')`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'inline')
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = Get-LintAllowNames 'demo_lint' 'demoAllow'`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    $moveJson = '{"_comment":"c","demoAllow":[{"name":"a.x","reason":"r1"},{"name":"exec >\"$f\" 2>&1","reason":"r2"}],"leer":[]}'
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' $moveJson  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Umzug 1:1 in neue Datei: gruen' ($LASTEXITCODE -eq 0 -and $out -match 'UMZUG' -and $out -match '2 aus Skript-Code umgezogen')
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '\],"leer"', ',{"name":"c.neu","reason":"r3"}],"leer"')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Umzug mit verstecktem neuem Eintrag: rot, nennt ihn' ($LASTEXITCODE -eq 1 -and $out -match 'demo_lint_allowlist\.json -> neue-datei' -and $out -match 'nicht aus Skript-Code umgezogen: demoAllow\[name=c\.neu\]')
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' $moveJson  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = @('a.x', 'exec >`"`$f`" 2>&1')`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Neue Datei ohne entfernten Code: rot (kein Umzug)' ($LASTEXITCODE -eq 1 -and $out -match 'demo_lint_allowlist\.json -> neue-datei')
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = Get-LintAllowNames 'demo_lint' 'demoAllow'`n`$keep = 1`n`$more = @('d.y')`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'umzug')
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = Get-LintAllowNames 'demo_lint' 'demoAllow'`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '"leer":\[\]', '"leer":[{"name":"d.y","reason":"r"}]')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Bestehende Datei, Eintrag aus dem Code umgezogen: gruen' ($LASTEXITCODE -eq 0 -and $out -match 'UMZUG.*leer\[name=d\.y\]')
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '"leer":\[\]', '"leer":[{"name":"d.y","reason":"r"},{"name":"e.z","reason":"r"}]')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Bestehende Datei, Eintrag ohne Code-Gegenstueck: rot' ($LASTEXITCODE -eq 1 -and $out -match 'neuer Eintrag: scripts/build/demo_lint_allowlist\.json -> leer\[name=e\.z\]')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile 'scripts/other_lint.ps1' "`$x = @('e.z')`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'fremd')
    Write-SandboxFile 'scripts/other_lint.ps1' "`$x = @()`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '"leer":\[\]', '"leer":[{"name":"e.z","reason":"r"}]')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Aus einem fremden Skript entfernt: kein Umzug, rot' ($LASTEXITCODE -eq 1 -and $out -match 'leer\[name=e\.z\]')
} finally {
    $ErrorActionPreference = $prevEap
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "ratchet_guard_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
