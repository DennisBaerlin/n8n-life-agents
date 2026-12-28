// Ein Ereignis für den Owner merken: Es steht in seiner nächsten Morgen-Nachricht, mehrere einer Gruppe in einer Zeile (core.fn_morning_note).
import { KernError } from './types.ts';
import type { Db, Json, JsonObject } from './types.ts';

export interface OwnerNote {
  // Gruppe; ihre Texte heißen core.note.<grp>_name, _one, _head, _detail und core.note.btn_<grp>.
  grp: 'error' | 'member' | 'voice';
  // Derselbe Schlüssel zählt hoch.
  key: string; emoji: string;
  // Danach einige Tage Ruhe, auch wenn es wieder vorkommt.
  quiet?: true;
  // Werte für die Zeile und für die geöffnete Nachricht; dort stehen date und time bereit.
  values?: JsonObject; detail: JsonObject; footKey?: string;
}

export const tpl = (value: string, params: JsonObject = {}): JsonObject => ({ kind: 'tpl', value, params });

// false = nicht gemerkt, weil der Owner noch keinen Chat verbunden hat. Jeder andere Grund wirft: Der Aufrufer muss es dann sofort sagen.
export async function noteForOwner(db: Pick<Db, 'as'>, n: OwnerNote): Promise<boolean> {
  const name = (part: string): string => `core.note.${part}`;
  const note: JsonObject = {
    role: 'owner', grp: n.grp, key: n.key, emoji: n.emoji, quiet: n.quiet === true, name: tpl(name(`${n.grp}_name`)), text: tpl(name(`${n.grp}_one`), n.values),
    button: tpl(name(`btn_${n.grp}`)), head: tpl(name(`${n.grp}_head`)), ...(n.footKey ? { foot: tpl(n.footKey) } : {}),
  };
  const row = await db.as('host').one<{ r: { ok: boolean; reason?: string } }>(
    `SELECT core.fn_morning_note($1::jsonb || jsonb_build_object('detail', core.fn_ui_tpl($2,
       $3::jsonb || jsonb_build_object('date', core.fn_ui_date(core.fn_today()), 'time', to_char(now(), 'HH24:MI'))))) AS r`,
    [JSON.stringify(note), name(`${n.grp}_detail`), JSON.stringify(n.detail as Json)]);
  if (row?.r.ok === true) return true;
  if (row?.r.reason === 'no_chat') return false;
  throw new KernError('db', 'morning_note_not_stored');
}
