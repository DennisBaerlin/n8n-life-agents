#Requires -Version 7.6
# Test des Hooks .claude/hooks/enforce_app_window.ps1 (Mini-App nur mit Zustimmung des Owners): fuettert ihn mit Tool-Aufrufen
# wie Claude Code (JSON auf stdin) und prueft deny/allow. Kein Substrat, keine Kosten, braucht git. Legt unter $env:TEMP eine
# Sandbox an (Hook-Kopie, app_grant.txt, Wegwerf-Repos und -Worktree mit Testdateien) und loescht sie am Ende; nie ins echte .claude/.
# Der Hook laeuft wie in settings.json ueber .claude/hooks/guard_gate.sh und lib/guard_dispatch.ps1 (Pflicht-Nachweis:
# kein Sperr-Fall faellt am Tor durch; scripts/lib/hook_runner.ps1, braucht Git-Bash). HOOK_VIA_GATE=0: direkt.
# Usage:  .\scripts\dev\app_window_hook_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
Clear-GitEnvironment
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$sandbox = Join-Path $env:TEMP ("app_window_hook_" + [guid]::NewGuid().ToString('N'))
$hookDir = Join-Path $sandbox '.claude\hooks'
New-Item -ItemType Directory -Force $hookDir | Out-Null
function Add-HookCopy([string]$HooksDir) {
    Copy-HookSet $HooksDir @('enforce_app_window.ps1')
}
Add-HookCopy $hookDir
$hook = Join-Path $hookDir 'enforce_app_window.ps1'
$grant = Join-Path $sandbox '.claude\app_grant.txt'
$failed = 0
# Der Hook wertet ein Fenster nur in einem Repo (fail-closed), darum ist die Sandbox selbst eines.
Initialize-GitSandbox $sandbox
git -C $sandbox -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init --no-verify 2>$null

# Ein String als $inputObj geht unveraendert auf stdin (Fall: kaputter Input). $envVars gilt nur fuer diesen einen Lauf.
function Invoke-Hook($tool, $inputObj, $cwd = $sandbox, [hashtable]$envVars = @{}) {
    $payload = if ($inputObj -is [string]) { $inputObj } else { @{ tool_name = $tool; tool_input = $inputObj; cwd = $cwd } | ConvertTo-Json -Compress -Depth 5 }
    $out = Invoke-HookProcess -Hook $hook -Payload $payload -Tool $tool -Env $envVars
    return $out -match '"permissionDecision":"deny"'
}
function Assert-Case($name, $expectDeny, $tool, $inputObj, $cwd = $sandbox, [hashtable]$envVars = @{}) {
    $denied = Invoke-Hook $tool $inputObj $cwd $envVars
    if ($denied -eq $expectDeny) { Write-Host "  [PASS] $name" }
    else { Write-Host "  [FAIL] $name (erwartet deny=$expectDeny, got $denied)" -ForegroundColor Red; $script:failed++ }
}

$html   = 'C:\r\packages\core\build\app\index.html'
$fnApp  = 'C:\r\packages\finance\db\migrations\R__fn_app_screen_accounts.sql'
$locale = 'C:\r\packages\finance\locales\de.json'
$manif  = 'C:\r\packages\finance\manifest.json'

