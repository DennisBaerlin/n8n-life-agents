---
title: "Übersicht (Mini-App)"
---

Links neben dem Eingabefeld im Chat mit dem Bot sitzt der Knopf **„📊 Übersicht“**. Ein Tipp darauf öffnet direkt in Telegram eine kleine App (Telegram-Mini-App), die deine Finanzen auf einen Blick zeigt: ohne Frage an den Bot, ohne Warten auf eine Antwort.

![Die Übersicht im hellen Telegram-Design: Vermögen des Haushalts, Besitz nach Anlageart, Schulden und ein aufgeklapptes Kind (Beispielwerte)](/img/app-uebersicht-hell.png) ![Dieselbe Übersicht im dunklen Telegram-Design (Beispielwerte)](/img/app-uebersicht-dunkel.png)

*Beispielbilder mit erfundenen Werten. Hell oder dunkel folgt deiner Telegram-Einstellung.*

## Was du siehst

Unten wechselst du über Reiter zwischen den Bildschirmen. Ein Bildschirm, zu dem es für dich nichts gibt, erscheint gar nicht erst.

Steht irgendwo **„unvollständig – ein Kurs oder Wechselkurs fehlt“**, fehlt für einen Betrag der aktuelle Kurs. Die Summe ist dann zu niedrig, bis der Kurs da ist.

Rechnet ein Reiter einen Betrag in fremder Währung in Euro um, steht ganz unten klein **„Wechselkurse: Rates By Exchange Rate API“** mit einem Link zum Anbieter der Tageskurse. Den Hinweis verlangen dessen Nutzungsbedingungen; bei Beträgen nur in Euro erscheint er nicht.

Zeilen mit einem kleinen Pfeil nach unten **klappen beim Antippen auf** und zeigen mehr Einzelheiten, ein zweiter Tipp klappt sie wieder zu. So bleibt die Liste kurz, und die Details sind trotzdem einen Tipp entfernt. Steht neben einer Überschrift „zusammen …“, ist das die Summe dieses Abschnitts.

Überall gilt dieselbe Bildsprache:

- **Rechts steht immer der Betrag**, um den es in der Zeile geht (Kontostand, Gespartes, Restschuld, Monatsbetrag).
- **Eine farbige Markierung heißt: hier gibt es etwas zu tun.** Gelb oder rot sagt kurz, was los ist; wie viel fehlt oder ab wann, steht beim Aufklappen. Grau sagt, was fehlt und wer es beheben kann. Ist alles in Ordnung, steht gar nichts da; grün ist allein der Satz „Alles in Ordnung“ oben auf der Startseite.
- **Ein Balken zeigt den Weg zu einem Zielbetrag**, blau ohne Wertung; gelb oder rot nur zusammen mit einer Markierung. Ist das Ziel erreicht, ist er voll.
- **Ein kleiner Pfeil mit Betrag** (↑/↓) zeigt eine Veränderung, etwa den Gewinn seit dem Kauf. Er ist Information, keine Warnung.
- **Vor Konten, Krediten und Depots steht ihr Zeichen** auf einer kleinen Kachel, dasselbe wie im Chat. Das Kürzel an der Kachel-Ecke ist die Bank, etwa „NB“ für eine Nordbank; ausgeschrieben steht sie beim Aufklappen auf der Seite Konten und auf der Seite Depot (bei „Rendite je Depot“ und „Depots der Kinder“). Jede Kachel mit eingetragener Bank trägt das Kürzel, auch wenn der Name die Bank schon nennt. Bei einem Kredit ist es der Kreditgeber; auf der Seite Kredite heißt die Zeile beim Aufklappen deshalb „Kreditgeber“.
- **Ein grauer Satz unter einer Überschrift** erklärt den ganzen Abschnitt.
- **Daten in den nächsten Monaten stehen ohne Jahr** („23.11.“); weiter entfernte mit Jahr.

### Übersicht

Die Seite beantwortet: Was haben wir, was schulden wir? Kontostände stehen auf der Seite Konten.

