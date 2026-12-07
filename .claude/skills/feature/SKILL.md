---
name: feature
description: Startet eine Entwicklungsphase mit Blast-Radius (fn_*, Schema/Trigger, Workflows, Build-Engine, Provisioning, Auth, neuer Agent/Tool) – Plan-Modus, Owner-Freigabe, dann TDD → Build → /code-review → Ship. Args = die Aufgabe oder der Pfad einer Plan-Datei.
---

# Feature-Phase (Entwicklungszyklus)

Leitsatz: Ceremony scales to the task. Alles mit Blast-Radius (Root-`CLAUDE.md` *Testing / TDD-Workflow*) läuft hier durch: der Plan ist die Prüfstelle für Architektur-Entscheidungen.

## 1. Kontext

- Plan-Datei genannt → zuerst lesen (Fortsetzungs-Session). Ist der Plan freigegeben: direkt weiter mit Abschnitt 3; Plan-Modus nur, wenn sich die Architektur ändert. Sonst das private Backlog (.local/BACKLOG.md im Haupt-Checkout) scannen und die Aufgabe aufnehmen.
- Ohne freigegebenen Plan: in den Plan-Modus wechseln (EnterPlanMode), falls nicht schon aktiv.

## 2. Plan (eine Datei, die der Owner liest)

Checkliste — was nicht zutrifft, kurz als „n/a" nennen:

- **Scope** als EARS-Kriterien; Annahmen explizit; Unklares fragen, nie raten.
- **Recherche** bei unklarem Scope, Edge-Cases oder Best Practices; n8n-Doku für jeden berührten Node (n8n failt still). Quellen verlinken.
- **Berührte Oberflächen** (DB/fn, Tool, Prompt, Routing, Build, Provisioning) → die Blast-Radius-Matrix fixiert die Gates dieser Phase.
- **Neue Sperre** (Hook, Wächter, Gate): Der Plan nennt jeden bestehenden Freigabe-Weg, den sie berührt (Owner-Fenster, App-Fenster, Prüfstempel, Owner-Vermerk, Karten-Ja), und je Weg einen Testfall, dass die Sperre ihn durchlässt; sonst „n/a".
- **Analog benannt?** Neue Oberfläche → das bestehende Referenz-Analog (meist `finance`; Katalog `docs/package-contract.md` §8), Abweichung nur mit belegtem Grund. Neue Architektur/Mechanik → `/arch-challenge`.
- **Plan-Reviewer:** bei `fn_*`/Schema/Trigger/Auth/neuem Agent oder Tool Agent `plan-reviewer` mit dem Pfad der Plan-Datei (Findings einarbeiten), sonst `Plan-Reviewer: nicht nötig – <Grund>`.
- **Denkstufe:** Geplant wird auf high (Owner-Entscheid, `docs/reference/sessions.md` *Stehende Owner-Freigaben*); die Zeile gilt für den Bau: `Denkstufe: medium` (Standard) oder `Denkstufe: high – <Grund>`. high nur mit einem Grund, den der Plan belegt: neue Mechanik mit `/arch-challenge`, Migration mit Daten-Umbau, Auth- oder Sicherheits-Änderung, Fehlersuche ohne Reproduktion. Beide Zeilen verlangt der ExitPlanMode-Hook (`.claude/hooks/dev_cycle_plan_gate.ps1`). Keine zweite Probewoche, kein automatisches Hochstufen über Skill- oder Agenten-Frontmatter.
- **Zustands-Matrix:** Enthält der Plan neue Bot-Texte, Knöpfe, Vorschläge oder Beispielsätze, steht die Matrix aus `/ui-task` §2 (*Zustands-Matrix vor jeder Vorlage*) im Plan, belegt statt angenommen und vom Agenten `plan-reviewer` gegengelesen; sonst „n/a".
- **Nutzer-Texte:** Ändert der Plan Texte, die Nutzer lesen (Nachrichten, Karten, Knöpfe, Erinnerungen), läuft der Teil über `/ui-task` (Zeile Bot-Texte): Text-Vergleich vor dem Bau, Laien-Prüfagent `ui-review`; ändert sich dabei der Textkatalog `locales/*.json` oder eine Karten-Vorlage, verlangt die Prüfung vor dem Push den Laien-Prüfstempel. Sonst „n/a".
- **Bezahlte Fälle:** Jeder Fall im Plan nennt die genaue Fall-ID und die Fall-Datei (`-CasesFile`), dazu den Kostenrahmen.
- Code-Suche fürs Verständnis → `Explore`-Subagent.
- ExitPlanMode → Owner-Freigabe. Erst danach Code. **Ausnahme Unter-Session einer Leitung:** kein ExitPlanMode. Die Plan-Datei fertigstellen und am Zug-Ende Pfad, „Kurz gesagt“ und offene Fragen an die Leitung melden. Die Freigabe holt die Leitung in ihrem eigenen Chat (`/leitung` §2 *Plan-Freigabe*). Hintergrund: Die weitergeleitete Plan-Karte stellt die Session unzuverlässig von Auto auf manuell und erscheint nicht in der Handy-App.
- **Nach der Freigabe baut eine neue Session** (sauberer Kontext, schriftliches Ziel): zuerst alles im Chat Entschiedene in die Plan-Datei nachtragen, dann `start_session` mit frischem Kontext und `/feature <Plan-Datei>` starten und danach die Stufe laut Plan-Zeile *Denkstufe* setzen und prüfen (`set_session_effort`, `get_session`: `start_session` kürzt `effort` still auf die eigene Stufe, `docs/reference/sessions.md` *Denkstufe setzen*); ohne dieses Werkzeug oder über Remote Control (dort verweigert die App den Start) dem Owner genau diesen Prompt für die Desktop-App geben. Hier nichts bauen. Ausnahme: Der Owner sagt „hier weitermachen“, oder die Planung war sehr kurz.

