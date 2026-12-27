#Requires -Version 7.6
# Selbsttest der Markerzeilen NEXT_STEP und HANDOVER im Direkt-Test (scripts/lib/next_step_marker.ps1). Kein Substrat, keine Kosten.
# Haelt fest: Der Direkt-Test nimmt die Zeile wie der Relay aus dem Agententext und gibt sie als Knopf mit; das Muster ist
# dasselbe, das der Relay-Baustein in sein JavaScript einsetzt (eine Quelle, kein zweites Regex). Dazu die Beschriftung des
# System-Schritts (Get-SystemNextStepLabel), NEXT_STEP_BUTTON im Judge-Prompt (lib/judge_prompt.ps1) und dessen Verdrahtung in n8n_test.ps1.
# Die Abgabe-Regel gibt es in drei Sprachen (PowerShell, JavaScript, SQL; scripts/lib/next_step_marker.ps1). Eine Fall-Tabelle hier laeuft
# durch PowerShell und das echte JavaScript (node lokal, sonst Docker) und wird nach tests/db/core/test_handover_line_rule.sql geschrieben
# (SQL-Fassung, laeuft in db_test); ein veralteter DB-Test ist rot -> -Write.
# Usage:  .\scripts\dev\next_step_marker_test.ps1 [-Write]
# Exit-Code = Anzahl Fehler.
param([switch]$Write)
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$CRED_TELEGRAM = @{ id = 'x'; name = 'x' }
. (Join-Path $repo 'scripts\build\lib\build_helpers.ps1')
. (Join-Path $repo 'scripts\build\lib\telegram_photo.ps1')   # Resolve-MessageMark
. (Join-Path $repo 'scripts\lib\judge_prompt.ps1')
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')   # Assert-That

Write-Host "Trennen der Markerzeile"
$s = Split-NextStepMarker "Gern! Als Naechstes die Haushalts-Einrichtung.`nNEXT_STEP"
Assert-That ($s.marker -eq $true -and $s.text -eq 'Gern! Als Naechstes die Haushalts-Einrichtung.') 'letzte Zeile NEXT_STEP: aus dem Text, marker = true'
$s = Split-NextStepMarker "Gern!`n  NEXT_STEP  `nOder schreib mir."
Assert-That ($s.marker -eq $true -and $s.text -eq "Gern!`nOder schreib mir.") 'auch mitten im Text und mit Leerzeichen: Zeile weg (wie der Relay)'
$s = Split-NextStepMarker "Gern!`r`nNEXT_STEP`r`n"
Assert-That ($s.marker -eq $true -and $s.text -eq 'Gern!') 'CRLF'
$s = Split-NextStepMarker 'Das Wort NEXT_STEP im Satz oder NEXT_STEP: Wert bleibt stehen.'
Assert-That ($s.marker -eq $false -and $s.text -match 'NEXT_STEP im Satz') 'nur eine ganze Zeile ist der Marker'
$s = Split-NextStepMarker ''
Assert-That ($s.marker -eq $false -and $s.text -eq '') 'leerer Text'

Write-Host "Ein Muster fuer Relay und Direkt-Test"
$chain = New-TelegramRelayChain -Name 'T' -Pos @(0, 0) -TextJs "'x'" -ChatIdExpr '1'
$js = [string]$chain.Nodes[0].parameters.jsCode
$m = [regex]::Match($js, 'filter\(\(l\) => !/(.+?)/\.test\(l\)')
Assert-That ($m.Success -and $m.Groups[1].Value -ceq $script:NextStepMarkerPattern) "Relay-Code filtert mit demselben Muster ($($script:NextStepMarkerPattern))"

