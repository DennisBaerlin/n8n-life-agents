---
name: build-feature
description: Der Weg eines Arbeitspakets – Weg ablesen, Plan, Test zuerst, Bau, Prüfungen, Bericht. Laden, sobald eine Session mit Brief etwas ändert; Zusätze build-ui, build-app, build-docs, build-tests. Args = Brief oder Plan-Datei.
---

# Weg eines Arbeitspakets (`/build-feature`)

Die Schritte stehen in `config/process.json` (Phase `work`), dein Brief trägt sie. Hier steht, was in diesem Repo dazukommt.

## 1. Weg ablesen

Nennt der Brief eine Plan-Datei, zuerst lesen; ist der Plan abgelegt und, wo nötig, freigegeben, direkt weiter mit Abschnitt 3. Was für deine Dateien gilt, sagt das Skript:

```powershell
.\scripts\dev\sprint_way.ps1 -Sprint <s> -Paket <p>
```

## 2. Plan

Der Plan ist eine Datei, die der Owner lesen kann. Was nicht zutrifft, steht kurz als „n/a“.

- **Ohne Brief:** Plan als Datei unter `.claude/plans/` im eigenen Arbeitsordner oder im Plan-Modus; die kurze Prüfung Plan läuft über `/review-plan`.
- **Vorhandenes:** Orte der Suche sind der Katalog der Analoge im Paket-Vertrag, der Katalog der fn-Funktionen und `scripts/lib`. Vorhandenes und harte Vorgaben gehen vor, ein Muster aus der Recherche ersetzt sie nur mit belegtem Grund. Ein Bau daneben und ein Umbau von Vorhandenem sind eigene Entscheidungen: vorher den Owner fragen (im Sprint über die Leitung), denn beides ändert Verhalten, das der Auftrag nicht verlangt; `sprint_merge_check` sperrt nur Dateien außerhalb des Briefs (`work.8`).
- **Messung vorher:** Nennt das Fertig-wenn eine Zahl (Zeit, Größe, Anteil): Ausgangswert am echten Ort und Weg dahin, sonst „n/a“; eine Rechnung nur als „Rechnung im Modell“. Ist das Ziel laut Messung unerreichbar, geht der Brief vor dem Bau zur Leitung zurück.
- **Fällt zuerst weg:** welcher Teil zuerst gestrichen wird, wenn das Paket zu groß wird.
- **Analog:** Der Plan benennt das Referenz-Analog einer neuen Oberfläche (Root-`CLAUDE.md` *Arbeitsweise*), sonst „n/a“.

- **Scope** als EARS-Kriterien; Annahmen explizit; bei Unklarem fragen statt raten.
- **Berührte Oberflächen** (DB/fn, Tool, Prompt, Routing, Build, Provisioning) → die Blast-Radius-Matrix fixiert die Gates:

  | Berührte Oberfläche | Suite | Gate |
  |---|---|---|
  | Daten-Korrektheit (`fn_*`, Schema/Trigger/View/CHECK, Migration) | `db_test.ps1` | hart; lokal `-Filter`, voll auf GitHub |
  | Verhalten/Routing (Modellwechsel, Prompt, Tool-Description, Orchestrator, neuer Agent) | `n8n_test` + `orch_test` + `judge_eval` | weich, Owner-Fenster |
  | Schema-Fidelity (neues Write-Tool, geändertes Payload) | `e2e_test` | gezielt, Owner-Fenster |
  | Keine (Stickies, Doku, Refactor mit identischem Output) | — | kein Test-Theater |

- **Neue Sperre** (Hook, Wächter, Gate): Der Plan nennt jeden bestehenden Freigabe-Weg, den sie berührt (Owner-Fenster, App-Fenster, Prüfstempel, Owner-Vermerk, Karten-Ja), und je Weg einen Testfall, dass die Sperre ihn durchlässt; sonst „n/a“.
- **Plan-Reviewer:** Ergebnis der Prüfung Plan (`/review-plan`, kurz oder voll laut `sprint_way.ps1`).
- **Denkstufe:** `Denkstufe: medium` (Standard) oder `Denkstufe: high – <Grund>`. high nur mit einem Grund, den der Plan belegt: neue Mechanik mit `/arch-challenge`, Migration mit Daten-Umbau, Auth- oder Sicherheits-Änderung, Fehlersuche ohne Reproduktion. Kein automatisches Hochstufen über Skill- oder Agenten-Frontmatter.
- **Zustands-Matrix:** Enthält der Plan neue Bot-Texte, Knöpfe, Vorschläge oder Beispielsätze, steht die Matrix aus `/build-ui` §2 (*Zustands-Matrix vor jeder Vorlage*) im Plan, belegt statt angenommen; sonst „n/a“.
- **Nutzer-Texte:** Ändert der Plan Texte, die Nutzer lesen (Nachrichten, Karten, Knöpfe, Erinnerungen), läuft der Teil über `/build-ui` (Zeile Bot-Texte), sonst „n/a“.
- **Kosten und Abweichung:** die Zeilen `Kosten:` und `Abweichung:` (vom „Fertig ist es, wenn“ der Story), sonst `keine`.
- **Bezahlte Fälle:** Jeder Fall im Plan nennt die genaue Fall-ID und die Fall-Datei (`-CasesFile`), dazu den Kostenrahmen.

