// Wer bekommt welche Karte, und was folgt auf eine Antwort. Reine Entscheidung, Vorbild agent.tool_human_approval
// (packages/core/build/workflows/tools/human_approval.ps1).
import type { ApprovalTier, CardOutcome, CardStage, Sender } from './types.ts';

export type GateStep =
  | { do: 'card'; stage: Exclude<CardStage, 'info'>; card: 'owner' | 'co' | 'member' | 'member_co'; to: 'owner' | 'sender'; ownCard: boolean }
  | { do: 'info_then_approve' }
  | { do: 'approved' }
  | { do: 'refused'; reason: 'owner_only' }
  | { do: 'cancelled'; outcome: string };

export function firstStep(tier: ApprovalTier, sender: Sender): GateStep {
  // Mitglied ist nur, wen das System kennt. Unbekannte und Test-Chats fragen den Owner.
  if (sender.person_id === null || sender.is_owner) return { do: 'card', stage: 'owner', card: 'owner', to: 'owner', ownCard: sender.is_owner };
  switch (tier) {
    case 'owner_info': return { do: 'card', stage: 'member_info', card: 'member', to: 'sender', ownCard: true };
    case 'owner_approval': return { do: 'card', stage: 'member', card: 'member_co', to: 'sender', ownCard: true };
    case 'self': return { do: 'card', stage: 'self', card: 'member', to: 'sender', ownCard: true };
    // Auch eine unbekannte Stufe: im Zweifel darf ein Mitglied nicht.
    default: return { do: 'refused', reason: 'owner_only' };
  }
}

export function nextStep(tier: ApprovalTier, stage: CardStage, outcome: CardOutcome): GateStep {
  if (outcome !== 'approved') return { do: 'cancelled', outcome: stage === 'co' ? `owner_${outcome}` : outcome };
  switch (stage) {
    case 'member': return { do: 'card', stage: 'co', card: 'co', to: 'owner', ownCard: false };
    case 'member_info': return { do: 'info_then_approve' };
    case 'owner': case 'co': return { do: 'approved' };
    case 'self': return tier === 'self' ? { do: 'approved' } : { do: 'cancelled', outcome: 'expired' };
    // Auf der Info-Karte entscheidet niemand.
    default: return { do: 'cancelled', outcome: 'expired' };
  }
}
