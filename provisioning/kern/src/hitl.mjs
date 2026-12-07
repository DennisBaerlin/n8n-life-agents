// hitl.mjs: Bestätigungs-Gate ohne n8n-Wait, Zwilling von agent.tool_human_approval (packages/core/build/workflows/tools/
// human_approval.ps1). Zustand und Entscheidung bleiben in der Datenbank: agent.fn_open_hitl_card vergibt das Token,
// agent.fn_tap_hitl_card prüft Empfänger, Ablauf und ersten Tipp, agent.fn_close_hitl_card liefert die Wahl genau einmal.
// Der Kern hält je offener Karte nur ein Versprechen im Arbeitsspeicher; das Wecken trägt keine Wahl. Stirbt der Kern
// während des Wartens, läuft die Karte in der Datenbank ab und nichts wird geschrieben.
// Karten-Texte, Knöpfe und Ausgangs-Zeilen baut der generierte Renderer des n8n-Gates (src/gen/hitl_compose.gen.mjs).
// Empfänger kommen nie aus dem Renderer: Owner = ownerChatId der Installation, Mitglied = aufgelöster Absender.
// Bei uns anders als das n8n-Gate: nur die Text-Fassung der Karte (das Bild malt weiter nur n8n), der Knopf
// "Als Text zeigen" entfällt damit; "Anpassen" (e) gilt wie im Gate als nicht bestätigt mit Ausgang adjust.
import { randomUUID } from 'node:crypto';
import { composeMessages } from './gen/hitl_compose.gen.mjs';

const WAIT_MIN = 10;      // Wartegrenze je Karte, zugleich Ablauf ihrer Zeile (wie $WAIT_MIN im Gate)
const PENDING_EXTRA = 6;  // Puffer der Karte-offen-Sperre über die Wartegrenze hinaus
const GRACE_MIN = 2;      // Gnadenfrist der Sperre nach dem Tipp, bis die Antwort raus ist