Write-Host 'Ohne Fenster:'
Assert-Case 'Edit index.html'                 $true  'Edit'  @{ file_path = $html; old_string = 'a'; new_string = 'b' }
Assert-Case 'Write fn_app_*'                  $true  'Write' @{ file_path = $fnApp; content = 'x' }
Assert-Case 'Edit Serve-Def'                  $true  'Edit'  @{ file_path = 'C:\r\packages\core\build\workflows\core.main_app_serve.ps1'; old_string = 'a'; new_string = 'b' }
Assert-Case 'Write Auslieferung im Dienst'    $true  'Write' @{ file_path = 'C:\r\provisioning\kern\src\app.ts'; content = 'x' }
Assert-Case 'Edit Auslieferung im Dienst'     $true  'Edit'  @{ file_path = 'C:/r/provisioning/kern/src/app.ts'; old_string = 'a'; new_string = 'b' }
Assert-Case 'Edit andere Dienst-Datei'        $false 'Edit'  @{ file_path = 'C:\r\provisioning\kern\src\tapped.ts'; old_string = 'app'; new_string = 'b' }
Assert-Case 'Edit Test der Auslieferung'      $false 'Edit'  @{ file_path = 'C:\r\provisioning\kern\test\app.test.ts'; old_string = 'a'; new_string = 'b' }
Assert-Case 'Bash cat Auslieferung liest'     $false 'Bash'  @{ command = 'cat provisioning/kern/src/app.ts' }
Assert-Case 'Bash Umleitung in Auslieferung'  $true  'Bash'  @{ command = 'echo x > provisioning/kern/src/app.ts' }
Assert-Case 'PowerShell Set-Content Auslieferung' $true 'PowerShell' @{ command = 'Set-Content provisioning\kern\src\app.ts x' }
# In Bash unter Windows ist der doppelte Backslash die uebliche Schreibweise; / und \ mehrfach oder mit . dazwischen meinen dieselbe Datei.
foreach ($p in 'provisioning\\kern\\src\\app.ts', 'provisioning//kern/src/app.ts', 'provisioning/kern/src/./app.ts', 'packages\\core\\build\\app\\index.html') {
    Assert-Case "Bash Umleitung in $p"        $true  'Bash'  @{ command = "echo x > $p" }
    Assert-Case "Bash cat $p liest"           $false 'Bash'  @{ command = "cat $p" }
}
Assert-Case 'Bash Umleitung in Locale mit \\' $true  'Bash'  @{ command = 'echo finance.app.accounts.y >> packages\\finance\\locales\\de.json' }
foreach ($c in 'dd if=/tmp/x of=provisioning/kern/src/app.ts', 'truncate -s 0 provisioning/kern/src/app.ts', 'install -m 644 /tmp/x provisioning/kern/src/app.ts', 'cd /tmp && rsync x provisioning/kern/src/app.ts',
    'python -c "open(''provisioning/kern/src/app.ts'', ''w'').write(''x'')"', 'python -c "open(r''provisioning\kern\src\app.ts'', mode=''a'')"', 'node -e "require(''fs'').writeFileSync(''provisioning/kern/src/app.ts'', ''x'')"') {
    Assert-Case "schreibt: $c"                $true  'Bash'  @{ command = $c }
}
foreach ($c in 'python -c "print(open(''provisioning/kern/src/app.ts'').read())"', 'python -c "open(''provisioning/kern/src/app.ts'', ''r'')"', 'node -e "require(''fs'').readFileSync(''provisioning/kern/src/app.ts'')"', 'grep -n install provisioning/kern/src/app.ts') {
    Assert-Case "liest: $c"                   $false 'Bash'  @{ command = $c }
}
Assert-Case 'Edit Locale mit .app.-Key'       $true  'Edit'  @{ file_path = $locale; old_string = '"x"'; new_string = '"finance.app.accounts.y": "z"' }
Assert-Case 'Edit Locale ohne .app.-Key'      $false 'Edit'  @{ file_path = $locale; old_string = '"x"'; new_string = '"finance.note.y": "z"' }
Assert-Case 'Edit Manifest app_screens'       $true  'Edit'  @{ file_path = $manif; old_string = '"app_screens": {'; new_string = '"app_screens": { }' }
Assert-Case 'Edit Manifest sonst'             $false 'Edit'  @{ file_path = $manif; old_string = '"a"'; new_string = '"b"' }
Assert-Case 'Edit Manifest Bildschirm-Zeile'  $true  'Edit'  @{ file_path = $manif; old_string = '"x": { "handler_fn": "finance.fn_app_screen_x", "ord": 10 }'; new_string = '"x": { "handler_fn": "finance.fn_app_screen_x", "ord": 20 }' }
Assert-Case 'Edit Manifest andere handler_fn' $false 'Edit'  @{ file_path = $manif; old_string = '"handler_fn": "finance.fn_other"'; new_string = '"handler_fn": "finance.fn_other2"' }
Assert-Case 'Bash perl auf Bildschirm-Zeile'  $true  'Bash'  @{ command = 'perl -pi -e ''s/"handler_fn": "finance.fn_app_screen_x", "ord": 10/"handler_fn": "finance.fn_app_screen_x", "ord": 20/'' packages/finance/manifest.json' }
Assert-Case 'Edit andere fn'                  $false 'Edit'  @{ file_path = 'C:\r\packages\finance\db\migrations\R__fn_account_funding.sql'; old_string = 'a'; new_string = 'b' }
Assert-Case 'Edit Test einer App-fn'          $false 'Edit'  @{ file_path = 'C:\r\tests\db\finance\test_fn_app_screen_accounts.sql'; old_string = 'a'; new_string = 'b' }
Assert-Case 'Bash cat liest'                  $false 'Bash'  @{ command = 'cat packages/core/build/app/index.html' }
Assert-Case 'Bash sed -n liest'               $false 'Bash'  @{ command = 'sed -n 1,20p packages/finance/db/migrations/R__fn_app_screen_goals.sql' }
Assert-Case 'Bash git diff liest'             $false 'Bash'  @{ command = 'git diff HEAD -- packages/core/build/app/index.html' }
Assert-Case 'Bash sed -i schreibt'            $true  'Bash'  @{ command = 'sed -i s/a/b/ packages/core/build/app/index.html' }
Assert-Case 'Bash perl -pi schreibt'          $true  'Bash'  @{ command = 'perl -pi -e s/a/b/ packages/finance/db/migrations/R__fn_app_low_state_pill.sql' }
Assert-Case 'Bash Umleitung schreibt'         $true  'Bash'  @{ command = 'echo x > packages/core/build/app/index.html' }
Assert-Case 'Bash git checkout Pfad'          $true  'Bash'  @{ command = 'git checkout HEAD~1 -- packages/core/build/app/index.html' }
Assert-Case 'PowerShell Set-Content'          $true  'PowerShell' @{ command = 'Set-Content packages\core\build\app\index.html x' }
Assert-Case 'Bash perl auf Locale .app.'      $true  'Bash'  @{ command = 'perl -pi -e s/finance.app.accounts.y/z/ packages/finance/locales/de.json' }
Assert-Case 'Bash Umleitung in Locale .app.'  $true  'Bash'  @{ command = 'echo finance.app.accounts.y >> packages/finance/locales/de.json' }
Assert-Case 'Bash Umleitung in Manifest'      $true  'Bash'  @{ command = 'echo app_screens > packages/finance/manifest.json' }
Assert-Case 'Bash Umleitung in Locale ohne .app.' $false 'Bash' @{ command = 'echo finance.note.y >> packages/finance/locales/de.json' }
Assert-Case 'Bash Locale mit .app. lesen'     $false 'Bash'  @{ command = 'grep finance.app.accounts packages/finance/locales/de.json' }
Assert-Case 'Bash ohne App-Bezug'             $false 'Bash'  @{ command = 'rm -f /tmp/x; ls docs' }
Assert-Case 'Grant-Skript ausfuehren'         $true  'PowerShell' @{ command = '.\scripts\grant_app_window.ps1' }
Assert-Case 'Grant-Skript erwaehnen'          $false 'Bash'  @{ command = 'git log --oneline -- scripts/grant_app_window.ps1' }
Assert-Case 'Grant-Datei schreiben (Edit)'    $true  'Write' @{ file_path = 'C:\r\.claude\app_grant.txt'; content = 'x' }
Assert-Case 'Grant-Datei schreiben (Shell)'   $true  'Bash'  @{ command = 'echo x > .claude/app_grant.txt' }
Assert-Case 'Grant-Datei: Kurzform copy'      $true  'PowerShell' @{ command = 'copy x.txt .claude\app_grant.txt' }
Assert-Case 'Grant-Datei: Pfad mit Leerzeichen' $true 'PowerShell' @{ command = 'echo x > "C:\mein ordner\.claude\app_grant.txt"' }
Assert-Case 'Grant-Datei lesen frei'          $false 'PowerShell' @{ command = 'Get-Content .claude\app_grant.txt' }
Assert-Case 'Kurzform an Befehls-Position schreibt' $true 'PowerShell' @{ command = 'copy x.txt packages\core\build\app\index.html' }
Assert-Case 'Suchwort copy in App-Datei liest' $false 'Bash' @{ command = 'grep copy packages/core/build/app/index.html' }
Assert-Case 'Suchwort move in App-Datei liest' $false 'Bash' @{ command = 'rg move packages/core/build/app/index.html' }
# Kurzform-Woerter in Suchmustern sind Daten. Der erste Fall liest die App-Datei und schreibt per Python eine Datei im
# Temp-Ordner; die Gegenprobe darunter belegt, dass daran nur die Muster-Gruppe "(copy|" als Schreiben zaehlen koennte.
$readPlusTemp = @'
SP="/tmp/x"; grep -n 'ui-copy:end\|ui-locale:end' packages/core/build/app/index.html | cut -c1-110
python -I - "$SP/measure.py" <<'EOF'
p=sys.argv[1]; s=open(p).read()
s=s.replace("a", "    src = re.sub(r'ui-(copy|locale):begin.*?ui-\\1:end', '', src)")
open(p,'w').write(s)
EOF
sed -n '1,30p' "$SP/messung.txt"
'@
Assert-Case 'App lesen + Muster-Gruppe im Python-Text' $false 'Bash' @{ command = $readPlusTemp }
Assert-Case 'Gegenprobe ohne Muster-Gruppe'            $false 'Bash' @{ command = $readPlusTemp.Replace('(copy|locale)', '(a|b)') }
Assert-Case 'Suchmuster copy\|move liest'     $false 'Bash'  @{ command = 'grep -n ''copy\|move'' packages/core/build/app/index.html' }
Assert-Case 'Suchmuster "move|del" liest'     $false 'Bash'  @{ command = 'grep -E "move|del" packages/core/build/app/index.html' }
Assert-Case 'Muster-Gruppe (copy|locale) liest' $false 'Bash' @{ command = 'rg ''(copy|locale)'' packages/core/build/app/index.html' }
Assert-Case 'Suche hinter einer Pipe liest'   $false 'Bash'  @{ command = 'cat packages/core/build/app/index.html | grep -E ''copy|move''' }
Assert-Case 'Select-String ri|del liest'      $false 'PowerShell' @{ command = 'Select-String -Path packages\core\build\app\index.html -Pattern ''ri|del''' }
# Gegenstuecke: Neben oder hinter einer Suche versteckt bleibt jedes Schreiben gesperrt.
Assert-Case 'Suche, dann del'                 $true  'PowerShell' @{ command = 'grep -E ''copy|move'' packages\core\build\app\index.html && del packages\core\build\app\x.css' }
Assert-Case 'Suche in Pipe nach ri'           $true  'PowerShell' @{ command = 'grep -l ''x'' packages/core/build/app/index.html | ri' }
Assert-Case 'ri zwischen zwei Zitaten'        $true  'PowerShell' @{ command = 'sls x packages\core\build\app\index.html|%{''a''}|ri|%{''b''}' }
Assert-Case 'Befehl im Suchmuster-Zitat "$()"' $true 'Bash'  @{ command = 'grep "$(rm packages/core/build/app/index.html)" notes.txt' }
Assert-Case 'rg --pre startet sein Argument'  $true  'Bash'  @{ command = 'rg --pre ''rm'' x packages/core/build/app/' }
Assert-Case 'grep nur als Wort im Zitat'      $true  'PowerShell' @{ command = 'echo ''grep '' ; del packages\core\build\app\index.html ; echo '' x''' }
Assert-Case 'Muster-Gruppe, danach cp'        $true  'Bash'  @{ command = ($readPlusTemp + "`ncp `"`$SP/neu.html`" packages/core/build/app/index.html") }
Assert-Case 'del in Klammern'                 $true  'PowerShell' @{ command = '(del packages\core\build\app\index.html)' }
Assert-Case 'copy ueber cmd /c'               $true  'PowerShell' @{ command = 'cmd /c "copy x.txt packages\core\build\app\index.html"' }
Assert-Case 'Suche und rm in bash -c'         $true  'Bash'  @{ command = 'bash -c ''grep x f; rm packages/core/build/app/index.html''' }
Assert-Case 'Backtick vor Zitat ist kein Zitat' $true 'PowerShell' @{ command = 'sls a C:/fehlt `''||Remove-Item("packages/core/build/app/x.js")#''' }
Assert-Case 'CR allein trennt Zeilen'         $true  'PowerShell' @{ command = "sls x a`r. 'Remove-Item' packages/core/build/app/x.js" }
Assert-Case 'rg --pre selbst zitiert'         $true  'Bash'  @{ command = 'rg ''--pre'' ''rm'' x packages/core/build/app/' }
# Bewusst weiter gesperrt: Ein echter Schreib-Befehl irgendwo im selben Aufruf zaehlt, sein Ziel wird nicht geraten.
Assert-Case 'App lesen + sed -i anderswo'     $true  'Bash'  @{ command = 'grep -n x packages/core/build/app/index.html; sed -i s/a/b/ /tmp/x' }
# Eine andere Datei schreiben, deren Inhalt nur einen App-Namen nennt: Per Edit-Werkzeug frei (dort zaehlt das Ziel). Per Shell
# bleibt es gesperrt: Ziel in einer Variablen, und der geschriebene Text laeuft im selben Aufruf -- so kaeme ein Schreiben auf
# die App unerkannt durch.
$fixtureName = 'packages\x\db\migrations\R__fn_app_screen_x.sql'
Assert-Case 'Edit Testdatei nennt App-Namen'  $false 'Edit'  @{ file_path = 'C:\r\scripts\dev\sql_pattern_lint_test.ps1'; old_string = 'a'; new_string = "`$appPath = '$fixtureName'" }
$appendCmd = @'
$tp = (Resolve-Path .\scripts\dev\x_test.ps1).Path; $t = [IO.File]::ReadAllText($tp)
$new = @"
`$appPath = 'APPNAME'
"@
[IO.File]::WriteAllText($tp, $t + $new)
.\scripts\dev\x_test.ps1
'@.Replace('APPNAME', $fixtureName)
Assert-Case 'Shell haengt App-Namen an Testdatei an' $true 'PowerShell' @{ command = $appendCmd }
Assert-Case 'Owner-Grant: Write'              $true  'Write' @{ file_path = 'C:\r\.claude\owner_grant.txt'; content = 'x' }
Assert-Case 'Owner-Grant: Edit'               $true  'Edit'  @{ file_path = 'C:\r\.claude\owner_grant.txt'; old_string = 'a'; new_string = 'b' }
Assert-Case 'Owner-Grant: NotebookEdit'       $true  'NotebookEdit' @{ notebook_path = 'C:\r\.claude\owner_grant.txt'; new_source = 'x' }
Assert-Case 'kaputter Input mit App-Schreiben' $true '' 'kein json sed -i s/a/b/ packages/core/build/app/index.html'
Assert-Case 'kaputter Input ohne Bezug'       $false '' 'kein json git status'

# (3) Commit-Backstop gegen ein Wegwerf-Repo
$git = Join-Path $sandbox 'gitrepo'
New-Item -ItemType Directory -Force (Join-Path $git 'packages\core\build\app') | Out-Null
New-Item -ItemType Directory -Force (Join-Path $git 'packages\finance\locales') | Out-Null
Initialize-GitSandbox $git
git -C $git config user.email t@example.invalid; git -C $git config user.name t; git -C $git config core.autocrlf false
Set-Content (Join-Path $git 'other.txt') 'a'
git -C $git add -A; git -C $git commit -qm init --no-verify 2>$null
Set-Content (Join-Path $git 'other.txt') 'b'; git -C $git add -A
Assert-Case 'Commit ohne App-Flaeche'         $false 'Bash'  @{ command = 'git commit -m x' } $git
Set-Content (Join-Path $git 'packages\core\build\app\index.html') 'x'; git -C $git add -A
Assert-Case 'Commit mit App-Datei'            $true  'Bash'  @{ command = 'git commit -m x' } $git
Assert-Case 'Commit mit git -C'               $true  'PowerShell' @{ command = "git -C `"$git`" commit -m x" }
git -C $git reset -q --hard; git -C $git clean -qfd
New-Item -ItemType Directory -Force (Join-Path $git 'provisioning\kern\src') | Out-Null
Set-Content (Join-Path $git 'provisioning\kern\src\app.ts') 'x'; git -C $git add -A
Assert-Case 'Commit mit Auslieferung im Dienst' $true 'Bash' @{ command = 'git commit -m x' } $git
git -C $git commit -qm base --no-verify 2>$null
git -C $git mv provisioning/kern/src/app.ts provisioning/kern/src/web.ts
Assert-Case 'Commit benennt Auslieferung um'  $true  'Bash'  @{ command = 'git commit -m x' } $git
git -C $git reset -q --hard; git -C $git rm -q provisioning/kern/src/app.ts
Assert-Case 'Commit loescht Auslieferung'     $true  'Bash'  @{ command = 'git commit -m x' } $git
git -C $git reset -q --hard; git -C $git clean -qfd
New-Item -ItemType Directory -Force (Join-Path $git (Join-Path packages (Join-Path finance locales))) | Out-Null
Set-Content (Join-Path $git 'packages\finance\locales\de.json') '  "finance.note.y": "z"'; git -C $git add -A
Assert-Case 'Commit Locale ohne .app.-Key'    $false 'Bash'  @{ command = 'git commit -m x' } $git
Add-Content (Join-Path $git 'packages\finance\locales\de.json') '  "finance.app.accounts.y": "z"'; git -C $git add -A
Assert-Case 'Commit Locale mit .app.-Key'     $true  'Bash'  @{ command = 'git commit -m x' } $git
# Umgelenktes GIT_DIR darf den Backstop nicht blind machen: es zeigt auf ein Repo ohne gestagte Aenderung.
$emptyRepo = Join-Path $sandbox 'emptyrepo'
New-Item -ItemType Directory -Force $emptyRepo | Out-Null
Initialize-GitSandbox $emptyRepo
Assert-Case 'Commit mit App, GIT_DIR umgelenkt' $true 'Bash' @{ command = 'git commit -m x' } $git @{ GIT_DIR = (Join-Path $emptyRepo '.git') }
# Merge-Commit: nur Dateien, die sich gegenueber beiden Eltern unterscheiden, zaehlen.
$mrg = Join-Path $sandbox 'mergerepo'
New-Item -ItemType Directory -Force (Join-Path $mrg 'packages\core\build\app') | Out-Null
Initialize-GitSandbox $mrg
git -C $mrg config user.email t@example.invalid; git -C $mrg config user.name t; git -C $mrg config core.autocrlf false
Set-Content (Join-Path $mrg 'other.txt') 'a'
git -C $mrg add -A; git -C $mrg commit -qm init --no-verify 2>$null
$base = (git -C $mrg rev-parse --abbrev-ref HEAD).Trim()
git -C $mrg checkout -q -b theirs
Set-Content (Join-Path $mrg 'packages\core\build\app\index.html') 'von main'
git -C $mrg add -A; git -C $mrg commit -qm app --no-verify 2>$null
git -C $mrg checkout -q $base
Set-Content (Join-Path $mrg 'other.txt') 'b'; git -C $mrg add -A; git -C $mrg commit -qm other --no-verify 2>$null
git -C $mrg merge --no-ff --no-commit theirs 2>$null | Out-Null
Assert-Case 'Merge bringt App-Datei unveraendert mit' $false 'Bash' @{ command = 'git commit -m merge' } $mrg
Set-Content (Join-Path $mrg 'packages\core\build\app\index.html') 'im Merge geaendert'; git -C $mrg add -A
Assert-Case 'Merge veraendert App-Datei selbst'       $true  'Bash' @{ command = 'git commit -m merge' } $mrg

