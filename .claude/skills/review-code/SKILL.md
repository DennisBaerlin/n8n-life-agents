---
name: review-code
description: Prüfung Code – nach jedem Bau: Logikfehler über /code-review, dazu der Diff gegen Story, Plan und den festen Punkt (sagt eine geänderte Zeile einer Session, wie sie sich verhalten soll?); Ergebnis in fester Form, Beleg über sprint_evidence.ps1. Args = leer oder der Bereich.
---

# Prüfung Code (`/review-code`)

Wann: nach jedem Bau, vor der Fertig-Meldung; nach dem Einarbeiten noch einmal über die Änderung.

## Liest

Ausführer: `/code-review` (eingebaut, Logikfehler) und `code-check` (Sonnet, nur lesen: Story, Plan, fester Punkt), beide ohne die Herleitung.

- Bereich: vom Ende der Beleg-Kette bis `HEAD`, Arbeitsordner sauber. Ende der Kette ist am Anfang der Ausgangs-Commit des Briefs, danach der Stand `bis` des letzten Belegs `code` (Ausgabe von `sprint_evidence.ps1`).
- Für `code-check`: `git diff <von>..HEAD` als Datei im Scratchpad, Pfad des Briefs mit der Story, Pfad der Plan-Datei (jeder Bau hat einen Plan, `/build-feature` §2). Er liest selbst `config/process.json` (`protected_zone`) und die Dateien des Diffs.

## Prüfliste

Nur Richtigkeit, kein Stil.

1. Logikfehler im Diff: `/code-review high` mit dem eigenen Zweig als Ziel.
2. `code-check`: Der Diff erfüllt das „Fertig ist es, wenn“ der Story.
3. `code-check`: Der Diff baut, was der Plan sagt. Kein Plan-Schritt fehlt, und nichts ist gebaut, was der Plan nicht nennt.
4. `code-check`, fester Punkt: Sagt eine geänderte Zeile einer Session, wie sie sich verhalten soll? Außerhalb der geschützten Zone ist jede solche Zeile ein Fund, auch in Kommentaren, Test-Notizen und Wissens-Dateien. Das ergänzt `scripts/dev/knowledge_check.ps1`, das nur Ablauf-Wörter findet.
5. `code-check`: Neue Namen im Diff sind englisch (Root-`CLAUDE.md` *Sprachpolitik*, Zeile Code-Identifier). Deutsch bleibt nur, was `names.legacy` in `config/process.json` nennt; die Liste wird nie länger.

## Ergebnis

Den Kopf schreibt die Session, die Meldungen liefern die Ausführer:

```text
Stand: <Commit HEAD>
Funde: <Zahl>
Abgelehnt: <Zahl>
Erledigt: <Zahl>
Meldungen:
- code-review|code-check · Datei:Zeile · was nicht stimmt · kleinste Änderung
Nicht geprüft: <was entfiel>
```

Ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = Meldungen ohne `-> behoben`, `Abgelehnt` = mit `-> begründet: <Grund>`, `Erledigt` = mit `-> behoben` (ohne Folge-Lauf entfällt die Zeile). Eine Meldung ohne Endung ist offen. `-> behoben` steht nur im Folge-Lauf an einer offenen Meldung des Belegs davor; was dort noch offen ist, steht nicht noch einmal da.

## Beleg

Im Arbeitspaket, alles committet:

1. `.\scripts\dev\review_form_check.ps1 -Ergebnis <ergebnis-datei> -Pruefung code`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
2. `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Pruefung code -Bericht <ergebnis-datei>`.

Offene Meldungen: einarbeiten (bei einer Änderung an `fn_*` zuerst der Test), committen, die Prüfung über die Änderung noch einmal, neuer Beleg mit `Erledigt:`. Muss dasselbe Teil wegen Prüf-Funden ein zweites Mal neu geschrieben werden, baut die Session an diesem Teil nicht weiter und meldet der Leitung „Ansatz prüfen“; die Leitung prüft den Ansatz und antwortet, ohne den Owner. Funde in den Dateien des Pakets werden behoben oder bleiben rot. Einen Fund außerhalb der Dateien des Briefs, der das Fertig-wenn nicht bricht, setzt nur die Leitung mit Grund und Backlog-Eintrag auf die Liste (`.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Defer <stand12>/<nr> -Reason '<ein Satz>' -Entry '<Stück des Backlog-Eintrags>'`); die bauende Session schreibt an einen Code-Fund nie `-> begründet: auf der Liste`, der Beleg lehnt das ab. Ohne Arbeitspaket im Register gibt es keinen Beleg; dann steht das Ergebnis im Bericht an die Leitung.
