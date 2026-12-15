#Requires -Version 7.6
# mark_variant.ps1 -- markiert ein Vorschau-Bild als Variante einer Wahl (Charta 1; Skill /build-ui §2): ein lila Band oben ueber dem
# Bild ("VARIANTE A - <Text>", mit -Recommended dazu "EMPFOHLEN"), das Bild selbst bleibt ganz sichtbar darunter. Dazu ein
# PNG-Textblock mit dem Buchstaben, den die Sperre .claude/hooks/enforce_preview_review.ps1 liest (scripts/lib/preview_review.ps1).
# Ausgabe neben dem Bild als variante-<x>-<name>.png (Dateiname nennt die Variante); das Original bleibt. Danach ui-review und
# Vorschau-Stempel neu: das markierte Bild ist ein neues Bild.
# Nur Windows (System.Drawing). Test: scripts/dev/preview_review_stamp_test.ps1.
# Usage:  .\scripts\dev\mark_variant.ps1 -Path .local\vorschau\<name>\karte.png -Variant A -Text 'Datum vorn' [-Recommended]
# Exit 0 = geschrieben (Pfad in der Ausgabe); 1 = Fehler.
param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][ValidatePattern('^[A-H]$')][string]$Variant,
    [string]$Text = '',
    [switch]$Recommended
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\preview_review.ps1')
if (-not $IsWindows) { Write-Host 'mark_variant.ps1 braucht Windows (System.Drawing).' -ForegroundColor Red; exit 1 }
if ($Path -notmatch '(?i)\.png$' -or -not (Test-Path -LiteralPath $Path)) { Write-Host "Kein PNG: $Path" -ForegroundColor Red; exit 1 }
Add-Type -AssemblyName System.Drawing
$src = (Resolve-Path -LiteralPath $Path).Path
$v = $Variant.ToUpperInvariant()
$label = "VARIANTE $v" + $(if ($Text) { " $([char]0x2013) $Text" } else { '' }) + $(if ($Recommended) { "  $([char]0x2605) EMPFOHLEN" } else { '' })
$band = 90

$img = [System.Drawing.Image]::FromFile($src)
try {
    $bmp = New-Object System.Drawing.Bitmap $img.Width, ($img.Height + $band)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAliasGridFit'
        $g.Clear([System.Drawing.Color]::White)
        $g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml('#7C3AED'))), 0, 0, $img.Width, $band)
        $g.DrawImage($img, 0, $band, $img.Width, $img.Height)
        # Schrift 30 px fett; ein schmales Bild bekommt eine kleinere, statt den Text abzuschneiden.
        $size = 30.0
        do {
            $font = New-Object System.Drawing.Font 'Segoe UI', $size, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
            $w = $g.MeasureString($label, $font).Width
            if ($w -le $img.Width - 32 -or $size -le 12) { break }
            $size -= 2
        } while ($true)
        $y = ($band - $g.MeasureString($label, $font).Height) / 2
        $g.DrawString($label, $font, [System.Drawing.Brushes]::White, 16, $y)
    } finally { $g.Dispose() }
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
} finally { $img.Dispose() }

$name = [System.IO.Path]::GetFileName($src) -replace '(?i)^variante-[a-h]-', ''
$out = Join-Path (Split-Path $src -Parent) "variante-$($v.ToLowerInvariant())-$name"
[System.IO.File]::WriteAllBytes($out, (Add-PreviewVariantChunk $ms.ToArray() $v))
Write-Host "Markiert als Variante ${v}: $out" -ForegroundColor Green
exit 0