Write-Host "Abgabe-Zeile HANDOVER (PowerShell, JavaScript, SQL)"
$bt = [string][char]96
$table = [System.Collections.Generic.List[object]]@()
function Add-HandoverCase([string]$In, [bool]$Hand, [string]$Target, [string]$Out) { $table.Add([ordered]@{ in = $In; hand = $Hand; target = $Target; out = $Out }) }
foreach ($x in @(@('HANDOVER', ''), @('HANDOVER:', ''), @('HANDOVER.', ''), @('HANDOVER: finance_advisor', 'finance_advisor'), @('HANDOVER finance', 'finance'), @('  handover : agent.Monitor.  ', 'monitor'),
        @('**HANDOVER:** finance', 'finance'), @('**HANDOVER: finance_advisor**', 'finance_advisor'), @("${bt}HANDOVER: monitor${bt}", 'monitor'), @('__HANDOVER__', ''), @('Handover erledigt', 'erledigt'), @('HANDOVER: montor', 'montor'))) {
    Add-HandoverCase "Ein Satz.`n$($x[0])" $true $x[1] 'Ein Satz.'
}
Add-HandoverCase "Gern.`n  handover  `n`n" $true '' 'Gern.'
foreach ($x in @('HANDOVERS', 'HANDOVER finance monitor', 'HANDOVER: an die Buchhaltung', 'Jetzt HANDOVER: finance', 'HANDOVER_finance_x y')) { Add-HandoverCase "Ein Satz.`n$x" $false '' "Ein Satz.`n$x" }
Add-HandoverCase 'Das Wort HANDOVER im Satz bleibt.' $false '' 'Das Wort HANDOVER im Satz bleibt.'
Add-HandoverCase '' $false '' ''
# Ueberschrift, unbekanntes Ziel und Kleinschreibung mitten im Text: keine Abgabe, die Zeile bleibt.
foreach ($x in @('**Handover:**', 'Handover', 'HANDOVER', 'HANDOVER:', 'HANDOVER: erledigt', 'handover: finance')) { Add-HandoverCase "Erst das.`n$x`n- Punkt eins" $false '' "Erst das.`n$x`n- Punkt eins" }
# Eindeutige Marke (gross, bekanntes Ziel): ueberall eine Abgabe, sonst ginge der Auftrag verloren.
foreach ($x in @(@('HANDOVER: finance_advisor', 'finance_advisor'), @('**HANDOVER:** agent.monitor', 'monitor'))) { Add-HandoverCase "Erst das.`n$($x[0])`nNoch was." $true $x[1] "Erst das.`nNoch was." }
Add-HandoverCase "Satz.`nHANDOVER: finance`n---" $true 'finance' "Satz.`n---"
Add-HandoverCase "Eins.`nHANDOVER: finance`nZwei.`nHANDOVER: monitor" $true 'monitor' "Eins.`nZwei."
# Das Ziel kommt von der letzten eindeutigen Marke, nicht von einer schwaecheren letzten Zeile; Gross/klein des Ziels ist egal.
Add-HandoverCase "Satz.`nHANDOVER: finance`nDanke.`nHANDOVER" $true 'finance' "Satz.`nDanke."
Add-HandoverCase "Satz.`nHANDOVER: finance`nHandover erledigt" $true 'finance' 'Satz.'
Add-HandoverCase "Satz.`nHANDOVER: Finance`nDanke." $true 'finance' "Satz.`nDanke."
Add-HandoverCase "Satz.`nHANDOVER: Agent.Finance_Advisor`nDanke." $true 'finance_advisor' "Satz.`nDanke."
# Nur die Zeile, dahinter nichts Gesagtes (SQL-Spalte said).
Add-HandoverCase "HANDOVER: finance`n`n" $true 'finance' ''
Add-HandoverCase "HANDOVER: finance`nCHOICES Ja | Nein" $true 'finance' 'CHOICES Ja | Nein'
# System-Zeilen dahinter zaehlen beim Suchen der letzten Zeile nicht; sie entfernt danach der jeweilige Nutzer.
foreach ($x in @('CHOICES Ja | Nein', '**CHOICES** Ja | Nein', 'CHOICES: Ja | Nein', '**CHOICES:** Ja | Nein', '**CHOICES: Ja | Nein**', '**CHOICES:**', 'NEXT_STEP', 'next_step', 'NO_REPLY')) {
    Add-HandoverCase "Satz.`nHANDOVER`n$x" $true '' "Satz.`n$x"
    Add-HandoverCase "Satz.`nhandover: finance`n`n$x`n" $true 'finance' "Satz.`n`n$x"
}
# Uebergabe-Satz (sentence): nur der erste Satz vor der Abgabe. Datum, Betrag, Abkuerzung und Ordnungszahl beenden keinen Satz; im Zweifel
# bleibt lieber mehr stehen (eine Zahl mit Punkt beendet nie einen, auch nicht am echten Satzende).
$cuts = [ordered]@{
    'Das trage ich zum 31.12. ein und melde mich danach.' = $null
    'Ich gebe den Eintrag zum 31.12.2026 weiter. Danach geht es weiter.' = 'Ich gebe den Eintrag zum 31.12.2026 weiter.'
    'Das endet am 31.12. Der Rest bleibt.' = $null
    'Die Rate steigt am 1. Januar auf 8.790,15 Euro. Das gilt ab dann.' = 'Die Rate steigt am 1. Januar auf 8.790,15 Euro.'
    'Das betrifft z. B. Versicherungen bzw. Verträge. Noch mehr.' = 'Das betrifft z. B. Versicherungen bzw. Verträge.'
    'Das sind d. h. insgesamt ca. 640 Euro inkl. Gebühr. Gut so.' = 'Das sind d. h. insgesamt ca. 640 Euro inkl. Gebühr.'
    'Die Muster GmbH & Co. KG bucht Nr. 12 ab. Ende.' = 'Die Muster GmbH & Co. KG bucht Nr. 12 ab.'
    'Wird eingetragen! Danach geht es weiter.' = 'Wird eingetragen!'
    'Soll das so sein? Ja, gern.' = 'Soll das so sein?'
    'Ich gebe das weiter: 735,20 € im Monat' = $null
    "Ich gebe das weiter`n`nNoch ein Absatz." = 'Ich gebe das weiter'
    'Das Ende des Sparplans (735,20 € im Monat) wird jetzt eingetragen. Er läuft nicht weiter.' = 'Das Ende des Sparplans (735,20 € im Monat) wird jetzt eingetragen.'
    'We pass on the rate, e.g. 415 euros, approx. on Dec. 31. Done.' = $null
    'The entry is passed on. It ends soon.' = 'The entry is passed on.'
    '요청하신 내용을 담당자에게 전달합니다. 다음 단계로 진행합니다.' = '요청하신 내용을 담당자에게 전달합니다.'
    'Gern! Das Ende des Sparplans wird eingetragen. Danach ist Schluss.' = 'Gern! Das Ende des Sparplans wird eingetragen.'
    'Alles klar. Das Ende des Sparplans wird eingetragen. Danach ist Schluss.' = 'Alles klar. Das Ende des Sparplans wird eingetragen.'
    'Die Frage "Wie hoch ist die Rate?" beantwortet der Berater. Mehr folgt.' = 'Die Frage "Wie hoch ist die Rate?" beantwortet der Berater.'
    'Das ist (wirklich!) so gewollt. Mehr folgt.' = 'Das ist (wirklich!) so gewollt.'
    'Das sind 46.917 Euro zzgl. MwSt. im Monat. Mehr folgt.' = 'Das sind 46.917 Euro zzgl. MwSt. im Monat.'
    'Das gilt ab 15. Jul. 2026 laut Hr. Muster neu. Mehr folgt.' = 'Das gilt ab 15. Jul. 2026 laut Hr. Muster neu.'
}
foreach ($k in $cuts.Keys) { Add-HandoverCase "$k`nHANDOVER: finance" $true 'finance' $k; $table[-1]['sentence'] = $(if ($null -eq $cuts[$k]) { $k } else { $cuts[$k] }) }
Add-HandoverCase "Das gebe ich jetzt weiter. Satz zwei.`nHANDOVER: finance`nCHOICES Ja | Nein" $true 'finance' "Das gebe ich jetzt weiter. Satz zwei.`nCHOICES Ja | Nein"; $table[-1]['sentence'] = 'Das gebe ich jetzt weiter.'
# Nur HANDOVER in Grossbuchstaben kuerzt: eine Antwort, deren letzte Zeile nur so aussieht, behaelt ihren Text.
Add-HandoverCase "Punkt eins ist erledigt. Punkt zwei auch.`nHandover erledigt" $true 'erledigt' 'Punkt eins ist erledigt. Punkt zwei auch.'; $table[-1]['sentence'] = 'Punkt eins ist erledigt. Punkt zwei auch.'
Add-HandoverCase "Punkt eins ist erledigt. Punkt zwei auch.`nCHOICES Ja | Nein`n**Handover:**" $true '' "Punkt eins ist erledigt. Punkt zwei auch.`nCHOICES Ja | Nein"; $table[-1]['sentence'] = "Punkt eins ist erledigt. Punkt zwei auch.`nCHOICES Ja | Nein"
Add-HandoverCase 'Satz eins. Satz zwei.' $false '' 'Satz eins. Satz zwei.'; $table[-1]['sentence'] = ''
# cut = echte Abgabe (HANDOVER gross oder bekanntes Ziel), rest = ganzer Text, wenn er mehr als den Uebergabe-Satz traegt.
Add-HandoverCase "Das gebe ich jetzt weiter. Satz zwei.`nhandover: finance" $true 'finance' 'Das gebe ich jetzt weiter. Satz zwei.'; $table[-1]['sentence'] = 'Das gebe ich jetzt weiter.'; $table[-1]['cut'] = $true; $table[-1]['rest'] = 'Das gebe ich jetzt weiter. Satz zwei.'
Add-HandoverCase "Das gebe ich jetzt weiter.`nHANDOVER: montor" $true 'montor' 'Das gebe ich jetzt weiter.'; $table[-1]['cut'] = $true; $table[-1]['rest'] = ''
Add-HandoverCase "Punkt eins ist fertig. Punkt zwei auch.`nHandover erledigt" $true 'erledigt' 'Punkt eins ist fertig. Punkt zwei auch.'; $table[-1]['cut'] = $false; $table[-1]['rest'] = ''
# Im Zweifel haengt der Text an: Liste, kurze Saetze, Rueckfrage; eine zweite Abgabe-Zeile gehoert nie dazu.
foreach ($x in @("Deine Konten:`n- Giro 1`n- Tagesgeld 2", 'Punkt eins. Punkt zwei.', 'Welches Konto meinst du?', 'Das endet am 31.12. Der Rest bleibt.')) { Add-HandoverCase "$x`nHANDOVER: montor" $true 'montor' $x; $table[-1]['cut'] = $true; $table[-1]['rest'] = $x }
Add-HandoverCase "Teil eins ist fertig. Teil zwei auch.`nHANDOVER: montor`nHANDOVER: finance" $true 'finance' "Teil eins ist fertig. Teil zwei auch.`nHANDOVER: montor"; $table[-1]['rest'] = 'Teil eins ist fertig. Teil zwei auch.'
foreach ($c in $table) {
    $r = Split-HandoverMarker $c.in
    foreach ($k in 'cut', 'rest') { if ($c.Contains($k)) { Assert-That ("$($r.$k)" -ceq "$($c[$k])") "PowerShell, ${k}: $(ConvertTo-Json -Compress -InputObject $c.in)" } else { $c[$k] = $r.$k } }
    Assert-That ($r.marker -eq $c.hand -and $r.target -ceq $c.target -and $r.text -ceq $c.out) "PowerShell: $(ConvertTo-Json -Compress -InputObject $c.in)"
    if ($c.Contains('sentence')) { Assert-That ("$($r.sentence)" -ceq $c.sentence) "PowerShell, Satz: $(ConvertTo-Json -Compress -InputObject $c.sentence) (got $(ConvertTo-Json -Compress -InputObject "$($r.sentence)"))" }
    else { $c['sentence'] = "$($r.sentence)" }   # uebrige Faelle: JavaScript und SQL muessen wie PowerShell entscheiden
}
$code = "const split = $($script:HandoverSplitJs);`nconst T = $(ConvertTo-Json -Compress -InputObject @($table));`nfor (const c of T) { const r = split(c.in); console.log((r.hand === c.hand && r.target === c.target && r.text === c.out && r.sentence === c.sentence && r.cut === c.cut && r.rest === c.rest ? 'ok ' : 'FAIL ') + JSON.stringify(c.in)); }"
$node = if (Get-Command node -CommandType Application -ErrorAction SilentlyContinue) { $code | & node - } else {
    $image = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $repo 'provisioning/compose/compose.yml')), 'node:24-alpine@sha256:[0-9a-f]{64}').Value
    $code | & docker run --rm -i --network none $image node -
}
$node = @($node)
# Niemand uebernimmt: fester Katalog-Text; schrieb ein Abgebender mehr als einen Satz, haengt sein ganzer Text an.
$openCode = "const T = { 'core.orch.handover_open': 'OFFEN', 'core.orch.handover_part': 'TEIL:' }; const o = $($script:HandoverOpenJs); console.log(JSON.stringify([o([{ rest: '' }], T), o([{ rest: '' }, { rest: 'A eins. A zwei.' }, { rest: 'B eins. B zwei.' }], T), o([{ rest: '' }], null)]));"
$open = if (Get-Command node -CommandType Application -ErrorAction SilentlyContinue) { $openCode | & node - } else { $openCode | & docker run --rm -i --network none $image node - }
Assert-That ("$open" -ceq '["OFFEN","TEIL:\nA eins. A zwei.\n\nB eins. B zwei.","core.orch.handover_open"]') "JavaScript, fester Text (got $open)"
$wfJson = [System.IO.File]::ReadAllText((Get-ChildItem (Join-Path $repo 'packages/core/workflows') -Filter '*agent.orchestrator.main_route.json' | Select-Object -First 1).FullName) | ConvertFrom-Json
$jsOf = { param($n) [string](($wfJson.nodes | Where-Object name -ceq $n).parameters.jsCode) }
foreach ($n in 'Relay compose', 'Button handover reply', 'Relay onboarding cb split', 'Relay plan general split', 'Relay command notfall split') { Assert-That ((& $jsOf $n).Contains('core.orch.handover_open')) "fester Text im Knoten '$n'" }
$skipJs = [string](($wfJson.nodes | Where-Object name -ceq 'Run plan rollout').parameters.workflowInputs.value.skip)
foreach ($n in 'Relay onboarding cb split', 'Relay plan general split', 'Relay command notfall split', 'Button handover reply', 'Relay compose') { Assert-That ($skipJs.Contains("`$('$n')") -and $skipJs.Contains('.open === true')) "keine Karte der Abfolge unter dem festen Text: '$n'" }
# [Jetzt eintragen] und core.sub_handoff_next: der Text des Buchhalters bleibt ungekuerzt (Rueckfrage), nur eine Antwort aus der blossen
# Abgabe-Zeile (auch mit NO_REPLY) wird zum festen Text; NO_REPLY allein bleibt still. Gespielt werden die gebauten Knoten.
$subJson = [System.IO.File]::ReadAllText((Get-ChildItem (Join-Path $repo 'packages/core/workflows') -Filter '*core.sub_handoff_next.json' | Select-Object -First 1).FullName) | ConvertFrom-Json
$keepCases = @("HANDOVER: finance_advisor", "Handover", "HANDOVER: finance_advisor`nNO_REPLY", "Eintrag ist drin. Welches Konto?`nHANDOVER: finance_advisor", 'NO_REPLY', 'Eintrag ist drin. Alles gut.')
$keepCode = "const C = $(ConvertTo-Json -Compress -InputObject $keepCases); const H = $(ConvertTo-Json -Compress -InputObject (& $jsOf 'Relay handoff finance split')); const S = $(ConvertTo-Json -Compress -InputObject ([string](($subJson.nodes | Where-Object name -ceq 'Reply text').parameters.jsCode)));`n" +
    "const play = (code, o) => new Function('`$', code)((n) => ({ isExecuted: true, first: () => ({ json: n === 'Start' ? { open_text: 'OFFEN' } : n === 'Resolve callback sender' ? { t: { 'core.orch.handover_open': 'OFFEN' } } : { output: o } }) }))[0].json.text || '';`n" +
    "console.log(JSON.stringify([C.map((o) => play(H, o)), C.map((o) => play(S, o))]));"
