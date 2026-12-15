---
name: review-plan
description: Prüfung Plan – frischer Blick auf eine Plan-Datei oder die Zustands-Tabelle von Bot-Texten und Knöpfen gegen Story und Repo-Gesetze; Ergebnis in fester Form, Beleg über sprint_evidence.ps1. Nutzen bei fn_*/Schema/Trigger/Auth/neuem Agent oder Werkzeug und jeder Zustands-Tabelle. Args = Plan-Pfad.
---

# Prüfung Plan (`/review-plan`)

Wann: bei `fn_*`, Schema, Trigger, Anmeldung, neuem Agenten oder Werkzeug und für jede Zustands-Tabelle (`/build-ui` §2). Den Beleg verlangt die Technik bei riskantem Plan und bei Zustands-Tabelle (`config/process.json`, `way.evidence`). Höchstens zwei Runden; jede Runde liest die neue Fassung ganz.

## Liest

Ausführer: `plan-reviewer` (Opus, nur lesen), ohne die Herleitung.

- Übergeben: Pfad der Plan-Datei (oder der Vorlage mit Zustands-Tabelle und Achsenliste) und Pfad des Briefs mit der Story und ihrem „Fertig ist es, wenn“.
- Der Ausführer liest selbst: Root-`CLAUDE.md`, die `CLAUDE.md` jedes berührten Ordners, die Regeln unter `.claude/rules/` zu den berührten Dateitypen, `/build-feature` §2, bei Texten `/build-ui` §2, und den Code, auf den der Plan sich stützt.

## Prüfliste

Nur Richtigkeit, kein Stil.

1. Jede Annahme über den Code stimmt: Funktions-, Datei- und Tabellennamen sind nachgeschlagen.
2. Der Plan erfüllt das „Fertig ist es, wenn“ der Story, nichts fehlt. Baut er mehr oder anderes, nennt die Zeile `Abweichung:` es.
3. Ein Referenz-Analog ist benannt; eine Abweichung davon hat einen belegten Grund.
4. Jede berührte Oberfläche steht mit ihrem Gate und ihren Fehlerfällen da, und der geplante Test kann den Fehler fangen (erst der Test, dann der Bau).
5. Die Zeilen aus `/build-feature` §2 stehen da: `Plan-Reviewer:`, `Denkstufe:`, `Kosten:`, `Abweichung:`.
6. Zustands-Tabelle: jede Zeile gegen jeden Zustand, in dem ein Nutzer sie sehen kann. Ein Zustand zählt nur, wenn er im Code belegt ist; fehlende und erfundene Achsen sind beide ein Fund.
7. Bringt der Plan neue Architektur oder Mechanik, steht das Ergebnis von `/arch-challenge` darin.
8. Jeder abgelehnte Fund der Runde davor steht mit Grund im Plan.

## Ergebnis

Den Kopf schreibt die Session, die Meldungen liefert der Ausführer:

```text
Stand: <Fingerabdruck der abgelegten Fassung>
Funde: <Zahl>
Abgelehnt: <Zahl>
Meldungen:
- hoch|mittel|niedrig · Stelle im Plan · was nicht stimmt · Beleg (Datei:Zeile) · kleinste Änderung
Nicht geprüft: <was der Ausführer nicht prüfen konnte>
```

Höchstens 10 Meldungen, die wichtigsten zuerst; ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = alle Meldungen, `Abgelehnt` = Meldungen mit `-> begründet: <Grund>`. Eine Meldung ohne Endung ist offen und wird eingearbeitet; `-> behoben` gibt es hier nicht, die nächste Runde prüft die neue Fassung.

## Beleg

Im Arbeitspaket:

1. Plan ablegen: `.\scripts\dev\sprint_way.ps1 -Sprint <s> -Paket <p> -Plan <plan-datei>`; die Ausgabe nennt den Fingerabdruck für `Stand:`.
2. `.\scripts\dev\review_form_check.ps1 -Ergebnis <ergebnis-datei> -Pruefung plan`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
3. `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Pruefung plan -Bericht <ergebnis-datei>`; jede Runde ein eigener Beleg.

Die Plan-Zeile `Plan-Reviewer:` nennt Runde, Funde und abgelehnte. Ohne Arbeitspaket im Register gibt es keinen Beleg; dann trägt die Plan-Zeile das Ergebnis.
