#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_import_stage_rows --------------------------------
# Bulk-Import Schritt 1/3: viele Entitaeten auf einmal stagen.
# Kein HITL — Staging ist keine Domaenen-Daten (propose-Store); jede Row wird sofort
# validiert (Pflichtfelder, Enums, Dubletten-Backstop, Referenzen inkl. In-Batch-Konten).
# Der echte Write passiert erst in tool_commit_import (ein Gate fuer den ganzen Batch).
function Build-ImportStageRows {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    # user_message = Auftrag des Agenten, fest gebunden (import_tool_specs.ps1 USER_VALUE_TOOLS): Betraege, Staende und
    # Stichtage einer Zeile gelten nur aus der Nachricht oder dem Angebot an den Stapel (finance.fn_import_row_origin)
    $trig = Build-Trigger (@((Get-ImportToolSpec 'tool_import_stage_rows') | ForEach-Object { $_[0] }) + 'user_message')   # Feldliste aus ../import_tool_specs.ps1 (eine Quelle)

    # rows kommt als JSON-String vom Agenten -> geschuetztes JSON.parse (ungueltig -> Sentinel -> die fn lehnt mit
    # {ok:false} ab, kein Execution-Abbruch); batch_id leer = neuer Batch.
    $stage = Build-Pg 'Stage + validate' @(220, 0) `
        "=SELECT (r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'batch_id' AS batch_id, (r->>'staged')::int AS staged, (r->>'total')::int AS total, (r->>'valid')::int AS valid, (r->>'invalid')::int AS invalid, r->'errors' AS errors FROM finance.fn_import_stage(`$1::jsonb) AS r;" `
        ([ordered]@{
            rows     = (Get-GuardedJsonExpr 'JSON.parse($(''Start'').item.json.rows)')
            batch_id = '$(''Start'').item.json.batch_id || null'
            source   = '''chat'''   # fest: nur tool_extract_finance_document legt Datei-Zeilen (vision) an, ungeprueft
            user_message = 'String($(''Start'').item.json.user_message ?? '''')'
            chat_id  = 'String($(''Start'').item.json.chat_id || '''')'   # Selbstbezug "ich" -> wer chattet (fn_import_stage)
        })

    $ifOk = Build-If 'Stage ok?' @(440, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $err = Build-ToolError 'Stage failed' @(660, 200) `
        "={{ `$('Stage + validate').item.json.reason }}"

    $ret = Build-Return @(660, 0) @(
        ,@('ok', 'true', 'boolean')
        ,@('batch_id', "={{ `$json.batch_id }}", 'string')
        ,@('staged',   "={{ `$json.staged }}", 'number')
        ,@('total',    "={{ `$json.total }}", 'number')
        ,@('valid',    "={{ `$json.valid }}", 'number')
        ,@('invalid',  "={{ `$json.invalid }}", 'number')
        ,@('errors',   "={{ `$json.errors }}", 'array')
    )

    $sticky = Build-Sticky 'Staging = propose-Store, kein Write' @(220, -260) `
        'fn_import_stage: Insert + sofortige Validierung' `
        'Rows landen ROH (Namen statt IDs) in finance.import_staging; fn_import_validate prüft je Row Pflichtfelder/Enums/Datums-Casts, Dubletten-Backstop (fn_resolve_* + In-Batch) und Konto-Referenzen (Bestand ODER account-Row im selben Batch). KEIN Domänen-Write, KEIN Gate — Korrekturen laufen VOR dem Gate per tool_update_staging_row; der atomare Commit ist tool_commit_import. Nicht-committete Batches verfallen nach 7 Tagen. Herkunft: source ist fest chat; Beträge, Stände, Stückzahl, Kurs und Stichtage jeder Zeile müssen in der aktuellen Nachricht stehen (user_message fest gebunden), der Startstand einer Konto-Zeile darf auch das Angebot an den erweiterten Stapel sein. Sonst {ok:false} und nichts eingestellt (finance.fn_import_row_origin).' 240 580

    $nodes = @($trig, $stage, $ifOk, $err, $ret, $sticky)

    $conns = [ordered]@{
        'Start'            = @{ main = @( ,@( E 'Stage + validate' ) ) }
        'Stage + validate' = @{ main = @( ,@( E 'Stage ok?' ) ) }
        'Stage ok?'        = @{ main = @(
            @( E 'Return' ),
            @( E 'Stage failed' )
        ) }
    }

    # Kein /help-Beispiel fuer Import: der einzige Import-Case ist eine lange, verschachtelte
    # Bulk-Utterance mit Dedup-Suffix ("…Neu") — als nachahmbares /help-Beispiel ungeeignet. Die
    # Kategorie-Beschreibung (finance.help.import.description) traegt die Bedeutung; der Vision-Foto-Pfad ist der
    # primaere Import-Weg.
    return Build-Workflow 'agent.finance.tool_import_stage_rows' $nodes $conns `
        @{ Category = 'import' }
}
