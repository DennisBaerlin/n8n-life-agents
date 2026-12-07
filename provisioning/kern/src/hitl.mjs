// hitl.mjs: Bestätigungs-Karte ohne n8n-Wait. Der Zustand liegt wie bisher in agent.hitl_cards:
// agent.fn_open_hitl_card vergibt das Token, agent.fn_tap_hitl_card prüft Empfänger, Ablauf und ersten Tipp,
// agent.fn_close_hitl_card liefert die Wahl genau einmal. Der Kern hält nur ein Versprechen je offener Karte im
// Arbeitsspeicher; das Wecken trägt keine Wahl. Neustart während des Wartens: die Karte läuft in der Datenbank ab,
// geschrieben wird nichts.
// Durchstich-Grenzen: nur Text-Karte (kein Bild), nur die Stufe owner (Absender ist der Owner), keine Wiederhol-Sperre,
// keine Karte-offen-Sperre. resume_url bekommt einen festen Platzhalter, weil die Tabelle sie für Entscheidungs-Karten verlangt.

const RESUME_PLACEHOLDER = 'kern://in-process';

export function makeHitl({ db, tg, ttlMinutes = 10, waitMs = ttlMinutes * 60000 }) {
  const waiters = new Map();   // token -> wecken()

  async function texts(lang, keys) {
    const row = await db.one('SELECT core.fn_ui_texts($1, $2::text[]) AS t', [lang, keys]);
    return row.t;
  }

  // card: {kind, titleKey, lines: [[labelKey, wert]]}. Rückgabe {approved, outcome}.
  async function approve({ runId, sender, card }) {
    const lines = card.lines.filter(([, value]) => value !== undefined && value !== null && value !== '');
    const btnOk = `core.hitl.btn_${card.kind}`;
    const t = await texts(sender.language, [card.titleKey, btnOk, 'core.hitl.cancel', `${btnOk}_done`, 'core.hitl.btn_reject_done', ...lines.map(([k]) => k)]);
    const body = [t[card.titleKey], ...lines.map(([k, value]) => `${t[k]}: ${value}`)].join('\n');

    const open = await db.one('SELECT agent.fn_open_hitl_card($1::jsonb) AS r', [{
      execution_id: runId, stage: 'owner', approver_uid: String(sender.chat_id), origin_chat_id: String(sender.chat_id),
      card_chat_id: String(sender.chat_id), choices: ['a', 'd'], ttl_minutes: ttlMinutes, resume_url: RESUME_PLACEHOLDER,
      card_parts: [body], lang: sender.language,
    }]);
    const token = open.r.token;
    const woken = new Promise((resolve) => {
      const timer = setTimeout(resolve, waitMs);
      waiters.set(token, () => { clearTimeout(timer); resolve(); });
    });
    let closed;
    try {
      const sent = await tg.sendMessage(sender.chat_id, body, { inline_keyboard: [[
        { text: t[btnOk], callback_data: `hitl:${token}:a` },
        { text: t['core.hitl.cancel'], callback_data: `hitl:${token}:d` },
      ]] });
      await db.one('SELECT agent.fn_set_hitl_card_message($1::jsonb) AS r', [{ token, messages: [{ id: sent.message_id, kind: 'text', text: body }] }]);
      await woken;
      closed = (await db.one('SELECT agent.fn_close_hitl_card($1::jsonb) AS r', [{ token }])).r;
      // Karte markieren (Knöpfe entfallen mit dem Bearbeiten). Scheitert das, bleibt die Entscheidung gültig.
      const mark = closed.outcome === 'approved' ? t[`${btnOk}_done`] : closed.outcome === 'declined' ? t['core.hitl.btn_reject_done'] : null;
      if (mark) await tg.editMessageText(sender.chat_id, sent.message_id, `${body}\n\n${mark}`).catch(() => {});
    } finally {
      waiters.delete(token);
      // Nach einem Fehler vor dem Schließen: Karte zu, damit ein späterer Tipp nichts mehr vermerkt.
      if (!closed) await db.one('SELECT agent.fn_close_hitl_card($1::jsonb) AS r', [{ token }]).catch(() => {});
    }
    return { approved: closed.outcome === 'approved', outcome: closed.outcome };
  }

  // Tipp auf einen Karten-Knopf. Die Datenbank entscheidet; bei einer vermerkten Wahl wird der Wartende geweckt.
  async function onTap({ data, chatId, chatType }) {
    const r = (await db.one('SELECT agent.fn_tap_hitl_card($1::jsonb) AS r', [{ data, chat_id: String(chatId), chat_type: chatType }])).r;
    if (r.ok && r.action === 'decide') {
      const wake = waiters.get(String(data).split(':')[1]);
      if (wake) wake();
    }
    return r;
  }

  return { approve, onTap, openCount: () => waiters.size };
}
