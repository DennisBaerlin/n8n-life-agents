#Requires -Version 7.6
# sprint_abschluss.ps1 -- gemeinsamer Unterbau der Sprint-Ende-Skripte (scripts/dev/sprint_abschluss_*.ps1): Haupt-Checkout,
# Sprint und Start aus dem Stand, Archiv-Ort, Funde ins Backlog, git-Aufruf. Dot-sourcen.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_end.ps1')     # ConvertFrom-SprintEndStand, Test-SprintEndMark: ein Weg, den Stand zu lesen
. (Join-Path $PSScriptRoot 'sprint_start.ps1')   # Get-SprintMainRoot, Register, Read-SprintText
. (Join-Path $PSScriptRoot 'backlog.ps1')

$AbschlussUtf8 = [System.Text.UTF8Encoding]::new($false)

function Invoke-AbschlussGit([string]$Dir, [string[]]$GitArgs) {
    $out = @(& git -C $Dir -c core.quotepath=false @GitArgs 2>$null)
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = @($out | ForEach-Object { "$_" }) }
}

function Read-AbschlussText([string]$File) {
    if (-not [System.IO.File]::Exists($File)) { return '' }
    return (Read-SprintText $File)
}

function Get-AbschlussStandFile([string]$Main, [string]$StandFile) {
    if ($StandFile) { return $StandFile }
    return (Join-Path $Main '.claude\plans\leitung-stand.md')
}

# Sprint ('s12') und Start aus dem Stand. -Sprint ueberschreibt die Zeile "Sprint:". Wirft, wenn der gewaehlte Wert nicht die Form s<Zahl> hat:
# Ein geratener Sprint legte Archiv und Zahlen unter den falschen Namen.
function Get-AbschlussSprint([string]$Main, [string]$StandFile, [string]$Sprint) {
    $stand = ConvertFrom-SprintEndStand (Read-AbschlussText (Get-AbschlussStandFile $Main $StandFile))
    $name = if ($Sprint) { $Sprint } else { "$($stand.Sprint)" }
    $name = $name.Trim().ToLowerInvariant()
    if ($name -cnotmatch '^s[0-9]{1,3}\z') { throw "Sprint nicht bestimmbar ('$name'): Zeile 'Sprint: S<Zahl>' im Stand oder -Sprint s<Zahl>." }
    return [pscustomobject]@{ Name = $name; Start = $stand.Start; Text = $stand.Text }
}

function Get-AbschlussArchivDir([string]$Main, [string]$Sprint) { return (Join-Path $Main ".local\sprint-archiv\$Sprint") }

# Je Fund eine Zeile ueber backlog_add.ps1. Die Quelle bleibt in jedem Sprint gleich: So lehnt es eine noch offene Abweichung als
# doppelt ab. Rueckgabe: dessen Meldungen.
function Add-AbschlussFunde([string[]]$Funde, [string]$Main, [string]$BacklogFile) {
    if (-not $BacklogFile) { $BacklogFile = Join-Path $Main '.local\BACKLOG.md' }
    $script = Join-Path $PSScriptRoot '..\dev\backlog_add.ps1'
    foreach ($f in $Funde) {
        $text = ($f -replace '[\p{Cc}\p{Zl}\p{Zp}]', ' ')
        if ($text.Length -gt 400) { $text = $text.Substring(0, 399) + '…' }
        & $script -Quelle 'sprint-abschluss' -Text $text -BacklogFile $BacklogFile
        if ($LASTEXITCODE -ne 0) { throw 'Fund nicht ins Backlog geschrieben.' }
    }
}

# 0 = vollstaendig ohne Fund, 1 = Fund, 2 = unvollstaendig (geht vor: ein halber Lauf ist nie gruen).
function Get-AbschlussExit([int]$Funde, [int]$Unlesbar) {
    if ($Unlesbar -gt 0) { return 2 }
    if ($Funde -gt 0) { return 1 }
    return 0
}
