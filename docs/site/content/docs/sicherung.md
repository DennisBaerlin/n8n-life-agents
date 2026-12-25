---
title: "Sicherung & neuer Rechner"
---

Dein Assistent sichert deine Daten verschlüsselt. Diese Seite erklärt, was gesichert wird, wozu das **Notfallblatt** dient und wie du alles auf einem neuen Rechner zurückholst.

## Was gesichert wird {#was}

Gesichert werden deine **Nutzerdaten**: Finanzen, Haushalt und Profil, Pläne, Erinnerungen und was die Agenten über dich wissen. Dazu kommen deine geänderten Einstellungen, die bisherigen Gespräche, der Verlauf der KI-Kosten und die Zugänge, die du für Module eingegeben hast (etwa für Paperless oder die Sprachnachrichten). Nicht in der Sicherung stehen das Programm selbst, der Telegram-Bot-Schlüssel und der Anthropic-Schlüssel; die fragt eine neue Einrichtung ohnehin ab.

Die Sicherung ist verschlüsselt. Wer die Datei und dein Notfallblatt hat, hat damit auch deine eingegebenen Zugänge. Ist eines von beiden verloren gegangen, erneuere die Zugänge beim jeweiligen Anbieter.

Jede Sicherung ist eine Datei mit einem Namen wie `lifeagents-backup-20261112033000-k1a2b3c4d-v0.44.0.nla.enc`:

- `20261112033000` ist der Zeitpunkt (Jahr, Monat, Tag, Uhrzeit in UTC),
- `k1a2b3c4d` ist die Kennung des Schlüssels, mit dem sie verschlossen ist,
- `v0.44.0` ist die Version, mit der sie geschrieben wurde,
- `_vorher` am Ende (nur manchmal) heißt: Diese Sicherung entstand direkt vor einer Wiederherstellung und enthält den Stand davor.

## Das Notfallblatt {#notfallblatt}

Jede Sicherung ist mit einem Schlüssel verschlossen, der in deiner Datenbank liegt. Geht der Rechner kaputt, ist auch dieser Schlüssel weg. **Ohne den Schlüssel lässt sich keine Sicherung öffnen, auch nicht von uns.** Darum gibt es das Notfallblatt: Darauf steht der Schlüssel als eine einzige Zeile, der **Notfallschlüssel**. Er beginnt mit `labk1_`, danach folgen 56 Buchstaben und Ziffern.

- **Kopieren statt abtippen.** Ein Doppelklick markiert die ganze Zeile. Kopiere sie in deinen Passwort-Manager und füge sie beim Wiederherstellen ein. Eine eingebaute Prüfsumme meldet Tipp- und Kopierfehler sofort. Vom Papier abtippen geht auch: Groß und klein ist egal, 0 und o sowie 1, i und l zählen gleich.
- **Ältere Blätter gelten weiter.** Ein Blatt, auf dem der Schlüssel noch in vier Zeilen steht, funktioniert genauso.
- **Ausdrucken oder im Passwort-Manager speichern.** Lege das Blatt nicht in den Sicherungsordner, sonst liegen Schloss und Schlüssel zusammen.
- **Wieder holen:** in der Start-App über das Symbol in der Menüleiste bzw. neben der Uhr, Menüpunkt **Notfallblatt speichern …** oder **Notfallschlüssel kopieren**. Kopiert legt die App ihn so in die Zwischenablage, dass er nicht im Zwischenablage-Verlauf und nicht auf anderen Geräten landet, und leert sie nach 60 Sekunden wieder. Auf einem Server im Terminal: `lifeagents backup key`.
- **Gilt weiter:** Nach einer Wiederherstellung auf einem neuen Rechner gilt der Schlüssel deines Notfallblatts weiter. Druckst du später ein neues Blatt, steht der ältere Schlüssel darauf unter „Für ältere Sicherungen“. Bewahre das alte Blatt trotzdem auf.

## Mit der Start-App (Mac, Windows) {#start-app}

Bei der Einrichtung fragt der Fragebogen, **wohin gesichert werden soll**. Am besten wählst du einen Ordner in deiner Cloud (iCloud Drive, OneDrive, Dropbox): Dann liegt die Sicherung auch dann noch vor, wenn der Rechner kaputtgeht. Darin entsteht der Ordner „Life Agents Sicherungen“. Jede Nacht um halb vier legt dein Assistent dort eine neue Sicherung ab und behält die letzten 14 (Sicherungen mit `_vorher` zählen eigens, auch davon bleiben die letzten 14). Klappt das nicht (Platte abgezogen, Ordner verschoben), versucht er es jede Stunde wieder und schreibt dir nach zwei Tagen im Chat.

Zusätzlich liegt die neueste Sicherung als Kopie in deinem Telegram-Chat. Dafür gibt es eine einzige angeheftete Nachricht, in der der Bot jede Nacht still die Datei austauscht. Brauchst du die Kopie nicht, tippe an der Nachricht auf „Kopie hier ausschalten“. Die Sicherung im Ordner läuft weiter, wieder einschalten geht mit /reminders. Ist eine Sicherung größer als 50 MB, tauscht der Bot die Datei im Chat in dieser Nacht nicht aus; die Sicherung im Ordner entsteht trotzdem.

