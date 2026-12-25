// Text aus einer Modell-Antwort lesen. Zwilling von Get-AnthropicResultJs (scripts/build/lib/build_helpers.ps1).
import type { ModelReply } from '../../../../provisioning/kern/src/types.ts';

const STOPPED: { readonly [stop: string]: string } = {
  max_tokens: 'answer truncated (max_tokens)',
  refusal: 'model declined the request',
  pause_turn: 'web search did not finish (pause_turn)',
};

// Ohne Trenner: Zitate teilen einen Satz an den Quellen-Grenzen in mehrere Blöcke, ein Umbruch dazwischen zerstörte JSON.
export function answerText(reply: ModelReply): { ok: true; text: string } | { ok: false; error: string; text: string } {
  const text = reply.content.map((b) => (b.type === 'text' ? b.text : '')).join('').trim();
  const error = STOPPED[reply.stop] ?? (text ? null : 'empty answer');
  return error === null ? { ok: true, text } : { ok: false, error, text };
}

export function stripFences(text: string): string {
  return text.replace(/^\s*```[a-z]*\s*/i, '').replace(/\s*```\s*$/, '');
}
