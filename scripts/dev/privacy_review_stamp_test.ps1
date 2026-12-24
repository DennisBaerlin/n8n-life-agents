#Requires -Version 7.6
# Test des Datenschutz-Stempels fuer Anfrage-Texte: scripts/privacy_review_stamp.ps1 (-Title/-BodyFile) und die Sperre beim Oeffnen
# oder Aendern einer Anfrage in .claude/hooks/dev_cycle_guard.ps1, beide als Kopie in einem Wegwerf-Repo. Kein Substrat, keine
# Kosten, kein Netz, alle Werte erfunden. Den Push-Stempel prueft scripts/dev/privacy_review_hook_test.ps1.
# Der Hook laeuft wie in settings.json ueber guard_gate.sh (scripts/lib/hook_runner.ps1, braucht Git-Bash). HOOK_VIA_GATE=0: direkt.
# Die Urteile (Assert-Verdict) einer Folge ohne Zustandswechsel werten gleichzeitig aus (Invoke-HookCases in hook_runner.ps1).
# Usage:  .\scripts\dev\privacy_review_stamp_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
Clear-GitEnvironment
Set-HookTestContainerEnv
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$id = [guid]::NewGuid().ToString('N').Substring(0, 12)
$sandbox = Join-Path $env:TEMP "privrev_text_$id"
$bare = Join-Path $env:TEMP "privrev_textremote_$id"
New-Item -ItemType Directory -Force $sandbox, $bare | Out-Null
$failed = 0

Initialize-GitSandbox $sandbox
Invoke-SandboxGit @('init', '-q', '--bare', '-b', 'main', $bare)
New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude\hooks'), (Join-Path $sandbox 'scripts') | Out-Null
Copy-HookSet (Join-Path $sandbox '.claude\hooks') @('dev_cycle_guard.ps1')
foreach ($name in 'privacy_lint.ps1', 'owner_fact_lint.ps1', 'privacy_outgoing.ps1', 'privacy_review_stamp.ps1', 'lib\owner_machine.ps1',
    'lib\ui_text_review.ps1', 'lib\lint_allowlist.ps1', 'build\privacy_lint_allowlist.json') {
    $dst = Join-Path $sandbox "scripts\$name"
    New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
    Copy-Item (Join-Path $repo "scripts\$name") $dst
}
Write-SandboxFile '.gitignore' ".local/`n.env`n"
Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
Write-SandboxFile '.local\privacy_denylist.txt' "Zauberwort`n"
Write-SandboxFile 'doc.txt' "eins`n"
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '-m', 'eins')
Invoke-SandboxGit @('remote', 'add', 'origin', $bare)

$hook = Join-Path $sandbox '.claude\hooks\dev_cycle_guard.ps1'
$stampScript = Join-Path $sandbox 'scripts\privacy_review_stamp.ps1'
$stampDir = Join-Path $sandbox '.local\privacy_review_stamps'
$title = 'feat: beispiel aendern'
$body = Join-Path $sandbox '.local\body.md'
Write-SandboxFile '.local\body.md' "Erste Zeile.`nZweite Zeile.`n"
Write-SandboxFile '.local\other.md' "Ganz anderer Text.`n"
Write-SandboxFile '.local\word.md' "Ein Zauberwort.`n"

