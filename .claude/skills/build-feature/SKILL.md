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

Beim Start rechnet es aus den Dateien des Briefs; die Prüfung vor der Anfrage nach main rechnet den Weg aus den wirklich geänderten Dateien neu.

## 2. Plan

Der Plan ist eine Datei, die der Owner lesen kann. Was nicht zutrifft, steht kurz als „n/a“.

- **Ohne Brief:** Plan als Datei unter `.claude/plans/` im eigenen Arbeitsordner oder im Plan-Modus; die kurze Prüfung Plan fährt die Session selbst (`/review-plan`), ihr Ergebnis steht in der Zeile `Plan-Reviewer:`.
- **Vorhandenes:** Orte der Suche sind der Katalog der Analoge im Paket-Vertrag, der Katalog der fn-Funktionen und `scripts/lib`. Vorhandenes und harte Vorgaben gehen vor, ein Muster aus der Recherche ersetzt sie nur mit belegtem Grund. Ein Bau daneben und ein Umbau von Vorhandenem sind eigene Entscheidungen: vorher fragen (im Sprint über die Leitung, sonst den Owner), denn beides ändert Verhalten, das der Auftrag nicht verlangt; `sprint_merge_check` sperrt nur Dateien außerhalb des Briefs (`work.8`).
- **Fällt zuerst weg:** die Zeile `Fällt zuerst weg:` nennt, welcher Teil zuerst gestrichen wird, wenn das Paket zu groß wird.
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
- **Plan-Reviewer:** die Prüfung Plan läuft für jeden Plan (`/review-plan` mit dem Pfad der Plan-Datei, kurz oder voll laut `sprint_way.ps1`), ihr Ergebnis in der Zeile `Plan-Reviewer:`.
- **Denkstufe:** `Denkstufe: medium` (Standard) oder `Denkstufe: high – <Grund>`. high nur mit einem Grund, den der Plan belegt: neue Mechanik mit `/arch-challenge`, Migration mit Daten-Umbau, Auth- oder Sicherheits-Änderung, Fehlersuche ohne Reproduktion. Kein automatisches Hochstufen über Skill- oder Agenten-Frontmatter.
- **Zustands-Matrix:** Enthält der Plan neue Bot-Texte, Knöpfe, Vorschläge oder Beispielsätze, steht die Matrix aus `/build-ui` §2 (*Zustands-Matrix vor jeder Vorlage*) im Plan, belegt statt angenommen und von der Prüfung Plan (`/review-plan`) gegengelesen; sonst „n/a“.
- **Nutzer-Texte:** Ändert der Plan Texte, die Nutzer lesen (Nachrichten, Karten, Knöpfe, Erinnerungen), läuft der Teil über `/build-ui` (Zeile Bot-Texte): Text-Vergleich vor dem Bau, Prüfung Sicht und Laien (`/review-ui`); ändert sich dabei der Textkatalog `locales/*.json` oder eine Karten-Vorlage, verlangt die Prüfung vor dem Push den Laien-Prüfstempel. Sonst „n/a“.
- **Kosten und Abweichung:** die Zeilen `Kosten:` und `Abweichung:` (vom „Fertig ist es, wenn“ der Story), sonst `keine`. Ohne sie, `Vorhandenes:` oder `Fällt zuerst weg:` legt das Skript den Plan nicht ab.
- **Bezahlte Fälle:** Jeder Fall im Plan nennt die genaue Fall-ID und die Fall-Datei (`-CasesFile`), dazu den Kostenrahmen.

Plan ablegen im Arbeitspaket (kein Plan-Modus, keine Plan-Karte: der Plan geht nur über das Skript):

```powershell
.\scripts\dev\sprint_way.ps1 -Sprint <s> -Paket <p> -Plan <plan-datei>
```

Sagt die Ausgabe, dass das Ja des Owners nötig ist: Plan-Pfad, „Kurz gesagt“ und offene Fragen an die Sprint-Leitung, dann warten. Sonst weiterbauen. Wo ein Ja nötig ist, gilt es nur für die abgelegte Fassung; nach erneutem Ablegen braucht es ein neues.

## 3. Bauen

- **TDD Red:** neue oder geänderte `fn_*` → `tests/db/<pkg>/test_fn_*.sql` zuerst; Inner Loop `db_apply` → `db_test.ps1 -Filter '*<subject>*'`.
- **Nachweis eines Fixes = der echte Weg:** Der rote Test läuft über den Weg, auf dem der Fehler passiert ist (Antwort an den Nutzer → E2E-/Golden-Case mit Bewerter), und ein Gegenlauf auf dem alten Stand muss rot sein. Eine erweiterte Attrappe (`tests/mock_*`) beweist nur die Attrappe; sie zählt allein dort, wo der echte Weg im Test nicht erreichbar ist, und das steht dann im Plan.
- **Build & Deploy:** `build.ps1` → Stickies gegen den neuen Graphen gegenlesen. Den kalten Nachweis für einen geänderten Install-Kern liefert `genericity` (`scripts/CLAUDE.md` *Schnappschuss vs. kalt*). LLM-Suiten nur im Owner-Fenster (diese bezahlten Tests laufen weiter auf dem Rechner des Owners, nicht auf GitHub), sonst das exakte Kommando empfehlen.
- **Doku:** `CLAUDE.md`-Familie nur Deltas; nutzer-sichtbare Änderung ⟹ zusätzlich `/build-docs`.

## 4. Prüfen und abschließen

- **Commit** (Conventional Commits) vor den Prüfungen, sie lesen den committeten Stand; eingearbeitete Funde neu committen. Commit-Texte sind öffentlich: einen Befund nur mit seiner Eigenschaft beschreiben (`tests/fixtures/README.md`); `privacy_lint` prüft Message und Push.
- **Prüfung Code:** `/review-code` auf den Diff; Funde einarbeiten.
- Neue Paket-Oberfläche (neues Paket, neues `tool_*`-/`fn_*`-Analog, Core-Single-Paket-Naht)? → Prüfung Parität (`/review-parity`) mit den neuen Dateien und dem Referenz-Analog.
- Vor „fertig“ lokal `db_test.ps1 -Filter` für die eigenen Dateien und einmal `scripts/pre_push_check.ps1 -Branch` (die schweren Prüfungen ohne Docker auf den Dateien des Branches). Rot ⟹ fixen (`--no-verify` sperrt `scripts/lib/rule_guards.ps1`, R6).
- **Bericht:** per Skript

```powershell
.\scripts\dev\sprint_report.ps1 -Sprint <s> -Paket <p> -Offen <datei>
```

- Eigene Test-Container stoppen (`scripts/dev/stop_test_containers.ps1`).
