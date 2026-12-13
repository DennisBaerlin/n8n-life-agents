#Requires -Version 7.6
# preview_review.ps1 -- Vorschau-Stempel (Charta 1, Skill /ui-task §5): Eine Vorschau (Bilder, Vergleichs-Seite) geht erst an den
# Owner, wenn der Pruef-Agent ui-review sie gelesen hat. Stempel schreibt nur scripts/preview_review_stamp.ps1; die Sperre davor
# ist .claude/hooks/enforce_preview_review.ps1. Test: scripts/dev/preview_review_stamp_test.ps1.
#
# Vorschau-Datei = Bild oder HTML (Get-PreviewExtRx) in einem Vorschau-Ordner (Get-PreviewDirRx): .local/vorschau, .local/ui_review,
# .claude/plans und der Notizordner der Sitzungs-Gruppe (side-session-notes). Andere Dateien (Diagramme, Berichte) prueft die Sperre nicht.
# Stempel: .local/preview_review_stamps/<id>.json im Haupt-Checkout, {dir, reviewed_at, files:[{name, sha256}], report_sha256, findings},
# der Bericht daneben als <id>.report.md. Eine Datei ist gedeckt, wenn ein gueltiger Stempel ihre Pruefsumme nennt: Name und Ort
# zaehlen nicht, jede Aenderung am Inhalt braucht einen neuen Stempel. Schreibschutz des Ordners: dev_cycle_guard (5).
# ASCII-only: die Meldungen gehen als Hook-JSON hinaus (OEM-Codepage).
. (Join-Path $PSScriptRoot 'ui_text_review.ps1')

function Get-PreviewExtRx { '(?i)\.(png|jpe?g|gif|webp|svg|html?)$' }
function Get-PreviewImageExtRx { '(?i)\.(png|jpe?g|gif|webp|svg)$' }
function Get-PreviewDirRx { '(?i)([\\/]\.local[\\/](vorschau|ui_review)[\\/]|[\\/]\.claude[\\/]plans[\\/]|[\\/]side-session-notes[\\/])' }

function Test-PreviewFile([string]$Path) { return ($Path -match (Get-PreviewExtRx)) -and ($Path -replace '\\', '/' -match (Get-PreviewDirRx)) }

function Get-PreviewStampDir([string]$MainRoot) { Join-Path $MainRoot '.local\preview_review_stamps' }

# Meldungen gelten als erledigt mit "-> behoben", "-> begruendet: <Grund>" (wie der Laien-Stempel) oder "-> Wahl: <Empfehlung>"
# (Charta 1: als Wahl mit Empfehlung vorgelegt). '' = vollstaendig.
function Get-PreviewReportProblem([string[]]$Lines) {
    $lines = @($Lines | ForEach-Object { $_.Trim() })
    if (-not ($lines | Where-Object { $_ -match '^Gepr(ü|ue)ft:' })) { return "ohne Zeile 'Geprueft:' (Ausgabe des Pruef-Agenten ui-review)" }
    $findings = @(Get-UiTextReportFindings $lines)
    if ($findings.Count -eq 0 -and -not ($lines -contains 'Keine Meldung.')) { return "ohne Meldungen und ohne 'Keine Meldung.'" }
    $open = @($findings | Where-Object { $_ -notmatch '(→|->)\s*(behoben|begr(ü|ue)ndet:\s*\S.*|Wahl:\s*\S.*)$' })
    if ($open.Count -gt 0) { return "$($open.Count) Meldung(en) ohne '-> behoben', '-> begruendet: <Grund>' oder '-> Wahl: <Empfehlung>'" }
    return ''
}

# Vorschau-Dateien eines Ordners (rekursiv, ohne frueher\ mit alten Berichten).
function Get-PreviewDirFiles([string]$Dir) {
    @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match (Get-PreviewExtRx) -and $_.FullName -notmatch '[\\/]frueher[\\/]' } |
            Sort-Object { $_.FullName.ToLowerInvariant() })
}

function Read-PreviewStamps([string]$MainRoot) {
    $u8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-PreviewStampDir $MainRoot) -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try { $s = [System.IO.File]::ReadAllText($f.FullName, $u8) | ConvertFrom-Json } catch { continue }
        if ($s.files -and $s.report_sha256) { $s | Add-Member -NotePropertyName id -NotePropertyValue $f.BaseName -Force; $s }
    }
}

