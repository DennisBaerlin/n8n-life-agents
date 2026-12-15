---
name: build-tests
description: Zusatz zum Weg für Agent-Tests aus echten Fehlern, nur für vom Owner freigegebene Funde oder einen gemeldeten Fehler – Bestand prüfen, neue Fälle ableiten, veraltete mit Grund vorschlagen. Args = die Befunde oder der Fehler.
---

# Zusatz Tests (`/build-tests`)

Kommt zum Weg (`/build-feature`) dazu; Grundregel ist der Schritt `special.tests` in `config/process.json`. Start nur für vom Owner freigegebene Befunde oder einen von ihm gemeldeten Fehler, nicht nach Kalender; das Aufräumen im Quartal macht `/audit-area`. Fehlt der Umfang (Paket, Agent, Tier), frag die Sprint-Leitung, statt alles anzufassen. Konventionen und Testdaten: `tests/CLAUDE.md`, Dateien, Harness und Judge: `docs/reference/tests.md` — die zählen, nicht dein Gedächtnis.

Ziel: Die Agent-Tests prüfen das, was im Alltag tatsächlich schiefgeht. Ein Test, der nichts mehr fangen kann, ist Rauschen; eine Lücke, durch die ein Live-Fehler lief, ist ein Befund.

## 1. Was hier dazukommt

- Rot heißt: den Code reparieren, oder der Fall ist nachweislich veraltet und dein Vorschlag nennt die Begründung.
- **Bezahlte Suiten nur empfehlen.** Der Hook sperrt jeden Shell-Befehl, in dem der Dateiname einer Suite steht, auch `grep`/`cat`: Suite-Dateien nur mit Read/Grep/Glob öffnen und den Dateinamen auch in Commit-Messages, Notizen und Befehlen vermeiden („die Routing-Suite“, „der Bewerter“). Empfehlung mit exaktem Kommando (Tabelle `docs/reference/tests.md`, auch `scripts/llm_suite_advice.ps1`); starten tut sie der Owner oder die Sprint-Leitung.
- **Gratis-Läufe auf GitHub (Charta 14):** Lokal nur `db_test.ps1 -Filter` für die eigenen Dateien und die Commit-Haken. Mock-LLM-Tier und freie Gates laufen auf GitHub, auch einzeln: `.\scripts\dev\workflow_run.ps1 -Workflow free-gates -Ref <branch> -Field suites=<suite>`; den Branch lädt nur die Sprint-Leitung hoch, also den Lauf bei ihr anfordern. Ein lokaler voller Lauf nur auf Owner-Wort.
- Pro Fall muss klar sein, welche Regression er fangen würde.

## 2. Befunde sammeln (nur lesen)

Quellen, in dieser Reihenfolge:

1. Die Befund-Liste aus dem Brief bzw. von der Leitung (z. B. Bericht der Routine `routine-live-findings`, ein privates Dokument im Konto des Owners — nicht ins Repo kopieren, nur lesen und neu erfinden).
2. Privates Backlog .local/BACKLOG.md im Haupt-Checkout (offene Fehler/Fehlrouten), `git log --oneline` des Bereichs seit dem letzten Abgleich (Fix-Commits ohne Test).
3. Lesender Zugriff auf das Live-System nur, wenn die Leitung ihn freigegeben hat (Weg und Rezept: `/routine-live-findings` *Harte Grenzen*): Gespräche, Fehler-Alerts, Ausführungsfehler. Nur lesen, keine Roh-Auszüge in Chat oder Commit.
4. Fehlschläge der Gratis-Gates (CI-Ampel `scripts/check_ci_status.ps1`).

Halte je Befund in einem Satz fest: Nutzer-Äußerung (sinngemäß), erwartetes Verhalten, tatsächliches Verhalten, betroffene Schicht (Routing / Prompt / Tool-Description / DB-Gesetz / Workflow). Erfundene Beispielwerte, nicht der Originaltext des Gesprächs.

## 3. Bestand prüfen

Für jede Datei im Umfang (`tests/agent/<pkg>/*_cases.json`, `tests/agent/cross/*`, `tests/fixtures/fixtures.json`, `tests/mock_llm/scenarios.json`; Zählungen immer per `(Get-Content … | ConvertFrom-Json).Count`, nie hartcodiert in Doku):

| Prüfung | Frage | Konsequenz |
|---|---|---|
| Tool existiert | Gibt es `expected_tool` noch (`packages/<pkg>/build/workflows/tools/<tool>.ps1`)? | Weg oder umbenennen |
| Args aktuell | `expected_tool_args`-Feldnamen = `Build-Trigger`/`$fromAI`-Namen des Tools? | angleichen; dynamische Werte (IDs) nicht asserten |
| Prompt-Pflicht | Verlangt der Fall etwas, das der Prompt/die Tool-Description/das Manifest heute **anders** regelt (Regel umgedreht, Tool entfernt, „Not yet available“-Liste gekürzt)? | Fall oder `expected_behavior` anpassen; Notiz mit Datum |
| Rubric-Qualität | Prüft die Rubric **Output-Substanz** (Antwort nennt Saldo, fragt nach Zinssatz) statt `read_tools`? Der Action-Log ist unvollständig. | umschreiben |
| Fixture-Defekt | `set_*`/`close_*`/`delete_*` als Routing-Golden ohne dauerhafte Entität? | durch DB-Test + E2E ersetzen (`tests/CLAUDE.md` *Golden-Cases*) |
| Self-contained | `create_*` mit **neuen** Namen, sonst fragt der Agent nach (Dedup-Treffer ⟹ FAIL)? | Namen erfinden |
| Mock-Szenario | Hat jeder Golden ein Szenario in `tests/mock_llm/scenarios.json` mit allen Pflicht-`$fromAI`-Feldern? | `mock_lint.ps1` prüft es |
| Quarantäne | `quarantined: true` ohne Grund/Re-Evaluierungs-Trigger? Trigger erfüllt? | Grund nachtragen oder wieder scharf schalten |
| Doppelung | Prüfen zwei Fälle dieselbe Eigenschaft? | einen streichen |
| Zu schwach | Fängt der Fall den dokumentierten Fehler wirklich? Mutations-Gedanke: würde er rot, wenn die Regel fehlte? | schärfen |

