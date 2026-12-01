#Requires -Version 7.6
# owner_fact_lint.ps1 -- Regeln fuer typische Fundorte von Lebensumstaenden des Betreibers im Repo (hartes Gate,
# Ergaenzung zu privacy_lint.ps1, das nur feste Werte kennt):
#   (P) Prompt-Dateien (Contexts, Manifeste, Build-Defs, Seeds): keine Saetze ueber die Lage des Betreibers. Fakten ueber Personen
#       stehen zur Laufzeit in der Datenbank (Onboarding, Profil), Prompts sind Code und oeffentlich.
#   (M) Ueberall: keine Herkunftsmarken, die einen Sachverhalt als echt ausweisen. Ein Befund beschreibt die Eigenschaft, nicht
#       die Person, Bank oder Summe.
#   (B) Ueberall: kein "Live-Befund" zusammen mit einem Geldbetrag auf derselben Zeile oder, bei Kommentaren, auf der Folgezeile.
#   (N) Testnotizen ("notes" in tests/**/*.json): kein "live" in jeder Form, auch nicht als Ersatzwort "im Betrieb". Eine Notiz nennt die gepruefte Eigenschaft; der Betrieb
#       als Anlass verband Testfaelle mit Ereignissen beim Betreiber (Regel tests/CLAUDE.md *Testdaten nur erfunden*).
#   (D) Ueberall: kein Live-Wort ("live", "Live-...", "Befund", "echtes Gespraech") bis 40 Zeichen vor oder nach einem Datum
#       (2026-01-31, 31.01.2026, 31.01.). Das Datum macht aus der Eigenschaft ein Ereignis beim Betreiber; den Zeitpunkt kennt git.
#       Ausgenommen zusaetzlich comment_lint.ps1 und sein Test: ihre Proben sind genau solche Zeilen.
# Die Muster bleiben grob: Sie finden typische Formulierungen, keine Umschreibungen; die pruefen /privacy-review und der Owner.
# Ausgenommen: generierte Dateien (ihre Quellen werden geprueft), angewandte V__-Migrationen (Pruefsummen-Schutz), diese Datei
# und scripts/dev/privacy_lint_test.ps1. Selbst-Asserts vorab: jede Regel trifft ihre Probe und keinen Fachbegriff, keine
# Version und kein Datum.
# Ausgaben nennen nur Datei:Zeile und die Regel (nie den Fund). Nutzt `git grep`, prueft also nur getrackte Dateien.
# Aufruf: .\scripts\owner_fact_lint.ps1
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Substrat.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$promptRegex = "the owner'?s situation|owner facts|the owner (dislikes|lives|works)"
$markerRegex = '\b(Owner-(Befund|Fund|Vorfall|Import|Lauf)|Owner-Fall\b|Prod-(Entit[a-z]*|Loan|Holding|Fixture|Stand|Immobilie)|Live-Instanz)'
$amountRegex = '(Live-?[Bb]efund|Live-?[Ff]all).*([0-9],[0-9]{2}\b|[0-9]\.[0-9]{2} ?(EUR|€)|-[0-9]+\.[0-9]{2}\b)'
$foundRegex = '(Live-?[Bb]efund|Live-?[Ff]all)'
$commentRegex = '^\s*(--|#|//)'
# Nur innerhalb des Notiz-Texts (bis zum schliessenden, nicht maskierten Anfuehrungszeichen); einzeilige Faelle tragen weitere Felder dahinter.
$notesRegex = '"notes"\s*:\s*"([^"\\]|\\.)*\b(live|im Betrieb\b)'
# Folgezeile: auch ganze Euro ("um 700"); ein Datum wie 31.12.-31.03. ist kein Betrag
$nextAmountRegex = '([0-9],[0-9]{2}\b|[0-9]\.[0-9]{2} ?(EUR|€)|-[0-9]+\.[0-9]{2}\b(?!\.)|\bum [0-9]{2,}\b|\b[0-9]{2,} ?(EUR|€|Euro)\b)'
# Gross-/Kleinschreibung zaehlt: "Live @(" (Funktionsname) und "OFFENER_BEFUND" sind keine Live-Woerter.
$liveWordRegex = '(\blive\b|\bLive-|\bBefund\b|\becht(e|es|en) Gespr(ä|ae)ch)'
# Datum mit Jahr, oder Tag.Monat. ohne folgende Ziffer (sonst waere jede Version 2.44.4 ein Datum)
$dateRegex = '(\b20[0-9]{2}-[01][0-9]-[0-3][0-9]\b|\b[0-3]?[0-9]\.[01]?[0-9]\.((20)?[0-9]{2}\b|[^0-9]|$))'
$datedRegex = "$liveWordRegex.{0,40}$dateRegex|$dateRegex.{0,40}$liveWordRegex"
$promptPaths = @('packages/*/contexts/*', 'packages/*/manifest.json', 'packages/*/build/*', 'packages/*/seed/*')
# glob: ohne dieses Merkmal passt * auch ueber / und nimmt die Quellen unter packages/*/build/workflows/ mit heraus
$generated = @(':(exclude,glob)packages/*/workflows/**', ':(exclude)docs/site/public/*', ':(exclude)docs/fn_catalog.md',
    ':(exclude,glob)packages/*/db/migrations/V*__*', ':(exclude)scripts/owner_fact_lint.ps1', ':(exclude)scripts/dev/privacy_lint_test.ps1')

