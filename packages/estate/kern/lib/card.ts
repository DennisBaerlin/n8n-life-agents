// Zeilen der Karten dieses Pakets. optional = die Zeile entfällt ohne Wert; sonst steht dort der Leer-Strich.
import type { CardLine } from '../../../../provisioning/kern/src/types.ts';

type Text = string | null | undefined;
export type EnumGroup =
  | 'estate.enum.asset_type' | 'estate.enum.burial_type' | 'estate.enum.case_flag' | 'estate.enum.case_flag_open' | 'estate.enum.case_phase' | 'estate.enum.case_type'
  | 'estate.enum.contact_role' | 'estate.enum.contract_action' | 'estate.enum.contract_category' | 'estate.enum.digital_action'
  | 'estate.enum.digital_category' | 'estate.enum.doc_form' | 'estate.enum.doc_status' | 'estate.enum.doc_type'
  | 'estate.enum.health_insurance_type' | 'estate.enum.legacy_status' | 'estate.enum.state' | 'estate.enum.storage_kind' | 'estate.enum.task_status';

export const textLine = (label: string, value: Text, optional = false): CardLine => ({ label, kind: 'text', value, omit_empty: optional });
export const enumLine = (label: string, group: EnumGroup, value: Text, optional = false): CardLine => ({ label, kind: 'enum', enum: group, value, omit_empty: optional });
// Ein Enum-Wert innerhalb einer Liste oder eines Satzes.
export const enumValue = (group: EnumGroup, value: string) => ({ kind: 'enum', value, enum: group });
// Ohne Person gehört der Eintrag dem Haushalt; household = Schlüssel für diesen Text.
export const personLine = (label: string, name: Text, household: string): CardLine =>
  (name ? { label, kind: 'text', value: name } : { label, kind: 'key', value: household });

export const isYes = (v: Text): boolean => ['true', 'yes', '1', 'ja'].includes((v ?? '').toLowerCase());
export const boolLine = (label: string, v: Text): CardLine => ({ label, kind: 'bool', value: v ? isYes(v) : null, omit_empty: true });