## 3. Umsetzung

- **TDD Red:** neue oder geänderte `fn_*` → `tests/db/<pkg>/test_fn_*.sql` zuerst; Inner Loop `db_apply` → `db_test.ps1 -Filter '*<subject>*'`.
- **Nachweis eines Fixes = der echte Weg:** Der rote Test läuft über den Weg, auf dem der Fehler passiert ist (Antwort an den Nutzer → E2E-/Golden-Case mit Bewerter), und ein Gegenlauf auf dem alten Stand muss rot sein. Eine erweiterte Attrappe (`tests/mock_*`) beweist nur die Attrappe; sie zählt allein dort, wo der echte Weg im Test nicht erreichbar ist, und das steht dann im Plan.
- **Build & Deploy:** `build.ps1` → Stickies gegen den neuen Graphen gegenlesen → Substrat `bootstrap_test_stack.ps1` mit eigenen Container-Namen/Ports (kalte Installation, wenn der Install-Kern berührt ist: `-Down`, dann ohne Schalter; `scripts/CLAUDE.md` *Schnappschuss vs. kalt*). `infra_test.ps1`, wenn Infra berührt ist. LLM-Suiten nur im Owner-Fenster, sonst das exakte Kommando empfehlen.
- **Doku:** CLAUDE.md-Familie nur Deltas (ein Fakt, eine Adresse); nutzer-sichtbare Änderung ⟹ `docs/site` (deutsch) + `README.md` (englisch, OSS-Doku wie `AGENTS.md`/`CONTRIBUTING.md`), dann `build_site.ps1`.

## 4. Review & Ship

- `/code-review high` auf den Diff; Findings einarbeiten (bei fn-Änderung zurück zu TDD).
- **Kommentar-Prüfer:** Ändert der Diff Code-Kommentare, Skript- oder fn-Köpfe oder Stickies: Agent `comment-reviewer` mit der Liste der geänderten Dateien und dem `git diff` als Datei im Scratchpad. Findings einarbeiten.
- Neue Paket-Oberfläche (neues Paket, neues `tool_*`-/`fn_*`-Analog, Core-Single-Paket-Naht)? → Agent `parity-check` mit den neuen Dateien und dem Referenz-Analog.
- Commit (Conventional Commits) → Push; die schnellen Lints laufen beim Commit, die schweren Prüfungen und `db_test` (Stufe manual) auf GitHub; vor „fertig“ lokal `db_test.ps1 -Filter` für die eigenen Dateien und einmal `scripts/pre_push_check.ps1 -Branch` (die schweren Prüfungen ohne Docker auf den Dateien des Branches); volle Läufe nur über die Leitung auf GitHub (rot ⟹ fixen, nie `--no-verify`). Commit- und PR-Texte sind öffentlich: einen Befund nur mit seiner Eigenschaft beschreiben, ohne Person, Bank, Betrag und Haushaltsbezug (`tests/fixtures/README.md`), `privacy_lint` prüft Message und Push.
- Phasen-Ende: Plan und privates Backlog aktualisieren, Substrate stoppen (`scripts/dev/stop_test_containers.ps1`), frische Session.
