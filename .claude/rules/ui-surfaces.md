---
paths:
  - "packages/*/build/app/**"
  - "packages/*/locales/**"
  - "packages/core/build/cards/**"
  - "docs/site/**"
  - "provisioning/wizard/**"
  - "provisioning/desktop/ui/**"
---

# Oberflächen und Nutzer-Texte (lädt beim Öffnen)

Vor einer sichtbaren Änderung oder einem neuen Nutzer-Text den Skill `/ui-task` laden, bei der Mini-App zusätzlich `/mini-app-task`, bei der Doku-Seite `/docs-task`. Nur lesen braucht keinen Skill.

- Abnahme nur durch den Owner (Owner-Charta 1): Ein Merge nach integ/main, der diese Dateien ändert, stoppt ohne Owner-Vermerk `abnahme` für genau diesen Stand (`scripts/lib/rule_guards.ps1`). Texte brauchen zusätzlich den Laien-Prüfstempel vor dem Push (`scripts/lib/ui_text_review.ps1`).
- Erst den Vergleich als anklickbaren Link in die Nachricht, die Frage danach. Am Handy Bilder per `SendUserFile`, klein (unter 1 MB, PNG höchstens 300 KB).

Der Hinweis steht hier statt als `paths` im Skill-Kopf: Ein Skill mit `paths` fehlt bis zum Anfassen einer passenden Datei in der Liste und lässt sich dann auch nicht mehr per Slash-Befehl aufrufen (an Claude Code 2.1.330 geprobt).
