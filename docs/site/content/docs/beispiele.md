---
title: "Beispiele"
---

Die beste Art, das System zu verstehen, ist es in Aktion zu sehen. Hier sind elf typische Unterhaltungen mit dem Bot — alle Namen, Beträge und Treffer sind erfunden, und die Bot-Antworten sind sinngemäß und gekürzt wiedergegeben (der genaue Wortlaut im Chat kann abweichen). Wie das Bestätigen per Knopf genau funktioniert, erklärt [Chatten & Bestätigen](chatten-bestaetigen.html); die einzelnen Fähigkeiten im Detail stehen bei [Buchhalter](buchhalter.html), [Finanzberater](finanzberater.html), [Monitor & Guide](monitor-guide.html), [Karriere-Coach](karriere-coach.html) und [Nachlass & Vorsorge](nachlass-berater.html).

## Eine Ausgabe buchen

Eine kurze Nachricht reicht — der Buchhalter (`agent.finance`) löst Konto und Betrag auf und legt dir die fertige Buchung zur Prüfung vor, bevor irgendetwas gespeichert wird.

```
Erika: Habe eben 45 Euro für Lebensmittel bei Rewe bezahlt

Bot: (Bild) Ausgabe buchen
     • Konto: Girokonto
     • Betrag: -45,00 €
     • Kategorie: Sonstiges
     • Datum: 02.07.2026
     [✅ Buchen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]

Erika: [tippt ✅ Buchen]

Bot: Gebucht: -45,00 € auf Girokonto.
     Neuer Saldo: 1.205,00 €.
```

## Depotauszug fotografieren → Sammel-Import

Statt jedes Konto einzeln zu diktieren, kann Erika ein Foto oder PDF schicken, etwa einen Depotauszug, eine Police oder eine Renteninformation (einen Kontoauszug gleicht der [Monats-Check](monats-check.html) ab, siehe unten). Der Buchhalter liest die Werte per Bilderkennung heraus (Vision) und schickt sofort **eine** Bestätigungs-Karte für das ganze Paket. Darauf steht jeder Eintrag mit allen Feldern, genau wie beim einzelnen Anlegen.

```
Erika: [sendet Foto "Depotauszug_Oktober.pdf"]

Bot: (Bild) Diese Einträge übernehmen

     • Einträge: 2

     Depot-Position: VWCE
     • Wertpapier: VWCE (ISIN IE00BK5BQT80)
     • Bezeichnung: Vanguard FTSE All-World
     • Depot: Testbroker Depot
     • Verrechnungskonto: Testbroker Cashkonto
     • Stück: 42
     • Kurs: 98,10 €
     • Order-Gebühr: 0,00 €
     • Anlageklasse: —
     • Buchung: Schon vorhanden, nur eintragen (es wird nichts abgebucht)
     • Datum: 22.10.2026

     Depot-Position: …

     Bei einem Fehler wird nichts gespeichert, auch kein Teil.
     [✅ Buchen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]

Erika: [tippt ✏️ Anpassen] Bei VWCE sind es 44 Stück, nicht 42

Bot: Neue Karte: (Bild) Diese Einträge übernehmen … mit 44 Stück

Erika: [tippt ✅ Buchen]

Bot: 2 Depot-Positionen übernommen. Kurs gefunden: VWCE 98,10 € (Stand heute).
     Für die zweite Position finde ich noch keinen Kurs – soll ich die Börse heraussuchen?
```

Ob ein Kurs gefunden wurde, sagt der Bot nach jedem Kauf, jeder Korrektur, jedem Import und jeder Sparplan-Ausführung. Bleibt eine Position ohne Kurs (oder kommt seit über einer Woche keiner mehr), steht das in der [Nachricht am Morgen](chatten-bestaetigen.html), auch ohne Finanzplan. Gesucht wird erst, wenn du es willst:

