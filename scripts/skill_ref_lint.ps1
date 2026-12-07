#Requires -Version 7.6
# skill_ref_lint.ps1 -- jeder Verweis /name auf einen Skill fuehrt zu .claude/skills/<name>/ (hartes Gate). Wird ein
# Skill umbenannt oder geloescht, zeigen Anleitungen und Hook-Meldungen sonst still ins Leere.
# Geprueft: alle CLAUDE.md, AGENTS.md, die Ablauf-Dokumente sessions.md und ui.md, .claude/{agents,rules,hooks} und
# .claude/skills/*/SKILL.md. Die uebrige Referenz-Doku nennt vor allem Web-Pfade und bliebe nur Ausnahmeliste.
# Dazu je Skill-Ordner: SKILL.md vorhanden, `name:` im Kopf = Ordnername. Kein Verweis ist ein /wort in einem Pfad,
# einer URL oder Aufzaehlung (a/b). Ein /wort ohne Skill steht in $Allow; eine Ausnahme, die nirgends mehr vorkommt
# oder selbst ein Skill ist, ist rot.
# Dazu je Agenten-Datei .claude/agents/<name>.md (Kopf-Felder: https://code.claude.com/docs/en/sub-agents): `name:` =
# Dateiname, `description:` (<= 300 Zeichen, steht in jeder Session im Kontext), explizites `model:`, keine
# Schreib-Werkzeuge (`tools:` ohne sie oder `disallowedTools:` mit allen), kein `memory:` (laege im oeffentlichen Repo),
# <= 10 KB, und eine CLAUDE.md oder SKILL.md nennt `<name>` -- sonst faellt eine Umbenennung nicht auf.
# Aufruf: .\scripts\skill_ref_lint.ps1 [-Root <Baum>] [-Allow a,b]   (-Root/-Allow nur fuer scripts/dev/skill_ref_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Docker.
param([string]$Root, [string]$Allow = (@(
            'clear', 'code-review', 'doctor',                          # eingebaut in Claude Code
            'costs', 'notfall', 'reminders',                           # Befehle des Telegram-Bots
            'healthz', 'list', 'publish', 'webhook', 'webhook-waiting-telegram'   # Web-Pfade
        ) -join ','))
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }
function Rel([string]$p) { $p.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/') }

$skillRoot = Join-Path $Root '.claude/skills'
$skills = @()
if (Test-Path $skillRoot) { $skills = @(Get-ChildItem $skillRoot -Directory) }
foreach ($s in $skills) {
    $md = Join-Path $s.FullName 'SKILL.md'
    if (-not (Test-Path -LiteralPath $md)) { Fail ".claude/skills/$($s.Name): Ordner ohne SKILL.md"; continue }
    $head = [regex]::Match([System.IO.File]::ReadAllText($md, $u8), '\A---\r?\n(?s)(.*?)\r?\n---').Groups[1].Value
    $name = [regex]::Match($head, '(?m)^name:[ \t]*([^\r\n]*?)[ \t]*\r?$')
    if (-not $name.Success) { Fail ".claude/skills/$($s.Name)/SKILL.md: kein name: im Kopf" }
    elseif ($name.Groups[1].Value -cne $s.Name) { Fail ".claude/skills/$($s.Name)/SKILL.md: name '$($name.Groups[1].Value)' weicht vom Ordnernamen ab" }
}

$agents = @()
$agentRoot = Join-Path $Root '.claude/agents'
if (Test-Path $agentRoot) { $agents = @(Get-ChildItem $agentRoot -Recurse -File -Filter '*.md') }
$writeTools = 'Edit', 'Write', 'NotebookEdit'
function Get-HeadValue([string]$Head, [string]$Key) { [regex]::Match($Head, "(?m)^${Key}:[ \t]*([^\r\n]*?)[ \t]*\r?$").Groups[1].Value }
foreach ($a in $agents) {
    $rel = Rel $a.FullName
    $text = [System.IO.File]::ReadAllText($a.FullName, $u8)
    $head = [regex]::Match($text, '\A---\r?\n(?s)(.*?)\r?\n---').Groups[1].Value
    $name = Get-HeadValue $head 'name'
    if ($name -cne $a.BaseName) { Fail "${rel}: name '$name' weicht vom Dateinamen ab" }
    $desc = Get-HeadValue $head 'description'
    if (-not $desc -or $desc -match '^[>|]' -or $desc.Length -gt 300) { Fail "${rel}: description fehlt, ist mehrzeilig oder > 300 Zeichen" }
    if (@('sonnet', 'opus', 'haiku', 'fable') -cnotcontains (Get-HeadValue $head 'model')) { Fail "${rel}: kein model: (sonnet|opus|haiku|fable) im Kopf" }
    $tools = @((Get-HeadValue $head 'tools') -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $denied = @((Get-HeadValue $head 'disallowedTools') -split ',' | ForEach-Object { $_.Trim() })
    # Nur die Komma-Schreibweise: Klammern, Anfuehrungszeichen oder '*' liessen ein Schreib-Werkzeug unerkannt durch.
    $odd = @(@($tools) + @($denied) | Where-Object { $_ -and $_ -notmatch '^\w+$' })
    if ($odd.Count) { Fail "${rel}: Werkzeug-Liste nur als 'Name, Name' ($($odd -join ' '))" }
    if ($tools.Count) { $open = @($writeTools | Where-Object { $tools -ccontains $_ }) }
    else { $open = @($writeTools | Where-Object { $denied -cnotcontains $_ }) }
    if ($open.Count) { Fail "${rel}: Schreib-Werkzeug offen ($($open -join ', ')) -> tools: ohne sie oder disallowedTools: mit allen" }
    if ($head -match '(?m)^memory:') { Fail "${rel}: memory: legt ein Agenten-Gedaechtnis ins oeffentliche Repo" }
    if ($u8.GetByteCount($text.Replace("`r", '')) -gt 10KB) { Fail "${rel}: > 10 KB" }
}

# CLAUDE.md liegen in jedem Ordner: nur die getrackten (ohne .git, im Wegwerf-Baum, alle).
$files = @()
if (Test-Path (Join-Path $Root '.git')) { $files = @(git -C $Root ls-files -- 'CLAUDE.md' '*/CLAUDE.md' | ForEach-Object { Join-Path $Root $_ }); if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] skill_ref_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 } }
else { $files = @(Get-ChildItem $Root -Recurse -File -Filter 'CLAUDE.md' | ForEach-Object { $_.FullName }) }
$callerText = (@($files) + @($skills | ForEach-Object { Join-Path $_.FullName 'SKILL.md' }) |
        Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { [System.IO.File]::ReadAllText($_, $u8) }) -join "`n"
