#Requires -Version 7.6
# Test fuer scripts/clone_lint.ps1 in Wegwerf-Repos: je Sprache wortgleiche und konsistent umbenannte Kopien (rot), Code in
# jsCode- und Build-Pg-Zeichenketten, die Basis-Regel (nur Zuwachs zaehlt), den Vermerk `clone-lint: ok <Grund>`, erzeugte und eingefrorene Dateien, -Staged, -Base
# und -All. Der Lint laeuft im selben Prozess, damit sein C#-Teil nur einmal uebersetzt wird.
# Aufruf: .\scripts\dev\clone_lint_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$lint = Join-Path $PSScriptRoot '..\clone_lint.ps1'
# Pfade zusammengesetzt: doc_lint liest ausgeschriebene Repo-Pfade als Verweise auf echte Dateien.
$Pk = 'packages'; $Ts = 'tests'; $Dc = 'docs'
$fails = 0
$count = 0
Clear-GitEnvironment
$base = Join-Path ([IO.Path]::GetTempPath()) ('clone_lint_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $base | Out-Null

# --- Bausteine: je Sprache ein Block mit Schleife und Bedingung; $n = Namen und Werte -----------------------------
$A = @{ f = 'Get-Alpha'; v = 'items'; w = 'total'; x = 'item'; y = 'amount'; s = 'alpha'; n = '10' }
$B = @{ f = 'Get-Bravo'; v = 'entries'; w = 'subtotal'; x = 'entry'; y = 'weight'; s = 'bravo'; n = '25' }
$C = @{ f = 'Get-Carol'; v = 'parts'; w = 'count'; x = 'part'; y = 'size'; s = 'carol'; n = '99' }
function New-PsBlock($n) { @"
function $($n.f)([object[]]`$$($n.v)) {
    `$$($n.w) = 0
    foreach (`$$($n.x) in `$$($n.v)) {
        if (`$$($n.x).$($n.y) -gt $($n.n) -and `$$($n.x).kind -ne '$($n.s)') {
            `$$($n.w) += `$$($n.x).$($n.y)
        } elseif (`$$($n.x).$($n.y) -lt 0) {
            throw "negative $($n.s): `$(`$$($n.x).$($n.y))"
        } else {
            Write-Host "$($n.s) skipped" `$$($n.x).$($n.y)
        }
    }
    Write-Verbose ("{0} of {1}" -f `$$($n.w), `$$($n.v).Count) -Verbose:`$false
    return [math]::Max(`$$($n.w), $($n.n))
}
"@ }
function New-SqlBlock($n) { @"
CREATE OR REPLACE FUNCTION demo.fn_$($n.s)(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS `$`$
DECLARE
    v_$($n.w) numeric := 0;
    v_$($n.x) record;
BEGIN
    FOR v_$($n.x) IN SELECT * FROM demo.$($n.v) WHERE $($n.y) > $($n.n) LOOP
        IF v_$($n.x).$($n.y) > $($n.n) THEN
            v_$($n.w) := v_$($n.w) + v_$($n.x).$($n.y);
        ELSIF v_$($n.x).$($n.y) < 0 THEN
            RAISE EXCEPTION 'negative $($n.s) %', v_$($n.x).$($n.y);
        END IF;
    END LOOP;
    RETURN jsonb_build_object('ok', true, '$($n.w)', v_$($n.w));
END `$`$;
"@ }
function New-ShBlock($n) { @"
$($n.s)_run() {
    local $($n.w)=0
    for $($n.x) in "`$@"; do
        if [ "`$$($n.x)" -gt $($n.n) ]; then
            $($n.w)=`$(( $($n.w) + $($n.x) ))
        elif [ "`$$($n.x)" -lt 0 ]; then
            echo "negative $($n.s) `$$($n.x)" >&2
            return 1
        else
            echo "$($n.s) skipped `$$($n.x)"
        fi
    done
    if [ "`$$($n.w)" -gt $($n.n) ] && [ -n "`$$($n.s)_LOG" ]; then
        echo "$($n.s) total `$$($n.w)" >>"`$$($n.s)_LOG" || return 2
    fi
    printf '%s\n' "`$$($n.w)"
}
"@ }
function New-JsBlock($n) { @"
function $($n.s)Sum($($n.v), limit) {
  let $($n.w) = 0;
  for (const $($n.x) of $($n.v)) {
    if ($($n.x).$($n.y) > $($n.n) && $($n.x).kind !== '$($n.s)') {
      $($n.w) += $($n.x).$($n.y);
    } else if ($($n.x).$($n.y) < 0) {
      throw new Error(``negative $($n.s) `${$($n.x).$($n.y)}``);
    } else {
      console.log('$($n.s) skipped', $($n.x).$($n.y), limit);
    }
  }
  return $($n.w);
}
"@ }
function New-RsBlock($n) { @"
fn $($n.s)_sum($($n.v): &[Item]) -> i64 {
    let mut $($n.w) = 0;
    for $($n.x) in $($n.v) {
        if $($n.x).$($n.y) > $($n.n) && $($n.x).kind != "$($n.s)" {
            $($n.w) += $($n.x).$($n.y);
        } else if $($n.x).$($n.y) < 0 {
            panic!("negative $($n.s) {}", $($n.x).$($n.y));
        } else {
            println!("$($n.s) skipped {}", $($n.x).$($n.y));
        }
    }
    return $($n.w);
}
"@ }
function Html([string]$js) { "<!doctype html>`n<html><body>`n<script>`n$js`n</script>`n</body></html>`n" }
$filler = "`$unrelated = 1`n"

# --- Fall-Lauf ---------------------------------------------------------------------------------------------------
# before = Dateien des Basis-Stands, after = Aenderung ($null = loeschen). mode: staged | all | base.
# want = 0 (gruen) oder 1 (rot); needs = Texte, die die Ausgabe nennen muss.
function Test-Case {
    param([string]$Name, [hashtable]$Before = @{}, [hashtable]$After = @{}, [string]$Mode = 'staged', [int]$Want = 0,
        [string[]]$Needs = @(), [scriptblock]$Setup, [string]$BaseRev)
    $script:count++
    $script:sandbox = Join-Path $base ('c' + $script:count)
    New-Item -ItemType Directory -Force $script:sandbox | Out-Null
    Initialize-GitSandbox $script:sandbox
    Write-SandboxFile 'keep.ps1' $filler
    foreach ($p in $Before.Keys) { Write-SandboxFile $p $Before[$p] }
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-qm', 'base')
    foreach ($p in $After.Keys) {
        if ($null -eq $After[$p]) { Remove-Item (Join-Path $script:sandbox $p) } else { Write-SandboxFile $p $After[$p] }
    }
    Invoke-SandboxGit @('add', '-A')
    if ($Setup) { & $Setup }
    $call = @{ Root = $script:sandbox }
    switch ($Mode) {
        'staged' { $call.Staged = $true }
        'all' { $call.All = $true }
        'base' { Invoke-SandboxGit @('commit', '-qm', 'change', '--allow-empty'); $call.Base = $(if ($BaseRev) { $BaseRev } else { 'HEAD~1' }) }
    }
    $global:LASTEXITCODE = 0
    try { $out = (& $lint @call *>&1 | Out-String); $code = $LASTEXITCODE }
    catch { $out = "$_"; $code = 99 }
    $red = [int]($code -ne 0)
    $missing = @($Needs | Where-Object { $out -notlike "*$_*" })
    if ($red -eq $Want -and -not $missing) { Write-Host "[PASS] $Name"; return }
    $script:fails++
    Write-Host "[FAIL] $Name (Exit $code, erwartet $(if ($Want) { 'rot' } else { 'gruen' }); fehlt: $($missing -join ', '))" -ForegroundColor Red
    Write-Host ($out.Trim() -split "`n" | Select-Object -First 8 | Out-String)
}

try {
    # --- rot: wortgleich je Sprache ------------------------------------------------------------------------------
    foreach ($l in @(
            @{ id = 'ps1'; a = 'one.ps1'; b = 'two.ps1'; src = (New-PsBlock $A) }
            @{ id = 'sql'; a = 'one.sql'; b = 'two.sql'; src = (New-SqlBlock $A) }
            @{ id = 'bash'; a = 'one.sh'; b = 'two.sh'; src = (New-ShBlock $A) }
            @{ id = 'mjs'; a = 'one.mjs'; b = 'two.mjs'; src = (New-JsBlock $A) }
            @{ id = 'html'; a = 'one.html'; b = 'two.mjs'; src = (New-JsBlock $A); wrap = $true }
            @{ id = 'rust'; a = 'one.rs'; b = 'two.rs'; src = (New-RsBlock $A) }
            @{ id = 'tpl'; a = 'lifeagents.tpl'; b = 'two.sh'; src = "#!/usr/bin/env bash`n$(New-ShBlock $A)" })) {
        $first = if ($l.wrap) { Html $l.src } else { $l.src }
        Test-Case "Typ 1 $($l.id): zweite Datei mit demselben Block" -Before @{ $l.a = $first } -After @{ $l.b = $l.src } -Want 1 -Needs 'Typ 1', $l.a, $l.b
    }
    # --- rot: konsistent umbenannt ----------------------------------------------------------------------------------
    foreach ($l in @(
            @{ id = 'ps1'; ext = 'ps1'; a = (New-PsBlock $A); b = (New-PsBlock $B) }
            @{ id = 'sql'; ext = 'sql'; a = (New-SqlBlock $A); b = (New-SqlBlock $B) }
            @{ id = 'bash'; ext = 'sh'; a = (New-ShBlock $A); b = (New-ShBlock $B) }
            @{ id = 'mjs'; ext = 'mjs'; a = (New-JsBlock $A); b = (New-JsBlock $B) }
            @{ id = 'rust'; ext = 'rs'; a = (New-RsBlock $A); b = (New-RsBlock $B) })) {
        Test-Case "Typ 2 $($l.id): andere Namen und Werte" -Before @{ "one.$($l.ext)" = $l.a } -After @{ "two.$($l.ext)" = $l.b } -Want 1 -Needs 'Typ 2', "one.$($l.ext)", "two.$($l.ext)"
    }

    function Pipe($n) { @"
`$$($n.w) = @(`$$($n.v) |
    Where-Object { `$_.$($n.y) -gt $($n.n) } |
    ForEach-Object { [pscustomobject]@{ Name = `$_.$($n.y); Kind = `$_.kind; Label = ('$($n.s) ' + `$_.$($n.y)) } } |
    Where-Object { `$_.Name -ne '$($n.s)' } |
    ForEach-Object { `$_.Name + `$_.Kind + `$_.Label + `$_.Name.Length + `$_.Kind.Length + `$_.Label.Length })
Write-Host ('$($n.s): ' + `$$($n.w).Count) `$$($n.w)[0] `$$($n.w)[-1]
"@ }
    Test-Case 'Typ 2: PowerShell mit Pipeline als einzigem Kontrollfluss' -Before @{ 'one.ps1' = (Pipe $A) } -After @{ 'two.ps1' = (Pipe $B) } -Want 1 -Needs 'Typ 2'
    function Tern($n) { @"
const $($n.w) = {
  title: $($n.v).title ? $($n.v).title : '$($n.s)',
  amount: $($n.v).$($n.y) > $($n.n) ? $($n.v).$($n.y) : 0,
  kind: $($n.v).kind ? String($($n.v).kind).trim() : null,
  label: $($n.v).label ? String($($n.v).label).toUpperCase() : '$($n.s)',
  note: $($n.v).note ? $($n.v).note : $($n.v).title,
  count: $($n.v).parts ? $($n.v).parts.length : 0
};
"@ }
    Test-Case 'Typ 2: JavaScript nur mit ?:' -Before @{ 'one.mjs' = (Tern $A) } -After @{ 'two.mjs' = (Tern $B) } -Want 1 -Needs 'Typ 2'
    function View($n) { @"
CREATE VIEW demo.v_$($n.s) AS
SELECT t.id,
       CASE WHEN t.$($n.y) > $($n.n) THEN t.$($n.y) ELSE 0 END AS $($n.w),
       CASE WHEN t.kind = '$($n.s)' THEN t.label ELSE t.note END AS shown,
       COALESCE(t.$($n.y), 0) + COALESCE(t.extra, 0) AS combined,
       u.title, u.owner_id, u.created_at
  FROM demo.$($n.v) t
  JOIN demo.units u ON u.id = t.unit_id
 WHERE t.deleted_at IS NULL;
"@ }
    Test-Case 'Typ 2: SQL-View mit CASE' -Before @{ 'one.sql' = (View $A) } -After @{ 'two.sql' = (View $B) } -Want 1 -Needs 'Typ 2'

    # --- rot: Code in Zeichenketten der Build-Skripte ---------------------------------------------------------------
    function New-CodeNode($n) { "`$node_$($n.s) = [ordered]@{ parameters = [ordered]@{ jsCode = @'`n$(New-JsBlock $n)`n'@ }; name = '$($n.s)' }`n" }
    Test-Case 'jsCode: umbenannte Code-Knoten-Kopie in zwei .ps1' -Before @{ 'one.ps1' = (New-CodeNode $A) } -After @{ 'two.ps1' = (New-CodeNode $B) } -Want 1 -Needs 'one.ps1', 'two.ps1'
    Test-Case 'jsCode ueber Variable' -Before @{ 'one.ps1' = (New-CodeNode $A) } -After @{ 'two.ps1' = "`$code = @'`n$(New-JsBlock $B)`n'@`n`$n2 = @{ jsCode = `$code }`n" } -Want 1 -Needs 'two.ps1'
    function Query($n) { @"
`$read_$($n.s) = Build-Pg 'Read $($n.s)' @(220, 0) @'
SELECT t.id,
       CASE WHEN t.$($n.y) > $($n.n) THEN t.$($n.y) ELSE 0 END AS $($n.w),
       CASE WHEN t.kind = '$($n.s)' THEN t.label ELSE t.note END AS shown,
       COALESCE(t.$($n.y), 0) + COALESCE(t.extra, 0) AS combined,
       u.title, u.owner_id, u.created_at
  FROM demo.$($n.v) t
  JOIN demo.units u ON u.id = t.unit_id
 WHERE t.deleted_at IS NULL
'@
"@ }
    Test-Case 'Build-Pg: umbenannte Abfrage-Kopie' -Before @{ 'one.ps1' = (Query $A) } -After @{ 'two.ps1' = (Query $B) } -Want 1 -Needs 'one.ps1', 'two.ps1'

    # --- rot: Basis-Regel -------------------------------------------------------------------------------------------
    Test-Case 'dritte Kopie (wortgleich)' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'three.ps1' = (New-PsBlock $A) } -Want 1 -Needs 'three.ps1'
    Test-Case 'dritte Kopie (umbenannt)' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $B) } -After @{ 'three.ps1' = (New-PsBlock $C) } -Want 1 -Needs 'three.ps1'
    $changed = (New-PsBlock $A) -replace 'skipped"', 'passed over" -Extra'
    Test-Case 'beide Seiten einer Altkopie gleich geaendert' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'one.ps1' = $changed; 'two.ps1' = $changed } -Want 1
    Test-Case 'Vermerk ohne Grund' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = "# clone-lint: ok`n$(New-PsBlock $A)" } -Want 1
    Test-Case 'Vermerk am Vorbild deckt keine weitere Kopie' -Before @{ 'one.ps1' = "# clone-lint: ok nach Vorbild`n$(New-PsBlock $A)" } -After @{ 'two.ps1' = (New-PsBlock $A) } -Want 1 -Needs 'two.ps1'
    Test-Case 'alter Vermerk am mitgeaenderten Vorbild deckt keine weitere Kopie' -Before @{ 'one.ps1' = "# clone-lint: ok nach Vorbild`n$(New-PsBlock $A)" } -After @{ 'one.ps1' = "# clone-lint: ok nach Vorbild`n$(New-PsBlock $A)$filler"; 'two.ps1' = (New-PsBlock $A) } -Want 1 -Needs 'two.ps1'
    foreach ($m in @(@{ ext = 'sql'; src = (New-SqlBlock $A); mark = '/* clone-lint: ok */' }, @{ ext = 'mjs'; src = (New-JsBlock $A); mark = '/* clone-lint: ok */' })) {
        Test-Case "Vermerk ohne Grund, Kommentar-Ende dahinter ($($m.ext))" -Before @{ "one.$($m.ext)" = $m.src } -After @{ "two.$($m.ext)" = "$($m.mark)`n$($m.src)" } -Want 1 -Needs "two.$($m.ext)"
    }
    $v = "$Pk/demo/db/migrations/V001__x.sql"
    Test-Case 'neue V__-Migration mit Kopie' -Before @{ 'one.sql' = (New-SqlBlock $A) } -After @{ "$Pk/demo/db/migrations/V002__y.sql" = (New-SqlBlock $A) } -Want 1
    Test-Case 'Kopie aus alter V__-Datei in neue Datei' -Before @{ $v = (New-SqlBlock $A) } -After @{ 'two.sql' = (New-SqlBlock $A) } -Want 1 -Needs 'V001__x.sql'

    # --- rot: Zerleger-Fallen ---------------------------------------------------------------------------------------
    $trap = "n=`$#; m=`${#1}; echo `"`$(basename `"`$0`") it's`"`ncat <<'EOF'`nit's ""not code`nEOF`n"
    Test-Case 'bash: Kopie hinter $#, ${#x}, Anfuehrungszeichen in $() und Here-Doc' -Before @{ 'one.sh' = (New-ShBlock $A) } -After @{ 'two.sh' = "$trap$(New-ShBlock $A)" } -Want 1
    Test-Case 'PowerShell: Kopie nach Here-String, andere Gross-/Kleinschreibung' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = "`$h = @'`nit's `"x`n'@`n$((New-PsBlock $A).ToUpperInvariant())" } -Want 1
    Test-Case 'SQL: andere Gross-/Kleinschreibung, Kommentar eingeschoben' -Before @{ 'one.sql' = (New-SqlBlock $A) } -After @{ 'two.sql' = ((New-SqlBlock $A).ToUpperInvariant() -replace 'BEGIN', "BEGIN -- it's new`n/* ' */") } -Want 1
    Test-Case 'Kopie an ganz anderer Token-Position' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = (("`$z = 1 + 2`n" * 37) + (New-PsBlock $A)) } -Want 1
    Test-Case 'wortgleiche Kopie in tests/' -Before @{ "$Ts/x/one.sh" = (New-ShBlock $A) } -After @{ "$Ts/x/two.sh" = (New-ShBlock $A) } -Want 1 -Needs 'Typ 1'

    # --- Zerleger und Zaehlung: Faelle, die eine Kopie verschlucken oder an gueltigem Code abbrechen ---------------------
    $select = "SELECT t.id,`n" + ((1..8 | ForEach-Object { "       CASE WHEN t.kind = 'k$_' THEN t.label ELSE 'none' END AS c$_,`n" }) -join '') + "       t.note`n  FROM demo.units t"
    Test-Case 'Build-Pg mit einfach gequoteter Abfrage' -Before @{ 'one.sql' = $select } -After @{ 'two.ps1' = "`$n = Build-Pg 'Load' @(0, 0) '$($select.Replace("'", "''"))'`n" } -Want 1 -Needs 'Typ 1', 'two.ps1'
    $folded = ''
    foreach ($row in ((New-PsBlock $A) -split "`r?`n").Trim()) {
        if (-not $folded) { $folded = $row }
        elseif ($folded.EndsWith('{') -or $row.StartsWith('}')) { $folded += " $row" }
        else { $folded += "; $row" }
    }
    Test-Case 'Kopie auf eine Zeile zusammengezogen' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = "$folded`n" } -Want 1 -Needs 'Typ 1', 'two.ps1'
    function Chain([int]$rows) { "function Get-Code([string]`$k) {`n" + ((1..$rows | ForEach-Object { "    if (`$k -eq 'v$_') { return $_ }`n" }) -join '') + "}`n" }
    Test-Case 'Kette gleich gebauter Zeilen um eine verlaengert' -Before @{ 'one.ps1' = (Chain 14) } -After @{ 'one.ps1' = (Chain 15) }
    $emoji = [char]::ConvertFromUtf32(0x1F600)
    foreach ($l in @(
            @{ id = 'bash: Here-Doc in "$( )"'; ext = 'sh'; src = (New-ShBlock $A); pre = "x=`"`$(cat <<'EOF'`nit's fine (`nEOF`n)`"`n" }
            @{ id = 'bash: << im Rechen-Ausdruck'; ext = 'sh'; src = (New-ShBlock $A); pre = "x=`$(( 1 << n ))`n(( y = x << n ))`necho `"`$(( x << n ))`"`n" }
            @{ id = 'JavaScript: Teilen nach ++'; ext = 'mjs'; src = (New-JsBlock $A); pre = "const q = i++ / 2, r = 'a/b';`n" }
            @{ id = 'JavaScript: regulaerer Ausdruck in ${ }'; ext = 'mjs'; src = (New-JsBlock $A); pre = "const q = ``a `${s.replace(/'/g, '')} b``;`n" }
            @{ id = 'Rust: Zeichen-Literal mit Emoji'; ext = 'rs'; src = (New-RsBlock $A); pre = "const C: char = '$emoji';`n" }
            @{ id = 'SQL: verschachtelter Kommentar'; ext = 'sql'; src = (New-SqlBlock $A); pre = "/* outer /* inner */ it's still a comment */`n" })) {
        Test-Case "$($l.id), dahinter eine Kopie" -Before @{ "one.$($l.ext)" = $l.src } -After @{ "two.$($l.ext)" = "$($l.pre)$($l.src)" } -Want 1 -Needs 'Typ 1', "one.$($l.ext)"
    }

    # --- rot: Lauf nicht moeglich -----------------------------------------------------------------------------------
    Test-Case 'keine Datei im Baum' -After @{ 'keep.ps1' = $null } -Want 1
    Test-Case 'nicht zerlegbar: PowerShell' -After @{ 'bad.ps1' = "function x { 'offen`n" } -Want 1 -Needs 'bad.ps1'
    Test-Case 'nicht zerlegbar: SQL' -After @{ 'bad.sql' = "SELECT 'offen;`n" } -Want 1 -Needs 'bad.sql'
    Test-Case 'Basis nicht aufloesbar' -After @{ 'two.ps1' = $filler } -Mode base -BaseRev 'deadbeef' -Want 1

    # --- rot: -Base, -All, Merge-Commit -----------------------------------------------------------------------------
    Test-Case '-Base: neuer Commit mit Kopie' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = (New-PsBlock $A) } -Mode base -Want 1 -Needs 'two.ps1'
    Test-Case '-All: bestehendes Paar' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -Mode all -Want 1 -Needs 'one.ps1', 'two.ps1'
    $mergeSetup = {
        Param([string]$OtherPath, [string]$OtherText)
        Invoke-SandboxGit @('commit', '-qm', 'ours')
        Invoke-SandboxGit @('checkout', '-q', '-b', 'other', 'HEAD~1')
        Write-SandboxFile $OtherPath $OtherText
        Invoke-SandboxGit @('add', '-A')
        Invoke-SandboxGit @('commit', '-qm', 'theirs')
        Invoke-SandboxGit @('checkout', '-q', 'main')
        Invoke-SandboxGit @('merge', '-q', '--no-commit', '--no-ff', 'other')
    }
    Test-Case 'Merge: je Seite eine Kopie ergibt ein neues Paar' -After @{ 'one.ps1' = (New-PsBlock $A) } -Setup { & $mergeSetup 'two.ps1' (New-PsBlock $A) } -Want 1

    # --- gruen -------------------------------------------------------------------------------------------------------
    Test-Case 'neue Datei ohne Kopie' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.sql' = (New-SqlBlock $B) }
    Test-Case 'erzeugte Datei und vendor' -Before @{ 'one.mjs' = (New-JsBlock $A) } -After @{ "$Pk/demo/workflows/x.js" = (New-JsBlock $A); "$Dc/site/public/y.js" = (New-JsBlock $A); "$Ts/x/vendor/z.js" = (New-JsBlock $A) }
    $block = "/* ui-copy:begin ui.steps.js (kopiert) */`n$(New-JsBlock $A)`n/* ui-copy:end */`n"
    Test-Case 'ui-copy-Block laut Generator-Register' -Before @{ 'config/ui.steps.js' = (New-JsBlock $A) } -After @{ 'provisioning/desktop/ui/app.js' = $block }
    Test-Case 'ui-copy-Marker ausserhalb des Registers zaehlt nicht als erzeugt' -Before @{ 'config/ui.steps.js' = (New-JsBlock $A) } -After @{ 'other.js' = $block } -Want 1
    Test-Case 'Paar nur zwischen alten V__-Dateien' -Before @{ $v = (New-SqlBlock $A); "$Pk/demo/db/migrations/V002__y.sql" = (New-SqlBlock $A) } -After @{ 'two.ps1' = $filler }
    Test-Case 'zwei Kopien durch einen Baustein ersetzt' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'lib.ps1' = (New-PsBlock $A); 'one.ps1' = ". ./lib.ps1`n"; 'two.ps1' = ". ./lib.ps1`n" }
    Test-Case 'von drei Altkopien eine entfernt' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A); 'three.ps1' = (New-PsBlock $A) } -After @{ 'three.ps1' = $null }
    Test-Case 'nur eine Seite einer Altkopie geaendert' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'one.ps1' = $changed }
    Test-Case 'git mv einer Datei mit Altkopie' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = $null; 'moved/two.ps1' = (New-PsBlock $A) }
    Test-Case 'Altblock wandert in eine andere Datei' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = ((New-PsBlock $A) + $filler) } -After @{ 'two.ps1' = $filler; 'three.ps1' = (New-PsBlock $A) }
    Test-Case 'Kommentar und Zeile an Altkopie, CRLF' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = (("# neu`n" + ((New-PsBlock $A) -replace "foreach", "# Hinweis`n    foreach")) -replace "`r?`n", "`r`n") }
    $small = "function Fail(`$m) {`n    Write-Host `"  [FAIL] `$m`" -ForegroundColor Red`n    `$script:fails++`n}`n"
    $head = "<#`n  Kopf Zeile eins`n  Kopf Zeile zwei`n  Kopf Zeile drei`n  Kopf Zeile vier`n  Kopf Zeile fuenf`n  Kopf Zeile sechs`n#>`n"
    Test-Case 'kurzer Helfer und gleiche Koepfe' -Before @{ 'one.ps1' = "$head$small" } -After @{ 'two.ps1' = "$head$small" }
    function ToolList($n) { "`$tools_$($n.s) = @(`n" + ((1..9 | ForEach-Object { "    Build-Tool '$($n.s)_$_' @($($n.n)$_, 0) -Name `$$($n.w) -Kind '$($n.y)'`n" }) -join '') + ")`n" }
    Test-Case 'weiteres Werkzeug in langer Liste ohne Kontrollfluss' -Before @{ 'one.ps1' = (ToolList $A) } -After @{ 'two.ps1' = (ToolList $B) }
    function Trig($n) { @"
DROP TRIGGER IF EXISTS trg_$($n.s)_touch ON demo.$($n.v);
CREATE TRIGGER trg_$($n.s)_touch BEFORE UPDATE ON demo.$($n.v)
    FOR EACH ROW EXECUTE FUNCTION demo.touch_$($n.s)();
DROP TRIGGER IF EXISTS trg_$($n.s)_guard ON demo.$($n.v);
CREATE TRIGGER trg_$($n.s)_guard BEFORE DELETE ON demo.$($n.v)
    FOR EACH ROW EXECUTE FUNCTION demo.guard_$($n.s)();
REVOKE ALL ON FUNCTION demo.guard_$($n.s)() FROM public;
"@ }
    Test-Case 'Trigger-Anlage mit anderen Namen' -Before @{ 'one.sql' = (Trig $A) } -After @{ 'two.sql' = (Trig $B) }
    function Vals($n) { "IF p_on THEN`nINSERT INTO demo.t (a, b, c) VALUES`n" + ((1..12 | ForEach-Object { "    ('$($n.s)$_', $($n.n)$_, '$($n.y)$_')" }) -join ",`n") + ";`nEND IF;`n" }
    Test-Case 'VALUES-Liste mit anderen Werten' -Before @{ 'one.sql' = (Vals $A) } -After @{ 'two.sql' = (Vals $B) }
    function Table($n) { "if (`$on) { `$t_$($n.s) = @{`n" + ((1..10 | ForEach-Object { "    $($n.s)$_ = @{ n = '$($n.y)$_'; v = $($n.n)$_ }`n" }) -join '') + "} }`n" }
    Test-Case 'Hashtable mit anderen Werten' -Before @{ 'one.ps1' = (Table $A) } -After @{ 'two.ps1' = (Table $B) }
    $same = (1..8 | ForEach-Object { "if (`$x$_ -gt 1) { `$x$_ = `$x$_ + `$x$_ }" }) -join "`n"
    $mixed = (1..8 | ForEach-Object { "if (`$p$_ -gt 1) { `$q$_ = `$r$_ + `$s$_ }" }) -join "`n"
    Test-Case 'Namen nicht konsistent abgebildet' -Before @{ 'one.ps1' = $same } -After @{ 'two.ps1' = $mixed }
    Test-Case 'umbenannter Testfall in tests/' -Before @{ "$Ts/x/one.sh" = (New-ShBlock $A) } -After @{ "$Ts/x/two.sh" = (New-ShBlock $B) }
    Test-Case 'SQL-Test: wortgleicher Aufbau' -Before @{ "$Ts/db/one.sql" = (New-SqlBlock $A) } -After @{ "$Ts/db/two.sql" = (New-SqlBlock $A) }
    Test-Case 'Vermerk mit Grund ueber der Kopie' -Before @{ 'one.ps1' = (New-PsBlock $A) } -After @{ 'two.ps1' = "# clone-lint: ok nach Vorbild`n$(New-PsBlock $A)" }
    # Zwei lange wortgleiche Strecken mit einem umbenannten Namen dazwischen: zwei Typ-1-Treffer, ein Typ-2-Treffer ueber alles.
    function New-LongCopy([string]$mid) { "function Get-Long([object[]]`$items) {`n" + ((1..9 | ForEach-Object { "    if (`$items[$_] -gt $_) { Write-Host 'a$_' `$items[$_] }`n" }) -join '') + "    $mid = 1`n" + ((11..19 | ForEach-Object { "    if (`$items[$_] -lt $_) { Write-Output 'b$_' `$items[$_] }`n" }) -join '') + "}`n" }
    Test-Case 'Kopie mit Aenderung in der Mitte, ohne Vermerk' -Before @{ 'one.ps1' = (New-LongCopy '$alpha') } -After @{ 'two.ps1' = (New-LongCopy '$bravo') } -Want 1 -Needs 'two.ps1'
    Test-Case 'Kopie mit Aenderung in der Mitte, ein Vermerk oben' -Before @{ 'one.ps1' = (New-LongCopy '$alpha') } -After @{ 'two.ps1' = "# clone-lint: ok nach Vorbild`n$(New-LongCopy '$bravo')" }
    # Wortgleicher Anfang ohne Kontrollfluss: der Typ-2-Treffer beginnt spaeter als der Typ-1-Treffer mit dem Vermerk.
    function New-LateFlow($n) { ((1..30 | ForEach-Object { "Set-Thing 'k$_' `$shared -Flag -Name part$_`n" }) -join '') + (New-PsBlock $n) }
    Test-Case 'Vermerk am wortgleichen Anfang, Rest umbenannt' -Before @{ 'one.ps1' = (New-LateFlow $A) } -After @{ 'two.ps1' = "# clone-lint: ok nach Vorbild`n$(New-LateFlow $B)" }
    Test-Case 'Altkopie beidseitig gleich geaendert, Vermerk auf einer Seite' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'one.ps1' = $changed; 'two.ps1' = "# clone-lint: ok eilige Korrektur`n$changed" }
    Test-Case 'ungetrackte und ungestagte Kopie' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = $filler } -Setup {
        Write-SandboxFile 'two.ps1' (New-PsBlock $A)
        Write-SandboxFile 'three.ps1' (New-PsBlock $A)
    }
    Test-Case 'Vorlagen ohne bash-Shebang' -Before @{ 'Caddyfile.tpl' = (New-ShBlock $A) } -After @{ 'n8n.env.tpl' = (New-ShBlock $A) }
    Test-Case 'Renderer in einen Baustein zusammengelegt' -Before @{ 'ui/one.mjs' = (New-JsBlock $A); 'ui/two.mjs' = (New-JsBlock $A) } -After @{ 'ui/parts.mjs' = (New-JsBlock $A); 'ui/one.mjs' = "import './parts.mjs';`n"; 'ui/two.mjs' = "import './parts.mjs';`n" }
    Test-Case '-Base: Commit ohne Kopie' -Before @{ 'one.ps1' = (New-PsBlock $A); 'two.ps1' = (New-PsBlock $A) } -After @{ 'three.sql' = (New-SqlBlock $B) } -Mode base
    Test-Case '-All: Paar nur in V__-Dateien auf origin/main' -Before @{ $v = (New-SqlBlock $A); "$Pk/demo/db/migrations/V002__y.sql" = (New-SqlBlock $A) } -Mode all -Setup { Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD') }
    Test-Case 'Merge: Kopie kommt ganz von der anderen Seite' -After @{ 'mine.ps1' = $filler + "`$more = 2`n" } -Setup { & $mergeSetup 'two.ps1' ((New-PsBlock $A) + (New-PsBlock $A)) }
}
finally {
    Remove-Item -Recurse -Force $base -ErrorAction SilentlyContinue
}
Write-Host "clone_lint_test: $($count - $fails)/$count gruen"
exit $fails
