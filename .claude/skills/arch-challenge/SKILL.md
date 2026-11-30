---
name: arch-challenge
description: Prüft eine neue Architektur- oder Mechanik-Entscheidung gegen etablierte Open-Source-Muster – ein belegpflichtiger Research-Pass mit Verdikt ADOPT, REJECT-„bei uns anders“ oder DEFER. Nutzen vor dem Bau bei neuer Mechanik oder neuem Sonderweg. Args = die Entscheidung.
---

# Established-Pattern-Check

Benennung und Mechanik folgen dem etablierten Standard; eine Abweichung braucht einen belegten Grund. Keine Angst vorm Umbau.

## Ablauf

1. **Scope:** die Entscheidung (oder Oberfläche), Ist-Stand und Problem in 2–3 Sätzen.
2. **Research-Pass:** Agent `web-research` mit Entscheidung, Ist-Stand und Problem, ohne private Angaben (er sucht im Web).
3. **Verdikt im Haupt-Loop** je Einwand, gegen unsere dokumentierten Constraints (CLAUDE.md-Familie, n8n-Quirks, DB-Gesetz, Single-User, Kosten/Privacy):
   - **ADOPT** → konkreter Schritt im Plan dieser Phase (nicht ins private Backlog, wenn er hierher gehört).
   - **REJECT-„bei uns anders"** → Ein-Satz-Notiz in die passende CLAUDE.md, damit der Punkt nicht wiederkommt.
   - **DEFER** → größerer Umbau: terminierte Folge-Phase im privaten Backlog mit Trigger.
   - Widersprechen sich Beleg und unser Kontext ohne klare Entscheidung → ein Opus-Arbiter adjudiziert genau diesen Punkt (selten).
4. Ergebnis = Liste {Einwand, Beleg, Verdikt, Ein-Satz-Begründung} im Plan.

Nicht hier: Korrektheit des gebauten Codes — das prüft `/code-review` nach dem Bau.
