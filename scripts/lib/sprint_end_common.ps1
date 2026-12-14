#Requires -Version 7.6
# sprint_end_common.ps1 -- gemeinsamer Unterbau der Sprint-Ende-Skripte (Abgleich, Karte, Entfernen, Archiv): Haupt-Checkout,
# Sprint und Start aus dem Stand, Archiv-Ort, Funde ins Backlog, git-Aufruf. Dot-sourcen.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_end.ps1')     # ConvertFrom-SprintEndStand, Test-SprintEndMark: ein Weg, den Stand zu lesen
. (Join-Path $PSScriptRoot 'sprint_start.ps1')   # Get-SprintMainRoot, Register, Read-SprintText
. (Join-Path $PSScriptRoot 'backlog.ps1')

$SprintCloseUtf8 = [System.Text.UTF8Encoding]::new($false)

function Invoke-SprintCloseGit([string]$Dir, [string[]]$GitArgs) {
    $out = @(& git -C $Dir -c core.quotepath=false @GitArgs 2>$null)
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = @($out | ForEach-Object { "$_" }) }
}

function Read-SprintCloseText([string]$File) {
    if (-not [System.IO.File]::Exists($File)) { return '' }
    return (Read-SprintText $File)
}

function Get-SprintCloseStandFile([string]$Main, [string]$StandFile) {
    if ($StandFile) { return $StandFile }
    return (Join-Path $Main '.claude\plans\leitung-stand.md')
}

# Sprint ('s12') und Start aus dem Stand. -Sprint ueberschreibt die Zeile "Sprint:". Wirft, wenn der gewaehlte Wert nicht die Form s<Zahl> hat:
# Ein geratener Sprint legte Archiv und Zahlen unter den falschen Namen.
function Get-SprintCloseInfo([string]$Main, [string]$StandFile, [string]$Sprint) {
    $stand = ConvertFrom-SprintEndStand (Read-SprintCloseText (Get-SprintCloseStandFile $Main $StandFile))
    $name = if ($Sprint) { $Sprint } else { "$($stand.Sprint)" }
    $name = $name.Trim().ToLowerInvariant()
    if ($name -cnotmatch '^s[0-9]{1,3}\z') { throw "Sprint nicht bestimmbar ('$name'): Zeile 'Sprint: S<Zahl>' im Stand oder -Sprint s<Zahl>." }
    return [pscustomobject]@{ Name = $name; Start = $stand.Start; Text = $stand.Text }
}

function Get-SprintCloseArchiveDir([string]$Main, [string]$Sprint) { return (Join-Path $Main ".local\sprint-archive\$Sprint") }

# Reihe <name>, <name>~2, ... im Archiv: Last = juengste vorhandene ($null ohne), Next = naechster freier Name. Zaehler mit ~, weil ein
# Plan selbst auf -2 enden darf.
function Get-SprintCloseArchiveSeries([string]$Destination) {
    $dir = Split-Path $Destination -Parent
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Destination); $ext = [System.IO.Path]::GetExtension($Destination)
    $last = $null
    for ($i = 1; ; $i++) {
        $file = if ($i -eq 1) { $Destination } else { Join-Path $dir "$base~$i$ext" }
        if (-not [System.IO.File]::Exists($file)) { return [pscustomobject]@{ Last = $last; Next = $file } }
        $last = $file
    }
}

# Kopie nach $Destination; weicht die juengste vorhandene Kopie ab, unter dem naechsten freien Namen. -> Pfad der Kopie mit gleichem Inhalt.
function Copy-SprintCloseArchiveFile([string]$Source, [string]$Destination) {
    $hash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
    [System.IO.Directory]::CreateDirectory((Split-Path $Destination -Parent)) | Out-Null
    $s = Get-SprintCloseArchiveSeries $Destination
    if ($s.Last -and (Get-FileHash -LiteralPath $s.Last -Algorithm SHA256).Hash -ceq $hash) { return $s.Last }
    [System.IO.File]::Copy($Source, $s.Next)
    if ((Get-FileHash -LiteralPath $s.Next -Algorithm SHA256).Hash -cne $hash) { throw "Kopie weicht ab: $($s.Next)" }
    return $s.Next
}

