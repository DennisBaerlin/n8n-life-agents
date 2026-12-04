# UI und UX: Regeln für alle Oberflächen

Die eine Adresse für Gestaltungsregeln. Gilt für alles, was Nutzer sehen: Doku-Seite, Mini-App, Wizard, Mac-App und jede Bot-Nachricht (Antworten, Karten, Knöpfe, Erinnerungen, Hinweise, Textkatalog `packages/*/locales/*.json`; Karten-Format: `packages/CLAUDE.md` *HITL-Bestätigungs-Format*). Der **Ablauf** (wer gibt wann was frei, Vorschau, Laien-Prüfung, Markierungen) steht im Skill `/ui-task`, die **Farbwerte** in `config/ui.tokens.json`. Der technische Vertrag der Mini-App bleibt `docs/package-contract.md` §3.12; er konkretisiert diese Regeln für ihre Bildschirme.

## UX-Regeln

1. **Eine Frage je Abschnitt.** Jeder Abschnitt beantwortet genau eine Frage. Nie drei Fragen in einen Abschnitt mischen. In der Mini-App steht die Frage im Kopf der `fn_app_screen_*` (`contract_lint`).
2. **Ein Zuhause je Fakt**, über alle Reiter und Seiten hinweg. Steht ein Fakt schon woanders, wird er nicht wiederholt, höchstens als Sprungziel.
3. **Kein Jargon.** Jedes Wort besteht den Laientest: Jemand ohne Technikwissen versteht es. Keine Markierung wie „nicht ermittelbar“ ohne Grund. Rechtsquellen gehören in die Erklärung, nicht auf den ersten Blick, und nennen die gängige Abkürzung mit („Zweite Berechnungsverordnung, II. BV“). Eingeführte Wörter bleiben („Puffer“).
4. **Ein Zeitraum.** Eine Anzeige zeigt einen Zeitraum, keine zwei konkurrierenden Zahlen. Lieber die verwirrende zweite Zahl entfernen, als sie zu erklären. Kurzform ohne Jahr nur im Fenster [heute − 3 Monate, heute + 9 Monate).
5. **Pille = kurze Hervorhebung, höchstens zwei Wörter** („pausiert“, „unter Puffer“), und nur, wenn hier etwas ist. **Liste zum Abarbeiten** (Monats-Check): Jede Zeile trägt ihren Stand als Pille in einer Form (helle Fläche, Punkt, Wort in `ink`): „erledigt“ mit grünem Punkt (`ok`), „fehlt noch“ mit gelbem (`warn`), kein Haken davor oder darin; was nicht mehr zählt (geschlossenes Konto), bleibt ohne Pille. Überall sonst keine grünen Pillen bei „alles gut“. Beträge und Daten stehen nie in der Pille, sondern in der Erklärung (Regel 15).
6. **Summen sichtbar als Summen beschriften** („zusammen …“), nie über einer einzelnen Zeile.
7. **Entfernen vor Erklären.** Eine Erklärung auf dem ersten Blick ist ein Zeichen, dass die Darstellung falsch ist; Hintergrund gehört hinter ein ⓘ (Regel 15).
8. **Lange Listen kurz halten** (aufklappbare Zeilen), Betrag rechts, Balken nur mit Zielbetrag.
9. **Im Zustand mit Daten prüfen**, alle Zustände aus dem erfundenen Datenmodell, nicht nur den Leerzustand.
10. **Eine Frage je Wizard-Seite**, ein Hauptknopf, Zurück als Link.
11. **Helfen, wo es geht: konkret und vorausgefüllt.** Was die Oberfläche selbst wissen oder prüfen kann, füllt sie vor oder zeigt es (echter Gerätename, echte Adresse, echte Konto-Angabe in Anleitungsbildern statt Platzhalter); vorgeschlagen wird nur, was geprüft ist. Echte Werte nur lokal anzeigen, nie loggen. Bleibt ein Feld leer, sagt ein grauer Hilfstext, was hineingehört; ein ausgelesener Wert hat Vorrang.
12. **Feld zuerst.** Das Eingabefeld steht direkt nach der Anleitung, was nur zusätzlich erklärt (Bild, Begründung), darunter.
13. **Bilder zeigen Dinge.** Eine Animation zeigt Gegenstände und Symbole statt abstrakter Wörter und nutzt die vorhandenen Figuren (Haus, Wolke, Handy).
14. **Nur versprechen, was stimmt.** Ein Werbesatz verspricht nie mehr als das Kleingedruckte. Vertraglich Zugesagtes heißt „vertraglich“, Angaben des Anbieters „laut Anbieter“. Nie „vergessen“ oder „sofort gelöscht“ schreiben. „30 Tage“ steht immer mit „laut Anthropic“, länger nur bei Verdacht auf Missbrauch oder Gesetz.
15. **Erklärung bei Bedarf, einheitlich.** Gibt es zu einer Pille etwas zu erklären, trägt sie ein ⓘ. Antippen klappt die Zeile auf, eine Zeile mit ⓘ-Pille ist deshalb immer aufklappbar. Die Erklärung steht zuoberst und beginnt mit ⓘ, damit sie erkennbar zur Pille gehört. Drüberfahren mit der Maus ergänzt das nur, denn am Handy gibt es kein Drüberfahren. Was sich nicht aufklappen lässt (Kopf einer Seite) oder schon aufgeklappt ist (Zeile im Aufklappen), bekommt ein eigenes ⓘ, das die Erklärung direkt darunter öffnet.
16. **Zu jedem Problem steht, was man tun kann.** Unter der Erklärung einer gelben oder roten Pille folgt ein Absatz „Das kannst du tun: …“ mit konkreten Schritten.
17. **Farbe nach Dringlichkeit, auf Pillen und Hinweisen gleich.** Rot: Es fehlt bald Geld, oder es entsteht Schaden, wenn nichts passiert. Gelb: Es gibt etwas zu tun, aber nichts ist akut. Grün: nur „erledigt“ in einer Liste zum Abarbeiten (Regel 5). Ohne Farbe: nur Information oder Zustand.
18. **Im Aufklappen sagt jede Zeile, worauf sie sich bezieht.** Lose Sätze ohne Bezug gehören nicht hinein; eine Rechnung endet mit ihrer Ergebnis-Zeile („Tiefster Stand am 24.11.“).
19. **Der erste Blick ist knapp.** Keine Füllwörter und Trennpunkte, wo eine Wortgruppe reicht („20.000 € bis 06.2040“).
20. **Geld der Kinder zählt in keine Summe des Haushalts**, und der Kopf sagt das. Ihre Zeilen tragen Name und Streifen, nie nur Farbe.
21. **Listen im Chat haben eine Form** (Vertrag §3.13): Kopfzeile ohne Anrede (wie viele, „zusammen …“); fette Gruppen-Überschrift nur bei mehr als einer Gruppe, Kinder und Pausiertes je in eigener Gruppe; eine Zeile je Eintrag mit Symbol, fettem Namen und der wichtigsten Angabe (Betrag so, wie er abgebucht wird, umgerechnet nur in Summen); Einzelheiten im aufklappbaren Kasten, bei einem Eintrag direkt darunter; was fehlt, steht als Marke in der Zeile; Symbol nur aus Daten; leer = ein Satz und eine Frage. Danach schreibt der Assistent genau einen kurzen Satz, bei Lücken einen Satz und eine Frage. „Betrag rechts“ (Regel 8) kann eine Telegram-Nachricht nicht.
22. **Der erste Satz trägt die Botschaft.** Jede Nachricht sagt im ersten Satz, was passiert und was es für den Nutzer heißt. Das gilt besonders für ungefragte Nachrichten (Erinnerungen, Hinweise, Wächter), denn dort weiß niemand, worum es geht. Namen, Zahlenreihen, Kästchen und Symbole kommen danach. Eine Liste, nach der jemand gefragt hat, beginnt mit ihrer Kopfzeile (Regel 21).
    - Schlecht: „🏋️ Beispielfit“, darunter „29,90 € → 34,90 €“. Wer das liest, weiß nicht, ob etwas passiert ist oder ob er etwas tun muss.
    - Gut: „Dein Fitnessstudio Beispielfit wird laut Anbieter ab März teurer: Du zahlst dann 5 € mehr im Monat. 🏋️ Ab März 34,90 € statt 29,90 €.“