function Assert-True([string]$Name, [bool]$Ok) {
    Complete-Verdicts
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:failed++ }
}
function Invoke-Stamp([string[]]$ScriptArgs) {
    Complete-Verdicts
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $stampScript @ScriptArgs *> $null; return $LASTEXITCODE
}
function Reset-Stamps { Complete-Verdicts; if (Test-Path $stampDir) { Remove-Item $stampDir -Recurse -Force } }
function Get-StampCount { @(Get-ChildItem $stampDir -Filter '*.json' -ErrorAction SilentlyContinue).Count }
function Write-Section([string]$Text) { Complete-Verdicts; Write-Host $Text }
# Ergebnis des Hooks nach Grund, damit kein Fall aus dem falschen Grund gruen wird. Ein Urteil ist ein reiner Hook-Aufruf (Befehl ->
# Urteil, der Hook liest nur): Assert-Verdict merkt den Fall vor, Complete-Verdicts wertet die Folge gleichzeitig aus (Invoke-HookCases)
# und gibt sie in der Reihenfolge des Vormerkens aus. Jede Anweisung, die Stempel, Dateien oder den Hook aendert, ruft vorher
# Complete-Verdicts (die Helfer oben tun es selbst), sonst saehe ein vorgemerkter Fall den neuen Zustand.
$VerdictRun = {
    param($c, $ctx)
    $payload = @{ tool_name = $c.Tool; tool_input = @{ command = $c.Command }; cwd = $ctx.Sandbox } | ConvertTo-Json -Compress -Depth 5
    $out = [string](Invoke-HookProcess -Hook $ctx.Hook -Payload $payload -Tool $c.Tool -WorkingDirectory $ctx.Sandbox)
    if ($out -notmatch '"permissionDecision":"deny"') { return 'allow' }
    if ($out -match 'ANFRAGE OHNE PRUEFSTEMPEL') { return 'stamp' }
    if ($out -match 'ANFRAGE NICHT ABLESBAR') { return 'form' }
    if ($out -match 'PERSOENLICHE DATEN') { return 'lint' }
    return 'other'
}
$script:queue = [System.Collections.Generic.List[hashtable]]::new()
function Complete-Verdicts {
    if (-not $script:queue.Count) { return }
    $cases = @($script:queue); $script:queue.Clear()
    $got = @(Invoke-HookCases -Cases $cases -Run $VerdictRun -Context @{ Hook = $hook; Sandbox = $sandbox })
    for ($i = 0; $i -lt $cases.Count; $i++) {
        if ($got[$i] -eq $cases[$i].Expected) { Write-Host "  [PASS] $($cases[$i].Name)" }
        else { Write-Host "  [FAIL] $($cases[$i].Name) (erwartet $($cases[$i].Expected), got $($got[$i]))" -ForegroundColor Red; $script:failed++ }
    }
}
function Assert-Verdict([string]$Name, [string]$Expected, [string]$Command, [string]$Tool = 'PowerShell') {
    $script:queue.Add(@{ Name = $Name; Expected = $Expected; Command = $Command; Tool = $Tool })
}
$create = "gh pr create --base main --head feat/a --title '$title' --body-file .local/body.md"

Write-Section 'Stempel-Skript:'
Reset-Stamps
Assert-True 'ohne Stempel: -Check Exit 1'        ((Invoke-Stamp @('-Check', '-Title', $title, '-BodyFile', $body)) -eq 1)
Assert-True 'Stempel: Exit 0'                    ((Invoke-Stamp @('-Title', $title, '-BodyFile', $body)) -eq 0)
Assert-True 'mit Stempel: -Check Exit 0'         ((Invoke-Stamp @('-Check', '-Title', $title, '-BodyFile', $body)) -eq 0)
Assert-True 'anderer Titel: -Check Exit 1'       ((Invoke-Stamp @('-Check', '-Title', "$title!", '-BodyFile', $body)) -eq 1)
Assert-True 'anderer Text: -Check Exit 1'        ((Invoke-Stamp @('-Check', '-Title', $title, '-BodyFile', (Join-Path $sandbox '.local\other.md'))) -eq 1)
Assert-True 'nur Titel: -Check Exit 1'           ((Invoke-Stamp @('-Check', '-Title', $title)) -eq 1)
Assert-True 'nur Text: -Check Exit 1'            ((Invoke-Stamp @('-Check', '-BodyFile', $body)) -eq 1)
$file = @(Get-ChildItem $stampDir -Filter '*.json')
$json = [System.IO.File]::ReadAllText($file[0].FullName, $u8) | ConvertFrom-Json
Assert-True 'ein Stempel, Name text-<hash>'      ($file.Count -eq 1 -and $file[0].Name -match '^text-[0-9a-f]{64}\.json$')
Assert-True 'Stempel enthaelt keinen Text'       ((@($json.PSObject.Properties.Name | Sort-Object) -join ',') -eq 'hash,kind,reviewed_at')
Reset-Stamps
Assert-True 'Wort-Filter rot: Exit 1'            ((Invoke-Stamp @('-Title', $title, '-BodyFile', (Join-Path $sandbox '.local\word.md'))) -eq 1)
Assert-True 'Wort im Titel: Exit 1'              ((Invoke-Stamp @('-Title', 'Zauberwort', '-BodyFile', $body)) -eq 1)
Assert-True 'Wort-Filter rot: kein Stempel'      ((Get-StampCount) -eq 0)
Assert-True 'fehlende Datei: Exit 2'             ((Invoke-Stamp @('-Title', $title, '-BodyFile', (Join-Path $sandbox 'gibtsnicht.md'))) -eq 2)
Assert-True '-Check ohne Titel und Text: Exit 2' ((Invoke-Stamp @('-Check')) -eq 2)
$review = Join-Path $sandbox '.local\review.txt'
Assert-True '-OutFile: Exit 0'                   ((Invoke-Stamp @('-Title', $title, '-BodyFile', $body, '-OutFile', $review)) -eq 0)
$seen = if (Test-Path $review) { [System.IO.File]::ReadAllText($review, $u8) } else { '' }
Assert-True 'Pruef-Text nennt Titel und Text'    ($seen.Contains($title) -and $seen.Contains('Zweite Zeile.'))
Assert-True '-OutFile setzt keinen Stempel'      ((Get-StampCount) -eq 0)