- **Vermögen Haushalt:** alles, was dem Haushalt gehört, Kredite schon abgezogen. Darunter steht, wie viel Besitz und wie viel Schulden das sind. Das Vermögen der Kinder zählt hier **nicht** mit.
- **Schnell verfügbar:** woran du kurzfristig kommst: Konten, P2P und Wertpapiere, jeweils mit dem Anteil am gesamten Besitz als Zahl und Balken.
- **Langfristig gebunden:** was du nicht kurzfristig zu Geld machen kannst: Immobilien, Altersvorsorge und Festgeld.
- Aufgeklappt zeigt jede dieser Zeilen, woraus sie besteht: die einzelnen Konten, Depots, Immobilien oder Verträge mit ihrem Wert, der größte zuerst.
- Neben einer dieser Überschriften steht „zusammen …“, sobald der Abschnitt mehrere Zeilen hat und die Summe nicht schon dieselbe Zahl wie oben ist.
- **Schulden:** die Kredite als positiver Betrag (dieselbe Zahl wie auf der Seite Kredite). Ein Tipp darauf öffnet die Seite Kredite. Ist ein Konto überzogen, steht es hier als „Überzogene Konten“.
- **Verlauf:** „Vermögen seit 05.10.“ mit der Veränderung bis heute (etwa „+3.565,25 €“). Aufgeklappt zeigt eine Linie, wie sich das Vermögen Haushalt Tag für Tag entwickelt hat, an beiden Enden Datum und Betrag. Die Zahl dafür hält der Bot einmal am Tag fest; der Abschnitt erscheint, sobald das mindestens zwei Wochen lang geschehen ist, und reicht höchstens ein Jahr zurück. Fehlt an einem Tag ein Wechselkurs, fehlt dieser Tag in der Linie; fehlt heute einer, steht kein Verlauf da. Das Vermögen der Kinder zählt nicht mit; ein Kind sieht den Verlauf seines eigenen Vermögens.
- **Vermögen der Kinder:** für jedes Kind sein eigenes Vermögen, neben der Überschrift „zusammen …“ (ab zwei Kindern). Aufgeklappt siehst du, woraus es besteht (Konten, Wertpapiere usw.).

### Konten

Die Seite beantwortet: Steht genug auf jedem Konto, und was bewegt sich im nächsten Monat? Jedes Konto des Haushalts hat einen eigenen Abschnitt, geordnet nach Kontoart: erst Girokonten, dann Tagesgeld-, Spar- und Verrechnungskonten, dann Festgeld und P2P; darin gemeinsame Konten vor den eigenen. Ein Konto mit gelbem oder rotem Hinweis bleibt an seinem Platz; die Markierung und der Hinweis auf der Startseite zeigen es. Die Konten der Kinder stehen hier nicht (ihr Stand steht unter „Vermögen der Kinder“, ihre Sparpläne auf der Seite Ziele). Ein Konto ohne Geld und ohne Zahlungen erscheint nicht.

Jedes Konto hat dieselben vier Zeilen:

