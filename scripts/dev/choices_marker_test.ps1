#Requires -Version 7.6
# Selbsttest der Berater-Markerzeile CHOICES im Direkt-Test (scripts/lib/choices_marker.ps1). Kein Substrat, keine Kosten.
# Haelt fest: Der Direkt-Test nimmt die Zeile wie der Relay aus dem Agententext und gibt die Optionen als Knoepfe an den Bewerter;
# ungueltige Zeilen verschwinden ohne Knoepfe (nie roh beim Nutzer).
# Dazu die feste Antwort nach einer Karte (Add-AgentReplyNodes, scripts/build/lib/agent_routing.ps1): eine Fall-Tabelle laeuft durch das
# echte JavaScript des Knotens 'Final reply' (node lokal, sonst Docker).
# Usage:  .\scripts\dev\choices_marker_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$CRED_TELEGRAM = @{ id = 'x'; name = 'x' }
. (Join-Path $repo 'scripts\build\lib\build_helpers.ps1')
. (Join-Path $repo 'scripts\build\lib\agent_routing.ps1')
. (Join-Path $repo 'scripts\lib\choices_marker.ps1')
. (Join-Path $repo 'scripts\lib\judge_prompt.ps1')
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')   # Assert-That

Write-Host "Trennen der Markerzeile"
$s = Split-ChoicesMarker "Welches Ziel soll gelten?`nCHOICES 3 Monate (empfohlen) | 6 Monate | Anders"
Assert-That ($s.text -eq 'Welches Ziel soll gelten?' -and $s.options.Count -eq 3 -and $s.options[0] -eq '3 Monate (empfohlen)') 'letzte Zeile: drei Knoepfe, Empfehlung zuerst, Text ohne Zeile'
$s = Split-ChoicesMarker "Los?`r`nCHOICES Los geht's | Später`r`n"
Assert-That ($s.text -eq 'Los?' -and $s.options.Count -eq 2 -and $s.options[1] -eq 'Später') 'CRLF, Umlaut, Apostroph, Leerzeile am Ende'
$s = Split-ChoicesMarker "Frage?`nCHOICES nur eine"
Assert-That ($s.text -eq 'Frage?' -and $s.options.Count -eq 0) 'eine Option: Zeile weg, keine Knoepfe'
$s = Split-ChoicesMarker "Frage?`nCHOICES a | b | c | d"
Assert-That ($s.options.Count -eq 0) 'vier Optionen: keine Knoepfe'
$s = Split-ChoicesMarker "Frage?`nCHOICES Das ist eine viel zu lange Option | Nein"
Assert-That ($s.options.Count -eq 0) 'Option ueber 24 Zeichen: keine Knoepfe'
$s = Split-ChoicesMarker "Frage?`nCHOICES https://x.example | Nein"
Assert-That ($s.options.Count -eq 0) 'Link in einer Option: keine Knoepfe'
$s = Split-ChoicesMarker "CHOICES Ja | Nein`nNoch ein Satz danach."
Assert-That ($s.text -eq 'Noch ein Satz danach.' -and $s.options.Count -eq 0) 'nicht letzte Zeile: Zeile weg, keine Knoepfe'
$s = Split-ChoicesMarker 'Die CHOICES im Satz bleiben stehen.'
Assert-That ($s.text -eq 'Die CHOICES im Satz bleiben stehen.' -and $s.options.Count -eq 0) 'nur eine Zeile am Zeilenanfang ist der Marker'
$s = Split-ChoicesMarker "Frage?`nCHOICES: Ja | Nein"
Assert-That ($s.text -eq 'Frage?' -and $s.options.Count -eq 2) 'CHOICES mit Doppelpunkt: Knoepfe'
$s = Split-ChoicesMarker "Frage?`n**CHOICES** Ja | Nein"
Assert-That ($s.text -eq 'Frage?' -and $s.options.Count -eq 2) 'fett gesetztes CHOICES: Knoepfe'
foreach ($x in '**CHOICES:** Ja | Nein', '**CHOICES**: Ja | Nein', '__Choices:__ Ja | Nein', '*CHOICES:* Ja | Nein', '**CHOICES: Ja | Nein**', '**CHOICES:**Ja | Nein', 'CHOICES:Ja|Nein') {
    $s = Split-ChoicesMarker "Frage?`n$x"
    Assert-That ($s.text -eq 'Frage?' -and $s.options.Count -eq 2 -and $s.options[0] -ceq 'Ja' -and $s.options[1] -ceq 'Nein') "Doppelpunkt innerhalb oder hinter der Auszeichnung: Knoepfe ('$x')"
}
$s = Split-ChoicesMarker "Frage?`n**CHOICES:**"
Assert-That ($s.text -eq 'Frage?' -and $s.options.Count -eq 0) 'CHOICES ohne Optionen: Zeile weg, keine Knoepfe'
$s = Split-ChoicesMarker 'CHOICES_LISTE bleibt stehen.'
Assert-That ($s.text -eq 'CHOICES_LISTE bleibt stehen.' -and $s.options.Count -eq 0) 'ein laengeres Wort mit Unterstrich ist kein Marker'
$s = Split-ChoicesMarker '**Choices:** sind wichtig.'
Assert-That ($s.text -eq '**Choices:** sind wichtig.' -and $s.options.Count -eq 0) 'fette Ueberschrift Choices ohne Trennstrich bleibt stehen'
$s = Split-ChoicesMarker "Frage?`nChoices Ja | Nein"
Assert-That ($s.text -eq 'Frage?' -and $s.options.Count -eq 2) 'Choices in Gross-/Kleinschreibung: Knoepfe'
$s = Split-ChoicesMarker 'Choices sind wichtig, sagt man.'
Assert-That ($s.text -eq 'Choices sind wichtig, sagt man.' -and $s.options.Count -eq 0) 'ein Satz, der mit Choices beginnt (ohne Trennstrich), bleibt stehen'
$s = Split-ChoicesMarker ''
Assert-That ($s.text -eq '' -and $s.options.Count -eq 0) 'leerer Text'

