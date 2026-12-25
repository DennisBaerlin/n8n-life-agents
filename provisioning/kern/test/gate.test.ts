import { test } from 'node:test';
import assert from 'node:assert/strict';
import { firstStep, nextStep } from '../src/gate.ts';
import type { ApprovalTier, CardStage, Sender } from '../src/types.ts';

const owner: Sender = { chat_id: '900501', person_id: 'p1', role: 'owner', is_owner: true, lang: 'de' };
const member: Sender = { chat_id: '900502', person_id: 'p2', role: 'partner', is_owner: false, lang: 'de' };
const unknown: Sender = { chat_id: '900599', person_id: null, role: null, is_owner: false, lang: 'de' };
const TIERS: ApprovalTier[] = ['owner_info', 'owner_approval', 'owner_only', 'self'];

test('Owner und Unbekannte fragen in jeder Stufe den Owner; nur seine eigene Karte sperrt seinen Chat als eigene', () => {
  for (const tier of TIERS) {
    assert.deepEqual(firstStep(tier, owner), { do: 'card', stage: 'owner', card: 'owner', to: 'owner', ownCard: true });
    assert.deepEqual(firstStep(tier, unknown), { do: 'card', stage: 'owner', card: 'owner', to: 'owner', ownCard: false });
  }
});

test('Mitglied: erste Karte je Stufe, Ablehnung bei owner_only und bei unbekannter Stufe', () => {
  assert.deepEqual(firstStep('owner_info', member), { do: 'card', stage: 'member_info', card: 'member', to: 'sender', ownCard: true });
  assert.deepEqual(firstStep('owner_approval', member), { do: 'card', stage: 'member', card: 'member_co', to: 'sender', ownCard: true });
  assert.deepEqual(firstStep('self', member), { do: 'card', stage: 'self', card: 'member', to: 'sender', ownCard: true });
  assert.deepEqual(firstStep('owner_only', member), { do: 'refused', reason: 'owner_only' });
  assert.deepEqual(firstStep('neu' as ApprovalTier, member), { do: 'refused', reason: 'owner_only' });
});

test('nach dem Ja: schreiben, Info oder zweite Karte', () => {
  assert.deepEqual(nextStep('owner_info', 'owner', 'approved'), { do: 'approved' });
  assert.deepEqual(nextStep('owner_info', 'member_info', 'approved'), { do: 'info_then_approve' });
  assert.deepEqual(nextStep('owner_approval', 'member', 'approved'), { do: 'card', stage: 'co', card: 'co', to: 'owner', ownCard: false });
  assert.deepEqual(nextStep('owner_approval', 'co', 'approved'), { do: 'approved' });
  assert.deepEqual(nextStep('self', 'self', 'approved'), { do: 'approved' });
});

test('ohne Ja wird nie geschrieben; der Owner bekommt den Vorsatz nur auf der zweiten Karte', () => {
  for (const tier of TIERS) for (const stage of ['owner', 'member', 'member_info', 'co', 'self', 'info'] as CardStage[]) for (const outcome of ['declined', 'adjust', 'expired'] as const) {
    assert.deepEqual(nextStep(tier, stage, outcome), { do: 'cancelled', outcome: stage === 'co' ? `owner_${outcome}` : outcome });
  }
  assert.equal(nextStep('owner_info', 'info', 'approved').do, 'cancelled');
  assert.equal(nextStep('owner_approval', 'self', 'approved').do, 'cancelled', 'Karte der Stufe self gilt nicht für ein Werkzeug mit höherer Stufe');
});
