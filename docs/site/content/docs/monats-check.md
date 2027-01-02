---
title: "Monats-Check"
---

Der Monats-Check hält deine Kontostände und regelmäßigen Zahlungen aktuell, ohne dass du einzelne Umsätze eintippst und ohne tägliche Rückfragen. Einmal im Monat schickst du je Konto deinen Kontoauszug. Den Rest erledigt der Buchhalter.

## So läuft es ab

1. **Erinnerung.** Am 3. des Monats erinnert dich dein Assistent. Wartet an dem Tag noch etwas anderes auf dich, steht die Erinnerung in der [Nachricht am Morgen](chatten-bestaetigen.html), und du tippst auf den Knopf zu den Auszügen. Dann kommt ein Bild: Es listet die Konten, deren Auszug fehlt (z. B. Erlenkasse Giro und Buchenbank Tagesgeld), jeweils mit dem, was du schicken sollst (z. B. „Kontoauszug für Oktober 2026“). Darunter bittet er dich, es hier im Chat zu schicken. Der Knopf **Als Text zeigen** bringt dieselbe Erinnerung als Text mit der Schritt-für-Schritt-Anleitung. Fehlt am 17. noch ein Konto, erinnert er nur noch an dieses.
2. **Auszug schicken.** Im Online-Banking das Postfach bzw. die Dokumente öffnen, den Kontoauszug des letzten Monats als PDF herunterladen und an den Bot schicken. Bietet deine Bank keinen PDF-Auszug an, schickst du stattdessen die Umsatz-Datei aus der Banking-App (siehe [CSV-Export statt Kontoauszug](#csv-export-statt-kontoauszug-trade-republic-n26-bitvavo)). Eine Datei je Konto; die nächste erst, wenn du die Karte bestätigt hast.
3. **Eine kurze Karte prüfen.** Der Bot fragt zum Beispiel: „Girokonto auf den neuesten Stand bringen?“ Auf dem Bild steht nur das Wichtigste:
   - der neue Kontostand;
   - welche geplanten Zahlungen gekommen sind (Miete, Gehalt, Kreditrate, Sparrate …). Bis zu drei stehen einzeln da, bei mehr nennt die Karte Anzahl und Summe;
   - „Alles andere“: Supermarkt, Tanken und was sonst keine geplante Zahlung ist, als eine Summe;
   - „davon noch unterwegs“: Kartenzahlungen, die im Kontostand schon abgezogen sind, aber noch nicht in der Datei stehen;
   - „davon ungeklärt“: nur der Teil, für den der Bot wirklich keinen Grund findet. Ist nichts offen, steht davon auch nichts da.

   Dazu kommt, was von der Regel abweicht:
   - was sich geändert hat (z. B. Strom 92 € statt 85 €; beim zweiten gleichen Betrag passt er den Plan an);
   - ob eine Zahlung mehrere geplante enthält: Kommen Gehalt und Weihnachtsgeld in einer Überweisung, hakt er beide ab (siehe [unten](#mehrere-zahlungen-auf-einmal));
   - was **nicht** im Auszug stand (das wird für diesen Monat übersprungen; was schon vor dem Auszug fällig war, steht getrennt; eine [Zahlung über die Kreditkarte](#zahlungen-über-die-kreditkarte) wartet stattdessen auf die Abrechnung); fehlt ein neuer Dauerauftrag oder Sparplan, der noch nie gelaufen ist, bittet dich die Karte einmal nachzusehen, ob er bei deiner Bank eingerichtet ist;
   - Lastschriften, die er noch nicht kennt.

   Der Knopf **Details zeigen** bringt jede einzelne Zeile als Text. Ein Tipp auf „Buchen“, fertig.
4. **Eine kurze Antwort.** Danach sagt dir der Bot in höchstens zwei Sätzen, dass das Konto stimmt und ob das Geld voraussichtlich bis zum nächsten Geldeingang reicht. Wird es knapp, schlägt er eine Umbuchung vor: wie viel, bis wann und von welchem Konto. Ist noch etwas zu klären, stellt er dazu eine Frage.

## Woran der Bot das Konto erkennt

An der **IBAN** auf dem Auszug. Du musst sie nicht abtippen. Beim ersten Auszug fragt der Buchhalter, welches deiner Konten gemeint ist, und merkt sich die IBAN. Kann er sie nicht sicher lesen, nennt er das Konto mit der ähnlichsten Nummer zuerst und merkt sich die verlesene nicht. Ein CSV-Export enthält die eigene IBAN zwar nicht, der Bot lernt sie dann aber meist trotzdem: Überweist du von einem anderen deiner Konten auf dieses Konto, erkennt er es an deinem Namen (bzw. euren Namen bei einem Gemeinschaftskonto) und an dem einen passenden Konto ohne IBAN. Auf der Karte steht dann „Die IBAN … wird beim Konto … gespeichert“. Passt eine IBAN zu mehreren deiner Konten, rät er nicht: Ein Hinweis auf der Karte nennt die Konten, und du sagst ihm, welches es ist. Nimmst du einen Auszug zurück (Storno), bleibt eine dabei gespeicherte IBAN bewusst stehen, denn sie ist eine Angabe zum Konto und keine Buchung. Eine falsch gespeicherte IBAN entfernt der Bot auf Zuruf wieder, z. B. „Die IBAN beim N26-Konto stimmt nicht, nimm sie raus“.

**Auszug eines Kontos, das der Bot noch nicht kennt** (z. B. das Konto deines Kindes): Schick ihn einfach. Der Buchhalter legt das Konto in **einem** Schritt an, mit der IBAN und dem Endstand aus dem Auszug. Den gedruckten Kontoinhaber schlägt er als Besitzer vor (bei zwei Namen: gemeinsam). Stimmt der Vorschlag nicht, sag einfach, wem das Konto gehört, etwa „das ist das neue Testbroker Konto von Lisa“. Auf der Karte steht der Stichtag, zu dem dieser Stand gilt. Den Auszug selbst spielt er dafür nicht mehr ein: Der Endstand ist der Startpunkt, der Monats-Check beginnt mit dem nächsten Auszug. Geht die Rechenprobe des Auszugs nicht auf, legt er das Konto ohne Kontostand an und fragt dich danach.

Ein Dokument kannst du auch ohne Text schicken. Der Bot liest es zuerst selbst und erkennt, ob es ein Kontoauszug, ein Depotauszug oder ein anderes Dokument ist. Eine CSV- oder Excel-Datei erkennt er an der Dateiendung und liest sie gleich als Umsatz-Export (siehe unten).

## Woran er die Zahlungen erkennt

Beim ersten Mal am Betrag, am Datum und am Namen des Empfängers. Danach merkt er sich die Kennung der Lastschrift (Gläubiger-ID und Mandatsreferenz) bzw. die IBAN des Empfängers. Ab dann erkennt er die Zahlung auch, wenn sich der Betrag ändert: höchstens die Hälfte weniger, bei Ausgaben auch höchstens die Hälfte mehr. Wechselst du den Anbieter, ist das eine neue Kennung. Der Bot zeigt die Zahlung dann zuerst als „unbekannt" und fragt nach.

**Der Betrag hat sich geändert, und den Absender kennt er noch nicht:** Dann erkennt der Bot die Zahlung am Namen im Buchungstext und am Termin, wenn der Betrag höchstens 30 % vom geplanten abweicht und der Tag passt (5 Tage vor bis 10 Tage nach dem Termin). Beispiel: Geplant sind 40 € für den Turnverein am 10., abgebucht werden am 12. „Turnverein Muster“ 47 €. Die Karte sagt dir, woran er die Zahlung erkannt hat. Passen mehrere Zeilen oder mehrere geplante Zahlungen, rät er nicht. Stimmt es nicht, tippe auf „Anpassen“.

**Der neue Betrag für die Zukunft:** Kommt eine Einnahme, die sonst immer gleich war, mit einem neuen Betrag, bietet der Bot dir nach dem Buchen an, künftig damit zu planen. Wird eine Ausgabe spürbar teurer, fragt er dich an einem der nächsten Tage in der Nachricht am Morgen. Kommt derselbe neue Betrag zum zweiten Mal, passt der Monats-Check den Plan selbst an, und das steht auf der Karte. Hast du selbst einen neuen Betrag geplant und die Bank nimmt beim ersten Mal noch den alten, bleibt dein Plan stehen; die Karte nennt den Unterschied.

**Der Tag hat sich geändert:** Kommt eine geplante Abbuchung an einem ganz anderen Tag, aber noch im selben Monat, hakt der Bot den Termin trotzdem ab, sobald du buchst. Die Karte nennt dir beide Tage. Der Betrag muss dafür genau stimmen, und er muss die Zahlung am Namen im Buchungstext oder am Mandat der Lastschrift erkennen. Passen mehrere, rät er nicht. Für Kredite, Sparpläne und Überträge gilt das nicht. Beispiel: Der Sportverein ist für den 13. geplant, abgebucht wird am 1. Februar und am 1. März. Nach der zweiten Abbuchung am selben neuen Tag fragt er dich einmal in der Nachricht am Morgen, ob er sich den neuen Tag merken soll. Das fragt er nur bei Zahlungen, die jeden Monat oder alle paar Monate kommen, nicht bei jährlichen. „Ja, merken“ ändert nur, wann der Bot mit der Abbuchung rechnet, bei der Bank und beim Anbieter ist nichts zu tun. Bei „Nein, Tag bleibt“ fragt er zu diesem Tag nicht noch einmal. Abschalten kannst du die Frage mit `/reminders` unter „Abbuchungstag“.

## Mehrere Zahlungen auf einmal

Manchmal steckt in einer Überweisung mehr als eine geplante Zahlung. Der Bot teilt sie dann auf, und die Karte sagt es dir in einem Satz.

- **Gehalt mit Sonderzahlung:** Erwartest du im selben Monat Weihnachtsgeld, Urlaubsgeld oder einen Bonus, bekommt das Gehalt seinen geplanten Betrag und die Sonderzahlung den ganzen Rest. Sie darf also höher oder niedriger ausfallen als geplant. Beispiel: Geplant sind 2.400 € Gehalt und 1.200 € Weihnachtsgeld, auf dem Konto kommen 4.000 € an. Der Bot bucht 2.400 € Gehalt und 1.600 € Weihnachtsgeld. Ist der Mehrbetrag kleiner als die Hälfte der geplanten Sonderzahlung, zählt alles als Gehalt.
- **Miete mit Stellplatz:** Zieht derselbe Empfänger zwei geplante Zahlungen zusammen ein, hakt der Bot beide ab, wenn die Summe passt. Eine Mieterhöhung allein hakt den Stellplatz nicht ab. Steigen beide zusammen, tippe auf „Anpassen“, nenne beide Beträge und lass danach den Plan für beide ändern, sonst musst du es jeden Monat neu sagen.
- **Der Tag darf abweichen:** Eine Einnahme vom bekannten Absender erkennt er bis zu 10 Tage vor oder nach dem Termin, auch wenn dein Auszug vorher endet.
- **Absender merken:** Kennt er den Absender der Sonderzahlung noch nicht, steht das auf der Karte. Tippst du auf „Buchen“, merkt er ihn sich. Solange er ihn nicht kennt, teilt er nur auf, wenn der Mehrbetrag höchstens doppelt so hoch ist wie geplant.

Stimmt die Aufteilung nicht, tippe auf „Anpassen“ und schreib, was anders ist: „Das ist alles Gehalt“, „Weihnachtsgeld waren nur 1.300“ oder „Das ist eine Erstattung, kein Gehalt“. Du bekommst dann eine neue Karte. Geändert wird nur, was du nennst, alles andere bleibt stehen. Steht eine Zahlung noch nicht auf der Karte, nenne auch den Tag der Abbuchung oder des Eingangs, sonst fragt der Bot danach. Hat der Bot etwas bei der falschen Zahlung abgehakt, sag beides: „Der Turnverein ist nicht die 40 vom 10., sondern die 47 vom 12.“ Das gilt auch bei einer Erstattung: Kam das Gehalt in einer anderen Zahlung, nenne sie gleich mit. Überträge, Sparpläne und Kreditraten lassen sich so nur lösen, nicht umhängen. Passen deine Beträge nicht zur Zahlung, bucht er nichts und sagt dir, warum.

## Zahlungen über die Kreditkarte

Ein Abo, das über die Kreditkarte läuft, steht nicht einzeln im Auszug deines Girokontos. Dort steht nur die Abrechnung, in einer Summe. Der Bot erkennt sie am Wort „Kreditkarte“ oder am Namen der Kartenmarke zusammen mit „Abrechnung“. Nach dem Buchen fragt er den Inhaber des Kontos, beim Haushalts- oder Kinderkonto den Owner, sofort oder in der Nachricht am Morgen:

1. **„Ist das deine Kreditkartenabrechnung?“** Nach „Ja, ist sie“ erkennt er sie beim nächsten Mal wieder und hakt gleich ab, was schon über die Kreditkarte läuft. Nach „Nein, etwas anderes“ fragt er zu diesem Absender nicht mehr.
2. **„Diese Zahlungen stehen nicht im Kontoauszug. Laufen sie über die Kreditkarte?“** Er zeigt die geplanten Zahlungen, die im Auszug fehlen. Du antwortest für alle zusammen oder tippst auf „Einzeln wählen“. Zu einer Zahlung, die du beantwortet hast, fragt er nicht noch einmal.

Dein „Ja“ gilt ab der nächsten Abrechnung: Zahlungen, die nach der letzten fällig werden, bleiben offen und werden mit der nächsten abgehakt, wenn die Summe hineinpasst. An schon gebuchten Abrechnungen ändert sich nichts, dort stecken frühere Zahlungen in den übrigen Ausgaben. Offene Zahlungen warten höchstens 70 Tage, danach zählen sie wie jede fehlende Zahlung (`lifeagents config set finance card_payment_open_days 70`). Antwortet ein Mitglied, steht am nächsten Morgen in der Nachricht an den Owner, welche Zahlungen es bestätigt hat.

Beispiel: Die Abrechnung über 398,20 € geht am 5. Februar ab, darin stecken Beispiel-Streaming für 14,99 € und das Musik-Abo für 10,99 €. Der Bot hakt beide ab und zeigt sie dir auf einem Bild. Die übrigen 372,22 € zählen wie jede andere Ausgabe aus dem Auszug, nichts zählt doppelt.

- **Die Abrechnung ist niedriger als geplant:** Kosten deine Zahlungen zusammen mehr als die Abrechnung, hakt der Bot keine ab. Passt wenigstens eine davon allein hinein, fragt er, ob sie trotzdem enthalten ist, höchstens zweimal hintereinander. Sonst und nach „Nein“ bleiben sie offen bis zur nächsten Abrechnung.
- **Schon selbst gebucht:** Hast du die Abrechnung vorher von Hand eingetragen, hakt der Bot daraus nichts ab.
- **Kontostand im Chat bestätigt:** Dann werden, wie bei jeder Zahlung, auch die über die Kreditkarte abgehakt, die vor mindestens zehn Tagen fällig waren, denn der Kontostand kann die Abrechnung schon enthalten.
- **Auszug zurückgenommen:** Die Zahlungen sind wieder offen. Deine Antworten bleiben gespeichert.
- **Keine Antwort:** Jede Frage kommt höchstens zweimal. Eine, die du noch nicht gesehen hast, steht in der Nachricht am Morgen. Alles Unbeantwortete findest du in der App unter „Übersicht“ und im Chat mit „Was ist offen?“.

## Neue regelmäßige Zahlungen übernehmen

Fehlen dir noch Daueraufträge, frag „welche Daueraufträge fehlen noch?“ und schick dazu den Auszug, gern auch zwei oder drei Monate. Schickst du den Auszug eines Monats, der schon geprüft ist, sucht der Buchhalter von selbst. Gebucht wird dabei nichts. Die erkannten regelmäßigen Zahlungen, die noch nicht erfasst sind (Gehalt, Miete, Abo, Lastschrift), kommen ab zwei als Liste in einem Bild, ein einzelner Vorschlag als eigene Nachricht. Die Knöpfe und wie das genau läuft, stehen beim [Buchhalter](buchhalter.html).

## Überträge zwischen deinen Konten

Steht als Gegenkonto die IBAN eines deiner eigenen Konten, bucht der Bot einen **Übertrag**: Das Geld verschwindet nicht als Ausgabe, sondern kommt beim anderen Konto an. Es ist egal, welchen Auszug du zuerst schickst. Der zweite erkennt den Übertrag wieder und bucht ihn nicht noch einmal. Jeden erkannten Übertrag mit Gegenkonto, Betrag und Gebühr findest du auf der Karte, bei mehreren unter „Details zeigen“.

- **Geld unterwegs:** Geht eine Überweisung am Monatsende ab und kommt erst im nächsten Monat an, zählt sie beim anderen Konto im neuen Monat. Die Karte zeigt das im Abschnitt „Unterwegs“.
- **Vor dem Eröffnungstag:** Liegt eine Überweisung vor dem Tag, ab dem das andere Konto im Bot geführt wird, steckt das Geld dort schon im Startbetrag. Der Bot bucht sie dann nur auf dem Konto dieses Auszugs, und die Karte sagt warum. Im Chat lehnt er so eine Umbuchung ab und erklärt den nächsten Schritt.
- **Anderer Betrag:** Passt eine Zeile zu einem schon gebuchten Übertrag, aber nicht im Betrag, bucht der Bot keinen zweiten. Die Zeile steht unter „Alles andere“.
- **Andere Seite schon unter „Alles andere“:** Kannte der erste Auszug das andere Konto noch nicht, steckt die Überweisung dort unter „Alles andere“. Passt der Betrag genau, verrechnet der Bot sie beim zweiten Auszug damit, und sie zählt einmal. Lässt sich das nicht sicher sagen, bucht er keinen Übertrag; die Zeile steht unter „Alles andere“, die Karte nennt den Fall, und beide Kontostände stimmen mit ihren Auszügen überein. Das gilt auch für Daueraufträge auf eigene Konten.
- **Schon von Hand eingetragen:** Hast du die Überweisung schon als einfache Ausgabe oder Einnahme eingetragen, bucht der Bot sie nicht noch einmal als Übertrag. Die Karte nennt Konto, Betrag und Tag. Ein Übertrag, den du im Chat gebucht hast, gilt neben einem Dauerauftrag mit anderem Betrag als eigene Zahlung.
- **Zurücknehmen mit Übertrag:** Ist das andere Konto schon für diesen Tag bestätigt, lässt sich der Auszug nicht mehr allein zurücknehmen. Der Bot sagt dir, wessen Auszug du zuerst zurücknehmen musst. Das gilt auch für das Stornieren eines solchen Übertrags.

## Sicher gegen Fehler

- **Rechenprobe:** Anfangsstand plus alle Zeilen muss genau den Endstand ergeben. Stimmt das nicht (z. B. eine Seite fehlt), übernimmt der Bot nichts und sagt dir die Differenz.
- **Nichts doppelt:** Was schon gebucht ist, wird abgehakt statt neu gebucht. Derselbe Monat kann nicht zweimal eingespielt werden. Ist ein Zeitraum schon bestätigt, sagt dir der Bot, ab welchem Datum ein Auszug weiterhilft.
- **Rücklastschrift:** Geht eine regelmäßige Zahlung ab und kommt höchstens 14 Tage später zurück, bucht der Bot nichts, und die Zahlung bleibt offen. So lange zieht die Vorschau sie weiter ab. Bucht die Bank sie danach noch einmal ab, erkennt er sie, auch im nächsten Auszug. Kommt sie erst später und mit einem anderen Betrag, zum Beispiel samt Gebühr, rät er nicht: Tippe auf „Anpassen“ und schreib zum Beispiel „Die 808,50 vom 8. ist die geplatzte Miete“. Nach 60 Tagen ohne neue Abbuchung gilt der Termin als erledigt. Ist die Zahlung schon gebucht, sagt dir die Karte, dass du zuerst die Buchung stornieren und den Auszug dann neu einlesen sollst. Danach steht sie wieder als offen da. Kommen mehrere gleich hohe Zahlungen infrage, entscheidet das Mandat, das die Bank nennt. Ein Name im Text entscheidet nur, wenn die Abbuchungen auf demselben Auszug stehen, denn den Text früherer Abbuchungen merkt sich der Bot nicht. Bleibt es offen, nennt die Karte alle, und sie gelten weiter als bezahlt. Weißt du, welche es war, und ist sie schon gebucht, dann lass sie stornieren und lies den Auszug neu ein, bevor du bestätigst. Nur wenn genauso viele Beträge zurückkamen, wie Zahlungen infrage kommen, gelten alle als zurückgegeben.
- **Abweichungen:** Bleibt eine Abweichung übrig und gibt es eine Buchung mit genau diesem Betrag, nennt der Bot sie und schlägt den nächsten Schritt vor. Gebucht wird dabei nichts ohne deine Karte.
- **Zurücknehmen:** Falsches Konto erwischt? „Nimm den letzten Kontoauszug von Giro zurück" macht den letzten Monats-Check dieses Kontos rückgängig. Buchungen, deren Datum er dabei an den Auszug angepasst hatte, bekommen ihr altes Datum zurück. Nur eine dabei gespeicherte IBAN des Kontos und ein angepasster Planbetrag bleiben stehen. Den Planbetrag ändert der Bot auf Zuruf wieder.
- **Größere Ausgaben stehen einzeln unter „Details zeigen“.** Ab 100 € steht dort jede Ausgabe, die keine regelmäßige Zahlung ist, mit einem Vorschlag da: ab 250 € „Sonderausgabe“, darunter „Alltag“. Bei mehr als acht nennt die Karte die acht größten und die Anzahl der übrigen. Passt etwas nicht, schreibst du nach dem Buchen z. B. „Die Werkstatt war eine Sonderausgabe.“ Das geht auch Monate später. Gebucht wird weiter nur eine Summe.
- **Nur größere Ausgaben werden einzeln gespeichert.** Zu Ausgaben ab 100 €, die keine regelmäßige Zahlung sind, merkt sich der Bot Empfänger, Datum, Betrag und ob sie Alltag oder Sonderausgabe sind. Kleinere stecken nur in der Summe. Fragst du später danach oder änderst du etwas, liest das Sprachmodell diese Einträge mit. Nimmst du den Auszug zurück, löscht der Bot sie. Von einer Kreditkartenabrechnung merkt er sich Tag und Betrag immer, auch unter 100 €; sie fallen mit dem Auszug weg. Den Absender behält er mit deiner Antwort auch danach.

## Was der Finanzberater daraus macht

- **Konto knapp:** Fällt ein Konto voraussichtlich unter deinen Puffer, schickt er dir eine Bild-Nachricht, wenn möglich mit einem Vorschlag zum Umbuchen, und dem Knopf **Lösungen zeigen** (führt zum Berater). Jedes knappe Konto bekommt eine eigene Nachricht, einmal je Lage, und eine zweite, wenn es nach der ersten sogar ins Minus rutschen würde. Sie sagt, mit wie viel Alltagsausgaben im Monat gerechnet wurde und ob sie geschätzt oder von dir festgelegt sind, oder dass sie noch fehlen; mit **Alltagsausgaben ändern** (oder **eintragen**) passt du den Betrag an. Den Puffer stellst du je Konto im Chat ein („Auf dem Girokonto sollen immer mindestens 400 € bleiben“); der Standard für alle anderen Konten ist 250 € (`lifeagents config set finance coverage_buffer_eur 400`). Den Standard gibt es nur, wo Alltagsausgaben anfallen können: Kennt der Bot sie noch nicht (noch kein Kontoauszug), gilt er, sobald vom Konto etwas abgeht. Zeigen die Kontoauszüge dagegen keine Alltagsausgaben, oder geht nichts ab, braucht das Konto keinen Standard-Puffer, und das gilt auch, wenn Sparpläne oder Daueraufträge davon abbuchen; dann warnt nur ein Minus. Einen Puffer, den du selbst gesetzt hast, behält das Konto in jedem Fall. Es gibt nur diese eine Grenze: Über dem Puffer ist alles in Ordnung, darunter kommt die Warnung. Beim ersten Monats-Check fragt der Buchhalter danach.
- **Alltagsausgaben:** geschätzt aus deinen Kontoauszügen, sobald für ein Konto zwei Monate zusammen sind. Bis dahin rechnet der Bot mit 0 € und sagt dazu, dass der Alltag noch fehlt. Er nimmt die Auszüge der letzten sechs Monate; bis die voll sind, heißt die Schätzung „vorläufig“. Der allererste Auszug eines Kontos zählt nie mit, weil er meist entstanden ist, bevor deine Daueraufträge erfasst waren. Sonderausgaben zählen nicht mit (einzelne Ausgaben ab 250 €, solange du sie nicht anders einordnest), Überweisungen auf eigene Konten nie. Was je Konto gerechnet wird, siehst du in der [Übersicht](uebersicht-app.html) unter Konten beim tiefsten Stand.
- **Alltagsausgaben selbst festlegen:** Du kannst je Konto jederzeit einen eigenen Betrag nennen, auch gleich am Anfang („Vom Girokonto gehen für den Alltag etwa 150 € pro Woche weg“). Der Bot rechnet ihn auf den Monat um und zeigt ihn auf der Karte. Dein Betrag geht immer vor und gilt überall, bis du ihn änderst oder sagst: „Schätze die Alltagsausgaben wieder aus den Kontoauszügen.“
- **Zahlung fehlt:** Kam ein Dauerauftrag zweimal in Folge nicht vom Konto, fragt er, ob du ihn gekündigt hast. Läuft die Zahlung vielleicht [über die Kreditkarte](#zahlungen-über-die-kreditkarte), fragt er zuerst danach. Lief ein eigener Dauerauftrag oder Sparplan noch nie, sagt er stattdessen, dass du ihn bei deiner Bank einrichten oder beenden lassen kannst.

## Dauerauftrag zum Ausgleich

Viele Haushalte zahlen Miete, Strom und Versicherungen von einem eigenen Konto und füllen es jeden Monat mit einem Dauerauftrag auf. Der Bot rechnet nach, ob dessen Betrag noch passt, und fragt dich sonst in der Nachricht am Morgen:

- **Er reicht nicht oder ist knapp.** Beispiel: Vom Haushaltskonto gehen jeden Monat 1.465,98 € ab, der Dauerauftrag bringt 1.400 €. Der Bot schlägt 1.550 € vor: alle regelmäßigen Zahlungen, dazu 50 € Puffer, aufgerundet auf volle 50 €.
- **Er ist zu hoch.** Das fragt er nur, wenn er deine Alltagsausgaben auf diesem Konto kennt und der letzte Kontoauszug höchstens 45 Tage alt ist.
- **Er fehlt.** Reicht das Geld auf keinem deiner Konten sicher dafür, wählst du das Konto selbst.

**So gerechnet** zeigt dir jede Zahlung, die in dem Betrag steckt. Was nur einmal im Jahr kommt, zählt mit einem Zwölftel.

**Nach „Ja, mache ich“** rechnet der Bot ab dem genannten Tag mit dem neuen Betrag. Bei deiner Bank ändert er nichts, das machst du selbst und tippst danach auf **Bei … erledigt**. Vergisst du das Tippen, fragt er höchstens zweimal nach. Zeigt ein Kontoauszug den neuen Betrag schon, fragt er nicht mehr. Nach „Nein“ fragt er zu diesem Betrag nicht noch einmal, bei einem fehlenden Dauerauftrag zu diesem Konto gar nicht mehr. Antwortest du nicht, fragt er nach einer Woche noch ein einziges Mal.

Gefragt wird der Owner. Kommt das Geld vom Konto des Partners auf sein eigenes oder ein Haushaltskonto, fragt der Bot den Partner, wenn er selbst mit dem Bot schreibt. Kinder fragt der Bot nie. Zum selben Konto schickt er die Frage nie am selben Tag wie „Konto wird knapp“. Abschalten kannst du sie mit `/reminders`.

## CSV-Export statt Kontoauszug (Trade Republic, N26, Bitvavo)

Manche Banken bieten statt eines Monats-PDFs einen Umsatz-Export als CSV-Datei an, heute Trade Republic, N26 und die Krypto-Börse Bitvavo. Für so ein Konto lautet die Erinnerung anders:

1. In der App den Transaktions-Export für dieses Jahr erstellen und die CSV-Datei an den Bot schicken.
2. Dazu den Kontostand nennen, den deine Banking-App **gerade** zeigt, z. B. „Kontostand 1.234,56 €“. Der Export enthält keinen Kontostand. Ohne deine Zahl macht der Bot keine Karte; er rechnet sich nie selbst einen Stand aus. Schickst du die Datei ohne Text, fragt er danach.

**Welches Konto?** Nennst du keins, nimmt der Bot das Konto der Bank, von der die Datei stammt. Gibt es davon mehrere, fragt er. Nennst du ein Konto einer anderen Bank, bucht er nichts und fragt nach. Ist bei einem Konto die Bank falsch eingetragen, sag es ihm, dann korrigiert er sie.

Die Datei liest ein fester Leser im Bot, kein Sprachmodell. Sie geht also nicht an einen KI-Anbieter. Der Monats-Check umfasst die Tage nach dem zuletzt bestätigten Stand bis gestern. Umsätze von heute zählen erst beim nächsten Mal.

**Vorgemerkte Kartenzahlungen** zieht die Banking-App schon vom angezeigten Stand ab, der Export enthält sie aber erst nach der Buchung. Die Karte nennt sie als „davon noch unterwegs“. Ein schon bestätigter Stand bleibt dabei unverändert. Beim nächsten Export taucht die Zahlung auf, und der Bot weiß, dass er sie schon mitgezählt hat: Als ungeklärt gilt nur, was darüber hinausgeht. Passt sie zu einem Dauerauftrag oder Abo, bucht er sie dort. Nichts zählt doppelt; die Rechnung dazu steht unter „Details zeigen“. Beginnt der Export erst nach dem zuletzt bestätigten Tag (z. B. „dieses Jahr" im Januar), warnt die Karte stattdessen, dass Umsätze fehlen könnten. Dann lieber abbrechen und einen längeren Zeitraum exportieren.

Bei Trade Republic zusätzlich zum normalen Ablauf:

- **Sparpläne mit echter Stückzahl:** Der Export nennt die genaue Stückzahl jeder Ausführung. Der Bot muss sie nicht aus dem Kurs schätzen.
- **Genaue Stückzahl auch nachträglich:** Hast du einen Kauf gerundet eingetragen (0,5 statt 0,498753 Stück) oder eine Sparplan-Ausführung mit geschätzter Stückzahl gebucht, übernimmt der Bot die Zahl der Bank, wenn Betrag und Tag passen. Die Karte nennt beide Zahlen. Passt der Bestand dann nicht mehr zu deinen Verkäufen, lässt er deine Zahl stehen. Nimmst du den Monats-Check zurück, gilt wieder die alte.
- **Käufe, Verkäufe und Dividenden,** die noch nicht erfasst sind, bucht er mit den Werten aus dem Export. Was schon erfasst ist, hakt er ab. Jeder Eintrag zählt dabei für genau eine Zeile: Zwei gleich große Käufe kurz hintereinander werden beide gebucht. Hast du einen Kauf vor dem Beginn der Datei selbst eingetragen und enthält sie wenige Tage später einen gleich großen, bucht der Bot ihn im Zweifel nicht. Die Karte nennt dann deinen Eintrag und jeden gleich großen Kauf aus der Datei, zu dem er gehören kann. Gehört er zu keinem davon, tippe auf „Abbrechen“ und schick eine Datei, die ein paar Tage vor deinem Eintrag beginnt. Am sichersten ist immer eine Datei, die schon eine Woche vor dem zuletzt bestätigten Stand beginnt (bestätigt bis 31.10., Datei ab 24.10.). Beginnt sie später, kann ein Kauf fehlen, ohne dass die Karte davor warnt.
- **Sparplan-Kauf von Hand eingetragen?** Passen Tag und Betrag ungefähr, erkennt der Bot ihn als Ausführung des Sparplans und bucht ihn nicht noch einmal. Die Karte sagt dann, zu welchem Sparplan der Kauf zählt.
- **Vor deiner Bestandsübernahme:** Hast du beim Einrichten eingetragen, was schon im Depot liegt (Bestandsübernahme), stecken frühere Käufe und Verkäufe schon darin. Der Bot bucht sie nicht noch einmal. Nur bei einem Verkauf genau am Tag der Bestandsübernahme kann er es nicht wissen, die Karte nennt ihn dann. Zeigt der Bot danach mehr Stück als deine Bank-App, trag den Verkauf von Hand ein und nenne den Tag des Verkaufs.
- **Einzelkäufe statt einer Übernahme:** Hast du eine Position beim Einrichten als einen Bestand eingetragen, ersetzt der Bot sie auf Wunsch durch die echten Einzelkäufe aus dem Export. Dafür kommt vorher eine eigene Karte. Er ersetzt nur, wenn die Stückzahlen genau übereinstimmen. Käufe nach dem Tag deines bestätigten Kontostands werden dabei echte Käufe und mindern den Kontostand; die Karte zeigt diese Wirkung.
- **Aktiensplits, neue Kennungen und Abspaltungen** erkennt der Bot und zeigt sie auf der Karte, zum Beispiel „Muster AG: Aktiensplit am 03.06.2026, 10 → 100 Stück“. Er trägt sie nur ein, wenn sie eindeutig zu deinem Bestand passen. Sonst nennt die Karte sie mit dem Grund, und du sagst ihm danach in einem Satz, was passiert ist. Hast du den Split schon selbst gemeldet, zählt er nicht doppelt. Storniert die Bank einen Split, den du schon eingetragen hast, bittet die Karte dich, erst den Eintrag zurückzunehmen. Mehr dazu beim [Buchhalter](buchhalter.html).
- **Stornierte Käufe und Verkäufe:** Hat die Bank einen Kauf storniert, zählt er nicht. Steht er bei dir schon als Eintrag, nennt die Karte ihn, und du kannst ihn danach zurücknehmen lassen.
- **Käufe von vor einem Split,** der schon eingetragen ist, bucht der Bot nicht nachträglich, denn sonst stimmte die Stückzahl nicht mehr. Die Karte nennt sie, ihr Betrag steht unter „Alles andere“. Nachtragen geht so: Split zurücknehmen, Kauf buchen, Split neu eintragen. Ist es ein Sparplan-Kauf, bleibt sein Termin offen.
- **Unbekannte Zeilen** (eine neue Umsatzart, eine korrigierte Dividende) bucht er nicht automatisch. Die Karte nennt sie einzeln, ihr Betrag steht unter „Alles andere“.

Bei N26:

- **Export:** In der N26-App bzw. im Web-Banking die Umsätze als CSV herunterladen, am einfachsten für dieses Jahr. Exportiere das Hauptkonto und jeden Space einzeln; mischt die Datei mehrere Spaces, fragt der Bot nach einer Datei je Konto.
- **Eigene Konten:** Überweisungen an oder von einem deiner Konten erkennt der Bot an der IBAN und bucht sie als Übertrag. Kennt er die IBAN des anderen Kontos noch nicht, lernt er sie meist aus der Überweisung selbst (siehe oben), sonst steht die Zahlung einmal unter „Alles andere“.
- **Datum:** Es zählt der Buchungstag, nicht die Wertstellung.
- **Unbekannte Umsatzarten** bucht er nicht automatisch. Die Karte nennt sie einzeln, ihr Betrag steht unter „Alles andere“.

Bei Bitvavo:

- **Export:** In der Bitvavo-App bzw. im Web die Transaktionen als CSV herunterladen, am einfachsten für dieses Jahr. Als Kontostand nennst du dein Euro-Guthaben bei Bitvavo, also das Geld, das gerade nicht in Münzen steckt.
- **Zwei Konten:** Das Euro-Guthaben ist ein eigenes Konto, die Münzen liegen in einem Krypto-Depot daran, so wie bei Trade Republic Verrechnungskonto und Depot.
- **Käufe und Verkäufe** bucht der Bot centgenau mit dem Betrag, den Bitvavo abgebucht oder gutgeschrieben hat. Die Gebühr steckt darin schon und zählt nicht doppelt.
- **Staking:** Gutschriften ohne Euro-Betrag bucht er als Staking-Ertrag ins Krypto-Depot, mit Einstand 0 €. So stimmt die Stückzahl im Bot mit Bitvavo überein. Die Karte zeigt je Münze eine Summe. Eine Steuerrechnung macht der Bot dafür nicht.
- **Ein- und Auszahlungen:** Bitvavo zahlt nur auf dein verifiziertes Bankkonto aus. Sag dem Bot einmal, welches das ist, z. B. „Bitvavo zahlt auf mein Girokonto aus“. Dann bucht er Ein- und Auszahlungen als Übertrag mit diesem Konto, egal ob du zuerst die Bitvavo-Datei oder den Auszug des Girokontos schickst.
- **Nicht gebucht** werden Münzen, die du von außen ein- oder an eine fremde Adresse auszahlst, noch nicht abgeschlossene Vorgänge und Käufe, die nicht in Euro abgerechnet sind. Die Karte nennt sie mit Grund.

## Neu dabei: Einrichtung aus einer einzigen Datei

Hast du noch kein passendes Konto oder Depot, reicht es, den Export einmal zu schicken. Der Bot fragt nach dem aktuellen Kontostand, schlägt die Zinsen nach und legt Konto und Depot je per Karte an. Danach rechnet er deinen heutigen Bestand mit den echten Kaufdaten aus der Datei aus und zeigt ihn auf einer Karte. Fusionen und übliche Aktiensplits rechnet er selbst ein, der gezahlte Kaufpreis bleibt dabei gleich. Den Split nennt die Karte: Vergleiche dann bitte die Stückzahl mit deiner Bank-App. Fällige oder zurückgezahlte Anleihen nimmt er heraus. Von teils zurückgezahlten Anleihen bleibt der Rest stehen. Erkennt er eine Buchung nicht sicher, zum Beispiel einen umgekehrten Split, sagt er es dir und lässt diese Position weg; du trägst sie dann von Hand ein. Ein- und ausgezahlte Münzen bei Bitvavo erkennt er hier nicht. Bei Abspaltungen und Gratis-Aktien schlägt er einen geschätzten Einstand vor oder fragt nach. Staking-Erträge übernimmt er als eigene Zugänge mit Einstand 0 €. Bei einer Datei mit gedrucktem Stand wie von Bondora beginnt das Konto am Anfang der Datei, die echten Zinsen kommen aus ihr.

## Bondora Go&Grow (Excel-Kontoauszug)

Den Kontoauszug von Bondora Go&Grow lädst du in der Bondora-App als Excel-Datei herunter und schickst ihn an den Bot. Diese Datei enthält Zeitraum, Anfangs- und Endstand. Du musst also keinen Kontostand nennen. Auch sie liest ein fester Leser, kein Sprachmodell. Ob die Datei deutsch oder englisch ist (je nach Spracheinstellung deines Bondora-Kontos), spielt keine Rolle.

- **Verrechnungskonto:** Bondora zahlt nur auf dein verifiziertes Bankkonto aus. Sag dem Bot einmal, welches das ist, z. B. „Mein Go&Grow zahlt auf mein Testbroker Konto aus". Dann bucht er Ein- und Auszahlungen als Übertrag mit diesem Konto. Ohne Verrechnungskonto stehen sie unter „Alles andere“, und die Karte weist darauf hin.
- **Gebühr:** Bondora behält bei jeder Auszahlung 1 € ein. Der Bot bucht sie als Gebühr beim Go&Grow-Konto, die Karte zeigt sie getrennt vom Übertrag.
- **Zinsen:** Der Bot schätzt die täglichen Zinsen vorab. Der Auszug enthält die echten. Der Bot bucht die Differenz als eine Zinskorrektur und schließt die noch offenen Zinstage ab, nichts zählt doppelt.
- **Kleinstbeträge alter Bondora-Kredite** (Rückflüsse aus Krediten außerhalb von Go&Grow) bucht er als eine Summe.
- **Zeilen „Unallocated balance"** ändern deinen Stand nicht. Der Bot bucht sie nicht.

**Auf deinem Bankkonto:** Bondora zahlt über ein Sammelkonto aus, das alle Kunden teilen. Kommt eine Zahlung von Bondora auf deinem Bankkonto an, ordnet der Bot sie dem Go&Grow-Konto zu, das auf dieses Konto auszahlt. Bei einer Einzahlung an Bondora entscheidet die Bondora-Referenz im Verwendungszweck. Hinterlege sie als Kontonummer des Go&Grow-Kontos. Fehlt die Referenz und kommen zwei Go&Grow-Konten in Frage (z. B. deins und das eines anderen Haushaltsmitglieds), fragt der Bot einmal nach, welches gemeint ist. Die Karte zeigt die Zuordnung, bevor gebucht wird. Kann er eine Zahlung nicht zuordnen, steht sie unter „Alles andere“, und die Karte sagt, was hilft: bei Einzahlungen die Referenz als Kontonummer, bei Auszahlungen das Verrechnungskonto.

## Konten ohne Kontoauszug

Bargeld oder ein Konto ohne PDF-Auszug kannst du weiter per Chat abgleichen: „Auf dem Tagesgeld sind heute 5.230 €." Ein Depot gleichst du wie bisher mit dem Depotauszug ab (Foto oder PDF).