Im Arbeitspaket geht der Plan nur über `sprint_way.ps1 -Plan` (kein Plan-Modus, keine Plan-Karte). Sagt die Ausgabe, dass das Ja des Owners nötig ist: Plan-Pfad, „Kurz gesagt“ und offene Fragen an die Sprint-Leitung, dann warten. Sonst weiterbauen.

## 3. Bauen

- **TDD Red:** neue oder geänderte `fn_*` → `tests/db/<pkg>/test_fn_*.sql` zuerst; Inner Loop `db_apply` → `db_test.ps1 -Filter '*<subject>*'`.
- **Nachweis eines Fixes** (Regel: `work.4`; der Brief sagt mit `cause: bug`, dass das Paket einen Fehler behebt):
  - Der Fall läuft über den echten Eingang, auf dem der Fehler passiert ist (Antwort an den Nutzer → E2E-/Golden-Case mit Bewerter).
  - Den Fall gleich mit der Soll-Erwartung schreiben, committen und auf dem alten Stand fahren: Dort ist er rot. Danach bleibt die Testdatei unverändert, der Bau macht ihn grün. Ein Fall, der erst das alte Verhalten als grün festhält und danach umgeschrieben wird, zählt nicht: Rot und grün hätten verschiedenen Inhalt.
  - Ein Fehler, der nur manchmal auftritt: Als Rot zählt ein Lauf mit Wiederholungen. Zahl und Schwelle stehen vorher im Plan, der Befehl endet rot, sobald die Schwelle erreicht ist.
  - Rot und grün laufen über `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -TestFile <testdatei> -Run <skript.ps1> [-RunArgs ...]` oder `-GitHubRun <id>`; ein Lauf ohne diesen Schalter hinterlässt keinen Beleg.
  - Die Zeile dazu: `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Repro 'über <Eingang>: <Fall>'`. Ist der echte Eingang im Test nicht erreichbar, heißt sie `'nicht nachgestellt; neu lesen bei: <Auslöser>'`; eine Attrappe zählt dann nicht als Nachstellung.
- **Build & Deploy:** `build.ps1` → Stickies gegen den neuen Graphen gegenlesen. Den kalten Nachweis für einen geänderten Install-Kern liefert `genericity` (`scripts/CLAUDE.md` *Schnappschuss vs. kalt*). LLM-Suiten nur im Owner-Fenster, sonst das exakte Kommando empfehlen.
- **Doku:** `CLAUDE.md`-Familie nur Deltas; nutzer-sichtbare Änderung ⟹ zusätzlich `/build-docs`.

## 4. Prüfen und abschließen

- **Commit** (Conventional Commits) vor den Prüfungen, sie lesen den committeten Stand. Commit-Texte sind öffentlich: einen Befund nur mit seiner Eigenschaft beschreiben (`tests/fixtures/README.md`); `privacy_lint` prüft Message und Push.
- **Prüfung Code:** `/review-code` auf den Diff; Funde einarbeiten.
- Neue Paket-Oberfläche (neues Paket, neues `tool_*`-/`fn_*`-Analog, Core-Single-Paket-Naht)? → Prüfung Parität (`/review-parity`).
- Vor „fertig“ lokal `db_test.ps1 -Filter` für die eigenen Dateien und einmal `scripts/pre_push_check.ps1 -Branch` (die schweren Prüfungen ohne Docker auf den Dateien des Branches). Rot ⟹ fixen (`--no-verify` sperrt `scripts/lib/rule_guards.ps1`, R6).
- **Bericht:** per Skript

```powershell
.\scripts\dev\sprint_report.ps1 -Sprint <s> -Paket <p> -Offen <datei>
```

- Eigene Test-Container stoppen (`scripts/dev/stop_test_containers.ps1`).