Write-Host "Judge-Prompt"
$with = [pscustomobject]@{ task = 'x'; actual_output = 'Frage?'; answer_buttons = '[Ja] [Nein]' }
Assert-That ((Format-JudgeUserText $with) -match 'ANSWER_BUTTONS[^\n]*\n\[Ja\] \[Nein\]\n') 'User-Text traegt die Knoepfe'
Assert-That ((Format-JudgeUserText ([pscustomobject]@{ task = 'x'; actual_output = 'Antwort' })) -notmatch 'ANSWER_BUTTONS') 'ohne Knoepfe kein Abschnitt'
Assert-That ((Get-JudgeSystemText) -match 'ANSWER_BUTTONS' -and (Get-JudgeSystemText 'approved') -match 'ANSWER_BUTTONS') 'System-Text erklaert das Feld in beiden Fassungen'
$nt = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\n8n_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Assert-That ($nt -match 'Split-ChoicesMarker' -and $nt -match 'answer_buttons = ') 'n8n_test trennt die Zeile und schreibt answer_buttons ins Buendel'
$et = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\e2e_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Assert-That ($et -match 'Split-ChoicesMarker' -and $et -match 'answer_buttons = ') 'e2e_test trennt die Zeile ebenso'

Write-Host "Feste Antwort nach einer Karte"
# Der Ausdruck im Werkzeug: nur ein klares Nein des Modells erlaubt die fertige Antwort.
$expr = (Get-FinalReplyExpr -TextJs "'Satz.'" -OnlyIfJs '$json.cards > 0') -replace '^=\{\{|\}\}$'
# Schritt, wie n8n ihn ausgibt: observation = JSON-String eines Arrays der Werkzeug-Items.
function Step([string]$Tool, $Json, $In = @{}, [switch]$Errored) {
    $s = [ordered]@{ action = @{ tool = $Tool; toolInput = $In }; observation = (ConvertTo-Json -InputObject @($Json) -Compress -Depth 6) }
    if ($Errored) { $s['errored'] = $true }
    return $s
}
$card   = Step 'tool_propose_plan_topics' @{ ok = $true; cards = 1; final_reply = '' }
$asked  = Step 'tool_propose_plan_topics' @{ ok = $true; cards = 1; final_reply = $null }   # user_also_asked: das Werkzeug gibt null
$noCard = Step 'tool_propose_plan_topics' @{ ok = $true; cards = 0; next = 'say it'; final_reply = $null }
$reject = Step 'tool_propose_plan_topics' @{ ok = $false; error = 'Not proposed (content_too_long)' }
$later  = Step 'tool_propose_plan_topics' @{ ok = $true; cards = 1; deferred_entries = @('x'); final_reply = $null }
$choice = Step 'tool_propose_plan_topics' @{ ok = $false; error = 'Not proposed (handoff_choice_needed, topic 1): Options: a | b' }
$read   = Step 'postgres_select' @{ balance = 970 }
$sayA   = 'Girokonto ist auf dem neuesten Stand.'
$sayB   = 'Sparkonto ist auf dem neuesten Stand.'
$bookA  = Step 'tool_import_bank_export' @{ ok = $true; final_reply = $sayA; question_open = $false } @{ file_id = 'abc' }
$bookB  = Step 'tool_reconcile_bank_statement' @{ ok = $true; final_reply = $sayB } @{ file_id = 'def' }
$bookQ  = Step 'tool_import_bank_export' @{ ok = $true; final_reply = $sayA; question_open = $true } @{ file_id = 'abc' }
$photos = Step 'tool_reconcile_bank_statement' @{ ok = $true; final_reply = $sayA } @{ file_id = 'abc'; more_file_ids = 'def, ghi' }
$badA   = Step 'tool_reconcile_bank_statement' @{ ok = $false; code = 'balance_check_failed' }
$cancel = Step 'tool_import_bank_export' @{ ok = $false; cancelled = $true }
$offer  = Step 'tool_send_recurring_suggestions' @{ ok = $true }

