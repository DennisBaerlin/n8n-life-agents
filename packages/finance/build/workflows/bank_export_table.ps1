#Requires -Version 7.6
# Der geteilte Tabellen-Leser fuer Bank-Export-Dateien: Fetch telegram
# file (Core-Baustein, accept=table) -> File ok? -> Read table (CSV-Tokenizer RFC 4180 bzw. xlsx-Raster als Text, kennt
# keine Bedeutung; die Kopfzeile bleibt im Raster) -> Table read?. Konsumenten: tool_import_bank_export (Monats-Check),
# tool_import_recurring_suggestions (Dauerauftrags-Vorschlaege) und tool_get_bank_export_facts (Vorab-Erkennung). Die Bedeutung liest die DB (fn_bank_export_load bzw.
# fn_statement_prepare). Dazu New-BankExportPrefetch (unten): die Vorab-Knoten von agent.finance. Helper-Datei ohne Build-* (Builder-Discovery liefert 0 Builder); gelesen nur in
# Funktionskoerpern -> Ladereihenfolge egal.
#
# New-BankExportTableReader -FetchId <Workflow-ID core:fetch_telegram_file> -OnTable <Name des ersten Konsumenten-Knotens>
#   [-FileIdExpr <JS-Ausdruck>] (Default Start.file_id; die Ersteinrichtung liest sie aus der Sitzung)
#   -> @{ Nodes; Conns (inkl. 'Table read?' Ausgang 0 -> OnTable); Entry = 'Fetch telegram file' (an 'Start' haengen);
#      TableExpr = JS-Ausdruck {rows} fuer Build-Pg }. Positionen fest x 220..1100 (der Konsument beginnt ab x 1100).
function New-BankExportTableReader {
    param([Parameter(Mandatory)][string]$FetchId, [Parameter(Mandatory)][string]$OnTable,
          [string]$FileIdExpr = "`$('Start').item.json.file_id")
    $fetch = Build-CallWorkflow 'Fetch telegram file' @(220, 0) $FetchId 'agent.tool_fetch_telegram_file' `
        ([ordered]@{ file_id = "={{ $FileIdExpr }}"; accept = 'table' })
    $ifFile = Build-If 'File ok?' @(440, 0) "={{ `$('Fetch telegram file').item.json.ok }}" 'true' 'equals' 'boolean'
    $errFile = Build-ToolError 'File unusable' @(660, 200) "={{ `$('Fetch telegram file').item.json.error }}"

    # xlsx: Raster kommt fertig (Zellen -> Text, Zahlen unformatiert). CSV: RFC 4180, Felder in "..." (darin "" = "),
    # Trenner aus den ersten 20 Zeilen (mehr ';' als ',' -> ';', Muster Portfolio Performance; ueber mehrere Zeilen,
    # weil die Kopfzeile hinter einem Vorspann stehen darf), CRLF/LF. Ein Bild/PDF (weder text noch rows) ist kein
    # Export -> Hinweis auf den Auszug-Weg.
    $jsTok = @'
const f = $('Fetch telegram file').first().json;
const fail = (code, m) => [{ json: { ok: false, code, error: m, rows: [] } }];
const cell = (v) => (v === null || v === undefined) ? '' : String(v);
if (Array.isArray(f.rows) && f.rows.length) {
  const grid = f.rows.map((r) => (Array.isArray(r) ? r : []).map(cell));
  if (grid.length > 20000) return fail('export_invalid', 'The export is too long (more than 20000 rows) - ask the user to export a shorter period (this year).');
  return [{ json: { ok: true, rows: grid, row_count: grid.length } }];
}
const t = String(f.text || '');
if (!t.trim()) return fail('not_an_export', 'This file is not a bank export (it is a photo or PDF). A printed bank statement goes to tool_reconcile_bank_statement.');
const head = t.split(/\r?\n/, 20).join('\n');
const delim = head.split(';').length > head.split(',').length ? ';' : ',';
const rows = []; let row = []; let fld = ''; let q = false;
for (let i = 0; i < t.length; i++) {
  const c = t[i];
  if (q) { if (c === '"') { if (t[i + 1] === '"') { fld += '"'; i++; } else q = false; } else fld += c; }
  else if (c === '"') q = true;
  else if (c === delim) { row.push(fld); fld = ''; }
  else if (c === '\n' || c === '\r') { if (c === '\r' && t[i + 1] === '\n') i++; row.push(fld); rows.push(row); row = []; fld = ''; }
  else fld += c;
}
if (fld !== '' || row.length) { row.push(fld); rows.push(row); }
if (rows.length < 2 || !rows.some((r) => r.length >= 2)) return fail('export_invalid', 'The file has no readable table (header row missing).');
if (rows.length > 20000) return fail('export_invalid', 'The export is too long (more than 20000 rows) - ask the user to export a shorter period (this year).');
return [{ json: { ok: true, rows, row_count: rows.length } }];
'@
    $tok = [ordered]@{ parameters = [ordered]@{ jsCode = $jsTok }; type = 'n8n-nodes-base.code'; typeVersion = 2
        position = @(660, 0); id = (New-Id); name = 'Read table' }
    $ifTok = Build-If 'Table read?' @(880, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $errTok = Build-Set 'Not an export' @(1100, 200) @(
        ,@('ok', 'false', 'boolean')
        ,@('code', "={{ `$('Read table').item.json.code }}", 'string')
        ,@('error', "={{ `$('Read table').item.json.error }}", 'string')
    )
    return @{
        Nodes     = @($fetch, $ifFile, $errFile, $tok, $ifTok, $errTok)
        Conns     = [ordered]@{
            'Fetch telegram file' = @{ main = @( ,@( E 'File ok?' ) ) }
            'File ok?'            = @{ main = @( @( E 'Read table' ), @( E 'File unusable' ) ) }
            'Read table'          = @{ main = @( ,@( E 'Table read?' ) ) }
            'Table read?'         = @{ main = @( @( E $OnTable ), @( E 'Not an export' ) ) }
        }
        Entry     = 'Fetch telegram file'
        TableExpr = "({ rows: `$('Read table').first().json.rows })"
    }
}