Write-Section 'Anfrage oeffnen:'
Reset-Stamps
Assert-Verdict 'ohne Stempel gesperrt'           'stamp' $create
Assert-Verdict 'ohne Stempel, Bash'              'stamp' $create 'Bash'
Assert-Verdict 'Alias new'                       'stamp' "gh pr new --title '$title' --body-file .local/body.md"
Assert-Verdict 'Bash-Variable davor'             'stamp' "GH_TOKEN=x gh pr create --title '$title' --body-file .local/body.md" 'Bash'
Assert-Verdict 'gh.exe mit Pfad'                 'stamp' "& 'C:\tools\gh.exe' pr create --title '$title' --body-file .local/body.md"
Assert-Verdict '-R zwischen gh und pr'           'stamp' "gh -R o/r pr create --title '$title' --body-file .local/body.md"
$null = Invoke-Stamp @('-Title', $title, '-BodyFile', $body)
Assert-Verdict 'mit Stempel frei'                'allow' $create
Assert-Verdict 'mit Stempel frei, Bash'          'allow' $create 'Bash'
Assert-Verdict 'Kurz-Schalter -t -F frei'        'allow' "gh pr create -t '$title' -F .local/body.md"
Assert-Verdict '--title= und --body-file= frei'  'allow' "gh pr create --title='$title' --body-file=.local/body.md"
Assert-Verdict 'Titel in doppelten Zeichen frei' 'allow' "gh pr create --title `"$title`" --body-file .local/body.md"
Assert-Verdict 'Bash-Zeilenumbruch frei'         'allow' "gh pr create \`n  --title '$title' \`n  --body-file .local/body.md" 'Bash'
# Die feste Form steht im Skill /merge und wird woertlich von dort gelesen: sperrt sie, steht jede Anfrage. --draft gehoert dazu: ohne bittet GitHub den Owner schon vor den Checks (CODEOWNERS).
$doc = [System.IO.File]::ReadAllText((Join-Path $repo '.claude\skills\merge\SKILL.md'), $u8)
$fixedForm = [regex]::Match($doc, "(?m)^(.*gh pr create --draft --base main --head <zweig> --title '<titel>'.*)$").Groups[1].Value.Trim()
Assert-True 'feste Form in /merge gefunden' ($fixedForm.Contains("'<titel>'") -and $fixedForm.Contains('<datei>'))
function Get-FormCommand([string]$TitleArg, [string]$FileArg) { $fixedForm.Replace('<zweig>', 'feat/a').Replace("'<titel>'", $TitleArg).Replace('<datei>', $FileArg) }
Assert-Verdict 'feste Form frei'                'allow' (Get-FormCommand "'$title'" '.local/body.md')
Assert-Verdict 'feste Form, voller Pfad frei'    'allow' (Get-FormCommand "`"$title`"" "'$body'")
Assert-Verdict 'feste Form, anderer Titel'       'stamp' (Get-FormCommand "'anders'" '.local/body.md')
Assert-Verdict 'anderer Titel gesperrt'          'stamp' "gh pr create --title 'anders' --body-file .local/body.md"
Assert-Verdict 'anderer Text gesperrt'           'stamp' "gh pr create --title '$title' --body-file .local/other.md"
Complete-Verdicts
Write-SandboxFile '.local\body.md' "Erste Zeile.`nGeaendert.`n"
Assert-Verdict 'geaenderte Datei gesperrt'       'stamp' $create
Complete-Verdicts
Write-SandboxFile '.local\body.md' "Erste Zeile.`nZweite Zeile.`n"