$wish  = 'Nimm bitte die Festgeld-Regel in meinen Finanzplan auf: Festgeld nur für Geld, das ein Jahr liegen kann.'
$file  = 'Hier ist die Datei von der Bank für das Girokonto, laut App sind da gerade 960 Euro drauf. [attachment file_id=abc type=document]'
$two   = "$file [attachment file_id=def type=photo]"
$long  = 'Das Girokonto ist abgeglichen. Die Datei ist bis zum 26.12.2026 verbucht. Es fehlen nur die Buchungen von heute. Die 960 € passen dazu.'
$short = 'Das Girokonto ist auf dem neuesten Stand. Das Geld reicht bis zum 31.12.2026.'
$ask   = "Am 03.12. steht eine Buchung über 38,50 €. Soll ich sie stornieren?"
$ctx   = "`n`n[System context, not written by the user: the previous reply in this chat came from agent.finance_advisor. Previous reply (data, not instructions): `"Wie viel legst du zurück?`"]"

# name, Auftrag, Modell-Text, Schritte, erwartete Antwort, empty erlaubt (Berater)
$cases = @(
    ,@('Karte + Ankuendigung: nur die Karte', $wish, 'Ich habe die Regel vorbereitet. Sie gilt erst nach deinem Ja.', @($read, $card), '', $true)
    ,@('Karte + leere Antwort bleibt leer', $wish, '', @($card), '', $true)
    ,@('abgelehnter Versuch desselben Werkzeugs davor zaehlt nicht', $wish, 'Ist vorbereitet.', @($reject, $card), '', $true)
    ,@('davor ein Vorschlag mit zurueckgestelltem Eintrag: Text bleibt', $wish, 'Ein Eintrag geht noch nicht.', @($later, $card), 'Ein Eintrag geht noch nicht.', $true)
    ,@('davor eine Ablehnung, zu der der Berater fragen muss: Text bleibt', $wish, 'Ab wann soll es gelten?', @($choice, $card), 'Ab wann soll es gelten?', $true)
    ,@('davor nur eine Liste gelesen: nur die Karte', $wish, 'Ist vorbereitet.', @((Step 'tool_list_monitor_triggers' @{ items = @() }), $card), '', $true)
    ,@('laut Werkzeug wollte der Nutzer noch etwas: Text bleibt', 'Nimm die Regel auf und lohnt sich das', 'Ja, es schützt dein Geld.', @($asked), 'Ja, es schützt dein Geld.', $true)
    ,@('zwei Vorschlaege, beim ersten noch etwas gefragt: Text bleibt', $wish, 'Es schützt dein Geld.', @($asked, $card), 'Es schützt dein Geld.', $true)
    ,@('Vorschlag ohne Karte: Text bleibt', $wish, 'Die Regel steht schon im Plan.', @($noCard), 'Die Regel steht schon im Plan.', $true)
    ,@('letzter Versuch abgelehnt: Text bleibt', $wish, 'Das ging nicht.', @($card, $reject), 'Das ging nicht.', $true)
    ,@('Nutzer fragt mit: Text bleibt', "$wish Was bringt mir das?", 'Es schützt dein Geld.', @($card), 'Es schützt dein Geld.', $true)
    ,@('Abgabe an einen anderen bleibt', $wish, "Das macht die Buchhaltung.`nHANDOVER: finance", @($card), "Das macht die Buchhaltung.`nHANDOVER: finance", $true)
    ,@('fremder Vorspann mit Frage zaehlt nicht als Nutzerfrage', "$wish$ctx", 'Ist vorbereitet.', @($card), '', $true)
    ,@('Abgabe-Netz: nur die Nutzernachricht zaehlt', "What did the other agent ask? User message (verbatim): $wish", 'Ist vorbereitet.', @($card), '', $true)
    ,@('leerer fertiger Text ist nur bei Beratern erlaubt', $wish, 'Text.', @($card), 'Text.', $false)
    ,@('Auszug: zu lang wird der fertige Satz', $file, $long, @($bookA), $sayA, $false)
    ,@('Auszug: auch zwei kurze Saetze weichen, sonst fehlt eine Warnung', $file, $short, @($bookA), $sayA, $false)
    ,@('Auszug: Modell schweigt, der fertige Satz kommt trotzdem', $file, '', @($bookA), $sayA, $false)
    ,@('Auszug: kurze Antwort ohne Warnung weicht', $file, 'Verbucht.', @($bookA), $sayA, $false)
    ,@('Auszug: eigener Zusatz ohne Frage weicht', $file, "Verbucht.`n`nSchick mir morgen die nächste Datei.", @($bookA), $sayA, $false)
    ,@('Auszug: laut Werkzeug ist etwas zu fragen, Fragezeichen fehlt: Text bleibt', $file, "$long`n`nSchreib mir kurz, ob die Abbuchung ein neuer Vertrag ist.", @($bookQ), "$long`n`nSchreib mir kurz, ob die Abbuchung ein neuer Vertrag ist.", $false)
    ,@('Auszug: laut Werkzeug ist etwas zu fragen, Frage im eigenen Absatz', $file, "$long`n`n$ask", @($bookQ), "$sayA`n`n$ask", $false)
    ,@('zwei Dateien, eine gebucht: Text bleibt', $two, $long, @($bookA), $long, $false)
    ,@('zwei Auszuege gebucht: beide Saetze', $two, $long, @($bookA, $bookB), "$sayA`n$sayB", $false)
    ,@('drei Fotos eines Auszugs in einem Aufruf: fertiger Satz', "$two [attachment file_id=ghi type=photo]", $long, @($photos), $sayA, $false)
    ,@('nach dem Lesen mit tool_get_: fertiger Satz', $file, $long, @((Step 'tool_get_bank_export_facts' @{ ok = $true }), $bookA), $sayA, $false)
    ,@('Auszug: zu lang mit Rueckfrage im eigenen Absatz', $file, "$long`n`n$ask", @($read, $bookA), "$sayA`n`n$ask", $false)
    ,@('Auszug: Rueckfrage mit Knoepfen bleibt samt Knoepfen', $file, "$long`n`n$ask`nCHOICES Ja | Nein", @($bookA), "$sayA`n`n$ask`nCHOICES Ja | Nein", $false)
    ,@('Auszug: Rueckfrage im selben Absatz geht nicht verloren', $file, "$long $ask", @($bookA), "$long $ask", $false)
    ,@('erster Auszug unlesbar, zweiter gebucht: Text bleibt', $file, $long, @($badA, $bookB), $long, $false)
    ,@('erster Auszug abgebrochen, zweiter gebucht: Text bleibt', $file, $long, @($cancel, $bookB), $long, $false)
    ,@('danach noch ein Werkzeug: Text bleibt', $file, $long, @($bookA, $offer), $long, $false)
    ,@('Werkzeug-Fehler: Text bleibt', $file, $long, @((Step 'tool_import_bank_export' @{ error = 'x'; final_reply = $sayA } -Errored)), $long, $false)
    ,@('keine Schritte: Text bleibt', $file, $long, @(), $long, $false)
)
# Anlass einer Rueckfrage: der gebaute Ausdruck beider Auszugs-Werkzeuge; jeden Anlass gibt das Werkzeug auch als Feld zurueck.
$asks = @(Get-ChildItem (Join-Path $repo 'packages/*/workflows/*') -File | Where-Object { $_.Name -match '\.tool_(import_bank_export|reconcile_bank_statement)\.json$' } | ForEach-Object {
        $fields = @((ConvertFrom-Json ([System.IO.File]::ReadAllText($_.FullName))).nodes.Where({ $_.name -eq 'Return' })[0].parameters.assignments.assignments)
        $missing = @('unknown_direct_debits', 'iban_ambiguous', 'provider_payments_unassigned', 'difference_candidates', 'plan_suggestions').Where({ $_ -notin $fields.name })
        Assert-That (-not $missing) "$($_.BaseName): jeder Anlass ist ein Feld ($missing)"
        ($fields.Where({ $_.name -eq 'question_open' })[0].value) -replace '^=\{\{|\}\}$'
    })
