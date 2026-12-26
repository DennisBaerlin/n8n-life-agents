// Datums-Angaben eines Feldes fürs Modell, wörtlich Get-DateParamHint (scripts/build/lib/build_helpers.ps1): ohne Schalter, -Forward,
// -Payday. Aufgelöst werden sie in der Datenbank, DATE_HINT von core.fn_resolve_date, die beiden anderen von core.fn_resolve_future_date.
const hint = (more = ''): string => `YYYY-MM-DD or relative to today exactly as: today, yesterday, tomorrow, in 2 weeks, -3 days, 2 months ago, next friday, last monday${more} (counts as digits: in 1 week, not in a week) - never compute a date yourself`;
export const DATE_HINT = hint();
export const DATE_HINT_FORWARD = hint(', end of the month, start of next february, end of next february');
export const DATE_HINT_PAYDAY = `today when the user names only the payday of a MONTHLY payment (never ask from when); any other rhythm (quarterly, yearly, every N months): ask when the next one is due if the user has not said it; otherwise the date the user names; a payday always goes into schedule_day_of_month too, a month end as -1; ${DATE_HINT_FORWARD}`;
