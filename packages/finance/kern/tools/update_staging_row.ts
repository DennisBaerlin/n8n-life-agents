import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';
import { parseJson } from '../lib/resolve.ts';

export default defineActionTool({
  description: 'BULK IMPORT step 2/3 — correct ONE staged row before committing (user says e.g. "Zeile 7: Saldo 5230" or "nimm die Versicherung raus"). No approval needed (staging is a working copy). payload_merge is a JSON object string with the keys to change (a JSON null value REMOVES a key); delete_row=true removes the whole row. The whole batch is re-validated afterwards (references may change). Returns the row status and validation_error plus batch valid/invalid counts.',
  fields: {
    batch_id: { type: 'string', required: true, description: 'Batch UUID from tool_import_stage_rows' },
    row_no: { type: 'string', required: true, description: 'Internal row number to correct (from the staged list; never shown to the user, who names the row by its name)' },
    payload_merge: { type: 'string', description: 'JSON object string of keys to merge, e.g. {"opening_balance": 5230}. JSON null removes a key.' },
    delete_row: { type: 'string', description: 'true to remove the row entirely' },
  },
  confidential: true,
  noCard: 'staging is a working copy; the user approves once at tool_commit_import',
  write: { fn: 'finance.fn_import_update_row', role: 'finance_rw' },
  params: (i, ctx) => ({ batch_id: i.batch_id, row_no: i.row_no, payload_merge: parseJson(i.payload_merge), delete_row: i.delete_row === 'true', user_message: ctx.task, chat_id: ctx.chatId }),
  result: (r) => ({ row_no: r.row_no, status: r.status, validation_error: r.validation_error, deleted_row: r.deleted_row, valid: r.valid, invalid: r.invalid }),
  rejected: (r) => ({ error: r.reason }),
});
