// Startet den ersten Lauf zu einer Nachricht oder einem Tipp. Seine Antwort sendet er selbst (finishTurn); hier bleibt nur der Fall, dass es
// keine Lauf-Zeile gibt.
import { randomUUID } from 'node:crypto';
import { KernError } from '../types.ts';
import type { RunRequest } from '../types.ts';
import { dbAway, retryPause, waitFor } from './queue.ts';
import type { Turn } from './turn.ts';
import type { IngressDeps } from './types.ts';

const START_TRIES = 5;

export const thinkingKey = (updateId: number): string => `kern-${updateId}`;

// unanswered: Schlüssel des Satzes, wenn kein Lauf entsteht. Rückgabe: Code fürs Update.
export async function launch(p: { agent: string; task: string; chatId: string; turn: Turn; unanswered: string }, d: IngressDeps): Promise<string | undefined> {
  const { chatId, turn } = p;
  // Eigene Kennung: Ging nur die Bestätigung verloren, setzt derselbe Auftrag auf der schon angelegten Zeile auf.
  const req: RunRequest = { run_id: randomUUID(), agent: p.agent, task: p.task, chat_id: chatId, deliver: 'telegram', update_id: turn.update_id, turn };
  let r = await d.runner.start(req);
  for (let n = 0; n + 1 < START_TRIES && r.status === 'failed' && !r.run_id && dbAway(r.code); n++) {
    await waitFor(retryPause(n));
    r = await d.runner.start(req);
  }
  // Über einer offenen Karte ruht die Anzeige von selbst und gilt danach weiter.
  if (r.status !== 'parked') await d.thinking.close(thinkingKey(turn.update_id));
  if (r.status === 'failed' && (r.run_id || r.code === 'stopped')) return r.code;
  // Eine Absage mit Text kam von einem Tor des Laufs und ist schon gesendet. run_exists: Ein früherer Versuch rechnet und antwortet.
  if (r.status !== 'failed' && !(r.status === 'refused' && r.output === undefined && r.error !== 'run_exists')) return undefined;
  const code = r.status === 'failed' ? r.code : r.error;
  // Einen Fehler hat der Lauf schon gemeldet, eine Absage nicht.
  if (r.status === 'refused') await d.alert('kern.ingress', new KernError('run', code));
  await d.tg.sendText(chatId, (await d.texts({ chatId, keys: [p.unanswered] })).text(p.unanswered));
  return code;
}
