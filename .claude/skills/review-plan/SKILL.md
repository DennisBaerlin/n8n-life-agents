---
name: review-plan
description: Prüfung Plan – frischer Blick auf jeden Plan vor dem Bau, kurz mit vier Fragen oder voll bei riskanten Plänen, samt Zustands-Tabelle von Bot-Texten und Knöpfen; Ergebnis in fester Form, Beleg über sprint_evidence.ps1. Nutzen für jeden Plan, vor dem Bau und am Nachschau-Punkt. Args = Plan-Pfad.
---

# Prüfung Plan (`/review-plan`)

Wann: für jeden Plan vor dem Bau und erneut am Nachschau-Punkt, auch ohne Brief und außerhalb eines Sprints. Welche Form gilt, sagt `sprint_way.ps1` (`config/process.json`, `way.evidence`): voll bei riskanten Plänen, sonst kurz. Jede Runde liest die neue Fassung ganz.

## Formen

- **Kurz:** eine Runde, nur die vier Fragen unten; trifft der Plan Texte oder Knöpfe, dazu Punkt 6 der Prüfliste (Zustands-Tabelle); baut der Plan eine Sperre, dazu Punkt 9.
- **Voll:** die ganze Prüfliste, höchstens zwei Runden.

Die vier Fragen (beide Formen):

1. Dient jeder Teil dem Fertig-wenn?
2. Gibt es einen kleineren Weg?
3. Entsteht etwas, das selbst geprüft und gepflegt werden muss?
4. Gibt es im Repo schon etwas, das das tut oder das man erweitern kann (Katalog der Analoge im Paket-Vertrag, Katalog der fn-Funktionen, scripts/lib)?

Zu Frage 4 prüft der Prüfer die Zeile `Vorhandenes:` des Plans nach und sucht selbst an den drei Orten (`docs/package-contract.md` §8, `docs/fn_catalog.md`, `scripts/lib/`). Vorhandenes und harte Vorgaben gehen vor, ein Muster aus der Recherche ersetzt sie nur mit belegtem Grund; daneben bauen ist verboten, und ein Umbau von Vorhandenem ist eine eigene Entscheidung, nie Teil des Pakets ohne das Wort des Owners.

## Liest

Ausführer: `plan-reviewer` (Opus, nur lesen), ohne die Herleitung.

- Übergeben: Pfad der Plan-Datei (oder der Vorlage mit Zustands-Tabelle und Achsenliste) und Pfad des Briefs mit der Story und ihrem „Fertig ist es, wenn“.
- Der Ausführer liest selbst: Root-`CLAUDE.md`, die `CLAUDE.md` jedes berührten Ordners, die Regeln unter `.claude/rules/` zu den berührten Dateitypen, `/build-feature` §2, bei Texten `/build-ui` §2, und den Code, auf den der Plan sich stützt.

## Prüfliste

Volle Form; nur Richtigkeit, kein Stil. Die vier Fragen gelten dazu.

1. Jede Annahme über den Code stimmt: Funktions-, Datei- und Tabellennamen sind nachgeschlagen.
2. Der Plan erfüllt das „Fertig ist es, wenn“ der Story, nichts fehlt. Baut er mehr oder anderes, nennt die Zeile `Abweichung:` es.
3. Ein Referenz-Analog ist benannt; eine Abweichung davon hat einen belegten Grund.
4. Jede berührte Oberfläche steht mit ihrem Gate und ihren Fehlerfällen da, und der geplante Test kann den Fehler fangen (erst der Test, dann der Bau).
5. Die Zeilen aus `/build-feature` §2 stehen da: `Vorhandenes:`, `Fällt zuerst weg:`, `Plan-Reviewer:`, `Denkstufe:`, `Kosten:`, `Abweichung:`.
6. Zustands-Tabelle: jede Zeile gegen jeden Zustand, in dem ein Nutzer sie sehen kann. Ein Zustand zählt nur, wenn er im Code belegt ist; fehlende und erfundene Achsen sind beide ein Fund.
7. Bringt der Plan neue Architektur oder Mechanik, steht das Ergebnis von `/arch-challenge` darin.
8. Jeder abgelehnte Fund der Runde davor steht mit Grund im Plan.
9. Die Prüfung Plan fragt bei jeder Sperre, die ein Plan baut, was sie wirklich feststellen kann. Eine Sperre, die nur sieht, dass ein Text da ist, schützt nur vor Vergessen; gibt der Plan vor, sie prüfe Inhalt oder Ehrlichkeit, ist das ein Fehler.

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

Höchstens 10 Meldungen, die wichtigsten zuerst; ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = alle Meldungen, `Abgelehnt` = Meldungen mit `-> begründet: <Grund>`. Eine Meldung ohne Endung ist offen und wird eingearbeitet; `-> behoben` gibt es hier nicht, die nächste Runde prüft die neue Fassung. Ein Fund, der das Fertig-wenn nicht bricht, kommt auf die Liste und vergrößert das Paket nicht: Die Session trägt ihn mit `.\scripts\dev\backlog_add.ps1` ein und schreibt an die Meldung `-> begründet: auf der Liste (<Backlog-Eintrag>)`.

## Beleg

Im Arbeitspaket:

1. Plan ablegen: `.\scripts\dev\sprint_way.ps1 -Sprint <s> -Paket <p> -Plan <plan-datei>`; die Ausgabe nennt den Fingerabdruck für `Stand:`.
2. `.\scripts\dev\review_form_check.ps1 -Ergebnis <ergebnis-datei> -Pruefung plan`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
3. `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Pruefung plan -Bericht <ergebnis-datei>`; jede Runde ein eigener Beleg.

Die Plan-Zeile `Plan-Reviewer:` nennt Form, Runde, Funde und abgelehnte. Ohne Arbeitspaket im Register (Änderung ohne Brief) gibt es keinen Beleg; dann fährt die Session die kurze Form selbst (Unteragent `plan-reviewer`), und die Plan-Zeile trägt das Ergebnis.
