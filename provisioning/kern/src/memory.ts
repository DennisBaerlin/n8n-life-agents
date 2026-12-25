// Gesprächs-Gedächtnis eines Agenten. Tabellenform (n8n) und Regeln beim Lesen stehen in agent.fn_memory_window und
// agent.fn_memory_append.
import type { Db, Json, Message, StepNote } from './types.ts';

export interface Memory {
  window(name: string, session: string, turns: number): Promise<Message[]>;
  append(name: string, session: string, user: string, assistant: string | undefined, steps: StepNote[]): Promise<void>;
}

export function makeMemory(db: Db): Memory {
  return {
    async window(name, session, turns) {
      return (await db.as('host').fn<{ messages: Message[] }>('agent.fn_memory_window', { memory: name, session, turns })).messages;
    },
    async append(name, session, user, assistant, steps) {
      await db.as('host').fn('agent.fn_memory_append', { memory: name, session, user, assistant, steps: steps as unknown as Json });
    },
  };
}
