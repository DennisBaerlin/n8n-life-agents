---
name: sprint-package
description: Arbeitspaket einer Sprint-Leitung – was eine Session mit Brief gegenüber der Leitung tut. Laden, sobald ein Brief diesen Skill nennt; gilt bis zum Ende der Session.
---

# Arbeitspaket (`/sprint-package`)

Der Brief nennt Abzweig, Container, Dateien, Weg-Skill und Zusätze; der Weg-Skill nennt Plan, Test, Bau und Prüfungen. Hier steht nur das Zusammenspiel mit der Leitung.

- **Plan:** Den Plan legst du mit `.\scripts\dev\sprint_way.ps1 -Sprint s<n> -Paket <p> -Plan <datei>` ab und meldest der Leitung Pfad und Fingerabdruck per `SendMessage`, statt eine Plan-Karte zu zeigen: Die weitergeleitete Karte stellt die Session unzuverlässig auf manuell und fehlt in der Handy-App.
- **Nachschau-Punkt:** Der Brief nennt ihn (Weg, Schritt 11); Start ist der Eintrag der Leitung beim Start. Am Punkt arbeitest du weiter: Teile außerhalb des Briefs bleiben liegen und gehen als Liste an die Leitung, angehalten wird nur bei einem echten Fehler. Stößt die Leitung die zweite Prüfung Plan an, fährst du `/review-plan` kurz gegen deinen Plan und meldest ihr das Ergebnis. Beim doppelten Wert gehen die Zahlen an die Leitung; gestrichen wird bis zur Antwort des Owners nichts.
- **Ansatz prüfen:** Muss dasselbe Teil wegen Prüf-Funden ein zweites Mal neu geschrieben werden, baut die Session an diesem Teil nicht weiter und meldet der Leitung „Ansatz prüfen“; die Leitung prüft den Ansatz und antwortet, ohne den Owner.
- **Sperren:** Hält dich eine Sperre an (Hook, Owner- oder App-Fenster, Push-Sperre), meldest du der Leitung den gesperrten Befehl und umgehst sie auch nicht über einen anders geschriebenen Befehl.
- **Absprache:** Braucht deine Arbeit eine andere Session (ein Commit, auf den du aufsetzt, ein Testfall), schreibst du ihr direkt per `SendMessage` an ihre `local_…`-Kennung, mit Kopie an die Leitung. Jede Nachricht einer Session beantwortest du, mindestens mit „angekommen“ und was daraus folgt; sonst wartet die andere Seite.
- **Berechtigungs-Karten** bündelst du ans Ende eines Arbeitsblocks und meldest der Leitung den Befehl.
- **Keine interaktiven Befehle im Hintergrund** (Abfragen, Editoren, Passwörter): Eine wartende Eingabe sieht niemand, die Session steht still.
- **Rechner-Einstellungen:** `~/.claude/settings.json` fasst du nicht an.
- **Haupt-Checkout:** Dort schreibst du nur über die Skripte, die dafür da sind (`backlog_add.ps1`, `sprint_way.ps1 -Plan`, die Belege der Prüfungen); Pläne, Berichte und Notizen liegen im eigenen Arbeitsordner oder im Notizordner der Sitzungs-Gruppe.

## Fertig melden

1. Committet auf dem eigenen Zweig, Belege der Prüfungen geschrieben.
2. `/privacy-review` über den eigenen Zweig, Stempel setzen; jeder weitere Commit braucht einen neuen Stempel.
3. Bericht: `.\scripts\dev\sprint_report.ps1 -Sprint s<n> -Paket <p> [-Offen <datei>]`, die Ausgabe per `SendMessage` an die Leitung.
4. Eigene Container abbauen; den Arbeitsordner räumt die Leitung am Sprint-Ende.
5. **Unbeaufsichtigt:** Nach 10 Sitzungs-Nachrichten ohne Eingabe des Owners nimmt die App keine Nachricht mehr an; dann den Bericht als Datei in den Notizordner schreiben.
