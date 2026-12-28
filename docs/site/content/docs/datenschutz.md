---
title: "Datenschutz & Sicherheit"
---

Deine Finanz-, Karriere- und Vorsorgedaten sind sensibel. Diese Seite erklärt, wo sie liegen, wann sie das Haus verlassen und welche Sicherungen eingebaut sind — ohne Technik-Vorwissen verständlich.

## Alles läuft bei dir zuhause

Der ganze Assistent läuft auf einer eigenen, selbst betriebenen kleinen Servermaschine (self-hosted n8n in Docker auf einem Linux-Server im eigenen Netzwerk) oder, mit der Start-App, auf deinem eigenen Mac oder PC, jeweils mit einer eigenen Datenbank (PostgreSQL). Außer Telegram, über das der Chat läuft, gibt es keinen fremden Cloud-Dienst, der deine Daten dauerhaft speichert. Nach außen ist dein Rechner bewusst eng abgeriegelt: Ein Türsteher, ein kleines Programm darauf, lässt nur durch, was Telegram und die Übersicht brauchen — jeder andere Zugriffsversuch, etwa auf die Verwaltungsoberfläche, wird abgewiesen. (Mehr unter [So funktioniert’s](so-funktionierts.html).)

## Nach draußen geht nur, was für eine Antwort nötig ist

Damit ein Agent überhaupt „denken" kann, schickt er deine Anfrage an ein Sprachmodell (Claude von Anthropic; nur Sprachnachrichten wandelt Googles Gemini in Text um) — das ist technisch unvermeidbar. Das passiert **gezielt und nur für die eine Anfrage**, die du gerade stellst. Einige Aufgaben laufen auch von selbst; was sie verschicken und wie du sie abschaltest, steht gleich darunter. Deine gespeicherten Kontostände, Verläufe und Dokumente liegen in der eigenen Datenbank. Bei Telegram bleibt außerdem, was im Chat steht: alle Nachrichten und Dateien, die du schickst oder bekommst, und die verschlüsselte Kopie deiner Sicherung. An Claude geht nur, was für die eine Antwort gebraucht wird (fragst du nach deinem Kontostand, gehört er dazu). Laut [Anthropic](https://privacy.claude.com/en/articles/7996866-how-long-do-you-store-my-organization-s-data) werden Anfragen und Antworten nach spätestens 30 Tagen gelöscht; länger nur bei Verdacht auf Regelverstöße (bis zu 2 Jahre) oder wenn ein Gesetz es verlangt.

**Von selbst und ab Werk an** sind diese Aufgaben, jeweils nur, wenn du das passende Paket nutzt:

