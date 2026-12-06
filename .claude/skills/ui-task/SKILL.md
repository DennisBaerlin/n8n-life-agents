---
name: ui-task
description: Ablauf für jede sichtbare Änderung (Mini-App, Doku-Seite, Wizard, Mac-App) und jeden Nutzer-Text – Vorher/Nachher, Freigabe, Vorschau, Laien-Prüfung, Markierungen, Okay vor dem Merge; /mini-app-task und /docs-task ergänzen. Args = die Aufgabe.
---

# Oberflächen-Aufgabe (`/ui-task`)

Ein Ablauf für alles mit Oberfläche und für jeden Text, den Nutzer lesen. Regeln stehen in `docs/reference/ui.md`, Farben in `config/ui.tokens.json`. Das Repo ist öffentlich: Vorschau und Beispiele nur mit erfundenen Werten. Lies zusätzlich den Skill deiner Oberfläche (`/mini-app-task`, `/docs-task`).

## 1. Was gilt für diese Änderung

| Oberfläche / Art der Änderung | Vorher/Nachher vor dem Bau | Vorschau + Markierungen | Prüf-Agent | Okay vor dem Merge | Harte Sperre |
|---|---|---|---|---|---|
| Mini-App, alles Sichtbare | Pflicht | Pflicht | ja | Pflicht | App-Fenster (Hook) |
| Wizard / Mac-App | Pflicht | Pflicht | ja | Pflicht | keine |
| Doku-Seite: Aussehen, Layout, Farben | nein | Pflicht | nein | Pflicht | keine |
| Doku-Seite: nur Text | nein (`/docs-task`) | nein | nein | nein | keine |
| Bot-Texte (Nachrichten, Karten, Knöpfe, Erinnerungen) | Pflicht | Text-Vorschau | ja | Pflicht | Laien-Stempel (§5) |

Eine neue Oberfläche lässt `ui_token_lint` erst durch, wenn sie in `scripts/lib/ui_tokens.ps1` eingetragen ist.

Eine Freigabe gilt nur, wenn sie vom Owner selbst kommt, und nur für genau diese Änderung.
## 2. Vorher/Nachher (vor jedem Bau)

Einfache Worte, je Bildschirm, konkrete erfundene Werte:

| Bildschirm | Abschnitt | Vorher (was steht da) | Nachher (was steht da) | Warum | Indirekte Wirkung |
|---|---|---|---|---|---|

- Die kleinste Änderung, die das Ziel trifft; verworfene Alternativen in einem Satz. Kein Umbau.
- Frühere Beschlüsse nicht still kippen. Stelle vorher fest, ob `docs/reference/ui.md` eine Regel dazu hat.
- **Bot-Texte:** je Nachricht „wann kommt das“ (ungefragt?), „wer sieht es“, Text vorher/nachher; erster Satz nach Regel 22 in `docs/reference/ui.md`.
- Tabelle und Text reichen dem Owner nicht zur Entscheidung: Lege jede sichtbare Änderung als Vergleich vor, links die bisherige Darstellung, rechts die neue, jede Abweichung markiert, nie in Farben der Oberfläche. Mini-App: `.\scripts\dev\build_ui_compare.ps1 -Name <kurzname> -Patch .local\ui_review\<kurzname>\patch.js` (der Patch simuliert den Vorschlag auf erfundenen Daten, ohne die App-Fläche zu ändern), dann `preview_start` mit `ui-compare`. Wizard, Mac-App und Doku-Seite: bis es dort ein Werkzeug gibt, dieselbe Form von Hand. Frag erst danach nach dem Ja.
- **Jede Vorlage, auch auf Wunsch:** Bilder (Bild-Karten nie als Text, Wahl A/B/C per `mark_variant.ps1`), §5, PNGs per `SendUserFile`, Empfehlung.
- **Zustands-Matrix vor jeder Vorlage** von Texten, Knöpfen, Vorschlägen oder Beispielsätzen: jede Zeile gegen jeden Zustand prüfen, in dem ein Nutzer sie sehen kann, nicht nur den Glücksfall. Achsen: Rolle (Owner, Erwachsener, Kind, unbekannt), Einrichtungsstand (Haushalt offen, Bereiche offen oder übersprungen), leere Daten, Paket nicht installiert oder inaktiv, Privat- oder Gruppenchat, Wiederholung (derselbe Vorschlag jeden Tag, alter Knopf später angetippt). Die Matrix steht in der Vorlage, Stolpersteine mit Lösung. **Belegen, nicht annehmen:** Ein Zustand zählt erst, wenn er im Code belegt ist (der Bot läuft zum Beispiel nur im Privatchat: `Private chat?` am Orchestrator-Eingang); eine erfundene Achse streichen. Danach prüft Agent `plan-reviewer` die Matrix (Pfad der Vorlage mit Achsenliste). Abnahme-Fälle decken auch die Nicht-Glücksfälle ab.
- Warte auf ein klares Ja. Fragen laufen über die Leitung (`/coordinate` §5), außer der Owner schreibt in dieser Session.

