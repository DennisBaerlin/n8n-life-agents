#Requires -Version 7.6
# PreToolUse-Hook (Bash|PowerShell): Solange .claude/no_push.txt im eigenen oder im Haupt-Checkout liegt, geht nichts aus einer Claude-Session
# nach GitHub (Owner-Entscheid). Hart per 'deny', damit gar keine Freigabe-Karte beim Owner ankommt.
#
# Geprueft wird (Text-Abgleich, im Zweifel den Befehl trennen):
#   (1) git push, auch als git.exe oder mit Pfad, mit globalen Optionen davor oder ueber einen Alias (-c alias.x=push, git config alias.x push).
#   (2) gh (auch gh.exe, mit Pfad) mit schreibendem Verb auf pr/issue/release/workflow/repo/secret/variable/ruleset/gist/run;
#       gh api mit Methode oder Feldern.
#   (3) immer deny, wenn die Sperre liegt: set_no_push.ps1 -Off (auch Kurzform -Of) ausfuehren oder no_push.txt schreibend
#       anfassen, auch per Platzhalter im Namen oder git clean -x (Maker-Checker: nur der Owner im Terminal hebt sie auf). Lesen ist frei,
#       setzen darf die Leitung selbst.
# Grenze: wirkt nur auf Claude-Sessions; ein Push des Owners im Terminal ist frei. Kein Match -> kein Output.
# Test: scripts/dev/lead_guard_hook_test.ps1. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
param([string]$HookInput)   # vom Verteiler lib/guard_dispatch.ps1; direkt gestartet: stdin
$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [Console]::In.ReadToEnd() }
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }
$cmd = [string]$j.tool_input.command
if (-not $cmd) { exit 0 }

$Lifted = 'Die Push-Sperre hebt nur der Owner selbst im Terminal auf: .\scripts\set_no_push.ps1 -Off. Claude tut das nie; den Owner ueber die Leitung fragen.'
$Pushed = 'PUSH GESPERRT: Bis zum Repo-Neustart geht nichts nach GitHub (Owner-Entscheid), auch kein eigener Branch und kein Workflow-Lauf. Commits bleiben lokal, Tests laufen lokal (scripts/dev/run_free_gates.ps1). Nicht umgehen, keine Freigabe beim Owner anfragen; wer etwas auf GitHub braucht, meldet das der Leitung.'
$tok = '("[^"]*"|''[^'']*''|\S+)'
# Erst der Text, dann die Sperr-Datei: die Suche braucht einen git-Aufruf, der sonst jeden Shell-Befehl verlangsamt.
$reason = ''
# Programm in jeder Schreibweise: mit .exe, mit Pfad davor, in Anfuehrungszeichen (das schliessende Zeichen gehoert dazu).
$git = '(?<![\w.-])git(?:\.exe)?["'']?'
$gh = '(?<![\w.-])gh(?:\.exe)?["'']?'
# Globale git-Optionen vor dem Unterbefehl: solche mit eigenem Wert-Wort, sonst jedes Wort mit Strich davor.
$gopt = "(?:\s+-[cC]\s+$tok|\s+--(?:git-dir|work-tree|namespace|super-prefix|attr-source|config-env|exec-path)\s+$tok|\s+[`"']?-[^\s]*)"
# Nennt der Befehl die Sperr-Datei? Ausgeschrieben, oder ein Wort mit Platzhalter, dessen Dateiname auf no_push.txt passt
# (no_pus*, *_push.txt); ein reiner Platzhalter (*, *.txt) zaehlt nur im Ordner .claude. Andere Namen mit no_push (dieser Hook,
# set_no_push.ps1) zaehlen nicht.
$names = $cmd -match '(?i)(?<![\w.-])no_push\.txt'
if (-not $names) {
  foreach ($w in ($cmd -split '[\s"'';|&()]+')) {
    $leaf = ($w -split '[\\/]')[-1]
    if ($leaf -notmatch '[*?\[]') { continue }
    if ($leaf -match '^[*?.]*(txt)?$' -and $w -notmatch '(?i)\.claude') { continue }
    try { if ('no_push.txt' -like $leaf) { $names = $true; break } } catch { $names = $true; break }
  }
}
# Schreibt der Befehl? Der Baustein laedt nur bei genannter Sperr-Datei; fehlt er, gilt der Befehl als schreibend (fail-closed).
# Er leert beim Laden GIT_*; die Werte kommen zurueck, weil die Waechter danach im selben Prozess laufen (lib/guard_dispatch.ps1).
$writes = $false
if ($names) {
  $writes = $true
  $saved = @{}; foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' })) { $saved[$e.Name] = $e.Value }
  try { . (Join-Path $PSScriptRoot 'lib\grant_window.ps1'); $writes = (Test-ShellWrite $cmd) -or ($cmd -match '(?i)>>?\s*["'']?[^\s"'']*no_push\.txt') -or ($cmd -match '(?i)(\bdel\b|\berase\b|Delete\(|Move\()') } catch { }
  foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] }
}
if ($cmd -match '(?i)set_no_push[^|;&\n]*\s-Of{1,2}\b') { $reason = $Lifted }
elseif ($writes) { $reason = $Lifted }
# git clean mit -x/-X loescht ignorierte Dateien, also auch die Sperr-Datei.
elseif ($cmd -match "(?i)$git$gopt*\s+clean\b[^|;&\n]*\s-[a-z]*x") { $reason = $Lifted }
elseif ($cmd -match "(?i)$git$gopt*\s+[`"']?push[`"']?(?![\w.-])") { $reason = $Pushed }
elseif ($cmd -match "(?i)$git[^|;&\n]*(alias\.[^\s=]+(=|\s+)[`"']?[^\s]*push|--config-env[=\s]+[`"']?alias\.)") { $reason = $Pushed }
elseif ($cmd -match "(?i)$gh\s+(pr|issue|release|workflow|repo|secret|variable|ruleset|gist|run)\s+(create|edit|delete|comment|close|reopen|merge|ready|review|upload|run|enable|disable|set|rename|archive|sync|rerun|cancel|lock|unlock|transfer|pin|unpin)\b") { $reason = $Pushed }
elseif ($cmd -match "(?i)$gh\s+api\b" -and $cmd -match '(?i)(\s-X\s*(POST|PATCH|PUT|DELETE)\b|\s--method[ =](POST|PATCH|PUT|DELETE)\b|\s-[fF]\s|\s--(raw-)?field\b|\s--input\b)') { $reason = $Pushed }
if (-not $reason) { exit 0 }

$dirs = @(Split-Path $PSScriptRoot -Parent)
try {
  $common = (& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
  if ($common) { $dirs += (Join-Path (Split-Path ([string]$common) -Parent) '.claude') }
} catch { }
$locked = @($dirs | Select-Object -Unique | Where-Object { Test-Path (Join-Path $_ 'no_push.txt') }).Count -gt 0
if (-not $locked) { exit 0 }

$out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $reason } } | ConvertTo-Json -Compress -Depth 5
[Console]::Out.Write($out)
exit 0