- **Wertpapier-Kurse** (täglich, nur mit Depot): Die Börsen-Kürzel deiner Wertpapiere gehen an Yahoo Finance, ohne Stückzahl und Betrag. Abschalten: `lifeagents config set cron_enable refresh_market_prices false`. Das stoppt nur diesen täglichen Abruf, nicht die Abfragen im nächsten Punkt.
- **Kurse, wenn du am Depot arbeitest** (z. B. Kauf, Sparplan-Ausführung, Korrektur oder Import): Der Bot fragt Yahoo Finance dann sofort. Beim Suchen und Prüfen eines Wertpapiers geht dessen Kennnummer (ISIN) oder Börsen-Kürzel dorthin, oft schon vor deiner Bestätigung. Danach holt er neue Kurse mit den Kürzeln aller Wertpapiere im Depot. Fehlt beim Einrichten ein Kaufkurs, geht auch das Datum mit. Stückzahl und Betrag gehen nie mit. Einen eigenen Schalter dafür gibt es nicht.
- **Kurs-Check** (täglich, nur wenn ein Kurs fehlt oder veraltet ist): Die Wertpapier-Kennnummer (ISIN) geht an Yahoo Finance. Findet sich dort nichts, gehen ISIN und Name des Wertpapiers für eine Websuche an Claude. Abschalten: `/reminders`.
- **Wechselkurse und Edelmetall-Preise** (täglich): Abruf bei open.er-api.com und frankfurter.dev, ohne Angaben über dich. Abschalten: `lifeagents config set cron_enable refresh_fx_rates false`.
- **Stellenmarkt-Zählung** (montags, nur mit einer Zielrolle im Karriereplan): Deine erste Zielrolle und dein erster Wunschort gehen an die Jobbörse der Bundesagentur für Arbeit, ohne deinen Namen. Abschalten: `lifeagents config set cron_enable refresh_market_signals false`.
- **Beobachtungen, die du angelegt hast** (z. B. ein Zins-Alarm, höchstens zweimal am Tag): Muss der Wert im Internet gesucht werden, geht die dafür gespeicherte Suchfrage an Claude. Abschalten: dem Bot sagen, dass er die Beobachtung löschen soll, oder alle mit `lifeagents config set feature monitor_triggers false`. Achtung: Dann kommen auch die Erinnerungen nicht mehr, um die du den Bot gebeten hast.
- **Nachlass-Prüfung** (monatlich, nur wenn etwas Neues auffällt): Der Hinweis, was im Notfall-Register fehlt, geht zum Formulieren an Claude, auch mit Namen aus dem Haushalt. Abschalten: `/reminders`.
- **Sicherungs-Kopie** (nachts, sobald ein Sicherungs-Ordner gewählt ist): Die verschlüsselte Sicherung geht an deinen Telegram-Chat. Abschalten: der Knopf an der Nachricht oder `/reminders`.
- **Update-Prüfung** (alle zwei Stunden): Der Server fragt bei GitHub nach der neuesten Version, ohne Angaben über dich. Abschalten: `lifeagents config set feature update_check false`.
- **Nachsehen nach einem Ausfall:** Antwortet Claude nicht mehr, fragt der Bot ab und zu mit einem einzigen Wort nach, ob es wieder geht. Darin steht nichts von dir; einen Schalter dafür gibt es nicht.

**Erst wenn du sie einschaltest**, arbeiten diese Funktionen:

- **Job-Vorschläge** (werktags): Höchstens deine erste Zielrolle, dein erster Wunschort, der Umkreis und die Arbeitszeit gehen an die Jobbörse der Bundesagentur für Arbeit und, wenn du sie eingerichtet hast, an Adzuna und JSearch (über RapidAPI). Zum Bewerten der Treffer gehen dein Karriereprofil, deine Fähigkeiten, deine Planung und deine Vorlieben an Claude. Aus- und einschalten: `/reminders`.
- **Lern-Vorschläge** (täglich): Die neuen eigenen Nachrichten des Owners gehen gesammelt an Claude, das daraus Vorschläge zum Merken macht. Ausschalten: der Knopf unter der Liste oder `/reminders`.
- **Plan-Hinweise** (täglich) und **Quartals-Bericht** zum Plan: Der Text mit den Zahlen aus deinem Plan geht zum Formulieren an Claude. Aus- und einschalten: `/reminders`.

Alle Nachrichten, deine und die des Bots samt Erinnerungen, laufen über die Server von Telegram und bleiben dort im Chatverlauf; Ende-zu-Ende-verschlüsselt sind Chats mit Bots bei Telegram nicht.

Auf dem Weg zu Anthropic gibt es einen kleinen **Zwischenschritt auf deinem eigenen Server**: Er markiert den immer gleichen Anfang jeder Anfrage (Anweisungen und Werkzeug-Beschreibungen des Agenten), damit Anthropic ihn zwischenspeichert und nicht jedes Mal voll berechnet (Prompt-Caching — spart den Großteil der Kosten). Dieser Zwischenschritt reicht deine Anfrage nur weiter; er notiert nur Zahlen: wie viel Text verarbeitet wurde und welcher Assistent die Anfrage geschickt hat, nie was darin stand. Diese Zahlen legt er für 62 Tage in einer Datei auf deinem Server ab, und übernimmt sie jede Nacht sowie bei `/costs` in deine Datenbank (dort 13 Monate) — daraus entsteht die Kostenübersicht. Damit der Zwischenspeicher bei Anthropic nicht nach einer Stunde verfällt, behält er den immer gleichen Anfang (Anweisungen und Werkzeug-Beschreibungen, nie deine Gespräche) bis zu 24 Stunden nach der letzten Nutzung im Arbeitsspeicher und schickt ihn knapp jede Stunde (alle 55 Minuten) kurz an Anthropic. Abschalten: `LLM_GATEWAY_KEEPALIVE_HOURS=0` in `/etc/lifeagents/core.env`, dann `lifeagents update`. Deine Daten gehen dadurch an niemanden zusätzlich.

