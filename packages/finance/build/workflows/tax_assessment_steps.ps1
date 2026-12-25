#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# Steuer-Schritte von tool_extract_finance_document (Helper-Datei ohne Build-*, wie hitl_lines.ps1): Einkommensteuer- und/oder
# Vorauszahlungsbescheid -> Claude-Vision liest mit festem Schema nur gedruckte Rohwerte -> finance.fn_import_tax_assessment
# (Probelauf: Zahlen gegeneinander pruefen, Karte) -> eine Karte -> derselbe Write.
# Kennnummern und IBAN stehen bewusst nicht im Schema: was nicht gelesen wird, kann nirgends landen.
# Voraussetzung im Workflow: Start, New-TelegramFilesReader (Fetch telegram file, Collect files), Load model config.
# Liefert @{ Nodes; Conns; Entry }.
function New-TaxAssessmentSteps {
    # Extraktions-Vertrag (EN, Modell-Instruktion): nur gedruckte Rohwerte, keine Apostrophe (JS-String im jsonBody).
    $sysText = 'You read a German income tax assessment (Einkommensteuerbescheid, also with Solidaritaetszuschlag and Kirchensteuer) and/or an assessment of advance payments (Vorauszahlungsbescheid) and output only printed raw values - never compute, never guess; use null or an empty value for what is not printed or not readable. ' +
        'is_tax_assessment = true only for such an assessment letter of a tax office (Finanzamt) about income tax; false for anything else (wage tax certificate / Lohnsteuerbescheinigung, tax certificate of a bank, tax return or ELSTER calculation, assessment of trade tax, property tax or vehicle tax, reminder letter). ' +
        'Never output tax numbers, identification numbers, bank details or addresses. assessment_date = the date of the letter (Bescheid vom / Datum) as YYYY-MM-DD, not the date of an earlier assessment it changes. recipients = first and last name of every person the assessment is for (both spouses for a joint assessment), without titles. German number format 1.234,56 means 1234.56. ' +
        'income_tax: present = true if the letter assesses the tax of a past year. tax_year = that year. The settlement table has columns (Einkommensteuer, Solidaritaetszuschlag, Kirchensteuer per person, Zinsen) and often a last column Insgesamt. assessed_parts = the amounts of the row of the assessed tax (Festgesetzt werden) from every single column, without Insgesamt; assessed_total = the amount of that row in the column Insgesamt, null if there is none. ' +
        'paid = one entry per printed row that reduces the tax: wage tax withheld (Abzug vom Lohn, one row per person), withheld capital gains tax, already paid (bereits getilgt / bereits gezahlt), advance payments. Take the amount of the row in the column Insgesamt; if a row has no such amount, give each of its column amounts as its own entry. All positive. Never include subtotals (verbleibende Beträge, abzurechnen) or the result row. ' +
        'refunded = the total already refunded earlier (bereits erstattet), positive, 0 if not printed. result_amount = the printed final amount, always positive: result_kind pay = still to be paid (zu wenig entrichtet, noch zu zahlen, Nachzahlung), refund = paid too much (zu viel entrichtet, Guthaben, Erstattung), zero = nothing left, unknown = not readable. due_date = the printed last day for paying the back payment (Bitte zahlen Sie spätestens am) as YYYY-MM-DD, otherwise empty. ' +
        'direct_debit = yes if the letter says the tax office collects the amount from the bank account (Einzugsermächtigung, SEPA-Lastschrift, wird abgebucht), no if it asks to transfer it, unknown otherwise. For a refund use unknown. ' +
        'prepayment: present = true if the letter sets advance payments (Vorauszahlungen) for current or coming quarters. dates = one entry per single due date. A row that names a year or several days (e.g. für 2027 jeweils zum 10.03., 10.06., 10.09., 10.12.) stands for one entry per day, each with the amounts of that row. Go through every printed row, none may be missing. For each entry: date as YYYY-MM-DD, parts = the column amounts (Einkommensteuer, Solidaritaetszuschlag, Kirchensteuer) without the sum, total = the printed sum, null if none. ongoing = only the row without an end, the amount that applies from then on for each quarter (ab 2028 jeweils zum 10.03., 10.06., 10.09., 10.12.); rows for the time before it belong to dates even if the amount is the same: from_date = the first of these days in the first year it applies, parts and total as above; from_date empty if not printed. Advance payments that were already paid for the past year belong to income_tax.paid, not here. ' +
        'Several files may come together, labelled File 1 of N and so on: usually the pages of one letter - read them as one. groups = the file numbers per letter, e.g. [[1,2,3]] for three pages of one letter or [[1],[2]] for two different letters; an income tax assessment and the advance payment assessment of the same day for the same people count as one letter. One file: [[1]].'

    $num = [ordered]@{ type = 'number' }
    $numOrNull = [ordered]@{ type = @('number', 'null') }
    $str = [ordered]@{ type = 'string' }
    $debit = [ordered]@{ type = 'string'; enum = @('yes', 'no', 'unknown') }
    $schema = [ordered]@{
        type = 'object'
        properties = [ordered]@{
            groups            = [ordered]@{ type = 'array'; items = [ordered]@{ type = 'array'; items = [ordered]@{ type = 'integer' } } }
            is_tax_assessment = [ordered]@{ type = 'boolean' }
            assessment_date   = $str
            recipients        = [ordered]@{ type = 'array'; items = $str }
            income_tax = [ordered]@{
                type = 'object'
                properties = [ordered]@{
                    present        = [ordered]@{ type = 'boolean' }
                    tax_year       = [ordered]@{ type = 'integer' }
                    assessed_parts = [ordered]@{ type = 'array'; items = $num }
                    assessed_total = $numOrNull
                    paid           = [ordered]@{ type = 'array'; items = $num }
                    refunded       = $num
                    result_amount  = $numOrNull
                    result_kind    = [ordered]@{ type = 'string'; enum = @('pay', 'refund', 'zero', 'unknown') }
                    due_date       = $str
                    direct_debit   = $debit
                }
                required = @('present', 'tax_year', 'assessed_parts', 'assessed_total', 'paid', 'refunded', 'result_amount', 'result_kind', 'due_date', 'direct_debit')
                additionalProperties = $false
            }
            prepayment = [ordered]@{
                type = 'object'
                properties = [ordered]@{
                    present = [ordered]@{ type = 'boolean' }
                    dates   = [ordered]@{
                        type = 'array'
                        items = [ordered]@{
                            type = 'object'
                            properties = [ordered]@{ date = $str; parts = [ordered]@{ type = 'array'; items = $num }; total = $numOrNull }
                            required = @('date', 'parts', 'total')
                            additionalProperties = $false
                        }
                    }
                    ongoing = [ordered]@{
                        type = 'object'
                        properties = [ordered]@{ from_date = $str; parts = [ordered]@{ type = 'array'; items = $num }; total = $numOrNull }
                        required = @('from_date', 'parts', 'total')
                        additionalProperties = $false
                    }
                    direct_debit = $debit
                }
                required = @('present', 'dates', 'ongoing', 'direct_debit')
                additionalProperties = $false
            }
        }
        required = @('groups', 'is_tax_assessment', 'assessment_date', 'recipients', 'income_tax', 'prepayment')
        additionalProperties = $false
    }

    $contentJs = "$(Get-AnthropicFileBlocksJs).concat([{ type: 'text', text: 'Context from the user (a correction the user gives for a printed value applies): ' + (`$('Start').item.json.doc_hint || 'none') + '. Read the printed values of this tax assessment now.' }])"
    $vision = New-AnthropicMessagesNode -Name 'Read tax assessment' -Position @(1320, 1000) -ConfigModelKey 'vision_extract' -System $sysText `
        -ContentJs $contentJs -Effort medium -MaxTokens 16000 -JsonSchema $schema -TimeoutMs 240000

    $jsShape = (Get-AnthropicResultJs) + @'
const r = $input.first().json;
const fail = (code, m) => [{ json: { ok: false, code, error: m } }];
const again = 'The tax assessment could not be read - ask the user for the PDF or a sharper photo of all pages.';
const res = anthropicText(r);
if (!res.ok) return fail('unreadable', again + ' (' + res.error + ')');
let s;
try { s = JSON.parse(stripFences(res.text)); } catch (e) { return fail('unreadable', again); }
// Mehrere Dateien, die nicht EIN Bescheid sind -> Gruppen an den Agenten (Datei ohne Gruppe = eigene Gruppe), keine Karte.
const ids = $('Collect files').first().json.file_ids;
if (ids.length > 1) {
  const seen = new Set();
  const groups = (s && Array.isArray(s.groups) ? s.groups : []).map((g) => (Array.isArray(g) ? g : []).filter((n) => Number.isInteger(n) && n >= 1 && n <= ids.length && !seen.has(n) && seen.add(n)).map((n) => ids[n - 1])).filter((g) => g.length);
  ids.forEach((id, i) => { if (!seen.has(i + 1)) groups.push([id]); });
  if (groups.length > 1) return [{ json: { ok: false, code: 'several_documents', groups, error: 'These files are different letters - nothing was saved. Call this tool once per entry of groups, one after the other: file_id = the first id of the group, more_file_ids = its other ids.' } }];
}
const inc = s && s.income_tax, pre = s && s.prepayment;
if (!s || s.is_tax_assessment !== true || !((inc && inc.present) || (pre && pre.present))) return fail('not_a_tax_assessment', 'This is not an income tax assessment or an assessment of advance payments - nothing was saved. Other tax letters (wage tax certificate, tax certificate of a bank, trade or property tax) are not read; a single payment from them can be entered with tool_create_recurring_payment.');
// Nur gueltige Werte an die DB: ein unlesbares Datum oder eine unlesbare Zahl wird null (die fn fragt dann nach).
const num = (v) => (typeof v === 'number' && Number.isFinite(v)) ? Math.round(v * 100) / 100 : null;
const nums = (a) => (Array.isArray(a) ? a : []).map(num).filter((v) => v !== null);
const day = (v) => { const t = typeof v === 'string' ? v.trim() : ''; const d = new Date(t + 'T00:00:00Z'); return /^20\d\d-\d\d-\d\d$/.test(t) && !isNaN(d) && d.toISOString().slice(0, 10) === t ? t : null; };
const names = (Array.isArray(s.recipients) ? s.recipients : []).filter((x) => typeof x === 'string' && x.trim() !== '').map((x) => x.trim());
return [{ json: { ok: true, assessment_date: day(s.assessment_date), recipients: names,
  income_tax: inc && inc.present ? { tax_year: Number.isInteger(inc.tax_year) && inc.tax_year > 2000 && inc.tax_year < 2100 ? inc.tax_year : null,
    assessed: { parts: nums(inc.assessed_parts), total: num(inc.assessed_total) }, paid: nums(inc.paid).map(Math.abs), refunded: Math.abs(num(inc.refunded) || 0),
    result_amount: num(inc.result_amount), result_kind: inc.result_kind, due_date: day(inc.due_date), direct_debit: inc.direct_debit } : null,
  prepayment: pre && pre.present ? { dates: (Array.isArray(pre.dates) ? pre.dates : []).map((d) => ({ date: day(d.date), parts: nums(d.parts), total: num(d.total) })),
    ongoing: pre.ongoing && day(pre.ongoing.from_date) ? { from_date: day(pre.ongoing.from_date), parts: nums(pre.ongoing.parts), total: num(pre.ongoing.total) } : null,
    direct_debit: pre.direct_debit } : null } }];
'@
    $shape = [ordered]@{ parameters = [ordered]@{ jsCode = $jsShape }; type = 'n8n-nodes-base.code'; typeVersion = 2
        position = @(1540, 1000); id = (New-Id); name = 'Shape tax assessment' }
    $ifShaped = Build-If 'Assessment read?' @(1760, 1000) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $S = "`$('Shape tax assessment').item.json"
    $errShape = Build-Set 'Not readable' @(1980, 1200) @(
        ,@('ok', 'false', 'boolean')
        ,@('code', "={{ $S.code }}", 'string')
        ,@('error', "={{ $S.error }}", 'string')
        ,@('groups', "={{ $S.groups || [] }}", 'array')
    )

    $wg = New-FnWriteGate -Fn 'finance.fn_import_tax_assessment' -DryPos @(1980, 1000) -WritePos @(3080, 1000) `
        -WriteName 'Import tax assessment (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'code' AS code, r->>'reason' AS reason, (r->>'tax_assessment_id')::int AS tax_assessment_id, r->>'tell_user' AS tell_user, (SELECT COALESCE(jsonb_agg(e->'recurring_payment_id'), '[]'::jsonb) FROM jsonb_array_elements(r->'payments') e) AS new_payment_ids" `
        -Params ([ordered]@{
            chat_id         = "String(`$('Start').item.json.chat_id || '')"
            person          = "`$('Start').item.json.person"
            account_name    = "`$('Start').item.json.account_name"
            replace_payment = "`$('Start').item.json.replace_payment"
            assessment_date = "$S.assessment_date"
            recipients      = "$S.recipients"
            income_tax      = "$S.income_tax"
            prepayment      = "$S.prepayment"
        })

    # Karte: alle Zeilen kommen aus dem Probelauf (die fn rechnet sie), hier nur Titel und Knopf.
    $summary = New-HitlSummary -Kind create -Pos @(2420, 1000) -Title 'finance.hitl.import_tax_assessment' `
        -TitleKeyExpr "$S.income_tax ? 'finance.hitl.import_tax_assessment' : 'finance.hitl.import_tax_prepayment'" `
        -ApproveKeyExpr "'finance.hitl.btn_take_over'" -LinesExpr $wg.CardLinesExpr
    $reqApproval = Build-CallWorkflow 'Request Approval' @(2640, 1000) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })
    $ifApproved = Build-If 'Approved?' @(2860, 1000) "={{ `$json.approved }}" 'true' 'equals' 'boolean'
    $retCancelled = Build-ToolCancelled 'Return cancelled' @(3080, 1240) 'the tax assessment import (nothing was saved)'

    $ifWriteOk = Build-If 'Write ok?' @(3300, 1000) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $W = "`$('Import tax assessment (atomic)').item.json"
    $errWrite = Build-ToolError 'Import rejected' @(3520, 1240) "={{ $W.reason }}"
    # Keine Einzelbetraege: tell_user ist vollstaendig, aus Bruchstuecken schloss das Modell Falsches (Vorauszahlung entfalle).
    $ret = Build-Set 'Return tax assessment' @(3520, 1000) @(
        ,@('ok', 'true', 'boolean')
        ,@('tax_assessment_id', "={{ $W.tax_assessment_id }}", 'number')
        ,@('tell_user', "={{ $W.tell_user }}", 'string')
        ,@('new_payment_ids', "={{ $W.new_payment_ids }}", 'array')
    )

    $stickyOverview = Build-Sticky 'Steuerbescheid' @(220, 540) `
        'Steuer- oder Vorauszahlungsbescheid -> eigene Karte -> Bescheid und Zahlungen' `
        'Vision extract erkennt den Bescheid nur (entity_type tax_assessment), gelesen wird er hier mit festem Schema (model.vision_extract), dieselben schon geladenen Dateien, alle Seiten gemeinsam, NUR gedruckte Rohwerte: je Spalte einzeln, je Abzugszeile einzeln, das gedruckte Ergebnis. Steuernummer, Steuer-ID und IBAN stehen nicht im Schema und werden nirgends gespeichert. Mehrere Dateien, die nicht EIN Bescheid sind: several_documents mit den Gruppen. Anderes Schreiben: not_a_tax_assessment. Shape tax assessment macht unlesbare Daten und Zahlen zu null, damit die fn nachfragt statt zu raten.' 300 420
    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(1980, 540) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_import_tax_assessment mit denselben Werten, immer zurückgerollt. Die fn prüft: Steuer minus bezahlt plus erstattet = gedrucktes Ergebnis (sonst numbers_mismatch, keine Karte). Unklar -> person_unclear, account_required, several_prepayments mit candidates: der Agent fragt nach und ruft mit derselben Datei neu auf. Alle Kartenzeilen kommen aus der fn. effective trägt Stichtag und plan_hash in den echten Write: hat sich bis zum Tipp etwas geändert -> stale_preview, nichts gespeichert.' 300 380
    $stickyWrite = Build-Sticky 'DB-Automatik Zahlungen' @(3080, 540) `
        'fn_import_tax_assessment: Bescheid + Daueraufträge atomar' `
        '1. Bescheid speichern (derselbe Bescheid überschreibt sich, ein geänderter bleibt daneben als Verlauf). 2. Offene Zahlungen des alten Bescheids enden. 3. Nachzahlung als einmalige Ausgabe; eine Erstattung als erwarteter Eingang, der erst mit dem Kontoauszug zählt (fn_tax_refund_expected). 4. Vorauszahlungen: gleiche laufende Zahlungen bleiben, abweichende enden am ersten neuen Termin, neue hängen an derselben Kette (gelerntes Mandat gilt weiter). tax_assessments.balance ist GENERATED, recurring_payments.monthly_equivalent auch.' 300 400

    $nodes = @($vision, $shape, $ifShaped, $errShape) + $wg.Nodes +
        @($summary, $reqApproval, $ifApproved, $retCancelled, $ifWriteOk, $errWrite, $ret, $stickyOverview, $stickyDry, $stickyWrite)
    $conns = [ordered]@{
        'Read tax assessment'            = @{ main = @( ,@( E 'Shape tax assessment' ) ) }
        'Shape tax assessment'           = @{ main = @( ,@( E 'Assessment read?' ) ) }
        'Assessment read?'               = @{ main = @( @( E 'Dry run' ), @( E 'Not readable' ) ) }
        # clone-lint: ok Knoten-Verdrahtung je Workflow (Probelauf, Karte, Write)
        'Dry run'                        = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'                    = @{ main = @( @( E 'Build Approval Summary' ), @( E 'Dry run rejected' ) ) }
        'Build Approval Summary'         = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'               = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'                      = @{ main = @( @( E 'Import tax assessment (atomic)' ), @( E 'Return cancelled' ) ) }
        'Import tax assessment (atomic)' = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'                      = @{ main = @( @( E 'Return tax assessment' ), @( E 'Import rejected' ) ) }
    }
    @{ Nodes = $nodes; Conns = $conns; Entry = 'Read tax assessment' }
}
