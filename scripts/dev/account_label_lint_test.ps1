#Requires -Version 7.6
# Fehl- und Gutfaelle von scripts/account_label_lint.ps1 in einem Wegwerf-Baum (-Root): ein Kontoname ohne Zeichen in
# einer Ausgabe (jsonb-Wert, Text, View-Spalte, Variable aus dem Namen, Karten-Zeile, mehrzeiliger Karten-Parameter)
# muss rot werden; Label, Abgleich, Label-Geschwister, Vorhanden-Pruefung und neu zugewiesene Variable gruen; eine
# Ausnahme ohne Treffer oder ohne Grund rot, eine Folgeplan-Ausnahme gruen mit Hinweis; eine fn mit EXECUTE oder einer Weitergabe
# ueber zwei Variablen nur gruen, wenn der Kanarien-Test sie aufruft.
# Kein Docker, kein git-Schreibzugriff.
# Usage: .\scripts\dev\account_label_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\account_label_lint.ps1'
$fails = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

function New-Fn([string]$Body) {
    "CREATE OR REPLACE FUNCTION x.fn_t(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS `$`$`nDECLARE v_n text; v_acct finance.accounts%ROWTYPE;`nBEGIN`n$Body`nEND `$`$;`n"
}
function Test-Sql([string]$Name, [string]$Sql, [bool]$ExpectRed, [string]$Allow = '', [string]$ExpectText = '') {
    $files = @{ 'packages\x\db\migrations\R__fn_t.sql' = $Sql }
    if ($Allow) { $files['scripts\build\account_label_allowlist.json'] = $Allow }
    Test-LintCase -Lint $lint -Name $Name -Files $files -ExpectRed $ExpectRed -ExpectText $ExpectText
}
function Test-Wf([string]$Name, [string]$Ps, [bool]$ExpectRed) {
    Test-LintCase -Lint $lint -Name $Name -Files @{ 'packages\x\build\workflows\tools\t.ps1' = $Ps } -ExpectRed $ExpectRed
}

$fromA = "FROM finance.accounts a WHERE a.id = 1"
Test-Sql 'jsonb-Wert mit Namen ist rot' (New-Fn "RETURN (SELECT jsonb_build_object('account', a.name) $fromA);") $true '' 'a.name'
Test-Sql 'Label ist gruen' (New-Fn "RETURN (SELECT jsonb_build_object('account', finance.fn_account_label(a.emoji, a.account_type, a.name)) $fromA);") $false
Test-Sql 'Name mit Label-Geschwister ist gruen' (New-Fn "RETURN (SELECT jsonb_build_object('name', a.name, 'label', finance.fn_account_label(a.emoji, a.account_type, a.name)) $fromA);") $false
Test-Sql 'X_name mit X_label in CASE ist gruen' (New-Fn "RETURN jsonb_build_object('to_name', CASE WHEN true THEN (SELECT a.name $fromA) END, 'to_label', 'x');") $false
Test-Sql 'Abgleich im WHERE ist gruen' (New-Fn "RETURN (SELECT jsonb_build_object('id', a.id) FROM finance.accounts a WHERE a.name = p->>'name');") $false
Test-Sql 'Sortierung in string_agg ist gruen' (New-Fn "RETURN (SELECT to_jsonb(string_agg(finance.fn_account_label(a.emoji, a.account_type, a.name), ', ' ORDER BY a.name)) FROM finance.accounts a);") $false
Test-Sql 'Text mit Variable aus dem Namen ist rot' (New-Fn "SELECT a.name INTO v_n $fromA;`nRETURN jsonb_build_object('reason', 'Account ' || v_n || ' is closed');") $true '' 'v_n'
Test-Sql 'Neu zugewiesene Variable ist gruen' (New-Fn "SELECT a.name INTO v_n $fromA;`nv_n := 'frei';`nRETURN jsonb_build_object('reason', 'Text ' || v_n);") $false
Test-Sql 'Zeilen-Variable .name im format ist rot' (New-Fn "SELECT * INTO v_acct FROM finance.accounts WHERE id = 1;`nRETURN jsonb_build_object('reason', format('Konto %s', v_acct.name));") $true '' 'v_acct.name'
Test-Sql 'View-Spalte ohne Label ist rot' "CREATE VIEW x.v AS SELECT a.id, a.name AS account_name FROM finance.accounts a;`n" $true '' 'a.name'
Test-Sql 'View-Spalte mit Label ist gruen' "CREATE VIEW x.v AS SELECT a.id, a.name AS account_name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label FROM finance.accounts a;`n" $false
Test-Sql 'View-Spalte nach CASE-Spalte mit Label ist gruen' "CREATE VIEW x.v AS SELECT CASE WHEN a.id > 0 THEN 'x' ELSE 'y' END AS k, s.account_name, s.account_label FROM finance.accounts a JOIN x.s s ON true;`n" $false

