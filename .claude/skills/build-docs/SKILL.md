---
name: build-docs
description: Zusatz zum Weg für die Showcase-Site (docs/site, deutsch) und andere Nutzer-Doku – Ort, Schreibregeln, keine echten Werte, Hugo-Vorschau, Seite neu bauen und gebauten Output mitcommitten. Args = die Doku-Aufgabe.
---

# Zusatz Doku (`/build-docs`)

Kommt zum Weg (`/build-feature`) dazu; Grundregel ist der Schritt `special.docs` in `config/process.json`.

## 1. Was wohin gehört

- Seiten der Site: `docs/site/content/docs/<slug>.md`, Startseite `docs/site/content/_index.md`. Sprache je Schicht: Root-`CLAUDE.md` *Sprachpolitik*; Steuer- und Rechtsbegriffe bleiben deutsch.
- Nutzer-sichtbare Änderung ⟹ Site und `README.md`, wo das Thema dort vorkommt.
- Ein Verhalten der Mini-App zu beschreiben ist Doku (frei). Das Ändern der App selbst ist `/build-app` und braucht den Owner.
- Ändert sich das Aussehen der Site (Layout, Farben, Bausteine) oder nur ihr Text: Freigaben und Prüfung Sicht nach `/build-ui` §1.

## 2. Schreiben

- Zielgruppe ist der Nicht-Programmierer: einfache, alltagsnahe Sprache, was passiert und warum; Fachbegriff höchstens in Klammern dahinter. Du-Ansprache wie die vorhandenen Seiten; erst einen ähnlichen Abschnitt lesen (Ton, Aufbau, Länge).
- Beschreibe, was der Nutzer sieht und tut (Chat, Knöpfe, Karte), nicht die Implementierung. Technik gehört auf `so-funktionierts.md`.
- **Keine Live-Werte.** Namen, Beträge, Bestände, IBANs, Chat-IDs, Heim-IPs, Hostnamen des Owners: nur erfundene Beispiele aus den vorhandenen Personas der Doku (z. B. „Erlenkasse Giro“, Erika). Einen Befund als Beispiel nachbauen = Zahlen neu erfinden, die Eigenschaft behalten; nicht aus einem echten Dokument oder Chat abschreiben (`tests/fixtures/README.md`). IP-Beispiele nur aus der Allowlist von `privacy_lint` (Skript-Kopf), Domain-Platzhalter `deine-domain.myfritz.net`.
- Neue Seite: `docs/site/content/docs/<slug>.md` mit Front-Matter nur `title: "…"` anlegen und in `docs/site/data/docsnav.yaml` eintragen (Gruppe und Reihenfolge; die Datei ist die eine Quelle der Sidebar). Slugs ASCII (`ae`, `ue`).
- Interne Links relativ mit `.html` (`[Chatten & Bestätigen](chatten-bestaetigen.html)`; die Site läuft per Doppelklick und unter dem Pages-Unterpfad: `uglyURLs`, `relativeURLs`). Anker wie `{#unchanged}` an Überschriften sind stabil, wenn Code (z. B. Fehler-Hilfe im Update-Bot) darauf zeigt: umbenennen nur zusammen mit dem Verweis im Code (`docs/reference/provisioning.md` *Fehler-Hilfe*).
- Bilder unter `docs/site/static/img/`; die Mini-App-Beispielbilder nicht von Hand, sondern per `render_app_screenshots.ps1` (`/build-app`). Bildtext nennt „erfundene Werte“.
- Fakten gegen den Code lesen, nicht aus dem Gedächtnis beschreiben (Skript, Manifest, Katalog `locales/de.json`). Sagt die Quelle etwas anderes als die bestehende Doku, ist das ein Fehler der Doku: korrigieren und im Bericht nennen.

## 3. Vorschau, Bau, Commit

1. **Hugo-Vorschau:** `preview_start` mit `name: "docs-site"` (`.claude/launch.json` → `scripts/build_site.ps1 -Serve`; Seiten unter `http://localhost:1313/docs/<slug>.html`, danach per `navigate` auf die Seite). Die Binary löst das Skript wie der Build auf, die Vorschau läuft deshalb auch im Worktree; sie schreibt nie `public/`. Am Ende `preview_stop`.
2. Seite im Browser-Bereich ansehen: Navigation, Links, Bilder, mobile Breite (`resize_window` `mobile`, danach zurück auf `desktop`), Konsole.
3. Neue echte Werte, die du irgendwo gesehen hast und die nicht ins Repo dürfen, gehören in die lokale `.local/privacy_denylist.txt` (nicht committen) und nicht in den Chat oder Commit-Text.
4. **Bau:** `.\scripts\build_site.ps1` baut `docs/site/public/` neu (`cleanDestinationDir`). Der Output ist getrackt und wird veröffentlicht: Quelle und gebauten Output in denselben Commit. Nie in `public/` von Hand ändern. `.\scripts\build_site.ps1 -Verify` prüft frischer Build == `public/` (byte-genau); auf GitHub läuft es als Job `site-verify` in `ci.yml`, lokal vor dem Commit selbst fahren.
5. Commit als `docs(site): …` bzw. `docs(<bereich>): …`.

## 4. Bericht

In den Abschnitt Offen zusätzlich: Ergebnis von `build_site.ps1 -Verify`, ob `README.md` mitgezogen wurde, gefundene Falschaussagen in der bestehenden Doku, was nicht geprüft wurde.
