#Requires -Version 7.6
# PreToolUse-Hook (Bash|PowerShell), Ausgangs-Waechter fuer das oeffentliche Repo:
# (1) schreibende 'gh'-Befehle (pr/issue/release/gist/repo/label/discussion, gh api mit Feldern): der veroeffentlichte
#     Text = Befehlstext (inkl. Heredoc/Inline-Body) + per --body-file/--notes-file/--input/-F bzw. api '=@datei'
#     referenzierte Dateien laeuft durch scripts/privacy_lint.ps1 -TextFile. Treffer -> 'deny' (hart, auch in VS Code).
#     Nicht pruefbar (Datei per $(cat ..)/Get-Content eingelesen, Pfad aus unbekannter Variable, Datei unlesbar,
#     interner Fehler) -> ebenfalls 'deny' (fail-closed) mit Hinweis "Text in Datei, per --body-file uebergeben".
#     Lokale Pfade (Body-Datei, Variablen-Zuweisung mit Pfad) werden vorher aus dem Befehlstext genommen: sie werden
#     nicht veroeffentlicht und traefen sonst die Benutzerpfad-Regel.
#     gh release create verlangt zusaetzlich den Pruefstempel wie (2), wenn der Tag oder Commits noch nicht oeffentlich sind.
# (2) echter 'git push'-Aufruf -> zuerst privacy_lint -Outgoing je Refspec gegen das genannte Remote (ausgehende Commits
#     + neue annotierte Tags; deckt den reinen Tag-Push ab, den prek auslaesst), dann der Pruefstempel der Modell-Pruefung fuer genau
#     dieses Ausgehende (scripts/privacy_outgoing.ps1 -Check, gilt nur auf der Owner-Maschine) -> fehlt etwas = 'deny' (fail-closed).
#     --all/--branches/--mirror nennen die Ziele nicht -> 'deny'; --delete und ':ziel' veroeffentlichen nichts und laufen durch.
#     Sonst keine Entscheidung: ein Hook-'ask' waere in der Desktop-App eine Genehmigung des Owners, und "Review gelaufen"
#     ist kein pruefbarer Zustand; die harten Gates sind die von prek.
#     Test: scripts/dev/privacy_review_hook_test.ps1. Grenze: wirkt nur auf Claude-Sessions; im Terminal greift prek pre-push.
# (3) Release-Tags (v*.*.*): 'git tag v..' (Anlegen; git kennt keinen Hook dafuer) und jeder 'git push', der einen solchen Tag
#     mitnimmt -> scripts/release_pin_guard.ps1 (Pin des master-Images passt zum Release-Baum, ohne Netz). Rot = 'deny'.
#     Branch-Pushes und andere Tags laufen nie hinein. Test: scripts/dev/release_pin_guard_test.ps1.
# (4) 'git push' mit Ziel main -> scripts/main_push_guard.ps1: der Stand braucht gruene GitHub-Laeufe der Workflows, die der
#     Push ausloesen wuerde (Weg: zuerst der Integrations-Branch). Rot oder nicht pruefbar = 'deny'. Test: scripts/dev/main_push_guard_test.ps1.
# (5) Shell-Befehl oder Edit/Write/NotebookEdit, der einen Stempel-Ordner ($stampDirs) nennt -> 'deny' (nur ueber sein Skript);
#     laeuft dafuer auch im edit-Modus des Verteilers. Test: scripts/dev/privacy_review_hook_test.ps1.
# (6) echter 'git push' ohne N8NTEST_CONTAINER, N8NTEST_PORT, DBTEST_CONTAINER, DBTEST_PG_PORT (im Befehl gesetzt oder geerbt)
#     -> 'deny'. Test: scripts/dev/privacy_review_hook_test.ps1.
# (7) echter 'git push' -> scripts/ratchet_guard.ps1 -Outgoing je Ziel: prek sieht bei mehreren Zielen nur das erste. Rot = 'deny'.
#     Test: scripts/dev/privacy_review_hook_test.ps1.
# (8) 'gh pr create/new' und 'gh pr edit' mit Titel oder Text -> Stempel des Datenschutz-Lesers fuer genau diese Angaben
#     (scripts/privacy_review_stamp.ps1 -Check, gilt nur auf der Owner-Maschine). Frei ist nur die klare Form: jede Nennung
#     ausserhalb eines Zitats ist ein lesbarer Aufruf, jedes Argument woertlich, Text per --body-file; alles andere = 'deny',
#     auch ein Befehl, der 'gh pr create' nur erwaehnt. Feste Grenze statt einer Liste gefaehrlicher Formen.
#     Sieht nur, dass das Stempel-Skript fuer diesen Text lief, nicht ob der Leser lief.
#     Test: scripts/dev/privacy_review_stamp_test.ps1.
# Kein jq -> native ConvertFrom-Json. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
param([string]$HookInput)   # vom Verteiler lib/guard_dispatch.ps1; direkt gestartet: stdin
$ErrorActionPreference = 'Stop'
$raw = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [Console]::In.ReadToEnd() }
$j = $null
try { $j = $raw | ConvertFrom-Json } catch { }
$cmd = ''
if ($j.tool_input -and $j.tool_input.command) { $cmd = [string]$j.tool_input.command }
function Out-Decision($decision, $reason) {
  $out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = $decision; permissionDecisionReason = $reason } } | ConvertTo-Json -Compress -Depth 5
  Write-Output $out
  exit 0
}
# (5) Pruefstempel: die Push-Pruefung (privacy_outgoing.ps1 -Check, beide Schichten) vertraut der Stempel-Datei; fuer den
# Datenschutz-Stempel zaehlt allein, dass .local/privacy_review_stamps/<hash>.json existiert. Ein Shell-Befehl oder Edit/Write,
# der einen Stempel-Ordner nennt, koennte ihn ohne Pruefung anlegen: immer deny, auch Lesen (niemand braucht die Ordner direkt;
# Pruefung und Stempel-Skripte nennen sie nicht im Befehl).
# Ohne lesbares JSON zaehlt der rohe Text.
$stampProbe = if (-not $j) { [string]$raw }
              elseif ([string]$j.tool_name -in @('Edit', 'Write', 'NotebookEdit')) { [string]$j.tool_input.file_path + ' ' + [string]$j.tool_input.notebook_path }
              else { $cmd }