```
Bot: 📉 Beispiel Welt-Fonds: Ich finde noch keinen Kurs. Deshalb kenne ich den heutigen Wert nicht.
     [Neuen Kurs suchen lassen]

Erika: [tippt Neuen Kurs suchen lassen]

Bot: 📉 Für Beispiel Welt-Fonds habe ich einen passenden Kurs gefunden: 12,40 €. Soll ich ihn ab jetzt nutzen?
     [✅ Diesen Kurs nutzen]  [In 7 Tagen erinnern]

Erika: [tippt ✅ Diesen Kurs nutzen]

Bot: 📈 Beispiel Welt-Fonds steht jetzt bei 12,40 € (Stand 27.10.2026).
```

Vorgeschlagen wird nur eine Notierung, deren Kurs zum bisherigen Kurs bzw. zum Einstand passt. Findet Yahoo über die ISIN nichts Passendes, sucht der Bot per Websuche nach dem Börsen-Kürzel und prüft jeden Fund, bevor er ihn anbietet. Fehlt der Kurs weiter, erinnert er dich nach 7 Tagen wieder; abschalten lässt sich der Kurs-Check unter `/reminders`.

Bei sehr vielen Einträgen passt die Karte nicht in eine Telegram-Nachricht. Dann kommt sie in mehreren Teilen („Teil 1/3 …“), die Knöpfe hängen am letzten Teil.

**Vermögensübersicht ohne Kürzel und Einstand.** Manche Übersichten (z. B. von Trade Republic) drucken je Position nur die ISIN und den heutigen Kurs. Das reicht: Die ISIN ist dann die Kennung, und den Kurs holt sich das System selbst. Nur den Einstand (was du bezahlt hast) kann das Dokument nicht liefern. Dann fragt der Bot einmal für alle Positionen nach:

```
Bot: Bei beiden Positionen fehlt der Einstand: Beispiel Technik AG (2,345678 Stück)
     und S&P 500 (Acc) (20,123456 Stück). Wie hoch war jeweils dein Einstand, je Stück oder gesamt?

Erika: Beispiel Technik 150 € gesamt, S&P 48,20 je Stück
```

Danach kommt die Karte. Das Depot ordnet der Bot über die gedruckte Depotnummer bzw. den Depot-Inhaber zu, nicht über den Namen. Kennt ein Depot seine Nummer noch nicht, speichert der Import sie mit, und die Karte sagt das ausdrücklich. Steht dort ein falsches Depot, tippe „Anpassen“.

**Kurs nur in Fremdwährung.** Findet die Kurssuche für eine ISIN keine Euro-Notierung (etwa eine Aktie, die nur an der Nasdaq in US-Dollar gehandelt wird), nimmt sie die Fremdwährungs-Notierung, sofern der Kurs zu deinem Einstand passt. Die Karte sagt es dazu („der Kurs kommt in USD und wird für die Übersicht in € umgerechnet“). Deine Position bleibt in Euro, der Wechselkurs wird sofort mit abgeholt.

**Cash-Stand der Übersicht.** Druckt die Übersicht auch das Guthaben des Verrechnungskontos („Cash … zum 23.10.“), wird es nicht als neues Konto angelegt. Nach der Import-Karte kommt eine zweite Karte, die den Saldo dieses Kontos zum gedruckten Datum abgleicht:

```
Bot: (Bild) Kontostand bestätigen
     • Konto: Cashkonto Mia
     • Bisher hier gespeichert: 2.921,43 €
     • Bestätigter Saldo: 2.871,43 €
     • Unterschied: −50,00 € (ich passe meinen Stand an)
     • Datum: 23.10.2026
     [✅ Buchen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]
```

Würde der Abgleich offene Sparplan- oder Dauerauftrags-Ausführungen bis zu diesem Datum als erledigt markieren, steht die Anzahl als Hinweis auf der Karte. Ist das Konto im selben Import neu, gehört der Stand als Eröffnungssaldo in die Konto-Zeile.
## Steuerbescheid schicken → Zahlung eingeplant

