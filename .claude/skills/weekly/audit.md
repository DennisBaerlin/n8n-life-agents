# Einen Bereich gründlich prüfen

Prüft den Bestand gegen die geschriebenen Gesetze des Repos, nicht eine einzelne Änderung. Monatlich ein Bereich (`/weekly`), mehr nur auf Wunsch des Owners; ändert nichts (Ausnahmen: die Fehler-Probe unter *Testfälle* und die Probe *Andere Reihenfolge*, nur im Wegwerf-Arbeitsordner und eigenen Test-Container).

1. Bereich wählen und dem Owner sagen, wie viele Unteragenten laufen.
2. Je Bereich ein `Explore` mit der Prüfliste unten: nur lesen, jeder Fund mit Datei:Zeile und verletztem Gesetz, ohne Beleg kein Fund. Dateien bezahlter Suiten nur mit Read, Grep und Glob öffnen, eine Sperre stoppt ihren Namen in Shell-Befehlen.
3. Die schwersten Funde selbst nachprüfen. Bericht als privates Artefakt; was der Owner freigibt, wird ein Wunsch (`/clarify`).

## Prüflisten

**DB-Funktionen** (`packages/*/db/`, Gesetze `.claude/rules/sql.md`, `packages/CLAUDE.md`)
- Jede Write-`fn` kapselt alle Writes eines Tools in einer Transaktion; nutzerkorrigierbare Fehler als `{ok:false, reason}` ohne `RAISE`; Erfolg liefert nur Handles, Post-State, DB-berechnete Größen (*Post-State-Vertrag*).
- Integrität als Constraint/Trigger zuerst; Multi-Row-Invarianten nicht über Gate-Trigger (MVCC); `NULLS NOT DISTINCT` bei Partial-UNIQUEs mit NULL.
- `SECURITY DEFINER`: `search_path` gepinnt, voll-qualifizierte Namen, kein dynamisches SQL, `REVOKE … FROM public` und gezielte `GRANT`s; Rollen ohne Zugriff auf fremde Schemas.
- Das LLM rechnet nicht: keine abgeleiteten Größen als Tool-Input; Datums-Keys über `core.fn_resolve_input_dates`.
- Zu jeder `fn_*` und jeder Invariante ein Test in `tests/db/<pkg>/`; `docs/fn_catalog.md` ist generiert, nicht von Hand geändert.
- Zustand gegen Vorschau: Jede `fn`, die eine Quelle von Datum, Frist oder Betrag ändert, wird in einem `test_prop_*` aufgerufen, der den gespeicherten Zustand mit der abgeleiteten Vorschau vergleicht. Funktion für Funktion zu lesen findet diese Fehlerart nicht. Fehlt so ein Test oder steht die `fn` nur auf der Ausnahmeliste von `prop_test_lint`, ist das ein Fund.
- Andere Reihenfolge (probiert die Session selbst, nicht der `Explore`): Storno, Nachtrag mit älterem Datum, Pause, Abgleich vor und nach jeder Buchung. Stimmt der Stand danach mit einem von Hand gerechneten Fall überein?
- Jeder Weg, zu dem eine Ablehnung rät, führt ans Ziel; über mehrere Ablehnungen hinweg verfolgen.
- Migrations-Modell: eine Function je `R__`-Datei, Init und `R__` synchron.

**Workflows** (`packages/*/build/workflows/`, Gesetze `packages/CLAUDE.md` *Workflow-Bau*, *Build-Gotchas*)
- Überblicks-Sticky je Workflow, Sticky an nicht-offensichtlichen Stellen, deutsch, gegen den heutigen Graphen gelesen.
- `settings.errorWorkflow` gesetzt (außer Test-Harness und der Notify selbst); `maxIterations` an jedem Agent-Node; Depth-Gate am Agent-Eingang.
- Jeder persistente Write über HITL-Karte oder Vorschlags-Knopf (`.claude/rules/agents.md` *Schreibzugriffe*); Karte als Struktur, Beträge/Daten nur als `money`/`date`; keine festen Nutzertexte als Literal.
- Nodes nur über die Helper; Credentials nur als `__CRED_*__`; keine hartcodierten Workflow-IDs; `typeVersion`s bewusst.
- Prompts: Tool-Spezifisches in der Tool-Description, nichts doppelt; die „Not yet available“-Liste stimmt mit den vorhandenen Tools überein; wechselnde Prompt-Teile nur am Ende (Cache).

