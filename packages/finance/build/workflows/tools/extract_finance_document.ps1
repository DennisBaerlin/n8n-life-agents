#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_extract_finance_document -------------------------
# Bulk-Import Vision-Pfad: Telegram-file_id(s) -> agent.tool_fetch_telegram_file (inline, je Datei,
# generischer Download-/base64-Baustein) -> Claude-Vision aufs Bild/PDF (bezahlte API, trainiert
# nicht — Kontoauszuege nie ueber einen Free-Tier-Zugang) -> rohe Rows ->
# fn_import_stage (source=vision). Kein eigenes HITL (Staging ist Arbeitskopie); jede Zahl laeuft durch
# Validate + das eine Commit-Gate — sind alle Zeilen gueltig, ruft dieses Tool tool_commit_import selbst (Karte sicher). Modell via config model.vision_extract, bei jedem Lauf gelesen (Load model config).
# Das Plumbing (Download/Validierung/base64) lebt im Core-Baustein; die Finanz-Vision bleibt
# hier (volle Bild-Genauigkeit + Privacy), der Claude-Aufruf ueber den geteilten Baustein
# New-AnthropicMessagesNode (lib/build_helpers.ps1).
function Build-ExtractFinanceDocument {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW

    # Generischen Download-/base64-Baustein inline rufen (Core-Service-Alias). Liefert { ok, b64, mime, error }.
    $idFetch = Get-RequiredWorkflowId (Resolve-CoreServiceAlias 'core:fetch_telegram_file' $CoreServiceMap) 'Build-ExtractFinanceDocument'

    # Extraktions-Vertrag (EN, Layer 1): nur Rohwerte, JSON-Array, Felder des Staging-Vertrags.
    # Keine Apostrophe verwenden (JS-Single-Quote-String im jsonBody).
    $sysText = 'You extract structured finance data from a photographed or scanned German finance document (Depotauszug, insurance policy, Renteninformation, Rentenauskunft, Standmitteilung, a document listing accounts). Output ONLY a JSON array, no prose. Several files may come together, labelled File 1 of N and so on: pages or overlapping screenshots of one document, or different documents. Read every file completely. Give each element source_file = the number of its file (1 for a single file), keep the printed order within each file, and output a row again if it is printed in two files - never merge or drop rows across files, the system removes overlaps. Details printed in one file (depot, holder, account) apply to another file only if it clearly continues the same document. If the document or one of the files is a bank account statement with individual booking lines and an opening and closing balance (Kontoauszug, credit card statement), return exactly [{"entity_type":"bank_statement"}] and nothing else - it belongs to the monthly check, not to this import. If the document or one of the files is a German income tax assessment or an assessment of advance tax payments (Einkommensteuerbescheid, Vorauszahlungsbescheid), return exactly [{"entity_type":"tax_assessment"}] and nothing else. Each element has entity_type plus RAW printed values - never compute, never estimate; omit fields that are not printed or unreadable. German number format 1.234,56 means 1234.56; output plain numbers. Dates as YYYY-MM-DD. Supported entity_type and fields: account {name, account_type one of cash|p2p|stocks_depot|crypto_depot|fixed_deposit, bank, opening_balance = the printed CURRENT or closing balance, account_number, currency}; stock_buy {depot = depot account name if known, depot_number = the printed depot or account number of the depot (Depot, Depotnummer), depot_holder = the printed depot holder (first and last name), symbol = the ticker ONLY if a ticker is printed (an ISIN is not a ticker; never derive a ticker from the name), isin, name, shares, price_per_share = printed purchase price PER UNIT (labels: Einstandskurs, durchschnittlicher Einstandskurs, Ø Einstand, Kaufkurs, Einstandspreis), cost_basis_total = printed TOTAL purchase value of the position (labels: Einstandswert, Einstand gesamt, Kaufwert) - give whichever is printed (both if both), NEVER the current market price or market value (Kurswert, Marktwert, aktueller Kurs); omit both only if neither is printed} one element PER POSITION of a Depotauszug; insurance {name, annual_premium, insurance_company, policy_number}; pension {name, pension_type one of statutory|occupational|riester|ruerup|private, provider, current_value (never for statutory), contract_number, owner_person = the printed first and last name of the insured person}; recurring_payment {name, direction one of income|expense, amount, schedule_unit one of day|week|month|year}; real_estate {name, current_value}; pension_statement {pension = name of the pension this statement belongs to, statement_date = the date of the letter, reached_claim = monthly pension from the claim reached so far (bislang erreichte Rentenanwartschaft), projection = monthly pension if contributions continue, without pension adjustments (Hochrechnung), scenario_1pct and scenario_2pct = the printed monthly pension at a yearly adjustment rate of 1 percent and 2 percent, em_monthly = Rente wegen voller Erwerbsminderung, earning_points = Entgeltpunkte, regular_retirement_date = the printed start date of the Regelaltersrente} for a Renteninformation, Rentenauskunft or Standmitteilung - for a statutory pension also emit the pension row (pension_type statutory, provider, owner_person); settlement_balance {depot = depot account name if known, depot_number, depot_holder, balance = the printed cash balance, balance_date = the printed as-of date of that balance (labels: zum, Stand, Datum)} for the cash or settlement line of a depot overview (labels: Cash, Cashkonto, Verrechnungskonto, Guthaben) - NEVER output that cash line as an account. If the document is not a finance document, return [].'

    $trig = Build-Trigger @((Get-ImportToolSpec 'tool_extract_finance_document') | ForEach-Object { $_[0] })   # Feldliste aus ../import_tool_specs.ps1 (eine Quelle)

    # Geteilter Datei-Leser (ein oder mehrere Fotos/PDFs): je Datei der Core-Baustein, Fehler als Daten.
    $reader = New-TelegramFilesReader -FetchId $idFetch -OnFiles 'Load model config' -OnError 'File unusable' -X 200 -Y 60
    $errB64 = Build-ToolError 'File unusable' @(1080, 240) (Get-FinanceFileErrorExpr)

    # Claude-Vision: Bild als image-Block, PDF als document-Block + Kontext-Text. JSON-Array per Prompt-Vertrag
    # (heterogene Rows je entity_type -> kein festes Structured-Output-Schema); der Parse toleriert Zaeune.
    $contentJs = "$(Get-AnthropicFileBlocksJs).concat([{ type: 'text', text: 'Document context from the user (applies only where a file does not contradict it): ' + (`$('Start').item.json.doc_hint || 'none') + '. Extract the finance data now.' }])"
    # Modell zur Laufzeit (model.vision_extract via core.fn_config_get, unter finance_rw — das Fenster ist gegrantet).
    $loadModel = New-ModelConfigNode -Position @(1080, -100) -Keys @( ,@('finance', 'vision_extract') )
    $http = New-AnthropicMessagesNode -Name 'Vision extract' -Position @(1080, 60) -ConfigModelKey 'vision_extract' -System $sysText `
        -ContentJs $contentJs -Effort medium -MaxTokens 32000 -TimeoutMs 240000

    $jsShape = (Get-AnthropicResultJs) + @'
const r = $input.first().json;
const fail = (m) => [{ json: { ok: false, error: 'Extraction failed (' + m + ') - ask the user for a sharper photo, fewer files at once, or to dictate the data instead.' } }];
const res = anthropicText(r);
if (!res.ok) return fail(res.error);
const txt = stripFences(res.text);
const a = txt.indexOf('['), z = txt.lastIndexOf(']');
let rows;
try { rows = JSON.parse(a >= 0 && z > a ? txt.slice(a, z + 1) : txt); }
catch (e) { return fail('unparseable model output'); }
if (!Array.isArray(rows)) return fail('model did not return an array');
if (Array.isArray(rows) && rows.some(x => x && x.entity_type === 'bank_statement')) return [{ json: { ok: false, code: 'use_reconcile_bank_statement', error: 'This is a bank account statement with booking lines - call tool_reconcile_bank_statement with the same file_id and more_file_ids instead (nothing was staged).' } }];
if (rows.some(x => x && x.entity_type === 'tax_assessment')) return [{ json: { ok: false, code: 'tax_assessment', error: 'This is a tax assessment.' } }];
if (rows.length === 0) return [{ json: { ok: false, error: 'No finance data recognized - is this really a statement? Ask the user, then enter via chat if needed.' } }];
rows = rows.filter(x => x && typeof x === 'object' && x.entity_type);
// Mehrere Dateien: Datei ohne Zeile melden; nur das Stueck weg, in dem das Ende von Datei n exakt dem Anfang von Datei n+1
// gleicht (ueberlappende Bildschirmfotos). Gleiche Zeilen innerhalb einer Datei bleiben, im Zweifel bleibt die Zeile.
const ids = $('Collect files').first().json.file_ids;
const inFile = (n) => rows.filter(x => Number(x.source_file) === n);
const tagged = rows.some(x => Number(x.source_file) >= 1);
const files_without_data = tagged && ids.length > 1 ? ids.filter((id, i) => inFile(i + 1).length === 0) : [];
const key = ({ source_file, ...x }) => JSON.stringify(Object.keys(x).sort().map(k => [k, x[k]]));
let overlap_removed = 0, prev = 1;
for (let n = 2; n <= ids.length; n++) {
  const a = inFile(prev).map(key), bRows = inFile(n), b = bRows.map(key);
  for (let len = Math.min(a.length, b.length); len > 0; len--) {
    if (a.slice(-len).join() === b.slice(0, len).join()) { rows = rows.filter(x => !bRows.slice(0, len).includes(x)); overlap_removed += len; break; }
  }
  if (inFile(n).length) prev = n;   // eine ganz weggefallene Datei ueberspringen
}
rows = rows.map(({ source_file, ...x }) => x);
if (rows.length > 200) return [{ json: { ok: false, code: 'too_many_rows', error: 'The files hold more than 200 entries - nothing was staged. Ask the user to send fewer files at once.' } }];
// Cash-/Verrechnungs-Stand einer Depot-Uebersicht wird nicht gestaged: fn_import_balance_targets ordnet
// ihn dem Verrechnungskonto zu, der Agent bietet danach tool_reconcile_account an (eigene Karte).
const balances = rows.filter(x => x.entity_type === 'settlement_balance').map(({ entity_type, ...b }) => b);
rows = rows.filter(x => x.entity_type !== 'settlement_balance');
if (rows.length === 0 && balances.length === 0) return fail('rows without entity_type');
return [{ json: { ok: true, rows: JSON.stringify(rows), row_count: rows.length, balances: JSON.stringify(balances), files_without_data, overlap_removed } }];
'@
    $shape = [ordered]@{
        parameters = [ordered]@{ jsCode = $jsShape }
        type = 'n8n-nodes-base.code'
        typeVersion = 2
        position = @(1300, 60)
        id = (New-Id)
        name = 'Shape rows'
    }
    $ifShaped = Build-If 'Rows ok?' @(1520, 60) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    # DB-Backstop: ein Kontoauszug mit Buchungszeilen kommt als code=use_reconcile_bank_statement
    # zurueck (nichts gestaged) -> der Agent ruft tool_reconcile_bank_statement mit derselben file_id.
    $errShape = Build-Set 'Extraction failed' @(1740, 240) @(
        ,@('ok', 'false', 'boolean')
        ,@('error', "={{ `$('Shape rows').item.json.error }}", 'string')
        ,@('code', "={{ `$('Shape rows').item.json.code || '' }}", 'string')
    )

    # Steuerbescheid -> Schritte aus ../tax_assessment_steps.ps1 mit eigener Karte. Kommt die Antwort auf deren Rueckfrage
    # (person/account_name/replace_payment gesetzt), geht es ohne neues Einordnen direkt dorthin.
    $S0 = "`$('Start').item.json"
    $tax = New-TaxAssessmentSteps
    $ifTaxAnswer = Build-If 'Tax assessment answer?' @(1080, 420) "={{ !!($S0.person || $S0.account_name || $S0.replace_payment) }}" 'true' 'equals' 'boolean'
    $ifTax = Build-If 'Tax assessment?' @(1520, 420) "={{ `$('Shape rows').item.json.code === 'tax_assessment' }}" 'true' 'equals' 'boolean'

    # Rohe Rows -> Staging (source=vision) inkl. sofortiger Validierung
    $stage = Build-Pg 'Stage extracted rows' @(1740, 60) `
        "=SELECT (r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'batch_id' AS batch_id, (r->>'staged')::int AS staged, (r->>'valid')::int AS valid, (r->>'invalid')::int AS invalid, r->'errors' AS errors FROM finance.fn_import_stage(`$1::jsonb) AS r;" `
        ([ordered]@{
            rows     = 'JSON.parse($(''Shape rows'').item.json.rows)'
            batch_id = '$(''Start'').item.json.batch_id || null'
            source   = '''vision'''
            chat_id  = 'String($(''Start'').item.json.chat_id || '''')'   # Selbstbezug "ich" -> wer chattet (fn_import_stage)
        })
    $ifStaged = Build-If 'Stage ok?' @(1960, 60) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $errStage = Build-ToolError 'Stage failed' @(2180, 240) "={{ `$('Stage extracted rows').item.json.reason }}"

    # Cash-/Verrechnungs-Salden (settlement_balance): read-only Zuordnung zum Verrechnungskonto des Depots
    # (fn_import_balance_targets: Depotnummer/Inhaber, nur Bestandskonten, Druckdatum Pflicht, Blocker wie der Abgleich)
    # -> balances[] im Return; der Agent ruft danach je Abweichung tool_reconcile_account (eigene Karte).
    $ifAnyRows = Build-If 'Any rows to stage?' @(1630, -60) "={{ `$('Shape rows').item.json.row_count > 0 }}" 'true' 'equals' 'boolean'
    $resolveBal = Build-Pg 'Resolve balances' @(2070, -60) `
        "=SELECT finance.fn_import_balance_targets(NULLIF((`$1::jsonb)->>'batch_id', '')::uuid, (`$1::jsonb)->'rows') AS balances;" `
        ([ordered]@{
            batch_id = '$(''Stage extracted rows'').item.json.batch_id'
            rows     = 'JSON.parse($(''Shape rows'').item.json.balances || ''[]'')'
        })
    $resolveBalOnly = Build-Pg 'Resolve balances only' @(1850, -260) `
        "=SELECT finance.fn_import_balance_targets(NULL, (`$1::jsonb)->'rows') AS balances;" `
        ([ordered]@{ rows = 'JSON.parse($(''Shape rows'').item.json.balances || ''[]'')' })
    # Zugeordnete Staende als Angebot ablegen (fn_offer_balance_targets): an das Verrechnungskonto bzw. bei einem Depot neu im
    # Stapel an den Stapel. tool_reconcile_account nimmt den gedruckten Stand dann ohne Rueckfrage (fn_stated_or_offered).
    # Zwei Knoten, weil ein Knoten mit zwei Vorgaengern nicht je nach Herkunft weiterleiten kann; ein Fehler bricht nicht ab
    # (ohne Angebot fragt der Bot, er bucht nie).
    $offerBal = Build-Pg 'Offer balances' @(2180, -260) `
        "=SELECT finance.fn_offer_balance_targets((`$1::jsonb)->'balances', (`$1::jsonb)->>'chat_id') AS offered;" `
        ([ordered]@{
            balances = '$(''Resolve balances'').item.json.balances || []'
            chat_id  = 'String($(''Start'').item.json.chat_id || '''')'
        }) -ContinueOnError
    $offerBalOnly = Build-Pg 'Offer balances only' @(2070, -460) `
        "=SELECT finance.fn_offer_balance_targets((`$1::jsonb)->'balances', (`$1::jsonb)->>'chat_id') AS offered;" `
        ([ordered]@{
            balances = '$(''Resolve balances only'').item.json.balances || []'
            chat_id  = 'String($(''Start'').item.json.chat_id || '''')'
        }) -ContinueOnError
    $retBalOnly = Build-Set 'Return balances only' @(2290, -460) @(
        ,@('ok', 'true', 'boolean')
        ,@('extracted_rows', '0', 'number')
        ,@('valid', '0', 'number')
        ,@('invalid', '0', 'number')
        ,@('errors', '={{ [] }}', 'array')
        ,@('balances', "={{ `$('Resolve balances only').item.json.balances || [] }}", 'array')
        ,@('files_without_data', "={{ `$('Shape rows').item.json.files_without_data }}", 'array')
        ,@('overlap_removed', "={{ `$('Shape rows').item.json.overlap_removed }}", 'number')
    )

    # Fester Ablauf statt LLM-Entscheid: sind alle Zeilen des Batches gueltig, schickt
    # dieses Tool die Sammelkarte SELBST (tool_commit_import inline: Karte mit Knoepfen + atomarer Write nach dem Tipp)
    # und liefert deren Ergebnis — die Karte kommt garantiert, statt dass das Modell im Text "Soll ich uebernehmen?"
    # fragt. Ungueltige Zeilen -> keine Karte, der Agent klaert sie (tool_update_staging_row -> tool_commit_import).
    # Doppel-Commit ist ausgeschlossen: commit_import lehnt einen schon committeten Batch ab ('already committed').
    $idCommit = Get-RequiredWorkflowId 'agent.finance.tool_commit_import' 'Build-ExtractFinanceDocument'
    $ifAllValid = Build-If 'All rows valid?' @(2180, -140) "={{ `$('Stage extracted rows').item.json.invalid === 0 && `$('Stage extracted rows').item.json.valid > 0 }}" 'true' 'equals' 'boolean'
    $commit = Build-CallWorkflow 'Send approval card' @(2400, -140) $idCommit 'agent.finance.tool_commit_import' `
        ([ordered]@{ batch_id = "={{ `$('Stage extracted rows').item.json.batch_id }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })
    $retCommitted = Build-Set 'Return card result' @(2620, -140) @(
        ,@('ok', "={{ `$json.ok === true }}", 'boolean')
        ,@('approval_card_sent', "={{ `$json.card_sent !== false }}", 'boolean')   # Probelauf-Fehler/Batch nicht bereit -> keine Karte
        ,@('batch_id', "={{ `$('Stage extracted rows').item.json.batch_id }}", 'string')
        ,@('extracted_rows', "={{ `$('Shape rows').item.json.row_count }}", 'number')
        ,@('committed', "={{ `$json.committed || 0 }}", 'number')
        ,@('created', "={{ `$json.created || [] }}", 'array')
        ,@('cancelled', "={{ `$json.cancelled === true }}", 'boolean')
        ,@('message', "={{ `$json.message || `$json.error || '' }}", 'string')
        ,@('errors', "={{ `$json.errors || [] }}", 'array')
        ,@('error_summary', "={{ `$json.error_summary || '' }}", 'string')
        ,@('positions_without_price',       "={{ `$json.positions_without_price || [] }}", 'array')
        ,@('positions_without_asset_class', "={{ `$json.positions_without_asset_class || [] }}", 'array')
        ,@('balances', "={{ `$('Resolve balances').item.json.balances || [] }}", 'array')
        ,@('files_without_data', "={{ `$('Shape rows').item.json.files_without_data }}", 'array')
        ,@('overlap_removed', "={{ `$('Shape rows').item.json.overlap_removed }}", 'number')
    )

    $ret = Build-Return @(2400, 60) @(
        ,@('ok', 'true', 'boolean')
        ,@('batch_id', "={{ `$('Stage extracted rows').item.json.batch_id }}", 'string')
        ,@('extracted_rows', "={{ `$('Shape rows').item.json.row_count }}", 'number')
        ,@('valid',   "={{ `$('Stage extracted rows').item.json.valid }}", 'number')
        ,@('invalid', "={{ `$('Stage extracted rows').item.json.invalid }}", 'number')
        ,@('errors',  "={{ `$('Stage extracted rows').item.json.errors }}", 'array')
        ,@('balances', "={{ `$('Resolve balances').item.json.balances || [] }}", 'array')
        ,@('files_without_data', "={{ `$('Shape rows').item.json.files_without_data }}", 'array')
        ,@('overlap_removed', "={{ `$('Shape rows').item.json.overlap_removed }}", 'number')
    )

    $sticky = Build-Sticky 'Vision-Extraktion (paid-key Pflicht)' @(420, -420) `
        'List files -> Fetch telegram file je Datei (Core-Baustein: Download/base64) -> Collect files -> Load model config -> Claude-Vision auf alle Bilder/PDFs gemeinsam (model.vision_extract, Denk-Tiefe mittel: Depotauszüge mit Stück-/Gesamt-Einstand brauchen sorgfältiges Lesen, Befund) -> Staging -> alle gültig: Sammelkarte (tool_commit_import)' `
        'PRIVACY: Kontoauszüge gehen NUR über die bezahlte Anthropic-API (anthropicApi-Credential; die API trainiert laut Commercial Terms nicht auf Kundeninhalten) — nie über einen Free-Tier-Zugang. Der Download/die base64-Wandlung kommt seit WS-4 aus dem generischen Baustein agent.tool_fetch_telegram_file (kein Key dort; Allow-List jpeg/png/gif/webp/pdf, Bild <= 5 MB). MEHRERE DATEIEN (New-TelegramFilesReader, höchstens 10, zusammen höchstens 30 MB base64): eine Anfrage, je Datei "File n of N:", jede Zeile trägt source_file. Shape rows entfernt nur das Stück, in dem das Ende von Datei n exakt dem Anfang von Datei n+1 gleicht (überlappende Bildschirmfotos, im Zweifel bleibt die Zeile), meldet die Zahl als overlap_removed und Dateien ohne Zeile als files_without_data und lehnt mehr als 200 Zeilen ab statt still zu kürzen; die FINANZ-Vision aufs BILD (volle Genauigkeit: Layout/Spalten/Einstandskurs/ISIN) bleibt HIER, der Aufruf über den geteilten Baustein New-AnthropicMessagesNode (Bild = image-Block, PDF = document-Block). Extraktion liefert NUR Rohwerte (Bestände, keine Historie, nichts Abgeleitetes — System-Prompt + Staging-Denylist) als JSON-Array (Prompt-Vertrag, Parse toleriert Zäune; abgeschnittene Antwort/Ablehnung -> ok:false). Depot-Positionen: Ticker nur, wenn gedruckt (sonst ist die ISIN die Kennung, fn_holding_symbol); gedruckte Depotnummer/Inhaber (depot_number/depot_holder) -> fn_import_stage wählt das Depot deterministisch (fn_import_resolve_depot) statt des geratenen Namens, Widersprüche werden Zeilenfehler (Befund). Jede Zahl läuft durch fn_import_validate und das EINE Commit-Gate (tool_commit_import) — dieses Tool selbst schreibt nichts in die Bücher; sind alle Zeilen gültig, ruft es tool_commit_import auf (Karte, Write erst nach dem Tipp; Sticky Karte kommt sicher). Modell: Load model config liest bei JEDEM Lauf core.config model.vision_extract (Wechsel: lifeagents config set model vision_extract <key>, wirkt sofort; nur Claude = bezahlte API).' 320 680

    $stickyCard = Build-Sticky 'Karte kommt sicher' @(2180, -420) `
        'Alle Zeilen gültig -> Sammelkarte direkt (tool_commit_import inline)' `
        'AUSNAHME: ein Tool ruft hier ein anderes Tool (tool_commit_import inline). Grund: nach dem Auslesen fragte der Agent sonst im Text nach ("Soll ich es so übernehmen?") statt die Karte zu schicken - Text erreicht kein Gate, es gäbe keine Knöpfe. Ein fester Ablauf im Code ersetzt die Modell-Entscheidung (erzwungene Tool-Aufrufe lehnen die aktuellen Claude-Modelle ab). Der Anti-Loop-DAG bleibt gewahrt: kein Agent im Tool, die Kette endet im geteilten Gate agent.tool_human_approval. Alle Zeilen gültig -> Send approval card ruft tool_commit_import (Karte mit Knöpfen, atomarer Write nach dem Tipp) und gibt dessen Ergebnis zurück (approval_card_sent, committed bzw. cancelled). Ungültige Zeilen -> Return wie bisher, der Agent klärt sie und ruft danach tool_commit_import. Ein zweiter Commit desselben Batches wird abgelehnt (already committed).' 300 400
    $stickyBal = Build-Sticky 'Cash-Stand einer Depot-Übersicht' @(1630, -560) `
        'settlement_balance -> zweite Karte über tool_reconcile_account (nie als Konto-Zeile)' `
        'Eine Vermögensübersicht kann einen Cash-Stand drucken; als account-Zeile wäre er als Dublette eines fremden Kontos abgelehnt worden. Darum trennt Shape rows settlement_balance ab (nicht gestaged). Resolve balances (fn_import_balance_targets, read-only) ordnet über Depotnummer/Inhaber/Name dem Verrechnungskonto des Depots zu (nur Bestandskonten; Depot neu im Batch -> Saldo als opening_balance der Konto-Zeile, gebucht zum Druckdatum über das Angebot an den Stapel), Druckdatum Pflicht, Blocker wie der Abgleich, liefert Saldo zum Datum + Differenz + skip_count. Offer balances legt den gedruckten Stand als Angebot an das Konto (Depot neu im Stapel: an den Stapel) ab. balances[] geht an den Agenten; er ruft danach je Abweichung tool_reconcile_account (eigene Karte, Owner-Entscheid "zweite Karte statt neuer Import-Art"), die den Stand nur genau so ohne Rückfrage nimmt. Nur ein Cash-Stand im Dokument -> Any rows to stage? false -> Resolve balances only -> Offer balances only.' 320 520

    $nodes = @($trig) + $reader.Nodes + @($errB64,
               $loadModel, $http, $shape, $ifShaped, $errShape, $stage, $ifStaged, $errStage, $ifAllValid, $commit, $retCommitted, $ret, $sticky, $stickyCard,
               $ifAnyRows, $resolveBal, $resolveBalOnly, $offerBal, $offerBalOnly, $retBalOnly, $stickyBal, $ifTaxAnswer, $ifTax) + $tax.Nodes

    $conns = [ordered]@{
        'Start'              = @{ main = @( ,@( E $reader.Entry ) ) }
        'Load model config' = @{ main = @( ,@( E 'Tax assessment answer?' ) ) }
        'Tax assessment answer?' = @{ main = @( @( E $tax.Entry ), @( E 'Vision extract' ) ) }
        'Tax assessment?' = @{ main = @( @( E $tax.Entry ), @( E 'Extraction failed' ) ) }
        'Vision extract' = @{ main = @( ,@( E 'Shape rows' ) ) }
        'Shape rows'     = @{ main = @( ,@( E 'Rows ok?' ) ) }
        'Rows ok?'       = @{ main = @(
            @( E 'Any rows to stage?' ),
            @( E 'Tax assessment?' )
        ) }
        'Any rows to stage?' = @{ main = @(
            @( E 'Stage extracted rows' ),
            @( E 'Resolve balances only' )   # nur ein Cash-Stand im Dokument -> nichts zu stagen
        ) }
        'Resolve balances only' = @{ main = @( ,@( E 'Offer balances only' ) ) }
        'Offer balances only' = @{ main = @( ,@( E 'Return balances only' ) ) }
        'Stage extracted rows' = @{ main = @( ,@( E 'Stage ok?' ) ) }
        'Stage ok?'      = @{ main = @(
            @( E 'Resolve balances' ),
            @( E 'Stage failed' )
        ) }
        'Resolve balances' = @{ main = @( ,@( E 'Offer balances' ) ) }
        'Offer balances' = @{ main = @( ,@( E 'All rows valid?' ) ) }
        'All rows valid?' = @{ main = @(
            @( E 'Send approval card' ),   # alle gueltig -> Karte kommt sicher
            @( E 'Return' )                # ungueltige Zeilen -> der Agent klaert sie
        ) }
        'Send approval card' = @{ main = @( ,@( E 'Return card result' ) ) }
    }
    foreach ($k in $reader.Conns.Keys) { $conns[$k] = $reader.Conns[$k] }
    foreach ($k in $tax.Conns.Keys) { $conns[$k] = $tax.Conns[$k] }

    return Build-Workflow 'agent.finance.tool_extract_finance_document' $nodes $conns `
        @{ Category = 'import' }
}
