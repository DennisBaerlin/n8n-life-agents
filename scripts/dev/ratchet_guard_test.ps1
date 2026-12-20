#Requires -Version 7.6
# ratchet_guard_test.ps1 -- scripts/ratchet_guard.ps1 + scripts/lib/ratchet.ps1: Anheben einer Decke, neuer Ausnahme-Eintrag,
# hoeherer Zaehler und neue Ausnahmeliste sind je ein Hinweis (Exit 0); Senken, Umsortieren und geaenderte Begruendungen nicht.
# Ein Eintrag, der 1:1 aus entferntem Skript-Code umzieht, ist keine Anhebung; ein versteckter neuer Eintrag beim Umzug schon.
# Jede neue, geaenderte oder geloeschte Zeile einer Regel-Datei (jede CLAUDE.md, Skills, Hooks, config/process.json ...) wird
# gemeldet; Umstellen innerhalb einer Datei, Leerraum und Lints nicht; -Report nennt ja/nein je Branch. Nur ein nicht lesbarer
# Stand gibt Exit 1.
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
Assert 'Regel-Dateien: die Sperren-Probe zaehlt, ihr Test nicht' ((Test-RatchetRuleFile 'scripts/dev/hook_replay.ps1') -and -not (Test-RatchetRuleFile 'scripts/dev/hook_replay_test.ps1'))
Assert 'Regel-Dateien: config/process.json zaehlt, andere config nicht' ((Test-RatchetRuleFile 'config/process.json') -and -not (Test-RatchetRuleFile 'config/standing-approvals.md') -and -not (Test-RatchetRuleFile 'x/config/process.json'))  # lint-ignore: erfundener Pfad
Assert 'Regel-Dateien: aus docs/reference nur sessions.md und ui.md' ((Test-RatchetRuleFile 'docs/reference/sessions.md') -and (Test-RatchetRuleFile 'docs/reference/ui.md') -and -not (Test-RatchetRuleFile 'docs/reference/scripts.md') -and -not (Test-RatchetRuleFile 'docs/ui.md') -and -not (Test-RatchetRuleFile 'x/docs/reference/ui.md'))  # lint-ignore: erfundene Pfade
Assert 'Quellen einer Liste: nur ihr Lint' ((@(Get-RatchetLintSources 'scripts/build/privacy_lint_allowlist.json') -join ',') -eq 'scripts/privacy_lint.ps1,scripts/lib/privacy_lint_*.ps1' -and @(Get-RatchetLintSources 'tests/util/x_allowlist.json').Count -eq 0)  # lint-ignore: erfundener Pfad