# Stempel-Ordner und das eine Skript, das je Ordner schreibt. Gesucht wird der Wortstamm (<name>_review_), damit auch ein Glob
# (privacy_review_stamp*) oder ein zusammengesetzter Name ('privacy_review_' + ...) faellt; frei sind nur die Skripte selbst.
$stampDirs = [ordered]@{ privacy_review_stamps = 'scripts/privacy_review_stamp.ps1'; ui_text_review_stamps = 'scripts/ui_text_review_stamp.ps1'; preview_review_stamps = 'scripts/preview_review_stamp.ps1' }
# Frei: die Skriptnamen (auch ohne Endung, etwa in einer Commit-Message), nicht aber stamps oder stamp mit Platzhalter.
$stampFree = '(?:stamp(?:\.ps1|_test\.ps1|\b(?![s*?\[]))|hook_test\.ps1)'
$stampDeny = { param($d, $hint) Out-Decision 'deny' "PRUEFSTEMPEL NUR UEBER SEIN SKRIPT: .local/$d schreibt nur $($stampDirs[$d]) nach der Pruefung; geprueft wird er mit $(if ($d -like 'preview_*') { '.claude/hooks/enforce_preview_review.ps1' } else { 'scripts/privacy_outgoing.ps1 -Check (Anfrage-Text: scripts/privacy_review_stamp.ps1 -Check)' }). Den Ordner nicht per Shell oder Datei-Werkzeug anfassen, nicht umgehen.$hint" }
foreach ($d in $stampDirs.Keys) {
  $stem = ($d -split '_review_')[0] + '_review_'
  if ($stampProbe -match ('(?i)' + [regex]::Escape($stem) + '(?!' + $stampFree + ')')) { & $stampDeny $d }
}
# Schreiben nach .local mit einem Ziel, das der Text nicht ausschreibt: Platzhalter, zusammengesetzt ($ + ( `) oder Windows-
# Kurzname (PRIVAC~1). Geprueft wird das Ziel-Wort selbst bzw. ein Join-Path auf .local, nicht der ganze Befehl (fast jeder
# PowerShell-Befehl traegt irgendwo ein $). Datei-Werkzeuge schreiben immer.
$isFileTool = $j -and ([string]$j.tool_name -in @('Edit', 'Write', 'NotebookEdit'))
if ($stampProbe -match '(?i)(\S*[*?\[$+`]\S*\.local[\\/]|\.local[\\/]\S*[*?\[$+`~])' -or $stampProbe -match '(?i)Join-Path[^;|\n]*\.local[^;|\n]*[$(+]') {
  $writes = $true
  if (-not $isFileTool) { try { . (Join-Path $PSScriptRoot 'lib\grant_window.ps1'); $writes = (Test-ShellWrite $stampProbe) -or ($stampProbe -match '>') } catch { } }
  if ($writes) { & $stampDeny 'privacy_review_stamps' ' Meint der Befehl einen anderen Ordner unter .local: das Ziel ausschreiben (ohne Variable, Platzhalter oder Kurzname).' }
}
if (-not $j) { exit 0 }
$lint = Join-Path $PSScriptRoot '..\..\scripts\privacy_lint.ps1'
$outgoing = Join-Path $PSScriptRoot '..\..\scripts\privacy_outgoing.ps1'
$pinGuard = Join-Path $PSScriptRoot '..\..\scripts\release_pin_guard.ps1'
# Release-Pin pruefen; '' = frei, sonst der Grund. Jeder andere Ausgang sperrt (fail-closed).
function Get-PinProblem([string[]]$ExtraArgs = @()) {
  if (-not (Test-Path -LiteralPath $pinGuard)) { return '[FAIL] scripts/release_pin_guard.ps1 fehlt' }
  $res = @(& pwsh (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $pinGuard) + $ExtraArgs))
  if ($LASTEXITCODE -eq 0) { return '' }
  $why = (@($res | Where-Object { $_ -match '\[FAIL\]' } | ForEach-Object { $_.Trim() }) -join '; ')
  if ($why) { return $why }
  return "[FAIL] Release-Pin nicht pruefbar (Exit $LASTEXITCODE)"
}
$mainGuard = Join-Path $PSScriptRoot '..\..\scripts\main_push_guard.ps1'
# GitHub-Laeufe fuer einen main-Push laut PRE_COMMIT_*-Umgebung; '' = frei oder kein main-Push. Jeder andere Ausgang sperrt.
function Get-MainPushProblem {
  if (-not (Test-Path -LiteralPath $mainGuard)) { return '[FAIL] scripts/main_push_guard.ps1 fehlt' }
  $res = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $mainGuard)
  if ($LASTEXITCODE -eq 0) { return '' }
  $why = Get-FailLines $res
  if ($why) { return $why }
  return "[FAIL] GitHub-Laeufe nicht pruefbar (Exit $LASTEXITCODE)"
}
$ratchetGuard = Join-Path $PSScriptRoot '..\..\scripts\ratchet_guard.ps1'
# Angehobene Grenzen im Ausgehenden dieses Ziels (PRE_COMMIT_*-Umgebung): prek prueft bei mehreren Zielen nur das erste.
function Get-RatchetProblem {
  if (-not (Test-Path -LiteralPath $ratchetGuard)) { return '[FAIL] scripts/ratchet_guard.ps1 fehlt' }
  $res = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $ratchetGuard -Outgoing)
  if ($LASTEXITCODE -eq 0) { return '' }
  $why = Get-FailLines $res
  if ($why) { return $why }
  return "[FAIL] Grenzen nicht pruefbar (Exit $LASTEXITCODE)"
}
$pinDeny = 'RELEASE-TAG GESPERRT (master-Image-Pin, Ablauf docs/reference/provisioning.md *Docker-Verbund*): {0}. Nicht umgehen.'
function Get-FailLines($res) { (@($res | Where-Object { $_ -match '\[FAIL\]' } | ForEach-Object { $_.Trim() }) -join '; ') }
# Pruefstempel fuer das Ausgehende laut PRE_COMMIT_*-Umgebung. Liefert '' = frei, sonst den Grund. Jeder andere Ausgang sperrt.
function Get-StampProblem([string[]]$ExtraArgs = @()) {
  if (-not (Test-Path -LiteralPath $outgoing)) { return '[FAIL] scripts/privacy_outgoing.ps1 fehlt' }
  $res = @(& pwsh (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $outgoing, '-Check') + $ExtraArgs))
  if ($LASTEXITCODE -eq 0) { return '' }
  $why = Get-FailLines $res
  if ($why) { return $why }
  return "[FAIL] Pruefstempel nicht pruefbar (Exit $LASTEXITCODE)"
}
$unverifiable = 'OEFFENTLICHER TEXT NICHT PRUEFBAR ({0}). Den Text in eine Datei schreiben und per --body-file/--notes-file mit literalem Pfad uebergeben (bzw. gh api -F feld=@datei).'
$tok = '("[^"]*"|''[^'']*''|[^\s;&|]+)'
# Regexe nur aus '..'-Strings: in "..." wuerde PowerShell '$?' als Variable einsetzen.
$assign = '(?:^|[;&|\s])\$?([A-Za-z_]\w*)\s*=\s*'
$base = if ($j.cwd) { [string]$j.cwd } else { (Get-Location).Path }
# Variablen-Zuweisungen (PowerShell $p = '..', Bash p=..) fuer Pfad-Argumente.
function Get-ShellVars([string]$Command) {
  $vars = @{}
  foreach ($m in [regex]::Matches($Command, $assign + $tok)) { $vars[$m.Groups[1].Value] = $m.Groups[2].Value.Trim('"', "'") }
  return $vars
}
# Text-Datei eines gh-Befehls: Variable, ~ und Git-Bash-Pfad aufloesen. Liefert @{ Path } oder @{ Why }.
function Resolve-TextFile([string]$Arg, [hashtable]$Vars) {
  # Unquotiert kann die schliessende Klammer eines '$(gh .. --body-file x.md)' mitgefangen sein.
  $f = if ($Arg -match '^["'']') { $Arg.Trim('"', "'") } else { $Arg.TrimEnd(')') }
  if ($f -match '^\$\{?(\w+)\}?$' -and $Vars.ContainsKey($Matches[1])) { $f = $Vars[$Matches[1]] }
  if ($f -eq '-' -or $f -match '\$') { return @{ Why = "Pfad '$f' nicht aufloesbar" } }
  if ($f -match '^~[\\/]') { $f = Join-Path $HOME $f.Substring(2) }
  elseif ($f -match '^/([A-Za-z])/(.*)$') { $f = $Matches[1] + ':\' + $Matches[2] }   # Bash-Pfad /c/Users/.. -> C:\Users\..
  $rooted = [System.IO.Path]::IsPathRooted($f)
  $path = if ($rooted) { $f } else { Join-Path $base $f }
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @{ Why = "Datei '$f' nicht lesbar" } }
  return @{ Path = $path; Rooted = $rooted }
}

