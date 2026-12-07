#Requires -Version 7.6
# ps_edition_lint.ps1 -- die alte Edition (5.1) kommt nicht zurueck (hartes Gate, Plan pwsh7 S7). Fuenf Regeln, je Zeile oder Datei:
#   start    Der alte Start (Programmname mit oder ohne .exe, der Ordner der alten Edition, `shell:` mit diesem Namen in einem
#            Workflow) steht als Start in einer Datei mit Befehlen. Gescannt werden *.ps1, *.psm1, *.sh, *.cmd, *.bat,
#            *.js, *.mjs, *.cjs, *.rs, *.yml, *.yaml, .claude/settings.json, launch.json, tauri.conf*.json und die Markdown-Dateien
#            unter .claude/skills, .claude/agents und .claude/commands. Der Programmname als Wort allein oder mit Schalter zaehlt,
#            `pwsh` und Zusammensetzungen wie "<name>-Block" nicht. In Markdown ist der Sprachname hinter drei Backticks (Play-Knopf)
#            und der Name in Backticks kein Start.
#   requires Jede *.ps1/*.psm1 traegt in den ersten fuenf Zeilen genau `#Requires -Version 7.6`, keine andere Version.
#   edition  Eine Weiche auf die Edition: der Edition-Name der Automatik-Variable (Desktop/Core) oder PSVersionTable.PSVersion.Major/.Minor.
#            Der Vergleich der ganzen Version mit der Mindest-Version (setup.cmd, setup_dev_env.ps1) ist keine Weiche.
#   mention  Eine Erwaehnung der alten Edition in Kommentaren und Doku: der Programmname mit .exe, "Windows" vor dem Namen der Shell,
#            der Name mit Versionsnummer 5 (auch die Kurzform des Namens). Gescannt wird alles aus `start` plus *.md, *.sql, *.toml, *.psd1,
#            .editorconfig, .gitattributes und .gitignore, ohne die erzeugte Site. Eine Stelle, die die Erwaehnung braucht (Muster oder
#            eine Doku, die erklaert, warum pwsh noetig ist), traegt die Markierung samt Grund: "ps-edition: muster -- <Grund>".
#   muster   Eine Markierung ohne Treffer in derselben oder der naechsten Zeile ist verwaist (rot).
# Ausnahme einer Zeile: Erkennungs-Muster in Waechtern und Testdaten tragen die Markierung "ps-edition: muster" hinter einem Kommentarzeichen
#   (# oder // oder <!-- oder rem) in derselben oder der Zeile davor; bei `mention` zusaetzlich " -- <Grund>". Die Markierung deckt auch
#   `edition`. Echter Code bekommt nie eine Ausnahme: entfernen, nicht markieren.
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
    @{ Id = 'start'; Rx = [regex]"(?:(?-i:$lead$ps)|(?i:(?<![\w.\-])$ps\.exe))(?=\s+-[A-Za-z])"; What = 'startet die alte Edition mit Schalter' }
    @{ Id = 'start'; Rx = [regex]"$lead$ps(?=[`"'``]|\s*$|\s*[,\])])"; What = 'nennt die alte Edition als Programm' }
    @{ Id = 'start'; Rx = [regex]"(?i)(?<![\w.\-])$ps\.exe"; What = 'nennt das Programm der alten Edition' }
    @{ Id = 'start'; Rx = [regex]"(?i)Windows$ps"; What = 'nennt den Ordner der alten Edition' }
    @{ Id = 'edition'; Rx = [regex]'(?i)\bPSEdition\b'; What = 'weicht nach Edition ab' }
    @{ Id = 'edition'; Rx = [regex]'(?i)\$PSVersionTable\.PSVersion\.(?:Major|Minor)\b'; What = 'weicht nach Teilen der Version ab' }
)
$mentionRules = @(
    @{ Id = 'mention'; Rx = [regex]"(?i)Windows[\s-]*$ps"; What = 'erwaehnt die Windows-Edition der Shell' }
    @{ Id = 'mention'; Rx = [regex]"(?i)\b$ps[\s-]?5(?:\.\d+)?\b"; What = 'erwaehnt die Shell mit Versionsnummer 5' }
    @{ Id = 'mention'; Rx = [regex]'\b(?-i:PS)[\s-]?5(?:\.\d+)?\b'; What = 'erwaehnt die Kurzform mit Versionsnummer 5' }
    @{ Id = 'mention'; Rx = [regex]"(?i)(?<![\w.\-])$ps\.exe"; What = 'erwaehnt das Programm der alten Edition' }
)
$pre = [regex]"(?i)$ps|PSEd(?:)ition|PSVersionTable|\bPS[\s-]?5|ps-edition"
$marker = [regex]'(?:#|//|<!--|\brem)\s*ps-edition:\s*muster\b'
$markerReason = [regex]'ps-edition:\s*muster\s+--\s+[^\s>-]'
$fence = [regex]'^\s*(?:`{3,}|~{3,})[\w-]*\s*$'
$inlineName = [regex]"``$ps``"
$codeExt = '\.(?:ps1|psm1|sh|cmd|bat|js|mjs|cjs|rs|yml|yaml)$'
$jsonName = '(?:^|/)(?:\.claude/settings(?:\.local)?\.json|launch\.json|tauri\.conf[^/]*\.json)$'
$skillMd = '^\.claude/(?:skills|agents|commands)/.+\.md$'
$docExt = '(?:\.(?:md|sql|toml|psd1)|(?:^|/)\.(?:editorconfig|gitattributes|gitignore))$'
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
    if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] ps_edition_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 }
}