# Ein Stempel zaehlt nur nachrechenbar: Der Bericht <id>.report.md passt zum Hash und ist vollstaendig. Eine von Hand angelegte
# Datei ohne passenden Bericht deckt nichts.
function Test-PreviewStampValid([string]$MainRoot, $Stamp) {
    $report = Join-Path (Get-PreviewStampDir $MainRoot) "$($Stamp.id).report.md"
    if (-not (Test-Path -LiteralPath $report) -or [string]$Stamp.report_sha256 -ne (Get-UiTextFileHash $report)) { return $false }
    return (Get-PreviewReportProblem @([System.IO.File]::ReadAllLines($report, (New-Object System.Text.UTF8Encoding($false))))) -eq ''
}

# Pruefsummen aller gueltig gestempelten Vorschau-Dateien.
function Get-PreviewStampedHashes([string]$MainRoot) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($s in @(Read-PreviewStamps $MainRoot)) {
        if (-not (Test-PreviewStampValid $MainRoot $s)) { continue }
        foreach ($f in @($s.files)) { if ($f.sha256) { [void]$set.Add([string]$f.sha256) } }
    }
    return , $set
}

# Varianten-Marke (Charta 1, Owner: bei einer Wahl A/B/C... jedes Bild sichtbar markiert): scripts/dev/mark_variant.ps1 setzt das
# Band oben ins Bild und dazu einen PNG-Textblock "lifeagents-variant" mit dem Buchstaben; die Sperre liest nur den Textblock
# (das Band selbst ist fuer Menschen, Pixel prueft sie nicht). Dateiname: variante-<x>-<name>.png.
$script:PreviewVariantKey = 'lifeagents-variant'
function Get-PreviewCrc32([byte[]]$Bytes) {
    # [long] statt [uint32]: 0xFFFFFFFF ist in PowerShell das int -1 und laesst sich nicht nach uint32 wandeln.
    $crc = [long]4294967295
    foreach ($b in $Bytes) {
        $crc = $crc -bxor [long]$b
        for ($k = 0; $k -lt 8; $k++) { $crc = if ($crc -band 1) { ($crc -shr 1) -bxor [long]3988292384 } else { $crc -shr 1 } }
    }
    return $crc -bxor [long]4294967295
}
# PNG-Bytes mit dem Textblock direkt hinter IHDR (Signatur 8 + IHDR 25 Bytes); ein alter Block derselben Art bleibt nicht stehen.
function Add-PreviewVariantChunk([byte[]]$Png, [string]$Variant) {
    $data = [System.Text.Encoding]::Latin1.GetBytes($script:PreviewVariantKey + [char]0 + $Variant)
    $type = [System.Text.Encoding]::ASCII.GetBytes('tEXt')
    $len = [byte[]]@((($data.Length -shr 24) -band 255), (($data.Length -shr 16) -band 255), (($data.Length -shr 8) -band 255), ($data.Length -band 255))
    $c = Get-PreviewCrc32 ([byte[]]($type + $data))
    $crc = [byte[]]@((($c -shr 24) -band 255), (($c -shr 16) -band 255), (($c -shr 8) -band 255), ($c -band 255))
    return [byte[]]($Png[0..32] + $len + $type + $data + $crc + $Png[33..($Png.Length - 1)])
}
# Buchstabe der Varianten-Marke eines PNG, '' = keine. Liest Bloecke bis zum ersten Bilddaten-Block.
function Get-PreviewVariantMark([string]$Path) {
    if ($Path -notmatch '(?i)\.png$' -or -not (Test-Path -LiteralPath $Path)) { return '' }
    $b = [System.IO.File]::ReadAllBytes($Path)
    $key = $script:PreviewVariantKey + [char]0
    $i = 8
    while ($i + 12 -le $b.Length) {
        $len = ([int]$b[$i] -shl 24) -bor ([int]$b[$i + 1] -shl 16) -bor ([int]$b[$i + 2] -shl 8) -bor [int]$b[$i + 3]
        $type = [System.Text.Encoding]::ASCII.GetString($b, $i + 4, 4)
        if ($len -lt 0 -or $type -in 'IDAT', 'IEND' -or $i + 12 + $len -gt $b.Length) { break }
        if ($type -eq 'tEXt') {
            $data = [System.Text.Encoding]::Latin1.GetString($b, $i + 8, $len)
            if ($data.StartsWith($key, [System.StringComparison]::Ordinal)) { return $data.Substring($key.Length) }
        }
        $i += 12 + $len
    }
    return ''
}

# Buchstaben, die eine Karte zur Wahl stellt ("A", "B: ...", "Variante C"); erst ab zwei je Frage ist es eine Varianten-Wahl.
function Get-PreviewCardVariants($ToolInput) {
    $letters = @()
    foreach ($q in @($ToolInput.questions)) {
        $l = @(@($q.options) | ForEach-Object { if ([string]$_.label -cmatch '^\s*(?:Variante\s+)?([A-H])(?![\p{L}\p{N}])') { $Matches[1] } })
        if ($l.Count -ge 2) { $letters += $l }
    }
    return @($letters | Select-Object -Unique)
}