## Sprache

- **Zielgruppe sind Familien:** Alles, was ein Nutzer sieht (App, Wizard, Bot-Texte und Karten, Mini-App, Nutzer-Seiten der Doku, README-Kopf), spricht Familien ohne Technikwissen an. lifeagents ist die Hilfe, die da ist, wann immer jemand in der Familie Hilfe braucht. Entwickler-Seiten (Selbst betreiben, Pakete, Mitwirken, Referenz) bleiben für Entwickler.
- **Name und Wer hilft:** In Titeln nur „lifeagents“ (n8n nur als technische Grundlage), in Sätzen „dein Assistent“; „Bot“ nur, wo Telegram gemeint ist.
- Deutsch, du, kurze Sätze. Fachwörter nur, wenn es sie braucht, und dann einmal erklärt.
- **Knopf-Text:** Ein Knopf sagt, was man bekommt oder was passiert: „Wohin mit dem Geld?“, „Weiter zu Telegram“, nie allgemein wie „OK“, „Weiter“ oder „Was jetzt?“. Knöpfe einer Nachricht nennen denselben Gegenstand („Ja, merken“ / „Nein, nicht merken“), höchstens etwa 25 Zeichen. Wächter: `contract_lint` (44) mit Sperrliste und begründeten Ausnahmen, dazu der Prüfer `ui-review`.
- **Koreanisch:** Die Ergebnis-Zeile eines Knopfs (`<knopf>_done`) steht in der Kurzform -함/-됨/-음, ganze Sätze sind höflich (-요). Wächter: `contract_lint` (44).
- Beispiele nur mit erfundenen Werten, nie mit echten Namen, Beträgen oder Konten.

