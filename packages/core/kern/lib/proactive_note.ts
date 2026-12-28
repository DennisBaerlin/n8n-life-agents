// Eine von selbst gesendete Nachricht ins Gedächtnis von Berater und Verteiler, damit eine freie Antwort darauf verstanden wird.
import type { CronContext, Json } from '../../../../provisioning/kern/src/types.ts';

// agent = Ablauf-Name des Beraters (core.advisors.advisor_agent). msg = Katalog-Struktur der Nachricht, nie der vom Modell formulierte Text:
// Bei Texten über 80 Zeichen verwirft die fn den ganzen Eintrag. Die Nachricht ist schon beim Nutzer, darum zählt ein Fehler hier nicht.
export async function noteProactiveTurn(ctx: Pick<CronContext, 'write'>, o: { chatId: string; agent: string; msg: Json }): Promise<void> {
  for (const to of [{ agent: o.agent }, { agent: 'orchestrator', via: o.agent }]) {
    await ctx.write({ fn: 'agent.fn_note_proactive_turn', role: 'host' }, { chat_id: o.chatId, ...to, msg: o.msg }).catch(() => {});
  }
}
