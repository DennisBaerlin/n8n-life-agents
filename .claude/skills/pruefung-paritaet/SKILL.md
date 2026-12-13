---
name: pruefung-paritaet
description: Prüfung Parität – vergleicht eine neue Paket-Oberfläche (neues Paket, neues tool_*-/fn_*-Analog, Core-Single-Paket-Naht) mit dem Referenz-Analog nach der Paritäts-Checkliste; Ergebnis in fester Form, Beleg über sprint_beleg.ps1. Args = die neuen Dateien und das Analog.
---

# Prüfung Parität (`/pruefung-paritaet`)

Wann: bei einer neuen Paket-Oberfläche, also neuem Paket, neuem `tool_*`- oder `fn_*`-Analog und an der Core-Single-Paket-Naht. Den Beleg verlangt die Technik bei neuem Paket und neuem Werkzeug (`config/process.json`, `way.evidence`).

## Liest

Ausführer: `parity-check` (Sonnet, nur lesen).

- Übergeben: die neuen oder geänderten Dateien und das Referenz-Analog (ohne Angabe `finance`).
- Der Ausführer liest selbst die Checkliste in `docs/package-contract.md` §8, die `CLAUDE.md` der berührten Ordner und das Analog im Code, nicht aus dem Gedächtnis.

## Prüfliste

Nur Richtigkeit, kein Stil; Logikfehler gehören zur Prüfung Code.

1. Jeder Punkt der Checkliste in `docs/package-contract.md` §8 einzeln gegen das Analog.
2. Eine Abweichung ist in Ordnung, wenn im Code oder in einer `CLAUDE.md` ein belegter Grund steht (n8n-Quirk, DB-Gesetz, Single-User). „YAGNI“ ist keiner.

## Ergebnis

Den Kopf schreibt die Session, die Meldungen liefert der Ausführer:

```text
Stand: <Commit HEAD>
Funde: <Zahl>
Abgelehnt: <Zahl>
Erledigt: <Zahl>
Meldungen:
- Punkt der Checkliste · im Analog (Datei:Zeile) · neu (fehlt oder Datei:Zeile) · kleinste Änderung
Trifft nicht zu: <Punkte>
```

Ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = Meldungen ohne `-> behoben`, `Abgelehnt` = mit `-> begründet: <Grund>`, `Erledigt` = mit `-> behoben` (ohne Folge-Lauf entfällt die Zeile). Eine Meldung ohne Endung ist offen. `-> behoben` steht nur im Folge-Lauf an einer offenen Meldung des Belegs davor.

## Beleg

Im Arbeitspaket, alles committet:

1. `.\scripts\dev\pruefung_form_check.ps1 -Ergebnis <ergebnis-datei> -Pruefung paritaet`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
2. `.\scripts\dev\sprint_beleg.ps1 -Sprint <s> -Paket <p> -Pruefung paritaet -Bericht <ergebnis-datei>`.

Offene Meldungen: einarbeiten, committen, die Prüfung über die Änderung noch einmal, neuer Beleg mit `Erledigt:`. Ohne Arbeitspaket im Register gibt es keinen Beleg; dann steht das Ergebnis im Bericht an die Leitung.