## Farben und Formen

- **Ein Zeichen für alle Oberflächen:** Das Projekt-Zeichen (Sprechblase mit Giebeldach und Häkchen) steht nur in `config/ui.mark.svg`; die Doku-Seite bekommt ihr Partial daraus erzeugt (`scripts/build_ui_tokens.ps1`), jede andere Oberfläche übernimmt die `<path>`-Zeilen 1:1 (Farben dürfen abweichen), und `ui_token_lint` weist ein abweichendes oder altes Zeichen ab.
- **Nie Werte fest eintragen.** Eine Oberfläche nutzt `var(--token)`; ihre Variablen kommen als erzeugter Block aus `config/ui.tokens.json` (`scripts/build_ui_tokens.ps1`). Zur Laufzeit wird nichts nachgeladen. `scripts/ui_token_lint.ps1` weist neue feste Farben ab.
- **Geteilte Bausteine** (Schritt-Leiste von Start-App und Fragebogen): Quelle `config/ui.steps.*`, dasselbe Skript kopiert sie wortgleich als markierten Block in jede Oberfläche (`Get-UiCopies` in `scripts/lib/ui_tokens.ps1`), der Lint prüft die Kopien.
- **Texte einer Oberfläche ohne Bau-Schritt** (Start-App): aus dem Textkatalog `packages/core/locales/<code>.json`, dasselbe Skript schreibt die Schlüssel mit den registrierten Präfixen als Block (`Get-UiLocaleBlocks`), `ui_token_lint` prüft ihn gegen den Katalog, `locale_lint` Vollständigkeit und Platzhalter.
- **Neue Farbe nötig?** Erst fragen, ob eine vorhandene Rolle passt. Sonst ein Token mit Verwendung in der Farbdatei und mit Kontrast-Paarung.
- **Lesen:** `ink` auf `bg`. Der Hauptknopf ist `ink` mit `bg` als Schrift.
- **Akzent:** `accent` für Links und „läuft“, `accent-pale` als Fläche für Gewähltes, Text darauf `ink`.
- **Zustandsfarbe nie allein:** `ok`, `warn` und `alert` nur als Punkt oder Rand. Die Fläche kommt von `*-wash`, die Schrift ist `ink`, und die Bedeutung steht zusätzlich im Text.
- **Kontrast:** Text mindestens 4,5:1 auf seiner vorgesehenen Fläche, hell und dunkel; Punkte und Ränder 3:1, begründete Ausnahmen stehen an der Paarung in der Farbdatei.
- **Formen:** `radius` für Flächen (Karten und Hinweise von Doku-Seite, Wizard und Start-App), `radius-pill` für Knöpfe und Chips, Trennlinie statt Schatten. Schatten nur beim Überfahren. Bewegung ruhig, 0,18 s.
- **Listen-Flächen** (Mini-App, ihre Zeichnungen in Erklär-Bild und Ankündigungs-Film, Listen-Bilder im Chat) haben keine abgesetzten Karten: oben ein getöntes Kopf-Band über die volle Breite (`bg-soft`) mit Titel und großer Zahl, darunter eine durchgehende Fläche (`bg`). Jeder Abschnitts-Name steht in einem Band in der Tönung des Kopfs, die Zeilen bleiben auf der Fläche und sind durch `hairline` getrennt, ein Abschnitt endet mit einer Linie. Beginnt ein Abschnitt direkt unter dem Kopf, bleibt ein schmaler Streifen Fläche dazwischen. Innenabstand 20 px, keine Akzent-Kante; gerundet sind dort nur Kleinteile (Pille und Balken mit `radius-pill`).
- **Schrift:** Systemschrift (`font`), keine Schriftdatei und kein CDN. Ausnahme Bild-Karten (unten).
- **Mini-App:** Flächen und Text kommen von Telegrams Theme (`--tg-theme-*`): die Fläche von `bg_color`, Kopf- und Abschnitts-Band von `secondary_bg_color`; Akzent und Zustand aus der Farbdatei. Bedeutung je Element: `docs/package-contract.md` §3.12.