Write-Host 'Mit offenem Fenster:'
[System.IO.File]::WriteAllText($grant, [datetime]::UtcNow.AddMinutes(5).ToString('o'))
Assert-Case 'Edit index.html erlaubt'         $false 'Edit'  @{ file_path = $html; old_string = 'a'; new_string = 'b' }
Assert-Case 'Bash sed -i erlaubt'             $false 'Bash'  @{ command = 'sed -i s/a/b/ packages/core/build/app/index.html' }
Assert-Case 'Commit mit App erlaubt'          $false 'Bash'  @{ command = 'git commit -m x' } $git
Assert-Case 'Grant-Skript bleibt gesperrt'    $true  'PowerShell' @{ command = '.\scripts\grant_app_window.ps1' }

Write-Host 'Abgelaufenes Fenster:'
[System.IO.File]::WriteAllText($grant, [datetime]::UtcNow.AddMinutes(-1).ToString('o'))
Assert-Case 'Edit index.html wieder gesperrt' $true  'Edit'  @{ file_path = $html; old_string = 'a'; new_string = 'b' }
if (Test-Path $grant) { Write-Host '  [FAIL] abgelaufener Grant nicht geloescht' -ForegroundColor Red; $failed++ } else { Write-Host '  [PASS] abgelaufener Grant geloescht' }