```
Erika: [sendet "Steuerbescheid_2025.pdf"]

Bot: (Bild) Steuerbescheid übernehmen

     • Steuerjahr: 2025
     • Für: Erika
     • Bescheid vom: 08.03.2027
     • Steuer laut Bescheid: 9.892,00 € (mit Soli und Kirchensteuer)
     • Schon bezahlt: 8.650,00 €
     • Nachzahlung: 1.242,00 €
     • Fällig am: 12.04.2027
     • Eingeplant auf deinem Konto: Lindenbank Giro
     • Einspruch möglich bis: 12.04.2027

     Ich plane die Nachzahlung für dich ein. Bitte überweise 1.242,00 € bis 12.04.2027 selbst.
     [✅ Bescheid übernehmen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]

Erika: [tippt ✅ Bescheid übernehmen]

Bot: Der Bescheid ist gespeichert, die Nachzahlung von 1.242,00 € ist für den 12.04.2027 eingeplant.
```

Was bei einer Erstattung oder bei Vorauszahlungen passiert, steht beim [Buchhalter](buchhalter.html).

## Monats-Check: Kontoauszug statt Einzelbuchungen

Einmal im Monat erinnert der Bot an den Kontoauszug. Erika schickt das PDF aus dem Online-Banking; der Buchhalter erkennt das Konto an der IBAN, hakt die geplanten Zahlungen ab und bucht den Rest als eine Summe. Einzeln merkt er sich nur größere Ausgaben ab 100 €.

```
Bot: (Bild) Monats-Check · 1 Konto · Bitte schick mir hier im Chat:
     🏦 Girokonto · Kontoauszug für Oktober 2026
     Mir fehlt der neueste Kontoauszug für „Girokonto“, schick ihn mir bitte hier im Chat.
     [Als Text zeigen]  [Solche Erinnerungen abschalten]

Erika: [sendet "Kontoauszug_Oktober.pdf"]

Bot: (Bild) Monats-Check Girokonto
     • Zeitraum: 01.10.–31.10.2026
     • Anfang: 1.250,00 € · Ende: 1.410,00 €
     Wird abgehakt: Gehalt +2.800,00 € · Miete -950,00 € · Strom -92,00 € (Plan 85,00 €)
     Nicht im Auszug: Fitnessstudio -29,00 € (trage ich nicht ein)
     Alltagsausgaben: -1.598,00 €
     [✅ Buchen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]

Erika: [tippt ✅ Buchen]

Bot: Gebucht, Girokonto steht auf 1.410,00 €. Bis zum Gehalt am 01.12.
     reicht es: tiefster Stand etwa 310 € am 30.11.
     Fitnessstudio kam diesen Monat nicht – gekündigt?
```

## Frage an den Finanzberater: Allokations-Drift

Der Finanzberater (`agent.finance_advisor`) bucht nichts selbst — er liest den echten Depot-Stand aus der Datenbank und vergleicht ihn mit dem hinterlegten Plan (Ziel-Aufteilung, "target allocation").

```
Max: Wie sieht meine Aktienquote gerade im Vergleich zum Plan aus?

Bot: Dein Plan sieht 60 % Aktien-ETF vor (Korridor 55–65 %).
     Aktuell liegt der Anteil bei 68 % — außerhalb des Korridors,
     weil die Kurse zuletzt gestiegen sind.
     Empfehlung: einen Teil in Anleihen oder Cash umschichten,
     um wieder in den Zielkorridor zu kommen. Ich buche das nicht
     selbst — sag Bescheid, dann übernimmt der Buchhalter das.
```

## Sparziel-Tempo prüfen

Ob ein Sparziel im Plan liegt, rechnet die Datenbank aus (erwarteter Fortschritt vs. tatsächlicher, "pace drift") — der Finanzberater liest das Ergebnis nur vor.

