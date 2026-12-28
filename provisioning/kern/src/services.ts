// Darf dieser Absender das Werkzeug eines fremden Pakets nutzen? Die eine Prüfstelle ist core.fn_resolve_service (Dienst bekannt, Paket
// aktiv, Stufe des Dienstes). Die Hinweise ans Modell sind wörtlich die aus packages/core/build/workflows/agent.sub_dispatch_tool.ps1.
import { codeOf } from './log.ts';
import type { Db, Log, PackageName, Registry, ToolKey, ToolRefusal } from './types.ts';

export interface Services {
  allow(use: ToolKey, own: PackageName, chatId: string): Promise<{ ok: true } | ToolRefusal>;
}

interface Verdict { ok: boolean; error?: string; reason?: string; is_owner?: boolean; package?: string; package_label?: string }

function refusal(service: string, r: Verdict): ToolRefusal {
  const label = r.package_label || r.package || service.split(':')[0];
  let hint: string;
  if (r.error === 'package_unavailable') {
    const what = r.reason === 'inactive' ? 'is switched off' : r.reason === 'incomplete' ? 'is not completely installed' : 'is not installed';
    hint = `The "${label}" feature ${what}. Do not retry. Tell the user it is currently not available.`;
    if (r.is_owner) {
      hint += ` The owner can fix it on the server with: ${r.reason === 'inactive' ? 'lifeagents package activate ' : 'lifeagents package install '}${r.package}`;
    }
  } else if (r.error === 'not_permitted') {
    const who = r.reason === 'adults_only' ? 'only adult household members' : r.reason === 'owner_only' ? 'only the household owner' : 'only recognised household members';
    hint = `This tool is not available to this person (${who} may use it). Do not retry and do not try to get the information another way; tell the user politely.`;
  } else {
    hint = `The tool "${service}" is not registered on this installation. Do not retry; tell the user the feature is currently not available.`;
  }
  return { ok: false, error: r.error || 'unknown_service', ...(r.reason ? { reason: r.reason } : {}), hint };
}

export function makeServices({ registry, db, log }: { registry: Registry; db: Db; log: Log }): Services {
  const packages = new Set([...registry.tools.values()].map((t) => t.package));
  return {
    async allow(use, own, chatId) {
      const owner = use.split(':')[0]!;
      if (owner === own || owner === 'core') return { ok: true };
      // Ohne geladenes Paket gibt es nichts auszuführen; die Datenbank könnte den Dienst noch kennen.
      if (!packages.has(owner)) return refusal(use, { ok: false });
      try {
        const verdict = await db.as('host').fn<Verdict | null>('core.fn_resolve_service', { service: use, chat_id: chatId });
        if (verdict?.ok === true) return { ok: true };
        if (verdict) return refusal(use, verdict);
      } catch (err) {
        log('tool_error', { tool: use, code: codeOf(err) });
      }
      return { ok: false, error: 'dispatch_unavailable', hint: 'The tool could not be checked right now. Do not retry; tell the user the feature is temporarily unavailable.' };
    },
  };
}
