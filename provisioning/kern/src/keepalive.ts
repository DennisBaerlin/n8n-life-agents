// Hält den Zwischenspeicher des Anbieters warm: Anfang (Werkzeuge, System-Prompt) und Einstellungen eines Agenten gehen kurz vor
// Ablauf der Stunde noch einmal mit max_tokens 0 hinaus. Das kostet den Lesepreis statt des doppelten Schreibpreises.
// Nur im Arbeitsspeicher und nie mit dem Verlauf. Vorbild: provisioning/llm_gateway/server.js, Abschnitt Keep-Alive.
import { createHash } from 'node:crypto';

export type KeepAliveBody = { [key: string]: unknown };
export interface KeepAlive { remember(usageName: string, body: KeepAliveBody): void; tick(): Promise<void>; stop(): void }

const EVERY_MS = 55 * 60_000;
const MAX_ENTRIES = 16;

interface Entry { usageName: string; body: KeepAliveBody; lastUse: number; lastRefresh: number; busy: boolean }

// send: true = Eintrag ist wieder warm; false = verwerfen, damit ein dauerhafter Fehler nicht alle 55 Minuten wiederkommt.
export function makeKeepAlive(o: { hours: number; send(usageName: string, body: KeepAliveBody): Promise<boolean>; now?: () => number }): KeepAlive {
  const now = o.now ?? Date.now;
  const entries = new Map<string, Entry>();
  const timer = o.hours > 0 ? setInterval(() => void tick(), 60_000) : null;
  timer?.unref();

  async function tick(): Promise<void> {
    const t = now();
    await Promise.all([...entries].map(async ([key, e]) => {
      if (t - e.lastUse > o.hours * 3_600_000) { entries.delete(key); return; }
      if (e.busy || t - e.lastRefresh < EVERY_MS) return;
      e.busy = true;
      const warm = await o.send(e.usageName, e.body).catch(() => false);
      e.busy = false;
      if (warm) e.lastRefresh = t; else entries.delete(key);
    }));
  }

  return {
    // body = die gesendete Anfrage; Verlauf und Länge fallen hier weg. Die obere Cache-Marke auch: sie bände den Eintrag an den
    // Platzhalter statt an den Anfang.
    remember(usageName, body) {
      if (o.hours <= 0) return;
      const { messages: _messages, cache_control: _marker, max_tokens: _length, stream: _stream, ...prefix } = body;
      const key = createHash('sha256').update(JSON.stringify(prefix)).digest('hex');
      const t = now();
      const known = entries.get(key);
      if (known) { Object.assign(known, { usageName, lastUse: t, lastRefresh: t }); return; }
      if (entries.size >= MAX_ENTRIES) {
        const oldest = [...entries].reduce((a, b) => (b[1].lastUse < a[1].lastUse ? b : a));
        entries.delete(oldest[0]);
      }
      entries.set(key, { usageName, body: { ...prefix, max_tokens: 0, messages: [{ role: 'user', content: 'keep-alive' }] }, lastUse: t, lastRefresh: t, busy: false });
    },
    tick,
    stop() { if (timer) clearInterval(timer); entries.clear(); },
  };
}