- **Stand heute:** der Kontostand. Liegt auf dem Konto Geld für Sparziele, steht darunter „davon … frei“. Ist mehr für Ziele verplant, als auf dem Konto liegt, steht daneben gelb „überplant ⓘ“. Aufgeklappt: zuerst, wie viel zu viel verplant ist und was du tun kannst, dann wie viel für Ziele zurückgelegt ist (auch 0 €), wem das Konto gehört („Gemeinsam“ für Haushaltskonten) und von wann der letzte Kontoauszug ist („noch keiner“, solange ein Girokonto keinen hat).
- **Tiefster Stand** bzw. **Reicht bis:**
  - Ohne Kontoauszug steht beim Girokonto „Tiefster Stand —“; aufgeklappt steht, was fehlt: „Für eine Vorschau fehlt noch ein Kontoauszug – schick einen im Chat.“
  - Geht von einem Sparkonto nichts ab, steht dort „Reicht · nichts geht ab“.
  - Für Konten mit Kontoauszug (siehe [Monats-Check](monats-check.html)): der tiefste Stand vor dem nächsten Geldeingang. Rot „unter Puffer ⓘ“, sonst nichts: Es gibt nur diese eine Grenze, über dem Puffer ist alles in Ordnung. Ein Konto, von dem nichts abgeht oder auf dem laut Kontoauszügen keine Alltagsausgaben anfallen (etwa ein Verrechnungskonto, von dem nur ein Sparplan oder Dauerauftrag abbucht), hat keinen Standard-Puffer: Dort warnt nur ein Minus, und die Puffer-Zeile entfällt. Einen selbst gesetzten Puffer behält das Konto weiter. Kennt der Bot die Alltagsausgaben noch nicht (noch kein Kontoauszug), gilt der Standard von 250 €. Ist der letzte Auszug älter als 45 Tage, steht statt einer Zahl „–“ und gelb „neuer Kontoauszug ⓘ“, denn mit einem so alten Auszug wäre die Rechnung falsch. Aufgeklappt steht zuerst die Erklärung und was du tun kannst, dann die Rechnung, die genau den tiefsten Stand ergibt: Stand am …, gebucht seit …, feste Abgänge, feste Eingänge, der Alltag, „Tiefster Stand am 24.11.“ als Ergebnis, der Puffer, der nächste Geldeingang und bei einem roten Konto ein Umbuchungs-Vorschlag. Den Puffer stellst du je Konto im Chat ein: „Auf dem Girokonto sollen immer mindestens 400 € bleiben.“ Der Weg dorthin ist der Knopf **„Puffer ändern“** rechts an der Puffer-Zeile: Ein Tipp darauf öffnet den Chat, im Eingabefeld steht schon „Ich möchte den Puffer für Erlenkasse Giro ändern.“ (funktioniert wie „Im Chat fragen“, siehe unten). Der Bot fragt dich nach dem neuen Betrag; gesetzt wird er erst, wenn du die Bestätigungs-Karte tippst.
  - Die **Alltag-Zeile** in dieser Rechnung sagt, woher der Betrag kommt: „Alltag geschätzt (≈ 62 € pro Tag × 29 Tage)“ aus deinen Kontoauszügen, „vorläufig“, solange noch keine sechs Monate zusammen sind, oder „Alltag, für dieses Konto festgelegt“. Zählen noch keine zwei Monate Kontoauszüge (der allererste zählt nie mit), steht dort 0,00 € mit einem Hinweis; der tiefste Stand kann dann in Wirklichkeit niedriger sein. Tippst du auf den Knopf **„Alltag ändern“**, fragt der Bot im Chat nach dem Weg, mit zwei Knöpfen: „Betrag festlegen“ (einen Betrag im Monat) oder „Schätzen lassen“ (zurück zur Schätzung). Du kannst den Betrag auch gleich schreiben. Wie geschätzt wird, steht beim [Monats-Check](monats-check.html).
  - Für Spar- und Verrechnungskonten, von denen Sparpläne oder Daueraufträge abgehen: **„Reicht bis 04.2027“**, der Monat, in dem das **freie** Geld aufgebraucht ist, darunter, was im Monat abgeht und reinkommt. Geld, das dort für Sparziele zurückliegt, zählt nicht als frei. Daneben gelb (oder rot, wenn es schon in den nächsten Monaten so weit ist) „Monatsminus ⓘ“; aufgeklappt steht, wie viel im Monat mehr abgeht als reinkommt. Reicht das Geld länger als die geprüften zwei Jahre, steht dort „Reicht über 10.2028 hinaus“ ohne Markierung. Dasselbe Urteil steht auf der Seite Ziele am Sparplan, der von diesem Konto abbucht.
- **Gehen ab …** und **Kommen rein …:** die Summe der Zahlungen und wie viele es sind, ohne Zahlungen „0,00 € · keine Zahlungen“. Bis zum 15. eines Monats zeigt die Seite, was in diesem Monat noch kommt („Gehen ab noch im November“), danach den ganzen nächsten Monat („Gehen ab im Dezember“). So steht jede Monatszahlung genau einmal da, und Ein- und Ausgänge lassen sich vergleichen. Aufgeklappt steht jede Zahlung mit Datum und Betrag; wiederholt sich dieselbe Zahlung (etwa ein Sparplan an vier festen Tagen), steht sie einmal da („4× 50 € · 02.11. – 23.11.“). Bei mehr als acht Zahlungen stehen die ersten sieben einzeln und der Rest als „weitere … Zahlungen“. Eine Umbuchung zwischen zwei eigenen Konten steht bei beiden: beim einen als Abgang, beim anderen als Eingang (+).
- **Im Kalender ansehen:** der Knopf steht aufgeklappt rechts unter der Liste „Gehen ab …“ (bei einem Konto nur mit Eingängen unter „Kommen rein …“). Ein Tipp zeigt in derselben Karte ein Monatsraster bis Ende des nächsten Monats: in jedem Tag, was zusammen reingeht und rausgeht, ohne Cent. Ein Tipp auf einen Tag zeigt darunter die einzelnen Zahlungen mit Cent. Liegt der tiefste Stand des Kontos unter dem Puffer, markiert ein roter Balken diesen Tag, in diesem Monat steht darunter „Tiefster Stand am 24.11.“. Bei einem Konto mit Kontoauszug beginnt das Raster am Tag nach dem letzten Auszug, so steht eine noch offene Zahlung an ihrem Tag. „Zurück zur Liste“ führt zurück.
### Ziele

Die Seite beantwortet: Kommen wir mit dem Sparen voran, und was läuft automatisch? Eine Markierung steht nur da, wenn du etwas tun kannst; läuft alles nach Plan, ist die Zeile ruhig. Kontostände, freies Geld und Daueraufträge stehen auf der Seite Konten.

