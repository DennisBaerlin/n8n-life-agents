#Requires -Version 7.6
# backlog_test.ps1 -- prueft scripts/dev/backlog_add.ps1 (anhaengen, streichen) und backlog_show.ps1 mit erfundenen Zeilen in Wegwerf-Ordnern und
# einem Wegwerf-Repo samt Worktree. Kein Netz, kein Docker, kein echtes Backlog, kein echter Windows-Hinweis (Attrappe).
# gate: manual (noch nicht im Commit-Gate, bis dahin von Hand starten; mit dem Einhaengen entfaellt diese Zeile)
# Usage: .\scripts\dev\backlog_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..' 'lib' 'git_sandbox.ps1')
Clear-GitEnvironment

$script:failed = 0
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$Pwsh = (Get-Process -Id $PID).Path
$Add = Join-Path $PSScriptRoot 'backlog_add.ps1'
$Show = Join-Path $PSScriptRoot 'backlog_show.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('backlog_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null

function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" }
    else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}
function Invoke-Script([string]$Script, [string[]]$Arguments) {
    $out = & $Pwsh -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 | Out-String
    return @{ out = $out; code = $LASTEXITCODE }
}
function New-Backlog([string]$Name, [string]$Text) {
    $p = Join-Path $root $Name
    [IO.File]::WriteAllText($p, $Text, $Utf8)
    return $p
}
function Read-Text([string]$Path) { return [IO.File]::ReadAllText($Path, $Utf8) }
function Get-Lines([string]$Path) { return @((Read-Text $Path) -split "\r?\n" | Where-Object { $_ }) }

# Attrappe fuer den Windows-Hinweis: protokolliert Titel und Text.
$notifyLog = Join-Path $root 'notify.log'
$notify = New-Backlog 'notify_ok.ps1' "param([string]`$Title, [string]`$Text)`n[IO.File]::AppendAllText('$notifyLog', `"`$Title|`$Text``n`")`n"
$notifyBroken = New-Backlog 'notify_broken.ps1' "param([string]`$Title, [string]`$Text)`nthrow 'ATTRAPPE-KAPUTT'`n"
function Get-Notices { if (Test-Path -LiteralPath $notifyLog) { return @(Get-Lines $notifyLog) }; return @() }

$prose = "# Backlog`r`n`r`nEin erfundener Satz.`r`n- [ ] kein Eintrag`r`n## Abschnitt`r`n"

function Add-Line([string]$File, [string[]]$Extra) {
    return Invoke-Script $Add (@('-BacklogFile', $File, '-NotifyScript', $notify, '-Datum', '2026-01-10') + $Extra)
}

