---
title: "Monitor & Guide"
---

Neben dem [Buchhalter](buchhalter.html) und dem [Finanzberater](finanzberater.html) gibt es zwei kleinere Helfer im System: der **Monitor** behält für dich beliebige Werte im Auge und meldet sich, wenn etwas passiert. Der **Guide** hilft dir beim Einstieg und erklärt, was der Assistent kann. Beide legen selbst nichts fest, ohne dich vorher zu fragen (Bestätigung per Knopf — Details unter [Chatten & Bestätigen](chatten-bestaetigen.html)).

## Monitor — der Wächter

Der Monitor ist ein generischer Wächter (Watchdog): Du beschreibst ihm im Chat, welchen Wert er beobachten soll, und er prüft ihn regelmäßig im Hintergrund. Vier Arten von Beobachtungsaufträgen (Trigger) sind möglich:

- **Schwellwert** — ein Wert über- oder unterschreitet eine feste Grenze (z. B. ein Kurs, ein Zinssatz).
- **Kursrückgang vom Hoch** — der Wert fällt um einen bestimmten Prozentsatz gegenüber seinem bisherigen Höchststand (Drawdown).
- **Fälligkeit** — ein Termin rückt näher (z. B. eine Frist).
- **Wiederkehrende Info** — eine regelmäßige Erinnerung, unabhängig von einem Schwellwert.

Beim Anlegen fragt der Monitor genau nach: welche Größe genau (Einheit, Währung), woher der Wert kommt, wie oft geprüft werden soll und ab wann er dir Bescheid geben soll. Bevor der Trigger scharf geschaltet wird, holt er den aktuellen Wert testweise einmal ab und zeigt ihn dir — so siehst du sofort, ob die Quelle sauber funktioniert, bevor du bestätigst. Danach prüft ein Hintergrund-Job den Trigger automatisch im passenden Takt und meldet sich bei dir, sobald die Bedingung eintritt.

Bei einer **Erinnerung ohne Tag oder Start** („erinnere mich jeden Monat daran, die Sparrate zu prüfen“) fragt der Monitor nicht nach, sondern macht selbst einen Vorschlag. Er schaut, ob in deinen Einträgen ein passender Tag steht (zum Beispiel der Tag, an dem dein Gehalt eingeht), und legt dir die Erinnerung mit der Zeile „Warum dieser Vorschlag“ zur Bestätigung vor. Findet er nichts Passendes, sagt er das und nimmt einen neutralen Start, etwa den Monatsanfang. Mit „Anlegen“ speicherst du. Passt etwas nicht, tippst du auf „Anpassen“ und schreibst ihm, was anders sein soll.

Soll der Monitor jeden Monat (oder alle paar Monate) prüfen oder erinnern, bleibt er beim Tag des ersten Termins. Liegt dieser auf dem 29., 30. oder 31., nimmt der Monitor in kürzeren Monaten den letzten Tag des Monats und kehrt danach zum ursprünglichen Tag zurück. Beispiel: Start am 31. Januar, dann 28. Februar, dann wieder 31. März.

Der Monitor gibt dir bewusst **keine Einschätzung**, was du mit einer Meldung tun sollst — dafür ist der [Finanzberater](finanzberater.html) da. Ein ausgelöster Trigger (außer der „wiederkehrenden Info") bleibt danach inaktiv, bis du ihn bewusst wieder scharf stellst; du kannst ihn jederzeit pausieren, ändern lassen oder ganz löschen.

Auf eine Meldung kannst du einfach antworten, ohne den Namen zu wiederholen: „Erinnere mich nächste Woche nochmal.“ Der Monitor weiß, welche Meldung gemeint ist, und schlägt dir den neuen Termin auf einer Karte vor.

```
Du:     Sag mir Bescheid, wenn der Ölpreis unter 60 Euro pro Barrel fällt.
Monitor: Verstanden — ich beobachte den Ölpreis in EUR/Barrel, geprüft
         einmal täglich. Aktueller Testwert: 64 EUR/Barrel. Soll ich den
         Trigger so anlegen?
Du:     Ja
Monitor: [Bestätigungs-Knopf] Trigger "Ölpreis unter 60" ist aktiv — ich melde
         mich, sobald die Grenze erreicht ist.
```

## Guide — der Lotse

Der Guide beantwortet dir Fragen wie „was kannst du eigentlich alles?" — der Befehl `/help` zeigt dir jederzeit die vollständige Übersicht aller Funktionen (Befehlsliste unter [Befehle](befehle.html)). Außerdem führt er dich beim Einrichten (Onboarding) durch die Angaben zu deinem Haushalt (wer gehört dazu). Die eigentlichen Finanzdaten (Konten, Investments, Verträge) erfasst danach der Buchhalter selbst, sobald du ihm davon erzählst.

Zusätzlich bietet der Guide eine **freiwillige Lern-Funktion** an (standardmäßig ausgeschaltet, du schaltest sie per Knopf ein): Ein täglicher Hintergrund-Lauf sichtet eure jüngsten Gespräche und schlägt dir dauerhaft merkenswerte Fakten oder Notizen vor. Geschrieben wird dabei **nichts automatisch** — die Vorschläge kommen als Liste mit der [Nachricht am Morgen](chatten-bestaetigen.html), du entscheidest über jede Nummer einzeln, und nur was du bestätigst, landet im Gedächtnis des Systems.

```
Du:      /help
Guide:   [Übersicht aller Funktionen: Buchhaltung, Beratung, Erinnerungen,
          Karriere-Coaching, Befehle …]

Guide:   🧠 Soll ich mir das aus unseren Gesprächen merken?
          1. Max arbeitet seit Juni in Teilzeit (3 Tage/Woche).
          [Nr. 1 merken]  [Nr. 1 nicht merken]
```
