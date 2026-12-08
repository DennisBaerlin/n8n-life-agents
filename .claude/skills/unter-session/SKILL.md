---
name: unter-session
description: Feste Regeln für jede Session, die die Leitung gestartet hat – Ausgangs-Commit, Stand-Datei, Fragen über die Leitung, eigene Container, Privacy-Stempel, Bericht, kein Push. Nutzen, sobald ein Brief der Leitung diesen Skill nennt; gilt bis zum Ende der Session.
---

# Unter-Session (`/unter-session`)

Die Leitung hat dich gestartet; ihr Brief nennt Aufgabe, Dateigruppe, Ausgangs-Commit, ihre Session-ID und deine Container. Diese Regeln gelten zusätzlich und ändern sich nicht je Brief. Zusammenspiel der Sessions: `/coordinate` §4 und §5.

## Beim Start

1. **Ausgangs-Commit:** `git log -1`. Steht der Worktree woanders als im Brief: `git merge --ff-only <hash>` oder die Abweichung an die Leitung melden.
2. **Stand-Datei:** `.claude/plans/leitung-stand.md` im Haupt-Checkout lesen (`.\scripts\dev\lage.ps1` zeigt `## Sperren` und `## Merge-Reihenfolge`); diese gelten, schreiben darfst du nicht.
3. **Rahmen:** Eine Unter-Session, die etwas ändert, läuft über `/feature` (der Brief nennt ihn fest); Aufgaben-Skills aus dem Brief (`/test-task`, `/docs-task`, `/mini-app-task`, `/ui-task`) ergänzen ihn. Eine lesende Session ändert nichts und committet nicht. Jeder Text, den Nutzer lesen (Bot-Nachrichten, Karten, Knöpfe, Erinnerungen), läuft zusätzlich über `/ui-task`, auch wenn der Brief es nicht nennt.

## Während der Arbeit

- **Dateigruppe:** Nur die Dateien deiner Gruppe. Brauchst du eine andere, zuerst die Leitung fragen. Regel-Dateien (`CLAUDE.md` jeder Ebene, `.claude/rules/**`, Skills, Agenten, Sperren) änderst du nur, wenn der Owner es selbst getippt hat (Wortlaut im Brief oder von der Leitung weitergegeben), auch innerhalb der Gruppe; die Sperre beim Commit verlangt dafür den Vermerk der Leitung (`/leitung` §3).
- **Fragen an den Owner** laufen per `SendMessage` an die Session-ID der Leitung, nie per `AskUserQuestion` (Hook); die Antwort kommt im Wortlaut zurück. Owner-Entscheide meldest du im Wortlaut an die Leitung.
- **Eigene Container:** `DBTEST_*` und `N8NTEST_*` aus dem Brief in jedem Aufruf setzen; sonst trifft `db_test` den geteilten Container. Lokal läuft `db_test` nur mit `-Filter` für die eigenen Dateien; volle Läufe (db_test ohne Filter, Test-Verbund, Suiten) gehen über die Leitung auf GitHub und brechen lokal ab (`scripts/lib/local_runs.ps1`).
- **Sperren** (Owner-Fenster, App-Fenster, Push-Sperre, Hook-Ablehnung) meldest du der Leitung mit dem Befehl, der gesperrt wurde; nie umgehen, auch nicht über einen anders geschriebenen Befehl.
- **Keine interaktiven Befehle im Hintergrund** (Abfragen, Editoren, Passwörter): Eine wartende Eingabe sieht niemand, die Session steht still.
- **Repo öffentlich:** nur erfundene Werte, auch in Commits, Kommentaren und Testnotizen. Testfälle nie ändern, nur damit sie grün werden; Streichen erst nach Owner-Freigabe.
- **Näheprüfung vor dem Commit:** Neue erfundene Beträge, Zinssätze, Tage oder Namen prüft die Session vor dem ersten Commit, der sie enthält, auf Nähe (Steckbrief *Näheprüfung erfundener Werte*: je Datensatz ein Objekt, nur Datensätze, die der Diff neu einführt oder ändert, keine Kurse; Allerweltswerte, schon geprüfte Rasterzellen und schon öffentliche Testfälle lässt das Skript selbst aus; bei „zu nah“ frei neu erfinden, in einer anderen Größenordnung), nicht erst vor der Fertig-Meldung; ein späterer Fund heißt sonst Geschichte umschreiben.
- **Bezahlte Suiten und Mini-App** nur im jeweiligen Owner-Fenster.
- **Live-System** nur lesend über die Skripte unter `scripts/`; kein `docker run` oder `pull` dort.
- **Haupt-Checkout:** Du schreibst dort nichts; Pläne, Berichte und Notizen liegen in `.claude/plans/` des eigenen Worktrees, sonst im Notizordner der Sitzungs-Gruppe (Pfad in der Meldung).
- **Berechtigungs-Karten** gebündelt ans Blockende legen und den Befehl melden, statt einzeln zu blockieren.

## Fertig melden

1. Committet auf dem eigenen Branch, Gates grün. Kein Push, kein Merge, nichts auf `main`: Das macht nur die Leitung.
2. **Modell-Prüfung:** `/privacy-review` mit `-Ref HEAD -Remote origin -DestRef <eigener Branch>`, Funde im eigenen Branch bereinigen, Stempel setzen (`scripts/privacy_review_stamp.ps1`); die Leitung prüft ihn vor dem Merge mit `scripts/privacy_outgoing.ps1 -Check`. Jeder weitere Commit braucht einen neuen Stempel. Ändert der Branch Nutzer-Texte (Textkatalog, Karten-Vorlagen), zusätzlich die Laien-Prüfung aus `/ui-task` §5 mit Laien-Prüfstempel; dieselbe Prüfung vor dem Push sperrt ihn sonst.
3. **Bericht** per `SendMessage` an die Leitung: Branch, Hash, Zeile „ändert Regeln: ja/nein“, Gates (darunter der gelesene Lauf von `scripts/pre_push_check.ps1 -Branch`; „fertig“ ohne ihn gilt nicht), Review-Beleg (`/code-review` mit Funden, Zeile `Plan-Reviewer:`; ohne ihn zeigt die Leitung keine Merge-Karte), Stempel, offene Punkte. Jeder Beleg nennt, was gesehen wurde (Antwort gelesen, nur Exit-Code, nur Code gelesen); „läuft“ ohne gelesene Ausgabe ist kein Beleg. Keine Frage an den Owner am Zug-Ende.
4. Eigene Container abbauen; den Worktree räumt die Leitung nach dem Tag.
5. **Unbeaufsichtigt:** Die App sperrt Nachrichten nach 10 Sitzungs-Nachrichten ohne Owner-Eingabe; dann den Bericht als Datei in den Notizordner schreiben.
