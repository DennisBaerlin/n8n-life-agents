#Requires -Version 7.6
# backlog.ps1 -- das private Backlog (.local/BACKLOG.md im Haupt-Checkout) als Liste aus Ein-Zeilen-Eintraegen: Pfad,
# Zeilenformat, Anhaengen, Lesen, Windows-Hinweis. Dot-sourcen; Nutzer: scripts/dev/backlog_add.ps1 und backlog_show.ps1.
# Test: scripts/dev/backlog_test.ps1.
#
# Format (erkannt am Zeilenanfang, die Stelle in der Datei ist egal; alles andere dort bleibt unbeachtet):
#   - [Fund] 2026-01-31 | <Quelle> | <Text> [Bericht: <Verweis>]
#   - [Fund, eilig] 2026-01-31 | <Quelle> | <Text>
#   - [Story] 2026-01-31 | <Quelle> | <Text> Fertig ist es, wenn: <Satz>
# `[Bericht: <Verweis>]` kann am Ende jeder der drei Formen stehen.
# Offen ist, was dasteht: Erledigtes wird geloescht, `, eilig` faellt weg, sobald der Schaden gestoppt ist.

$script:BacklogLineRx = '^- \[(?<art>Fund|Story)(?<urgent>, eilig)?\] (?<date>\d{4}-\d{2}-\d{2}) \| (?<source>[^|]+?) \| (?<rest>.+?)\s*$'
$script:BacklogRestRx = '^(?<text>.*?)(?: Fertig ist es, wenn: (?<done>.*?))?(?: \[Bericht: (?<report>[^\[\]]*)\])?$'
$script:BacklogUtf8 = [System.Text.UTF8Encoding]::new($false)

function Get-BacklogFile([string]$Start = $PSScriptRoot) {
    $common = [string](& git -C $Start rev-parse --path-format=absolute --git-common-dir 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $common.Trim()) { throw "Haupt-Checkout nicht gefunden (git von $Start aus)" }
    return (Join-Path (Split-Path -Parent $common.Trim()) '.local' 'BACKLOG.md')
}

function ConvertFrom-BacklogLine([string]$Line) {
    if ($Line -notmatch $script:BacklogLineRx) { return $null }
    $m = $Matches
    return [pscustomobject]@{
        Art = $m.art; Urgent = [bool]$m.urgent; Date = $m.date; Source = $m.source.Trim()
        Text = [regex]::Match($m.rest, $script:BacklogRestRx).Groups['text'].Value
        Line = $Line.TrimEnd()
    }
}

# Teilen mit Schreibern (ReadWrite): ein gleichzeitiges Anhaengen stoert das Lesen nicht.
function Read-BacklogText([string]$File) {
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "Backlog nicht gefunden: $File" }
    $stream = [System.IO.FileStream]::new($File, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { return [System.IO.StreamReader]::new($stream, $script:BacklogUtf8).ReadToEnd() } finally { $stream.Dispose() }
}

function Read-BacklogEntries([string]$File) {
    foreach ($line in ((Read-BacklogText $File) -split "\r?\n")) {
        $entry = ConvertFrom-BacklogLine $line
        if ($entry) { $entry }
    }
}

# Ein Leser ohne Schreib-Freigabe (Editor, Virenscanner) sperrt kurz: ein paar Versuche, danach laut scheitern.
function Add-BacklogBytes([string]$File, [byte[]]$Bytes) {
    for ($try = 1; ; $try++) {
        try {
            $stream = [System.IO.FileStream]::new($File, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
            break
        } catch [System.IO.IOException] {
            if ($try -ge 10) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
    try { $stream.Write($Bytes, 0, $Bytes.Length) } finally { $stream.Dispose() }
}

# Haengt genau eine Zeile an und schreibt nie den Bestand neu. $false: dieselbe Sache (Art, Quelle, Text) steht schon offen,
# mindestens so dringlich. Die Datei wird nie angelegt: fehlt sie, ist der Pfad falsch.
function Add-BacklogLine([string]$File, [string]$Line) {
    $new = ConvertFrom-BacklogLine $Line
    if (-not $new) { throw "keine gueltige Backlog-Zeile: $Line" }
    $mutex = [System.Threading.Mutex]::new($false, 'Global\lifeagents-backlog')
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(30000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'Backlog seit 30 s von einer anderen Session belegt' }
        $text = Read-BacklogText $File
        foreach ($old in ($text -split "\r?\n" | ForEach-Object { ConvertFrom-BacklogLine $_ })) {
            if ($old -and $old.Art -eq $new.Art -and $old.Source -eq $new.Source -and $old.Text -eq $new.Text -and ($old.Urgent -or -not $new.Urgent)) { return $false }
        }
        $eol = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
        $lead = if ($text.Length -and -not $text.EndsWith("`n", [System.StringComparison]::Ordinal)) { $eol } else { '' }
        Add-BacklogBytes $File $script:BacklogUtf8.GetBytes($lead + $Line + $eol)
        return $true
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# Windows zeigt die Sprechblase als Benachrichtigung. Dispose nimmt sie wieder mit, deshalb bleibt der Prozess kurz am
# Leben. Ohne das Ereignis BalloonTipShown hat Windows sie nicht angenommen; ob jemand sie gesehen hat, sagt es nicht.
function Show-BacklogNotification([string]$Title, [string]$Text) {
    if (-not $IsWindows) { throw 'Windows-Hinweise gibt es nur unter Windows' }
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $icon = [System.Windows.Forms.NotifyIcon]::new()
    $state = @{ shown = $false }
    try {
        $icon.Icon = [System.Drawing.SystemIcons]::Warning
        $icon.add_BalloonTipShown({ $state.shown = $true })
        $icon.Visible = $true
        $icon.ShowBalloonTip(10000, $Title, $Text, [System.Windows.Forms.ToolTipIcon]::Warning)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt 5) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }
    } finally { $icon.Dispose() }
    if (-not $state.shown) { throw 'Windows hat den Hinweis nicht angenommen (kein Anzeige-Ereignis in 5 s)' }
}