- **Zurückgelegt:** was in allen Sparzielen und Rücklagen zusammen steckt, darunter, wie viel jeden Monat dazukommt („jeden Monat kommen 450 € dazu“: alle eingerichteten Raten und Sparpläne der Ziele und Rücklagen, auch wenn sie erst demnächst starten). Neben den Überschriften „Rücklagen“ und „Sparziele“ steht, was darin zusammen steckt.
- **Rücklagen:**
  - **Notreserve** (nur für Eltern sichtbar): wie viel deiner Notreserve gedeckt ist, darunter das Ziel. Solange etwas fehlt, steht daneben gelb „nicht voll ⓘ“, aufgeklappt steht, wie viel fehlt, und ein Balken zeigt den Fortschritt; ist sie voll, steht darunter „Ziel … erreicht“ und der Balken ist voll. Aufgeklappt siehst du, wie das Ziel zustande kommt (feste Zahlungen und Kreditraten plus Alltag je Monat, mal die gewünschten Monate) und auf welchen Konten wie viel liegt. Gezählt wird nur Geld auf Giro- und Tagesgeldkonten, und nur so viel, wie nach den anderen Sparzielen auf dem Konto wirklich da ist.
  - **Instandhaltungsrücklage** einer Immobilie: der Stand, darunter die monatliche Rate („120 € im Monat“). Liegt die Rate unter dem Richtwert, steht daneben gelb „unter Richtwert ⓘ“. Einen Balken gibt es hier bewusst nicht: Eine Rücklage hat keinen Zielbetrag, sie wird für Reparaturen gebraucht und wieder aufgefüllt. Aufgeklappt siehst du, von welchem Konto die Rate abgeht und wann, den Richtwert („147 € im Monat (80 m² × 22,04 € je m² im Jahr)“; das ⓘ daneben sagt, woher er kommt) und die Immobilie.
- **Sparziele:** jedes Ziel mit dem bisher Gesparten, darunter „40.000 € bis 03.2040“ (erreicht: „2.500 € erreicht · geplant für 01.06.2027“ mit vollem Balken) und ein Balken. Rote und gelbe Ziele stehen oben, erreichte unten. Sparziele und Sparpläne der Kinder stehen zuletzt, mit Namen und violettem Streifen, und zählen in keine Summe; oben steht dann „ohne Geld der Kinder ⓘ“. Trägt eine Markierung ein ⓘ, steht beim Antippen zuerst die Erklärung und was du tun kannst. Aufgeklappt siehst du, **woher die Rate kommt** („Rate: 200 € im Monat aus Sparplänen ETF Welt, Aktie“ oder „Rate von Girokonto: 120 € · monatlich am 1.“ oder „Rate: zurzeit keine“), auf welchen Konten das Gesparte liegt (jedes Konto mit seinem Zeichen) und das genaue Zieldatum. Markierungen:
  - **„hinter Plan ⓘ“** (gelb): aufgeklappt steht, wie viel heute zum Plan fehlt, wenn du gleichmäßig bis zum Zieldatum sparst. Wie viel du monatlich nachlegen müsstest, sagt dir der Chat.
  - **„im Minus ⓘ“** (gelb, rot erst wenn das Ziel in den nächsten fünf Jahren fällig ist): liegt das Geld eines Ziels im Depot und ist der Kurswert um mindestens 10 % unter das dafür Zurückgelegte gefallen. Kleinere Kursschwankungen zeigen nichts an.
  - **pausiert** (grau): die Sparrate oder der Sparplan des Ziels ist angehalten. Weitersparen oder das Ziel schließen geht im Chat.
  - **„nicht messbar ⓘ“** (grau): die Sparrate geht ohne eigenes Sparkonto ab, dann lässt sich der Stand nicht verfolgen. Abhilfe: dem Ziel im Chat ein Sparkonto zuordnen.
- **Sparpläne:** was jeder Plan im Monat ausmacht, darunter die nächste Ausführung, bei festen Tagen etwa „4× monatlich je 50 € · nächste 02.11.“. Neben der Überschrift steht „zusammen … im Monat“ (ab zwei Plänen). Aufgeklappt siehst du das Wertpapier, in welchem Depot es liegt, das Abbuchungskonto, für wen der Plan ist, das Sparziel und eine geplante Änderung. Ein angehaltener Plan steht als „pausiert“ da. Reicht das Geld auf dem Abbuchungskonto nicht, steht am Plan dieselbe Markierung wie beim Konto auf der Seite Konten (etwa gelb „wird knapp ⓘ“ mit „Das freie Geld auf … reicht bis 04.2027“ beim Aufklappen, rot „Lücke ⓘ“ oder „unter Puffer ⓘ“); ist alles in Ordnung, steht dort nichts.