# je erkannte Form der Weitergabe ein Fall, Gegenfall mit Label
Test-Sql 'Zuweisung v := a.name ist rot' (New-Fn "SELECT a.name INTO v_n $fromA;`nv_n := (SELECT a.name $fromA);`nRETURN jsonb_build_object('reason', format('Konto %s', v_n));") $true '' 'Konto ohne Zeichen'
Test-Sql 'Zuweisung v := Label ist gruen' (New-Fn "v_n := (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) $fromA);`nRETURN jsonb_build_object('reason', format('Konto %s', v_n));") $false
Test-Sql 'SELECT Label INTO ist gruen' (New-Fn "SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_n $fromA;`nRETURN jsonb_build_object('reason', 'Konto ' || v_n);") $false
Test-Sql 'ROWTYPE-Variable mit Label ist gruen' (New-Fn "SELECT * INTO v_acct FROM finance.accounts WHERE id = 1;`nRETURN jsonb_build_object('reason', format('Konto %s', finance.fn_account_label(v_acct.emoji, v_acct.account_type, v_acct.name)));") $false

# Riegel: dynamisches SQL oder Weitergabe ueber zwei Variablen -> Kanarien-Aufruf Pflicht
$dynFn = New-Fn "PERFORM 1 FROM finance.accounts;`nEXECUTE format('SELECT %s', 1);`nRETURN NULL;"
$canary = @{ 'tests\db\finance\test_account_label_canary.sql' = "PERFORM pg_temp.check('x', x.fn_t('{}'));`n" }
Test-LintCase -Lint $lint -Name 'EXECUTE ohne Kanarien-Aufruf ist rot' -Files @{ 'packages\x\db\migrations\R__fn_t.sql' = $dynFn } -ExpectRed $true -ExpectText 'EXECUTE'
Test-LintCase -Lint $lint -Name 'EXECUTE mit Kanarien-Aufruf ist gruen' -Files (@{ 'packages\x\db\migrations\R__fn_t.sql' = $dynFn } + $canary) -ExpectRed $false
$hopFn = New-Fn "SELECT a.name INTO v_n $fromA;`nv_m := v_n;`nRETURN NULL;"
Test-LintCase -Lint $lint -Name 'Zwei Variablen ohne Kanarien-Aufruf ist rot' -Files @{ 'packages\x\db\migrations\R__fn_t.sql' = $hopFn } -ExpectRed $true -ExpectText 'mehrere Variablen'
Test-LintCase -Lint $lint -Name 'Zwei Variablen mit Kanarien-Aufruf ist gruen' -Files (@{ 'packages\x\db\migrations\R__fn_t.sql' = $hopFn } + $canary) -ExpectRed $false
Test-LintCase -Lint $lint -Name 'GRANT EXECUTE ist kein dynamisches SQL' -Files @{ 'packages\x\db\migrations\R__fn_t.sql' = ((New-Fn "PERFORM 1 FROM finance.accounts;`nRETURN NULL;") + "GRANT EXECUTE ON FUNCTION x.fn_t(jsonb) TO x_ro;`n") } -ExpectRed $false

$bad = (New-Fn "RETURN (SELECT jsonb_build_object('account', a.name) $fromA);")
$key = 'packages/x/db/migrations/R__fn_t.sql|x.fn_t|a.name'
Test-Sql 'Begruendete Ausnahme ist gruen' $bad $false ('{"sql":[{"name":"' + $key + '","reason":"Abgleich"}],"workflow":[],"followup":[]}')
Test-Sql 'Folgeplan-Ausnahme ist gruen' $bad $false ('{"sql":[],"workflow":[],"followup":[{"name":"' + $key + '","reason":"eigener Plan"}]}') 'Folgeplan'
Test-Sql 'Ausnahme ohne Treffer ist rot' (New-Fn "RETURN NULL;") $true ('{"sql":[{"name":"' + $key + '","reason":"Abgleich"}],"workflow":[],"followup":[]}') 'ohne Treffer'
Test-Sql 'Ausnahme ohne Grund ist rot' $bad $true ('{"sql":[{"name":"' + $key + '","reason":""}],"workflow":[],"followup":[]}') 'ohne name oder reason'