$keep = if (Get-Command node -CommandType Application -ErrorAction SilentlyContinue) { $keepCode | & node - } else { $keepCode | & docker run --rm -i --network none $image node - }
$want = '["OFFEN","OFFEN","OFFEN","Eintrag ist drin. Welches Konto?","","Eintrag ist drin. Alles gut."]'
Assert-That ("$keep" -ceq "[$want,$want]") "[Jetzt eintragen] und core.sub_handoff_next: nie Stille nach einer blossen Abgabe-Zeile (got $keep)"
# Abgabe des Routers selbst (Satz und HANDOVER ohne Werkzeug): bekanntes Ziel ruft das Netz, sonst kommt der feste Text, nie der Satz.
$ownCode = "const HC = $(ConvertTo-Json -Compress -InputObject (& $jsOf 'Handover check')); const RC = $(ConvertTo-Json -Compress -InputObject (& $jsOf 'Relay compose'));`n" + @'
const play = (o) => {
  const d = { 'Orchestrator agent': { output: o }, 'Resolve sender': { t: { 'core.orch.handover_open': 'OFFEN' } } };
  const $ = (n) => ({ isExecuted: n in d, first: () => { if (!(n in d)) throw new Error(n); return { json: d[n] }; } });
  const run = (code, i) => new Function('$', '$input', code)($, { first: () => ({ json: i }) })[0].json;
  const h = d['Handover check'] = run(HC, {});
  return [h.agent, run(RC, h.net ? { net_run: true, net_output: 'Antwort.' } : {}).body];
};
console.log(JSON.stringify(['Das gebe ich weiter.\nHANDOVER: finance', 'Das gebe ich weiter.\nHANDOVER: buchhalter', 'Hallo!'].map(play)));
'@
$own = if (Get-Command node -CommandType Application -ErrorAction SilentlyContinue) { $ownCode | & node - } else { $ownCode | & docker run --rm -i --network none $image node - }
Assert-That ("$own" -ceq '[["agent.finance","Antwort."],["","OFFEN"],["","Hallo!"]]') "Abgabe des Routers ohne Aufruf (got $own)"
Assert-That ($node.Count -eq $table.Count) "JavaScript: alle $($table.Count) Faelle gelaufen (got $($node.Count))"
foreach ($l in $node) { Assert-That ($l.StartsWith('ok ')) "JavaScript: $($l -replace '^(ok|FAIL) ')" }
# Die SQL-Fassung (Previous specialist) laesst NO_REPLY-Zeilen weg wie Relay compose.
$sqlCases = @($table | ForEach-Object { [ordered]@{ in = $_.in; hand = $_.hand; out = ((@($_.out -split "`n") | Where-Object { $_ -notmatch $script:NoReplyMarkerPattern }) -join "`n").Trim()
    said = [bool]@($_.out -split "`n" | Where-Object { $_.Trim() -and $_ -cnotmatch $script:HandoverSkipPattern }); sentence = ((@($_.sentence -split "`n") | Where-Object { $_ -notmatch $script:NoReplyMarkerPattern }) -join "`n").Trim() } })
