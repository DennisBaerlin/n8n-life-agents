---
paths:
  - "packages/**"
  - "docs/site/**"
  - "provisioning/wizard/**"
  - "provisioning/desktop/ui/**"
---

# Oberflächen und Nutzer-Texte (lädt beim Öffnen)

Vor einer sichtbaren Änderung oder einem neuen Nutzer-Text `.claude/skills/clarify/preview.md` lesen (Vorschau, Markierungen, Texte). Auch wann und wie viel der Bot schickt, ist sichtbar: `docs/reference/ui.md` Regel 22, 23.

- Abnahme nur durch den Owner: Abgenommen wird mit dem Ja des Owners an der Anfrage bei GitHub. Texte brauchen zusätzlich den Laien-Prüfstempel vor dem Push (`scripts/lib/ui_text_review.ps1`).
- Erst den Vergleich als anklickbaren Link in die Nachricht, die Frage danach. Am Handy Bilder per `SendUserFile`, klein (unter 1 MB, PNG höchstens 300 KB).