# Grund der Sperre fuer eine Varianten-Karte, '' = frei. $Files/$Dirs: die Vorschau-Dateien und -Ordner, die die Karte nennt.
function Get-PreviewVariantProblem($ToolInput, [string[]]$Files, [string[]]$Dirs) {
    $letters = @(Get-PreviewCardVariants $ToolInput)
    if ($letters.Count -lt 2) { return '' }
    $fix = "Jedes Wahl-Bild markieren: .\scripts\dev\mark_variant.ps1 -Path <bild> -Variant <X> -Text '<kurz>' [-Recommended] (Band oben im Bild, Datei variante-<x>-<name>.png), danach /pruefung-sicht und Vorschau-Stempel neu, und den Ordner oder die Bilder in der Karte nennen."
    $images = @($Files | Where-Object { $_ -match (Get-PreviewImageExtRx) })
    $folderImages = @($Dirs | ForEach-Object { Get-PreviewDirFiles $_ | Where-Object { $_.Name -match (Get-PreviewImageExtRx) } | ForEach-Object { $_.FullName } })
    $talksImages = (@(Get-PreviewStrings $ToolInput) -join "`n") -match '(?i)\b(Bild|Bilder|Variante|Varianten|Vorschau)\b'
    if ($images.Count -eq 0 -and $folderImages.Count -eq 0) {
        if (-not $talksImages) { return '' }
        return "VARIANTEN OHNE MARKE: Die Karte stellt $($letters -join ', ') zur Wahl und spricht von Bildern, nennt aber keine Vorschau-Datei und keinen Vorschau-Ordner; so weiss der Owner nicht, welches Bild welche Variante ist. $fix"
    }
    $marks = @{}
    foreach ($f in $images) {
        $m = Get-PreviewVariantMark $f
        if (-not $m) { return "VARIANTEN OHNE MARKE: $(Split-Path $f -Leaf) traegt keine Varianten-Marke, die Karte stellt aber $($letters -join ', ') zur Wahl. $fix" }
        if ((Split-Path $f -Leaf) -notmatch "(?i)variante-$([regex]::Escape($m))(?![a-z0-9])") { return "VARIANTEN OHNE MARKE: $(Split-Path $f -Leaf) ist als Variante $m markiert, der Dateiname nennt sie nicht (variante-$($m.ToLowerInvariant())-...). $fix" }
        $marks[$m] = $true
    }
    foreach ($f in $folderImages) { $m = Get-PreviewVariantMark $f; if ($m) { $marks[$m] = $true } }
    $missing = @($letters | Where-Object { -not $marks.ContainsKey($_) })
    if ($missing.Count -gt 0) { return "VARIANTEN OHNE MARKE: Fuer Variante $($missing -join ', ') der Karte gibt es in den genannten Bildern keine markierte Fassung. $fix" }
    return ''
}

# Alle Text-Werte einer Werkzeug-Eingabe (Karten-Fragen, Optionen, Vorschau-Felder).
function Get-PreviewStrings($Node) {
    if ($null -eq $Node) { return }
    if ($Node -is [string]) { return $Node }
    if ($Node -is [System.Collections.IEnumerable]) { foreach ($n in $Node) { Get-PreviewStrings $n }; return }
    if ($Node -is [pscustomobject]) { foreach ($p in $Node.PSObject.Properties) { Get-PreviewStrings $p.Value } }
}

function Resolve-PreviewPath([string]$Path, [string]$Cwd, [string]$MainRoot) {
    # Satzzeichen nur hinten abschneiden: vorn beginnt ein relativer Pfad mit '.local'.
    $p = $Path.Trim().Trim('`', '"', "'", '<', '>', '(', ')').TrimEnd('.', ',', ';', ':')
    if (-not $p) { return $null }
    if ([System.IO.Path]::IsPathRooted($p)) { if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path } else { return $null } }
    foreach ($root in @($Cwd, $MainRoot)) {
        if (-not $root) { continue }
        $abs = Join-Path $root $p
        if (Test-Path -LiteralPath $abs) { return (Resolve-Path -LiteralPath $abs).Path }
    }
    return $null
}