## Bild-Karten

Listen im Chat als fertig gemaltes Bild (Bild-Maler `provisioning/card_renderer`, Vorlagen `packages/core/build/cards`, Zuordnung von der Listen-Karte v1 in `list_picture.js`). Es gelten die Listen-Regeln oben; dazu:

- **Größe:** 800 Pixel breit (400 Punkte mal zwei), höchstens 1.280 hoch.
- **Eine Zeilenform für alle Listen:** Name und Betrag oben, Zusatz-Angaben darunter (Owner: die Zeilen der festen Ausgaben sind der Standard, keine gestauchte Form). 2 bis 7 Einträge in einem Bild; wird es zu hoch oder sind es mehr, je Gruppe ein Bild, große Gruppen in gleich große Teile („Teil 1 von 2“, Kopf „alle 14 zusammen“). Mehr Bilder als die Grenze, 0 oder 1 Eintrag: Text-Liste.
- **Kein Fakt nur im Bild:** unter dem Bild steht genau eine Zeile Text (die Kopfzeile, fehlt bei Einträgen etwas, statt ihrer die Nachfrage), alles Weitere über den Knopf „Als Text zeigen“; er schickt die Text-Liste ohne Modell-Lauf. Bei einer ungefragten Bild-Nachricht ist diese Zeile der erste Satz nach Regel 22. Mehr als ein Bild: zuerst eine Ankündigung mit dem Knopf „Alles als Text-Liste“, die Bilder nennen „Bild i von n“, Knopf nur am letzten.
- **Schutz:** jedes Bild geht mit `protect_content` hinaus (kein Weiterleiten, kein Speichern, auch nicht durch den Owner); die Text-Liste hinter dem Knopf bleibt normaler Text.
- **Ersatz:** kein Bild-Maler, Malen zu langsam (`cards.paint_budget_ms`), fremde Schrift oder ein abgelehntes Foto → die Text-Liste. Name, Zusatz und Unterzeile brechen auf zwei Zeilen um, erst danach kürzt „…“; der Betrag nie.
- **Auch Erinnerungen** dürfen als Bild kommen („Kredit bald abbezahlt“, Vorlage `progress`): eine Zeile mit dem Kern-Satz darunter, dieselben Knöpfe wie die Text-Fassung und „Als Text zeigen“ (derselbe Wortlaut, frisch aus der einen DB-fn der Text-Fassung); ohne Bild kommt die Text-Fassung, nie beides. Eine Marke steht dort links unter der Zeile und nur, wenn etwas zu tun ist („fehlt Geld“); in einer Liste zum Abarbeiten (Vorlage `list`) steht der Stand rechts in der Zeile (Regel 5). Listen zum Abarbeiten sind Monats-Check und Renten-Check: ab zwei Einträgen Vorlage `list`, bei einem `progress` ohne Felder; die Zeile unter dem Bild sagt, was zu schicken ist (bei mehreren Bildern je Bild für dessen Einträge), am letzten Bild „Als Text zeigen“ bzw. „Alles als Text-Liste“ und Abschalten. Ob ein Bild auch mit der späteren Marke „fehlt noch“ in die Höhe passt, wird beim Senden mitgemalt; passt es nicht, kommen mehr, kleinere Bilder.
- **Frage mit Bild** (Erinnerung mit Antwort-Knöpfen, z. B. „Preis gestiegen“): die Zeile unter dem Bild ist der Kern-Satz samt Frage, die Antwort-Knöpfe bleiben am Bild, dazu „Als Text zeigen“ (dieselbe Frage als Text mit denselben Knöpfen) und „Solche Erinnerungen abschalten“. Nach dem Tipp steht die Auswahl unter dem Bild und die Knöpfe verschwinden wie bei Text; das gilt für alle Bild-Karten (Listen, Kredit).
- **Ungefragte Bild-Frage aus dem Berater-Wächter** („Konto knapp“): höchstens eine je Tag als eigene Nachricht, sonst bleibt der Punkt Zeile der Sammel-Meldung; Knöpfe „Lösungen zeigen“ (Berater), „Als Text zeigen“ und „Plan-Hinweise abschalten“ (derselbe Schalter wie an der Sammel-Meldung). Zusatz-Knöpfe stehen auch an der Text-Fassung. Dieselbe Bild-Karte bekommt der Hinweis im Plan-Gespräch, mit seinen eigenen Knöpfen und ohne Abschalten.
- **Vorschläge zum Eintragen** (Dauerauftrag-Vorschläge nach dem Kontoauszug): ab 2 Vorschlägen ein Listen-Bild als Frage mit „Alle N eintragen“, „Einzeln entscheiden“ (die Einzel-Nachrichten), „Keine eintragen“ und „Als Text zeigen“; nach „Alle“ steht am Bild nur die kurze Ergebnis-Zeile, Hinweise wie die Cashflow-Warnung kommen als eigene Nachricht. Ein Vorschlag bleibt eine Einzel-Nachricht.
- **Bestätigungs-Karten** (Vorlage `object`, Zuordnung `object_picture.js`): klein die Aktion, groß der Name, darunter Felder. Die eine Zeile darunter nennt den ersten Knopf. Die Knöpfe heißen wie die Handlung (Anlegen, Ändern, Buchen, Löschen, Beenden) und stehen fest je Art: „Anpassen“ und „Abbrechen“ bei Anlegen, Ändern und Buchen, „Behalten“ ohne „Anpassen“ bei Löschen und Beenden (Owner). Zu hohe Karten kommen kompakt, dann als mehrere Bilder (Knöpfe am letzten), dann als Text; ebenso, wenn das Malen länger als `cards.confirm_budget_ms` dauert. Mechanik: `docs/reference/core.md` *Bestätigungs-Karten*.
- **Balken** nur mit Zielbetrag; beim Fortschritt in Feldern steht unter jedem Feld der Monat, der laufende fett.
- **Die Vorlage enthält kein Wort und keine Farbe:** Texte kommen fertig formatiert aus dem Katalog, Farben und Projekt-Zeichen aus dem erzeugten Block der Fläche `cards` (`tokens.mjs`).
- **Fuß:** Projekt-Zeichen und Stand-Datum, damit ein altes Bild im Verlauf als alt erkennbar ist.
- **Abweichungen mit Grund:** eine Schriftdatei (Pretendard, der Server hat keine Systemschrift) und Emoji als mitgelieferte Bilder (Twemoji; im Bild malt der Server, nicht das Handy). Im Bild gibt es kein Aufklappen und kein ⓘ; Erklärung und „Das kannst du tun“ stehen in der Text-Liste und im Satz des Assistenten.

