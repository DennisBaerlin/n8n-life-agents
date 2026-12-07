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
    sendMessage: (chatId, text, replyMarkup, parseMode) =>
      call('sendMessage', { chat_id: chatId, text, ...(replyMarkup ? { reply_markup: replyMarkup } : {}), ...(parseMode ? { parse_mode: parseMode } : {}) }),
    editMessageText: (chatId, messageId, text) =>
      call('editMessageText', { chat_id: chatId, message_id: messageId, text }),
    // Datei holen wie der n8n-Telegram-Knoten (resource file): getFile, dann der Download. meta hat die Form der n8n-Binärdaten.
    async getFile(fileId) {
      const info = await call('getFile', { file_id: fileId });
      const res = await fetchImpl(`${baseUrl}/file/bot${token}/${info.file_path}`, { signal: AbortSignal.timeout(60000) });
      if (!res.ok) throw new Error(`telegram_download_${res.status}`);
      const fileName = String(info.file_path || '').split('/').pop();
      const ext = fileName.includes('.') ? fileName.split('.').pop().toLowerCase() : '';
      const byExt = { jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp', gif: 'image/gif', pdf: 'application/pdf' };
      return { path: info.file_path, buffer: Buffer.from(await res.arrayBuffer()),
        meta: { fileName, fileExtension: ext, mimeType: byExt[ext] || '' } };
    },
    answerCallbackQuery: (id, text) =>
      call('answerCallbackQuery', { callback_query_id: id, ...(text ? { text } : {}) }),
  };
}
