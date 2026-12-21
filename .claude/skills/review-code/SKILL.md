---
name: review-code
description: Prüfung Code – nach jedem Bau: Logikfehler über /code-review, dazu der Diff gegen Story, Plan und den festen Punkt (sagt eine geänderte Zeile einer Session, wie sie sich verhalten soll?); Ergebnis in fester Form, Beleg über sprint_evidence.ps1. Args = leer oder der Bereich.
---

# Prüfung Code (`/review-code`)

Wann: nach jedem Bau, vor der Fertig-Meldung; nach dem Einarbeiten noch einmal über die Änderung.

## Liest

Ausführer: `/code-review` (eingebaut, Logikfehler) und `code-check` (Sonnet, nur lesen: Story, Plan, fester Punkt), beide ohne die Herleitung.

- Bereich: vom Ende der Beleg-Kette bis `HEAD`, Arbeitsordner sauber. Ende der Kette ist am Anfang der Ausgangs-Commit des Briefs, danach der Stand `bis` des letzten Belegs `code` (Ausgabe von `sprint_evidence.ps1`).
- Für `code-check`: `git diff <von>..HEAD` als Datei im Scratchpad, Pfad des Briefs mit der Story, Pfad der Plan-Datei, im Sprint der Beleg-Ordner des Pakets. Er liest selbst `config/process.json` (`protected_zone`), Root-`CLAUDE.md` und die Dateien des Diffs.
- Folgerunde: Sie sucht nicht neu, es zählen nur der Bereich und die offenen Meldungen des letzten Belegs. Was sie an unveränderter Stelle trotzdem sieht, ist nur dann eine Meldung, wenn es ein Verhalten oder das Fertig-wenn bricht; Wortlaut, Kommentar und Stil nennt die Session nur im Bericht.

## Prüfliste

Nur Richtigkeit, kein Stil.

1. Logikfehler im Bereich: `/code-review high <von>..HEAD`.
2. `code-check`: Der Diff erfüllt das „Fertig ist es, wenn“ der Story.
3. `code-check`: Der Diff baut, was der Plan sagt. Kein Plan-Schritt fehlt, und nichts ist gebaut, was der Plan nicht nennt.
4. `code-check`, fester Punkt: Sagt eine geänderte Zeile einer Session, wie sie sich verhalten soll? Außerhalb der geschützten Zone ist jede solche Zeile ein Fund, auch in Kommentaren, Test-Notizen und Wissens-Dateien.
5. `code-check`: Neue Namen im Diff sind englisch (Root-`CLAUDE.md` *Sprachpolitik*, Zeile Code-Identifier). Deutsch bleibt nur, was `names.legacy` in `config/process.json` nennt; die Liste darf nur kürzer werden (`scripts/dev/process_test.ps1`).
6. `code-check`: Streicht der Diff einen Satz, weil ein anderer Ort ihn trägt: Trägt der genannte Fundort den Satz? Die Streichung allein ist kein Fund.
7. `code-check`: Ein neues „nie“ hält Root-`CLAUDE.md` Charta 13 ein; ein gestrichenes oder abgeschwächtes ist ein Fund, außer der Plan nennt genau diesen Satz.
8. `code-check`: Ändert der Diff Nutzer-Text (auch `docs/releases/`), liegt im Beleg-Ordner ein Beleg `sicht-*` oder der Plan nennt ihn als ausstehend.
9. `code-check`: Bei einem Fehler-Paket (`cause: bug` im Brief) liest er die Nachstellung (`repro.json` im Beleg-Ordner) gegen den Test: Läuft er über den genannten Eingang, trifft er den Fall, und war das Rot des roten Laufs der Fehler und kein fehlender Container? Bei jedem Beleg „Fall gelaufen“ (`testrun-*.json`) prüft er, ob der gestartete Befehl oder die Jobs des Laufs die genannte Testdatei wirklich fahren.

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

Ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Endungen: keine = offen; `-> begründet: <Grund>` = abgelehnt; `-> behoben` = erledigt, nur im Folge-Lauf an einer offenen Meldung des Belegs davor (was dort offen bleibt, steht nicht noch einmal da); einen offenen Fund einer früheren Runde lehnt die Session mit `-> begründet aus Vorrunde <stand12>/<nr>: <Grund>` ab, Kopfzeile `Abgelehnt aus Vorrunde: <Zahl>`. Ein Wortlaut-Fund (gleicher Sinn, andere Worte) öffnet allein keine Runde: mit Grund ablehnen oder in einen ohnehin nötigen Korrektur-Commit mitnehmen. Sagt ein Regel- oder Nutzer-Satz etwas anderes als Brief oder Plan, ist das ein Fund im Verhalten.

## Beleg

Im Arbeitspaket, alles committet:

1. `.\scripts\dev\review_form_check.ps1 -Ergebnis <ergebnis-datei> -Pruefung code`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
2. `.\scripts\dev\sprint_evidence.ps1 -Sprint <s> -Paket <p> -Pruefung code -Bericht <ergebnis-datei>`.

Offene Meldungen: einarbeiten, committen, die Prüfung über die Änderung noch einmal, neuer Beleg mit `Erledigt:`. Muss dasselbe Teil wegen Prüf-Funden ein zweites Mal neu geschrieben werden, baut die Session an diesem Teil nicht weiter und meldet der Leitung „Ansatz prüfen“; die Leitung prüft den Ansatz und antwortet, ohne den Owner. Meldungen in den Dateien des Pakets werden behoben oder bleiben rot. Einen Fund außerhalb der Dateien des Briefs, der das Fertig-wenn nicht bricht, setzt nur die Leitung auf die Liste (`docs/reference/sessions.md` *Auf der Liste*); `-> begründet: auf der Liste` an einem Code-Fund lehnt der Beleg ab. Ohne Arbeitspaket im Register gibt es keinen Beleg; dann steht das Ergebnis im Bericht an die Leitung.