Write-Section 'Nicht sicher ablesbar:'
Assert-Verdict 'ohne Titel'                      'form' 'gh pr create --body-file .local/body.md'
Assert-Verdict 'ohne Text'                       'form' "gh pr create --title '$title'"
Assert-Verdict '--fill'                          'form' 'gh pr create --fill'
Assert-Verdict '--body im Befehl'                'form' "gh pr create --title '$title' --body 'kurz'"
Assert-Verdict '-b im Befehl'                    'form' "gh pr create -t '$title' -b 'kurz'"
Assert-Verdict 'Titel aus Variable'              'form' 'gh pr create --title $t --body-file .local/body.md'
Assert-Verdict 'Titel mit Einsetzung'            'form' 'gh pr create --title "a $t" --body-file .local/body.md'
Assert-Verdict 'Titel mit Backslash'             'form' 'gh pr create --title "a \"b\"" --body-file .local/body.md' 'Bash'
Assert-Verdict 'Titel mit doppeltem Apostroph'   'form' "gh pr create --title 'it''s' --body-file .local/body.md"
Assert-Verdict 'Titel doppelt'                   'form' "$create --title 'anders'"
Assert-Verdict 'zusammengezogene Kurz-Schalter'  'form' "gh pr create -dt '$title' -F .local/body.md"
Assert-Verdict 'angehaengter Titel'              'form' "gh pr create -t'$title' -F .local/body.md"
Assert-Verdict 'angehaengte Datei zaehlt'        'stamp' "gh pr create --title '$title' -F.local/other.md" 'Bash'
Assert-Verdict 'Datei vorher geaendert'          'form' "Set-Content .local/body.md 'x'; $create"
Assert-Verdict 'Befehl nicht zerlegbar'          'form' "if true; then gh pr create --title '$title' --body-file .local/body.md; fi" 'Bash'
Assert-Verdict 'Ausgabe in Bash-Variable'        'form' "url=`$(gh pr create --title '$title' --body-file .local/body.md)" 'Bash'
Assert-Verdict 'Ausgabe in Anfuehrungszeichen'   'form' "url=`"`$(gh pr create --fill)`"" 'Bash'
Assert-Verdict 'Ausgabe in PS-Variable frei'     'allow' "`$url=`$(gh pr create --title '$title' --body-file .local/body.md)"
Assert-Verdict 'Heredoc-Text ist kein Aufruf'    'allow' "git commit -m `"`$(cat <<'EOF'`ngh pr create braucht jetzt einen Stempel.`nEOF`n)`"" 'Bash'
Assert-Verdict 'Verzeichniswechsel, relativ'     'form' "Set-Location .local; $create"
Assert-Verdict 'Verzeichniswechsel, voll frei'   'allow' "cd .local; gh pr create --title '$title' --body-file '$body'"
Assert-Verdict 'Datei-Variable wird beschrieben' 'form' "`$f = '.local/body.md'; Set-Content `$f 'x'; gh pr create --title '$title' --body-file `$f"
Assert-Verdict '--help frei'                     'allow' 'gh pr create --help'