$isGh = $cmd -match '\bgh\s+(pr|issue|release|gist|repo|label|discussion|api)\b'
$ghRead = ($cmd -match '\bgh\s+(pr|issue|release|gist|repo|label)\s+(view|list|diff|status|checks|download|checkout|clone|watch)\b') -or
          ($cmd -match '\bgh\s+api\b' -and $cmd -notmatch '\s(-f|-F|--field|--raw-field|--input)[\s=]')
# Ein Lesebefehl im selben Aufruf befreit einen schreibenden nicht.
$ghWrite = ($cmd -match '\bgh\s+(pr|issue|release|gist|repo|label|discussion)\s+(create|new|edit|comment|review|close|reopen|merge|upload)\b') -or
           ($cmd -match '\bgh\s+api\b' -and $cmd -match '\s(-f|-F|--field|--raw-field|--input)[\s=]')
if ($isGh -and (-not $ghRead -or $ghWrite)) {
  try {
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $isApi = $cmd -match '\bgh\s+api\b'
    # Datei in eine Kommando-Substitution eingelesen (Heredoc '$(cat <<' ist inline und damit pruefbar).
    if ($cmd -match '\$\(\s*(cat\s+(?!<<)|<|Get-Content\b|gc\s|type\s)') { Out-Decision 'deny' ($unverifiable -f 'Datei per Kommando-Substitution eingelesen') }
    $vars = Get-ShellVars $cmd
    $fileArg = if ($isApi) { '(?:--input(?:\s+|=)|=@)' + $tok } else { '(?:--body-file|--notes-file|--input|(?<=\s)-F)(?:\s+|=)' + $tok }
    # Neben 'gh api' ein schreibendes gh: beide Formen; '-F name=wert' ist dort ein Feld, keine Datei.
    if ($isApi -and $cmd -match '\bgh\s+(pr|issue|release|gist|repo|label|discussion)\s+(create|new|edit|comment|review|close|reopen|merge|upload)\b') {
      $fileArg = '(?:(?:--input(?:\s+|=)|=@)|(?:--body-file|--notes-file)(?:\s+|=)|(?<=\s)-F(?:\s+|=)(?!["'']?[^\s"'';&|=]+=))' + $tok
    }
    $files = @()
    foreach ($m in [regex]::Matches($cmd, $fileArg)) {
      $r = Resolve-TextFile $m.Groups[1].Value $vars
      if ($r.Why) { Out-Decision 'deny' ($unverifiable -f $r.Why) }
      $files += $r.Path
    }
    # Veroeffentlicht wird der Befehlstext ohne lokale Pfade: Datei-Argumente und Pfad-Zuweisungen entfernen.
    $text = [regex]::Replace($cmd, $fileArg, ' ')
    $text = [regex]::Replace($text, $assign + '("[^"]*[\\/][^"]*"|''[^'']*[\\/][^'']*''|[^\s;&|]*[\\/][^\s;&|]*)', ' ')
    foreach ($p in $files) { $text += "`n" + [System.IO.File]::ReadAllText($p, $u8) }
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
      [System.IO.File]::WriteAllText($tmp, $text, $u8)
      $res = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $lint -TextFile $tmp)
      $code = $LASTEXITCODE
    } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
  } catch {
    Out-Decision 'deny' ($unverifiable -f "Hook-Fehler: $($_.Exception.Message)")
  }
  if ($code -ne 0) {
    Out-Decision 'deny' "PERSOENLICHE DATEN IM OEFFENTLICHEN TEXT (Repo ist public, privacy_lint): $(Get-FailLines $res). Echte Werte entfernen bzw. durch erfundene ersetzen (Zeilen zaehlen ueber Befehlstext + angehaengte Dateien), dann erneut senden."
  }
  $rel = [regex]::Match($cmd, "\bgh\s+release\s+create\s+$tok")
  if ($rel.Success) {
    $relTag = $rel.Groups[1].Value.Trim('"', "'")
    try {
      $relTip = [string](& git rev-parse -q --verify "refs/tags/$relTag^{commit}")
      if (-not $relTip) { $relTip = [string](& git rev-parse -q --verify 'HEAD^{commit}') }
      $env:PRE_COMMIT_TO_REF = $relTip
      $env:PRE_COMMIT_REMOTE_NAME = 'origin'
      $env:PRE_COMMIT_REMOTE_BRANCH = "refs/tags/$relTag"
      $why = Get-StampProblem
    } catch { $why = "[FAIL] Hook-Fehler: $($_.Exception.Message)" }
    if ($why) { Out-Decision 'deny' "RELEASE GESPERRT (Repo ist public): $why. Nicht umgehen." }
  }
}
# (8) Titel und Text einer Anfrage. Gelesen wird mit dem PowerShell-Parser: nur ein echter Aufruf zaehlt, kein Zitat.
$textForm = 'ANFRAGE NICHT ABLESBAR ({0}). Feste Form, jeder Wert woertlich und ohne Variable: gh pr create --base main --head <zweig> --title ''<titel>'' --body-file <datei> (aendern: gh pr edit <nummer> --title ''<titel>'' --body-file <datei>). Die Datei in einem frueheren Aufruf schreiben. Nur erwaehnt: in Anfuehrungszeichen setzen.'
$textStamp = 'ANFRAGE OHNE PRUEFSTEMPEL (Repo ist public): {0}. Skill /privacy-review, Abschnitt Anfrage-Text: Leser laufen lassen, dann in einem eigenen Aufruf .\scripts\privacy_review_stamp.ps1 mit denselben -Title und -BodyFile. Nicht umgehen.'
$stampScript = Join-Path $PSScriptRoot '..\..\scripts\privacy_review_stamp.ps1'
# Argumente hinter jedem 'gh pr create|new|edit' eines Befehls; gh darf hinter Praefixen stehen (Bash X=1 gh ..), -R vor pr.
function Get-PrCalls($Ast) {
  foreach ($c in $Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
    $el = @($c.CommandElements)
    $w = @($el | ForEach-Object { $_.Extent.Text })
    for ($i = 0; $i -lt $w.Count; $i++) {
      if ($w[$i].Trim('"', "'") -notmatch '(^|[\\/])gh(\.exe)?$') { continue }
      $k = $i + 1
      $path = @()
      while ($k -lt $w.Count -and $path.Count -lt 2) {
        if ($w[$k] -cmatch '^(-R|--repo)$') { $k += 2; continue }
        if ($w[$k] -cmatch '^(-R|--repo)=?.') { $k++; continue }
        $path += $w[$k].Trim('"', "'"); $k++
      }
      if ($path.Count -eq 2 -and $path[0] -ceq 'pr' -and $path[1] -cmatch '^(create|new|edit)$') {
        [pscustomobject]@{ Verb = $path[1]; Words = @($w | Select-Object -Skip $k); Gh = $el[$i].Extent; Args = @($el | Select-Object -Skip ($i + 1)) }
        break
      }
    }
  }
}
# Geprueft wird der Text im Befehl, nicht was der Parser daraus macht; nur was Bash und PowerShell gleich lesen: ein Schalter
# ohne Anfuehrungszeichen (Wert nach '=') oder ein Wert ganz in Anfuehrungszeichen (dann nicht mit '-' beginnend) oder ganz
# ohne, jedes Wort durch Leerraum getrennt. Nackte Backslashes sind nur fuer Bash ein Escape.
function Test-PlainArgs($Elements, [bool]$IsBash) {
  $bare = '[^\s''"$`(){}@,;&|<>*?\[%' + $(if ($IsBash) { '\\' }) + ']+'
  $quoted = '''[^'']*''|"(?:[^"$`\\]|\\(?![$`"\\\r\n]))*"'
  $form = '^(?:-{1,2}[A-Za-z][\w-]*=(?:' + $quoted + '|' + $bare + ')|(?![''"]-)(?:' + $quoted + ')|' + $bare + ')$'
  for ($i = 0; $i -lt $Elements.Count; $i++) {
    $e = $Elements[$i].Extent
    if ($e.Text -cnotmatch $form) { return $false }
    # Ausnahme: '-F.datei' trennt der Parser am Punkt; Bash und das Ablesen nehmen beide den Rest als Wert.
    if ($i -gt 0 -and $e.StartOffset -eq $Elements[$i - 1].Extent.EndOffset -and
      -not ($Elements[$i - 1].Extent.Text -cmatch '^-[A-Za-z]$' -and $e.Text -cmatch ('^' + $bare + '$'))) { return $false }
  }
  return $true
}
# Nennungen, die weder Zitat noch zerlegter Aufruf sind. Zitat = die ganze Nennung steht in einem String in
# Anfuehrungszeichen; "$(..)" und Backticks in doppelten Zeichen fuehrt die Shell aus, das zitiert nichts. -NoQuotes: kein
# Zitat befreit, weil Parser und Shell die Grenzen verschieden schneiden koennen.
function Get-LooseMentions($Ast, [string]$Text, [string]$Pattern, $Calls, [switch]$NoQuotes) {
  $quotes = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) |
    Where-Object { [string]$_.StringConstantType -like 'SingleQuoted*' -or ([string]$_.StringConstantType -like 'DoubleQuoted*' -and $_.Extent.Text -notmatch '\$\(|`') } |
    ForEach-Object { $_.Extent })
  if ($NoQuotes) { $quotes = @() }
  foreach ($m in [regex]::Matches($Text, $Pattern, 'IgnoreCase')) {
    if ($quotes | Where-Object { $_.StartOffset -le $m.Index -and $_.EndOffset -ge $m.Index + $m.Length }) { continue }
    if ($Calls | Where-Object { $_.Gh.StartOffset -le $m.Index -and $_.Gh.EndOffset -gt $m.Index }) { continue }
    $m.Value
  }
}
# Titel (woertlich) und Text-Datei eines Aufrufs; Why = nicht sicher ablesbar.
function Read-PrText($Call) {
  $res = @{ Title = $null; File = $null; Why = ''; Help = $false }
  $w = $Call.Words
  for ($i = 0; $i -lt $w.Count; $i++) {
    $flag = $w[$i]; $val = $null
    if ($flag -cmatch '(?s)^(--[\w-]+|-[A-Za-z])=(.*)$') { $flag = $Matches[1]; $val = $Matches[2] }
    if ($flag -cmatch '^(--help|-h)$') { $res.Help = $true; return $res }
    if ($flag -cmatch '^(--body|-b)$') { $res.Why = 'Text steht im Befehl statt in einer Datei'; return $res }
    $key = if ($flag -cmatch '^(--title|-t)$') { 'Title' } elseif ($flag -cmatch '^(--body-file|-F)$') { 'File' } else { '' }
    if (-not $key) {
      if ($w[$i] -cmatch '^-[A-Za-z]*[tbF].' -or $w[$i] -cmatch '^-[A-Za-z]+[tbF]$') { $res.Why = "Kurz-Schalter '$($w[$i])' zusammengezogen"; return $res }
      continue
    }
    if ($null -eq $val) {
      if ($i + 1 -ge $w.Count) { $res.Why = "Wert zu $flag fehlt"; return $res }
      $i++; $val = $w[$i]
    }
    if ($null -ne $res[$key]) { $res.Why = "$flag steht doppelt"; return $res }
    if ($key -eq 'File') { $res.File = $val; continue }
    # Nur Formen, die PowerShell und Bash gleich lesen: keine Einsetzung, kein Escape, kein verdoppeltes Anfuehrungszeichen.
    if ($val -cmatch '^''([^'']*)''$' -or $val -cmatch '^"([^"$`\\]*)"$' -or $val -cmatch '^([^\s''"$`\\(){}@,;&|<>]+)$') { $res.Title = $Matches[1] }
    else { $res.Why = 'Titel ist nicht woertlich'; return $res }
  }
  return $res
}
if ($cmd -match '\bgh\b' -and $cmd -match '\bpr\b') {
  try {
    # Heredoc-Inhalt mit zitierter Marke ist Text, kein Befehl (ohne Zeichen fuehrt die Shell '$(..)' darin aus); die
    # Bash-Fortsetzungszeile ('\' am Zeilenende) kennt der Parser nicht.
    $probe = [regex]::Replace($cmd, '(?s)<<-?\s*([''"])([A-Za-z_]\w*)\1([^\r\n]*)\r?\n.*?\r?\n\s*\2(?!\w)', '$3') -replace '\\\r?\n', ' '
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($probe, [ref]$tokens, [ref]$parseErrors)
    $calls = @(Get-PrCalls $ast)
    $verb = '(?<![\w.-])gh(?:\.exe)?["'']?\s+(?:(?:-R|--repo)(?:\s+|=)\S+\s+)?["'']?pr["'']?\s+(?:(?:-R|--repo)(?:\s+|=)\S+\s+)?["'']?(?:create|new|edit)\b'
    # Etwa Bash 'x=$(gh ..)': der Parser liest ein Wort, der Aufruf darin bliebe unsichtbar.
    # Bash '\"' und '\'' oeffnen keinen String, der PowerShell-Parser sieht das anders; typografische Zeichen sind nur fuer ihn
    # Anfuehrungszeichen; ein Heredoc ohne zitierte Marke bleibt stehen, seine Apostrophe liest nur der Parser als Zitat.
    $blind = [string]$j.tool_name -eq 'Bash' -and $probe -match '\\["'']|[\u2018-\u201E]|(?<!<)<<(?!<)'
    $loose = @(Get-LooseMentions $ast $probe $verb $calls -NoQuotes:$blind)
    # Wie beim Push-Stempel: Beitraege von aussen brauchen keinen Stempel und keine feste Form. Erst bei einem Treffer
    # gefragt, denn die Frage startet git und 'gh pr list' oder 'view' sollen das nicht zahlen.
    if ($calls.Count -gt 0 -or $loose.Count -gt 0) {
      . (Join-Path $PSScriptRoot '..\..\scripts\lib\owner_machine.ps1')
      if (-not (Test-OwnerMachine (Get-MainCheckoutRoot (Join-Path $PSScriptRoot '..\..')))) { $calls = @(); $loose = @() }
    }
    if ($parseErrors.Count -gt 0 -and ($calls.Count -gt 0 -or $loose.Count -gt 0)) { Out-Decision 'deny' ($textForm -f 'Befehl nicht zerlegbar, gh pr einzeln aufrufen') }
    if ($loose.Count -gt 0) { Out-Decision 'deny' ($textForm -f 'gh pr steht im Befehl, ohne als Aufruf lesbar zu sein') }
    $moves = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match '^(cd|chdir|sl|pushd|Set-Location|Push-Location)$' }, $true)).Count
    foreach ($call in $calls) {
      $pr = Read-PrText $call
      if ($pr.Help) { continue }
      if ($pr.Why) { Out-Decision 'deny' ($textForm -f $pr.Why) }
      if (-not (Test-PlainArgs $call.Args ([string]$j.tool_name -eq 'Bash'))) { Out-Decision 'deny' ($textForm -f 'ein Argument ist nicht woertlich') }
      $isEdit = $call.Verb -ceq 'edit'
      if ($isEdit -and $null -eq $pr.Title -and $null -eq $pr.File) { continue }
      if (-not $isEdit -and ($null -eq $pr.Title -or $null -eq $pr.File)) { Out-Decision 'deny' ($textForm -f 'beim Oeffnen braucht es --title und --body-file') }
      $check = @{ Check = $true }
      if ($null -ne $pr.Title) { $check.Title = $pr.Title }
      if ($null -ne $pr.File) {
        $r = Resolve-TextFile $pr.File @{}
        if ($r.Why) { Out-Decision 'deny' ($textForm -f $r.Why) }
        if ($moves -gt 0 -and -not $r.Rooted) { Out-Decision 'deny' ($textForm -f 'relativer Pfad nach Verzeichniswechsel, vollen Pfad nennen') }
        # Der Hook liest die Datei vor dem Befehl: nennt der sie noch einmal, kann er sie bis zum Senden aendern.
        $leaf = '(?<![\w-])' + [regex]::Escape((Split-Path $r.Path -Leaf)) + '(?![\w-])'
        if ([regex]::Matches($cmd, $leaf, 'IgnoreCase').Count -gt 1) { Out-Decision 'deny' ($textForm -f 'die Text-Datei kommt im Befehl mehrfach vor') }
        $check.BodyFile = $r.Path
      }
      if (-not (Test-Path -LiteralPath $stampScript)) { Out-Decision 'deny' ($textStamp -f 'scripts/privacy_review_stamp.ps1 fehlt') }
      & $stampScript @check
      if ($LASTEXITCODE -ne 0) { Out-Decision 'deny' ($textStamp -f 'Fuer genau diesen Titel und Text fehlt der Stempel des Datenschutz-Lesers') }
    }
  } catch {
    Out-Decision 'deny' ($textForm -f "Hook-Fehler: $($_.Exception.Message)")
  }
}
# 'git tag <v..> [stand]' legt einen Release-Tag an (Liste/Loeschen/Pruefen nicht). Werte von -m/-F/-u/--cleanup/--trailer
# sind keine Positionen; kombinierte Kurz-Flags (-am, -sF) nehmen den naechsten Wert, wenn sie auf m/F/u enden.
$tagCalls = [regex]::Matches($cmd, '(?:^|[;&|(]|\r?\n)\s*(?:[A-Za-z_]\w*=\S*\s+)*git(?:\.exe)?(?:\s+(?:-[Cc]\s+(?:"[^"]+"|''[^'']+''|\S+)|--[\w-]+(?:=\S*)?))*\s+tag\b([^;&|\r\n]*)')
foreach ($tc in $tagCalls) {
  $toks = @([regex]::Matches($tc.Groups[1].Value, '"[^"]*"|''[^'']*''|\S+') | ForEach-Object { $_.Value })
  $posT = @(); $skip = $false; $noCreate = $false
  foreach ($t in $toks) {
    if ($skip) { $skip = $false; continue }
    if ($t -match '^(--delete|--list|--verify|-[dlv]|--(no-)?(contains|merged)|--points-at|--sort|--format)(=|$)') { $noCreate = $true; break }
    if ($t -match '^(--message|--file|--local-user|--cleanup|--trailer)$' -or $t -match '^-[A-Za-z]*[mFu]$') { $skip = $true; continue }
    if ($t -match '^-') { continue }
    $posT += $t.Trim('"', "'")
  }
  if ($noCreate -or $posT.Count -lt 1) { continue }
  $pinArgs = @('-Tag', $posT[0]) + $(if ($posT.Count -ge 2) { @('-Commit', $posT[1]) } else { @() })
  try { $why = Get-PinProblem $pinArgs } catch { $why = "[FAIL] Hook-Fehler: $($_.Exception.Message)" }
  if ($why) { Out-Decision 'deny' ($pinDeny -f $why) }
}
# Nur ein echter Aufruf zaehlt: 'git [-C dir] push' am Anfang eines Befehls-Segments (nicht der Text in einem
# Argument, z. B. einer sed-Ersetzung oder Commit-Message). Geprueft wird das tatsaechliche Ziel: Remote + Refspecs
# aus dem Befehl (ohne Refspec: HEAD), mit --tags/--follow-tags zusaetzlich jeder lokale Tag, der dem Remote fehlt.
# Jeder Aufruf des Befehls zaehlt (a; b / a && b), nicht nur der erste.
# Vor 'push' beliebig viele globale Optionen (-C/-c <arg>, --opt[=wert]) und Bash-Env-Praefixe (X=1 git ...): sonst
# liefe ein `git -c credential.helper= push` ungeprueft durch (fail-open).
$pushes = [regex]::Matches($cmd, '(?:^|[;&|(]|\r?\n)\s*(?:[A-Za-z_]\w*=\S*\s+)*git(?:\.exe)?((?:\s+(?:-[Cc]\s+(?:"[^"]+"|''[^'']+''|\S+)|--[\w-]+(?:=\S*)?))*)\s+push\b([^;&|\r\n]*)')
# (6) Der pre-push-Lauf startet Test-Container: ohne eigene Namen und Ports traefe er die geteilten Standard-Container anderer
# Sessions. Jede Variable steht mit Wert im Befehl (PowerShell $env:X = .., Bash X=..; leer zaehlt nicht) oder schon in der
# Umgebung, die der Befehl erbt. Ein reiner Loesch-Push (-d/--delete, nur :ziel) veroeffentlicht nichts und startet nichts.
$publishing = @($pushes | Where-Object {
  $a = @($_.Groups[2].Value.Trim() -split '\s+' | Where-Object { $_ })
  $specs = @($a | Where-Object { $_ -notmatch '^-' } | Select-Object -Skip 1)
  -not (($a | Where-Object { $_ -ceq '-d' -or $_ -match '^--d(e(l(e(te?)?)?)?)?$' }) -or ($specs.Count -gt 0 -and -not ($specs | Where-Object { $_ -notmatch '^:' })))
})
if ($publishing.Count -gt 0) {
  $missing = @('N8NTEST_CONTAINER', 'N8NTEST_PORT', 'DBTEST_CONTAINER', 'DBTEST_PG_PORT' | Where-Object {
    -not [Environment]::GetEnvironmentVariable($_) -and
    $cmd -notmatch ('(?i)\$env:' + $_ + '\s*=\s*(?![''"]{2}|\$null\b)[^\s;]|(?<![\w:$])' + $_ + '=(?![''"]{2})[^\s;]') })
  if ($missing.Count -gt 0) {
    Out-Decision 'deny' "PUSH OHNE EIGENE TEST-CONTAINER: im selben Befehl fehlt $($missing -join ', '). Der pre-push-Lauf traefe sonst die geteilten Standard-Container anderer Sessions. Eigene Werte setzen (PowerShell: `$env:N8NTEST_CONTAINER = '...'; ...; git push ...) und erneut senden (CLAUDE.md *Scripts*)."
  }
}
$fails = @()
$stampFails = @()
$pinFails = @()
$mainFails = @()
$ratchetFails = @()
$bulkFails = @()
$remotes = @()
# git nimmt jeden eindeutigen Anfang einer langen Option an (--al = --all, --tag = --tags): ein Schalter zaehlt darum schon als
# Anfang eines der Namen, nicht erst ausgeschrieben.
function Test-LongOpt([string]$Arg, [string[]]$Names) {
  $a = ($Arg -split '=', 2)[0]
  if ($a.Length -lt 3 -or -not $a.StartsWith('--', [StringComparison]::Ordinal)) { return $false }
  return [bool]($Names | Where-Object { $_.StartsWith($a, [StringComparison]::Ordinal) })
}
foreach ($push in $pushes) {
  $gitDir = [regex]::Match($push.Groups[1].Value, '-C\s+("[^"]+"|''[^'']+''|\S+)')
  $gitC = if ($gitDir.Success) { @('-C', $gitDir.Groups[1].Value.Trim('"', "'")) } else { @() }
  # Ausgabe-Umleitungen (2>$null, *>&1, > log.txt, 2>> x) gehoeren zur Shell, nicht zu git: vorher entfernen, sonst
  # galten sie als Refspec ("nicht aufloesbar" -> deny).
  $pRest = [regex]::Replace($push.Groups[2].Value, '(?:\d|\*)?>>?(?:&\d|\s*(?:"[^"]*"|''[^'']*''|[^\s;&|]+))?', ' ')
  $pArgs = @($pRest.Trim() -split '\s+' | Where-Object { $_ })
  $pos = @($pArgs | Where-Object { $_ -notmatch '^-' } | ForEach-Object { $_.Trim('"', "'") })
  $allTags = [bool]($pArgs | Where-Object { Test-LongOpt $_ @('--tags', '--follow-tags') })
  $remote = if ($pos.Count -ge 1) { $pos[0] } else { 'origin' }
  $remotes += $remote
  $specs = if ($pos.Count -ge 2) { @($pos[1..($pos.Count - 1)]) } else { @('HEAD') }
  # --all/--branches/--mirror nennen die Ziele nicht: der Befehl truege jeden lokalen Branch hinaus (auch main), geprueft wuerde
  # nur HEAD. Darum gesperrt; die Ziele einzeln nennen.
  $bulk = @($pArgs | Where-Object { Test-LongOpt $_ @('--all', '--branches', '--mirror') })
  if ($bulk.Count -gt 0) { $bulkFails += "[FAIL] $($bulk[0]) (Ziel '$remote') nennt die Ziele nicht"; continue }
  # 'git push origin --delete <ref>' (bzw. -d) loescht nur, veroeffentlicht nichts -- wie ':ziel' unten (sonst galt
  # der Ref-Name als zu pruefender Refspec -> "nicht aufloesbar" -> deny).
  if ($pArgs | Where-Object { $_ -ceq '-d' -or (Test-LongOpt $_ @('--delete')) }) { $specs = @() }
  try {
    foreach ($spec in $specs) {
      $src = ($spec -split ':')[0].TrimStart('+')
      if (-not $src) { continue }   # ':ziel' loescht nur, veroeffentlicht nichts
      $env:PRE_COMMIT_REMOTE_NAME = $remote
      $env:PRE_COMMIT_REMOTE_BRANCH = ($spec -split ':')[-1].TrimStart('+')
      $env:PRE_COMMIT_TO_REF = (& git ($gitC + @('rev-parse', '--verify', '-q', "$src^{commit}")))
      Remove-Item Env:PRE_COMMIT_FROM_REF -ErrorAction SilentlyContinue
      # Der Hook laeuft VOR dem Befehl: ein im selben Aufruf erst angelegter Tag/Commit existiert noch nicht.
      if (-not $env:PRE_COMMIT_TO_REF) { $fails += "[FAIL] Refspec '$spec' nicht aufloesbar (im selben Aufruf erst angelegt? Tag/Commit zuerst in einem eigenen Aufruf anlegen, dann pushen)"; continue }
      $why = Get-PinProblem $(if ($allTags) { @('-AllTags') } else { @() })
      if ($why) { $pinFails += $why }
      $lintArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $lint, '-Outgoing') + $(if ($allTags) { @('-AllTags') } else { @() })
      $res = @(& pwsh $lintArgs)
      if ($LASTEXITCODE -ne 0) { $fails += @($res | Where-Object { $_ -match '\[FAIL\]' } | ForEach-Object { $_.Trim() }); continue }
      $why = Get-MainPushProblem
      if ($why) { $mainFails += $why }
      $why = Get-RatchetProblem
      if ($why) { $ratchetFails += $why }
      $why = Get-StampProblem $(if ($allTags) { @('-AllTags') } else { @() })
      if ($why) { $stampFails += $why }
    }
  } catch { $fails += "[FAIL] Hook-Fehler: $($_.Exception.Message)" }
}
$target = (@($remotes | Sort-Object -Unique) -join ', ')
if ($bulkFails.Count -gt 0) {
  Out-Decision 'deny' "PUSH GESPERRT (Ziele nicht genannt): $(@($bulkFails | Sort-Object -Unique) -join '; '). Branches und Tags einzeln pushen (git push <remote> <branch>), dann prueft der Hook jedes Ziel."
}
if ($pinFails.Count -gt 0) { Out-Decision 'deny' ($pinDeny -f (@($pinFails | Sort-Object -Unique) -join '; ')) }
if ($fails.Count -gt 0) {
  $shown = (@($fails | Select-Object -First 5) -join '; ') + $(if ($fails.Count -gt 5) { " (+$($fails.Count - 5) weitere)" } else { '' })
  Out-Decision 'deny' "PUSH GESPERRT (Repo ist public, privacy_lint -Outgoing, Ziel '$target'): $shown. Commit-Message/Tag-Message korrigieren (Commit: amend/rebase; Tag: neu anlegen), nie --no-verify."
}
if ($mainFails.Count -gt 0) {
  Out-Decision 'deny' "MAIN-PUSH GESPERRT (Skill /sprint-lead Abschnitt 3): $(@($mainFails | Sort-Object -Unique) -join '; '). Nicht umgehen. Hochgeladen wird nur ueber die App. Ist GitHub nicht abrufbar, wartet der Push."
}
if ($ratchetFails.Count -gt 0) {
  Out-Decision 'deny' "PUSH GESPERRT (Owner-Charta 4: Grenzen nie anheben, ratchet_guard -Outgoing, Ziel '$target'): $(@($ratchetFails | Sort-Object -Unique) -join '; '). Ursache loesen oder Owner-Vermerk durch die Leitung; nicht umgehen."
}
if ($stampFails.Count -gt 0) {
  Out-Decision 'deny' "PUSH GESPERRT (Repo ist public, Modell-Pruefung, Ziel '$target'): $($stampFails -join '; '). Nicht umgehen, nie --no-verify."
}
exit 0
