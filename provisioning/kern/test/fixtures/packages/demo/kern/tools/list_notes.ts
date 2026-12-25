import { defineReadTool } from '../../../../../../src/types.ts';

export default defineReadTool({
  description: 'Lists the demo notes of the asking person, newest first. Takes no arguments.',
  fields: {},
  run: (_input, ctx) => ctx.db.as('host').many('SELECT title, employer FROM career.fn_read_job_matches($1, 20)', [ctx.chatId]),
});
