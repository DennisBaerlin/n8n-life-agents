#Requires -Version 7.6
# Shared InputSpecs der 4 Bulk-Import-Tools des finance-Pakets. Helper-Datei ohne Build-*
# (die Builder-Discovery liefert hier 0 Builder); gelesen nur in Funktionskoerpern -> Ladereihenfolge egal.
#
# Die FELDNAMEN-Listen sind eine harte Kopplung an den Start-Trigger des jeweiligen Tool-Sub-Workflows:
# ein neues Feld muss im Tool (Build-Trigger) UND im Binder (agent.finance, New-ToolWorkflowNode)
# ankommen, sonst kommt es als undefined an (Build-Gotcha "Input an ZWEI Stellen"; contract_lint
# prueft das zusaetzlich statisch). Darum leben die Specs HIER genau einmal; Tool + Binder lesen sie
# ueber Get-ImportToolSpec (unbekannter Key -> throw statt still leerer Liste).
#
# Format je Eintrag: @(name, fromAI-description, type[, default]) -- 4. Element = optional.

$script:IMPORT_TOOL_SPECS = @{
    tool_import_stage_rows  = @(
        ,@('rows', 'JSON array string of rows, each {entity_type, ...raw fields with NAMES not ids}', 'string')
        ,@('batch_id', 'Existing batch UUID to extend. Empty = start a new batch.', 'string', '')
    )
    tool_update_staging_row = @(
        ,@('batch_id', 'Batch UUID from tool_import_stage_rows', 'string')
        ,@('row_no', 'Internal row number to correct (from the staged list; never shown to the user, who names the row by its name)', 'string')
        ,@('payload_merge', 'JSON object string of keys to merge, e.g. {"opening_balance": 5230}. JSON null removes a key.', 'string', '')
        ,@('delete_row', 'true to remove the row entirely', 'string', '')
    )
    tool_commit_import      = @(
        ,@('batch_id', 'Batch UUID to commit', 'string')
    )
    tool_extract_finance_document = @(
        ,@('file_id', 'Telegram file_id from the [attachment ...] marker in the task', 'string')
        ,@('more_file_ids', 'When several photos or PDFs came together: the file_ids of the other markers, comma separated; empty for one file', 'string', '')
        ,@('doc_hint', 'Short user context about the document (type, bank, which depot/pension it belongs to)', 'string', '')
        ,@('batch_id', 'Existing batch UUID to add the rows to. Empty = new batch.', 'string', '')
        ,@('person', 'Tax assessment only, after the tool asked: first name, or joint', 'string', '')
        ,@('account_name', 'Tax assessment only, after the tool asked: account the tax is paid from', 'string', '')
        ,@('replace_payment', 'Tax assessment only, after the tool asked: payment it replaces, or none', 'string', '')
    )
}

function Get-ImportToolSpec([string]$Key) {
    $spec = $script:IMPORT_TOOL_SPECS[$Key]
    if ($null -eq $spec) { throw "Get-ImportToolSpec: unbekannter Key '$Key' (packages/finance/build/workflows/import_tool_specs.ps1)." }
    return , $spec
}

# Werkzeuge, deren fn einen Nutzer-Wert (Stand, Stichtag) nur annimmt, wenn er in der aktuellen Nachricht steht
# (finance.fn_stated_amount/fn_stated_date). Der Agent gibt dafuer seinen Auftrag (task = Nachricht woertlich plus
# System-Zutaten, die die fn abschneidet) fest als user_message mit, nie per $fromAI. Das Werkzeug traegt user_message
# im Build-Trigger, sonst verwirft n8n den Wert und die fn fragt immer.
$script:USER_VALUE_TOOLS = @('tool_import_bank_export', 'tool_reconcile_account', 'tool_reconcile_accounts_batch', 'tool_import_setup',
    'tool_create_account', 'tool_import_stage_rows', 'tool_update_staging_row')

function Get-UserMessageInput([string]$StartNode) {
    [ordered]@{ user_message = "={{ `$('$StartNode').item.json.task }}" }
}

# Bau-Assert: jede Bindung eines Werkzeugs der Liste traegt user_message aus dem eigenen Start-Knoten. Schuetzt nur vor
# Vergessen; ob der Wert ankommt, pruefen die Gespraechsfaelle (tests/agent/cross/conversation_cases_import.json).
function Assert-UserMessageBindings([object[]]$Nodes, [string]$StartNode, [string]$Agent) {
    $want = (Get-UserMessageInput $StartNode).user_message
    foreach ($n in @($Nodes | Where-Object { $_ -and $script:USER_VALUE_TOOLS -contains $_.name })) {
        if ($n.parameters.workflowInputs.value['user_message'] -ne $want) {
            throw "Assert-UserMessageBindings: $Agent bindet $($n.name) ohne feste Eingabe user_message aus '$StartNode'."
        }
    }
}