```
Erika: Schaffe ich mein Sparziel "Weltreise" bis Ende 2027 noch?

Bot: Ziel: 6.000,00 € bis 31.12.2027. Aktueller Stand: 2.100,00 €.
     Nach Zeitplan solltest du bei 2.600,00 € stehen — du liegst
     also leicht zurück. Bei gleichbleibender Sparrate wäre das
     Ziel erst im März 2028 erreicht.
     Um wieder im Plan zu sein, müsstest du die monatliche Rate
     um rund 35,00 € erhöhen. Sag Bescheid, dann passt der
     Buchhalter die Rate an.
```

## Einen Monitor-Trigger anlegen — und einen Alarm erleben

Der Monitor (`agent.monitor`) überwacht einen einzelnen Wert und meldet sich, sobald eine Schwelle erreicht ist. Anlegen läuft im Dialog (Werte/Einheit klären, dann Bestätigung mit Live-Wert); ausgelöst wird später automatisch.

```
Max: Sag mir Bescheid, wenn der Ölpreis unter 60 Euro
     pro Barrel fällt

Bot: Verstanden: Ölpreis in Euro pro Barrel, Alarm bei
     Unterschreiten von 60,00 €, Prüfung einmal täglich.
     Aktueller Testwert: 64,00 €.
     (Bild) Neue Überwachung anlegen
     • Name: Ölpreis-Alarm
     • Bedingung: Wert höchstens 60 €
     • Prüfrhythmus: täglich
     [✅ Anlegen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]

Max: [tippt ✅ Anlegen]

Bot: Ich passe jetzt auf den Ölpreis auf und schaue morgen das erste Mal nach.

— einige Wochen später —

Bot: • Ölpreis-Alarm: 58,7 €. Du wolltest Bescheid bei höchstens 60.

Max: Lohnt sich jetzt ein Kauf?

Bot: (der Finanzberater übernimmt) Dein Plan sieht 5 % Rohstoffe vor,
     aktuell hältst du 3 % — ein Kauf würde die Lücke schließen.
     Nenn mir einen Betrag, dann rechne ich ihn für dich durch.
```

Beachte den nahtlosen Wechsel: Die Nachfrage geht automatisch an den [Finanzberater](finanzberater.html) — du musst niemanden „anrufen", der Verteiler erkennt, dass jetzt Beratung gefragt ist.

## Onboarding starten

Nach der Einrichtung führt der Guide (`agent.guide`) Schritt für Schritt durch die Grunddaten — Details zu allen Befehlen stehen bei [Befehle](befehle.html).

```
Erika: /onboarding

Bot: Dein Onboarding – 0 von 11 erledigt
     ◻ Haushalt & Personen
     ◻ Finanzen (0/7)
     ◻ Karriere (0/3)
     👉 Als Nächstes: Haushalt & Personen
     [👉 Weiter: Haushalt & Personen]
     [👉 Haushalt & Personen] [Finanzen (0/7)] [Karriere (0/3)]

Erika: [tippt "Weiter"]

Bot: Los geht's mit den Haushalts-Basisdaten. Wie heißt du?

Erika: Erika

Bot: Wann bist du geboren?

Erika: 12.03.1985

Bot: Danke! Als Nächstes: dein monatliches Netto-Einkommen?
```

## Neue Stellen mit Feedback

Der werktägliche Stellen-Scan des Karriere-Coachs (`agent.career_advisor`) sammelt passende Treffer. Sie kommen als eine Liste mit der Morgen-Nachricht, mit 👍/👎 hinter jeder Nummer und dem Knopf „Job-Vorschläge abschalten“ — ein Daumen-runter mit Begründung schärft künftige Treffer.

```
Bot: 💼 2 neue Stellen für dich

     1. Data Analyst (m/w/d), Beispiel GmbH, Leipzig
     Passt zu deiner Erfahrung mit SQL. Zur Anzeige

     2. BI Developer (m/w/d), Muster AG, Leipzig
     Passt nicht ganz zu dir, könnte aber spannend sein. Zur Anzeige

     Tippe 👍 oder 👎 hinter der Nummer, dann lerne ich, was zu dir passt.
     Schreib mir gern auch, warum.

     [Nr. 1 👍]  [Nr. 1 👎]
     [Nr. 2 👍]  [Nr. 2 👎]
     [Job-Vorschläge abschalten]

Max: [tippt „Nr. 1 👎“]

Bot: Magst du kurz sagen, warum sie nicht passt?

Max: Zu viel Reisetätigkeit

Bot: Verstanden, ich merke mir: möglichst reisearme Stellen.
     Das fließt in die nächsten Treffer mit ein.
```