# Ausgabe eines Sprint-Ende-Laufs (Vergleich, Aufraeum-Karte) als <Name> im Archiv des Sprints; gleiche Regel wie Copy-SprintCloseArchiveFile.
# Die Uebergabe verlangt die Datei (sprint_end_archive.ps1). -> Pfad.
function Save-SprintCloseArchiveText([string]$Main, [string]$Sprint, [string]$Name, [string[]]$Lines) {
    $destination = Join-Path (Get-SprintCloseArchiveDir $Main (Get-SprintCloseInfo $Main '' $Sprint).Name) $Name
    [System.IO.Directory]::CreateDirectory((Split-Path $destination -Parent)) | Out-Null
    $text = (@($Lines) -join "`n") + "`n"
    $s = Get-SprintCloseArchiveSeries $destination
    # Gleicher Inhalt: keine neue Datei, aber die Zeit des Laufs, denn die Uebergabe zeigt sie als Zeitpunkt der Pruefung. Laesst sich
    # die Zeit nicht setzen (Datei gesperrt), wird eine neue Datei geschrieben: lieber eine Kopie mehr als eine falsche Zeit.
    if ($s.Last -and (Read-SprintText $s.Last) -ceq $text) {
        try { [System.IO.File]::SetLastWriteTime($s.Last, [datetime]::Now); return $s.Last } catch [System.IO.IOException], [System.UnauthorizedAccessException] { $null = $_ }
    }
    [System.IO.File]::WriteAllText($s.Next, $text, $SprintCloseUtf8)
    return $s.Next
}

# Private Liste geschuetzter Namen (Zweig, Ordner, Session-Kennung): bleibt ueber Sprints und steht ausserhalb des Repos, damit kein
# echter Name in Skript, Test oder Ablauf-Datei steht. Je Zeile "<name> | <grund>"; jede Zeile, die weder leer noch Kommentar ist, schuetzt.
$SprintCloseProtectedRel = '.local/protected-branches.txt'

# Eine Stand-Zeile mit dieser Marke schuetzt den Namen darin beim Aufraeumen; die Uebergabe traegt jede solche Zeile weiter.
$SprintCloseKeepMarks = 'bleibt:', 'Owner klärt:'

# -> $null, wenn die Liste fehlt, nicht lesbar ist oder keine sichtbare Zeile hat (0 Byte, nur BOM oder Leerraum: das Aufraeumen behaelt
# dann alles; "nichts geschuetzt" heisst eine Kommentar-Zeile wie "# keine"); sonst Lines und Names (Text vor dem ersten |, ohne | die
# ganze Zeile). Ein Objekt, weil eine leere Liste aus einer Funktion sonst als $null ankaeme.
function Read-SprintCloseProtected([string]$Main) {
    $file = Join-Path $Main $SprintCloseProtectedRel
    try {
        if (-not [System.IO.File]::Exists($file)) { return $null }
        $text = Read-SprintText $file
    } catch { return $null }
    $visible = @($text -split "\r?\n" | ForEach-Object { $_.Trim([char]0xFEFF).Trim() } | Where-Object { $_ })
    if (-not $visible.Count) { return $null }
    $lines = @($visible | Where-Object { -not $_.StartsWith('#') })
    $names = @($lines | ForEach-Object { ($_ -split '\|', 2)[0].Trim() } | Where-Object { $_ })
    return [pscustomobject]@{ Lines = $lines; Names = $names }
}

# Je Fund eine Zeile ueber backlog_add.ps1. Die Quelle bleibt in jedem Sprint gleich: So lehnt es eine noch offene Abweichung als
# doppelt ab. Rueckgabe: dessen Meldungen.
function Add-SprintCloseFindings([string[]]$Findings, [string]$Main, [string]$BacklogFile) {
    if (-not $BacklogFile) { $BacklogFile = Join-Path $Main '.local\BACKLOG.md' }
    $script = Join-Path $PSScriptRoot '..\dev\backlog_add.ps1'
    foreach ($f in $Findings) {
        $text = ($f -replace '[\p{Cc}\p{Zl}\p{Zp}]', ' ')
        if ($text.Length -gt 400) { $text = $text.Substring(0, 399) + '…' }
        & $script -Quelle 'sprint-end' -Text $text -BacklogFile $BacklogFile
        if ($LASTEXITCODE -ne 0) { throw 'Fund nicht ins Backlog geschrieben.' }
    }
}

# 0 = vollstaendig ohne Fund, 1 = Fund, 2 = unvollstaendig (geht vor: ein halber Lauf ist nie gruen).
function Get-SprintCloseExitCode([int]$Findings, [int]$Unreadable) {
    if ($Unreadable -gt 0) { return 2 }
    if ($Findings -gt 0) { return 1 }
    return 0
}
