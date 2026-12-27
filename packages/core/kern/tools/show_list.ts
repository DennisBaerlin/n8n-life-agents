// Eine ganze Liste in den Chat stellen. Zwilling von agent.tool_show_list, bisher ohne Bilder (lib/send_lists.ts).
import { defineSendNowTool } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';
import { sendList } from '../lib/send_lists.ts';

const { chatLists } = packageKnowledge();

export default defineSendNowTool({
  noCard: 'zeigt nur eine Liste, ändert nichts',
  description: `SHOW A WHOLE LIST. Use when the user asks for a complete list of: ${chatLists.map((l) => `${l.key} = ${l.description}`).join('; ')}. The tool sends the list itself; never type, repeat or sum up its entries. For one entry, some entries, a sum over a period or a comparison do not use it: read with postgres_select and answer in plain text. Returns sent, count and gaps.`,
  fields: {
    package: { type: 'string', required: true, description: 'Package the list belongs to' },
    list: { type: 'string', required: true, description: `Key of the list: ${chatLists.map((l) => l.key).join(', ')}` },
  },
  run: (input, ctx) => sendList({ package: input.package, list: input.list, chatId: ctx.chatId }, ctx),
});
