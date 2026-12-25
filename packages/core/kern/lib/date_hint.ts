// Datums-Angaben eines Feldes fürs Modell, wörtlich Get-DateParamHint (scripts/build/lib/build_helpers.ps1). Aufgelöst werden sie in der
// Datenbank (core.fn_resolve_date).
export const DATE_HINT = 'YYYY-MM-DD or relative to today exactly as: today, yesterday, tomorrow, in 2 weeks, -3 days, 2 months ago, next friday, last monday (counts as digits: in 1 week, not in a week) - never compute a date yourself';
