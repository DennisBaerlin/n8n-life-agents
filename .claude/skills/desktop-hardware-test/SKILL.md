---
name: desktop-hardware-test
description: Handliste für den Test der Start-App auf echter Hardware (Mac, später Windows) vor einem Release mit neuer App; CI prüft nur lesend und startet kein Docker. Aufruf nur durch den Owner.
disable-model-invocation: true
---

# Start-App auf echter Hardware prüfen (`/desktop-hardware-test`)

CI baut, signiert ad hoc, startet die App kurz und prüft lesend gegen das echte System (`--self-test`), startet aber kein Docker und ändert nichts. Auf dem Mac (vorher Paperless-Daten sichern):

1. DMG öffnen, App in Programme ziehen; Start aus der DMG zeigt „Zieh die App zuerst …“.
2. Erster Start: Sperre, *Systemeinstellungen → Datenschutz und Sicherheit → Dennoch öffnen*; erscheint der Knopf, wie lange dauert es, fragt er nach dem Passwort?
3. Docker an, Paperless läuft: „Docker ist schon da“, Programmname stimmt, kein Passwort, keine Installation.
4. Docker Desktop beendet: „Docker ist da, aber gerade aus“; nach Ja startet Docker, nichts wird installiert, Version unverändert (`docker version` vorher/nachher).
4a. Docker Desktop startet, das Lizenzfenster abgelehnt (Docker beendet sich): Meldet die App nach rund 15 s „hat sich wieder geschlossen“ (`docker-closed`, Erkennung `pgrep -x "Docker Desktop"`)? Stimmt der Programmname in `desktop_running`? Journal danach ohne „Docker gestartet“-Rest (unbelegt auf echtem Mac/Windows).
5. Rechner ohne Docker: Download, Prüfung Team-ID, ein Passwort-Dialog, Docker läuft danach; Abbruch des Passwort-Dialogs ändert nichts.
6. Fragebogen lädt im App-Fenster nur `http://127.0.0.1:<port>`; nach „Verbinden“ kommt die App von selbst mit „Dauerbetrieb“ zurück. Nach dem Start aus Programme ist die DMG ausgeworfen; „Download wegräumen“ auf der Fertig-Seite legt die Datei in den Papierkorb (Finder: „Zurücklegen“ geht).
7. Dauerbetrieb Ja: `pmset -g custom` vorher/nachher (nur AC-Bereich geändert), Ergebnis-Seite zeigt nur, was gilt; `fdesetup status` unverändert.
8. Menüleisten-Symbol: Status „Assistent läuft“/„Assistent ist aus: Docker läuft nicht“ nach Docker beenden (bis 60 s), alle Menüpunkte.
9. Abmelden/Anmelden: LaunchAgent `~/Library/LaunchAgents/io.lifeagents.desktop.autostart.plist` startet die App ohne Fenster, Docker und Verbund kommen hoch. Ad-hoc-signierte App als LaunchAgent ist unbelegt.
10. Stecker ziehen: Mac startet (`autorestart`), wartet bei FileVault auf das Passwort, danach kommt alles hoch.
11. Dauerbetrieb zurückstellen und Deinstallieren (je Häkchen einzeln): `pmset -g custom` wie vorher, Plist weg, Paperless laut Vergleich unverändert.
12. Fehlerbericht: keine Namen, Pfade oder Adressen.
12c. Wiederherstellen: Sicherung eines anderen Rechners im Ordner → Karte auf der Fertig-Seite; Notfallblatt als Datei (auch aus iCloud, noch nicht geladen) und Notfallschlüssel eingefügt, auch mit Tippfehler und als vier alte Zeilen hintereinander; „Andere Datei wählen …“ aus Downloads (fragt macOS nach dem Zugriff?) und unter Windows von einem Netzlaufwerk; Fenster zu und Docker beenden während des Laufs (Ergebnis beim nächsten Öffnen); mit eigenen Daten liegt danach eine Vorab-Sicherung im Ordner. Speichert WebView2 die Tipp-Felder trotz `autocomplete="off"` (unbelegt)?
12d. Notfallschlüssel kopieren (Fertig-Seite, Startseite und Menü): Einfügen in TextEdit/Editor klappt; Mac: erscheint er in einem Zwischenablage-Verlauf (z. B. Maccy, Raycast) nicht und mit Handoff nicht auf iPhone/iPad; Windows: Win+V zeigt ihn nicht, mit Cloud-Zwischenablage kommt er auf einem zweiten Gerät nicht an; nach 60 s ist die Zwischenablage leer, außer man hat inzwischen etwas anderes kopiert (unbelegt auf echter Hardware).
12a. FritzBox: `LA_MYFRITZ_ZONE` stimmt mit der MyFRITZ-Adresse überein; `LA_HOST_NAME_FRITZ` ist der Name des Macs in der FritzBox-Geräteliste. Gerät in der Box umbenennen, App-Fragebogen neu öffnen: Erscheint der neue Name sofort (unbelegt)? Ohne PTR-Antwort ist einer der `LA_HOST_NAME_CANDIDATES` der Name in der Liste (Umlaut-Umwandlung ist unbelegt).
12b. Test-Bau ohne Release-Pin (Branch-Artefakt): App mit dem master-Image aus der Umgebung starten, z. B. `LA_MASTER_IMAGE=<register>/master@sha256:… /Applications/lifeagents.app/Contents/MacOS/lifeagents`; ohne diese Variable meldet sie `start-failed` und ändert nichts.
13. Windows (später): UAC-Dialog, eigenes Energieschema in `powercfg /list`, altes bleibt; WSL-Prüfung startet vorhandene Distributionen kurz; `Run`-Eintrag; „Trotzdem ausführen“.