Ein Beispiel: Ziel „Urlaub“ über 3.000 € bis Juni, gespart sind 1.200 €. Ist bis heute schon deutlich mehr Zeit vergangen, als Geld zusammengekommen ist, steht dort „hinter Plan ⓘ“ und aufgeklappt „Bis heute fehlen 600 € gegenüber dem Plan.“

### Kredite

- Jeder laufende oder pausierte Kredit mit Restschuld, darunter nur die Monatsrate („780 € im Monat“). Alles Weitere steht beim Aufklappen. Kennst du den ursprünglichen Kreditbetrag, zeigt ein Balken, wie viel schon getilgt ist. Oben steht die Restschuld aller Haushalts-Kredite zusammen und darunter, wie viel du monatlich an Raten zahlst und wie viel davon Zinsen sind. Kredite der Kinder stehen im eigenen Abschnitt „Kredite der Kinder“ und zählen oben nicht mit.
- **Gelb „Zinsbindung endet ⓘ“** erscheint, wenn die Zinsbindung in weniger als zwölf Monaten endet; das Datum steht beim Aufklappen. Dann ist Zeit, sich um die Anschlussfinanzierung zu kümmern. Ist das Datum schon vorbei, steht dort „Zinsbindung abgelaufen ⓘ“.
- Ein pausierter Kredit trägt den grauen Hinweis „pausiert“ und zeigt keine Monatsrate; beim Aufklappen steht bei der Rate „zurzeit keine“.
- Aufgeklappt siehst du: den Kreditgeber (eine Bank oder eine Person), wer den Kredit hat, Kreditbetrag und Auszahlungstag, wie viel schon getilgt ist, den Zinssatz und wie sich die aktuelle Rate in Zins und Tilgung aufteilt („Rate (Zins 1,45 %)“), das Ende der Zinsbindung mit der Restschuld dann und, wenn der Kredit bis zum Laufzeitende abbezahlt ist, das voraussichtliche Datum „schuldenfrei“ und wie viel Zinsen bis dahin noch anfallen. Bleibt zum Laufzeitende noch etwas offen, steht dort **„Laufzeitende 01.09.2030 · Schlussrate 10.000 €“**; eine Hochrechnung über das Vertragsende hinaus gibt es dann nicht. Endet die Zinsbindung am selben Tag wie der Kredit, steht nur diese eine Zeile.

### Depot

- **Depotwert:** der aktuelle Wert der Wertpapiere und Kryptowerte des Haushalts, dieselbe Zahl wie „Wertpapiere & Krypto“ auf der Seite Übersicht. Darunter steht der Gewinn oder Verlust seit dem Kauf und das Datum der Kurse. Die Depots der Kinder zählen hier nicht mit; sie stehen unten in „Depots der Kinder“.
- **Rendite je Depot:** ganz oben steht rechts, wie viel jedes Depot pro Jahr gebracht hat („+6,2 % pro Jahr“), und zum Vergleich „Alle Depots“ (ab zwei solchen Depots). Die Zahl berücksichtigt, wann du wie viel gekauft, verkauft und an Dividenden bekommen hast (geldgewichtete Rendite, XIRR — dieselbe Methode wie der „interne Zinsfuß“ in Portfolio Performance). Ein Depot erscheint hier erst, wenn es ein volles Jahr läuft. Davor zeigt der Pfeil an den Positionen und beim Depotwert, wie viel du seit dem Kauf gewonnen oder verloren hast; die Seite rechnet so nur ab einem Zeitpunkt, deinem Kaufpreis. Auch Fonds zeigen unter einem Jahr keine Wertentwicklung. Positionen, die du mit ihrem alten Einstandskurs übernommen hast, zählen für die Jahres-Rendite ab ihrem Kurswert am Übernahme-Tag, weil der ursprüngliche Kauftag nicht bekannt ist. Fehlt ein Kurs oder Wechselkurs, steht dort keine Zahl, sondern was fehlt. Depot-Gebühren, die keiner Position zugeordnet sind, fließen nicht ein.
- **Je Depot** jede Position mit ihrem Wert in Euro. Unter dem Wert zeigt ein kleiner Pfeil mit Betrag und Prozent, wie viel die Position seit dem Kauf gewonnen (↑) oder verloren (↓) hat. Das ist Information, kein Alarm: Kurse schwanken. Neben dem Depotnamen steht „zusammen …“ nur, wenn das Depot mehrere Positionen hat und es mehrere Depots gibt (sonst wäre es dieselbe Zahl wie der Depotwert).
- **„Kurs veraltet ⓘ“** heißt: der letzte Kurs ist schon länger nicht mehr aktualisiert worden; von welchem Tag er ist, steht beim Aufklappen. **„Kurs fehlt“** heißt: es gibt noch gar keinen. Im Depotwert zählt dann der Kaufwert, und er ist als unvollständig markiert. **„Kurs folgt“** heißt: Nach einem Aktiensplit oder Umtausch gibt es noch keinen Kurs für die neuen Stücke. So lange zählt der letzte bekannte Wert.
- Aufgeklappt siehst du den Bestand (Stückzahl und Kurs, bei fremder Währung in dieser Währung), den durchschnittlichen Kaufkurs, den Kaufwert und die letzten Käufe, Verkäufe und Dividenden mit Datum, Stückzahl und Kurs (bis zu fünf Zeilen, ältere als „und 7 ältere Buchungen“).
- **Depots der Kinder:** eine Zeile je Kinderdepot mit Wert, dem Namen des Kindes und dem Gewinn seit dem Kauf. Aufgeklappt stehen die Positionen, die Bank und, sobald das Depot ein volles Jahr läuft, seine Rendite pro Jahr.
- Wie viel im Depot für Sparziele zurückgelegt ist, steht auf der Seite Ziele beim jeweiligen Sparziel („liegt auf …“).