**Streichen** schlägst du vor, wenn ein Fall nichts mehr fangen kann, mit Begründung im Bericht; gestrichen wird erst nach Owner-Freigabe (kein stilles Löschen). Unsichere Fälle kommen mit Grund in die Quarantäne statt in die Löschliste.

## 4. Neue Fälle aus echten Fehlern ableiten

- Wähle die billigste Schicht, die den Fehler fängt (Root-`CLAUDE.md` *Testing*): Daten-Korrektheit ⟹ DB-Test `tests/db/<pkg>/test_fn_*.sql` (hart, gratis, bevorzugt); Routing/Prompt ⟹ Golden-Case + Mock-Szenario; Schreib-Schema/Payload ⟹ E2E-Case; mehrere Gesprächsrunden ⟹ `multiturn_cases.json`; Injection/Excessive Agency ⟹ `security_cases.json`.
- Golden: `id` fortlaufend aus dem Bestand ablesen (nicht raten), `name`, `task` (so formuliert, wie ein Laie schreibt, mit der Mehrdeutigkeit des Befunds), `chat_id`, `expected_tool` (oder `null` bei „kein Write“), `expected_behavior` als Rubric, `notes` mit Datum und Befund in einem Satz (erfunden).
- E2E: Ein Fall mit `setup_sql` bekommt ein `precondition_sql`, das den Zustand belegt, den seine Rubrik voraussetzt (Mechanik → `docs/reference/tests.md`); der gratis Mock-Lauf prüft es, bevor der bezahlte Lauf Geld kostet.
- Wurde der Befund durch einen Fix behoben, gehört der Test zum Fix (rot vor grün). Liegt der Fix außerhalb deiner Dateien: Test als `quarantined` mit Trigger „bis Fix X“ ablegen und den Fund melden.
- Die Bewerter-Eichung (`tests/agent/cross/judge_labels.json`, Agreement/Kappa) nur ändern, wenn sich Bewerter-Modell oder Rubric-Stil ändert; eine neue Kalibrierung ist ein bezahlter Lauf ⟹ empfehlen, nicht starten.

## 5. Läufe und Einordnung

- Gratis, selbst fahren: `db_test.ps1 -Filter '*<subject>*'` (bei DB-Tests), `mock_lint.ps1`, `contract_lint`/`doc_lint` (`doc_lint` erzwingt Manifest ⊆ Seed für Fixtures), JSON-Validität (`ConvertFrom-Json`). Den Mock-Tier bei Szenario-Änderung auf GitHub (§1).
- Bezahlt, nur empfehlen (Kommando + Grund + erwartete Kosten-Größe): welche Suite(n), auf welchem Stand, ob `-CasesFile`/`-TargetWorkflow` nötig sind (Tabelle `docs/reference/tests.md`). Sage ehrlich, was ohne den Lauf ungeprüft bleibt (neue Goldens sind bis dahin nicht gegen das echte Modell bestätigt).
- Läuft eine Suite im Owner-Fenster: lies das Ergebnis, trenne Infra-Flake (ERROR, Timeout, Quota — zuerst Modell-Quota prüfen) von inhaltlichem FAIL; ein einzelner Routing-FAIL beweist keine Regression (weiches Gate). Echte Fails ⟹ Ursache in Prompt, Description oder Code beheben, den Fall nur bei nachweislich veralteter Erwartung und mit Begründung ändern.
- **Erst einordnen, dann wiederholen:** Jeder rote Fall wird zuerst über seine Execution gelesen (Aufrufe mit Argumenten, Werkzeug-Ausgaben) und genau einer Klasse zugeordnet: Produktfehler, Prüf-Werkzeug (Bewerter sah etwas nicht, falscher Absender), Fall (Vorbereitung, Näherungsformel, Freitext wörtlich, veraltete Rubrik) oder Streuung. Wiederholt wird erst nach dem Fix der Ursache; dieselbe Lage ergibt dieselbe Antwort, und jede Runde zahlt ihren Kaltstart. Rubrik-Änderungen, die den Maßstab verschieben, sind Owner-Fragen.
- Commit `test(<pkg>): …`. Mocks nach dem Lauf deaktivieren.

## 6. Bericht

In den Abschnitt Offen zusätzlich: Tabelle der Befunde (Einzeiler) mit der gewählten Schicht und dem Fall bzw. Test; gestrichene, umgeschriebene und quarantänisierte Fälle mit Grund; empfohlene bezahlte Suiten mit Kommando; Fixes, die der Befund verlangt und die nicht in diesem Paket liegen.
