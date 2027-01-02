#Requires -Version 7.6
# Gemeinsame Fenster-Mechanik der Hooks enforce_owner_window.ps1 und enforce_app_window.ps1. Laden per Dot-Sourcing.
# Fehlt diese Datei, bricht sie oder ist sie leer, behandeln beide Hooks das Fenster als zu und jeden Befehl als schreibend (fail-closed).
# Die Schreib-Erkennung nutzen auch enforce_no_push.ps1 und dev_cycle_guard.ps1 (5).
# ASCII-only, kein BOM (Hook-Regel).

# Beim Laden: Eine geerbte GIT_*-Variable koennte sonst jeden git-Aufruf des Hooks auf einen fremden Ordner umlenken,
# also die Fenster-Suche und den Commit-Backstop des App-Hooks. Set-Item, weil [Environment]::SetEnvironmentVariable mit $null
# unter pwsh 7.6 nur einen leeren Wert setzt statt zu loeschen.
foreach ($n in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { $_.Name })) {
  Set-Item "Env:$n" $null
}

# Zitierte Argumente von grep, rg und Select-String sind Daten ('copy|move' liest nur). Geleert wird nur ein Zitat ohne
# Leerraum, ; & $ und Backtick: damit laesst sich kein Befehl samt Argument verstecken. rg --pre und --hostname-bin starten
# ihr Argument als Programm, dort bleibt alles stehen. Ein Durchlauf liest alle Zitate der Reihe nach, damit ein schliessendes
# nie als oeffnendes zaehlt; bei maskierten (\' `") oder typografischen Zitaten ist die Reihe unsicher, dann bleibt alles.
function Remove-SearchArgument([string]$Command) {
  $typographic = '[' + [char]0x2018 + '-' + [char]0x201E + ']'   # PowerShell liest diese Zeichen als Anfuehrungszeichen
  if ($Command -notmatch '(?i)grep|rg|Select-String|sls' -or $Command -match '[\\`]["'']' -or $Command -match $typographic) { return $Command }
  # Erst Zitate verbrauchen, sonst Suchbefehl samt Argumenten bis zum naechsten Trenner (CR zaehlt wie LF).
  $parts = '(?i)''[^'']*''|"[^"]*"|(?<search>(?:^|(?<=[;&|\r\n]))[ \t]*(?:grep|egrep|fgrep|rg|Select-String|sls)(?=\s)' +
           '(?:[^;&|\r\n''"<>(){}#]|''[^''\r\n]*''|"[^"\r\n]*")*)'
  return [regex]::Replace($Command, $parts, {
    param($m)
    if (-not $m.Groups['search'].Success -or $m.Value -match '--(?:pre|hostname-bin)') { return $m.Value }
    return [regex]::Replace($m.Value, '''[^'']*''|"[^"]*"', { param($q) if ($q.Value -match '[\s;&$`]') { $q.Value } else { "''" } })
  })
}

# Traegt der Shell-Befehl einen Schreib-Operator? Text-Abgleich, deshalb bewusst breit; im Zweifel den Befehl trennen.
# Die Kurzformen im zweiten Teil sind gewoehnliche Woerter, darum zaehlen sie nur an Befehls-Position (grep copy x bleibt frei).
# "(copy|" ist der Anfang einer Muster-Gruppe: Ein Befehl dort haette weder Argument noch Pipe-Eingang und schriebe nichts.
function Test-ShellWrite([string]$Command) {
  $short = 'copy|xcopy|robocopy|move|ren|rename|del|erase|ni|sc|ac|cpi|mi|ri|rni|clc|truncate|rsync|install(?!-)'
  $Command = (Remove-SearchArgument $Command) -replace "(?i)\(\s*(?:$short)(?=\\?\|)", '('
  return ($Command -match '(?i)(\bsed\b[^|;&\n]*\s-[a-z]*i|\bperl\b[^|;&\n]*\s-[a-z0-9]*i|\bdd\b[^|;&\n]*\sof=|\btee\b|\bcp\b|\bmv\b|\brm\b|\bln\b|\bpatch\b|\bgit\s+(apply|checkout|restore|am|cherry-pick)\b|Set-Content|Add-Content|Out-File|OutFile|Copy-Item|Move-Item|Remove-Item|New-Item|Rename-Item|Clear-Content|WriteAll(Text|Lines|Bytes))') -or
         ($Command -match "(?im)(?:^|[;&|(]|\s/c\s+|\s-c\s+|\s-Command\s+)\s*[""']?\s*(?:$short)\b")
}

# Nimmt Umleitungen heraus, die Ausgaben nur verwerfen oder zusammenlegen, damit ein uebriges '>' eine Datei meint. Nur ausserhalb
# von Zitaten und Skriptbloecken: dort setzt erst ein zweites Programm das Ziel ein (bash -c "echo x >$null datei"). $null ist nur
# in PowerShell fest, in Bash eine gewoehnliche Variable. Ist der Aufbau unsicher oder das Werkzeug unbekannt, bleibt alles stehen.
# Grenze: Befehle, die ihren eigenen Text umbauen und neu ausfuehren (declare -f | sed), erkennt kein Textabgleich.
function Remove-HarmlessRedirect([string]$Command, [string]$Tool) {
  if ($Tool -ceq 'Bash') {
    if ($Command -match '\\[''">]|[`#]|<<|\$''') { return $Command }
    # Aufgezaehlte Endzeichen statt \s: .NET zaehlt dort auch Zeichen, die fuer bash zum Dateinamen gehoeren.
    $parts = '''[^'']*''|(?<q>"[^"]*")|(?<r>(?:[0-9&]?>>?[ \t]*/dev/null|[0-9]?>&[12])(?=[ \t\n;|&)]|\z))'
    # "$(... "x" ...)" und "${v:-"x"}": das innere Zitat verschiebt die Grenzen, sein Text saehe wie ausserhalb aus.
    if (@([regex]::Matches($Command, $parts) | Where-Object { $_.Groups['q'].Value -match '\$[({]' }).Count) { return $Command }
    return [regex]::Replace($Command, $parts, {
      param($m) if ($m.Groups['r'].Success) { ' ' } else { $m.Value }
    })
  }
  if ($Tool -cne 'PowerShell') { return $Command }
  $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$null, [ref]$errors)
  if ($errors) { return $Command }
  $redirects = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.RedirectionAst] }, $true)
  foreach ($r in @($redirects | Sort-Object { $_.Extent.StartOffset } -Descending)) {
    $harmless = $r -is [System.Management.Automation.Language.MergingRedirectionAst] -or
                ($r.Location -is [System.Management.Automation.Language.VariableExpressionAst] -and
                 [string]::Equals($r.Location.VariablePath.UserPath, 'null', [System.StringComparison]::OrdinalIgnoreCase))   # -eq uebergeht unsichtbare Zeichen im Namen
    $p = $r.Parent
    while ($p -and $p -isnot [System.Management.Automation.Language.ScriptBlockAst]) { $p = $p.Parent }
    if ($harmless -and $p -eq $ast) { $Command = $Command.Remove($r.Extent.StartOffset, $r.Extent.EndOffset - $r.Extent.StartOffset).Insert($r.Extent.StartOffset, ' ') }
  }
  return $Command
}

# Schreibt der Shell-Befehl in die genannte Grant-Datei (Schreib-Operator oder Umleitung)? Blosses Lesen ist frei.
function Test-ShellGrantWrite([string]$Command, [string]$FileName) {
  $name = [regex]::Escape($FileName)
  if ($Command -notmatch $name) { return $false }
  return (Test-ShellWrite $Command) -or ($Command -match ">>?\s*(?:`"[^`"]*|'[^']*|[^\s`"']*)$name")
}

# Ist das Fenster offen? Es zaehlt nur die Datei im .claude/ des Haupt-Checkouts, dorthin schreiben die Grant-Skripte: ein
# Fenster gilt fuer alle Sessions und Worktrees zugleich. Eine Datei im Worktree zaehlt nicht (die App kopiert gitignorte
# Dateien beim Anlegen mit, das waeren Alt-Staende). git-Fehler oder kein Repo -> zu. Keine Angabe aus dem Tool-Aufruf (cwd,
# Befehl) fliesst in die Suche. Abgelaufene oder unlesbare Grants loescht die Suche selbst.
function Test-GrantWindow([string]$FileName) {
  try {
    $common = [string](& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $common) { return $false }
    $f = Join-Path (Join-Path (Split-Path $common -Parent) '.claude') $FileName
    if (-not (Test-Path $f)) { return $false }
    $until = [datetime]::MinValue
    try {
      $until = [datetime]::Parse((Get-Content $f -TotalCount 1), [Globalization.CultureInfo]::InvariantCulture,
                                 [Globalization.DateTimeStyles]::RoundtripKind)
    } catch { }
    if ([datetime]::UtcNow -lt $until.ToUniversalTime()) { return $true }
    Remove-Item $f -Force -ErrorAction SilentlyContinue
  } catch { }
  return $false
}
