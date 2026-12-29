#Requires -Version 7.6
# Test von ConvertTo-JsJson (scripts/build/lib/js_json.ps1): JSON, das der Bau in einen JS-Text schreibt (n8n-Ausdruck, Code-Node),
# enthaelt nie ein rohes ' < > & aus dem Wert; ein Wert darf den umgebenden JS-String nicht beenden. Dazu der Wachposten: im Bau
# (scripts/build, packages/*/build) ruft nur ConvertTo-JsJson selbst ConvertTo-Json, plus der eine Datei-Dump in workflow_lifecycle.ps1.
# Aufruf: .\scripts\dev\js_json_escape_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $repo 'scripts\build\lib\build_helpers.ps1')
$fails = 0
function Assert-Case([bool]$Ok, [string]$Name, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

$bs = [string][char]92   # Backslash; eine Escape-Folge wie u0022 steht nie als Literal in dieser Datei
$nasty = "a'b<c>d&e`"f${bs}g${bs}u0022h/i`tj`nk"
foreach ($case in @(
        @{ n = 'String'; v = $nasty },
        @{ n = 'Objekt'; v = [ordered]@{ key = $nasty; list = @($nasty, 'x') } },
        @{ n = 'Objekt mit Schluessel'; v = [ordered]@{ "k'<>&" = 1 } },
        @{ n = 'verschachtelt'; v = [ordered]@{ a = [ordered]@{ b = @([ordered]@{ c = $nasty }) } } })) {
    $j = ConvertTo-JsJson -InputObject $case.v
    Assert-Case ($j -notmatch "['<>&]") "$($case.n): kein rohes ' < > &" $j
    $back = $j | ConvertFrom-Json -AsHashtable
    $again = ConvertTo-JsJson -InputObject $back
    Assert-Case ($again -ceq $j) "$($case.n): Rundlauf stabil" "$again"
}

# Anfuehrungszeichen bleiben \" (nicht der Escape U+0022), und der Text u0022 im Wert wird nicht zu einem Anfuehrungszeichen.
Assert-Case ((ConvertTo-JsJson -InputObject 'a"b') -ceq '"a\"b"') 'Anfuehrungszeichen als \"'
Assert-Case ((ConvertTo-JsJson -InputObject 'a\"b') -ceq '"a\\\"b"') 'Backslash vor Anfuehrungszeichen bleibt paarig'
Assert-Case ((ConvertTo-JsJson -InputObject ("a" + $bs + "u0022b")) -ceq ("""a" + $bs + $bs + "u0022b""")) 'Text u0022 im Wert bleibt Text'
Assert-Case ((ConvertTo-JsJson -InputObject "a'b<c>d&e") -ceq ("""a" + $bs + "u0027b" + $bs + "u003cc" + $bs + "u003ed" + $bs + "u0026e""")) 'Maskierung kleingeschrieben'
Assert-Case ((ConvertTo-JsJson -InputObject 'Ä € ✓ 한국어') -ceq '"Ä € ✓ 한국어"') 'Nicht-ASCII bleibt Zeichen'

# Arrays: leer und mit einem Element bleiben Arrays.
Assert-Case ((ConvertTo-JsArray @()) -ceq '[]') 'leeres Array'
Assert-Case ((ConvertTo-JsArray @([ordered]@{ a = 1 })) -ceq '[{"a":1}]') 'ein Element bleibt Array'
Assert-Case ((ConvertTo-JsArray ([ordered]@{ a = 1 })) -ceq '[{"a":1}]') 'ein Objekt wird Array'
Assert-Case ((ConvertTo-JsArray @(1, 2)) -ceq '[1,2]') 'zwei Elemente'

# ConvertTo-JsLiteral: n8n trennt Ausdruecke an {{ und }}.
Assert-Case ((ConvertTo-JsLiteral "it's <b>") -ceq ("""it" + $bs + "u0027s " + $bs + "u003cb" + $bs + "u003e""")) 'JsLiteral String maskiert'
Assert-Case ((ConvertTo-JsLiteral ([ordered]@{ a = [ordered]@{ b = 1 } })) -ceq '{"a":{"b":1} }') 'JsLiteral Objekt: }} wird zu } }'
Assert-Case ((ConvertTo-JsLiteral ([ordered]@{ a = [ordered]@{ b = [ordered]@{ c = 1 } } })) -ceq '{"a":{"b":{"c":1} } }') 'JsLiteral zieht }} auseinander'
$threw = $false; try { ConvertTo-JsLiteral 'x }} y' | Out-Null } catch { $threw = $true }
Assert-Case $threw 'JsLiteral String mit }} wirft'

# Wait-Knoten: ganze Sekunden als Ganzzahl (ein [double] schriebe "5.0").
$wait = Build-WaitSeconds 'W' @(0, 0) 5.0
Assert-Case ((ConvertTo-Json -InputObject $wait.parameters -Compress) -ceq '{"amount":5,"unit":"seconds"}') 'Wait: 5 Sekunden als 5'
$wait = Build-WaitSeconds 'W' @(0, 0) 1.5
Assert-Case ((ConvertTo-Json -InputObject $wait.parameters -Compress) -ceq '{"amount":1.5,"unit":"seconds"}') 'Wait: 1.5 Sekunden bleiben 1.5'

# Wachposten: ConvertTo-Json im Bau nur in ConvertTo-JsJson selbst und im Datei-Dump von Save-WorkflowFile.
$allowed = @{ 'scripts/build/lib/js_json.ps1' = 1; 'scripts/build/lib/workflow_lifecycle.ps1' = 1 }
$seen = @{}
$buildFiles = @(Get-ChildItem (Join-Path $repo 'scripts\build') -Recurse -File -Filter '*.ps1') +
    @(Get-ChildItem (Join-Path $repo 'packages') -Directory | ForEach-Object { $b = Join-Path $_.FullName 'build'; if (Test-Path $b) { Get-ChildItem $b -Recurse -File -Filter '*.ps1' } })
# Je Quelle eine Datei, die bleibt, solange es n8n gibt: Eine Zahl waere mit jedem abgeloesten Ablauf falsch.
$found = @($buildFiles | ForEach-Object { $_.FullName.Substring($repo.Length + 1).Replace('\', '/') })
$lost = @('scripts/build/build.ps1', 'packages/core/build/workflows/core.sub_error_notify.ps1' | Where-Object { $_ -notin $found })
Assert-Case (-not $lost.Count) 'Wachposten liest beide Bau-Ordner' "(fehlt: $($lost -join ', '))"
foreach ($f in $buildFiles) {
    $rel = $f.FullName.Substring($repo.Length + 1).Replace('\', '/')
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
    $hits = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'ConvertTo-Json' }, $true))
    if ($hits.Count -eq 0) { continue }
    $seen[$rel] = $hits.Count
    Assert-Case ($allowed.ContainsKey($rel) -and $hits.Count -eq 1) "$rel : ConvertTo-Json nur im Helfer bzw. Datei-Dump" "($($hits.Count) Aufruf(e); fuer JSON in JS ConvertTo-JsJson nehmen)"
}
Assert-Case ($seen.Count -eq 2) 'Wachposten sieht beide erlaubten Stellen' "($($seen.Keys -join ', '))"

if ($fails -eq 0) { Write-Host 'PASS js_json_escape_test' -ForegroundColor Green } else { Write-Host "js_json_escape_test: $fails rot" -ForegroundColor Red }
exit $fails