# Grund der Sperre fuer einen Werkzeug-Aufruf, '' = frei.
#   SendUserFile, mcp__claude-artifacts__publish_files: jede Vorschau-Datei braucht einen Stempel; SendUserFile mit einer HTML-Vorschau
#     braucht dazu mindestens ein Vorschau-Bild im selben Aufruf (relativ verlinkte Bilder zeigt die App beim Owner nicht).
#   AskUserQuestion: jede Vorschau-Datei und jeder Vorschau-Ordner, den die Karte nennt, ist gestempelt (Ordner: alle Bilder darin);
#     stellt sie Varianten zur Wahl, tragen die Bilder dazu die Varianten-Marke (Get-PreviewVariantProblem).
function Get-PreviewDenyReason([string]$ToolName, $ToolInput, [string]$Cwd, [string]$MainRoot) {
    $files = @(); $dirs = @()
    switch -Regex ($ToolName) {
        '^SendUserFile$' { $files = @($ToolInput.files | ForEach-Object { [string]$_ }) }
        '^mcp__claude-artifacts__publish_files$' { $files = @($ToolInput.files | ForEach-Object { [string]$_.path } | Where-Object { $_ }) }
        '^AskUserQuestion$' {
            $rx = '(?i)(?:[A-Za-z]:)?[^\s"''`()<>|*?\[\]]*?(?:\.local[\\/](?:vorschau|ui_review)|side-session-notes|\.claude[\\/]plans)[\\/][^\s"''`()<>|*?\[\]]*'
            foreach ($t in @(Get-PreviewStrings $ToolInput)) {
                foreach ($m in [regex]::Matches($t, $rx)) {
                    $abs = Resolve-PreviewPath $m.Value $Cwd $MainRoot
                    if (-not $abs) { continue }
                    if (Test-Path -LiteralPath $abs -PathType Container) { $dirs += $abs } else { $files += $abs }
                }
            }
        }
        default { return '' }
    }
    $previews = @()
    foreach ($f in $files) {
        $abs = Resolve-PreviewPath $f $Cwd $MainRoot
        if ($abs -and (Test-PreviewFile $abs)) { $previews += $abs }
    }
    foreach ($d in $dirs) {
        if (-not (($d + '\') -replace '\\', '/' -match (Get-PreviewDirRx))) { continue }
        $previews += @(Get-PreviewDirFiles $d | Where-Object { $_.Name -match (Get-PreviewImageExtRx) } | ForEach-Object { $_.FullName })
    }
    if ($ToolName -eq 'AskUserQuestion') {
        $previewDirs = @($dirs | Where-Object { ($_ + '\') -replace '\\', '/' -match (Get-PreviewDirRx) })
        $v = Get-PreviewVariantProblem $ToolInput @($files | Where-Object { $_ -and (Test-PreviewFile $_) }) $previewDirs
        if ($v) { return $v }
    }
    if ($previews.Count -eq 0) { return '' }

    if ($ToolName -eq 'SendUserFile') {
        $html = @($previews | Where-Object { $_ -match '(?i)\.html?$' })
        $img = @($previews | Where-Object { $_ -match (Get-PreviewImageExtRx) })
        if ($html.Count -gt 0 -and $img.Count -eq 0) {
            return "HTML-VORSCHAU OHNE BILDER: $(Split-Path $html[0] -Leaf) geht nur zusammen mit den PNG-Dateien der Vorschau im selben SendUserFile-Aufruf; relativ verlinkte Bilder zeigt die App beim Owner nicht an, und Bild-Karten-Texte legst du nur als gerendertes Bild vor (Skill /ui-task §6). Die PNGs mit in files aufnehmen."
        }
    }
    $stamped = Get-PreviewStampedHashes $MainRoot
    $missing = @($previews | Where-Object { -not $stamped.Contains((Get-UiTextFileHash $_)) })
    if ($missing.Count -eq 0) { return '' }
    $dir = Split-Path $missing[0] -Parent
    $names = (@($missing | Select-Object -First 3 | ForEach-Object { Split-Path $_ -Leaf }) -join ', ') + $(if ($missing.Count -gt 3) { " und $($missing.Count - 3) weitere" } else { '' })
    return "VORSCHAU OHNE LAIEN-PRUEFUNG: $names hat keinen Vorschau-Stempel (Charta 1: vor jeder Vorlage, auch nach einem Owner-Wunsch, liest ui-review die Varianten als Bilder). Beheben: Pruefung Sicht (/pruefung-sicht) mit dem Ordner $dir, Ergebnis nach $dir\bericht.md, je Meldung '-> behoben', '-> begruendet: <Grund>' oder '-> Wahl: <Empfehlung>', dann .\scripts\preview_review_stamp.ps1 -Dir `"$dir`". Geaenderte Bilder brauchen einen neuen Stempel. Nicht umgehen."
}