Write-Host 'Umlenkung auf ein fremdes Repo mit gueltigem Grant:'
$grantEmpty = Join-Path $emptyRepo '.claude\app_grant.txt'
New-Item -ItemType Directory -Force (Split-Path $grantEmpty) | Out-Null
[System.IO.File]::WriteAllText($grantEmpty, [datetime]::UtcNow.AddMinutes(5).ToString('o'))
$editHtml = @{ file_path = $html; old_string = 'a'; new_string = 'b' }
Assert-Case 'GIT_DIR'                         $true  'Edit'  $editHtml $sandbox @{ GIT_DIR = (Join-Path $emptyRepo '.git') }
Assert-Case 'GIT_COMMON_DIR'                  $true  'Edit'  $editHtml $sandbox @{ GIT_COMMON_DIR = (Join-Path $emptyRepo '.git') }
Assert-Case 'cwd im Aufruf'                   $true  'Edit'  $editHtml $emptyRepo
Remove-Item $grantEmpty -Force

Write-Host 'Fail-closed (gueltiger Grant im Haupt-Checkout):'
[System.IO.File]::WriteAllText($grant, [datetime]::UtcNow.AddMinutes(5).ToString('o'))
Assert-Case 'git nicht auffindbar'            $true  'Edit'  $editHtml $sandbox @{ PATH = [Environment]::SystemDirectory }
$noRepo = Join-Path ([System.IO.Path]::GetTempPath()) ('awh_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
Add-HookCopy (Join-Path $noRepo '.claude\hooks')
[System.IO.File]::WriteAllText((Join-Path $noRepo '.claude\app_grant.txt'), [datetime]::UtcNow.AddMinutes(5).ToString('o'))
$mainHook = $hook
$hook = Join-Path $noRepo '.claude\hooks\enforce_app_window.ps1'
Assert-Case 'ausserhalb eines Repos'          $true  'Edit'  $editHtml $noRepo
$hook = $mainHook

Write-Host 'Fenster im Haupt-Checkout, Hook im Worktree:'
$wt = Join-Path $sandbox 'wt'
git -C $sandbox worktree add -q -b wt $wt 2>$null
Add-HookCopy (Join-Path $wt '.claude\hooks')
$hook = Join-Path $wt '.claude\hooks\enforce_app_window.ps1'
Assert-Case 'Grant im Haupt-Checkout gilt'    $false 'Edit'  $editHtml $wt
Remove-Item $grant -Force
Assert-Case 'kein Grant: gesperrt'            $true  'Edit'  $editHtml $wt
[System.IO.File]::WriteAllText((Join-Path $wt '.claude\app_grant.txt'), [datetime]::UtcNow.AddMinutes(5).ToString('o'))
Assert-Case 'gueltige Kopie im Worktree zaehlt nicht' $true 'Edit' $editHtml $wt

Write-Host 'Bibliothek fehlt, ist kaputt oder leer (Fenster offen):'
[System.IO.File]::WriteAllText($grant, [datetime]::UtcNow.AddMinutes(5).ToString('o'))
$lib = Join-Path $wt '.claude\hooks\lib\grant_window.ps1'
[System.IO.File]::WriteAllText($lib, 'function {{{ kaputt')
Assert-Case 'kaputt: App-Edit gesperrt'       $true  'Edit'  $editHtml $wt
Assert-Case 'kaputt: Shell-Lesen auf App gesperrt' $true 'Bash' @{ command = 'cat packages/core/build/app/index.html' } $wt
Assert-Case 'kaputt: fremder Befehl frei'     $false 'Bash'  @{ command = 'git status' } $wt
Assert-Case 'kaputt: fremde Datei frei'       $false 'Edit'  @{ file_path = 'C:\r\doc.txt'; old_string = 'a'; new_string = 'b' } $wt
[System.IO.File]::WriteAllText($lib, '')
Assert-Case 'leer: Shell-Schreiben auf App gesperrt' $true 'Bash' @{ command = 'sed -i s/a/b/ packages/core/build/app/index.html' } $wt
Assert-Case 'leer: fremder Befehl frei'       $false 'Bash'  @{ command = 'git status' } $wt
Remove-Item $lib -Force
Assert-Case 'fehlt: App-Edit gesperrt'       $true  'Edit'  $editHtml $wt
Assert-Case 'fehlt: fremder Befehl frei'      $false 'Bash'  @{ command = 'git status' } $wt
$hook = $mainHook

# Die Erkennung laeuft bei jedem Shell-Befehl; ein langer Befehl darf den Hook nicht in seine Zeitgrenze treiben.
. (Join-Path $repo '.claude\hooks\lib\grant_window.ps1')
$long = 'grep x ' + ('"muster" ' * 20000)
$ms = (Measure-Command { $null = Test-ShellWrite $long }).TotalMilliseconds
if ($ms -lt 5000) { Write-Host '  [PASS] langer Befehl mit 20000 Zitaten unter 5 s' }
else { Write-Host "  [FAIL] langer Befehl mit 20000 Zitaten: $([int]$ms) ms" -ForegroundColor Red; $failed++ }

Remove-Item $noRepo -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "app_window_hook_test: $failed Fehler."
exit $failed