**Ordner ändern:** Im Symbol der Start-App **Sicherungsordner ändern …** wählen. Es öffnet sich dieselbe Seite „Wohin sollen deine Daten jeden Tag gesichert werden?“ wie bei der Einrichtung; danach gehen neue Sicherungen in den neuen Ordner, die bisherigen bleiben im alten Ordner liegen. Ohne Start-App geht es auch im Terminal (Mac: Programm „Terminal“, Windows: „PowerShell“), mit deinem Ordner statt des Beispiels:

```bash
docker exec -it lifeagents-master lifeagents backup host-dir "/Users/erika/Library/Mobile Documents/com~apple~CloudDocs" --create
```

Unter Windows sieht der Ordner zum Beispiel so aus: `"D:\Sicherungen"`. Den genauen Pfad bekommst du, wenn du den Ordner im Finder mit gedrückter Wahltaste (⌥) rechts anklickst und „… als Pfadname kopieren“ wählst, unter Windows mit Umschalttaste + Rechtsklick und „Als Pfad kopieren“.

## Auf einem Linux-Server {#server}

Auf einem Linux-Server sichert der Assistent von selbst. Bei der Einrichtung fragt der Fragebogen nach dem **Ordner auf dem Server**: Wähle einen Ordner auf einer anderen Platte als der des Servers (siehe [Auf einem Linux-Server](linux.html#sicherung)). Darin entsteht der Ordner „Life Agents Sicherungen“; jede Nacht um halb vier legt dein Assistent dort eine neue verschlüsselte Sicherung ab und behält die letzten 14. Klappt das länger als zwei Tage nicht, schreibt er dir in Telegram, und `lifeagents doctor` zeigt „Letzte Sicherung“ rot. Zum Wiederherstellen brauchst du eine dieser Dateien und dein Notfallblatt. Eine Sicherung von Hand startest du mit `lifeagents backup auto`. Den Ordner später ändern: `lifeagents backup host-dir <ordner> --create`.

**Ältere Installation mit `install.sh`:** Dort liegen die Sicherungen in `/var/backups/lifeagents/daily` (die letzten 14), dazu schickt der Assistent eine stille, verschlüsselte Kopie an deinen Telegram-Chat. Den Verlauf zeigt `journalctl -u lifeagents-backup`. Kopiere die Dateien zusätzlich regelmäßig vom Server weg, sonst liegt die Sicherung auf demselben Rechner wie die Daten.

## Neuer Rechner: Schritt für Schritt {#neuer-rechner}

1. **Die Version aus dem Dateinamen installieren.** Eine Sicherung spielst du am sichersten in genau der Version zurück, mit der sie geschrieben wurde (sie steht hinter dem letzten Bindestrich im Dateinamen, z. B. `v0.44.0`; ein `_vorher` dahinter gehört nicht dazu).
   - Start-App: Lade die App dieser Version, `https://github.com/DennisBaerlin/n8n-life-agents/releases/download/v0.44.0/lifeagents.dmg` (Mac) bzw. `…/lifeagents-setup.exe` (Windows), Version im Link anpassen. Richte sie ein wie beim ersten Mal und wähle im Fragebogen bei „Wohin sollen deine Daten jeden Tag gesichert werden?“ den Ordner mit deinen alten Sicherungen.
   - Linux-Server: Richte den Server neu ein wie unter [Auf einem Linux-Server](linux.html) und kopiere dann die Sicherungsdatei in den Sicherungs-Ordner. Für eine bestimmte Version ersetzt du im Link `latest/download` durch `download/<version>` (z. B. `v0.44.0`); das geht nur, wenn die Release-Seite dieser Version eine `setup.sh` zeigt. Ältere Installation: auf einem frischen Rechner neu einrichten, die Daten kommen per Wiederherstellen mit.
2. **Wiederherstellen starten.**
   - Start-App: Liegen im Sicherungsordner Sicherungen deines alten Rechners, zeigt die Fertig-Seite gleich die Karte **Sicherung vom alten Rechner zurückholen**. Sonst im Symbol **Sicherung wiederherstellen …** wählen. Die Liste zeigt die Sicherungen im Ordner, die deines alten Rechners stehen oben. Liegt die Sicherung woanders (USB-Stick, Downloads), nimm **Andere Datei wählen …**.
   - Server: `lifeagents backup restore` (Auswahl aus dem aktuellen Ordner) oder `lifeagents backup restore <datei>`.
3. **Notfallblatt geben.**
   - Start-App: **Notfallblatt-Datei wählen …** oder den Notfallschlüssel in das Feld einfügen. Bei einem älteren Blatt tippst du die vier Zeilen hintereinander in dasselbe Feld; Leerzeichen und Bindestriche sind egal. Das Blatt geht nur an deinen Assistenten auf diesem Rechner, nie ins Internet.
   - Server: Füge den Notfallschlüssel ein, wenn danach gefragt wird; die Eingabe bleibt unsichtbar. Stattdessen kannst du die Notfallblatt-Datei mitgeben: `lifeagents backup restore <datei> --key-stdin < Notfallblatt.txt`.
4. **Bestätigen.** Vorher siehst du, von wann die Sicherung ist und was zurückkommt. Hast du auf diesem Rechner schon eigene Daten, legt der Assistent vorher eine Sicherung davon an (mit `_vorher` im Namen) und du bestätigst mit einem Haken, dass sie ersetzt werden. Dabei wird keine deiner Sicherungen gelöscht, auch dann nicht, wenn es nicht klappt. Danach sind deine Daten zurück; in der Start-App läuft das weiter, auch wenn du das Fenster schließt.
5. **Danach.** Ab jetzt gilt das Notfallblatt deines alten Rechners. Speichere in der Start-App gleich das neue Blatt (es enthält beide Schlüssel). Lass den alten Rechner nicht mehr in denselben Ordner sichern, sonst räumen sich beide gegenseitig alte Sicherungen weg. Nutzt du einen neuen Telegram-Bot, starten die anderen im Haushalt ihn einmal selbst.

Ohne Start-App geht es auch im Terminal: `docker exec -it lifeagents-master lifeagents backup restore` (Mac: Programm „Terminal“, Windows: „PowerShell“).

## Eine ältere Sicherung zurückholen {#aeltere}

Nach dem Wiederherstellen gilt der Stand der Sicherung. Ein Profil, ein Plan oder ein Haushaltsmitglied, das erst nach dieser Sicherung dazukam, ist dann wieder weg. Die Sicherung mit `_vorher` im Namen enthält es noch.

So findest du sie: Im Terminal steht in der Auswahl „vor einer Wiederherstellung“ dahinter. Die Start-App kennzeichnet sie nicht. Nimm dort die Sicherung von dem Zeitpunkt, an dem du wiederhergestellt hast.

Zurückholen geht nur im Ganzen: Danach gilt wieder der Stand von direkt vor der Wiederherstellung, einzelne Einträge lassen sich nicht herausnehmen.

Nicht alles Neuere geht beim Wiederherstellen verloren: Bereiche, die es beim Sichern noch nicht gab, behalten ihre Einträge. Beispiel: Du hast am Sonntag gesichert, am Montag den Bereich Nachlass eingerichtet und holst am Dienstag die Sicherung vom Sonntag zurück.

- **Das bleibt:** was du im Bereich Nachlass eingetragen hast, und die Haushaltsmitglieder, zu denen es dort Einträge gibt.
- **Das ist weg:** die Gespräche mit diesem Berater und, falls der Bereich so etwas hat, sein Plan und seine Erinnerungen.

Im Terminal steht vor dem Bestätigen, welche Bereiche das betrifft. Die Start-App zeigt es noch nicht an.

## Wenn es nicht klappt {#hilfe}

| Meldung | Was du tun kannst |
|---|---|
| „Dieser Schlüssel gehört nicht zu dieser Sicherung“ | Das Blatt gehört zu einem anderen Rechner. Die Meldung nennt beide Kennungen; nimm das Blatt mit der Kennung der Sicherung. |
| „Der Notfallschlüssel hat einen Fehler“ | Die ganze Zeile noch einmal vom Blatt kopieren. Beim Abtippen auf fehlende oder vertauschte Zeichen achten. |
| „Zeile 3 stimmt nicht“ (älteres Blatt mit vier Zeilen) | Diese Zeile noch einmal genau abtippen (0 und o, 1 und l verwechselt?). |
| Eine Sicherung von vor v0.51.0 lässt sich nur in ihrer alten Version zurückspielen | Die alte Version kennt den Notfallschlüssel als eine Zeile noch nicht. Nimm dein älteres Notfallblatt mit vier Zeilen. Hast du nur das neue Blatt, rechne den Schlüssel um (siehe unten). |
| „Die Datei ist beschädigt“ | Eine ältere Sicherung wählen. |
| „Versions-Konflikt … die Sicherung ist älter“ | Ein Update hilft hier nicht. Installiere die Version aus dem Dateinamen neu (Schritt 1). |
| „Versions-Konflikt … die Sicherung ist neuer“ | Erst `lifeagents update`, dann noch einmal wiederherstellen. |

Es wird bei jedem dieser Fehler nichts geändert: Eine Wiederherstellung gelingt ganz oder gar nicht.

**Notfallschlüssel für eine Version vor v0.51.0 umrechnen.** Starte im Terminal diesen Befehl (auf einem Server ohne das vordere `docker exec -i lifeagents-master`), füge den Notfallschlüssel ein und drücke Enter, dann Strg+D:

```bash
docker exec -i lifeagents-master sh -c "tr -d ' \n' | cut -c7- | tr 'a-z' 'A-Z' | tr '0-9A-HJKMNP-TV-Z' 'A-Z2-7' | base32 -d | head -c 32 | od -An -v -tx1 | tr -d ' \n' | fold -w16; echo"
```

Heraus kommen vier Zeilen zu je 16 Zeichen, wie auf einem älteren Blatt. Gib sie bei den Fragen „Zeile 1“ bis „Zeile 4“ ein, in der Start-App (alte Version) in die vier Felder.