### Hinweise auf der Startseite

Was auf dich wartet, steht als Hinweis oben auf der Startseite, Rotes vor Gelbem. Rot heißt: bald entsteht ein Schaden. Gelb heißt: Es gibt etwas zu tun. Höchstens drei Hinweise sind auf einmal zu sehen, der Rest steht hinter „weitere Hinweise anzeigen“. Ein Hinweis verschwindet, sobald die Sache erledigt ist, ein Hinweis mit Sprechblase auch, wenn du die Erinnerung dazu abschaltest. Jeder sieht nur, was auf ihn selbst wartet.

- **Hinweis mit Sprechblase „Im Chat“:** Hier braucht dein Assistent etwas von dir, zum Beispiel eine Antwort, eine Datei oder einen Auftrag bei deiner Bank. Ein Beispiel: „Beispielfit kostet jetzt 34,90 € statt 29,90 € im Monat. Betrag ändern?“ Ein Tipp schließt die Übersicht, und im Chat steht die Frage mit Knöpfen zum Antworten oder eine kurze Anleitung. Gebucht oder geändert wird durch den Tipp nichts.
- **Hinweis mit Pfeil:** Hier geht es um Zahlen. Ein Tipp öffnet den passenden Bildschirm.

Dieselbe Liste bekommst du im Chat mit der Frage „Was ist offen?“ oder mit [`/open`](../befehle/).

Beispiele für Hinweise mit Pfeil: „Girokonto: Der tiefste Stand (120 € am 20.11.) liegt unter dem Puffer. Vorschlag: 100 € vom Tagesgeld bis 18.11. umbuchen.“ Oder: „Baufinanzierung: Die Zinsbindung endet am 15.09., Restschuld dann etwa 150.000 €.“ Weitere Beispiele: „Urlaub liegt hinter Plan“, „Tagesgeld: Das Geld für Sparpläne und Daueraufträge reicht nur bis 15.12.“ (nur bei einer Lücke in den nächsten drei Monaten) oder „Kurs fehlt oder ist veraltet in Depot X“. Wird das Taschengeldkonto eines Kindes für einen Sparplan oder Dauerauftrag knapp, sehen die Eltern denselben Hinweis ebenfalls; ein Tipp darauf öffnet die Seite Ziele, weil Kinder-Konten nicht auf der Seite Konten stehen.

Ist nichts zu tun, steht oben genau ein Satz: **„Alles in Ordnung“**. Ein dauerhafter Zustand wie „Notreserve noch nicht voll“ steht nur an seiner Zeile, nicht oben.

Die Übersicht spricht die Sprache, die du mit `/language` eingestellt hast.

## Nur anschauen, gebucht wird im Chat

Die Übersicht zeigt an und bringt dich mit einem Tipp in den Chat. Buchen, Ändern und Löschen läuft wie gewohnt im Chat, mit der Bestätigungs-Karte davor (siehe [Chatten & Bestätigen](chatten-bestaetigen.html)). Alle Zahlen rechnet die Datenbank aus denselben Daten, die auch der Chat nutzt; die App selbst rechnet nichts.