**Installer** (`provisioning/`, `scripts/`, Gesetze `provisioning/CLAUDE.md`, `.claude/rules/powershell.md`)
- Bash-Libs werden gesourct (keine `set -e`-Annahmen); Idempotenz: ein zweiter Lauf ändert nichts; UTF-8 überall (Referenz-Umgebung `LANG="C"`).
- Keine Secrets in Logs, Prozesslisten oder Befehlszeilen; Dateirechte der Env-Dateien; Firewall-/Proxy-Bind wie dokumentiert (nur `/webhook*`).
- Abbruch nach jedem Schritt: Hilft der Befehl aus der Meldung wirklich weiter, und bleibt die gute Sicherung erhalten?
- Update-Pfad: Backup vor Schema-Änderung, Plattenplatz-Prüfung, kein Überschreiben von Owner-Werten.
- PowerShell-Skripte UTF-8, Scripts-Only-Policy eingehalten.

**Mini-App** (laut `docs/reference/core.md` *Mini-App*; nur lesen)
- Eine Frage je Abschnitt; jeder Fakt hat ein Zuhause über alle Tabs; Pille nur, wenn eine Handlung nötig ist; Summen sichtbar als Summe beschriftet.
- Laien-Test: jedes Wort verständlich für Laien im Haushalt, kein Jargon ohne Grund.
- Sichtbarkeit nur in der Bildschirm-fn (`core.fn_app_sees_household`), Mitglieder sehen keine Haushaltsdaten, `core.fn_app_screen` wirft nie.
- Keine Live-Werte im Code oder in Tests; Texte aus dem Katalog.

**Testfälle** (`tests/agent/`, `tests/mock_llm/`, Gesetze `tests/CLAUDE.md`; nur Vorschläge, gestrichen wird erst nach Owner-Freigabe)
- Veraltete Fälle: Tool oder Regel, die der Fall erwartet, gibt es nicht mehr; je Vorschlag der Beleg und die Begründung.
- Doppelte Fälle: zwei Fälle prüfen dieselbe Eigenschaft; je Vorschlag, welcher bleibt.
- Quarantäne ohne Grund oder mit erfülltem Re-Evaluierungs-Trigger.
- Bemerken die Tests Fehler? Macht die Session selbst, nicht der `Explore`: Fünf `fn_*` mit Rechnung oder Grenze, zuletzt geänderte zuerst: im eigenen Wegwerf-Arbeitsordner und Test-Container je ein Vorzeichen oder einen Grenzwert verdrehen, nur ihren Test fahren (`db_test.ps1 -Filter`). Bleibt er grün, ist das ein Fund. Nichts davon wird committet.
- Wackelnde Tests: die letzten 100 roten Läufe (`.\scripts\dev\github_public.ps1 -Path 'actions/runs?status=failure&per_page=100'`) und die grünen Neustarts (`status=success`, `page=1` bis `5`, `run_attempt` über 1; der rote erste Versuch steht unter `actions/runs/<id>/attempts/1/jobs`). Wurde derselbe Stand ohne Änderung grün, ist das ein Fund; je Test Häufigkeit und Ursache.

**Doku-Faktencheck gegen den Code** (`docs/reference/*.md`, Sub-`CLAUDE.md`, `docs/site/content/` = Nutzer-Doku; nur Vorschläge)
- Jede Behauptung gegen den Code prüfen: Namen von Funktionen, Tabellen, Workflows, Skripten, Schaltern sowie Zahlen. Existiert es, heißt es so, verhält es sich so?
- Fund = Datei:Zeile, Behauptung, Code-Stand (mit Beleg-Datei). Generierte Dateien (`docs/fn_catalog.md`, `docs/site/public/`) sind nicht von Hand zu ändern: dort Drift der Quelle melden.
- `docs/reference/` zusätzlich: Was Code, Kommentar oder Kopf schon sagt, ist ein Fund „doppelt“, mit der Code-Stelle. Es bleiben Grund, Falle, Entscheid und das Zusammenspiel mehrerer Dateien; steht ein Grund nur in der Doku, bleibt er.
- Nutzer-Doku zusätzlich: Aussagen über Bedienung, die der Code nicht (mehr) hergibt.