$n = 0
foreach ($rel in $rels) {
    if ($rel -match $skipPath) { continue }
    $isPs = $rel -match '\.(?:ps1|psm1)$'
    $isSkill = $rel -match $skillMd
    $inCode = $rel -match $codeExt -or $rel -match $jsonName -or $isSkill
    $inDoc = $inCode -or $rel -match $docExt
    if (-not $inDoc) { continue }
    $path = [System.IO.Path]::Combine($top, $rel)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    $n++
    $raw = [System.IO.File]::ReadAllText($path, $u8).TrimStart([char]0xFEFF)
    $lines = $raw -split "`r?`n"

    if ($isPs) {
        $req = @(for ($i = 0; $i -lt [Math]::Min(5, $lines.Count); $i++) { if ($lines[$i] -match '^\s*#Requires\s+-Version\s+(\S+)') { $Matches[1] } })
        if ($req -notcontains '7.6') { Fail "${rel}:1: [requires] '#Requires -Version 7.6' fehlt in den ersten fuenf Zeilen." }
        foreach ($v in $req) { if ($v -ne '7.6') { Fail "${rel}: [requires] '#Requires -Version $v' -> 7.6 (Mindest-Version des Projekts)." } }
    }

    # Die meisten Dateien nennen nichts davon: ein Vorlauf ueber den ganzen Text spart die Zeilenschleife (gemessen: sonst ueber eine Minute).
    if (-not $pre.IsMatch($raw)) { continue }
    # Je Zeile die erste Regel, die trifft (oder $null). Erst danach zaehlt die Markierung, damit eine verwaiste erkennbar ist.
    $applicable = @(if ($inCode) { $rules }) + @($mentionRules)
    $hits = New-Object 'object[]' $lines.Count
    $isMark = New-Object 'bool[]' $lines.Count
    $cand = New-Object 'System.Collections.Generic.List[int]'
    $dashes = 0
    $isSkillMain = $rel -match '^\.claude/skills/[^/]+/SKILL\.md$'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($isSkillMain -and $line.StartsWith('---')) { $dashes++ }
        if (-not $pre.IsMatch($line)) { continue }
        $text = $line
        if ($rel -match '\.md$') {
            if ($fence.IsMatch($line)) { continue }
            if ($isSkill) { $text = $inlineName.Replace($line, '') }
        }
        # Kopf eines Skills: `shell:` mit dem alten Namen ist der Werkzeugname des Skill-Systems.
        if ($isSkillMain -and $dashes -eq 1 -and $line -match "^shell:\s*$ps\s*$") { continue }
        $isMark[$i] = $marker.IsMatch($line)
        foreach ($r in $applicable) { if ($r.Rx.IsMatch($text)) { $hits[$i] = $r; break } }
        if ($hits[$i] -or $isMark[$i]) { $cand.Add($i) }
    }
    foreach ($i in $cand) {
        $nr = $i + 1
        $own = $isMark[$i]
        $above = $i -gt 0 -and $isMark[$i - 1]
        $hit = $hits[$i]
        if ($hit) {
            if ($own -or $above) {
                $markLine = if ($own) { $lines[$i] } else { $lines[$i - 1] }
                if ($hit.Id -eq 'mention' -and -not $markerReason.IsMatch($markLine)) {
                    Fail "${rel}:${nr}: [mention] Markierung ohne Grund -> 'ps-edition: muster -- <Grund>'."
                }
                continue
            }
            $hint = switch ($hit.Id) {
                'start' { "-> pwsh nehmen; beschreibt die Zeile nur das Muster (Waechter, Testdaten): 'ps-edition: muster' hinter einem Kommentarzeichen" }
                'edition' { '-> Weiche entfernen: es gibt nur noch pwsh 7.6' }
                default { "-> Erwaehnung entfernen; braucht die Stelle sie wirklich (Muster, Doku): 'ps-edition: muster -- <Grund>' hinter einem Kommentarzeichen" }
            }
            Fail "${rel}:${nr}: [$($hit.Id)] $($hit.What) $hint"
        } elseif ($own -and -not ($i + 1 -lt $lines.Count -and $hits[$i + 1])) {
            Fail "${rel}:${nr}: [muster] Markierung ohne Treffer in dieser und der naechsten Zeile -> entfernen."
        }
    }
}
if ($fails -eq 0) { Write-Host "ps_edition_lint: OK ($n Datei(en))" -ForegroundColor Green }
else { Write-Host "ps_edition_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