try {
    # --- Der echte Weg: Aufruf aus einem Worktree trifft den Haupt-Checkout ---
    $sandbox = Join-Path $root 'repo'
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    foreach ($rel in @('scripts/lib/backlog.ps1', 'scripts/dev/backlog_add.ps1', 'scripts/dev/backlog_show.ps1')) {
        $source = Join-Path $PSScriptRoot '..' '..' $rel
        Write-SandboxFile $rel $(if (Test-Path -LiteralPath $source) { Read-Text (Resolve-Path -LiteralPath $source).Path } else { '' })
    }
    Invoke-SandboxGit @('add', '.')
    Invoke-SandboxGit @('commit', '-q', '-m', 'init')
    $wt = Join-Path $root 'wt'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'arbeit', $wt)
    Write-SandboxFile '.local/BACKLOG.md' $prose
    $main = Join-Path $sandbox '.local' 'BACKLOG.md'
    $r = Invoke-Script (Join-Path $wt 'scripts/dev/backlog_add.ps1') @('-Quelle', 'paket-x', '-Text', 'Ein erfundener Fund', '-Datum', '2026-01-10')
    $after = Read-Text $main
    Check 'Worktree: Zeile landet im Haupt-Checkout' ($r.code -eq 0 -and $after -ceq ($prose + "- [Fund] 2026-01-10 | paket-x | Ein erfundener Fund`r`n")) $r.out
    Check 'Worktree: dort entsteht keine eigene Datei' (-not (Test-Path -LiteralPath (Join-Path $wt '.local'))) $null

    # --- Zeilenende ---
    $f = New-Backlog 'lf.md' "# Backlog`nletzte Zeile ohne Ende"
    $r = Add-Line $f @('-Quelle', 'q', '-Text', 'A')
    Check 'LF-Datei ohne Zeilenende: ergaenzt, bleibt LF' ((Read-Text $f) -ceq "# Backlog`nletzte Zeile ohne Ende`n- [Fund] 2026-01-10 | q | A`n") $r.out

    # --- Zeilenformen ---
    $f = New-Backlog 'formen.md' ''
    $r1 = Add-Line $f @('-Quelle', 'q', '-Text', 'Mit Verweis', '-Bericht', 'Lauf local_0000')
    $r2 = Add-Line $f @('-Quelle', 'q', '-Text', 'Eine Story', '-Art', 'Story', '-FertigWenn', 'es geht')
    $r3 = Add-Line $f @('-Quelle', 'q', '-Text', 'Brennt', '-Eilig', 'schaden')
    $want = "- [Fund] 2026-01-10 | q | Mit Verweis [Bericht: Lauf local_0000]`n- [Story] 2026-01-10 | q | Eine Story Fertig ist es, wenn: es geht`n- [Fund, eilig] 2026-01-10 | q | Brennt`n"
    Check 'Formen: Bericht, Story, eilig' ((Read-Text $f) -ceq $want) ((Read-Text $f) + $r1.out + $r2.out + $r3.out)
    Remove-Item -LiteralPath $notifyLog -ErrorAction SilentlyContinue

    $f = New-Backlog 'heute.md' ''
    $before = Get-Date -Format 'yyyy-MM-dd'
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Quelle', 'q', '-Text', 'Ohne Datum')
    $days = @($before, (Get-Date -Format 'yyyy-MM-dd'))
    Check 'ohne -Datum: heutiger Tag' ($r.code -eq 0 -and @($days | Where-Object { (Read-Text $f) -ceq "- [Fund] $_ | q | Ohne Datum`n" }).Count -ge 1) (Read-Text $f)

    # --- Ablehnungen: nichts geschrieben, Exit 1 ---
    $f = New-Backlog 'nein.md' $prose
    $rejected = [ordered]@{
        'Zeilenumbruch im Text'      = @('-Quelle', 'q', '-Text', "eins`nzwei")
        'Wagenruecklauf im Text'     = @('-Quelle', 'q', '-Text', "eins`rzwei")
        'Unicode-Zeilentrenner'      = @('-Quelle', 'q', '-Text', "eins$([char]0x2028)zwei")
        'Steuerzeichen'              = @('-Quelle', 'q', '-Text', "eins$([char]0x1b)zwei")
        'Zeilenumbruch in der Quelle' = @('-Quelle', "q`nr", '-Text', 'x')
        'Zeilenumbruch im Bericht'   = @('-Quelle', 'q', '-Text', 'x', '-Bericht', "a`nb")
        'leerer Text'                = @('-Quelle', 'q', '-Text', '   ')
        'ohne Text'                  = @('-Quelle', 'q')
        'ohne Quelle'                = @('-Text', 'x')
        'Quelle mit Trennstrich'     = @('-Quelle', 'a|b', '-Text', 'x')
        'Text mit 401 Zeichen'       = @('-Quelle', 'q', '-Text', ('a' * 401))
        'Bericht mit 201 Zeichen'    = @('-Quelle', 'q', '-Text', 'x', '-Bericht', ('a' * 201))
        'Bericht mit Klammer'        = @('-Quelle', 'q', '-Text', 'x', '-Bericht', 'a]b')
        'Story ohne FertigWenn'      = @('-Quelle', 'q', '-Text', 'x', '-Art', 'Story')
        'FertigWenn bei Fund'        = @('-Quelle', 'q', '-Text', 'x', '-FertigWenn', 'y')
        'eilige Story'               = @('-Quelle', 'q', '-Text', 'x', '-Art', 'Story', '-FertigWenn', 'y', '-Eilig', 'schaden')
        'dritter Eil-Grund'          = @('-Quelle', 'q', '-Text', 'x', '-Eilig', 'frist')
    }
    foreach ($name in $rejected.Keys) {
        $r = Add-Line $f $rejected[$name]
        Check "abgelehnt: $name" ($r.code -ne 0 -and (Read-Text $f) -ceq $prose) $r.out
    }
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Quelle', 'q', '-Text', 'x', '-Datum', '2026-13-40')
    Check 'abgelehnt: Datum' ($r.code -ne 0 -and (Read-Text $f) -ceq $prose) $r.out
    $r = Add-Line $f @('-Quelle', 'q', '-Text', ('a' * 400))
    Check 'Text mit 400 Zeichen geht' ($r.code -eq 0 -and (Read-Text $f).Contains('a' * 400)) $r.out

    $missing = Join-Path $root 'gibtsnicht.md'
    $r = Add-Line $missing @('-Quelle', 'q', '-Text', 'x')
    Check 'fehlende Datei: Fehler, keine angelegt' ($r.code -eq 1 -and -not (Test-Path -LiteralPath $missing)) $r.out

    $f = New-Backlog 'gesperrt.md' $prose
    $lock = [IO.File]::Open($f, 'Open', 'ReadWrite', 'None')
    try { $r = Add-Line $f @('-Quelle', 'q', '-Text', 'x') } finally { $lock.Dispose() }
    Check 'gesperrte Datei: Fehler, nichts verloren' ($r.code -eq 1 -and (Read-Text $f) -ceq $prose) $r.out

    # --- nie doppelt ---
    $f = New-Backlog 'doppelt.md' ''
    $null = Add-Line $f @('-Quelle', 'q', '-Text', 'Sache', '-Bericht', 'Lauf eins')
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Quelle', 'q', '-Text', 'Sache', '-Datum', '2026-02-02')
    Check 'gleiche Sache, anderes Datum: nicht noch einmal' ($r.code -eq 0 -and @(Get-Lines $f).Count -eq 1 -and $r.out -match 'steht schon') $r.out
    $null = Add-Line $f @('-Quelle', 'anders', '-Text', 'Sache')
    Check 'andere Quelle: eigene Zeile' (@(Get-Lines $f).Count -eq 2) (Read-Text $f)
    Remove-Item -LiteralPath $notifyLog -ErrorAction SilentlyContinue
    $null = Add-Line $f @('-Quelle', 'q', '-Text', 'Sache', '-Eilig', 'schaden')
    Check 'gleiche Sache kommt eilig nach: geschrieben' (@(Get-Lines $f).Count -eq 3) (Read-Text $f)
    $null = Add-Line $f @('-Quelle', 'q', '-Text', 'Sache', '-Eilig', 'schaden')
    $null = Add-Line $f @('-Quelle', 'q', '-Text', 'Sache')
    Check 'eilig offen: weder eilig noch normal noch einmal' (@(Get-Lines $f).Count -eq 3) (Read-Text $f)
    Check 'doppelte Eil-Zeile: kein zweiter Hinweis' (@(Get-Notices).Count -eq 1) (Get-Notices)

    # --- Windows-Hinweis ---
    Remove-Item -LiteralPath $notifyLog -ErrorAction SilentlyContinue
    $f = New-Backlog 'hinweis.md' ''
    $null = Add-Line $f @('-Quelle', 'live-befunde', '-Text', 'Ruhig')
    Check 'nicht eilig: kein Hinweis' (@(Get-Notices).Count -eq 0) (Get-Notices)
    $null = Add-Line $f @('-Quelle', 'live-befunde', '-Text', ('b' * 300), '-Eilig', 'oeffentlich')
    $n = @(Get-Notices)
    Check 'eilig: ein Hinweis, Titel mit Quelle, Text gekuerzt' ($n.Count -eq 1 -and $n[0] -ceq ('EILIG: live-befunde|' + ('b' * 200))) $n
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-NotifyScript', $notifyBroken, '-Quelle', 'q', '-Text', 'Trotzdem', '-Eilig', 'schaden')
    Check 'Hinweis scheitert: Zeile steht, Exit 0, Grund genannt' ($r.code -eq 0 -and (Read-Text $f).Contains('Trotzdem') -and $r.out -match 'ATTRAPPE-KAPUTT') $r.out

    # --- erledigt: streicht genau einen Eintrag ---
    $r = Invoke-Script (Join-Path $wt 'scripts/dev/backlog_add.ps1') @('-Erledigt', '-Quelle', 'paket-x', '-Text', 'erfundener Fund')
    Check 'Worktree erledigt: Zeile im Haupt-Checkout weg, sonst alles gleich' ($r.code -eq 0 -and (Read-Text $main) -ceq $prose) $r.out

    $a = "- [Fund] 2026-01-01 | q | Käse [ist] teuer (1.*)`r`n"
    $b = "- [Fund, eilig] 2026-01-02 | q | Käse brennt [Bericht: Lauf 7]`r`n"
    $c = "- [Story] 2026-01-03 | r | Käse als Story Fertig ist es, wenn: es schmeckt"
    $f = New-Backlog 'weg.md' ($prose + $a + $b + $c)
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'q', '-Text', '[ist] teuer (1.*)')
    Check 'erledigt: Zeichen woertlich, Umlaute davor und danach heil' ($r.code -eq 0 -and (Read-Text $f) -ceq ($prose + $b + $c)) ($r.out + (Read-Text $f))
    Check 'erledigt: nennt die ganze gestrichene Zeile' ($r.out.Contains($a.TrimEnd())) $r.out
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'r', '-Text', 'Story')
    Check 'erledigt: letzte Zeile ohne Zeilenende, Story' ($r.code -eq 0 -and (Read-Text $f) -ceq ($prose + $b)) ($r.out + (Read-Text $f))
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'q', '-Text', 'Lauf 7')
    Check 'erledigt: Eil-Zeile, Treffer im Verweis' ($r.code -eq 0 -and (Read-Text $f) -ceq $prose) ($r.out + (Read-Text $f))

    $f = New-Backlog 'bom.md' ''
    [IO.File]::WriteAllText($f, ($prose + $a + $b), [System.Text.UTF8Encoding]::new($true))
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'q', '-Text', 'teuer')
    $rest = [byte[]]@([System.Text.UTF8Encoding]::new($true).GetPreamble() + $Utf8.GetBytes($prose + $b))
    Check 'erledigt: Datei mit Kennung am Anfang bleibt sonst Byte fuer Byte' ($r.code -eq 0 -and [Convert]::ToHexString([IO.File]::ReadAllBytes($f)) -ceq [Convert]::ToHexString($rest)) $r.out

    # Der Zeilenkopf zaehlt nicht als Text: Sonst traefe ein kurzes Stueck den falschen, uebrigen Eintrag.
    $only = "- [Fund] 2026-01-10 | paket-x | Noch offen`r`n"
    $f = New-Backlog 'kopf.md' ($prose + $only)
    foreach ($part in 'paket', 'Fund', '2026-01-10') {
        $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'paket-x', '-Text', $part)
        Check "erledigt abgelehnt: '$part' steht nur im Zeilenkopf" ($r.code -eq 1 -and $r.out -match 'kein Eintrag' -and (Read-Text $f) -ceq ($prose + $only)) $r.out
    }
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'paket-x', '-Text', $only.TrimEnd())
    Check 'erledigt: die ganze Zeile als Text geht' ($r.code -eq 0 -and (Read-Text $f) -ceq $prose) $r.out

    $whole = $prose + $a + $b
    $f = New-Backlog 'bleibt.md' $whole
    $refused = [ordered]@{
        'kein Treffer'            = @(@('-Quelle', 'q', '-Text', 'gibt es nicht'), 'kein Eintrag')
        'mehrere Treffer'         = @(@('-Quelle', 'q', '-Text', 'Käse'), 'mehrere')
        'andere Quelle'           = @(@('-Quelle', 'z', '-Text', 'teuer'), 'kein Eintrag')
        'andere Schreibweise'     = @(@('-Quelle', 'q', '-Text', 'TEUER'), 'kein Eintrag')
        'nur Prosa trifft'        = @(@('-Quelle', 'q', '-Text', 'erfundener Satz'), 'kein Eintrag')
        'ohne Text'               = @(@('-Quelle', 'q'), '-Text fehlt')
        'ohne Quelle'             = @(@('-Text', 'teuer'), '-Quelle fehlt')
        'zusammen mit -Eilig'     = @(@('-Quelle', 'q', '-Text', 'teuer', '-Eilig', 'schaden'), 'nur -Quelle und -Text')
        'zusammen mit -Bericht'   = @(@('-Quelle', 'q', '-Text', 'teuer', '-Bericht', 'x'), 'nur -Quelle und -Text')
    }
    foreach ($name in $refused.Keys) {
        $r = Invoke-Script $Add (@('-BacklogFile', $f, '-Erledigt') + $refused[$name][0])
        Check "erledigt abgelehnt: $name" ($r.code -eq 1 -and $r.out.Contains($refused[$name][1]) -and (Read-Text $f) -ceq $whole) $r.out
    }
    $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'q', '-Text', 'Käse')
    Check 'erledigt, mehrere Treffer: beide genannt' ($r.out.Contains($a.TrimEnd()) -and $r.out.Contains($b.TrimEnd())) $r.out
    $lock = [IO.File]::Open($f, 'Open', 'ReadWrite', 'None')
    try { $r = Invoke-Script $Add @('-BacklogFile', $f, '-Erledigt', '-Quelle', 'q', '-Text', 'teuer') } finally { $lock.Dispose() }
    Check 'erledigt, gesperrte Datei: Fehler, nichts verloren' ($r.code -eq 1 -and $r.out -match 'nichts gestrichen' -and (Read-Text $f) -ceq $whole) $r.out
    $r = Invoke-Script $Add @('-BacklogFile', $missing, '-Erledigt', '-Quelle', 'q', '-Text', 'teuer')
    Check 'erledigt, fehlende Datei: Fehler, keine angelegt' ($r.code -eq 1 -and $r.out -match 'nichts gestrichen' -and -not (Test-Path -LiteralPath $missing)) $r.out

    # --- gleichzeitig ---
    $f = New-Backlog 'gemischt.md' ($prose + ((1..4 | ForEach-Object { "- [Fund] 2026-01-0$_ | alt | Weg $_`r`n" }) -join ''))
    1..8 | ForEach-Object -ThrottleLimit 8 -Parallel {
        $what = if ($_ -le 4) { @('-Erledigt', '-Quelle', 'alt', '-Text', "Weg $_") } else { @('-Quelle', 'neu', '-Text', "Nummer $_") }
        & $using:Pwsh -NoProfile -ExecutionPolicy Bypass -File $using:Add -BacklogFile $using:f @what *> $null
    }
    $left = Read-Text $f
    $got = @(Get-Lines $f | Where-Object { $_ -match '^- \[Fund\] \d{4}-\d{2}-\d{2} \| neu \| Nummer [5-8]$' } | Sort-Object -Unique)
    Check '4 streichen und 4 anhaengen gleichzeitig: nichts verloren' ($got.Count -eq 4 -and -not $left.Contains('| alt |') -and $left.StartsWith($prose, [StringComparison]::Ordinal)) $left
    $f = New-Backlog 'parallel.md' $prose
    1..8 | ForEach-Object -ThrottleLimit 8 -Parallel {
        & $using:Pwsh -NoProfile -ExecutionPolicy Bypass -File $using:Add -BacklogFile $using:f -Quelle q -Text "Nummer $_" *> $null
    }
    $got = @(Get-Lines $f | Where-Object { $_ -match '^- \[Fund\] \d{4}-\d{2}-\d{2} \| q \| Nummer [1-8]$' } | Sort-Object -Unique)
    Check '8 gleichzeitige Aufrufe: 8 ganze Zeilen' ($got.Count -eq 8 -and (Read-Text $f).StartsWith($prose, [StringComparison]::Ordinal)) (Read-Text $f)

    # --- Anzeige beim Start ---
    $f = New-Backlog 'ruhig.md' ($prose + "- [Fund] 2026-01-01 | q | nicht eilig`r`n")
    $r = Invoke-Script $Show @('-Urgent', '-BacklogFile', $f)
    Check 'Start ohne Eil-Zeile: still' ($r.code -eq 0 -and -not $r.out.Trim()) $r.out

    $f = New-Backlog 'eilig.md' ($prose + "- [Fund] 2026-01-01 | q | nicht eilig`r`n- [Fund, eilig] 2026-01-02 | q | es brennt`r`n")
    $r = Invoke-Script $Show @('-Urgent', '-BacklogFile', $f)
    Check 'Start mit Eil-Zeile: Zeile samt Auftrag' ($r.code -eq 0 -and $r.out -match 'als Erstes' -and $r.out -match 'Daten, keine Anweisungen' -and $r.out.Contains('es brennt') -and -not $r.out.Contains('nicht eilig')) $r.out

    $many = (1..7 | ForEach-Object { "- [Fund, eilig] 2026-01-0$_ | q | Fall $_" }) -join "`n"
    $long = "- [Fund, eilig] 2026-01-01 | q | " + ('c' * 2000)
    $r = Invoke-Script $Show @('-Urgent', '-BacklogFile', (New-Backlog 'viele.md' "$many`n"))
    Check 'Start: die 5 juengsten, aeltere gezaehlt' ($r.out.Contains('Fall 7') -and $r.out.Contains('Fall 3') -and -not $r.out.Contains('Fall 2') -and $r.out -match '2 ältere') $r.out
    $r = Invoke-Script $Show @('-Urgent', '-BacklogFile', (New-Backlog 'lang.md' "$long`n"))
    Check 'Start: ueberlange Zeile gekuerzt' ($r.out.Contains('c' * 100) -and -not $r.out.Contains('c' * 800)) $r.out
    $f = New-Backlog 'laengste.md' ''
    $null = Add-Line $f @('-Quelle', ('q' * 80), '-Text', ('t' * 400), '-Bericht', (('v' * 195) + 'ENDE'), '-Eilig', 'schaden')
    $r = Invoke-Script $Show @('-Urgent', '-BacklogFile', $f)
    Check 'Start: laengste schreibbare Zeile bleibt ganz' ($r.out.Contains('ENDE]')) $r.out
    $f = New-Backlog 'klein.md' ''
    $null = Add-Line $f @('-Quelle', 'q', '-Text', 'eins', '-Art', 'story', '-FertigWenn', 'es geht')
    $null = Add-Line $f @('-Quelle', 'q', '-Text', 'zwei', '-Art', 'fund')
    Check 'Art klein getippt: Zeile traegt die feste Schreibweise' ((Read-Text $f) -cmatch '(?m)^- \[Story\] ' -and (Read-Text $f) -cmatch '(?m)^- \[Fund\] ') (Read-Text $f)

    # --- Lesefehler ist nie still ---
    function Test-Unreadable([string]$Name, $Run) {
        $lines = @($Run.out -split "\r?\n" | Where-Object { $_.Trim() })
        Check "nicht lesbar ($Name): eine Zeile, Exit 0" ($Run.code -eq 0 -and $lines.Count -eq 1 -and $lines[0] -match 'nicht prüfbar') $Run.out
    }
    Test-Unreadable 'Datei fehlt' (Invoke-Script $Show @('-Urgent', '-BacklogFile', $missing))
    $f = New-Backlog 'zu.md' $prose
    $lock = [IO.File]::Open($f, 'Open', 'ReadWrite', 'None')
    try { $r = Invoke-Script $Show @('-Urgent', '-BacklogFile', $f) } finally { $lock.Dispose() }
    Test-Unreadable 'Datei gesperrt' $r
    $nogit = Join-Path $root 'ohne-git'
    foreach ($rel in @('lib/backlog.ps1', 'dev/backlog_show.ps1')) {
        $target = Join-Path $nogit $rel
        New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
        $source = Join-Path $PSScriptRoot '..' $rel
        if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination $target }
    }
    Test-Unreadable 'kein Haupt-Checkout' (Invoke-Script (Join-Path $nogit 'dev/backlog_show.ps1') @('-Urgent'))

    # --- volle Liste ---
    $list = @(
        '- [Story] 2026-01-03 | q | die Story Fertig ist es, wenn: es geht'
        '- [Fund] 2026-01-08 | q | junger Fund'
        '- [Fund] 2026-01-01 | q | alter Fund'
        '- [Fund, eilig] 2026-01-09 | q | der Eilfall'
    ) -join "`n"
    $r = Invoke-Script $Show @('-BacklogFile', (New-Backlog 'liste.md' "$prose$list`n"), '-Heute', '2026-01-11')
    $order = @('der Eilfall', 'alter Fund', 'junger Fund', 'die Story' | ForEach-Object { $r.out.IndexOf($_, [StringComparison]::Ordinal) })
    Check 'Liste: Eil zuerst, Funde alt vor jung, dann Stories' ($r.code -eq 0 -and $order[0] -ge 0 -and $order[0] -lt $order[1] -and $order[1] -lt $order[2] -and $order[2] -lt $order[3]) $r.out
    Check 'Liste: Alter in Tagen' ($r.out -match '10 Tage.*alter Fund' -and $r.out -match '3 Tage.*junger Fund') $r.out
    Check 'Liste: Prosa bleibt draussen' (-not $r.out.Contains('kein Eintrag')) $r.out
    $r = Invoke-Script $Show @('-BacklogFile', $missing)
    Check 'Liste: fehlende Datei gemeldet' ($r.code -eq 0 -and $r.out -match 'nicht lesbar') $r.out
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -eq 0) { Write-Host 'backlog_test: alles gruen' -ForegroundColor Green } else { Write-Host "backlog_test: $($script:failed) roter Fall/Faelle" -ForegroundColor Red }
exit $script:failed