# Selbst-Asserts: stirbt die Erkennung still, bricht der Lint. Die Proben sind zusammengesetzt, damit diese Datei selbst nicht trifft.
if (('the owner' + ' dislikes meetings') -notmatch $promptRegex) { Fail 'Selbst-Assert: Prompt-Regel defekt' }
if (('Owner-' + 'Befund 2026') -cnotmatch $markerRegex) { Fail 'Selbst-Assert: Marken-Regel defekt' }
if (('Owner-' + 'Fallback') -cmatch $markerRegex) { Fail 'Selbst-Assert: Marken-Regel trifft einen Fachbegriff' }
if (('Live-' + 'Befund: -1.23 raus') -cnotmatch $amountRegex) { Fail 'Selbst-Assert: Betrags-Regel defekt' }
if (('Live-' + 'Befund 2026-10-24 n8n 2.44.4') -cmatch $amountRegex) { Fail 'Selbst-Assert: Betrags-Regel trifft eine Version' }
if ('-- blaehte die Summe um 123 auf' -notmatch $nextAmountRegex) { Fail 'Selbst-Assert: Folgezeilen-Regel defekt' }
if ('-- erste Periode 24.10.-31.12., dann 31.12.-31.03.' -match $nextAmountRegex) { Fail 'Selbst-Assert: Folgezeilen-Regel trifft ein Datum' }
if (('"notes": "wie ' + 'Live-System"') -notmatch $notesRegex) { Fail 'Selbst-Assert: Notiz-Regel defekt' }
if (('"notes": "Vorzustand wie ' + 'im Betrieb"') -notmatch $notesRegex) { Fail 'Selbst-Assert: Notiz-Regel uebersieht das Ersatzwort' }
if ('"notes": "Betriebsrente als Text"' -match $notesRegex) { Fail 'Selbst-Assert: Notiz-Regel trifft einen Fachbegriff' }
if ('"notes": "deliver alive Oliver"' -match $notesRegex) { Fail 'Selbst-Assert: Notiz-Regel trifft ein Wortinneres' }
if (('{"notes": "Rundungsfall", "task": "Ist das ' + 'live?"}') -match $notesRegex) { Fail 'Selbst-Assert: Notiz-Regel liest ueber die Notiz hinaus' }
if (('"notes": "sagt \"wie ' + 'live\" dazu"') -notmatch $notesRegex) { Fail 'Selbst-Assert: Notiz-Regel endet an maskiertem Anfuehrungszeichen' }
if (('Be' + 'fund 2026-01-02: Rate fehlte') -cnotmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel defekt (ISO)' }
if (('am 02.01. ' + 'live gesehen') -cnotmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel defekt (Tag.Monat.)' }
if (('echtes ' + 'Gespräch vom 02.01.2026') -cnotmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel defekt (Gespraech)' }
if (('Live-' + 'Befund, n8n 2.44.4') -cmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel trifft eine Version' }
if (('Be' + 'fund (Eigenschaft): Stichtag 2026-01-02') -cnotmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel uebersieht ein Datum mit Abstand' }
if ('Live @(ToolUse 2026-01-02T10:00:00Z)' -cmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel trifft einen Funktionsnamen' }
if (('alive ' + '2026-01-02') -cmatch $datedRegex) { Fail 'Selbst-Assert: Datums-Regel trifft ein Wortinneres' }

function Invoke-Rule([string]$Label, [string[]]$GrepArgs) {
    $out = & git -C $RepoRoot (@('grep', '-n', '-I', '-E') + $GrepArgs)
    if ($LASTEXITCODE -gt 1) { Fail "git grep fehlgeschlagen (Exit $LASTEXITCODE): $Label"; return }
    foreach ($h in @($out | Where-Object { $_ })) {
        if ($h -match '^(.*?):(\d+):') { Fail "${Label}: $($Matches[1]):$($Matches[2])" }
    }
}
Invoke-Rule 'Satz ueber den Betreiber in einem Prompt' (@('-i', $promptRegex, '--') + $promptPaths + $generated)
Invoke-Rule 'Herkunftsmarke' (@($markerRegex, '--', '.') + $generated)
Invoke-Rule 'Live-Befund mit Betrag' (@($amountRegex, '--', '.') + $generated)
# Muster als Datei (-f): PS 5.1 reicht Argumente mit Anfuehrungszeichen verstuemmelt an git weiter, die Regel waere dort stumm.
$patternFile = [System.IO.Path]::GetTempFileName()
try {
    [System.IO.File]::WriteAllText($patternFile, $notesRegex + "`n", [System.Text.UTF8Encoding]::new($false))
    Invoke-Rule 'Testnotiz nennt den Betrieb (live)' (@('-i', '-f', $patternFile, '--', ':(glob)tests/**/*.json'))
    [System.IO.File]::WriteAllText($patternFile, $datedRegex + "`n", [System.Text.UTF8Encoding]::new($false))
    Invoke-Rule 'Live-Wort mit Datum' (@('-f', $patternFile, '--', '.') + $generated + @(':(exclude)scripts/comment_lint.ps1', ':(exclude)scripts/dev/comment_lint_test.ps1'))
} finally { Remove-Item -LiteralPath $patternFile -Force -ErrorAction SilentlyContinue }
# Regel (B), Folgezeile: Betrag steht eine Zeile unter dem Befund-Kommentar. git grep -A1 trennt Kontextzeilen mit "-".
$ctx = & git -C $RepoRoot (@('grep', '-n', '-I', '-E', '-A1', $foundRegex, '--', '.') + $generated)
if ($LASTEXITCODE -gt 1) { Fail "git grep fehlgeschlagen (Exit $LASTEXITCODE): Live-Befund mit Betrag (Folgezeile)" }
$hitPath = $null; $hitLine = 0
foreach ($c in @($ctx | Where-Object { $_ })) {
    # zuerst die Kontextzeile: ihr Text darf selbst wie ein Treffer aussehen
    if ($hitPath -and $c.StartsWith("$hitPath-$($hitLine + 1)-", [StringComparison]::Ordinal)) {
        $body = $c.Substring("$hitPath-$($hitLine + 1)-".Length)
        if ($body -match $commentRegex -and $body -match $nextAmountRegex) { Fail "Live-Befund mit Betrag auf der Folgezeile: ${hitPath}:$($hitLine + 1)" }
    } elseif ($c -match '^(.*?):(\d+):') {
        $hitPath = $Matches[1]; $hitLine = [int]$Matches[2]
    }
}

if ($fails -eq 0) { Write-Host 'owner_fact_lint: OK' -ForegroundColor Green }
exit $fails