## Prüfen

Was mechanisch geht, prüft der Commit (`ui_token_lint`, `locale_lint`, `contract_lint`). Was gelesen werden muss, prüft die feste Liste in `/ui-task` und der Prüf-Agent `.claude/agents/ui-review.md`. Der Agent meldet nur; die Entscheidung bleibt beim Owner. Ändert ein Push Nutzer-Texte (Textkatalog, Karten-Vorlagen), sperrt ihn die Prüfung vor dem Push ohne Laien-Prüfstempel (`scripts/ui_text_review_stamp.ps1`).

## Bei uns anders

Ergebnis der Muster-Prüfung (`/arch-challenge`), damit die Punkte nicht wiederkommen:

- **Eigener Generator und Lint statt Style Dictionary und stylelint:** Node gibt es nur im Wegwerf-Container (Bild-Maler), nicht in der Toolchain, und stylelint prüft weder SVG-Attribute noch JS-Strings. Das Format bleibt DTCG, ein späterer Wechsel braucht keinen Farb-Umbau.
- **Hell und Dunkel als Gruppen, ohne Resolver-Datei:** Die Farbdatei liest nur unser Skript.
- **Vorschau-Seite statt Pflicht-Check am PR (Chromatic, Vercel):** Das sind kostenpflichtige Fremddienste, und bei einer einzigen prüfenden Person wäre der Pflicht-Check nur Papier.
- **WCAG 2 statt APCA:** WCAG 3 ist noch Entwurf, 4,5:1 bleibt die geltende Schwelle. Eine Prüfung am fertigen Bild (axe) folgt erst, wenn ein Fund zeigt, dass die Paar-Liste etwas verpasst.
- **Bild-Karten mit satori und resvg statt Browser ohne Fenster:** Chrome läuft nicht auf Alpine und bräuchte Sonderrechte und viel Speicher; satori + resvg ist der Weg großer Vorschau-Bilder ohne Browser (Muster-Prüfung im Bau-Plan des Bild-Malers). Alternative Takumi erst, wenn resvg einen Darstellungsfehler zeigt.
- **Bild als Inhalt, Schutz als Zusatz:** `protect_content` gäbe es auch für Text-Nachrichten; das Bild steht, weil es der Inhalt ist (Owner-Standard Bild-Karten), nicht wegen des Schutzes. Die Text-Fassung hinter „Als Text zeigen“ bleibt normaler Text.