$sql = @"
-- tests/db/core/test_handover_line_rule.sql
-- GENERIERT: scripts/dev/next_step_marker_test.ps1 -Write (Fall-Tabelle dort, Ausdruck Get-HandoverSplitSql in scripts/lib/next_step_marker.ps1).
-- Die SQL-Fassung der Abgabe-Regel (Orchestrator-Knoten Previous specialist) entscheidet wie PowerShell und JavaScript.
BEGIN;
DO `$t`$
DECLARE c jsonb; r record;
BEGIN
  FOR c IN SELECT value FROM jsonb_array_elements(`$c`$[
$(($sqlCases | ForEach-Object { '    ' + (ConvertTo-Json -Compress -InputObject $_) }) -join ",`n")
  ]`$c`$::jsonb) LOOP
    SELECT l.hand, l.reply, l.said, l.sentence INTO r FROM $(Get-HandoverSplitSql "c->>'in'") l;
    IF r.hand IS DISTINCT FROM (c->>'hand')::boolean OR r.said IS DISTINCT FROM (c->>'said')::boolean OR COALESCE(r.sentence, '') <> c->>'sentence' OR btrim(COALESCE(r.reply, ''), E' \n') <> c->>'out' THEN
      RAISE EXCEPTION 'FAIL: % -> %', c, r;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS Abgabe-Regel in SQL ($($sqlCases.Count) Faelle)';