Write-Host '(2) Wegwerf-Repo: Grenzen sind ein Hinweis, keine Sperre'
$guard = Join-Path $PSScriptRoot '..\ratchet_guard.ps1'
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ratchet_guard_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
function Invoke-Guard([string[]]$More = @()) { & pwsh -NoProfile -File $guard -RepoDir $sandbox @More *>&1 | Out-String }
$gh = '; erscheint in der Anfrage bei GitHub \(rule-changes\)'
try {
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'scripts/build/size_budget.json' $budget
    Write-SandboxFile 'scripts/build/demo_allowlist.json' $allow  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/build/other.json' '{"n":1}'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')

    $out = Invoke-Guard
    Assert 'unveraendert: Exit 0, kein Hinweis' ($LASTEXITCODE -eq 0 -and $out -cnotmatch '\[HINWEIS\]')
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', '"lines":950')
    Write-SandboxFile 'scripts/build/other.json' '{"n":2}'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'angehobene Decke: Exit 0, Hinweis mit Wert und GitHub' ($LASTEXITCODE -eq 0 -and $out -match "\[HINWEIS\] Grenze/Ausnahme steigt 900 -> 950: scripts/build/size_budget\.json -> files\[path=a\.ps1\]\.lines$gh")
    Assert 'Hinweis ohne Vermerk-Aufruf' ($out -notmatch 'owner_vermerk|Vermerk')
    Assert 'fremde JSON-Datei zaehlt nicht' ($out -notmatch 'other\.json')
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"_comment":"x"', '"_comment":"anders"' -replace '"_reason":"r"', '"_reason":"neu"')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'nur _comment und _reason geaendert: kein Hinweis' ($LASTEXITCODE -eq 0 -and $out -cnotmatch '\[HINWEIS\]')
    Write-SandboxFile 'scripts/build/size_budget.json' $budget
    Write-SandboxFile 'scripts/build/demo_allowlist.json' ($allow -replace '"_comment":"c"', '"_comment":"anders"')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Ausnahmeliste, nur _comment geaendert: kein Hinweis' ($LASTEXITCODE -eq 0 -and $out -cnotmatch '\[HINWEIS\]')
    Write-SandboxFile 'scripts/build/demo_allowlist.json' $allow  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'tests/util/new_allowlist.json' '{"entries":{}}'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neue Ausnahmeliste: Exit 0, Hinweis' ($LASTEXITCODE -eq 0 -and $out -match "\[HINWEIS\] Grenze/Ausnahme neuer Eintrag: tests/util/new_allowlist\.json")
    Invoke-SandboxGit @('commit', '-q', '-m', 'liste')
    $out = Invoke-Guard @('-Base', 'HEAD~1', '-Head', 'HEAD')
    Assert 'Commit-Vergleich -Base/-Head: Hinweis' ($LASTEXITCODE -eq 0 -and $out -match 'HINWEIS.*new_allowlist\.json')

    Write-Host '(2b) Regel-Dateien: jede Zeile wird gemeldet, nichts haelt an'
    $rules = "# Regeln`n`n1. Erste Regel.`n2. Zweite Regel, z. B. Flyway.`n3. Dritte Regel.`n"
    Write-SandboxFile 'CLAUDE.md' $rules
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neue Root-CLAUDE.md: Exit 0, Hinweis nennt Zeile, ja-Zeile' ($LASTEXITCODE -eq 0 -and $out -match "\[HINWEIS\] Regel-Dateien geaendert \(4 Zeile\(n\)\)$gh" -and $out -match 'CLAUDE\.md \+1\. Erste Regel\.' -and $out -match 'Regel-Dateien geaendert: ja \(4 Zeile\(n\), 1 Fund\(e\)\)')
    Invoke-SandboxGit @('commit', '-q', '-m', 'regeln')
    Write-SandboxFile 'CLAUDE.md' "# Regeln`n`n3. Dritte Regel.`n1. Erste Regel.`n2. Zweite Regel, z. B. Flyway.`n`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'umgestellt und Leerzeile dazu: nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein' -and $out -cnotmatch '\[HINWEIS\]')
    Write-SandboxFile 'CLAUDE.md' ($rules -replace ', z\. B\. Flyway', '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'gekuerzter Satz nennt alte und neue Fassung' ($LASTEXITCODE -eq 0 -and $out -match 'CLAUDE\.md -2\. Zweite Regel, z\. B\. Flyway\.' -and $out -match 'CLAUDE\.md \+2\. Zweite Regel\.')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile 'docs/CLAUDE.md' 'Unter-Regel.'  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Unter-CLAUDE.md zaehlt' ($LASTEXITCODE -eq 0 -and $out -match 'docs/CLAUDE\.md \+Unter-Regel')
    Invoke-SandboxGit @('commit', '-q', '-m', 'sub')
    $skill = "---`nname: demo`n---`n`n# Demo`n`n-- Hinweis`nA. Erster Satz.`nB. Zweiter Satz.`n"
    Write-SandboxFile '.claude/skills/demo/SKILL.md' $skill
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'neuer Skill: Frontmatter zaehlt' ($LASTEXITCODE -eq 0 -and $out -match 'SKILL\.md \+---' -and $out -match 'SKILL\.md \+-- Hinweis')
    Invoke-SandboxGit @('commit', '-q', '-m', 'skill')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "A\. Erster Satz\.`nB\. Zweiter Satz\.", "B. Zweiter Satz.`nA. Erster Satz.")
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Skill umgestellt: nein' ($out -match 'Regel-Dateien geaendert: nein')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "`n", "`r`n" -replace 'Erster Satz\.', 'Erster  Satz. ')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'nur Leerraum und CRLF: nein' ($out -match 'Regel-Dateien geaendert: nein')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "-- Hinweis`n", '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Zeile mit -- geloescht wird genannt' ($out -match 'SKILL\.md --- Hinweis')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "^---`n", '')
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Frontmatter-Zeile --- geloescht wird genannt' ($out -match 'SKILL\.md ----')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile '.claude/skills/demo/SKILL.md' ($skill -replace "B\. Zweiter Satz\.`n", '')
    Write-SandboxFile '.claude/skills/other/SKILL.md' "B. Zweiter Satz.`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Satz in andere Regel-Datei verschoben nennt beide' ($out -match 'demo/SKILL\.md -B\. Zweiter' -and $out -match 'other/SKILL\.md \+B\. Zweiter')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Recurse -Force (Join-Path $sandbox '.claude/skills/other') -ErrorAction SilentlyContinue
    Invoke-SandboxGit @('mv', '.claude/skills/demo/SKILL.md', '.claude/skills/demo/ALT.md')
    $out = Invoke-Guard; Assert 'Regel-Datei umbenannt: ja' ($out -match 'Regel-Dateien geaendert: ja')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    [System.IO.File]::WriteAllBytes((Join-Path $sandbox '.claude/skills/demo/bild.png'), [byte[]](0, 1, 2, 0, 255))
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Binaerdatei im Skill wird genannt' ($out -match 'bild\.png binaer geaendert')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Force (Join-Path $sandbox '.claude/skills/demo/bild.png') -ErrorAction SilentlyContinue
    Write-SandboxFile '.claude/skills/demo/notiz[1].md' "Klammer-Regel.`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Regel-Datei mit [ im Namen (Pfad literal)' ($out -match 'Klammer-Regel')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile 'scripts/demo2_lint.ps1' "exit 0`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile '.pre-commit-config.yaml' "repos: []`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Lint und prek-Konfig: nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Remove-Item -Force (Join-Path $sandbox 'scripts/demo2_lint.ps1'), (Join-Path $sandbox '.pre-commit-config.yaml') -ErrorAction SilentlyContinue  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    # process.json, ein Skill und sessions.md werden gleich behandelt: Hinweis-Zeile ja, Exit 0.
    foreach ($f in 'config/process.json', '.claude/skills/demo/SKILL.md', 'docs/reference/sessions.md') {
        $p = Join-Path $sandbox $f
        $before = if (Test-Path -LiteralPath $p) { [System.IO.File]::ReadAllText($p) } else { '' }
        Write-SandboxFile $f ($before + "Neue Zeile in $f.`n")
        Invoke-SandboxGit @('add', '.')
        $out = Invoke-Guard
        Assert "$f geaendert: Exit 0, Regel-Dateien geaendert: ja" ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja \(1 Zeile\(n\), 1 Fund\(e\)\)' -and $out -match ([regex]::Escape("$f +Neue Zeile")))
        Invoke-SandboxGit @('reset', '-q', '--hard'); if (-not $before) { Remove-Item -Force -LiteralPath $p -ErrorAction SilentlyContinue }
    }
    # Muster (git diff) und Pfadangaben (git log) meinen dieselben Dateien: je Eintrag der Liste ein Beispiel, dazu Gegenbeispiele.
    $examples = @(foreach ($e in $script:RatchetRuleFiles) { $e.Replace('**/', 'tief/').Replace('/**', '/x/y.md') }) + @('docs/reference/andere.md', 'scripts/dev/hook_replay_test.ps1', 'config/andere.json', '.claude/settings.local.json')  # lint-ignore: erfundene Pfade
    foreach ($e in $examples) { Write-SandboxFile $e "x`n" }
    Invoke-SandboxGit (@('add', '-f', '--') + $examples); Invoke-SandboxGit @('commit', '-q', '-m', 'beispiele')
    $byPattern = @($examples | Where-Object { Test-RatchetRuleFile $_ })
    $bySpec = @(& git -C $sandbox -c core.quotepath=off ls-files -- @($script:RatchetRulePathspecs) | Where-Object { $_ -in $examples })
    Assert "Regel-Dateien: Muster und Pfadangaben treffen dieselben Beispiele ($($byPattern.Count))" ($byPattern.Count -eq $script:RatchetRuleFiles.Count -and -not (Compare-Object $byPattern $bySpec -CaseSensitive))

    Write-Host '(2c) -Report fuer den Anfrage-Text: jeder Commit einzeln'
    $baseRev = [string](& git -C $sandbox rev-parse HEAD)
    foreach ($n in @('C', 'D')) {
        Write-SandboxFile '.claude/skills/demo/SKILL.md' ([System.IO.File]::ReadAllText((Join-Path $sandbox '.claude/skills/demo/SKILL.md')) + "$n. Satz $n.`n")
        Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', "satz $n")
    }
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":500', '"lines":510')
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'decke')
    $out = Invoke-Guard @('-Report', '-Base', $baseRev, '-Head', 'HEAD')
    Assert 'Report: zwei Regel-Commits = ja, Exit 0' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: ja \(2 Zeile\(n\), 2 Fund\(e\)\)' -and $out -match 'D\. Satz D')
    Assert 'Report: Grenz-Hinweis mit Commit' ($out -match "[0-9a-f]{9}: Grenze/Ausnahme steigt 500 -> 510" -and $out -match '1 Grenz-Hinweis')
    Write-SandboxFile 'notiz.txt' 'x'; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'notiz')
    $out = Invoke-Guard @('-Report', '-Base', 'HEAD~1', '-Head', 'HEAD')
    Assert 'Report: ohne Regel-Datei = nein' ($LASTEXITCODE -eq 0 -and $out -match 'Regel-Dateien geaendert: nein')
    $null = Invoke-Guard @('-Report', '-Base', 'HEAD~1')
    Assert 'Report ohne -Head: Exit 1' ($LASTEXITCODE -eq 1)

    Write-Host '(2d) Nachschlagedateien mit Regeln: sessions.md und ui.md zaehlen, der Rest von docs/reference nicht'
    foreach ($n in 'sessions', 'ui', 'andere') { Write-SandboxFile "docs/reference/$n.md" "Alter Satz $n.`n" }  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'nachschlagen')
    foreach ($n in 'sessions', 'ui', 'andere') {
        # Je Commit nur diese eine Datei: -Report findet ihn nur, wenn sie auch in den Pfadangaben fuer git log steht.
        Write-SandboxFile "docs/reference/$n.md" "Neuer Satz $n.`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
        Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', $n)
        $out = Invoke-Guard @('-Report', '-Base', 'HEAD~1', '-Head', 'HEAD')
        $ok = if ($n -eq 'andere') { $out -match 'Regel-Dateien geaendert: nein' } else { $out -match 'Regel-Dateien geaendert: ja' -and $out -match "docs/reference/$n\.md \+Neuer Satz" }
        Assert "$n.md: -Report $(if ($n -eq 'andere') { 'nein' } else { 'ja' })" ($LASTEXITCODE -eq 0 -and $ok)
    }

    Write-Host '(3) Umzug einer Inline-Liste in eine JSON-Datei'
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = @('a.x', 'exec >`"`$f`" 2>&1')`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'inline')
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = Get-LintAllowNames 'demo_lint' 'demoAllow'`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    $moveJson = '{"_comment":"c","demoAllow":[{"name":"a.x","reason":"r1"},{"name":"exec >\"$f\" 2>&1","reason":"r2"}],"leer":[]}'
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' $moveJson  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Umzug 1:1 in neue Datei: kein Hinweis' ($LASTEXITCODE -eq 0 -and $out -match 'UMZUG' -and $out -match '2 aus Skript-Code umgezogen' -and $out -cnotmatch '\[HINWEIS\]')
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '\],"leer"', ',{"name":"c.neu","reason":"r3"}],"leer"')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Umzug mit verstecktem neuem Eintrag: Hinweis nennt ihn' ($LASTEXITCODE -eq 0 -and $out -match 'demo_lint_allowlist\.json -> neue-datei' -and $out -match 'nicht aus Skript-Code umgezogen: demoAllow\[name=c\.neu\]')
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' $moveJson  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = @('a.x', 'exec >`"`$f`" 2>&1')`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Neue Datei ohne entfernten Code: Hinweis (kein Umzug)' ($out -match 'HINWEIS.*demo_lint_allowlist\.json -> neue-datei')
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = Get-LintAllowNames 'demo_lint' 'demoAllow'`n`$keep = 1`n`$more = @('d.y')`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'umzug')
    Write-SandboxFile 'scripts/demo_lint.ps1' "`$demoAllow = Get-LintAllowNames 'demo_lint' 'demoAllow'`n`$keep = 1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '"leer":\[\]', '"leer":[{"name":"d.y","reason":"r"}]')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Bestehende Datei, Eintrag aus dem Code umgezogen: kein Hinweis' ($out -match 'UMZUG.*leer\[name=d\.y\]' -and $out -cnotmatch '\[HINWEIS\]')
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '"leer":\[\]', '"leer":[{"name":"d.y","reason":"r"},{"name":"e.z","reason":"r"}]')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Bestehende Datei, Eintrag ohne Code-Gegenstueck: Hinweis' ($out -match 'neuer Eintrag: scripts/build/demo_lint_allowlist\.json -> leer\[name=e\.z\]')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    Write-SandboxFile 'scripts/other_lint.ps1' "`$x = @('e.z')`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'fremd')
    Write-SandboxFile 'scripts/other_lint.ps1' "`$x = @()`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'scripts/build/demo_lint_allowlist.json' ($moveJson -replace '"leer":\[\]', '"leer":[{"name":"e.z","reason":"r"}]')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard
    Assert 'Aus einem fremden Skript entfernt: kein Umzug, Hinweis' ($out -match 'HINWEIS.*leer\[name=e\.z\]')

    Write-Host '(4) -Outgoing: jeder Commit, den das Remote noch nicht kennt, gegen seine Eltern'
    Invoke-SandboxGit @('reset', '-q', '--hard')
    $bare = "$sandbox-remote"
    & git init -q --bare $bare *> $null
    Invoke-SandboxGit @('remote', 'add', 'origin', $bare)
    Write-SandboxFile 'scripts/build/size_budget.json' $budget
    Write-SandboxFile 'CLAUDE.md' $rules
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'stand')
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    function Invoke-Outgoing([string]$Ref) { Invoke-Guard @('-Outgoing', '-Ref', $Ref) }
    # $Cap: Decke von a.ps1; ein Commit auf dem ausgecheckten Branch, Haken gibt es im Wegwerf-Repo keine.
    function Add-CapCommit([int]$Cap, [string]$Msg) {
        Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', ('"lines":' + $Cap))
        Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', $Msg)
    }
    Invoke-SandboxGit @('switch', '-q', '-c', 'o1', 'main')
    Add-CapCommit 970 'heben'
    $out = Invoke-Outgoing 'o1'
    Assert 'Commit hebt an: Exit 0, Hinweis nennt die Anhebung' ($LASTEXITCODE -eq 0 -and $out -match 'HINWEIS.*steigt 900 -> 970')
    $pick = [string](& git -C $sandbox rev-parse o1)
    Invoke-SandboxGit @('switch', '-q', '-c', 'o2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer'); Invoke-SandboxGit @('cherry-pick', $pick)
    $out = Invoke-Outgoing 'o2'; Assert 'cherry-pick der Anhebung: Hinweis' ($out -match 'steigt 900 -> 970')
    Invoke-SandboxGit @('switch', '-q', '-c', 'o4', 'main'); Invoke-SandboxGit @('merge', '-q', '--ff-only', 'o1')
    $out = Invoke-Outgoing 'o4'; Assert 'Fast-Forward der Anhebung: Hinweis' ($out -match 'steigt 900 -> 970')
    Invoke-SandboxGit @('switch', '-q', 'o1'); Add-CapCommit 900 'zurueck'
    $out = Invoke-Outgoing 'o1'; Assert 'Anheben und spaeter zuruecknehmen: Hinweis, weil der Commit oeffentlich wird' ($out -match 'steigt 900 -> 970')

    # Merge ueber beiden Eltern (Aufloesung von Hand) wird gemeldet; was ein Elternteil selbst brachte, nicht noch einmal.
    Invoke-SandboxGit @('switch', '-q', '-c', 'm1', 'main'); Add-CapCommit 850 'senken a'
    Invoke-SandboxGit @('switch', '-q', '-c', 'm2', 'main'); Add-CapCommit 840 'senken b'
    & git -C $sandbox -c user.name=Test -c user.email=test@example.com merge -q m1 *> $null
    Write-SandboxFile 'scripts/build/size_budget.json' ($budget -replace '"lines":900', '"lines":890')
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'evil')
    $out = Invoke-Outgoing 'm2'; Assert 'Merge ueber beiden Eltern: Hinweis' ($LASTEXITCODE -eq 0 -and $out -match '-> 890')
    Invoke-SandboxGit @('switch', '-q', '-c', 'm3', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer2')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'sauber', 'm1')
    $out = Invoke-Outgoing 'm3'; Assert 'sauberer Merge einer Senkung: kein Hinweis' ($LASTEXITCODE -eq 0 -and $out -cnotmatch '\[HINWEIS\]')

    # Ein Merge, der die Verschaerfung der anderen Seite verwirft (-s ours oder Aufloesung mit der alten Seite), ist eine Lockerung.
    Invoke-SandboxGit @('switch', '-q', '-c', 't1', 'main')
    Write-SandboxFile 'CLAUDE.md' ($rules + "4. Vierte Regel.`n"); Add-CapCommit 800 'senken und Regel dazu'
    Invoke-SandboxGit @('switch', '-q', '-c', 't2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer4')
    Invoke-SandboxGit @('merge', '-q', '-s', 'ours', '-m', 'ours', 't1')
    $out = Invoke-Outgoing 't2'
    Assert 'Merge verwirft neue Regel und gesenkte Decke der anderen Seite: Hinweis nennt beides' ($out -match 'Vierte Regel' -and $out -match 'steigt 800 -> 900')

    # Neue Ausnahmeliste auf einer Seite, zusaetzlicher Eintrag erst im Merge-Commit.
    $list = '{"_comment":"c","allow":[{"file":"x.sql","reason":"r"}]}'
    Invoke-SandboxGit @('switch', '-q', '-c', 'c1', 'main')
    Write-SandboxFile 'scripts/build/neu_allowlist.json' $list  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'liste')
    Invoke-SandboxGit @('switch', '-q', '-c', 'c2', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer5')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 'c1')
    Write-SandboxFile 'scripts/build/neu_allowlist.json' ($list -replace '\]\}$', ',{"file":"evil.sql","reason":"r"}]}')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'Eintrag erst im Merge-Commit, vorgemerkt: Hinweis nennt ihn' ($out -match 'Merge: Grenze/Ausnahme neuer Eintrag.*evil\.sql')
    Invoke-SandboxGit @('commit', '-q', '-m', 'evil-liste')
    $out = Invoke-Outgoing 'c2'; Assert 'Eintrag erst im Merge-Commit, ausgehend: Hinweis nennt ihn' ($out -match 'evil\.sql')

    # Gleiche Zeile im Merge in einer zweiten Datei: gemeldet wird nur die Datei, die keine Seite selbst brachte.
    Invoke-SandboxGit @('switch', '-q', '-c', 's1', 'main')
    Write-SandboxFile '.claude/skills/neu/SKILL.md' "Neue Skill-Zeile.`n"
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'skill-zeile')
    Invoke-SandboxGit @('switch', '-q', '-c', 's3', 'main'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'leer8')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 's1')
    Write-SandboxFile '.claude/skills/zwei/SKILL.md' "Neue Skill-Zeile.`n"
    Invoke-SandboxGit @('add', '.')
    $out = Invoke-Guard; Assert 'gleiche Zeile im Merge in zweiter Datei: nur sie im Merge-Hinweis' ($out -match 'Merge: Regel-Dateien geaendert \(1 Zeile' -and $out -match 'zwei/SKILL\.md \+Neue Skill-Zeile')
    Invoke-SandboxGit @('merge', '--abort')

    # Root-CLAUDE.md geloescht, Decken-Datei geloescht: Hinweis; Vergleich nicht lesbar: nie Exit 0.
    Invoke-SandboxGit @('switch', '-q', '-c', 'x1', 'main'); Invoke-SandboxGit @('rm', '-q', 'CLAUDE.md')
    $out = Invoke-Guard; Assert 'Root-CLAUDE.md geloescht: Hinweis' ($out -match 'CLAUDE\.md -1\. Erste Regel')
    Invoke-SandboxGit @('reset', '-q', '--hard'); Invoke-SandboxGit @('rm', '-q', 'scripts/build/size_budget.json')
    $out = Invoke-Guard; Assert 'Decken-Datei geloescht: Hinweis' ($out -match 'HINWEIS.*size_budget')
    Invoke-SandboxGit @('reset', '-q', '--hard')
    $out = Invoke-Guard @('-Base', 'gibt-es-nicht')
    Assert 'Vergleichsstand nicht lesbar: Exit 1' ($LASTEXITCODE -eq 1 -and $out -match 'FAIL')
    $out = Invoke-Outgoing 'main'; Assert 'nichts ausgehend: kein Hinweis' ($LASTEXITCODE -eq 0 -and $out -cnotmatch '\[HINWEIS\]')
    # Erster Push eines frischen Repos: der Wurzel-Commit hat keinen Elternteil.
    Invoke-SandboxGit @('checkout', '-q', '--orphan', 'wurzel'); Invoke-SandboxGit @('commit', '-q', '-m', 'wurzel')
    $out = Invoke-Outgoing 'wurzel'; Assert 'Wurzel-Commit ausgehend: Exit 0' ($LASTEXITCODE -eq 0 -and $out -notmatch 'nicht lesbar')
    Invoke-SandboxGit @('switch', '-q', 'main')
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
