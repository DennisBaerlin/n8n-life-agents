#Requires -Version 7.6
# Stop-Hook: Eine registrierte Unter-Session beendet keinen Zug mit committeter, aber nicht gestempelter Arbeit.
# Greift nur, wenn alles gilt (sonst schweigt er, Exit 0 ohne Ausgabe):
#   - CLAUDE_CODE_HOST_SESSION_ID steht in .claude/sub_sessions.txt (eigener oder Haupt-Checkout, Muster
#     enforce_sub_session_questions.ps1);
#   - stop_hook_active ist nicht gesetzt (hoechstens einmal je Zug zurueck an die Arbeit);
#   - der Arbeitsbaum unter cwd ist sauber (Uncommittetes gilt als "laeuft noch") und HEAD liegt auf einem Branch;
#   - HEAD hat Commits, die auf keinem Branch von origin liegen (git rev-list HEAD --not --remotes=origin);
#   - scripts/privacy_outgoing.ps1 -Check desselben Checkouts (Ziel: eigener Branch) meldet keinen gueltigen Stempel. Dieselbe
#     Pruefung wie vor dem Push; sie verlangt alle Stempel, die der Stand braucht.
# Dann: {"decision":"block"} mit dem Weg (/privacy-review). Fehlt ein Baustein (git, Skript, Liste), schweigt er: Er erinnert,
# die harte Sperre vor dem Push bleibt dev_cycle_guard.ps1 und prek pre-push.
# Test: scripts/dev/guard_gate_test.ps1 Abschnitt (F). ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
$raw = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd()
try { $j = $raw | ConvertFrom-Json } catch { exit 0 }
if ($j.stop_hook_active -eq $true) { exit 0 }
$id = $env:CLAUDE_CODE_HOST_SESSION_ID
if (-not $id) { exit 0 }
# Eine geerbte GIT_*-Variable lenkte jeden git-Aufruf auf ein anderes Repo.
foreach ($n in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { $_.Name })) { Set-Item "Env:$n" $null }

$dirs = @(Split-Path $PSScriptRoot -Parent)
try {
  $common = (& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
  if ($common) { $dirs += (Join-Path (Split-Path ([string]$common) -Parent) '.claude') }
} catch { }
$listed = $false
foreach ($d in ($dirs | Select-Object -Unique)) {
  $f = Join-Path $d 'sub_sessions.txt'
  if ((Test-Path $f) -and (@(Get-Content $f) -contains $id)) { $listed = $true }
}
if (-not $listed) { exit 0 }

$cwd = [string]$j.cwd
if (-not $cwd -or -not (Test-Path -LiteralPath $cwd -PathType Container)) { exit 0 }
try {
  $top = [string](& git -C $cwd rev-parse --show-toplevel 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $top) { exit 0 }
  if (@(& git -C $top status --porcelain 2>$null).Count -gt 0) { exit 0 }
  $branch = [string](& git -C $top symbolic-ref --short -q HEAD 2>$null)
  if (-not $branch) { exit 0 }
  # Nur Commits, die auf keinem Branch von origin liegen: ein Branch ab einem gepushten Sammel-Branch (integ/*) hat keine eigenen,
  # auch wenn sein eigener Name auf dem Remote fehlt (frueher zaehlte dann alles ueber origin/main als fremde Last).
  $ahead = [int](& git -C $top rev-list --count HEAD --not --remotes=origin 2>$null)
  if ($LASTEXITCODE -ne 0 -or $ahead -lt 1) { exit 0 }
  $check = Join-Path $top 'scripts\privacy_outgoing.ps1'
  if (-not (Test-Path -LiteralPath $check)) { exit 0 }
  $null = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $check -Ref HEAD -Remote origin -DestRef $branch -Check 2>$null)
  $rc = $LASTEXITCODE
} catch { exit 0 }
# Nur "Stempel fehlt" (Exit 1) schickt zurueck; "nicht pruefbar" (Exit 2: offline, Remote weg) behebt /privacy-review nicht.
if ($rc -ne 1) { exit 0 }
$reason = "Committet, aber nicht gestempelt (kein gueltiger Pruefstempel fuer $ahead Commit(s) auf $branch). Vor der Fertig-Meldung: /privacy-review fuer den eigenen Branch ausfuehren (Stempel per scripts/privacy_review_stamp.ps1), dann Hash und Stempel an die Leitung melden."
$out = @{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress
[Console]::Out.Write($out)
exit 0
