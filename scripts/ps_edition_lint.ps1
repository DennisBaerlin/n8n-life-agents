#Requires -Version 7.6
# ps_edition_lint.ps1 -- Windows PowerShell 5.1 kommt nicht zurueck (hartes Gate, Plan pwsh7 S7). Vier Regeln, je Zeile oder Datei:
#   start    Der alte Start der Windows-PowerShell (Programmname mit oder ohne .exe, der WindowsPowerShell-Ordner, `shell:` mit diesem
#            Namen in einem Workflow) steht als Start in einer Datei mit Befehlen. Gescannt werden *.ps1, *.psm1, *.sh, *.cmd, *.bat,
#            *.js, *.mjs, *.cjs, *.rs, *.yml, *.yaml, .claude/settings.json, launch.json, tauri.conf*.json und die Markdown-Dateien
#            unter .claude/skills, .claude/agents und .claude/commands. Der Programmname als Wort allein oder mit Schalter zaehlt,
#            `pwsh` und Zusammensetzungen wie "<name>-Block" nicht. In Markdown ist der Sprachname hinter drei Backticks (Play-Knopf)
#            und der Name in Backticks kein Start.
#   requires Jede *.ps1/*.psm1 traegt in den ersten fuenf Zeilen genau `#Requires -Version 7.6`, keine andere Version.
#   edition  Eine Weiche auf die Edition: der Edition-Name der Automatik-Variable (Desktop/Core) oder PSVersionTable.PSVersion.Major/.Minor.
#            Der Vergleich der ganzen Version mit der Mindest-Version (setup.cmd, setup_dev_env.ps1) ist keine Weiche.
#   muster   Eine Markierung ohne Treffer in derselben oder der naechsten Zeile ist verwaist (rot).
# Ausnahme einer Zeile: Erkennungs-Muster in Waechtern und Testdaten tragen die Markierung "ps-edition: muster" hinter einem Kommentarzeichen
#   (# oder // oder <!-- oder rem) in derselben oder der Zeile davor. Echter Code bekommt nie eine Ausnahme: entfernen, nicht markieren.
#   Ausgenommen mit Pruefung: Zeile `shell: <alter Name>` im Kopf (zwischen den ersten beiden ---) von .claude/skills/*/SKILL.md; das ist
#   der Werkzeugname des Skill-Systems, kein Start.
# Aufruf: .\scripts\ps_edition_lint.ps1 [Datei ...]     ohne Dateien alle getrackten Dateien (git ls-files)
#         .\scripts\ps_edition_lint.ps1 -Root <Baum>    alle Dateien unter dem Baum (nur fuer scripts/dev/ps_edition_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Docker.
# Keine Positionsbindung: pre-commit haengt die Dateinamen an, der erste duerfte sonst nicht in -Root landen.
[CmdletBinding(PositionalBinding = $false)]
param([string]$Root, [Parameter(ValueFromRemainingArguments)][string[]]$Files)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