## Aus der Übersicht im Chat nachfragen

Gibt es bei einer Zeile etwas zu tun, steht aufgeklappt unter „Das kannst du tun“ ein Vorschlag. Viele dieser Zeilen haben rechts den Knopf **„Im Chat fragen“**. Ein Tipp darauf schließt die Übersicht und öffnet den Chat mit dem Bot. Im Eingabefeld steht schon eine passende Frage, zum Beispiel „Auf Erlenkasse Giro wird es knapp. Welche Zahlung lässt sich verschieben?“. Du kannst den Text ändern und schickst ihn selbst ab; erst dann geht etwas an den Bot, und gebucht wird auch dann nur nach deiner Bestätigung im Chat.

Der Knopf fehlt, wenn die Telegram-App dafür zu alt ist oder der Bot-Name noch nicht eingetragen ist. Die Übersicht zeigt dann nur den Vorschlag.

## Befehle gehen jetzt über „/“

Der Knopf „📊 Übersicht“ sitzt an der Stelle, an der vorher der Menü-Knopf mit der Befehlsliste war. Die Befehle gibt es weiterhin: Tippe im Eingabefeld **„/“**, dann klappt die Liste auf (`/help`, `/reminders` usw., siehe [Befehle](befehle.html)).

## Wann der Knopf erscheint

Der Knopf „📊 Übersicht“ kommt erst, wenn die Einrichtung durch ist: Der Haushalt und jedes Paket mit eigener Übersichts-Seite müssen fertig oder bewusst übersprungen sein. Vorher gäbe es nur leere Seiten. Einmal da, bleibt der Knopf, auch wenn mit einem Update ein neuer Einrichtungsschritt dazukommt. Er verschwindet nur, wenn die Einrichtung ganz zurückgesetzt wird.

Wer den Knopf neu bekommt, sieht im Chat einmal eine kurze Animation in der eigenen Sprache, die zeigt, wo er sitzt. Chats, die den Knopf schon hatten, bekommen sie nicht.

## Wer was sieht

- **Du als Owner und dein Partner bzw. deine Partnerin** seht den ganzen Haushalt, auch das Vermögen und die Depots der Kinder. Sie stehen je Seite in einem eigenen Abschnitt „… der Kinder“ und zählen nicht in die Haushalts-Summen.
- **Kinder** sehen nur, was ihnen gehört: eigene Konten, das eigene Depot, Sparziele für sie selbst und Sparpläne für sie auf ihrem eigenen Depot. Gemeinsame Haushaltskonten und -ziele und die Konten der Eltern tauchen bei ihnen nicht auf, auch nicht als Name: Liegt Geld für ihr Sparziel auf einem Elternkonto, heißt es bei ihnen nur „Haushaltskonto“, und eine Rate von einem Elternkonto heißt „Rate von Haushaltskonto“. Zahlt ein Sparplan der Eltern mit in ihr Ziel, zählt sein Betrag in der Rate mit, sein Name erscheint nicht.
- Auf der Seite **Konten** sehen Kinder nur ihre eigenen Konten mit deren Zahlungen. Taschengeld vom Elternkonto erscheint als „Vom Haushalt“, ohne den Namen des Dauerauftrags oder des Elternkontos, und einen Umbuchungs-Vorschlag bekommen Kinder nie.
- **Fremde Telegram-Nutzer** bekommen den Knopf nie zu sehen.

Alle gekoppelten Haushaltsmitglieder bekommen den Knopf. Wer neu gekoppelt wird, entkoppelt wird oder die Sprache wechselt, sieht den Knopf bzw. die neue Beschriftung nach etwa einer Minute, ohne Update. Soll ihn nur der Owner haben, stellt der Admin das um (siehe unten).

## Nach einer Stunde neu öffnen

Aus Sicherheitsgründen gilt ein Aufruf eine Stunde lang. Bleibt die Übersicht länger offen, erscheint der Hinweis, dass sie abgelaufen ist. Dann schließen und über den Knopf neu öffnen.

Ohne Internetverbindung zeigt die Übersicht nur ⚠ und den Knopf ↻ zum erneuten Laden.

Erscheint statt der Übersicht manchmal eine **FritzBox-Seite** (Anmeldung oder „URL nicht verfügbar“), zeigt deine Domain über IPv6 auf die FritzBox selbst. Der Chat funktioniert trotzdem. Abhilfe steht Schritt für Schritt unter [FritzBox einrichten](fritzbox.html), und `lifeagents doctor` zeigt, ob es behoben ist.

## Datenschutz

