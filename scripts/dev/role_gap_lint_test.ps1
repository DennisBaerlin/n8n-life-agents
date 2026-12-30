#Requires -Version 7.6
# Fall-Tests der Rollen-Luecken-Pruefung (scripts/lib/role_call_pairs.ps1, Zweig D von role_test_lint.ps1) in einem
# Wegwerf-Baum: Aufruf-Paare aus Workflows und aus Paketen im Dienst kern, Rollen-Segmente der Tests, Abgleich mit der schrumpfenden Liste, Katalog-Block.
# Kein Docker, kein git. Usage: .\scripts\dev\role_gap_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\role_call_pairs.ps1')
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL $Name $Detail" -ForegroundColor Red; $script:fails++ }
}
function Wf([string]$Cred, [string]$Query) {
    return (@{ name = 'agent.x'; nodes = @(@{ name = 'n'; credentials = @{ postgres = @{ id = $Cred } }; parameters = @{ query = $Query } }) } | ConvertTo-Json -Depth 8)
}

$P = 'packages'; $TD = 'tests/db'
$tree = New-TestTree @{
    "$P/finance/workflows/a.json" = (Wf '__CRED_POSTGRES_FINANCE_RW__' "SELECT finance.fn_book_x(`$1::jsonb), core.fn_today() -- core.fn_kommentar(")
    "$P/finance/workflows/b.json" = (Wf '__CRED_POSTGRES_WRITE__' 'SELECT finance.fn_owner_only()')
    "$P/core/workflows/c.json" = (Wf '__CRED_POSTGRES_CORE_RO__' 'SELECT agent.fn_owner_person_id()')
    "$TD/cross/test_a.sql" = "BEGIN;`nDO `$`$ BEGIN`n  SET LOCAL ROLE finance_rw;`n  PERFORM finance.fn_book_x('{}'::jsonb);`n  RESET ROLE;`n  PERFORM agent.fn_owner_person_id();`nEND `$`$;`nROLLBACK;`n"
}
try {
    $pairs = @(Get-RoleCallPairs -Root $tree)
    $keys = @($pairs | ForEach-Object { "$($_.Role)|$($_.Fn)" } | Sort-Object)
    Check 'Paare: Rolle und fn aus dem Postgres-Knoten, Owner-Rolle ausgenommen' (($keys -join ',') -eq 'core_ro|agent.fn_owner_person_id,finance_rw|core.fn_today,finance_rw|finance.fn_book_x') ($keys -join ',')

    $tested = @(Get-RoleTestedFns -Root $tree)
    Check 'getestet = Name im Rollen-Segment, Aufruf nach RESET ROLE zaehlt nicht' (($tested -join ',') -eq 'finance.fn_book_x') ($tested -join ',')

    $r = Compare-RoleGap -Pairs $pairs -Tested $tested -Allow @{}
    Check 'ohne Liste: ungetestete fns sind Fehler' ((@($r.Errors) -join '|') -match 'core\.fn_today' -and (@($r.Errors) -join '|') -match 'agent\.fn_owner_person_id' -and (@($r.Errors) -join '|') -notmatch 'fn_book_x') (@($r.Errors) -join '|')

    $r = Compare-RoleGap -Pairs $pairs -Tested $tested -Allow @{ 'core.fn_today' = 'Grund'; 'agent.fn_owner_person_id' = 'Grund' } -MaxEntries 3
    Check 'mit Liste: gruen' (@($r.Errors).Count -eq 0) (@($r.Errors) -join '|')

    $r = Compare-RoleGap -Pairs $pairs -Tested $tested -Allow @{ 'core.fn_today' = 'Grund'; 'agent.fn_owner_person_id' = 'Grund'; 'finance.fn_book_x' = 'Grund' } -MaxEntries 3
    Check 'Eintrag fuer getestete fn ist Orphan (Liste schrumpft)' ((@($r.Errors) -join '|') -match 'finance\.fn_book_x') (@($r.Errors) -join '|')

    $r = Compare-RoleGap -Pairs $pairs -Tested $tested -Allow @{ 'core.fn_today' = 'Grund'; 'agent.fn_owner_person_id' = 'Grund'; 'finance.fn_weg' = 'Grund' } -MaxEntries 3
    Check 'Eintrag fuer nicht mehr aufgerufene fn ist Orphan' ((@($r.Errors) -join '|') -match 'finance\.fn_weg') (@($r.Errors) -join '|')

    $r = Compare-RoleGap -Pairs $pairs -Tested $tested -Allow @{ 'core.fn_today' = ' '; 'agent.fn_owner_person_id' = 'Grund' } -MaxEntries 3
    Check 'Eintrag ohne Grund ist Fehler' ((@($r.Errors) -join '|') -match 'Grund') (@($r.Errors) -join '|')

    $r = Compare-RoleGap -Pairs $pairs -Tested $tested -Allow @{ 'core.fn_today' = 'Grund'; 'agent.fn_owner_person_id' = 'Grund' }
    Check 'Liste waechst nicht: neue ungetestete fn bleibt rot, auch mit Grund' ((@($r.Errors) -join '|') -match 'Hoechstzahl') (@($r.Errors) -join '|')

    $r = Compare-RoleGap -Pairs $pairs -Tested @($pairs | ForEach-Object { $_.Fn }) -Allow @{}
    Check 'leere Liste, alles getestet: gruen beim Standard-Deckel' (@($r.Errors).Count -eq 0) (@($r.Errors) -join '|')

    $blk = Get-RoleCatalogBlock -Pairs $pairs
    Check 'Katalog-Block: sortiert, je Paar eine Zeile' (($blk -match "\('core_ro', 'agent.fn_owner_person_id'\)") -and ($blk -match "\('finance_rw', 'finance.fn_book_x'\)") -and ($blk.IndexOf('core_ro') -lt $blk.IndexOf('finance_rw')))
} finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }

# Paket im Dienst kern: Rolle aus db.as('<rolle>') und { fn, role }; ein Zwilling (ohne runtime kern) zaehlt nicht.
$code = @'
// ctx.db.as('estate_rw').one('SELECT estate.fn_kommentar()')
const SQL = `SELECT estate.fn_const($1) -- estate.fn_sql_kommentar(
  FROM core.fn_today()`;
const PICK: Record<string, string> = { a: 'SELECT estate.fn_pick_a($1)', b: "SELECT estate.fn_pick_b($1)" };
const SECOND = 'estate.fn_second';
const db = (ctx: ReadContext) => ctx.db.as('estate_ro');
export default defineWriteTool({
  description: 'Never call estate.fn_only_named( yourself',
  write: { fn: 'estate.fn_set', role: 'estate_rw' },
  alsoWrites: [SECOND],
  async run(i, ctx) {
    const own = ctx.db.as('estate_rw');
    await own.fn<{ a: string }>('estate.fn_preview', { a: 1 });
    await ctx.db.as('estate_rw').one<{ t: Record<string, string> }>(SQL, [estate.fn_no_sql(1)]);
    await db(ctx).many(PICK[i.kind]!, []);
    await ctx.write({ fn: 'estate.fn_owner', role: 'host' }, {});
    return ctx.db.as('host').one('SELECT estate.fn_host_only()');
  },
});
'@
$want = 'estate_ro|estate.fn_pick_a,estate_ro|estate.fn_pick_b,estate_rw|core.fn_today,estate_rw|estate.fn_const,estate_rw|estate.fn_preview,estate_rw|estate.fn_second,estate_rw|estate.fn_set'
foreach ($c in @(@{ n = 'Dienst: Rolle und fn aus db.as und write'; mf = '{ "runtime": "kern" }'; want = $want }, @{ n = 'Zwilling zaehlt nicht'; mf = '{}'; want = '' })) {
    $tree = New-TestTree @{ "$P/estate/manifest.json" = $c.mf; "$P/estate/kern/tools/x.ts" = $code }
    try { $got = @(Get-RoleCallPairs -Root $tree | ForEach-Object { "$($_.Role)|$($_.Fn)" } | Sort-Object) -join ',' } finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }
    Check $c.n ($got -eq $c.want) $got
}
# Eine Rolle, deren Aufruf der Leser nicht findet, faellt nicht still weg.
$tree = New-TestTree @{ "$P/estate/manifest.json" = '{ "runtime": "kern" }'; "$P/estate/kern/lib/y.ts" = "export const a = (ctx) => shared(ctx.db.as('estate_rw'), 1);`nexport const b = (ctx, r) => ctx.db.as(r).one('SELECT 1');`nexport const c = (ctx) => ctx.db.as('estate_rw').one(IMPORTED, []);`nexport const d = { fn: PICKED, role: 'estate_rw' };`nexport const e = { fn: x ? 'estate.fn_e1' : 'estate.fn_e2', role: 'estate_rw' };" }
try { $all = @(Get-KernRoleCalls (Join-Path $tree "$P/estate")); $bad = @($all | Where-Object { -not $_.Fn }) } finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }
Check 'Dienst: je Zweig eine fn' ((@($all | Where-Object { $_.Fn } | ForEach-Object { $_.Fn }) -join ',') -eq 'estate.fn_e1,estate.fn_e2') ''
Check 'Dienst: weitergereichte oder berechnete Rolle, SQL aus anderer Datei und berechnete fn werden gemeldet' ($bad.Count -eq 4 -and $bad[0].Where -match 'packages/estate/kern/lib/y\.ts') (($bad | ForEach-Object { $_.Where }) -join ',')   # lint-ignore: erfundener Pfad

