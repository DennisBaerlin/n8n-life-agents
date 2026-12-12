# Stehende Owner-Freigaben

Diese Liste gilt ab der Umstellung des Entwicklungsablaufs (Paket E1/G1). Bis dahin liest sie niemand; es gilt `docs/reference/sessions.md`, Abschnitt *Stehende Owner-Freigaben und -Entscheide*.

Was hier nicht steht, braucht das Ja des Owners im Einzelfall.

| Nr | Umfang | Datum | Beleg |
|---|---|---|---|
| 1 | Arbeits-Branches und integ nach gelaufenen Prüfungen und Datenschutz-Prüfung ohne Rückfrage pushen. Nicht erfasst: main, Merge, Tags, Release, Force-Push, Löschen auf GitHub. Unter-Sessions pushen nicht. | 02.12.2026 | Beleg privat |
| 2 | Sessions für Pakete im freigegebenen Sprint-Umfang starten, Modell und Denkstufe laut Ablauf-Datei. | 29.11.2026 | Beleg privat |
| 3 | Nach jedem Release startet die Leitung das Live-Update selbst, geprüft nur per doctor. | 03.12.2026 | Beleg privat |
| 4 | Zum Untersuchen seiner Meldungen darf Claude das Live-System lesend abfragen (SQL mit `default_transaction_read_only`, API nur GET). Schreiben nur auf sein ausdrückliches Wort, als eine abgesicherte SQL-Datei (BEGIN, Vorbedingungen, Prüf-RAISE, COMMIT), danach lesend prüfen. | 23.10.2026 | Beleg privat |
