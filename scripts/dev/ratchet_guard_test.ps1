#Requires -Version 7.6
# ratchet_guard_test.ps1 -- scripts/ratchet_guard.ps1 + scripts/lib/ratchet.ps1: Anheben einer Decke, neuer Ausnahme-Eintrag,
# hoeherer Zaehler und neue Ausnahmeliste sperren ohne Owner-Vermerk; Senken, Umsortieren und geaenderte Begruendungen nicht;
# ein Vermerk gilt nur fuer genau seinen Eintrag. Ein Eintrag, der 1:1 aus entferntem Skript-Code umzieht, ist keine Anhebung;
# ein versteckter neuer Eintrag beim Umzug schon. Jede neue, geaenderte oder geloeschte Zeile einer Regel-Datei (jede CLAUDE.md,
# Skills, Hooks ...) sperrt ohne Vermerk; Umstellen innerhalb einer Datei, Leerraum und Lints nicht; -Report nennt ja/nein je Branch.
# Reine Vergleiche plus ein Wegwerf-Repo. Kein Docker, kein Netz.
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
$rl = @(Get-RatchetRuleChanges 'a/SKILL.md' @('diff --git a/a/SKILL.md b/a/SKILL.md', '--- a/a/SKILL.md', '+++ b/a/SKILL.md', '@@ -1,0 +1,2 @@', '+---', '+-- Hinweis', '@@ -5 +6 @@', '--- alt', '+   '))
Assert 'Regel-Zeilen: Kopf zaehlt nicht, ---/-- im Hunk schon, Leerzeile nicht' (($rl -join '|') -eq 'a/SKILL.md --- alt|a/SKILL.md +---|a/SKILL.md +-- Hinweis')
$rl = @(Get-RatchetRuleChanges 'x/CLAUDE.md' @('@@ -1,2 +1,2 @@', "-Satz  eins.`r", '-Zwei.', '+Zwei.', '+Satz eins. '))
Assert 'Regel-Zeilen: Umstellen und Leerraum/CRLF zaehlen nicht' ($rl.Count -eq 0)
Assert 'Regel-Zeilen: Binaerdatei als eine Zeile' ((@(Get-RatchetRuleChanges 'b.png' @('diff --git a/b.png b/b.png', 'Binary files a/b.png and b/b.png differ')) -join '|') -eq 'b.png binaer geaendert')
Assert 'Regel-Dateien: CLAUDE.md jeder Ebene, Skills, Hooks, Sperren; Lints und prek-Konfig nicht' ((Test-RatchetRuleFile 'CLAUDE.md') -and (Test-RatchetRuleFile 'packages/x/CLAUDE.md') -and (Test-RatchetRuleFile '.claude/skills/a/SKILL.md') -and (Test-RatchetRuleFile '.claude/hooks/lib/x.ps1') -and (Test-RatchetRuleFile '.claude/settings.json') -and (Test-RatchetRuleFile 'scripts/lib/owner_machine.ps1') -and -not (Test-RatchetRuleFile 'scripts/privacy_lint.ps1') -and -not (Test-RatchetRuleFile '.pre-commit-config.yaml') -and -not (Test-RatchetRuleFile '.claude/settings.local.json'))  # lint-ignore: erfundene Pfade
Assert 'Regel-Dateien: die Sperren-Probe zaehlt, ihr Test nicht' ((Test-RatchetRuleFile 'scripts/dev/hook_replay.ps1') -and -not (Test-RatchetRuleFile 'scripts/dev/hook_replay_test.ps1') -and ($script:RatchetRulePathspecs -contains 'scripts/dev/hook_replay.ps1') -and ($script:RatchetRulePathspecs -notcontains 'scripts/dev/hook_replay_test.ps1'))
# Muster (git diff) und Pfadangaben (git log) muessen dieselben Dateien meinen: jede Pfadangabe passt aufs Muster (Ordner mit einer Datei darin).
$specMiss = @($script:RatchetRulePathspecs | Where-Object { $_ -notlike ':(glob)*' } | Where-Object { -not ((Test-RatchetRuleFile $_) -or (Test-RatchetRuleFile "$_/x.md")) })
Assert "Regel-Dateien: jede Pfadangabe passt aufs Muster ($($specMiss -join ', '))" ($specMiss.Count -eq 0)
Assert 'Regel-Dateien: aus docs/reference nur sessions.md und ui.md' ((Test-RatchetRuleFile 'docs/reference/sessions.md') -and (Test-RatchetRuleFile 'docs/reference/ui.md') -and -not (Test-RatchetRuleFile 'docs/reference/scripts.md') -and -not (Test-RatchetRuleFile 'docs/ui.md') -and -not (Test-RatchetRuleFile 'x/docs/reference/ui.md'))  # lint-ignore: erfundene Pfade
Assert 'Quellen einer Liste: nur ihr Lint' ((@(Get-RatchetLintSources 'scripts/build/privacy_lint_allowlist.json') -join ',') -eq 'scripts/privacy_lint.ps1,scripts/lib/privacy_lint_*.ps1' -and @(Get-RatchetLintSources 'tests/util/x_allowlist.json').Count -eq 0)  # lint-ignore: erfundener Pfad