- **Die Zahlen kommen direkt von deinem Server auf dein Handy.** Telegram öffnet nur das Fenster; die Inhalte laufen nicht über die Telegram-Server. Aus dem Internet lädt die Seite nur ein kleines Hilfsprogramm von Telegram (für Farben, Zurück-Knopf und Anmeldung), keine deiner Daten.
- **Jeder Abruf wird geprüft.** Telegram gibt der App einen unterschriebenen Ausweis mit, wer sie geöffnet hat. Dein Server prüft diese Unterschrift bei jedem Abruf, und die Datenbank entscheidet anhand deiner Rolle im Haushalt, was du sehen darfst. Ein gefälschter oder abgelaufener Ausweis bekommt keine Daten.
- **Nichts bleibt liegen.** Die App speichert auf dem Handy nichts, und dein Server legt von diesen Abrufen keine Protokolle mit Inhalten an.
- **Der Weg von außen** läuft über den Türsteher auf deinem Rechner, per Tunnel oder FritzBox-Freigabe (siehe [Erreichbarkeit](installation.html#erreichbarkeit)). Der Chat braucht ihn nicht. Mehr dazu unter [Datenschutz & Sicherheit](datenschutz.html).

## Für Admins: an- und abschalten

Die Übersicht stellst du auf dem Server mit zwei Einstellungen ein. Die Knöpfe folgen nach etwa einer Minute von selbst, ein Update ist nicht nötig:

| Befehl | Wirkung |
|---|---|
| `lifeagents config set app audience household` | Alle gekoppelten Haushaltsmitglieder bekommen den Knopf, Kinder sehen nur Eigenes (so ist es eingestellt). |
| `lifeagents config set app audience owner` | Nur der Owner bekommt den Knopf. |
| `lifeagents config set app enabled false` | Schaltet die Übersicht ganz ab. Die Übersicht ist sofort gesperrt, der Knopf verschwindet nach etwa einer Minute; an seiner Stelle ist dann wieder der Menü-Knopf mit den Befehlen. |
| `lifeagents config set app enabled true` | Schaltet sie wieder ein. |

Kopplung, Entkoppeln und Sprachwechsel zieht der Server genauso nach. Klappt das wiederholt nicht (etwa weil Telegram nicht erreichbar ist), versucht er es nach zehn Minuten erneut, nach dem dritten Fehlschlag in Folge erst beim nächsten Anlass oder Update wieder; `lifeagents doctor` meldet es.

Weitere Grenzen der Seiten stellst du ebenfalls ein:

| Befehl | Wirkung |
|---|---|
| `lifeagents config set finance everyday_oneoff_eur 250` | Ab diesem Einzelbetrag schlägt der Bot eine Ausgabe im Kontoauszug als Sonderausgabe vor; sie zählt nicht zu den geschätzten Alltagsausgaben (gilt ab dem nächsten Auszug). |
| `lifeagents config set finance everyday_list_eur 100` | Ab diesem Einzelbetrag speichert der Bot eine Ausgabe aus dem Kontoauszug einzeln und zeigt sie auf der Karte (gilt ab dem nächsten Auszug). |
| `lifeagents config set finance fixed_rate_warn_months 12` | Hinweis, wenn die Zinsbindung eines Kredits in weniger als so vielen Monaten endet. |
| `lifeagents config set finance funding_horizon_months 24` | So viele Monate voraus prüft der Tab Konten, ob das Geld für Sparpläne und Daueraufträge reicht („Reicht bis …“ bzw. „Reicht über … hinaus“). |
| `lifeagents config set finance depot_cover_warn_pct 10` | Ab so viel Prozent unter dem Ziel-Geld bekommt ein Sparziel mit Geld im Depot auf der Seite Ziele die Markierung „im Minus“ (gelb; rot, wenn das Ziel in den nächsten fünf Jahren fällig ist) (und der Berater meldet es); darunter zeigt die Seite nichts an. |
| `lifeagents config set finance funding_alert_months 3` | Rot „Lücke“ und ein Hinweis auf der Startseite, wenn das Geld schon innerhalb so vieler Monate fehlt. |
| `lifeagents config set finance app_history_days 365` | So viele Tage zurück reicht die Linie „Verlauf“ auf der Startseite höchstens. |
| `lifeagents config set finance app_history_min_days 14` | Ab so vielen Tagen mit festgehaltenem Vermögen zeigt die Startseite den Verlauf. |
| `lifeagents config set finance app_calendar_months 2` | So viele Monate zeigt der Kalender je Konto auf der Seite Konten, der laufende Monat zählt mit. |