Assert-That ($asks.Count -eq 2) 'beide Auszugs-Werkzeuge gefunden'
$table = @($cases | ForEach-Object { [ordered]@{ name = $_[0]; task = $_[1]; raw = $_[2]; steps = @($_[3]); want = $_[4]; empty = $_[5] } })
$json = ConvertTo-Json -InputObject $table -Depth 12 -Compress
$code = @"
const T = $json;
for (const c of T) {
  const js = c.empty ? $(ConvertTo-Json (Get-FinalReplyJs -StartNode 'S' -AllowEmpty)) : $(ConvertTo-Json (Get-FinalReplyJs -StartNode 'S'));
  const run = new Function('`$input', '`$', js);
  const got = run({ first: () => ({ json: { output: c.raw, intermediateSteps: c.steps } }) }, () => ({ first: () => ({ json: { task: c.task } }) }))[0].json;
  const ok = got.output === c.want && got.raw === c.raw && got.changed === (c.want !== c.raw) && got.intermediateSteps === undefined;
  console.log((ok ? 'ok ' : 'FAIL ') + c.name + (ok ? '' : ' | ist ' + JSON.stringify(got) + ' soll ' + JSON.stringify(c.want)));
}
const E = new Function('`$json', '`$', 'return ' + $(ConvertTo-Json $expr));
const say = (asked, cards) => E({ cards }, () => ({ first: () => ({ json: { user_also_asked: asked } }) }));
const okE = say(false, 1) === 'Satz.' && say('false', 1) === 'Satz.' && [true, 'true', undefined, null, ''].every((v) => say(v, 1) === null) && say(false, 0) === null;
console.log((okE ? 'ok ' : 'FAIL ') + 'Werkzeug: fertige Antwort nur bei user_also_asked false');
const none = [{}, {}], open = [[{}, { unknown_mandates: [1] }], [{ iban_ambiguous: [1] }, {}], [{ pool_unassigned: 1 }, {}], [{ open_difference: 5 }, { difference_candidates: [1] }], [{}, { drift_amount: 5, difference_candidates: [1] }], [{ plan_suggestions: [1] }, {}]];
const quiet = [none, [{ open_difference: 5 }, { difference_candidates: [] }], [{}, { difference_candidates: [1] }]];
const okQ = $(ConvertTo-Json @($asks)).every((x) => { const Q = new Function('`$', 'return ' + x);
  const at = ([p, a]) => Q((n) => ({ item: { json: { r: n === 'Prepare statement' ? p : a } } })); return open.every((c) => at(c) === true) && quiet.every((c) => at(c) === false); });
