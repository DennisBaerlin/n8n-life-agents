---
name: privacy-review
description: Vor jedem Push und vor Titel oder Text einer Anfrage – ein Modell liest, was öffentlich wird, auf persönliche Hinweise; meldet Datei, Zeile, Art, nie den Wert; dann setzt scripts/privacy_review_stamp.ps1 den Stempel. Nutzen bei gesperrtem Push, gesperrter Anfrage oder „Privacy-Prüfung“.
---

# Prüfung Datenschutz vor dem Push (`/privacy-review`)

Eine Liste findet feste Wörter. Sachverhalte findet sie nicht: „wohnt zur Miete“, ein Beruf, ein Plan mit Jahreszahl. Dafür gibt es diese Prüfung. Sie ist nicht deterministisch und übersieht einen Teil. Deshalb ergänzt sie die festen Sperren und ersetzt sie nie.

Der Stempel gilt für die geprüften Commits und Namen. Ein neuer Commit, ein geänderter Commit- oder Tag-Text (auch nur umgestellte oder gekürzte Zeilen) oder ein anderer Zielname verlangen eine neue Prüfung. Kennt das Remote später einen Teil davon (anderer Branch oder `main` gepusht), deckt der Stempel den Rest weiter. Beiträge von außen und die CI brauchen weder Stempel noch private Listen.

Wann: vor jedem Push, auch von Branches, und vor `gh pr create` oder `gh pr edit` mit Titel oder Text (*Anfrage-Text*).

- **Nie ein Wert im Text:** Weder Ergebnis, Bericht, Commit noch Nachricht nennen den Fund. Erlaubt sind Datei, Zeile und eine Art wie „Wohnform“ oder „Betrag“.
- **Nichts veröffentlichen:** Diese Prüfung pusht und taggt nicht.

## Liest

Ausführer: `privacy-reader` (Sonnet, ohne Shell), Modus Push.

- **Stand:** Die Sperr-Meldung nennt den Aufruf für den Stempel (`-Ref`, `-Remote`, `-DestRef`, bei `--tags` auch `-AllTags`). Dieselben Angaben gelten für die folgenden Schritte. Der Arbeitsbaum ist sauber; nur ungestagte Vorschau-Einträge in `.claude/launch.json` dürfen bleiben. Ein Tag-Push ist ein eigener Push mit eigenem Stempel (`-DestRef <tag>`). `-Ref` darf Commit-Hash, Branch oder Tag-Name sein (das Skript löst zum Commit auf, der Test `privacy_review_hook_test.ps1` belegt Gleichheit mit der Hash-Form); bei einem Tag-Push den Aufruf der Sperr-Meldung wörtlich übernehmen, inklusive `-DestRef`.
- **Text:** `.\scripts\privacy_outgoing.ps1 <Angaben> -OutFile <Scratchpad>\outgoing.txt`. Der Text liegt nur im Scratchpad, nie im Repo. Er enthält jeden neuen Commit einzeln, auch wenn ein späterer Commit die Stelle wieder entfernt, denn öffentlich wäre beides. Generierte Dateien fehlen darin, ihre Quellen sind enthalten.
- **Steckbrief:** `.local/privacy_profile.md` im Haupt-Checkout (gitignored). Dort steht in Stichworten, was beim Owner als persönlich gilt: Wohnform, Familie, Beruf, Pläne, Länderbezüge, Banken. Fehlt die Datei, frag die Leitung, und erfinde nichts.
- Der Ausführer bekommt die Pfade von `outgoing.txt` und Steckbrief. Ab etwa 300 KB Text teilst du nach Commits (Zeilenbereiche) auf mehrere Läufe auf. Du liest den Text nicht selbst.
- **Anfrage-Text:** Titel und Text einer Anfrage sind öffentlich wie ein Commit-Text. Der Text liegt als Datei im Scratchpad. `.\scripts\privacy_review_stamp.ps1 -Title '<titel>' -BodyFile <datei> -OutFile <Scratchpad>\pr-text.txt` schreibt den Prüf-Text; der Ausführer bekommt dessen Pfad und den Steckbrief, Modus Anfrage. Bei `gh pr edit` gehen nur die Teile hinein, die der Befehl ändert. Der Stempel gilt genau für diesen Titel und Text; jede Änderung verlangt eine neue Prüfung.

