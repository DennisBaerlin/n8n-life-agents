// Der Knoten „Paint pictures“ eines gebauten Ablaufs als Maßstab für Bild-Folgen: was er malen lässt und was danach hinausgeht.
import type { JsonObject, PackageName } from '../src/types.ts';
import { OWNER } from './helpers.ts';
import { builtNodes, nodeOf, nodeView } from './tool_bench.ts';
import type { Items } from './tool_bench.ts';

type Button = { text: string; data: string };
export type Out = { form: 'text' | 'pictures'; text?: string; announce?: { text: string; button: Button } | null; photos?: { text: string; buttons: Button[][] | null }[]; effect?: string };
export type Painted = { template: string; theme: string; lang: string; data: JsonObject };

export const pairs = (rows: Button[][] | null | undefined) => (rows ?? []).map((row) => row.map((b) => [b.text, b.data]));

// refuse: Grund, aus dem der Maler einen Auftrag ablehnt. sent hat die Form von cronBench().run().sent.
export async function shippedPictures(pkg: PackageName, workflow: string, items: Items, today: string, refuse: (data: JsonObject) => string | null = () => null) {
  const painted: Painted[] = [];
  const helpers = { async httpRequest({ body }: { body: string }) {
    const order = JSON.parse(body) as Painted;
    painted.push(order);
    const reason = refuse(order.data);
    return reason ? { statusCode: 422, body: Buffer.from(JSON.stringify({ reason })) } : { statusCode: 200, body: Buffer.from('png') };
  } };
  const AsyncFunction = (async () => {}).constructor as new (...args: string[]) => (...args: unknown[]) => Promise<{ json: Out }[]>;
  const code = new AsyncFunction('$', '$now', nodeOf(builtNodes(pkg, workflow), 'Paint pictures').parameters.jsCode!);
  const out = (await code.call({ helpers }, (from: string) => nodeView(items, from), { toFormat: () => today }))[0]!.json;
  const chat = String(OWNER);
  const sent = [...(out.announce ? [{ method: 'sendMessage', chat, text: out.announce.text, buttons: pairs([[out.announce.button]]) }] : []),
    ...(out.photos ?? []).map((p) => ({ method: 'sendPhoto', chat, text: p.text, buttons: pairs(p.buttons) }))];
  return { painted, sent, out };
}