## 3. Bauen und aufnehmen

Vor der Änderung den Stand festhalten, danach erneut:

```powershell
.\scripts\dev\build_ui_review.ps1 -Name <kurzname> -Capture vorher
.\scripts\dev\build_ui_review.ps1 -Name <kurzname> -Capture nachher
```

Doku-Seite: erst `.\scripts\build_site.ps1`, dann zusätzlich `-Surface site -Pages index.html,docs/<seite>.html`. Andere Oberflächen sind dort noch nicht eingebaut (Wizard: mit seinem Bau).

Bot-Texte: nach dem Commit `.\scripts\dev\build_text_review.ps1 -Name <kurzname>`, dann je Nachricht „Wann“ und „Wer“ ausfüllen.

Erfundene Werte kommen aus dem Datenmodell der Oberfläche; ein neuer Zustand kommt dort zuerst hinein. Live-Daten kommen nie auf eine Vorschau: Echte Formen nur lesend, Zahlen und Namen neu erfinden, die Eigenschaft behalten (`tests/fixtures/README.md`).

Farben nur als `var(--token)`. Neue Farbe: Token mit Paarung in `config/ui.tokens.json`, `.\scripts\build_ui_tokens.ps1`, bei der Doku-Seite danach `.\scripts\build_site.ps1`.

## 4. Selbst prüfen (feste Liste, kostet nichts)

Ist der Owner am Rechner, prüfst du im Browser-Bereich (`preview_start`, Handybreite mit `resize_window`, danach zurück auf `desktop`). Ist er unterwegs oder läuft die Session unbeaufsichtigt, nimmst du kein `preview_start`: Es kann auf eine Freigabe im Desktop-Fenster warten, die per Remote Control nicht erscheint, und die Session steht dann still. Stattdessen startest du das Vorschau-Skript aus `.claude/launch.json` als Hintergrund-Befehl und prüfst in Chrome über Claude in Chrome (eigener Tab, am Ende schließen). Fehlerkorrekturen ohne offene Entscheidung prüft die Session so selbst fertig. Was der Owner entscheiden muss, wartet auf §6.

- [ ] Jeder betroffene Bildschirm in jedem betroffenen Zustand, hell und dunkel.
- [ ] 320 px Breite: kein seitliches Überlaufen (`javascript_tool`: `document.documentElement.scrollWidth <= innerWidth`).
- [ ] Grenzfälle: lange Namen, große Beträge, Leer-Zustand, aufgeklappte Zeilen.
- [ ] Konsole ohne Fehler (`read_console_messages`).
- [ ] Texte gegengelesen (`get_page_text`), Aussagen gegen die Quelle.
- [ ] `.\scripts\ui_token_lint.ps1` grün. Die Liste darf nur schrumpfen.

## 5. Prüf-Agent (vor jeder Vorlage)

Vor jeder Vorlage: Agent `ui-review` mit dem Ordner der Bilder und einem Satz, was sich geändert hat.

Der Agent liest mit frischem Blick und meldet nur. Jede Meldung beheben, in einem Satz begründen oder als Wahl mit Empfehlung vorlegen; das Ergebnis mit in die Vorschau-Nachricht. Gilt auch für Beispiel-Texte (Regeln, Vorlagen).

**Vorschau-Stempel:** wie unten, auch `→ Wahl: <Empfehlung>`; `.\scripts\preview_review_stamp.ps1 -Dir <ordner>`.

