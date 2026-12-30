#Requires -Version 7.6
# Test von Scan (c), (d) und (e) in scripts/ui_literal_lint.ps1: je Fall eine Wegwerf-Datei, Aufruf mit -ShellFile, -SqlFile bzw. -TsFile,
# erwartete Trefferzahl. (c) Rot muessen feste Woerter in text=/caption= und in Helfer-Argumenten werden (auch englisch,
# auch ueber Variable, printf oder ${x:-Text}); gruen bleiben Katalog-Lookups, Protokoll-Zeilen, Kommentare, Here-Docs.
# (d) Rot: neue deutsche Literale und Nutzertext-Spalten in Init-/V__-SQL; gruen: Schluessel, Codes, Kommentare, COMMENT ON.
# (e) Rot: deutsches Literal in einer Quelle des Dienstes kern; gruen: Katalog-Keys, Kommentare, Text fuers Modell (description), noCard.
# Zuletzt ein ganzer Lauf in einem Wegwerf-Repo: Zu core im Dienst gehoert der Rahmen provisioning/kern/src.
# Aufruf: .\scripts\dev\ui_literal_lint_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = (Resolve-Path (Join-Path $PSScriptRoot '..\ui_literal_lint.ps1')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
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
# Scan (e), Quelle eines Pakets im Dienst kern (-TsFile).
$tsCases = @(
    @{ id = 'ts-senden-und-knopf'; want = 2; ts = @'
await ctx.tg.sendText(chat, 'Ich habe dein Profil gespeichert.', { buttons: [[{ text: "Nicht jetzt", data: 'rem:on:x' }]] });
'@ }
    @{ id = 'ts-vorlage'; want = 1; ts = @'
const line = (n: number) => `${n} Angebote für dich: ${t(`career.jobs.${n}`)}`;
'@ }
    @{ id = 'ts-katalog-und-code'; want = 0; ts = @'
// Die Nachricht kommt aus dem Katalog: 'Hallo und willkommen'
await ctx.tg.sendText(chat, r.text('career.offer.scan'), { html: true }); /* 'nicht jetzt' */
if (!/^https?:\/\//.test(url)) throw new KernError('run', 'bad_url'); // "für später"
'@ }
    @{ id = 'ts-modell-und-begruendung'; want = 0; ts = @'
export default defineActionTool({
  noCard: 'ändert keine Daten',
  description: 'Use this when the user says "bitte nicht mehr fragen" '
    + `or "später" (${HINT}).`,
});
'@ }
    @{ id = 'ts-system-prompt'; want = 0; ts = @'
const TAX_SYSTEM = 'You read a tax letter (Einkommensteuer für das Jahr). '
  + 'Take the row that says bitte überweisen.';
'@ }
    @{ id = 'ts-hinter-system-prompt'; want = 2; ts = @'
const SYSTEM = 'You read a letter.', TITLE = 'Dein Brief ist da';
const NOTE_TEXT = 'Bitte schick den Brief noch einmal.';
'@ }
    @{ id = 'ts-hinter-description'; want = 1; ts = @'
export default { description: 'Offer a job', title: 'Eine neue Stelle für dich' };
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
    foreach ($c in $tsCases) {
        $f = Join-Path $dir "$($c.id).ts"
        [System.IO.File]::WriteAllText($f, ($c.ts -replace "`r`n", "`n") + "`n", $u8)
        $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -TsFile $f
        if ($LASTEXITCODE -ne $c.want) { Fail "$($c.id): erwartet $($c.want) Treffer, war $LASTEXITCODE ($(($out | Select-Object -First 5) -join ' | '))" }
    }
    # Ganzer Lauf in einem Wegwerf-Repo ohne Ablaeufe: Steht core im Dienst, zaehlt auch der Rahmen provisioning/kern/src.
    $box = Join-Path $dir 'repo'
    New-Item -ItemType Directory -Force (Join-Path $box 'scripts/lib'), (Join-Path $box 'provisioning/lib'), (Join-Path $box 'provisioning/kern/src/ingress'), (Join-Path $box 'packages/core') | Out-Null
    Copy-Item $lint (Join-Path $box 'scripts'); Copy-Item (Join-Path $PSScriptRoot '../lib/*.ps1') (Join-Path $box 'scripts/lib')
    Initialize-GitSandbox $box
    [System.IO.File]::WriteAllText((Join-Path $box 'provisioning/kern/src/ingress/x.ts'), "// Deine Rechnung ist da`nexport const a = 'Bitte schick den Brief noch einmal.';`n", $u8)
    foreach ($c in @(@{ rt = 'kern'; want = 'provisioning/kern/src/ingress/x.ts: Bitte schick den Brief noch einmal.' }, @{ rt = 'n8n'; want = '' })) {
        [System.IO.File]::WriteAllText((Join-Path $box 'packages/core/manifest.json'), "{`"name`":`"core`",`"runtime`":`"$($c.rt)`"}", $u8)
        $out = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $box 'scripts/ui_literal_lint.ps1') -Baseline) -join "`n"
        $got = if ($out -match '(?s)\{\s*"_comment".*$') { @(($Matches[0] | ConvertFrom-Json).allow | ForEach-Object { "$($_.where): $($_.literal)" }) -join ' | ' } else { "keine Liste: $out" }
        if ($got -cne $c.want) { Fail "Rahmen, runtime $($c.rt): erwartet '$($c.want)', gefunden '$got'" }
        if (($out -match 'weder Ablaeufe noch Dienst-Quellen') -ne ($c.rt -ceq 'n8n')) { Fail "Rahmen, runtime $($c.rt): Scan tot gemeldet oder nicht: $out" }
    }
} finally { Remove-Item -Recurse -Force $dir }

if ($fails -eq 0) { Write-Host "PASS ui_literal_lint_test ($($cases.Count) Shell-Faelle, $($sqlCases.Count) SQL-Faelle, $($tsCases.Count) TS-Faelle)" -ForegroundColor Green }
else { Write-Host "ui_literal_lint_test: $fails rot" -ForegroundColor Red }
exit $fails