Test-Wf 'Karten-Zeile mit Namensfeld ist rot' "    (New-HitlLine 'finance.label.account' `"`$S.account_name`")`n" $true
Test-Wf 'Karten-Zeile mit Label ist gruen' "    (New-HitlLine 'finance.label.account' `"```$('Resolve Account').item.json.label`")`n" $false
Test-Wf 'Konto-Key ohne Label ist rot' "    (New-HitlLine 'finance.label.depot' `"`$S.depot`")`n" $true
Test-Wf 'Mehrzeiliger Parameter mit Namen ist rot' "    (New-HitlNote -Key 'finance.note.x' -Params @{`n        account = `"`$S.from_account_name`"`n        free = 1 })`n" $true
Test-Wf 'Vorhanden-Pruefung ist gruen' "    (New-HitlLine 'finance.label.debit_account' `"(`$S.debit_account_name ? `$L.label : null)`" -If `"`$S.debit_account_name`")`n" $false
Test-Wf 'Pg-Parameter ist gruen' "    -Params ([ordered]@{ account_name = '`$(''Start'').item.json.account_name' })`n" $false

# Dieselben Regeln fuer ein Paket im Dienst kern.
function Test-Kern([string]$Name, [string]$Ts, [bool]$ExpectRed, [string]$ExpectText = '') {
    Test-LintCase -Lint $lint -Name $Name -Files @{ 'packages\x\manifest.json' = '{"runtime":"kern"}'; 'packages\x\kern\tools\t.ts' = $Ts } -ExpectRed $ExpectRed -ExpectText $ExpectText
}
Test-Kern 'kern: Karten-Zeile mit Namensfeld ist rot' "card: (p, c) => [`n  text('finance.label.account', c.account_name),`n]" $true 't.ts:2'
Test-Kern 'kern: Karten-Zeile mit Label ist gruen' "card: (p, c) => [text('finance.label.account', c.label), text('finance.label.depot', x.depot_name_label || s.depot_name)]" $false
Test-Kern 'kern: Konto-Key mit Modell-Eingabe ist rot' "card: (p) => [text('finance.label.depot', p.depot)]" $true 'finance.label.depot'
Test-Kern 'kern: Parameter eines Hinweises mit Namensfeld ist rot' "card: (p, c) => [{ kind: 'note', value: 'finance.note.x', params: { pot: c.rate_pot_name } }]" $true 'rate_pot_name'
Test-Kern 'kern: Vorhanden-Pruefung ist gruen' "card: (p, c) => [text('finance.label.debit_account', c.debit_account_name ? c.debit : null)]" $false
Test-Kern 'kern: Titel-Parameter ist rot' "card: (p, c) => ({ title_params: { account: c.account_name } })" $true 'account_name'
Test-Kern 'kern: Parameter nach einem Aufruf ist rot' "card: (p, c) => [{ kind: 'note', value: 'finance.note.x', params: { amount: eur(c.a), pot: c.rate_pot_name } }]" $true 'rate_pot_name'
Test-Kern 'kern: Name ohne Objekt davor ist rot' "card: (p, { depot_name }) => [opt('finance.label.depot', depot_name)]" $true 'depot_name'
Test-Kern 'kern: Kurzform im Parameter ist rot' "card: (p, { account_name }) => [note('finance.note.x', { account_name })]" $true 'account_name'
Test-Kern 'kern: Feldname im Parameter mit Label ist gruen' "card: (p, c) => [note('finance.note.x', { account_name: c.account_label })]" $false
Test-Kern 'kern: Zeile als Objekt ist rot' "card: (p, c) => [{ label: 'finance.label.account', kind: 'text', value: c.account_name }]" $true 'account_name'
Test-Kern 'kern: Zeile mit Zusatz ist rot' "card: (p, c) => [{ ...text('finance.label.x', c.account_name), is_default: true }]" $true 'account_name'
Test-Kern 'kern: Konto-Key mit x.name ist rot' "card: (p, from) => [change('finance.label.from', from.name)]" $true 'finance.label.from'
Test-Kern 'kern: eigener Zeilen-Helfer ist rot' "const settlement = (n: V): CardLine => text('finance.label.x', n);`nexport default { card: (p, c) => [settlement(c.settlement_name)] };" $true 't.ts:2'
Test-Kern 'kern: Name im SQL ist rot' "const Q = 'x';`nconst r = db.one(``SELECT a.name AS account FROM finance.accounts a WHERE a.id = `$1``, [id]);" $true 't.ts:2'
Test-LintCase -Lint $lint -Name 'kern: der Rahmen von core zaehlt mit' -Files @{ 'packages\core\manifest.json' = '{"runtime":"kern"}'; 'provisioning\kern\src\ingress\x.ts' = "export const card = (c) => [text('finance.label.account', c.account_name)];" } -ExpectRed $true -ExpectText 'provisioning/kern/src/ingress/x.ts:1'
Test-Kern 'kern: Label im SQL ist gruen' "const r = db.one(``SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) AS account FROM finance.accounts a WHERE a.id = `$1``, [id]);" $false

if ($fails -eq 0) { Write-Host 'account_label_lint_test: alle Faelle bestanden' }
exit $fails
