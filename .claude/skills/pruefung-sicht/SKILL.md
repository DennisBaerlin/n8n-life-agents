---
name: pruefung-sicht
description: Prüfung Sicht und Laien – vor jeder Vorlage an den Owner und bei geänderten Nutzer-Texten liest ein frischer Prüfer Bilder und Texte gegen die UI-Regeln wie ein Laie; Ergebnis in fester Form, Beleg über sprint_beleg.ps1 plus Vorschau- und Laien-Stempel. Args = Aufnahme-Ordner, ein Satz zur Änderung.
---

# Prüfung Sicht und Laien (`/pruefung-sicht`)

Wann: vor jeder Vorlage an den Owner (Bilder, Vergleich, Text-Vorschau), auch auf seinen Wunsch, und bei geänderten Nutzer-Texten (`/ui-task` §1). Modelle finden dabei nicht alles und melden auch Falsches; die Prüfung ersetzt den Owner nicht.

## Liest

Ausführer: `ui-review` (Sonnet, ohne Shell), liest wie jemand ohne Technikwissen.

- Übergeben: der Ordner `.local/ui_review/<name>/nachher/` oder `.local/vorschau/<name>/` und ein Satz, was sich geändert hat. Darin liegen Bilder (`<reiter>-light.png`, `<reiter>-dark.png`, bei Varianten je Variante ein Bild, auch Bild-Karten) und Texte (`<reiter>.txt`) einer Oberfläche, oder nur `texte.md` mit Bot-Nachrichten: je Nachricht wann sie kommt, wer sie sieht, Text vorher und nachher. Platzhalter in geschweiften Klammern liest er wie einen typischen Wert. Der Abschnitt „Weitere geänderte Dateien“ nennt nur Pfade und ist kein Prüfgut.
- Der Ausführer liest selbst `docs/reference/ui.md`, bei der Mini-App dazu `docs/package-contract.md` §3.12 ab *Structure rules* (was dort ausdrücklich vorgesehen ist, ist kein Verstoß).

## Prüfliste

Nur Regeln, kein Geschmack. Erst alle Texte, dann die Bilder hell und dunkel, über alle Reiter und Nachrichten hinweg: Dopplungen fallen nur so auf. Bewertet wird nur „Nachher“.

1. Erster Satz (Regel 22), bei jeder Nachricht zuerst: Kommt sie ungefragt aufs Handy, weiß man nach dem ersten Satz, was passiert ist und was es heißt? Beginnt sie mit einem Namen, einer Zahl, einem Symbol oder einem Titel ohne Aussage, ist das ein Verstoß, auch wenn die Aussage weiter unten steht.
2. Zeichen (nur bei Bildern): Wo die Oberfläche ein Zeichen zeigt (Kopfzeile, Avatar, Fußzeile, Icon), ist es das Projekt-Zeichen aus `config/ui.mark.svg` (Sprechblase mit Giebeldach und Häkchen), kein Kreis, Buchstabe oder älteres Zeichen; sonst Regel `Zeichen`.
3. Jede Regel aus *UX-Regeln*, *Sprache* und bei Bildern *Farben und Formen*: Welche eine Frage beantwortet jeder Abschnitt? Versteht jedes Wort jemand ohne Technikwissen?
4. Nur Geprüftes wird vorgeschlagen: kein ungeprüfter Vorschlag oder Chip im Fehlerfall.
5. Vorhandene Projekt-Assets sind genutzt (etwa Persona-Sticker aus `packages/core/build/stickers/`) statt einer Neuzeichnung.
6. Jeder Knopf sagt, was man bekommt oder was passiert (Regel *Knopf-Text*), auch wenn sein Text auf keiner festen Liste steht.

Kein Fund: die Werte (alle erfunden) und eine Häufung von Hinweisen, denn das Datenmodell zeigt absichtlich viele Zustände zugleich; derselbe Hinweis an zwei Orten ist ein Fund.

## Ergebnis

Die Datei heißt `bericht.md` im geprüften Ordner. Den Kopf schreibt die Session, die Meldungen liefert der Ausführer:

```text
Stand: <Commit HEAD>
Funde: <Zahl>
Abgelehnt: <Zahl>
Erledigt: <Zahl>
Meldungen:
- Änderung · Regel <Name>, <Reiter oder Schlüssel>, <Stelle>: <was auffällt, ein Satz>. Vorschlag: <kleinste Änderung>. Sicherheit: hoch|mittel|niedrig
- Bestand · Regel ...
Geprüft: <Anzahl Bilder>, <Anzahl Texte>
```

Zuerst `Änderung` (höchstens 10, was die genannte Änderung berührt), dann `Bestand` (höchstens 5, nur grobe Verstöße; ein Umbau ist kein Vorschlag), die wichtigsten zuerst. Jede Meldung steht in einer Zeile und endet vor ihrer Endung mit `Sicherheit: hoch|mittel|niedrig`; daran erkennen die Stempel-Skripte sie, keine andere Zeile endet so. Ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Bei `texte.md` zählt `Geprüft:` die Nachrichten.

Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = Meldungen ohne `-> behoben`, `Abgelehnt` = mit `-> begründet: <Grund>`, `Erledigt` = mit `-> behoben` (ohne Folge-Lauf entfällt die Zeile). Eine Meldung ohne Endung ist offen; `-> Wahl: <Empfehlung>` (als Wahl mit Empfehlung vorgelegt) bleibt offen. `-> behoben` steht nur im Folge-Lauf an einer offenen Meldung des Belegs davor.

## Beleg

Nach dem Commit des Gebauten:

1. `.\scripts\dev\pruefung_form_check.ps1 -Ergebnis <ordner>\bericht.md -Pruefung sicht`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
2. Im Arbeitspaket: `.\scripts\dev\sprint_beleg.ps1 -Sprint <s> -Paket <p> -Pruefung sicht -Bericht <ordner>\bericht.md`.
3. Offene Meldungen beheben, begründen oder als Wahl vorlegen; nach Korrekturen Commit, Vorschau neu, Prüfung erneut, neuer Beleg mit `Erledigt:`.
4. Stempel, sobald jede Meldung eine Endung hat: vor jeder Vorlage der Vorschau-Stempel `.\scripts\preview_review_stamp.ps1 -Dir <ordner>`; bei einer Änderung an `locales/*.json` oder Karten-Vorlagen der Laien-Stempel `.\scripts\ui_text_review_stamp.ps1 -Dir .local\ui_review\<kurzname>\nachher` (eigener Aufruf vor dem Push, Regeln im Kopf des Skripts). Der Laien-Stempel nimmt nur `-> behoben` und `-> begründet: <Grund>`; `-> Wahl:` gilt nur für den Vorschau-Stempel. Die Stempel prüfen die Sperren; der Beleg zeigt der Leitung den Lauf.

Ohne Arbeitspaket im Register entfällt Schritt 2; das Ergebnis geht mit in die Vorschau-Nachricht.