export function makeHitl({ db, tg, ownerChatId, wakeBase = 'kern://in-process', waitMs = WAIT_MIN * 60000 }) {
  const waiters = new Map();   // "<runId>/<stage>" -> wecken()
  const one = async (sql, p) => (await db.one(sql, [p]));
  const soft = (promise) => promise.catch(() => null);   // Komfort-Schritte des Gates (onError continue)

  async function render(summary, chatId) {
    const r = (await one('SELECT core.fn_hitl_texts($1::jsonb) AS r', { summary, chat_id: String(chatId || '') })).r;
    const $ = (node) => ({ first: () => ({ json: node === 'Render texts' ? { r } : { summary } }) });
    return composeMessages($).json;
  }

  // Eine Karte senden und auf den Tipp warten. Rückgabe = Antwort von agent.fn_close_hitl_card ({choice, outcome, ...}).
  async function cardWait({ runId, stage, recipient, originChat, card, wait = true }) {
    const key = `${runId}/${stage}`;
    await soft(one('SELECT agent.fn_create_hitl_pending($1::jsonb) AS r',
      { chat_id: String(originChat), execution_id: runId, ttl_minutes: String(WAIT_MIN + PENDING_EXTRA), own_card: String(recipient) === String(originChat) }));
    const open = (await one('SELECT agent.fn_open_hitl_card($1::jsonb) AS r', {
      execution_id: runId, stage, approver_uid: String(recipient), card_chat_id: String(recipient), origin_chat_id: String(originChat),
      ttl_minutes: WAIT_MIN, resume_url: wait ? `${wakeBase}/hitl/wake?run=${encodeURIComponent(runId)}&stage=${stage}` : null,
      choices: card.choices, buttons: card.buttons, card_parts: card.parts, caption: card.caption, lang: card.lang,
    })).r;
    const token = open.token;
    let wake; let timer;
    const woken = new Promise((resolve) => { wake = resolve; timer = setTimeout(resolve, waitMs); });
    if (wait) waiters.set(key, () => { clearTimeout(timer); wake(); });
    let closed = null; let sentId = 0; let sentText = '';
    try {
      const btn = card.buttons.flat().filter((b) => ['a', 'e', 'd'].includes(b.choice))
        .map((b) => ({ text: String(b.text), callback_data: `hitl:${token}:${b.choice}` }));
      const parts = card.parts.map(String).filter((p) => p.trim());
      if (!parts.length) throw new Error('hitl card without text version');
      for (let i = 0; i < parts.length; i++) {
        const last = i === parts.length - 1;
        const sent = await tg.sendMessage(recipient, parts[i], last && btn.length ? { inline_keyboard: [btn] } : undefined);
        if (last) { sentId = sent.message_id; sentText = parts[i]; }
      }
      if (btn.length) await one('SELECT agent.fn_set_hitl_card_message($1::jsonb) AS r', { token, messages: [{ id: sentId, kind: 'text', text: sentText }] });
      if (wait) {
        const early = (await one('SELECT agent.fn_get_hitl_card_choice($1::jsonb) AS r', { token }).catch(() => ({ r: null }))).r;
        if (!(early && early.choice)) await woken;
      }
      closed = (await one('SELECT agent.fn_close_hitl_card($1::jsonb) AS r', { token })).r;
      const mark = closed.choice ? card.outcome[closed.choice] : '';
      if (mark && sentId) await soft(tg.editMessageText(recipient, sentId, `${sentText}\n\n${mark}`));
    } finally {
      clearTimeout(timer);
      waiters.delete(key);
      // Fehler vor dem Schließen (Senden gescheitert): Karte zu, damit ein später Tipp nichts mehr vermerkt.
      if (!closed) await soft(one('SELECT agent.fn_close_hitl_card($1::jsonb) AS r', { token }));
      await soft(one('SELECT agent.fn_set_hitl_pending_released($1::jsonb) AS r', { execution_id: runId, grace_minutes: String(GRACE_MIN) }));
    }
    return closed;
  }

  // summary = Struktur wie New-HitlSummary ({title, card_kind, lines, ...}); tier aus der approval_matrix des Pakets.
  // Rückgabe wie das Gate: {approved, outcome, note, card_kind} | {approved:false, repeat_blocked:true} | {approved:false, reason:'owner_only'}.
  async function approve({ runId, chatId, tier, summary }) {
    const blocked = await soft(one('SELECT agent.fn_get_hitl_repeat_blocked($1::jsonb) AS blocked', { chat_id: String(chatId), summary }));
    if (blocked && blocked.blocked === true) return { approved: false, repeat_blocked: true };
    const cards = await render(summary, chatId);
    const numeric = /^[0-9]+$/.test(String(chatId));
    // Mitglied nur über die Registry (fail-closed: ein DB-Fehler hier bricht den Lauf ab, kein Write).
    const sender = numeric ? (await db.one('SELECT agent.fn_resolve_sender($1::bigint) AS s', [String(chatId)])).s : { found: false };
    const member = numeric && sender.found === true && sender.role !== 'owner';
    // Je Aufruf des Gates eine eigene Kennung, wie in n8n jede Gate-Ausführung ihre eigene execution_id hat: die Tabelle der
    // Karten ist je (execution_id, stage) eindeutig, und Sperre und Notiz einer Karte dürfen die nächste nicht treffen.
    const gateId = `${runId}-${randomUUID().slice(0, 8)}`;
    const base = { runId: gateId, originChat: chatId };
    let result;
    if (!member) {
      const r = await cardWait({ ...base, stage: 'owner', recipient: ownerChatId, card: cards.owner });
      result = { approved: r.outcome === 'approved', outcome: r.outcome };
    } else if (tier === 'owner_info') {
      const r = await cardWait({ ...base, stage: 'member_info', recipient: sender.chat_id, card: cards.member });
      if (r.outcome === 'approved') {
        // Einweg-Info an den Owner; scheitert ihre Zustellung, endet das Gate ohne Write (wie im n8n-Gate).
        await cardWait({ ...base, stage: 'info', recipient: ownerChatId, card: cards.info, wait: false });
        result = { approved: true, outcome: 'approved' };
      } else result = { approved: false, outcome: r.outcome };
    } else if (tier === 'self') {
      const r = await cardWait({ ...base, stage: 'self', recipient: sender.chat_id, card: cards.member });
      result = { approved: r.outcome === 'approved', outcome: r.outcome };
    } else if (tier === 'owner_approval') {
      const m = await cardWait({ ...base, stage: 'member', recipient: sender.chat_id, card: cards.member_co });
      if (m.outcome !== 'approved') result = { approved: false, outcome: m.outcome };
      else {
        const o = await cardWait({ ...base, stage: 'co', recipient: ownerChatId, card: cards.co });
        result = { approved: o.outcome === 'approved', outcome: o.outcome === 'approved' ? 'approved' : `owner_${o.outcome}` };
      }
    } else {
      return { approved: false, reason: 'owner_only' };   // owner_only und jede unbekannte Stufe: fail-closed, keine Karte
    }
    await soft(one("SELECT CASE WHEN ($1::jsonb)->>'approved' = 'true' THEN agent.fn_set_hitl_pending_approved($1::jsonb) ELSE agent.fn_set_hitl_pending_declined($1::jsonb) END AS r",
      { execution_id: gateId, approved: String(result.approved), summary }));
    let note = null;
    if (!result.approved) {
      const taken = await soft(one("SELECT agent.fn_take_hitl_note($1::jsonb)->>'note' AS note", { execution_id: gateId, approved: 'false' }));
      note = taken ? taken.note : null;
    }
    return { ...result, note, card_kind: summary.card_kind };
  }

  // Tipp direkt am Kern (Tests). Im Betrieb läuft der Tipp über n8n:
  // Route hitl -> agent.fn_tap_hitl_card -> core.sub_hitl_tap ruft die resume_url der Karte = wake().
  async function onTap({ data, chatId, chatType }) {
    const r = (await one('SELECT agent.fn_tap_hitl_card($1::jsonb) AS r', { data, chat_id: String(chatId), chat_type: chatType })).r;
    if (r.ok && r.action === 'decide') {
      const u = new URL(String(r.resume_url).replace(/^[a-z]+:\/\/[^/]*/, 'http://x'));
      wake(u.searchParams.get('run'), u.searchParams.get('stage'));
    }
    return r;
  }

  // Wecken trägt keine Wahl: der Wartende liest sie aus der Datenbank. false = niemand wartet (Karte abgelaufen oder Kern neu gestartet).
  function wake(runId, stage) {
    const w = waiters.get(`${runId}/${stage}`);
    if (!w) return false;
    w();
    return true;
  }

  return { approve, onTap, wake, openCount: () => waiters.size };
}
