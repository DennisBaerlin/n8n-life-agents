#Requires -Version 7.6
# Test von Scan (c), (d) und (e) in scripts/ui_literal_lint.ps1: je Fall eine Wegwerf-Datei, Aufruf mit -ShellFile, -SqlFile bzw. -SinkFile,
# erwartete Trefferzahl. (c) Rot muessen feste Woerter in text=/caption= und in Helfer-Argumenten werden (auch englisch,
# auch ueber Variable, printf oder ${x:-Text}); gruen bleiben Katalog-Lookups, Protokoll-Zeilen, Kommentare, Here-Docs.
# (d) Rot: neue deutsche Literale und Nutzertext-Spalten in Init-/V__-SQL; gruen: Schluessel, Codes, Kommentare, COMMENT ON.
# (e) Rot: feste Texte (jede Sprache) und Katalog-Texte, die in einen Namen oder Buchungstext fliessen; gruen: Arten, Nutzer-Werte.
# Aufruf: .\scripts\dev\ui_literal_lint_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = (Resolve-Path (Join-Path $PSScriptRoot '..\ui_literal_lint.ps1')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$notify = @'
notify_owner_telegram() {
  tg_api_curl "$token" sendMessage -fsS -o /dev/null \
    --data-urlencode "chat_id=${chat}" --data-urlencode "text=$1" >/dev/null 2>&1
}
'@
$cases = @(
    @{ id = 'caption-literal'; want = 1; sh = @'
send() {
  local cap; cap="n8n-life-agents Off-Site-Backup $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  curl -fsS -K "$cfg" -F "chat_id=${chat}" -F "document=@${file}" -F "caption=${cap}"
}
'@ }
    @{ id = 'caption-katalog'; want = 0; sh = @'
send() {
  local cap; cap="$(backup_text offsite.caption date "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
  curl -fsS -K "$cfg" -F "chat_id=${chat}" -F "caption=${cap}"
}
'@ }
    @{ id = 'helfer-literal'; want = 1; sh = $notify + @'
done_msg() { notify_owner_telegram "Rückweg fertig: dein System läuft wieder auf ${rel}." || true; }
'@ }
    @{ id = 'helfer-pkg-text'; want = 0; sh = $notify + @'
done_msg() { notify_owner_telegram "$(pkg_text core update.rollback_done)" || true; }
'@ }
    @{ id = 'helfer-englisch'; want = 1; sh = $notify + @'
hold() { notify_owner_telegram "Update on hold: ${labels}"; }
'@ }
    @{ id = 'helfer-ueber-local'; want = 1; sh = @'
_send() {
  local text="$1" token chat
  tg_api_curl "$token" sendMessage --data-urlencode "chat_id=${chat}" --data-urlencode "text=${text}"
}
card() { _send "Neue Version bereit" "[]"; }
'@ }
    @{ id = 'printf-im-wert'; want = 1; sh = @'
x() { resp="$(_up_api "$t" sendMessage --data-urlencode "text=$(printf 'Schritt %s von %s' "$a" "$b")")"; }
'@ }
    @{ id = 'default-text'; want = 1; sh = @'
x() { curl --data-urlencode "text=${STEP_TEXT:-Installation läuft}"; }
'@ }
    @{ id = 'db-text-per-jq'; want = 0; sh = @'
_ur_send() {
  local text="$1"
  tg_api_curl "$token" sendMessage --data-urlencode "chat_id=${chat}" --data-urlencode "text=${text}"
}
x() { _ur_send "$(jq -r '.text // empty' <<<"$out")" "$(jq -c '.keyboard // []' <<<"$out")"; }
'@ }
    @{ id = 'protokoll-zeilen'; want = 0; sh = $notify + @'
x() {
  log "Off-Site-Kopie an Telegram-Owner-Chat gesendet (${size} Byte)."
  warn "Off-Site-Versand (Telegram sendDocument) fehlgeschlagen -> Backup liegt lokal: $file"
  ok "Fertig."
  notify_owner_telegram "$txt" || return 0
}
'@ }
    @{ id = 'kommentar-heredoc'; want = 0; sh = @'
# Beispiel: curl -F "caption=Hallo Welt"
x() {
  cat <<'EOF'
curl --data-urlencode "text=Hallo aus dem Here-Doc"
EOF
}
'@ }
)
# Scan (d), ganze SQL-Datei (-SqlFile): neue feste Texte in Init-/V__-Dateien.
$sqlCases = @(
    @{ id = 'seed-deutsch'; want = 1; sql = @'
INSERT INTO estate.t (template_key, title) VALUES ('a', 'Bestatter beauftragen und Wünsche klären');
'@ }
    @{ id = 'seed-spalte-ohne-signatur'; want = 2; sql = @'
INSERT INTO estate.t (template_key, phase, title, detail) VALUES
    ('a', 'immediate', 'Sterbefallanzeige beim Standesamt', NULL),
    ('b', 'later', 'Call the notary', 'death');
'@ }
    @{ id = 'insert-select'; want = 2; sql = @'
INSERT INTO s (pkg, label) SELECT 'finance', 'Call the bank' WHERE NOT EXISTS (SELECT 1 FROM s WHERE label = 'other text');
INSERT INTO s (key, title) SELECT v.k, v.n FROM (VALUES ('c', 'Ask the notary')) AS v(k, n);
'@ }
    @{ id = 'schluessel-und-codes'; want = 0; sql = @'
INSERT INTO estate.t (template_key, title) VALUES ('death_certificate', 'estate.task.death_certificate');
SELECT 'unknown action', 'immediate';
'@ }
    @{ id = 'mehrzeilig'; want = 1; sql = @'
UPDATE t SET note = 'Please check:
bitte prüfen';
'@ }
    @{ id = 'kommentare'; want = 0; sql = @'
-- Hinweis: die Tabelle der Aufgaben
/* und noch ein Block für später */
COMMENT ON COLUMN t.a IS 'Die Frist, gerechnet für den Fall';
'@ }
    @{ id = 'fn-rumpf-und-dollar-text'; want = 2; sql = @'
CREATE FUNCTION f() RETURNS void AS $$
BEGIN
    -- der Kommentar im Rumpf
    RAISE EXCEPTION 'nicht erlaubt';
END
$$ LANGUAGE plpgsql;
INSERT INTO c (content) VALUES ($ctx$Ein Text für alle Personen$ctx$);
'@ }
)
# Scan (e), Zeilen-Senken (-SinkFile): ein Literal mit Buchstaben in Ergebnis-Position eines Namens oder Buchungstexts ist rot,
# in jeder Sprache und ohne Umlaut. Jede Probe bringt die Stub-fns mit, ueber die der Text in die Senke fliesst.
$stubAdd = @'
CREATE OR REPLACE FUNCTION finance.fn_add_recurring_payment(p_account int, p_amount numeric, p_name text) RETURNS int AS $$
BEGIN
    INSERT INTO finance.recurring_payments (account_id, amount, name) VALUES (p_account, p_amount, p_name);
    RETURN 1;
END $$ LANGUAGE plpgsql;
'@
$stubJson = @'
CREATE OR REPLACE FUNCTION finance.fn_book_x(p jsonb) RETURNS jsonb AS $$
BEGIN
    INSERT INTO finance.transactions (account_id, description) VALUES ((p->>'account_id')::int, p->>'description');
    RETURN '{}';
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION finance.fn_create_account(p jsonb) RETURNS jsonb AS $$
BEGIN
    INSERT INTO finance.accounts (name, account_type) VALUES (NULLIF(btrim(p->>'name'), ''), (p->>'account_type')::text);
    RETURN '{}';
END $$ LANGUAGE plpgsql;
'@
$sinkCases = @(
    @{ id = 'parameter-benannt'; want = 1; sql = $stubAdd + @'
CREATE OR REPLACE FUNCTION finance.fn_create_loan(p jsonb) RETURNS void AS $$
BEGIN
    PERFORM finance.fn_add_recurring_payment(p_account => 1, p_amount => -5, p_name => left('Kreditrate ' || (p->>'name'), 100));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'parameter-positional'; want = 1; sql = $stubAdd + @'
CREATE OR REPLACE FUNCTION finance.fn_create_plan(p jsonb) RETURNS void AS $$
BEGIN
    PERFORM finance.fn_add_recurring_payment(1, -5, 'Sparplan ' || (p->>'name'));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'parameter-ueber-zwei-fns'; want = 1; sql = $stubAdd + @'
CREATE OR REPLACE FUNCTION finance.fn_mid(p_label text) RETURNS void AS $$
BEGIN
    PERFORM finance.fn_add_recurring_payment(1, -5, p_label);
END $$ LANGUAGE plpgsql;
CREATE OR REPLACE FUNCTION finance.fn_top(p jsonb) RETURNS void AS $$
BEGIN
    PERFORM finance.fn_mid('Tilgung ' || (p->>'name'));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'katalog-text-eingefroren'; want = 1; sql = $stubAdd + @'
CREATE OR REPLACE FUNCTION finance.fn_fee(p jsonb) RETURNS void AS $$
BEGIN
    PERFORM finance.fn_add_recurring_payment(1, -5,
        left(core.fn_owner_ui_text('finance.recurring_name.account_fee', jsonb_build_object('name', p->>'name')), 100));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'insert-values-ohne-umlaut'; want = 1; sql = @'
INSERT INTO finance.transactions (account_id, amount, description) VALUES (1, -480, 'Gartenzaun Anzahlung');
'@ }
    @{ id = 'insert-select'; want = 1; sql = @'
INSERT INTO finance.transactions (account_id, description) SELECT a.id, 'Zins ' || a.name FROM finance.accounts a;
'@ }
    @{ id = 'on-conflict-update'; want = 1; sql = @'
INSERT INTO finance.accounts (id, name) VALUES (1, NULL) ON CONFLICT (id) DO UPDATE SET name = 'Abtrag ' || excluded.id;
'@ }
    @{ id = 'variablen'; want = 2; sql = @'
CREATE OR REPLACE FUNCTION finance.fn_v(p jsonb) RETURNS void AS $$
DECLARE
    v_desc text;
    v_d2   text;
BEGIN
    v_desc := 'Zinsgutschrift ' || (p->>'period');
    SELECT 'Kauf ' || h.symbol INTO v_d2 FROM finance.depot_holdings h WHERE h.id = 1;
    INSERT INTO finance.transactions (account_id, description) VALUES (1, v_desc);
    INSERT INTO finance.transactions (account_id, description) VALUES (1, v_d2);
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'update-set'; want = 1; sql = @'
UPDATE finance.recurring_payments rp SET name = 'Abtrag ' || l.name, amount = 1 FROM finance.loans l WHERE l.recurring_payment_id = rp.id;
'@ }
    @{ id = 'konto-und-sparziel-direkt'; want = 2; sql = @'
INSERT INTO finance.accounts (name, account_type) VALUES ('Kredit Glasdach', 'loan');
INSERT INTO finance.savings_goals (name, kind) VALUES ('Notreserve', 'emergency_reserve');
'@ }
    @{ id = 'schluessel-senke'; want = 1; sql = $stubJson + @'
CREATE OR REPLACE FUNCTION finance.fn_apply(p jsonb) RETURNS void AS $$
BEGIN
    PERFORM finance.fn_book_x(jsonb_build_object('account_id', 1, 'description', 'Zinsen laut Auszug', 'kind', 'interest'));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'schluessel-ueber-variable'; want = 1; sql = $stubJson + @'
CREATE OR REPLACE FUNCTION finance.fn_apply2(p jsonb) RETURNS void AS $$
DECLARE v_pay jsonb;
BEGIN
    v_pay := jsonb_build_object('account_id', 1, 'description', 'Abtrag ' || (p->>'name'));
    PERFORM finance.fn_book_x(v_pay);
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'karten-vorschlag'; want = 1; sql = $stubJson + @'
CREATE OR REPLACE FUNCTION finance.fn_setup(p jsonb) RETURNS jsonb AS $$
BEGIN
    RETURN jsonb_build_object('card', jsonb_build_object('tool', 'tool_create_account', 'params',
        jsonb_build_object('name', (p->>'bank') || ' Wertpapiere', 'account_type', 'stocks_depot')));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'coalesce-ersatztext'; want = 1; sql = @'
CREATE OR REPLACE FUNCTION finance.fn_c(p jsonb) RETURNS void AS $$
BEGIN
    INSERT INTO finance.transactions (account_id, description) VALUES (1, COALESCE(NULLIF(p->>'description', ''), 'Ausgabe'));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'format-text'; want = 1; sql = @'
CREATE OR REPLACE FUNCTION finance.fn_f(p jsonb) RETURNS void AS $$
BEGIN
    INSERT INTO finance.transactions (account_id, description) VALUES (1, format('Kreditrate %s', p->>'name'));
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'englisch-und-klein'; want = 2; sql = @'
INSERT INTO finance.transactions (account_id, description) VALUES (1, 'Loan installment');
INSERT INTO finance.recurring_payments (account_id, name) VALUES (1, 'abtrag');
'@ }
    @{ id = 'case-ergebnis'; want = 1; sql = @'
CREATE OR REPLACE FUNCTION finance.fn_k(p jsonb) RETURNS void AS $$
BEGIN
    INSERT INTO finance.transactions (account_id, description)
    VALUES (1, CASE WHEN p->>'kind' = 'sell' THEN 'Verkauf ' || (p->>'name') ELSE p->>'name' END);
END $$ LANGUAGE plpgsql;
'@ }
    @{ id = 'workflow-payload'; want = 1; sql = $stubJson; wf = @'
{ "name": "agent.finance.tool_book_x", "nodes": [ { "name": "Book", "type": "n8n-nodes-base.postgres", "parameters": {
  "operation": "executeQuery", "query": "=SELECT finance.fn_book_x($1::jsonb) AS r;",
  "options": { "queryReplacement": "={{ JSON.stringify({ account_id: $('Start').item.json.id, description: \"Dividende \" + ($('Start').item.json.isin ? $('Start').item.json.isin : $('Start').item.json.symbol), note: \"egal\" }) }}" } } } ] }
'@ }
    @{ id = 'gruen-werte-und-steuerung'; want = 0; sql = $stubJson + @'
CREATE OR REPLACE FUNCTION finance.fn_g(p jsonb) RETURNS void AS $$
DECLARE v_dir text := 'outflow';
BEGIN
    -- Kreditrate im Kommentar zaehlt nicht
    INSERT INTO finance.transactions (account_id, description, label_kind, category) VALUES (1, NULL, 'loan_installment', 'other');
    INSERT INTO finance.transactions (account_id, description) VALUES (1, NULLIF(btrim(p->>'description'), ''));
    INSERT INTO finance.transactions (account_id, description) VALUES (1, CASE v_dir WHEN 'outflow' THEN p->>'purpose' END);
    INSERT INTO finance.transactions (account_id, description) VALUES (1, to_char(now(), 'DD.MM.YYYY'));
    INSERT INTO finance.transactions (account_id, description) VALUES (1, format('%s / %s', p->>'a', p->>'b'));
    INSERT INTO finance.transactions (account_id, description) VALUES (1, '');
    PERFORM core.fn_ui_tpl('finance.tx_label.loan_installment', jsonb_build_object('name', p->>'name'));
    PERFORM finance.fn_book_x(jsonb_build_object('account_id', 1, 'description', p->>'description', 'kind', 'Kauf'));
    IF p->>'x' = 'Abtrag' THEN RAISE EXCEPTION 'nicht erlaubt'; END IF;
END $$ LANGUAGE plpgsql;
COMMENT ON COLUMN finance.transactions.description IS 'Buchungstext, z. B. Kreditrate';
'@ }
)
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('ull_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    foreach ($c in $cases) {
        $f = Join-Path $dir "$($c.id).sh"
        [System.IO.File]::WriteAllText($f, ($c.sh -replace "`r`n", "`n") + "`n", $u8)
        $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -ShellFile $f
        if ($LASTEXITCODE -ne $c.want) { Fail "$($c.id): erwartet $($c.want) Treffer, war $LASTEXITCODE ($($out -join ' | '))" }
    }
    foreach ($c in $sqlCases) {
        $f = Join-Path $dir "$($c.id).sql"
        [System.IO.File]::WriteAllText($f, ($c.sql -replace "`r`n", "`n") + "`n", $u8)
        $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -SqlFile $f
        if ($LASTEXITCODE -ne $c.want) { Fail "$($c.id): erwartet $($c.want) Treffer, war $LASTEXITCODE ($($out -join ' | '))" }
    }
    foreach ($c in $sinkCases) {
        $files = @(Join-Path $dir "sink-$($c.id).sql")
        [System.IO.File]::WriteAllText($files[0], ($c.sql -replace "`r`n", "`n") + "`n", $u8)
        if ($c.wf) { $files += Join-Path $dir "sink-$($c.id).json"; [System.IO.File]::WriteAllText($files[1], $c.wf, $u8) }
        $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -SinkFile ($files -join ',')
        if ($LASTEXITCODE -ne $c.want) { Fail "$($c.id): erwartet $($c.want) Treffer, war $LASTEXITCODE ($($out -join ' | '))" }
    }
} finally { Remove-Item -Recurse -Force $dir }

if ($fails -eq 0) { Write-Host "PASS ui_literal_lint_test ($($cases.Count) Shell-Faelle, $($sqlCases.Count) SQL-Faelle, $($sinkCases.Count) Senken-Faelle)" -ForegroundColor Green }
else { Write-Host "ui_literal_lint_test: $fails rot" -ForegroundColor Red }
exit $fails