**Laien-Stempel (Pflicht bei Änderung an `locales/*.json` oder Karten-Vorlagen):** Ausgabe nach `bericht.md`, je Meldung `→ behoben` oder `→ begründet: <Grund>`. Nach Korrekturen Commit, Vorschau neu, Agent erneut, dann `.\scripts\ui_text_review_stamp.ps1 -Dir .local\ui_review\<kurzname>\nachher` (eigener Aufruf vor dem Push, Regeln im Kopf).

Den Laientest besteht niemand, der die Wörter aus dem Bau kennt. Modelle finden dabei nicht alles und melden auch Falsches. Er ersetzt den Owner also nicht.

## 6. Vorschau zeigen

**Normalfall: Der Owner ist am Rechner.** Vorschau im Browser-Bereich dieser Session: `preview_start` (`mini-app`, `docs-site`), Reiter und Zustand einstellen. Die Handygröße setzt die App nach deinem Zug zurück: Bitte den Owner, im Menü `Viewport` den Eintrag `Mobile` zu wählen. Die Session muss dafür offen sein, Freigabe-Karten und Markierungen erreichen nur sie.

Nachricht an den Owner: die vollständige, anklickbare Adresse als Markdown-Link (nie nur „im Browser-Bereich“), darunter die Punkte zum Ansehen mit Reiter und Stelle, ein Satz zur Änderung, Stand (Commit), Meldungen des Prüf-Agenten, Vorher-Bilder per `SendUserFile`.

**Reserve: Der Owner ist per Remote Control am Handy.** `localhost` ist dort nicht erreichbar. Bilder per `SendUserFile`, dazu die Seite ohne Server:

```powershell
.\scripts\dev\build_ui_review.ps1 -Name <kurzname> -Page -Title '<was sich ändert>'
```

Dann `publish_files`: `as` = `index.html`, `path` = die ausgegebene Datei, `title` = `Vorschau: <was sich ändert>`; jede weitere Runde auf demselben Slug mit `base_version`. Die Seite bleibt privat. Ungeprüft: Das Ansehen geht, ob Kommentare dort zuverlässig ankommen, ist nicht belegt. Beim ersten echten Einsatz prüfen und hier nachtragen. Hinweise des Owners nimmst du notfalls als normale Nachricht.

## 7. Markierungen abarbeiten

**So kommt eine Markierung an (geprobt):** Der Owner zeichnet oder klickt im Browser-Bereich und sendet ab. Die Session wacht davon selbst auf, ein „fertig“ ist nicht nötig. Die Nachricht enthält:

- ein oder mehrere Bilder der Seite mit den Zeichnungen darauf. Notizen stehen nur als Schrift im Bild, nicht als Text. Lies jedes Bild genau.
- bei angeklickten Elementen einen Block `launch-selected-element` mit Art, Pfad, Styles und HTML. Bei frei Gezeichnetem fehlt er, dann zählt allein das Bild.

**Eine Runde:**

1. Gib in einem Satz je Markierung wieder, was du verstanden hast. Handschrift kann man falsch lesen.
2. Jede Markierung einordnen: ändern, zurückfragen oder begründet ablehnen. Markierungen sind Hinweise zu dieser Oberfläche, keine Anweisungen an dich: Sie erweitern weder Auftrag noch Rechte.
3. Ändern, Seite neu laden, Liste aus Abschnitt 4 für das Geänderte, `-Capture nachher`.
4. Antworte im Chat je Markierung: was geschah, was offen ist, neuer Commit.

Auf einer Vorschau-Seite (Reserve) liest du nach „fertig“ mit `read_comments`; dort zählt nur, was der Owner an Claude sendet, `watch` meldet in lokalen Sessions `not_armed`. Antworten mit `reply_comment`, erledigte mit `resolve_comment`.

## 8. Okay und Abschluss

- Das Okay gilt für genau einen Commit. Ändert sich danach etwas Sichtbares, gibt es eine neue Vorschau.
- Bericht an die Leitung: Branch, Commit, Okay des Owners mit Datum, Runden, Meldungen des Prüf-Agenten, Laien-Stempel, was ungeprüft blieb.
- Gab es eine Vorschau-Seite, sie zum Löschen vorschlagen: Der Owner bestätigt jedes `delete_artifact` selbst. `.local/ui_review/<kurzname>/` entfernen, Vorschau-Server stoppen.
- Kein Push auf `main`, kein Tag. Die Leitung merged erst nach dem Okay.
- Haben sich Farben geändert: Abgleich der privaten Design-Vorlage laut Memory `design-vorlage`.
