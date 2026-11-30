---
paths:
  - "packages/*/build/app/**"
  - "docs/site/**"
  - "provisioning/wizard/**"
  - "provisioning/desktop/ui/**"
---

# Oberflächen-Dateien (lädt beim Öffnen)

Vor einer sichtbaren Änderung den Skill `/ui-task` laden, bei der Mini-App zusätzlich `/mini-app-task`, bei der Doku-Seite `/docs-task`. Nur lesen braucht keinen Skill.

Der Hinweis steht hier statt als `paths` im Skill-Kopf: Ein Skill mit `paths` fehlt bis zum Anfassen einer passenden Datei in der Liste und lässt sich dann auch nicht mehr per Slash-Befehl aufrufen (an Claude Code 2.1.330 geprobt).
