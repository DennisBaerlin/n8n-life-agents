# Stehende Owner-Freigaben und -Entscheide

Was der Owner über den Einzelfall hinaus freigegeben oder entschieden hat. Jede Zeile mit Datum und Beleg; geändert wird die Liste nur mit dem Ja des Owners bei GitHub.

## Freigaben

Was hier nicht steht, braucht das Ja des Owners im Einzelfall.

| Nr | Umfang | Datum | Beleg |
|---|---|---|---|
| 1 | Arbeits-Branches nach gelaufenen Prüfungen und Datenschutz-Prüfung ohne Rückfrage pushen. Nicht erfasst: main, Merge, Tags, Release, Force-Push, Löschen auf GitHub. Unter-Sessions pushen nicht. | 02.12.2026 | Beleg privat |
| 2 | Sessions für Pakete im freigegebenen Sprint-Umfang starten, Modell und Denkstufe laut Ablauf-Datei; Starts in Wellen, höchstens so viele Sessions gleichzeitig, wie die Ablauf-Datei erlaubt (`limits.max_sessions`). Lehnt die App den Start ab, nie „schreib mir eine Nachricht“. | 29.11.2026 | Beleg privat |
| 3 | Nach jedem Release startet die Leitung das Live-Update selbst, geprüft nur per doctor. | 03.12.2026 | Beleg privat |
| 4 | Zum Untersuchen seiner Meldungen darf Claude das Live-System lesend abfragen (SQL mit `default_transaction_read_only`, API nur GET). Schreiben nur auf sein ausdrückliches Wort, als eine abgesicherte SQL-Datei (BEGIN, Vorbedingungen, Prüf-RAISE, COMMIT), danach lesend prüfen. | 23.10.2026 | Beleg privat |

## Entscheide

Entschieden; kommt nicht wieder als Vorschlag, außer der Owner fragt selbst danach.

| Nr | Entscheid | Datum | Beleg |
|---|---|---|---|
| E1 | Versions-Takt: Jeder Sprint endet mit einer Version; kein Wochen-Takt. | 11.2026 | Karte „So lassen“ |
| E2 | Nicht-Ziele bis v1.0: kein neues Lebensbereich-Paket, kein Umbau der Mini-App. | 13./14.11.2026 | Beleg privat |
| E3 | Caddy bleibt im Docker-Weg als unsichtbares Innenteil (`edge`, `wan`), nicht als „raus“. | 17.11.2026 | Karte „Sichtbar raus, innen bleibt, nur Port 443“ |
| E4 | Kein eigener Proxmox-Weg und keine Proxmox-eigene Docker- oder OCI-Unterstützung; Proxmox-Nutzer nehmen den Linux-Weg in einer VM oder einem LXC. | 17.11.2026 | „ich will das in diesem projekt nicht maintainen“ |
| E5 | Die vier Pakete bleiben gleichrangig. | 17.11.2026 | Karte „Alle vier gleichrangig wie heute“ |
| E6 | Drei Sprachen überall. | 17.11.2026 | Karte „Alle drei überall wie heute“ |
| E7 | Keine Mac-Signatur vorerst. | 17.11.2026 | Karte „Vorerst nicht“ |
| E8 | Kein externer Test-Rechner für die Prüfläufe: gemessen nicht schneller als lokal. | 07.11.2026 | „lohnt sich nicht“ |
| E9 | Vorerst kein MCP-Server: Ein schreibender liefe an Push-Sperre und Datenschutz-Prüfung vorbei. | 11.2026 | „erstmal so lassen“ |
| E10 | Strengerer Aufbau am Rechner (eigenes Konto, verwaltete Einstellungen, drittes Fenster) zurückgestellt; kommt nur auf Wort des Owners wieder. | 10.12.2026 | Beleg privat |