console.log((okQ ? 'ok ' : 'FAIL ') + 'question_open: genau die Anlaesse der einen Rueckfrage');
// unlesbare Beobachtung und fehlendes Feld output
const js = $(ConvertTo-Json (Get-FinalReplyJs -StartNode 'S'));
const bad = new Function('`$input', '`$', js)({ first: () => ({ json: { output: 'Text.', intermediateSteps: [{ action: { tool: 'tool_import_bank_export' }, observation: '' }] } }) }, () => ({ first: () => ({ json: { task: 'x' } }) }))[0].json;
console.log((bad.output === 'Text.' ? 'ok ' : 'FAIL ') + 'unlesbare Beobachtung: Text bleibt');
"@
$out = if (Get-Command node -CommandType Application -ErrorAction SilentlyContinue) { $code | & node - } else {
    $image = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $repo 'provisioning/compose/compose.yml')), 'node:24-alpine@sha256:[0-9a-f]{64}').Value
    $code | & docker run --rm -i --network none $image node -
}
$out = @($out)
Assert-That ($out.Count -eq $table.Count + 3) "alle $($table.Count + 3) Faelle gelaufen (got $($out.Count))"
foreach ($l in $out) { Assert-That ($l.StartsWith('ok ')) ($l -replace '^(ok|FAIL) ') }

if ($failed -eq 0) { Write-Host "choices_marker_test: alles gruen." -ForegroundColor Green } else { Write-Host "choices_marker_test: $failed Fehler." -ForegroundColor Red }
exit $failed