END `$t`$;
ROLLBACK;

"@ -replace "`r`n", "`n"
$sqlFile = Join-Path $repo 'tests/db/core/test_handover_line_rule.sql'
if ($Write) { [System.IO.File]::WriteAllText($sqlFile, $sql, [System.Text.UTF8Encoding]::new($false)) }
Assert-That ((Test-Path -LiteralPath $sqlFile) -and ([System.IO.File]::ReadAllText($sqlFile) -replace "`r`n", "`n") -ceq $sql) 'DB-Test test_handover_line_rule.sql ist aktuell (sonst -Write)'
$prevSql = [System.IO.File]::ReadAllText((Join-Path $repo 'packages/core/db/migrations/R__fn_previous_specialist.sql'))
Assert-That ($prevSql.Contains((Get-HandoverSplitSql 'r.txt'))) 'agent.fn_previous_specialist enthaelt die gemeinsame SQL-Fassung Zeichen fuer Zeichen'
Assert-That ($js.Contains($script:HandoverSplitJs)) 'Relay-Kette trennt die Abgabe mit dem gemeinsamen Baustein'
$own = @(Get-ChildItem (Join-Path $repo 'packages/*/build') -Recurse -Filter *.ps1 | Where-Object { Select-String -LiteralPath $_.FullName -Pattern 'Handover(Marker|Inline)Pattern' -Quiet } | ForEach-Object Name)
Assert-That ($own.Count -eq 0) "kein Workflow nutzt die Muster an HandoverSplitJs/Get-HandoverSplitSql vorbei ($($own -join ', '))"
$orch = [System.IO.File]::ReadAllText((Join-Path $repo 'packages\core\build\workflows\agent.orchestrator.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Assert-That ($orch -notmatch 'HANDOVER\\s\*|HANDOVER\(\?:' -and $orch -match "Replace\('__SPLIT_HAND__', \`$script:HandoverSplitJs\)") 'Orchestrator ohne eigenes Muster, Relay compose setzt den gemeinsamen Baustein ein'

Write-Host "Knopf und Judge-Prompt"
$rd = '{ "Household status read": [ { "data": { "main": [ [ { "json": { "step": { "kind": "section", "label": "Kredite" } } } ] ] } } ], "Guide Agent": [ { "data": { "main": [ [ { "json": { "output": "x" } } ] ] } } ] }' | ConvertFrom-Json
Assert-That ((Get-SystemNextStepLabel $rd) -eq 'Kredite') 'Beschriftung des System-Schritts aus dem runData'
Assert-That ((Get-SystemNextStepLabel ('{ "Guide Agent": [ { "data": { "main": [ [ { "json": { "output": "x" } } ] ] } } ] }' | ConvertFrom-Json)) -eq '') 'ohne Schritt-Knoten leer'
$with = [pscustomobject]@{ task = 'x'; actual_output = 'Antwort'; next_step_button = 'Kredite' }
Assert-That ((Format-JudgeUserText $with) -match 'NEXT_STEP_BUTTON[^\n]*\nKredite\n') 'User-Text traegt den Knopf'
Assert-That ((Format-JudgeUserText ([pscustomobject]@{ task = 'x'; actual_output = 'Antwort' })) -notmatch 'NEXT_STEP_BUTTON') 'ohne Knopf kein Abschnitt'
Assert-That ((Get-JudgeSystemText) -match 'NEXT_STEP_BUTTON' -and (Get-JudgeSystemText 'approved') -match 'NEXT_STEP_BUTTON') 'System-Text erklaert das Feld in beiden Fassungen'
$nt = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\n8n_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Assert-That ($nt -match 'Split-NextStepMarker' -and $nt -match 'next_step_button = \$stepLabel') 'n8n_test trennt die Zeile und schreibt next_step_button ins Buendel'

if ($failed -eq 0) { Write-Host "next_step_marker_test: alles gruen." -ForegroundColor Green } else { Write-Host "next_step_marker_test: $failed Fehler." -ForegroundColor Red }
exit $failed
