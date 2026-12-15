---
name: arch-challenge
description: Prüfung Recherche – prüft eine neue Architektur- oder Mechanik-Entscheidung gegen etablierte Open-Source-Muster, belegpflichtig im Web, mit Verdikt ADOPT, REJECT-„bei uns anders“ oder DEFER je Einwand. Nutzen vor dem Bau bei neuer Mechanik oder neuem Sonderweg. Args = die Entscheidung.
---

# Prüfung Recherche (`/arch-challenge`)

Benennung und Mechanik folgen dem etablierten Standard; eine Abweichung braucht einen belegten Grund. Keine Angst vorm Umbau.

Wann: vor dem Bau, beim Planen, bei neuer Architektur oder Mechanik und bei einem neuen Sonderweg. Korrektheit des gebauten Codes prüft `/review-code`.

Wer: Es recherchiert, wer an der Sache im Einzelnen arbeitet: im Paket die bauende Session, bei Fragen ohne Paket die Leitung.

## Liest

Ausführer: `web-research` (Sonnet, nur Web).

- Übergeben: die Entscheidung (oder Oberfläche), der Ist-Stand und das Problem in 2–3 Sätzen, ohne private Angaben, denn er sucht im Web. Die Frage nennt Problem und Ist-Stand, nicht die gewünschte Lösung. Dazu die Abschnitte Prüfliste und Ergebnis dieses Skills wörtlich: Der Ausführer liest das Repo nicht.

## Prüfliste

Nur Belegtes.

1. Wie lösen etablierte Open-Source-Projekte bzw. der Stand der Technik dieses Problem?
2. Je Einwand gegen den vorgelegten Weg: ein konkreter externer Beleg (Projekt, offizielle Doku, RFC) mit Link, die benannte Sonderlocke (worin der Weg vom Üblichen abweicht) und eine Umbau-Skizze. Ohne Beleg zählt ein Einwand nicht.
3. Spricht ein Beleg für den vorgelegten Weg, gehört das auch ins Ergebnis.
4. Gelesenes steht getrennt von Vermutung; was gesucht und nicht gefunden wurde, steht da.

## Ergebnis

Den Kopf schreibt die Session, die Meldungen liefert der Ausführer:

```text
Stand: <Commit HEAD>
Funde: <Zahl>
Abgelehnt: <Zahl>
Erledigt: <Zahl>
Meldungen:
- Einwand · Beleg (Link) · Sonderlocke · Umbau-Skizze
Für den Weg: <Belege, die ihn stützen>
Nicht gefunden: <was gesucht und nicht gefunden wurde>
```

Ohne Einwand steht unter `Meldungen:` die Zeile `Keine Meldung.`. Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = Meldungen ohne `-> behoben`, `Abgelehnt` = mit `-> begründet: <Grund>`, `Erledigt` = mit `-> behoben` (ohne Folge-Lauf entfällt die Zeile). Das Verdikt je Einwand fällt die Session, gegen unsere dokumentierten Bedingungen (`CLAUDE.md`-Familie, n8n-Quirks, DB-Gesetz, Single-User, Kosten und Datenschutz):

- **ADOPT:** ohne Endung; der Einwand wird ein konkreter Schritt im Plan dieser Phase. Im Beleg zählt er als offen, bis der Bau ihn umsetzt; danach im Folge-Lauf (neuer Beleg auf dem neuen `HEAD`) `-> behoben`.
- **REJECT-„bei uns anders“:** `-> begründet: <Ein-Satz-Grund>`. Die Notiz geht als Fund ins Backlog (`.\scripts\dev\backlog_add.ps1 -Quelle recherche -Text '<Einwand>: bei uns anders, <Grund>'`) und damit als Vorschlag in den Rückblick.
- **DEFER:** größerer Umbau, `-> begründet: vertagt`, dazu eine Story im Backlog (`.\scripts\dev\backlog_add.ps1 -Art Story -Quelle recherche -Text '<Umbau>' -FertigWenn '<Ziel>'`).
- Widersprechen sich Beleg und unser Kontext ohne klare Entscheidung, adjudiziert ein Opus-Arbiter genau diesen Punkt (selten).

Das Ergebnis steht auch im Plan als Liste {Einwand, Beleg, Verdikt, Ein-Satz-Begründung}.

## Beleg

Im Arbeitspaket, Arbeitsordner sauber:

1. `.\scripts\dev\review_form_check.ps1 -Ergebnis <ergebnis-datei> -Pruefung recherche`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
2. `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Pruefung recherche -Bericht <ergebnis-datei>`.

Der Beleg ist nur Form: Kein Schritt verlangt ihn, denn ob ein Plan neue Mechanik bringt, erkennt kein Datei-Muster; danach fragt die Prüfung Plan. Ohne Arbeitspaket im Register gibt es keinen Beleg; dann steht das Ergebnis nur im Plan.