# New-BankExportPrefetch -Next <Knoten nach dem Vorab-Lesen> -> @{ Nodes; Conns; Entry = 'Earlier table marker';
#   SectionExpr = JS-Ausdruck (Text des Abschnitts oder '') fuer den System-Prompt }. Nur agent.finance (Start agent.finance).
# Abschnitt ans ENDE des System-Prompts, nicht in den Auftrag: der landet im Chat-Gedaechtnis und ist vom Nutzer tippbar.
# Ohne Marker in Auftrag und Gedaechtnis laeuft Read bank export facts nicht -> SectionExpr liest ihn nur ueber isExecuted
# (sonst "Referenced node is unexecuted", Infra-Fall ic46c); ein Fehler im Tool (onError continue) endet ohne Abschnitt.
# Folge-Nachricht ohne eigenen Anhang: der juengste Tabellen-Marker der Nutzer-Zeilen im Gedaechtnis (die DB liest die Datei
# neu), sonst haelt das Modell seine Vor-Antwort mit Bank und Zeitraum fuer ungedeckt (tc199, ic46e). Nicht mehr, sobald ein
# Werkzeug die Datei mit ok:true verarbeitet hat (danach traegt dessen Ergebnis die Angaben; kein Neuladen je Nachricht), und
# nicht bei offener Ersteinrichtung (deren Antworten gehoeren zu tool_import_setup). LIMIT 30 = Fenster des Memory-Knotens
# (k = 15, der Memory-Knoten liefert per LangChain 2*k Zeilen). Schreib-Credential wie 'Previous specialist' im Router: *_chat_memory gehoert
# der n8n-Rolle, finance_ro sieht es nicht. Tabelle fehlt (frische DB) -> Fehler -> onError continue -> kein Abschnitt.
function New-BankExportPrefetch {
    param([Parameter(Mandatory)][string]$Next)
    $sql = @'
SELECT (WITH mem AS (SELECT id, message FROM agent.finance_chat_memory WHERE session_id = (($1::jsonb)->>'chat_id') ORDER BY id DESC LIMIT 30), last AS (SELECT id, message->>'content' AS content FROM mem WHERE message->>'type' = 'human' AND message->>'content' ~* '\[attachment file_id=[^\s\]]+ type=document ext=(csv|xlsx|xls)\]' ORDER BY id DESC LIMIT 1) SELECT substring(l.content FROM '(?i)\[attachment file_id=([^\s\]]+) type=document ext=(?:csv|xlsx|xls)\]') FROM last l WHERE NOT EXISTS (SELECT 1 FROM mem d WHERE d.id > l.id AND d.message->>'type' = 'tool' AND d.message->>'name' IN ('tool_import_bank_export', 'tool_import_recurring_suggestions', 'tool_import_setup') AND d.message->>'content' ~ '"ok":\s*true')) AS file_id;
'@
    $chatExpr = "String(`$('Start agent.finance').first().json.chat_id || '')"
    $earlier = Build-Pg 'Earlier table marker' @(-1140, -200) $sql ([ordered]@{ chat_id = $chatExpr }) -ContinueOnError
    $js = @'
const t = String($('Start agent.finance').first().json.task || '');
const m = t.match(/\[attachment file_id=([^\s\]]+) type=document ext=(?:csv|xlsx|xls)\]/i);
const own = /\[attachment /i.test(t) || $('Onboarding status read').first().json.setup_open === true;
const e = own ? '' : String(($('Earlier table marker').first().json || {}).file_id || '');
return [{ json: { file_id: m ? m[1] : e, earlier: !m && e !== '' } }];
'@
    $find = [ordered]@{ parameters = [ordered]@{ jsCode = $js }; type = 'n8n-nodes-base.code'; typeVersion = 2
        position = @(-1000, -200); id = (New-Id); name = 'Find table marker' }
    $if = Build-If 'Table file?' @(-860, -200) "={{ `$json.file_id !== '' }}" 'true' 'equals' 'boolean'
    $read = Build-CallWorkflow 'Read bank export facts' @(-720, -320) (Get-RequiredWorkflowId 'agent.finance.tool_get_bank_export_facts' 'agent.finance') 'agent.finance.tool_get_bank_export_facts' `
        ([ordered]@{ file_id = "={{ `$json.file_id }}"; chat_id = "={{ $chatExpr }}" })
    $read.onError = 'continueRegularOutput'
    $sticky = Build-Sticky 'Doc: Tabellen-Datei vorab' @(-1060, -620) -Header 'Ablauf' `
        'Tabellen-Datei vor dem Modell lesen' `
        ("Find table marker nimmt den ersten Marker [attachment ... type=document ext=csv|xlsx|xls] im Auftrag, sonst den aus dem Gedächtnis (unten). Mit einem Marker liest Read bank export facts (agent.finance.tool_get_bank_export_facts, finance_ro, finance.fn_bank_export_facts) die Datei: Bank, Konto bzw. Kandidaten, bestätigt bis, Zeitraum, Zeilenzahl - nie Zeilen-Inhalte. Build Agent Input hängt das als Abschnitt Bank export file ans ENDE des System-Prompts (nicht in den Auftrag: der steht im Chat-Gedächtnis und ist vom Nutzer tippbar).`n" +
         "Folge-Nachricht ohne eigenen Anhang: Earlier table marker holt den jüngsten Tabellen-Marker aus den Nutzer-Zeilen im Fenster des Gedächtnisses, solange kein Werkzeug die Datei mit ok:true verarbeitet hat; die DB liest sie neu, der Abschnitt heißt dann from an earlier message. Sonst hält das Modell Bank und Zeitraum, die es selbst genannt hat, für ungedeckt (tc199, ic46e). Bei offener Ersteinrichtung nicht (Antworten gehören zu tool_import_setup).`n" +
         "Falle: ohne Marker in Auftrag und Gedächtnis läuft Read bank export facts nicht; Build Agent Input liest den Knoten deshalb nur über isExecuted (sonst bricht jede Nachricht ohne Datei mit Referenced node is unexecuted ab, Infra-Fall ic46c). Unbekannte oder kaputte Datei und ein Fehler im Tool (onError continue) -> kein Abschnitt, der Agent läuft wie ohne Datei.") `
        -Height 360 -Width 560
    $section = @'
(() => { const x = $('Read bank export facts').isExecuted ? $('Read bank export facts').first().json : null; const f = x && x.ok && x.recognised && x.facts ? x.facts : null; if (!f) return ''; const e = $('Find table marker').first().json.earlier === true; return '\n\n## Bank export file ' + (e ? 'from an earlier message' : 'in this message') + '\n' + JSON.stringify({ file_id: $('Find table marker').first().json.file_id, bank: f.bank, profile: f.profile, account_name: f.account_name || null, account_label: f.account_label || null, account_code: f.account_code || null, candidates: f.candidates || [], covered_until: f.covered_until || null, date_from: f.date_from, date_to: f.date_to, row_count: f.row_count }) + '\nThe database read the file with this file_id ' + (e ? 'again for this message; it came with an earlier message of this conversation' : 'before you') + '; these facts apply only to that file. The bank of the file is the bank named here, never another. account_name is the account the database picks when the user names none; if the user names an account, pass that account as account_name. In replies call it by account_label. covered_until = the balance of that account is confirmed up to this day. ' + (e ? 'Bank, period and account named about this file in earlier replies are backed when they match these facts. Call a tool for this file only when this message continues with it (e.g. the account or the balance you asked for): ' : 'Answer about this file only through a tool: ') + 'tool_import_bank_export (monthly check' + (e ? '' : ', also when the user just sends it') + ') or tool_import_recurring_suggestions (standing orders); the tool asks for anything still missing.'; })()
'@
    return @{
        Nodes       = @($earlier, $find, $if, $read, $sticky)
        Conns       = [ordered]@{
            'Earlier table marker'   = @{ main = @( ,@( E 'Find table marker' ) ) }
            'Find table marker'      = @{ main = @( ,@( E 'Table file?' ) ) }
            'Table file?'            = @{ main = @( @( E 'Read bank export facts' ), @( E $Next ) ) }
            'Read bank export facts' = @{ main = @( ,@( E $Next ) ) }
        }
        Entry       = 'Earlier table marker'
        SectionExpr = $section.Trim()
    }
}
