---
name: merge
description: Schritt 4 von 5 – Datenschutz-Prüfung, hochladen, Anfrage bei GitHub, nach dem Ja des Owners einspielen und aufräumen. Nutzen vor jedem Hochladen, bei gesperrtem Push und sofort, wenn etwas Persönliches öffentlich ist oder werden könnte (Abschnitt Notfall).
---

# 4. Einspielen (`/merge`)

Ergebnis: Die Änderung ist im Hauptstand, Plan und Arbeitsordner sind weg. Hochladen darf Claude nach der Datenschutz-Prüfung selbst; in den Hauptstand kommt nichts ohne das Ja des Owners bei GitHub.

## 1. Datenschutz-Prüfung

Alles Hochgeladene ist öffentlich und nicht zurückzuholen, auch Commit-Texte, Zweignamen und jeder Zwischenstand. Kein Bericht nennt je den gefundenen Wert, nur Datei, Zeile und Art.

1. Alles committet, `.\scripts\privacy_lint.ps1` und `.\scripts\owner_fact_lint.ps1` grün.
2. `.\scripts\privacy_outgoing.ps1 -Ref <zweig> -Remote origin -DestRef <zweig> -OutFile <Scratchpad>\outgoing.txt`
3. Text der Anfrage nach `.github/pull_request_template.md` schreiben: was sich ändert und warum, je Prüfung aus dem Plan eine Zeile in *What each check found* (ohne Datenschutz und GitHub), was ausprobiert wurde, bei einem Fehler auch, welcher Schritt ihn hätte finden müssen. Ändern sich Regeln oder Grenzen (`.\scripts\ratchet_guard.ps1 -Report -Base origin/main -Head <zweig>` nennt sie): je eine Zeile „heute → künftig“, auch „Höchstzahl der Dateien: alt → neu“. Dann `.\scripts\privacy_review_stamp.ps1 -Title '<titel>' -BodyFile <datei> -OutFile <Scratchpad>\pr-text.txt`
4. Agent `privacy-reader` (Modus Push und Modus Anfrage) mit beiden Dateien und dem Steckbrief `.local/privacy_profile.md` aus dem Haupt-Checkout; ab etwa 300 KB auf mehrere Läufe teilen.
5. Echter Fund: allgemein oder erfunden ersetzen und den Commit neu schreiben, in dem er steckt; einer obendrauf hilft nicht. Dann neu prüfen. Unklar: den Owner fragen.
6. Ohne offenen Fund zwei Stempel, je als eigener Aufruf: `.\scripts\privacy_review_stamp.ps1 -Ref <zweig> -Remote origin -DestRef <zweig>` und dasselbe Skript mit `-Title` und `-BodyFile`. Nach jedem neuen Commit und jeder Textänderung neu prüfen.

## 2. Hochladen und Anfrage

`.\scripts\dev\push_branch.ps1 -Branch <zweig> -NoRuns`, dann die Anfrage, sie startet die Tests (Entwurf, sonst fragt GitHub den Owner schon vorher):

```powershell
. .\scripts\lib\github_app.ps1; try { $env:GH_TOKEN = Get-GitHubAppToken -Slug (Get-GitHubRepoSlug (Get-Location).Path); gh pr create --draft --base main --head <zweig> --title '<titel>' --body-file <datei> } finally { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue }
```

Warten im Hintergrund: `.\scripts\check_ci_status.ps1 -Wait <workflow>,<workflow> -Sha <hash>`. Rot: einmal `.\scripts\dev\workflow_run.ps1 -RerunFailed <id>`, dann die Ursache beheben. Main bewegt oder kein Lauf (Konflikt): einmischen, neu prüfen, neu hochladen.

## 3. Ja und Einspielen

1. Alles grün: im selben Rahmen `gh pr ready <n>`, dann `.\scripts\dev\approval_request.ps1 -Pr <n> -Head <voller hash>`. Dem Owner den Link und kurz, was sich für ihn ändert.
2. Nach seinem Ja: `.\scripts\dev\pr_merge.ps1 -Pr <n> -Head <voller hash>`.
3. Aufräumen: eigene Test-Container (`.\scripts\dev\stop_test_containers.ps1`), die erledigte Zeile des Backlogs (`.\scripts\dev\backlog_add.ps1 -Erledigt`), den eigenen Arbeitsordner mit `git worktree remove` ohne `--force` („Permission denied“: Eine Session steht noch darin, die nächste räumt auf). Ordner und Zweige mit Arbeit, die nirgends eingespielt ist, bleiben.

Sagt der Owner Nein: seinen Grund einarbeiten oder die Anfrage schließen. Auf den Server: `/release`.

**Anfrage von außen:** nur ansehen, nie auschecken (`gh pr diff`), denn fremde Skripte liefen sonst auf diesem Rechner und sähen die Zugangsdaten. Commit-Texte mitprüfen. Einspielen tut der Owner selbst bei GitHub.

## Notfall: Etwas Persönliches ist öffentlich

1. **Nichts hochladen, auch keine Bereinigung:** Sie zeigt den Wert gebündelt und markiert ihn als echt. `.\scripts\set_no_push.ps1 -On` hält jeden Push an; aufheben kann nur der Owner.
2. Den Wert in allen Schreibweisen in `.local/privacy_denylist.txt` im Haupt-Checkout eintragen, sonst nirgends.
3. Dem Owner sagen, ohne den Wert: welche Art, wo (Datei, Verlauf, Versionstext, Seite, Log), seit wann, wer ihn haben könnte (Forks, Klone). Er entscheidet.
4. Wege: wenig heikel → still in der nächsten normalen Änderung ersetzen. Heikel → Verlauf neu schreiben und GitHub-Support für die Zwischenspeicher; Kopien anderer bleiben. Angewandte `V__`-Migration → nur der Kommentar darf sich ändern, die Prüfsumme zieht `packages/core/db/core.schema_version_init.sql` nach, mit Test. Versionstext → `.\scripts\dev\release_text.ps1 -Tag <tag> -File <datei>`.
5. Danach: Welche Prüfung hätte es finden müssen? Als Muster nach `scripts/owner_fact_lint.ps1`. Ehrlich sagen, was erreichbar bleibt.