foreach ($a in $agents) {
    if (-not $callerText.Contains('`' + $a.BaseName + '`')) { Fail "$(Rel $a.FullName): kein Aufrufer (keine CLAUDE.md und kein Skill nennt ``$($a.BaseName)``)" }
}
foreach ($rel in 'AGENTS.md', 'docs/reference/sessions.md', 'docs/reference/ui.md') {
    $p = Join-Path $Root $rel
    if (Test-Path -LiteralPath $p) { $files += $p }
}
foreach ($dir in '.claude/agents', '.claude/rules', '.claude/hooks') {
    $d = Join-Path $Root $dir
    if (Test-Path $d) { $files += @(Get-ChildItem $d -Recurse -File | ForEach-Object { $_.FullName }) }
}
$files += @($skills | ForEach-Object { Join-Path $_.FullName 'SKILL.md' } | Where-Object { Test-Path -LiteralPath $_ })

# Davor darf nichts stehen, das aus dem '/' einen Pfadteil macht (Wort, Punkt, Variable, Glob "*/", "a"/b, <x>/y);
# dahinter kein weiterer Pfadteil und keine Dateiendung. "**/name**" (fett) zaehlt.
$refRx = [regex]'(?<![\w./\\:<>$~}=@#%+\-])(?<![^*]\*)(?<![\w)]["''])/([a-z][a-z0-9]*(?:[-_][a-z0-9]+)*)(?![\w/\\=-]|\.\w)'
$allowed = @($Allow -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$names = @($skills | ForEach-Object { $_.Name })
$used = @{}
$refs = 0
foreach ($file in $files) {
    $n = 0
    foreach ($line in [System.IO.File]::ReadAllLines($file, $u8)) {
        $n++
        foreach ($m in $refRx.Matches($line)) {
            $ref = $m.Groups[1].Value
            $refs++
            if ($names -ccontains $ref) { continue }
            if ($allowed -ccontains $ref) { $used[$ref] = $true; continue }
            Fail "$(Rel $file):${n}: /$ref zeigt auf keinen Skill (.claude/skills/$ref/ fehlt) -> Verweis korrigieren oder, wenn es kein Skill ist, in `$Allow aufnehmen"
        }
    }
}
foreach ($a in $allowed) {
    if ($names -ccontains $a) { Fail "Ausnahme '$a' ist selbst ein Skill -> aus `$Allow streichen" }
    elseif (-not $used[$a]) { Fail "Ausnahme '$a' kommt nirgends mehr vor -> aus `$Allow streichen" }
}

if ($fails -eq 0) { Write-Host "skill_ref_lint: OK ($($skills.Count) Skill(s), $($agents.Count) Agent(en), $refs Verweis(e) in $($files.Count) Datei(en))" -ForegroundColor Green }
else { Write-Host "skill_ref_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
