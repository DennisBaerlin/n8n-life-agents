// telegram.mjs: Bot-API über HTTP (dieselbe Form wie das Telegram-Relay im Vorschalt-Dienst, ohne Bibliothek).
// Nur Senden: Updates holt weiter n8n ab (Telegram-Eingang wandert erst mit der letzten Etappe).

export function makeTelegram({ baseUrl, token, fetchImpl = fetch, timeoutMs = 10000 }) {
  async function call(method, body) {
    const res = await fetchImpl(`${baseUrl}/bot${token}/${method}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(timeoutMs),
    });
    const json = await res.json().catch(() => null);
    if (!res.ok || !json || json.ok !== true) throw new Error(`telegram_${method}_${res.status}`);
    return json.result;
  }
  return {
    sendMessage: (chatId, text, replyMarkup) =>
      call('sendMessage', { chat_id: chatId, text, ...(replyMarkup ? { reply_markup: replyMarkup } : {}) }),
    editMessageText: (chatId, messageId, text) =>
      call('editMessageText', { chat_id: chatId, message_id: messageId, text }),
    answerCallbackQuery: (id, text) =>
      call('answerCallbackQuery', { callback_query_id: id, ...(text ? { text } : {}) }),
  };
}