Write-Host '(2) Wegwerf-Repo: Sperre und Owner-Vermerk'
$guard = Join-Path $PSScriptRoot '..\ratchet_guard.ps1'
$writer = Join-Path $PSScriptRoot 'owner_vermerk.ps1'
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ratchet_guard_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
function Invoke-Guard { & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox *>&1 | Out-String }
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
    & pwsh -NoProfile -File $writer -Art decke -Ref $ref -MainRoot $sandbox -Wortlaut 'ja, anheben' | Out-Null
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
    $out = & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Base 'HEAD~1' -Head 'HEAD' *>&1 | Out-String
    Assert 'Commit-Vergleich -Base/-Head' ($LASTEXITCODE -eq 1 -and $out -match 'new_allowlist\.json')

    Write-Host '(2b) Regel-Dateien: jede Zeile braucht das Owner-Wort'
    # Vermerk fuer den vorgemerkten Stand schreiben (wie die Leitung nach dem Owner-Wort).
    function Approve-Staged([string]$Wort = 'ja, so') {
        $r = [regex]::Match((Invoke-Guard), 'regeln#k[0-9a-f]{12}').Value
        if ($r) { & pwsh -NoProfile -File $writer -Art decke -Ref $r -MainRoot $sandbox -Wortlaut $Wort | Out-Null }
        return $r
    }
    $rules = "# Regeln`n`n1. Erste Regel.`n2. Zweite Regel, z. B. Flyway.`n3. Dritte Regel.`n"
    Write-SandboxFile 'CLAUDE.md' $rules
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neue Root-CLAUDE.md rot, nennt Zeile, Aufruf und ja-Zeile' ($LASTEXITCODE -eq 1 -and $out -match 'Regel-Dateien geaendert ohne Owner-Wort' -and $out -match 'CLAUDE\.md \+1\. Erste Regel\.' -and $out -match "-Art decke -Ref 'regeln#k[0-9a-f]{12}'" -and $out -match 'Regel-Dateien geaendert: ja')
    $null = Approve-Staged
    $out = Invoke-Guard
    Assert 'mit Owner-Vermerk gruen, ja-Zeile bleibt' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja .*davon 0 ohne Vermerk')
    Invoke-SandboxGit @('commit', '-q', '-m', 'regeln')
    Write-SandboxFile 'CLAUDE.md' ($rules + "4. Neue Regel.`n")
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neuer Satz rot' ($LASTEXITCODE -eq 1 -and $out -match '\+4\. Neue Regel')
    Write-SandboxFile 'CLAUDE.md' "# Regeln`n`n3. Dritte Regel.`n1. Erste Regel.`n2. Zweite Regel, z. B. Flyway.`n`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'umgestellt und Leerzeile dazu gruen, ja-Zeile nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')
    Write-SandboxFile 'CLAUDE.md' ($rules -replace ', z\. B\. Flyway', '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'gekuerzter Satz rot, nennt alte und neue Fassung' ($LASTEXITCODE -eq 1 -and $out -match 'CLAUDE\.md -2\. Zweite Regel, z\. B\. Flyway\.' -and $out -match 'CLAUDE\.md \+2\. Zweite Regel\.')
    $null = Approve-Staged 'ja, kuerzen'
    $out = Invoke-Guard
    Assert 'Kuerzung mit Owner-Vermerk gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile 'CLAUDE.md' ($rules -replace '3\. Dritte Regel\.\n', '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Vermerk deckt keine andere Aenderung' ($LASTEXITCODE -eq 1 -and $out -match 'Dritte Regel')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile 'docs/CLAUDE.md' 'Unter-Regel.'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Unter-CLAUDE.md zaehlt' ($LASTEXITCODE -eq 1 -and $out -match 'docs/CLAUDE\.md \+Unter-Regel')
    $null = Approve-Staged; Invoke-SandboxGit @('commit', '-q', '-m', 'sub')
    $skill = "---`nname: demo`n---`n`n# Demo`n`n-- Hinweis`nA. Erster Satz.`nB. Zweiter Satz.`n"
    Write-SandboxFile '.claude/skills/demo/SKILL.md' $skill
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neuer Skill rot, Frontmatter zaehlt' ($LASTEXITCODE -eq 1 -and $out -match 'SKILL\.md \+---' -and $out -match 'SKILL\.md \+-- Hinweis')
    $null = Approve-Staged; Invoke-SandboxGit @('commit', '-q', '-m', 'skill')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "A\. Erster Satz\.`nB\. Zweiter Satz\.", "B. Zweiter Satz.`nA. Erster Satz.")
    Invoke-SandboxGit @('add', '.')
    $null = Invoke-Guard; Assert 'Skill umgestellt gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "`n", "`r`n" -replace 'Erster Satz\.', 'Erster  Satz. ')
    Invoke-SandboxGit @('add', '.')
    $null = Invoke-Guard; Assert 'nur Leerraum und CRLF gruen' ($LASTEXITCODE -eq 0)
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "-- Hinweis`n", '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Zeile mit -- geloescht rot' ($LASTEXITCODE -eq 1 -and $out -match 'SKILL\.md --- Hinweis')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "^---`n", '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Frontmatter-Zeile --- geloescht rot' ($LASTEXITCODE -eq 1 -and $out -match 'SKILL\.md ----')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "B\. Zweiter Satz\.`n", '')
    Write-SandboxFile '.claude/skills/other/SKILL.md' "B. Zweiter Satz.`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Satz in andere Regel-Datei verschoben rot, nennt beide' ($LASTEXITCODE -eq 1 -and $out -match 'demo/SKILL\.md -B\. Zweiter' -and $out -match 'other/SKILL\.md \+B\. Zweiter')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Recurse -Force (Join-Path $sandbox '.claude/skills/other') -ErrorAction SilentlyContinue
    Invoke-SandboxGit @('mv', '.claude/skills/demo/SKILL.md', '.claude/skills/demo/ALT.md')
    $null = Invoke-Guard; Assert 'Regel-Datei umbenannt rot' ($LASTEXITCODE -eq 1)
    Invoke-SandboxGit @('reset', '-q', '--hard')
    [System.IO.File]::WriteAllBytes((Join-Path $sandbox '.claude/skills/demo/bild.png'), [byte[]](0, 1, 2, 0, 255))
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Binaerdatei im Skill rot' ($LASTEXITCODE -eq 1 -and $out -match 'bild\.png binaer geaendert')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Force (Join-Path $sandbox '.claude/skills/demo/bild.png') -ErrorAction SilentlyContinue
    Write-SandboxFile '.claude/skills/demo/notiz[1].md' "Klammer-Regel.`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Regel-Datei mit [ im Namen rot (Pfad literal)' ($LASTEXITCODE -eq 1 -and $out -match 'Klammer-Regel')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile '.claude/hooks/demo_guard.ps1' "exit 0`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $null = Invoke-Guard; Assert 'Sperre (Hook) rot' ($LASTEXITCODE -eq 1)
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Recurse -Force (Join-Path $sandbox '.claude/hooks') -ErrorAction SilentlyContinue
    Write-SandboxFile 'scripts/demo2_lint.ps1' "exit 0`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile '.pre-commit-config.yaml' "repos: []`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Lint und prek-Konfig gruen, nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Force (Join-Path $sandbox 'scripts/demo2_lint.ps1'), (Join-Path $sandbox '.pre-commit-config.yaml') -ErrorAction SilentlyContinue  # lint-ignore: erfundener Pfad im Wegwerf-Repo

    Write-Host '(2c) -Report fuer die Merge-Karte: jeder Commit einzeln'
    $baseRev = [string](& git -C $sandbox rev-parse HEAD)
    foreach ($n in @('C', 'D')) {
        Write-SandboxFile '.claude/skills/demo/SKILL.md' ([System.IO.File]::ReadAllText((Join-Path $sandbox '.claude/skills/demo/SKILL.md')) + "$n. Satz $n.`n")
        Invoke-SandboxGit @('add', '.'); $null = Approve-Staged; Invoke-SandboxGit @('commit', '-q', '-m', "satz $n")
    }
    $out = & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Report -Base $baseRev -Head 'HEAD' *>&1 | Out-String
    Assert 'Report: zwei freigegebene Regel-Commits = ja, gruen' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja \(2 Zeile\(n\), 2 Fund\(e\), davon 0 ohne Vermerk\)')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ([System.IO.File]::ReadAllText((Join-Path $sandbox '.claude/skills/demo/SKILL.md')) + "E. Satz E.`n")
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'satz E ohne Wort')
    $out = & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Report -Base $baseRev -Head 'HEAD' *>&1 | Out-String
    Assert 'Report: ein Commit ohne Vermerk = rot, ja mit 1 ohne Vermerk' ($LASTEXITCODE -eq 1 -and $out -match 'davon 1 ohne Vermerk' -and $out -match 'E\. Satz E')
    Invoke-SandboxGit @('reset', '-q', '--hard', 'HEAD~1')
    Write-SandboxFile 'notiz.txt' 'x'; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'notiz')
    $out = & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Report -Base 'HEAD~1' -Head 'HEAD' *>&1 | Out-String
    Assert 'Report: ohne Regel-Datei = nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')
    $out = & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Report -Base 'HEAD~1' *>&1 | Out-String
    Assert 'Report ohne -Head: rot' ($LASTEXITCODE -eq 1)

    Write-Host '(2d) Nachschlagedateien mit Regeln: sessions.md und ui.md gesperrt, der Rest von docs/reference nicht'
    foreach ($n in 'sessions', 'ui', 'andere') { Write-SandboxFile "docs/reference/$n.md" "Alter Satz $n.`n" }  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'nachschlagen')
    function Invoke-LastCommitReport { & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Report -Base 'HEAD~1' -Head 'HEAD' *>&1 | Out-String }
    foreach ($n in 'sessions', 'ui') {
        # Je Commit nur diese eine Datei: -Report findet ihn nur, wenn sie auch in den Pfadangaben fuer git log steht.
        Write-SandboxFile "docs/reference/$n.md" "Neuer Satz $n.`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
        Invoke-SandboxGit @('add', '.')
        $out = Invoke-Guard
        Assert "$n.md: geaenderte Zeile ohne Vermerk rot" ($LASTEXITCODE -eq 1 -and $out -match "docs/reference/$n\.md \+Neuer Satz $n\.")
        Invoke-SandboxGit @('commit', '-q', '-m', "$n ohne Wort")
        $out = Invoke-LastCommitReport
        Assert "$n.md: -Report ohne Vermerk rot, ja" ($LASTEXITCODE -eq 1 -and $out -match 'Regel-Dateien geaendert: ja .*davon 1 ohne Vermerk')
        Invoke-SandboxGit @('reset', '-q', '--soft', 'HEAD~1')
        $null = Approve-Staged
        $out = Invoke-Guard
        Assert "$n.md: mit Vermerk gruen" ($LASTEXITCODE -eq 0 -and $out -notmatch 'FAIL')
        Invoke-SandboxGit @('commit', '-q', '-m', "$n mit Wort")
        $out = Invoke-LastCommitReport
        Assert "$n.md: -Report mit Vermerk gruen, ja" ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja .*davon 0 ohne Vermerk')
    }
    Write-SandboxFile 'docs/reference/andere.md' "Neuer Satz andere.`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'andere Nachschlagedatei: gruen, nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')
    Invoke-SandboxGit @('commit', '-q', '-m', 'andere')
    $out = Invoke-LastCommitReport
    Assert 'andere Nachschlagedatei: -Report nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')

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

    Write-Host '(4) -Outgoing: jeder Commit, den das Remote noch nicht kennt, gegen seine Eltern (ohne Haken entstandene Anhebungen)'
    Invoke-SandboxGit @('reset', '-q', '--hard')
    # Wie im echten Repo: .local bleibt ungetrackt, sonst verschwindet die Owner-Maschine beim Branch-Wechsel.
    [System.IO.File]::AppendAllText((Join-Path $sandbox '.git\info\exclude'), "/.local/`n")
    if (Test-Path (Join-Path $sandbox '.local')) { & git -C $sandbox rm -r -q --cached --ignore-unmatch .local *> $null }
    $bare = "$sandbox-remote"
    & git init -q --bare $bare *> $null
    Invoke-SandboxGit @('remote', 'add', 'origin', $bare)
    Write-SandboxFile 'scripts/build/size_budget.json' $budget
    Write-SandboxFile 'CLAUDE.md' $rules
    Invoke-SandboxGit @('add', '.'); $null = Approve-Staged; Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'stand')
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    function Invoke-Outgoing([string]$Ref) { & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Outgoing -Ref $Ref *>&1 | Out-String }
    # $Cap: Decke von a.ps1; ein Commit auf dem ausgecheckten Branch, Haken gibt es im Wegwerf-Repo keine.
    function Add-CapCommit([int]$Cap, [string]$Msg) {
        Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', ('"lines":' + $Cap))
        Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', $Msg)
    }
    New-Item -ItemType Directory -Force (Join-Path $sandbox '.local') | Out-Null
    Invoke-SandboxGit @('switch', '-q', '-c', 'o1', 'main')
    Add-CapCommit 970 'heben'
    $out = Invoke-Outgoing 'o1'
    Assert 'keine Owner-Maschine: Push-Pruefung entfaellt' ($LASTEXITCODE -eq 0 -and $out -match 'Owner-Maschine')
    # Erst jetzt ist das Wegwerf-Repo eine Owner-Maschine (Liste vorhanden).
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.local\privacy_denylist.txt'), "x`n")
    $out = Invoke-Outgoing 'o1'
    Assert 'Commit ohne Haken hebt an: rot, nennt die Anhebung' ($LASTEXITCODE -eq 1 -and $out -match 'steigt 900 -> 970')
    $pick = [string](& git -C $sandbox rev-parse o1)
    Invoke-SandboxGit @('switch', '-q', '-c', 'o2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer'); Invoke-SandboxGit @('cherry-pick', $pick)
    $null = Invoke-Outgoing 'o2'; Assert 'cherry-pick der Anhebung: rot' ($LASTEXITCODE -eq 1)
    Invoke-SandboxGit @('switch', '-q', '-c', 'o3', 'o1'); Invoke-SandboxGit @('rebase', '-q', '--onto', 'main', 'o1~1')
    $null = Invoke-Outgoing 'o3'; Assert 'rebase der Anhebung: rot' ($LASTEXITCODE -eq 1)
    Invoke-SandboxGit @('switch', '-q', '-c', 'o4', 'main'); Invoke-SandboxGit @('merge', '-q', '--ff-only', 'o1')
    $null = Invoke-Outgoing 'o4'; Assert 'Fast-Forward der Anhebung: rot' ($LASTEXITCODE -eq 1)
    Invoke-SandboxGit @('switch', '-q', 'o1'); Add-CapCommit 900 'zurueck'
    $null = Invoke-Outgoing 'o1'; Assert 'Anheben und spaeter zuruecknehmen: rot, weil der Commit oeffentlich wird' ($LASTEXITCODE -eq 1)

    # Merge ueber beiden Eltern (Aufloesung von Hand) ist rot; gegen einen Elternteil schon freigegeben = gruen.
    Invoke-SandboxGit @('switch', '-q', '-c', 'm1', 'main'); Add-CapCommit 850 'senken a'
    Invoke-SandboxGit @('switch', '-q', '-c', 'm2', 'main'); Add-CapCommit 840 'senken b'
    & git -C $sandbox -c user.name=Test -c user.email=test@example.com merge -q m1 *> $null
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', '"lines":890')
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'evil')
    $out = Invoke-Outgoing 'm2'; Assert 'Merge ueber beiden Eltern: rot' ($LASTEXITCODE -eq 1 -and $out -match '890')
    Invoke-SandboxGit @('switch', '-q', '-c', 'm3', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer2')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'sauber', 'm1')
    $null = Invoke-Outgoing 'm3'; Assert 'sauberer Merge einer Senkung: gruen' ($LASTEXITCODE -eq 0)

    # Ein Merge, der die Verschaerfung der anderen Seite verwirft (-s ours oder Aufloesung mit der alten Seite), ist eine Lockerung.
    Invoke-SandboxGit @('switch', '-q', '-c', 't1', 'main')
    Write-SandboxFile 'CLAUDE.md' ($rules + "4. Vierte Regel.`n"); Add-CapCommit 800 'senken und Regel dazu'
    Invoke-SandboxGit @('switch', '-q', '-c', 't2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer4')
    Invoke-SandboxGit @('merge', '-q', '-s', 'ours', '-m', 'ours', 't1')
    $out = Invoke-Outgoing 't2'
    Assert 'Merge verwirft neue Regel und gesenkte Decke der anderen Seite: rot, nennt beides' ($LASTEXITCODE -eq 1 -and $out -match 'Vierte Regel' -and $out -match 'steigt 800 -> 900')

    # Neue Ausnahmeliste auf einer Seite, zusaetzlicher Eintrag erst im Merge-Commit.
    $list = '{"_comment":"c","allow":[{"file":"x.sql","reason":"r"}]}'
    Invoke-SandboxGit @('switch', '-q', '-c', 'c1', 'main')
    Write-SandboxFile 'scripts/build/neu_allowlist.json' $list  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); $ref = [regex]::Match((Invoke-Guard), 'scripts/build/neu_allowlist\.json#k[0-9a-f]{12}').Value
    & pwsh -NoProfile -File $writer -Art decke -Ref $ref -MainRoot $sandbox -Wortlaut 'ja, Liste' | Out-Null
    Invoke-SandboxGit @('commit', '-q', '-m', 'liste')
    Invoke-SandboxGit @('switch', '-q', '-c', 'c2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer5')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 'c1')
    Write-SandboxFile 'scripts/build/neu_allowlist.json' ($list -replace '\]\}$', ',{"file":"evil.sql","reason":"r"}]}')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Eintrag erst im Merge-Commit, vorgemerkt: rot, nennt ihn' ($LASTEXITCODE -eq 1 -and $out -match 'evil\.sql')
    Invoke-SandboxGit @('commit', '-q', '-m', 'evil-liste')
    $out = Invoke-Outgoing 'c2'; Assert 'Eintrag erst im Merge-Commit, ausgehend: rot, nennt ihn' ($LASTEXITCODE -eq 1 -and $out -match 'evil\.sql')

    # Root-CLAUDE.md geloescht, Decken-Datei geloescht, Vergleich nicht lesbar: nie gruen.
    Invoke-SandboxGit @('switch', '-q', '-c', 'x1', 'main'); Invoke-SandboxGit @('rm', '-q', 'CLAUDE.md')
    $out = Invoke-Guard; Assert 'Root-CLAUDE.md geloescht: rot' ($LASTEXITCODE -eq 1 -and $out -match 'CLAUDE\.md -1\. Erste Regel')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Invoke-SandboxGit @('rm', '-q', 'scripts/build/size_budget.json')
    $out = Invoke-Guard; Assert 'Decken-Datei geloescht: rot' ($LASTEXITCODE -eq 1 -and $out -match 'size_budget')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    $out = & pwsh -NoProfile -File $guard -RepoDir $sandbox -MainRoot $sandbox -Base 'gibt-es-nicht' *>&1 | Out-String
    Assert 'Vergleichsstand nicht lesbar: rot' ($LASTEXITCODE -eq 1 -and $out -match 'FAIL')

    # Freigegebenes bleibt frei: je Commit seine eigene Kennung, auch zwei Root-Kuerzungen in einem Push.
    Invoke-SandboxGit @('switch', '-q', '-c', 'r1', 'main')
    foreach ($cut in @('2\. Zweite Regel, z\. B\. Flyway\.\n', '3\. Dritte Regel\.\n')) {
        Write-SandboxFile 'CLAUDE.md' ([System.IO.File]::ReadAllText((Join-Path $sandbox 'CLAUDE.md')) -replace $cut, '')
        Invoke-SandboxGit @('add', '.')
        $ref = [regex]::Match((Invoke-Guard), 'regeln#k[0-9a-f]{12}').Value
        Invoke-SandboxGit @('commit', '-q', '-m', 'kuerzen')
        if ($ref) { & pwsh -NoProfile -File $writer -Art decke -Ref $ref -MainRoot $sandbox -Wortlaut 'ja, kuerzen' | Out-Null }
    }
    $null = Invoke-Outgoing 'r1'; Assert 'zwei einzeln freigegebene Root-Kuerzungen in einem Push: gruen' ($LASTEXITCODE -eq 0)
    $null = Invoke-Outgoing 'main'; Assert 'nichts ausgehend: gruen' ($LASTEXITCODE -eq 0)

    # Regel-Dateien ausgehend und im Merge: nur Unter-CLAUDE.md bzw. Skill geaendert, Commit ohne Commit-Haken (nur -Outgoing sieht ihn).
    Invoke-SandboxGit @('switch', '-q', '-c', 'g1', 'main')
    Write-SandboxFile 'packages/x/CLAUDE.md' "Paket-Regel.`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'paket-regel')
    $out = Invoke-Outgoing 'g1'; Assert 'ausgehend: nur Unter-CLAUDE.md ohne Vermerk rot' ($LASTEXITCODE -eq 1 -and $out -match 'packages/x/CLAUDE\.md \+Paket-Regel')
    Invoke-SandboxGit @('switch', '-q', '-c', 's1', 'main')
    Write-SandboxFile '.claude/skills/neu/SKILL.md' "Neue Skill-Zeile.`n"
    Invoke-SandboxGit @('add', '.'); $null = Approve-Staged; Invoke-SandboxGit @('commit', '-q', '-m', 'skill-zeile')
    $null = Invoke-Outgoing 's1'; Assert 'ausgehend: freigegebene Skill-Zeile gruen' ($LASTEXITCODE -eq 0)
    Invoke-SandboxGit @('switch', '-q', '-c', 's2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer7')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'sauber', 's1')
    $out = Invoke-Outgoing 's2'; Assert 'sauberer Merge einer freigegebenen Skill-Zeile: gruen' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja')
    Invoke-SandboxGit @('switch', '-q', '-c', 'u1', 'main')
    Write-SandboxFile 'docs/reference/ui.md' "Neue Oberflaechen-Regel.`n"
    Invoke-SandboxGit @('add', '.'); $null = Approve-Staged; Invoke-SandboxGit @('commit', '-q', '-m', 'ui-zeile')
    Invoke-SandboxGit @('switch', '-q', '-c', 'u2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer9')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'sauber', 'u1')
    $out = Invoke-Outgoing 'u2'; Assert 'sauberer Merge einer freigegebenen ui.md-Zeile: gruen, ja' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja')
    Invoke-SandboxGit @('switch', '-q', '-c', 's3', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer8')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 's1')
    Write-SandboxFile '.claude/skills/zwei/SKILL.md' "Neue Skill-Zeile.`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'gleiche Zeile im Merge in zweiter Datei, nur eine freigegeben: rot' ($LASTEXITCODE -eq 1 -and $out -match 'zwei/SKILL\.md \+Neue Skill-Zeile' -and $out -notmatch 'neu/SKILL\.md \+Neue')
    Invoke-SandboxGit @('merge', '--abort')
    # Erster Push eines frischen Repos: der Wurzel-Commit hat keinen Elternteil.
    Invoke-SandboxGit @('checkout', '-q', '--orphan', 'wurzel'); Invoke-SandboxGit @('commit', '-q', '-m', 'wurzel')
    $out = Invoke-Outgoing 'wurzel'; Assert 'Wurzel-Commit ausgehend: gruen' ($LASTEXITCODE -eq 0 -and $out -notmatch 'nicht lesbar')
    Invoke-SandboxGit @('switch', '-q', 'main')

    . (Join-Path $PSScriptRoot '..\lib\devenv.ps1')
    $prek = Resolve-Prek
    if (-not $prek) { Write-Host '  [skip] prek nicht gefunden -> kein echter pre-push-Haken' -ForegroundColor DarkGray }
    else {
        $entry = 'pwsh -NoProfile -ExecutionPolicy Bypass -File ' + ((Resolve-Path $guard).Path -replace '\\', '/') + ' -RepoDir ' + ($sandbox -replace '\\', '/') + ' -MainRoot ' + ($sandbox -replace '\\', '/') + ' -Outgoing'
        Write-SandboxFile '.pre-commit-config.yaml' ("repos:`n  - repo: local`n    hooks:`n      - id: ratchet`n        name: ratchet`n        language: system`n        entry: $entry`n        pass_filenames: false`n        always_run: true`n        stages: [pre-push]`n")
        & $prek -C $sandbox install --hook-type pre-push *> $null
        $code = { param($PushArgs) & git -C $sandbox -c user.name=Test -c user.email=test@example.com @(@('push', '-q') + $PushArgs) *> $null; $LASTEXITCODE }
        # Sauberer Merge (pre-merge-commit): dieselbe Pruefung wie beim Commit, vorgemerkter Stand gegen HEAD.
        $mergeEntry = $entry -replace ' -Outgoing$', ''
        Write-SandboxFile 'merge.yaml' ("repos:`n  - repo: local`n    hooks:`n      - id: ratchet`n        name: ratchet`n        language: system`n        entry: $mergeEntry`n        pass_filenames: false`n        always_run: true`n        stages: [pre-commit, pre-merge-commit]`n")
        & $prek -C $sandbox install -c merge.yaml --hook-type pre-merge-commit *> $null
        Invoke-SandboxGit @('switch', '-q', '-c', 'mm', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer3')
        $mergeOut = (& git -C $sandbox -c user.name=Test -c user.email=test@example.com merge --no-ff -m sauber o4 2>&1 | Out-String); $mergeCode = $LASTEXITCODE
        Assert 'echter pre-merge-commit-Haken: sauberer Merge einer Anhebung abgelehnt' ($mergeCode -ne 0 -and $mergeOut -match 'steigt 900 -> 970')
        Invoke-SandboxGit @('merge', '--abort')
        & git -C $sandbox -c user.name=Test -c user.email=test@example.com merge --no-ff -m sauber m1 *> $null
        Assert 'echter pre-merge-commit-Haken: sauberer Merge einer Senkung frei' ($LASTEXITCODE -eq 0)
        Invoke-SandboxGit @('switch', '-q', '-c', 'mr', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer6')
        $mergeOut = (& git -C $sandbox -c user.name=Test -c user.email=test@example.com merge --no-ff -m sauber r1 2>&1 | Out-String)
        Assert "echter pre-merge-commit-Haken: zwei einzeln freigegebene Root-Kuerzungen frei" ($LASTEXITCODE -eq 0)
        Remove-Item (Join-Path $sandbox '.git\hooks\pre-merge-commit') -Force
        $o4 = [string](& git -C $sandbox rev-parse o4)
        Assert 'echter pre-push-Haken: Branch mit Anhebung abgelehnt (Weg push_branch.ps1: <hash>:refs/heads/<branch>)' ((& $code @('origin', "${o4}:refs/heads/o4")) -ne 0)
        Invoke-SandboxGit @('checkout', '-q', '--detach', 'o4')
        Assert 'echter pre-push-Haken: HEAD:main mit Anhebung abgelehnt' ((& $code @('origin', 'HEAD:main')) -ne 0)
        Invoke-SandboxGit @('checkout', '-q', '--detach', 'm3')
        Assert 'echter pre-push-Haken: HEAD:main ohne Anhebung frei' ((& $code @('origin', 'HEAD:main')) -eq 0)
        Assert 'echter pre-push-Haken: freigegebene Root-Kuerzungen als Branch frei' ((& $code @('origin', 'r1:refs/heads/r1')) -eq 0)
    }
} finally {
    if ($bare -and (Test-Path $bare)) { Remove-Item -Recurse -Force $bare -ErrorAction SilentlyContinue }
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host '(9) Nicht lesbare Ausnahmeliste ist nie gruen'
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ratchet_guard_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'scripts/build/demo_allowlist.json' $allow  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')
    Write-SandboxFile 'scripts/build/demo_allowlist.json' ($allow -replace '"count":1', '"count":2')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    # Der vorgemerkte Inhalt verschwindet aus dem Objektspeicher: Die Datei steht noch im Index, git show scheitert.
    $blob = ([string](& git -C $sandbox rev-parse ':scripts/build/demo_allowlist.json')).Trim()
    Remove-Item -LiteralPath (Join-Path $sandbox (".git\objects\" + $blob.Substring(0, 2) + '\' + $blob.Substring(2))) -Force
    $out = Invoke-Guard
    Assert 'vorgemerkte Liste nicht lesbar: rot statt uebersprungen' ($LASTEXITCODE -eq 1 -and $out -match 'nicht lesbar')
} finally {
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "ratchet_guard_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