$tree = New-TestTree @{ "$P/estate/manifest.json" = '{ "runtime": "kern" }'; "$P/estate/kern/tools/z.ts" = "const A = 'estate.fn_a';`nexport default defineWriteTool({ alsoWrites: [A, IMPORTED], action: 'like estate.fn_other(', params: (i) => i });" }
try { $all = @(Get-KernRoleCalls (Join-Path $tree "$P/estate") | ForEach-Object { "$($_.Fn)" }) } finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }
Check 'Dienst: alsoWrites endet an seiner Klammer, ein nicht lesbarer Eintrag wird gemeldet' (($all -join ',') -eq 'estate.fn_a,') ($all -join ',')

# Der Rahmen gehoert zu core: Er reicht die Rolle des Aufrufers weiter (role, call.role), gezaehlt wird an dessen Stelle. Eine Rolle als Text zaehlt.
$frame = @'
export const own = (deps) => ({ db: { as: (role) => deps.db.as(role) } });
export async function card(db, r) {
  await db.tx('host', async (q) => q.one('SELECT core.fn_frame_owner()'));
  await db.as(r.call.role).fn(r.call.fn, r.params);
  return db.as('core_ro').fn<{ t: string }>('core.fn_frame_texts', {});
}
'@
foreach ($c in @(
        @{ n = 'Rahmen: feste Rolle zaehlt, weitergereichte und host nicht'; ts = $frame; want = 'core_ro|core.fn_frame_texts' }
        @{ n = 'Rahmen: selbst gebaute Rolle wird gemeldet, ohne Zeile mit leerer Rolle'; ts = 'export const a = (db, pkg) => db.as(`${pkg}_ro`).one(''SELECT core.fn_today()'');'; want = '|' })) {
    $tree = New-TestTree @{ "$P/core/manifest.json" = '{ "runtime": "kern" }'; 'provisioning/kern/src/park.ts' = $c.ts }
    try { $got = @(Get-KernRoleCalls (Join-Path $tree "$P/core") | ForEach-Object { "$($_.Role)|$($_.Fn)" }) -join ',' } finally { Remove-Item -Recurse -Force $tree -ErrorAction SilentlyContinue }
    Check $c.n ($got -ceq $c.want) $got
}

if ($fails -eq 0) { Write-Host 'PASS role_gap_lint_test' -ForegroundColor Green } else { Write-Host "role_gap_lint_test: $fails Fehler" -ForegroundColor Red }
exit $fails