## Prüfliste

1. `.\scripts\privacy_lint.ps1` ist grün; Rot wird zuerst behoben.
2. `.\scripts\owner_fact_lint.ps1` ist grün; Rot wird zuerst behoben.
3. `privacy-reader`, Modus Push: jede hinzugefügte Zeile, jeder Commit- und Tag-Text, jeder Branch- und Tag-Name auf Stellen, die auf das Leben einer echten Person schließen lassen, gemessen am Steckbrief (Arten im Agenten).

Beim Anfrage-Text prüft Punkt 3 im Modus Anfrage jede Zeile von Titel und Text; den Lint aus Punkt 1 fährt das Stempel-Skript bzw. die Sperre am Text selbst, Punkt 2 entfällt dort. Unter `Stand:` steht der aktuelle Commit (`git rev-parse HEAD`), eine Meldung heißt `- Anfrage · pr-text.txt · Zeile · Art`.

## Ergebnis

Die Datei liegt im Scratchpad, nie im Repo. Den Kopf schreibt die Session, die Meldungen liefert der Ausführer:

```text
Stand: <geprüfter Commit>
Funde: <Zahl>
Abgelehnt: <Zahl>
Erledigt: <Zahl>
Meldungen:
- Commit · Datei · Zeile · Art
Nicht gelesen: <was der Ausführer nicht lesen konnte>
```

Ohne Meldung steht unter `Meldungen:` die Zeile `Keine Meldung.`. Die Zahlen im Kopf sind genau die Zeilen darunter: `Funde` = Meldungen ohne `-> behoben`, `Abgelehnt` = mit `-> begründet: <Grund>`, `Erledigt` = mit `-> behoben` (ohne Folge-Lauf entfällt die Zeile). Endungen, je ohne Wert:

- **Echter Fund:** ohne Endung, also offen. Bereinigen: Der Text wird allgemein, der Wert wird erfunden, die geprüfte Eigenschaft bleibt. Steckt der Fund in einem früheren, noch nicht öffentlichen Commit, schreibst du diesen Commit neu; ein weiterer Commit obendrauf hilft nicht. Danach Text neu erzeugen, Prüfung erneut, im Folge-Lauf `-> behoben`. Neue echte Werte meldest du der Leitung nur mit Datei und Zeile, damit sie in die lokale Liste kommen.
- **Kein Fund** (allgemeine Produkt-Funktion, offensichtlich erfundenes Beispiel): `-> begründet: <Grund>`.
- **Unklar:** Der Owner entscheidet über die Leitung. Wird etwas schon öffentlich gefunden: `/privacy-incident`.

## Beleg

1. `.\scripts\dev\review_form_check.ps1 -Ergebnis <Scratchpad>\ergebnis.md -Pruefung datenschutz`: Passt der Kopf nicht zu den Zeilen, nennt es die richtigen Zahlen.
2. Erst wenn keine Meldung offen ist: `.\scripts\privacy_review_stamp.ps1 <Angaben>` (Anfrage-Text: `-Title '<titel>' -BodyFile <datei>`). Der Stempel ist der Beleg: Ihn schreibt das Skript für genau diesen Stand bzw. Text, und die Sperre liest ihn. Stempel und `git push` bzw. `gh pr create` in getrennten Aufrufen: Die Sperre prüft vor dem Befehl, ein Stempel im selben Aufruf zählt noch nicht. Die Anfrage nennt den Titel wörtlich (`--title '<titel>'`) und den Text per `--body-file`.

Der Anfrage-Stempel belegt nur, dass das Stempel-Skript für genau diesen Titel und Text lief. Ob der Ausführer gelesen hat und ob der Text sauber ist, sieht er nicht. Kommentare, Änderungen direkt bei GitHub, `gh api` und Release-Texte deckt er nicht.

Bericht an die Leitung: geprüfter Stand und Hash, Anzahl der Funde je Art, was bereinigt wurde und was der Owner entscheiden soll. Nenne ausdrücklich, was nicht geprüft wurde: Binärdateien erscheinen im Text nur als Vermerk, generierte Dateien fehlen. Der Text einer Release-Notiz läuft nur durch `privacy_lint`; das Modell liest ihn erst die Tiefenprüfung. Bleibt ein Fund offen, gibt es keinen Stempel.