Write-Section 'Nur die klare Form:'
$null = Invoke-Stamp @('-Title', $title, '-BodyFile', $body)
$tail = "--title '$title' --body-file"
Assert-Verdict 'Bash-Ausgabe mit Variable davor' 'form' 'url=$(GH_TOKEN=x gh pr create --fill)' 'Bash'
Assert-Verdict 'Bash-Ausgabe mit Befehl davor'   'form' 'url=$(cd . && gh pr create --fill)' 'Bash'
Assert-Verdict 'Nennung ohne Anfuehrungszeichen' 'form' 'echo gh pr create'
Assert-Verdict 'Datei als Variable gesperrt'     'form' "`$f = '.local/body.md'; gh pr create $tail `$f"
Assert-Verdict 'Datei-Variable danach neu'       'form' "`$f = '.local/body.md'; gh pr edit 5 --body-file `$f; `$f = '.local/other.md'"
Assert-Verdict 'Nummer aus Variable'             'form' 'gh pr edit $n --add-label bug'
Assert-Verdict 'Zweig aus Variable'              'form' "gh pr create --head `$b $tail .local/body.md"
Assert-Verdict 'Argumente per Splat'             'form' 'gh pr edit 5 @a'
Assert-Verdict 'Argumente per Bash-Array'        'form' 'gh pr edit 5 "${args[@]}"' 'Bash'
Assert-Verdict 'Unterausdruck als Argument'      'form' 'gh pr edit 5 $(Get-Date)'
Assert-Verdict 'Zitat mit Bash-Umleitung frei'   'allow' 'grep -c "gh pr create" < .local/body.md' 'Bash'
Assert-Verdict 'Nennung im Kommentar'            'form' 'gh pr view 5 # gh pr create'
Assert-Verdict 'Komma-Liste ohne Zeichen'        'form' 'gh pr edit 5 --add-label bug,docs'
Assert-Verdict 'Komma-Liste zitiert frei'        'allow' "gh pr edit 5 --add-label 'bug,docs'"
Assert-Verdict 'Rest hinter --%'                 'form' 'gh pr edit 5 --% --title x'
Assert-Verdict 'Verb in Anfuehrungszeichen'      'form' 'gh pr "create" --fill'
Assert-Verdict 'Backtick in doppelten Zeichen'   'form' 'echo "`gh pr create --fill`"' 'Bash'
Assert-Verdict 'Meldung nennt die feste Form'    'form' 'gh pr create --fill'
Assert-Verdict 'mehrzeiliges --body='            'form' "gh pr edit 5 --body='eins`nzwei'"
Assert-Verdict 'mehrzeiliges --title='           'stamp' "gh pr edit 5 --title='eins`nzwei'"
Assert-Verdict 'Schalter in Anfuehrungszeichen'  'form' "gh pr edit 5 '--body' 'kurz'"
Assert-Verdict 'Schalter in doppelten Zeichen'   'form' 'gh pr edit 5 "--title=x"'
Assert-Verdict 'Titel aus zwei Stuecken, Bash'   'form' "gh pr create --title '$title'`" mehr`" --body-file .local/body.md" 'Bash'
Assert-Verdict 'Titel mit Bash-Apostroph'        'form' "gh pr create --title '$title'\''x' --body-file .local/body.md" 'Bash'
Assert-Verdict 'Muster als Wert, Bash'           'form' 'gh pr edit 5 --add-label *' 'Bash'
Assert-Verdict 'Heredoc ohne Zeichen fuehrt aus' 'form' "cat <<EOF`n`$(gh pr create --fill)`nEOF" 'Bash'
Assert-Verdict 'Windows-Pfad nackt, PowerShell'  'allow' "gh pr create --title '$title' --body-file .local\body.md"
Assert-Verdict 'Windows-Pfad nackt, Bash'        'form' "gh pr create --title '$title' --body-file .local\body.md" 'Bash'
Assert-Verdict 'Bash-Apostroph verschiebt Zitat' 'form' "echo 'the users'\'' ' && gh pr create --fill" 'Bash'
Assert-Verdict 'Backslash-Zeichen als Zitat'     'form' 'echo \"; gh pr create --fill; echo \"' 'Bash'
Assert-Verdict 'typografische Zeichen, Bash'     'form' "echo don$([char]0x2019)t; gh pr create --fill; echo it$([char]0x2019)s" 'Bash'
Assert-Verdict 'Heredoc-Apostroph, kein Zitat'   'form' "cat <<EOF`ndon't`nEOF`ngh pr create --fill`necho it's" 'Bash'
Assert-Verdict 'Zitat ohne Maskierung, Bash frei' 'allow' 'echo "gh pr create"' 'Bash'
$denied = [string](Invoke-HookProcess -Hook $hook -Payload (@{ tool_name = 'PowerShell'; tool_input = @{ command = 'gh pr create --fill' }; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 5) -Tool 'PowerShell' -WorkingDirectory $sandbox)
Assert-True 'Meldung: Befehl der festen Form'    ($denied.Contains('gh pr create --draft --base main --head'))

Write-Section 'Anfrage aendern:'
Reset-Stamps
Assert-Verdict 'Titel und Text ohne Stempel'     'stamp' "gh pr edit 5 --title '$title' --body-file .local/body.md"
Assert-Verdict 'nur Titel ohne Stempel'          'stamp' "gh pr edit 5 --title '$title'"
Assert-Verdict 'nur Text ohne Stempel'           'stamp' 'gh pr edit 5 --body-file .local/body.md'
Assert-Verdict '--body beim Aendern'             'form' "gh pr edit 5 --body 'kurz'"
Assert-Verdict 'ohne Titel und Text frei'        'allow' 'gh pr edit 5 --add-label bug --add-reviewer jemand'
Assert-Verdict 'Basis -B ist kein Text'          'allow' 'gh pr edit 5 -B main'
$null = Invoke-Stamp @('-Title', $title)
Assert-Verdict 'nur Titel mit Stempel frei'      'allow' "gh pr edit 5 --title '$title'"
Assert-Verdict 'Text dazu braucht eigenen'       'stamp' "gh pr edit 5 --title '$title' --body-file .local/body.md"
$null = Invoke-Stamp @('-BodyFile', $body)
Assert-Verdict 'nur Text mit Stempel frei'       'allow' 'gh pr edit https://github.com/o/r/pull/5 --body-file .local/body.md'
$null = Invoke-Stamp @('-Title', $title, '-BodyFile', $body)
Assert-Verdict 'Titel und Text mit Stempel frei' 'allow' "gh pr edit 5 --title '$title' --body-file .local/body.md"
Assert-Verdict 'neuer Titel braucht neuen'       'stamp' "gh pr edit 5 --title 'neu'"
Assert-Verdict 'Lesen daneben: ohne Stempel'     'stamp' "gh pr view 5; gh pr edit 5 --title 'neu'"

Write-Section 'Wort-Filter bleibt davor:'
Assert-Verdict 'Wort im Text'                    'lint' "gh pr create --title '$title' --body-file .local/word.md"
Assert-Verdict 'Wort im Titel neben Lesebefehl'  'lint' "gh pr view 5; gh pr edit 5 --title 'Zauberwort'"
Assert-Verdict 'Wort in gh api neben Lesebefehl' 'lint' 'gh pr view 5; gh api repos/o/r/issues -f title=Zauberwort'
Assert-Verdict 'Wort in Datei neben gh api'      'lint' 'gh pr view 5; gh api repos/o/r/pulls/5; gh issue comment 5 --body-file .local/word.md'
Assert-Verdict 'Wort in -F neben gh api'         'lint' 'gh api repos/o/r/pulls/5; gh issue comment 5 -F .local/word.md'
Assert-Verdict 'gh api -F neben Kommentar frei'  'allow' 'gh api repos/o/r/issues -F title=x; gh issue comment 5 --body-file .local/other.md'
# Ein Datei-Argument als Ausdruck ist nicht lesbar und bleibt gesperrt.
Assert-Verdict 'Datei als Ausdruck gesperrt'     'other' "gh issue comment 5 --body-file (Join-Path .local 'word.md')"

Write-Section 'Kein Aufruf:'
Assert-Verdict 'Befehl nur zitiert'              'allow' "Write-Output 'gh pr create --fill'"
Assert-Verdict 'Liste lesen'                     'allow' 'gh pr list'
Assert-Verdict 'Kommentar am Issue'              'allow' 'gh issue comment 5 --body-file .local/other.md'

Write-Section 'Nur auf der Owner-Maschine:'
Reset-Stamps
$list = Join-Path $sandbox '.local\privacy_denylist.txt'
Remove-Item $list, (Join-Path $sandbox '.env')
Assert-Verdict 'Mitwirkende ohne Stempel frei'   'allow' $create
Assert-Verdict 'Mitwirkende: keine Form-Pflicht' 'allow' 'gh pr create --fill'
Complete-Verdicts
Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
Write-SandboxFile '.local\privacy_denylist.txt' "Zauberwort`n"

Write-Section 'Text-Stempel und Push-Stempel bleiben getrennt:'
Reset-Stamps
$null = Invoke-Stamp @('-Title', $title, '-BodyFile', $body)
& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sandbox 'scripts\privacy_outgoing.ps1') -Check *> $null
Assert-True 'Text-Stempel deckt keinen Push'     ($LASTEXITCODE -eq 1)
Reset-Stamps
Assert-True 'Push-Stempel gesetzt'               ((Invoke-Stamp @()) -eq 0 -and (Get-StampCount) -gt 0)
& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sandbox 'scripts\privacy_outgoing.ps1') -Check *> $null
Assert-True 'mit Push-Stempel bleibt Push frei'  ($LASTEXITCODE -eq 0)
Assert-Verdict 'Push-Stempel deckt keine Anfrage' 'stamp' $create

Write-Section 'Fail-closed:'
$null = Invoke-Stamp @('-Title', $title, '-BodyFile', $body)
Move-Item $stampScript "$stampScript.weg"
Assert-Verdict 'Stempel-Skript fehlt: gesperrt'  'stamp' $create
Complete-Verdicts
Move-Item "$stampScript.weg" $stampScript

Complete-Verdicts
Remove-Item $sandbox, $bare -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "privacy_review_stamp_test: $failed Fehler."
exit $failed
