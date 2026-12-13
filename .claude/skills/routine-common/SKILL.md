---
name: routine-common
description: Gemeinsame Regeln aller Routinen (geplante Aufgaben) – nur lesen, Bericht als privates Artefakt, bei Befund eine Zeile ins Backlog, keine Vorschläge zu Regeln. Jeder routine-Skill verweist hierher; nicht einzeln aufrufen.
---

# Rahmen aller Routinen (`/routine-common`)

Welche Routinen es gibt, mit Takt und Ergebnis, steht in `.claude/skills/routine-common/routines.json`. Der Kalender-Eintrag der Desktop-App (`~/.claude/scheduled-tasks/<taskId>/SKILL.md`) enthält nur den Zeiger aus dieser Liste; der Ablauf steht im Skill der Routine.

## Grenzen jedes Laufs

- Eine Routine-Session ist gebunden wie eine Arbeits-Session und liest nur: keine Repo-Datei ändern, nicht committen, nicht pushen. Schreiben darf sie nur ihre Zeile im Backlog und was ihr Skill ausdrücklich unter `.local/` ablegt.
- Eine Routine-Session meldet sich nicht bei der Sprint-Leitung an.
- Eine Routine liest, schreibt ihren Bericht und ihre Zeile; sie macht keine Vorschläge zu Regeln oder Ablauf.

## Bericht

Privates Artefakt (`Artifact`-Werkzeug, Standard = privat, nicht teilen), einfache deutsche Sprache, Fachbegriffe in Klammern. Nie ins Repo: Das Repo ist öffentlich. Zugangsdaten und Hostnamen stehen weder im Bericht noch in der Antwort; Live-Werte nicht in der Chat-Antwort.

## Letzter Schritt: Zeile bei Befund

Dieser Schritt gilt auch dort, wo ein Skill sagt, der Lauf ändere nichts. Was ein Befund ist, steht im Skill der Routine. Scheitert der Lauf selbst (kein Zugang, Fehler, Skill fehlt), ist das auch ein Befund, Text „Lauf gescheitert: <Grund>“. Ohne Befund entsteht keine Zeile.

Mit Befund, nach dem Veröffentlichen des Berichts:

1. Zeile ins private Backlog (Haupt-Checkout):

   ```powershell
   .\scripts\dev\backlog_add.ps1 -Quelle <taskId> -Text '<Kern>' -Bericht '<Link>'
   ```

   Der Kern ist ein Satz (höchstens 400 Zeichen), der ohne den Bericht verständlich ist. Eilig nur in zwei Fällen: ein Fehler, der im echten System Schaden macht (`-Eilig schaden`), oder Persönliches, das ab Schwere mittel öffentlich liegt (`-Eilig oeffentlich`). Aus Datenschutz-Funden kommen nie Werte in die Zeile, nur Anzahl, Art und Ort.

2. Session-Titel setzen: `mcp__ccd_session_mgmt__set_session_title` mit `session_id: "self"` auf `🔔 <taskId> <TT.MM.>: <Kern, kurz>`. Scheitert das, weitermachen. Andere Meldewege gibt es nicht: Remote Control, PushNotification und „ungelesen“ scheitern in unbeaufsichtigten Läufen.

Die Schlussantwort sagt in einem Satz, ob eine Zeile entstanden ist und mit welchem Inhalt, oder warum keine.
