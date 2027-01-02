---
title: "Chatten & Bestätigen"
---

Du unterhältst dich mit deinem Assistenten wie mit einem Menschen: ganz normaler Fließtext, keine Befehls-Syntax, kein Auswendiglernen von Kommandos nötig (eine Handvoll fester Befehle wie `/start` gibt es trotzdem, dazu mehr auf der Seite [Befehle](befehle.html)). Du schreibst zum Beispiel „ich habe 50 Euro für Lebensmittel ausgegeben" oder „was hältst du von einer zweiten ETF-Sparrate?" — der Assistent leitet das automatisch an den passenden Spezialisten weiter (mehr dazu unter [So funktioniert's](so-funktionierts.html)).

## Jede Datenänderung zeigt vorher eine Bestätigungs-Karte

Sobald eine Nachricht wirklich etwas in deiner Datenbank verändern würde — eine neue Buchung, ein neues Konto, eine geänderte Sparrate — schreibt der Assistent **nicht sofort**. Er schickt dir zuerst eine Karte als Bild mit allen aufgelösten Werten, inklusive automatisch ergänzter Standardwerte, und wartet auf deine Bestätigung. Das ist bewusst so gebaut (technisch: ein Bestätigungs-Gate mit Maker-Checker-Prinzip) — niemand, auch keine Fehlinterpretation des Assistenten, bucht ungefragt etwas.

```
Assistent: (Bild) Ausgabe buchen
• Konto: Girokonto Erika
• Betrag: 50,00 €
• Kategorie: Lebensmittel
• Datum: 12.03.2026 (heute, Standard)

Ich buche das, sobald du auf „Buchen“ tippst.

           [ ✅ Buchen ]     [ ✏️ Anpassen ]
           [ ❌ Abbrechen ]  [ Als Text zeigen ]
```

Das bewirken die Knöpfe:

- **✅ Anlegen, Ändern oder Buchen:** Der Knopf sagt, was passiert. Alles wird in einem einzigen, unteilbaren Schritt gespeichert (technisch: eine Datenbank-Transaktion): entweder alles oder nichts.
- **✏️ Anpassen:** Es wird noch nichts gespeichert. Der Assistent fragt, was anders sein soll, und schickt dir eine neue Karte. Die übrigen Angaben bleiben, wie sie waren. Nur bei einem Eintrag aus dem Plan-Gespräch fragt er nicht, sondern lädt dich ein, die Änderung zu schreiben. Steht auf der neuen Karte dasselbe wie vorher, sagt sie das dazu („Unverändert: …“). Dann ist deine Änderung nicht angekommen: Tippe noch einmal auf „Anpassen“ und schreib sie anders.
- **❌ Abbrechen:** Es wird nichts gespeichert.
- **Als Text zeigen:** Du bekommst dieselbe Karte als Text mit denselben Knöpfen. Beim Monats-Check heißt der Knopf „Details zeigen“, und der Text enthält zusätzlich die Einzelheiten. Entschieden ist damit noch nichts.

Beim Löschen und Beenden heißen die Knöpfe **🗑️ Löschen** oder **⏹️ Beenden** und **↩️ Behalten**; „Anpassen“ gibt es dort nicht. Einzelne Karten haben einen eigenen ersten Knopf, zum Beispiel „⚠️ Risiko eingehen“.

Beantragt ein Haushaltsmitglied etwas, das du freigeben musst, steht oben auf deiner Karte „Antrag von …“, und du wählst zwischen dem Verb-Knopf und **❌ Antrag ablehnen**.

Das Bild malt ein kleines Programm auf deinem Rechner. Dauert das länger als 8 Sekunden, klappt es nicht oder steht auf der Karte ein ganzer Text zum Prüfen, kommt die Karte als Text mit denselben Knöpfen. Sehr lange Karten kommen als mehrere Bilder, die Knöpfe stehen dann unter dem letzten. Die Bilder lassen sich nicht weiterleiten und nicht speichern.

Der Tipp geht direkt über Telegram an deinen Server — es öffnet sich kein Browserfenster, und es klappt im WLAN genauso wie unterwegs. Danach verschwinden die Knöpfe, unter der Karte steht, was du gewählt hast, und die Antwort des Assistenten bestätigt, was gespeichert wurde. Nur die Person, an die die Karte ging, kann sie beantworten.

## Feste Texte in deiner Sprache

Der Assistent antwortet immer in der Sprache, in der du schreibst. Die **festen** Texte — Begrüßung, Bestätigungs-Karten, Knöpfe und ihre kurzen Rückmeldungen, die Übersicht unter `/help`, das `/onboarding`-Menü, Verbindungs- und Einladungs-Nachrichten, die Schalter für Erinnerungen — kommen dagegen in der Sprache, die für dich eingestellt ist: heute **Deutsch, English oder 한국어 (Koreanisch)**. Jede Person hat ihre eigene Einstellung. Schreibt zum Beispiel ein Haushaltsmitglied auf Englisch und bucht etwas, bekommt es die Karte auf Englisch, und du bekommst dieselbe Buchung zur Freigabe auf Deutsch. Beträge und Daten werden passend formatiert („1.234,50 €" bzw. „€1,234.50", „31.12.2026", „31/12/2026" bzw. „2026. 12. 31.").

Deine eigene Sprache wählst du bei der Installation (Vorauswahl Deutsch). Legst du im Chat eine neue Person an, schickt dir der Assistent danach eine Karte mit einem Knopf je Sprache; am Server geht es mit `lifeagents household add` (Auswahl am Ende). Jede Person kann ihre eigene Sprache jederzeit mit `/language` (oder `/sprache`) umstellen; du als Owner kannst sie für jede Person setzen. Verbindet sich ein Mitglied, das noch keine Sprache hat, bekommt es nach deiner Bestätigung die Auswahl-Karte; die Sprache seines Telegram-Programms ist darauf mit 👉 als Vorschlag markiert, gespeichert wird aber erst sein Tipp.

Das gilt auch für alles, was der Assistent **von sich aus** schickt: Erinnerungen (Zinsgutschriften, Monats-Check, Kurs- und Renten-Check, Nachlass-Aufgaben), Berater-Hinweise und Quartals-Berichte, Trigger-Meldungen, Lern-Vorschläge, neue Stellen und die Fehler-Warnung an den Owner. Jede kommt in der Sprache der Person, an die sie geht. Zahlen und Daten setzt immer das Programm ein, so kann sich dabei nichts verrechnen. Die Notfallmappe bekommt, wer sie anfordert, in der eigenen Sprache; deutsche Rechtsbegriffe (z. B. „Vorsorgevollmacht") bleiben deutsch, in English und 한국어 mit kurzer Erklärung in Klammern.

Die Knöpfe einer Erinnerung sagen direkt, was sie tun, z. B. „Ja, eintragen" / „Anderer Betrag". Nach deinem Tipp verschwinden sie, und eine kurze Ergebnis-Zeile bestätigt, was passiert ist (z. B. „24,00 € Zinsen auf Tagesgeld eingetragen") — klappt etwas nicht, sagt sie das, und du kannst im Chat nach dem Stand fragen.

## Listen als Bild

Fragst du nach einer ganzen Liste – Konten, Sparziele, Kredite, Versicherungen und Vorsorge oder Daueraufträge –, kommt sie als Bild: oben die Summe, je Eintrag eine Zeile mit Betrag, eine gelbe Marke, wo etwas fehlt. Darunter steht eine Zeile Text und der Knopf **„Als Text zeigen“**; ein Tipp schickt dieselbe Liste als normalen Text, den du kopieren und weiterleiten kannst. Fehlt bei Einträgen etwas, steht statt der Zeile die Nachfrage, ob ihr es ergänzt. Lange Listen kündigt der Bot kurz an (mit dem Knopf **„Alles als Text-Liste“**) und schickt dann je Gruppe ein Bild. Die Bilder lassen sich nicht weiterleiten und nicht speichern, auch nicht von dir. Das Bild malt ein kleines Programm auf deinem Rechner; klappt es einmal nicht, kommt die Liste automatisch als Text.

Eine Ausnahme: Das Befehls-Menü von Telegram (die Liste hinter „/") folgt der Sprache, auf die das Telegram-Programm eingestellt ist — Telegram lässt dieses Menü nur so steuern.

## Ein Charakter für den Bot

Mit `/persona` gibst du dem Bot einen Charakter: **🎩 Butler** (sehr höflich, siezt dich), **🎙️ Sportreporter** (aufgedreht wie im Live-Kommentar) oder **🧙 Weiser Meister** (ruhig, mit kleinen Weisheiten). Standard ist **🤖 Standard** ohne Charakter; im Menü führt der Knopf „↩️ Standard (ohne Charakter)" jederzeit dorthin zurück. Den Owner fragt schon die Installation danach; jede Person wählt ihren Charakter selbst, Haushaltsmitglieder starten im Standard. Der Charakter klingt in jeder Sprache passend, auf Koreanisch zum Beispiel als besonders förmlicher 집사 (Butler) oder als 도사 mit altertümlicher Sprache.

Jeder Charakter hat außerdem ein gezeichnetes Sticker-Set, der Standard einen kleinen Roboter. Ab und zu schickt der Bot einen davon vor seiner Antwort: „Hallo" auf eine reine Begrüßung, „Daumen hoch" nach einer bestätigten und gespeicherten Buchung, „Hmm" zu einer Datei und „Jubel", wenn die Einrichtung fertig ist. Höchstens ein Sticker alle 4 Stunden, bei ernsten Themen (Mahnung, Krankheit, Todesfall, Fehler) nie. Abschalten oder die Pause ändern: `lifeagents config set persona stickers_enabled false` bzw. `lifeagents config set persona sticker_cooldown_hours <Stunden>`.

Auf ein reines „Danke" (auch „Vielen Dank", „Thanks", ❤️) antwortet der Bot mit einem ❤️ an deiner Nachricht statt mit Text — dafür läuft keine KI. „Nein danke", „ja danke" oder eine Antwort auf eine Frage des Bots laufen ganz normal. Dieses ❤️ kommt immer.

Auch sonst zeigt der Bot mit kleinen Reaktionen an deiner Nachricht, dass er zuhört, mit und ohne Charakter:

- **👀** sofort an einem Foto oder Dokument: gesehen, ich lese es gerade. Das Zeichen bleibt stehen.
- **👌** an deiner Bitte, wenn du eine Buchung bestätigt hast und sie gespeichert ist, sofern der Bot dazu nicht schon einen Sticker schickt und keine weitere Antwort folgt.
- **❤️ 🎉 🙏 😁**, wenn deine Nachricht ein Gefühl trägt und keine Antwort braucht: Dank oder Lob ohne Frage („danke dir, super!"), Erleichterung („puh, endlich") oder nur ein Lachen. Dann ist die Reaktion die ganze Antwort. Schreibt der Bot eine Antwort, setzt er kein Zeichen daneben: am Handy sähe das wie ein Zähler an deiner Nachricht aus.

Gefühls-Reaktionen kommen nie bei ernsten Themen oder nach einem Fehler. Wer knapp und ohne Emojis schreibt, bekommt auch im Text keine Emojis. Abschalten: `lifeagents config set persona reactions_enabled false`.

Der Charakter ist bewusst nur ein **Rahmen**: Begrüßung, Smalltalk und Rückfragen spricht der Bot ganz in seinem Stil, vor einer Fach-Antwort steht höchstens ein fester kurzer Satz wie „Ich habe für Sie nachgesehen." Diese Sätze wechseln sich ab, manche nennen dich beim Vornamen, und die erste Antwort des Tages beginnt mit einem Gruß zur Tageszeit samt Vornamen, etwa „🎩 Guten Abend" beim Butler. Die Antwort selbst — Beträge, Daten, Namen, Warnungen — gibt der Bot immer Wort für Wort so weiter, wie der zuständige Assistent sie geschrieben hat; kein Sprachmodell formuliert sie unterwegs um, und der Rahmensatz bewertet sie nicht. Bei ernsten Themen (Trauer, Erbe, Gesundheit, akute Zahlungsnot, Fehler, oder wenn du dir Sorgen machst oder dich ärgerst) lässt der Bot den Charakter weg; normale Buchungen, Kontostände, gewöhnliche Beratung und ein normaler Kredit zählen nicht dazu. Feste Texte wie Bestätigungs-Karten, Knöpfe und Erinnerungen bleiben immer neutral, und was gespeichert wird, ist nie im Charakter-Ton geschrieben.

## „Denkt nach …" während längerer Antworten

Geht deine Nachricht an den Assistenten — Text, Sprachnachricht, Foto oder Dokument —, zeigt Telegram in deinem privaten Chat eine kleine „Thinking…"-Blase, bis die Antwort da ist. So siehst du, dass gearbeitet wird, auch wenn eine ausführliche Beratung etwas dauert. Feste Befehle wie `/help` antworten sofort und brauchen sie nicht. Der Assistent frischt die Blase alle paar Sekunden auf, sodass sie durchgehend stehen bleibt, bis die Antwort kommt — auch wenn das eine Minute oder länger dauert. Liegt eine Bestätigungs-Karte offen vor dir, pausiert die Blase, damit sie nicht über der Karte steht; nach deinem Tipp kommt sie zurück, bis der Assistent fertig ist. Mit der Antwort verschwindet sie.

## Die Schlüsselregel: erst tippen, dann schreiben

**Eine Textantwort erreicht eine wartende Bestätigungs-Karte nicht.** Solange eine Karte offen ist, bearbeitet der Bot deshalb keine neue Nachricht. Willst du etwas an der vorgeschlagenen Buchung ändern, tippe auf **✏️ Anpassen** und schreib danach, was anders sein soll. Hast du es schon vorher geschrieben, etwa „nein, 60 Euro", merkt sich der Bot den Text: Tippst du dann auf „Anpassen“, kommt die geänderte Karte meist ohne Rückfrage. Warte nach dem Tipp kurz die Antwort ab, bevor du weiterschreibst. Ohne Tipp läuft eine Karte nach einigen Minuten von selbst ab (dann gilt sie als abgebrochen). Eine abgebrochene oder abgelaufene Karte kommt nicht von selbst noch einmal: Der Assistent antwortet dir, und dieselbe Karte gibt es erst wieder nach deiner nächsten Nachricht.

## Eine Frage des Beraters darf warten

Fragt dich ein Berater etwas auf einer Karte und du schreibst danach über etwas anderes, antwortet der Bot nur auf dein neues Thema. Die Karte bleibt weiter oben stehen, und ihre Knöpfe gelten auch später noch. Willst du sie lieber mit Text beantworten, tippe auf der Karte auf den Knopf zum Ändern oder schreib dazu, worum es geht. Möchtest du beim Plan weitermachen, schreib einfach „weiter“: Dann schickt der Bot die Karte noch einmal nach unten. Von selbst hängt er sie nie an eine andere Antwort. Lässt du die Beratung länger liegen, erinnert er dich höchstens zweimal daran.

## Eine Nachricht am Morgen

Was dein Assistent dir von sich aus sagen möchte und was nicht eilt, sammelt er. Ab 10 Uhr kommt es zusammen in **einer** Nachricht, zum Beispiel „☀️ Drei Sachen warten auf dich, keine eilt.“ Zu jeder Sache steht ein Satz da, und jede hat einen eigenen Knopf. Tippst du ihn an, kommt genau diese Sache.

- Gibt es nur eine Sache, kommt sie direkt. Gibt es nichts Neues, kommt nichts.
- Bis zu drei Sachen stehen in der Nachricht, den Rest holst du mit einem Knopf.
- Schreibst du gerade mit dem Assistenten, wartet er, bis eine halbe Stunde Ruhe ist. War dein Server um 10 Uhr aus, kommt die Nachricht später, spätestens bis 20 Uhr.
- In der Nachricht stehen fehlende Kontoauszüge und Renteninformationen, Aufgaben bei deiner Bank, gestiegene Preise, ein neuer Abbuchungstag, eine Frage zur Kreditkarte, ein [Dauerauftrag zum Ausgleich](monats-check.html#dauerauftrag-zum-ausgleich), der nicht mehr passt, ein Kredit, der bald endet, eine angefangene Einrichtung oder Beratung, Zinsen zum Eintragen, fehlende Kurse, Hinweise zu deinem Plan und sein nächster Schritt, fehlende Vorsorge-Dokumente, neue Stellen, Vorschläge, was sich der Assistent merken könnte, Neues zu Haushaltsmitgliedern und Fehler, die nicht eilen.
- Dieselbe Sache kommt frühestens nach einer Woche wieder. Nur an eine Aufgabe bei deiner Bank erinnert er früher, wenn sie bald gelten soll.
- Dringendes wartet nicht darauf, zum Beispiel „Konto wird knapp“ oder eine Frist.

Einzelne Erinnerungen abschalten oder alles pausieren geht mit `/reminders`.

## Weitere Button-Arten

Nicht jeder Button ist eine Buchungs-Bestätigung:

- **👍 / 👎** hinter der Nummer einer vorgeschlagenen Stelle (vom Karriere-Coach, siehe [Karriere-Coach](karriere-coach.html)) — reines Feedback, mit dem der Assistent lernt, welche Stellen zu dir passen.
- **Cron ein/aus** — ein Knopf zum Abschalten einer wiederkehrenden Erinnerung oder eines automatischen Checks (z. B. „Plan-Hinweise abschalten" oder „🔕 Solche Erinnerungen abschalten"). Wieder anschalten geht mit `/reminders`: Das Menü zeigt alle Erinnerungen mit Zeitplan und einem An/Aus-Knopf.
- **Lern-Loop-Einzelbestätigung** — schlägt der optionale tägliche Lern-Check (siehe [Monitor & Guide](monitor-guide.html)) etwas vor, das er sich dauerhaft merken will, kommt das als Liste mit der Morgen-Nachricht. Du bestätigst jede Nummer einzeln, nie alles auf einmal.

## Anhänge: Foto, PDF und Sprachnachricht

Schickst du ein Foto oder PDF, entscheidet der Assistent anhand des Inhalts, wer es bekommt: ein Kontoauszug oder eine Versicherungspolice geht an den Buchhalter, ein Lebenslauf an den Karriere-Coach. Mehrere Dateien auf einmal, zum Beispiel ein Album, laufen als ein Vorgang mit einer Antwort; eine Datei ohne Endung im Namen wird an ihrem Inhalt erkannt. Sprachnachrichten werden zuerst automatisch in Text umgewandelt (transkribiert) und dann ganz normal wie eine getippte Nachricht behandelt.

Leitest du eine Datei **mit Kommentar** weiter, schickt Telegram Datei und Kommentar als zwei getrennte Nachrichten. Der Assistent wartet deshalb nach jeder Nachricht kurz (etwa 1,5 Sekunden) und behandelt Text und Datei, die zusammen ankommen, als **eine** Nachricht: Der Kommentar wird zur Bildunterschrift. So gibt es eine Antwort und höchstens eine Bestätigungskarte. Schickst du mehrere Dateien auf einmal, gehören auch sie mit dem Kommentar zu diesem einen Vorgang. Befehle wie `/help` und Sprachnachrichten warten nicht.