# Der Name wird zusammengesetzt, damit dieses Skript sich nicht selbst trifft.
$ps = 'power' + 'shell'
$lead = '(?<![\w.\-/\\\[])'
$rules = @(
    @{ Id = 'start'; Rx = [regex]"(?:(?-i:$lead$ps)|(?i:(?<![\w.\-])$ps\.exe))(?=\s+-[A-Za-z])"; What = 'startet die Windows-PowerShell mit Schalter' }
    @{ Id = 'start'; Rx = [regex]"$lead$ps(?=[`"'``]|\s*$|\s*[,\])])"; What = 'nennt die Windows-PowerShell als Programm' }
    @{ Id = 'start'; Rx = [regex]"(?i)(?<![\w.\-])$ps\.exe"; What = 'nennt das Programm der Windows-PowerShell' }
    @{ Id = 'start'; Rx = [regex]"(?i)Windows$ps"; What = 'nennt den Ordner der Windows-PowerShell' }
    @{ Id = 'edition'; Rx = [regex]'(?i)\bPSEdition\b'; What = 'weicht nach Edition ab' }
    @{ Id = 'edition'; Rx = [regex]'(?i)\$PSVersionTable\.PSVersion\.(?:Major|Minor)\b'; What = 'weicht nach Teilen der Version ab' }
)
$marker = [regex]'(?:#|//|<!--|\brem)\s*ps-edition:\s*muster\b'
$fence = [regex]'^\s*(?:`{3,}|~{3,})[\w-]*\s*$'
$inlineName = [regex]"``$ps``"
$codeExt = '\.(?:ps1|psm1|sh|cmd|bat|js|mjs|cjs|rs|yml|yaml)$'
$jsonName = '(?:^|/)(?:\.claude/settings(?:\.local)?\.json|launch\.json|tauri\.conf[^/]*\.json)$'
$mdName = '^\.claude/(?:skills|agents|commands)/.+\.md$'
$skipPath = '^(?:docs/site/public/|packages/[^/]+/workflows/|\.claude/worktrees/)|(?:^|/)node_modules/'

if ($Root) {
    $top = (Resolve-Path $Root).Path
    $rels = @(Get-ChildItem $top -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($top.Length).TrimStart('\', '/').Replace('\', '/') } | Where-Object { $_ -notmatch '^\.git/' })
} elseif ($Files) {
    $top = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
    # Eine Datei ausserhalb des Repos behaelt ihren vollen Pfad (Combine liefert einen absoluten Pfad unveraendert).
    $t = $top.Replace('\', '/').TrimEnd('/') + '/'
    $rels = @($Files | ForEach-Object {
        $f = (Resolve-Path $_).Path.Replace('\', '/')
        if ($f.StartsWith($t, [StringComparison]::OrdinalIgnoreCase)) { $f.Substring($t.Length) } else { $f }
    })
} else {
    $top = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
    $rels = @(git -C $top -c core.quotepath=off ls-files)
}

$n = 0
foreach ($rel in $rels) {
    if ($rel -match $skipPath) { continue }
    $isPs = $rel -match '\.(?:ps1|psm1)$'
    $isMd = $rel -match $mdName
    if (-not ($rel -match $codeExt -or $rel -match $jsonName -or $isMd)) { continue }
    $path = [System.IO.Path]::Combine($top, $rel)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    $n++
    $lines = [System.IO.File]::ReadAllText($path, $u8).TrimStart([char]0xFEFF) -split "`r?`n"

    if ($isPs) {
        $req = @(for ($i = 0; $i -lt [Math]::Min(5, $lines.Count); $i++) { if ($lines[$i] -match '^\s*#Requires\s+-Version\s+(\S+)') { $Matches[1] } })
        if ($req -notcontains '7.6') { Fail "${rel}:1: [requires] '#Requires -Version 7.6' fehlt in den ersten fuenf Zeilen." }
        foreach ($v in $req) { if ($v -ne '7.6') { Fail "${rel}: [requires] '#Requires -Version $v' -> 7.6 (Mindest-Version des Projekts)." } }
    }

    $inHead = $false; $dashes = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $nr = $i + 1
        $marked = $marker.IsMatch($line) -or ($i -gt 0 -and $marker.IsMatch($lines[$i - 1]))
        $hit = $false
        $text = $line
        if ($isMd) {
            if ($fence.IsMatch($line)) { continue }
            $text = $inlineName.Replace($line, '')
        }
        # Kopf eines Skills: `shell:` mit dem alten Namen ist der Werkzeugname des Skill-Systems.
        if ($rel -match '^\.claude/skills/[^/]+/SKILL\.md$') {
            if ($line -match '^---\s*$') { $dashes++; $inHead = $dashes -eq 1 }
            if ($inHead -and $line -match "^shell:\s*$ps\s*$") { continue }
        }
        foreach ($r in $rules) {
            if (-not $r.Rx.IsMatch($text)) { continue }
            $hit = $true
            if ($marked) { continue }
            $hint = if ($r.Id -eq 'start') { "-> pwsh nehmen; beschreibt die Zeile nur das Muster (Waechter, Testdaten): 'ps-edition: muster' hinter einem Kommentarzeichen" }
                    else { '-> Weiche entfernen: es gibt nur noch pwsh 7.6' }
            Fail "${rel}:${nr}: [$($r.Id)] $($r.What) $hint"
            break
        }
        if ($marker.IsMatch($line) -and -not $hit -and -not ($i + 1 -lt $lines.Count -and ($rules | Where-Object { $_.Rx.IsMatch($(if ($isMd) { $inlineName.Replace($lines[$i + 1], '') } else { $lines[$i + 1] })) }))) {
            Fail "${rel}:${nr}: [muster] Markierung ohne Treffer in dieser und der naechsten Zeile -> entfernen."
        }
    }
}
if ($fails -eq 0) { Write-Host "ps_edition_lint: OK ($n Datei(en))" -ForegroundColor Green }
else { Write-Host "ps_edition_lint: $fails Fehler" -ForegroundColor Red }
exit $fails