## Notfall-Register: Lücken sehen und schließen

Der Nachlass-Berater (`agent.estate_advisor`) führt das Notfall-Register des Haushalts. Er stützt sich immer auf das, was schon erfasst ist, benennt offene Lücken von selbst (nur bei Erwachsenen) und speichert erst nach deiner Bestätigung — niemals Passwörter, nur den Fundort.

```
Erika: Welche Vorsorge-Dokumente fehlen uns eigentlich noch?

Bot: Stand deines Notfall-Registers:
     ✅ Patientenverfügung (Erika, notariell, im Ordner „Vorsorge")
     ⬜ Vorsorgevollmacht — noch offen
     ⬜ Testament — noch offen
     Am wichtigsten wäre die Vorsorgevollmacht: Ohne sie darf im
     Ernstfall nicht automatisch dein Partner für dich entscheiden —
     dann bestellt das Gericht einen Betreuer.

Erika: Stimmt. Trag schon mal ein: Mein Testament liegt notariell
       vor, im Zentralen Testamentsregister eingetragen, im Ordner
       „Vorsorge" im Arbeitszimmer.

Bot: (Bild) Vorsorge-Dokument eintragen
     • Typ: Testament
     • Form: notariell
     • Register: Zentrales Testamentsregister (ZTR)
     • Fundort: Ordner „Vorsorge", Arbeitszimmer
     [✅ Anlegen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]

Erika: [tippt ✅ Anlegen]

Bot: Angelegt. Offen bleibt jetzt noch die Vorsorgevollmacht —
     sag Bescheid, wenn du sie hast.
```

## Im Ernstfall begleitet werden

Stirbt ein Mensch im Haushalt oder wird er handlungsunfähig, wechselt der Nachlass-Berater in den Ereignisfall-Modus: erst Mitgefühl, dann **eine** nächste Aufgabe — mit Fristen, die die Datenbank taggenau berechnet (nie das Sprachmodell). Direkt erreichbar ist er dafür auch über den Befehl `/notfall`.

```
Erika: Mein Mann ist heute gestorben.

Bot: Das tut mir sehr leid, Erika. Lass es uns gemeinsam angehen —
     einen Schritt nach dem anderen, du musst dir nichts merken.
     Der erste und wichtigste Schritt: die ärztliche
     Todesbescheinigung (den Totenschein) ausstellen lassen — ohne
     sie geht es nicht weiter. Habt ihr schon einen Arzt gerufen?

Erika: Ja, der Hausarzt war da.

Bot: Gut. Dann als Nächstes — und das ist zeitkritisch: Eure
     Unfallversicherung hat laut Register eine Meldefrist von
     48 Stunden. Den Kontakt habe ich hinterlegt. Soll ich dir die
     nötigen Angaben heraussuchen?
     (Die Sterbefallanzeige beim Standesamt ist bis zum 3. Werktag
     fällig — die übernimmt meist der Bestatter. Darum kümmern wir
     uns gleich danach.)
```

## Sprachnachricht statt Tippen

Sprachnachrichten werden zuerst automatisch in Text umgewandelt (Transkription) und dann wie eine normale Nachricht behandelt.

```
Erika: [sendet Sprachnachricht, 4 Sekunden]

Bot: (Bild) Ausgabe buchen
     • Konto: Girokonto
     • Betrag: -12,00 €
     • Kategorie: Sonstiges
     • Datum: 02.07.2026
     [✅ Buchen]  [✏️ Anpassen]
     [❌ Abbrechen]  [Als Text zeigen]
```