**Mit der [Start-App](start-app.html)** kommen beim Einrichten diese Abfragen dazu:

- **FritzBox-Weg:** Die App fragt einmal den Dienst `api.ipify.org` nach der öffentlichen IPv4-Adresse deines Anschlusses. Sie braucht die Antwort nur, um DS-Lite zu erkennen. Der Dienst gibt nur diese Adresse zurück, eine Anmeldung gibt es nicht, und die App wartet höchstens 4 Sekunden. Wie bei jedem Aufruf einer Webseite sieht der Dienst dabei deine öffentliche Adresse.
- **MyFRITZ!-Kennung:** Die App liest sie aus dem Zertifikat deiner FritzBox, im Heimnetz. Dabei geht nichts nach draußen.
- **Paperless:** Die App sucht ein vorhandenes Paperless nur in deinem eigenen Heimnetz.
- **Tunnel-Weg:** Tailscale sieht, dass Verbindungen zu deinem Rechner laufen (siehe [Tunnel → Grenzen](tunnel.html#grenzen)).

## Dokumente und Lebensläufe: nur über den bezahlten Tarif

Fotos von Kontoauszügen, hochgeladene Dokumente, deine Paperless-Dokumente und Lebensläufe sind besonders sensibel. Für deren Auswertung wird ausschließlich ein **bezahlter** Zugang verwendet (die Anthropic-Schnittstelle für alle Agenten — Belege, Lebensläufe, Dokumenten-Assistent und Gedächtnis-Vorschläge —, der kostenpflichtige Google-Gemini-Zugang nur für Sprachnachrichten), nie eine kostenlose Variante. Der Grund: Die Anbieter sichern für den bezahlten Zugang vertraglich zu (bei Anthropic in den [Commercial Terms](https://www.anthropic.com/legal/commercial-terms)), die eingereichten Daten **nicht** zum Trainieren ihrer Modelle zu verwenden — bei Gratis-Varianten gilt diese Zusage nicht. Eine Ausnahme liegt außerhalb dieses Systems: Fragen an die KI *in* Paperless (siehe [Dokumente](dokumente.html)) nutzen den Anbieter, den du in Paperless selbst eingestellt hast.

Paperless-Dokumente darf außerdem nur ein **erwachsenes** Haushaltsmitglied abfragen; was der Bot dort überhaupt sieht, bestimmen die Rechte des Paperless-Nutzers, mit dem er liest.

## Bestätigungsstufen im Haushalt

Jede Änderung an deinen Daten — eine neue Buchung, ein geändertes Konto, ein gelöschter Eintrag — muss erst per Knopfdruck (Inline-Button in Telegram) bestätigt werden, bevor sie wirklich gespeichert wird (Bestätigungs-Gate). Bei mehreren Haushaltsmitgliedern gibt es dabei vier Stufen, abgestuft nach Risiko:

- **Nur der Owner** darf es überhaupt anstoßen (z. B. Berater-Pläne ändern) — andere Mitglieder werden hart blockiert.
- **Vier-Augen-Prinzip:** ein Mitglied stößt es an, der Owner muss zusätzlich zustimmen (z. B. ein Konto ändern oder löschen).
- **Owner wird informiert:** ein Mitglied bestätigt selbst, der Owner bekommt nur eine Nachricht (z. B. eine neue Buchung anlegen).
- **Nur du selbst:** eigene Angaben über dich, zum Beispiel einen Eintrag in deinem Profil, bestätigst du allein. Der Owner bekommt dazu keine Nachricht.

```
Erika: Bitte lösch das Konto "Tagesgeld".
Bot:   (Bild) Konto löschen
       • Konto: Tagesgeld
       [🗑️ Löschen] [↩️ Behalten]
       [Als Text zeigen]
(Erika tippt auf „Löschen“ → der Owner muss zusätzlich zustimmen)
```

Wichtig: Eine einfache Textantwort entscheidet eine wartende Karte **nicht**. Willst du etwas ändern, tippe auf „Anpassen“ (beim Löschen auf „Behalten“) und schreib dann, was anders sein soll (mehr dazu auf [Chatten & Bestätigen](chatten-bestaetigen.html)).

## Wer darf welche Knöpfe drücken?

Auch die Karten, die der Assistent von sich aus schickt, haben Knöpfe: Job-Vorschläge des Karriere-Coachs mit 👍/👎, im Ernstfall die Aufgaben-Erinnerungen des Nachlass-Beraters mit „Erste Aufgabe erledigt" und „Erste Aufgabe streichen" (beide gelten für die oberste Aufgabe auf der Karte). Diese Knöpfe an den **eigenen** Karten darf jedes eingeladene Haushaltsmitglied selbst bedienen — die Job-Bewertung nur an der eigenen Karte, eine Notfall-Aufgabe jeder Erwachsene im Haushalt (damit der überlebende Partner im Ernstfall nicht blockiert ist; ein Kind ist von diesen Erwachsenen-Aktionen ausgeschlossen). Die **Verwaltungsknöpfe des Owners** dagegen — Beitritts-Anfragen freigeben oder ablehnen, jemanden sperren, die Erinnerungs-Automatik an- und ausschalten — bleiben allein beim Owner und sind für Mitglieder gar nicht erreichbar. Wer getippt hat, ermittelt das System dabei immer selbst neu; es verlässt sich nie auf eine mitgeschickte Angabe — so kann niemand einen fremden Knopf in fremdem Namen auslösen.

## Alles oder nichts beim Speichern

Jede Änderung läuft als **eine einzige, unteilbare Datenbank-Operation** (atomare Transaktion): entweder werden alle zugehörigen Schritte einer Buchung gespeichert, oder keiner. Ein halb geschriebener, kaputter Zustand ist damit ausgeschlossen — etwa bei einem Abbruch mittendrin.

## Backups sind doppelt verschlüsselt

Ein Backup ist mit einem etablierten Standardverfahren verschlüsselt (GPG, AES256) und lässt sich nur mit seinem Schlüssel öffnen. Den Schlüssel gibt es an zwei Stellen: in deiner eigenen Datenbank, damit die tägliche Sicherung von selbst läuft, und auf dem **Notfallblatt**, das du ausdruckst oder in deinem Passwort-Manager aufbewahrst, also außerhalb des Rechners. Nur damit öffnet sich eine Sicherung auf einem neuen Rechner. Im Chat und im Code steht er nie. Ein Wiederherstellen prüft vorher, welche Pakete/Tabellen überschrieben würden, und verlangt eine ausdrückliche Bestätigung, bevor irgendetwas gelöscht wird. Mehr unter [Sicherung & neuer Rechner](sicherung.html).

## Nur bekannte Personen kommen durch

Der Bot reagiert nicht auf jeden, der ihm schreibt. Nur Telegram-Konten, die zuvor per Einladungscode mit dem Haushalt verknüpft wurden (gepairt), erreichen die Agenten überhaupt. Schreibt jemand Unbekanntes, bekommt ausschließlich der Owner eine Benachrichtigung — die Nachricht selbst geht nirgendwo weiter.

## Eine Sicherheitslücke gefunden?

Melde sie bitte nicht öffentlich, sondern über den privaten Meldeweg, der in der Datei `SECURITY.md` im Projekt-Repository (auf Englisch) beschrieben ist — dort steht auch, welche Bereiche besonders sicherheitsrelevant sind.
