# Sessions im Sprint — Erklärungen, Vorlagen, Fallgeschichten

Zum Nachschlagen. Hier stehen keine Regeln; bei einem Widerspruch gilt die geschützte Zone (die Skills und die Ablauf-Datei `config/process.json`).

## Stand-Datei

Der Sprint hat zwei Notizen im Haupt-Checkout (gitignored), beide schreibt die Leitung:

- **Stand** `.claude/plans/leitung-stand.md`: nur der laufende Sprint. Kopfzeilen und Abschnitte prüft `scripts/dev/notes_check.ps1` (Kopf des Skripts). Es gibt keine Themen-Dateien daneben: Zwei Dateien hießen zwei Wahrheiten.
- **Tagebuch** `.claude/sprint/tagebuch.md`: eine Zeile je Ereignis, nur angehängt; Form, Arten und Kette in `scripts/lib/journal.ps1`. Es wächst über den Sprint; `Select-String` findet einzelne Zeilen, ohne es ganz zu laden.

Zur Encoding-Falle beim Schreiben in beide Dateien: `.claude/rules/powershell.md`.

**Vorlage des Stands:**

```markdown
# Stand der Leitung (<Datum>)

Sprint: S<n>
Sprint-Start: <Get-Date>
Vorgänger: <Archiv-Pfad>
Leitung S<n>: `<local_ID>` <Titel, seit wann>

## Sprint-Umfang
## Arbeitspakete
- <Kennung> | <Zustand> | <ein Satz>
## Offene Fragen an den Owner
```

## Bypass-Modus

Eine Session mit „Bypass permissions“ kann sich mit den übrigen nicht austauschen: Nachrichten an sie bleiben zur Freigabe hängen, bis sie verfallen. Claude kann den Modus nicht selbst umstellen. `.claude/hooks/coordination_mode_guard.ps1` lehnt `ListAgents` und `SendMessage` im Bypass-Modus ab. Steht `disableBypassPermissionsMode: "disable"` in der Projekt-`settings.json`, lässt sich der Modus gar nicht wählen (Probe A2, 10.12.2026). Nach einer Plan-Freigabe hält schlichtes „Akzeptieren“ den Modus Auto; andere Knöpfe stellen still auf `acceptEdits`.

## Berechtigungs-Regeln

`.claude/settings.local.json` bekommt keine engen allow/ask/deny-Regeln (Resolver-Bug GH#27139). Ein Hook-„ask“ winkt VS Code still durch; harte Sperren sind darum `deny`. Die Frage-Regel zum Entfernen von Arbeitsordnern (*Sprint-Ende*) steht in der Projekt-`settings.json` und gilt der Desktop-App: Sie fragt ein Ja ab, eine harte Sperre ist sie nicht.

## Sessions ansprechen

- **Eigene Kennung:** `mcp__ccd_session_mgmt__get_session` mit `self`. Die Transkript-ID aus der Oberfläche ist eine andere Kennung; ein Brief mit ihr ließ die Unter-Session ins Leere schreiben.
- **Kennung statt Name:** `SendMessage` erreicht eine Session sicher über ihre `local_…`-Kennung; der `name` aus `start_session` ist ein Anzeigewort der App. Die Kennung bleibt bei Umbenennung; die App weist gestartete Sessions selbst an, an sie zu senden. Der Titel aus `ListAgents` zählt nur für eine nicht verwandte Session.
- **Zustellung:** `SendMessage` meldet „delivered“ oder „queued“. Queued heißt: Die Ziel-Session arbeitet gerade oder hält Nachrichten zur Freigabe (anderer Berechtigungs-Modus); gelesen ist nichts. Eine Nachricht an eine durchgehend arbeitende Session kam schon gar nicht an. `list_events` der Ziel-Session zeigt, ob sie angekommen ist; eine Datei im Notizordner übersteht eine verlorene Nachricht.
- **Notizen der App:** Die App meldet der Leitung jedes Zug-Ende einer gestarteten Session als Notiz; `list_sessions {linked:true}` zeigt alle verwandten Sessions mit Status, Ordner und Branch. Vom Owner selbst gestartete Sessions stehen nur in `ListAgents`.
- **Register:** `scripts/dev/sprint_lead.ps1` führt die Anmeldung der Leitung, `sprint_slot.ps1` die belegten Plätze (Form: `scripts/lib/sprint_start.ps1`).
- **Hooks laufen aus dem Haupt-Checkout** (`CLAUDE_PROJECT_DIR` zeigt auch in Sessions mit eigenem Worktree dorthin): Eine Hook-Änderung wirkt in allen Sessions erst, wenn sie dort auf `main` liegt. Vorher läuft sie mit `.\scripts\dev\hook_replay.ps1 -Hook <pfad>` gegen die echten Aufrufe der letzten 14 Tage (alt gegen neu, Bericht in `.local/hook_replay/`); ohne frische Probe zum selben Stand lehnt der Commit-Haken die Änderung ab. Skills kommen ebenfalls aus dem Haupt-Checkout. CLAUDE.md und `.claude/rules/` dagegen lädt jede Session aus ihrem eigenen Arbeitsordner: Eine Änderung daran wirkt in der ändernden Session sofort, für alle anderen erst auf `main`.
- **Kurz verschwundene Änderung:** Während eines fremden Commits lagert prek ungestagte Änderungen für Sekunden aus und spielt sie danach zurück. Das ist kein Zurücksetzen durch eine andere Session.

## Start verweigert

Nach einer Unteragenten-Meldung oder Session-Notiz verweigert die App `start_session`, auch nach einer Karten-Antwort (die Karte zählt nicht als Owner-Nachricht, erprobt), über Remote Control teils auch sonst, und wenn eine andere Session einen Auftrag des Owners weiterreicht. Eine Einstellung dagegen gibt es nicht. Starts in einem Zug, in dem der Owner ohnehin tippt, gingen durch.

Eine Start-Karte (`initiation: "own_initiative"` mit vollständigem Brief) startet die Session mit einem Tipp des Owners; über Remote Control fehlen diese Karten teils. Eine Frage-Karte mit Knopf „Jetzt starten“ half nicht: Ihre Antwort kam mitten in einen laufenden Zug und wurde wieder abgelehnt (am 07.12.2026 mehrfach). `.claude/hooks/enforce_lead_start_first.ps1` sperrt Unteragenten der Leitung, bis ein Paket ihres Sprints läuft oder fertig ist: Ein Unteragent vorher machte den nächsten Start unmöglich.

## Substrat-Plätze

Das Parallel-Limit kommt aus `scripts/lib/test_capacity.ps1` (anzeigen und setzen: `scripts/dev/test_capacity.ps1`). `sprint_slot.ps1 -Belegen` reserviert die Ports eines Pakets; von Hand trägt `scripts/reserve_substrate_slot.ps1` einen Platz ein. Der Bootstrap erkennt den eigenen DB-Platz nur am Container-Namen aus `-By` und lehnt den Port sonst als belegt ab. `lage.ps1 -Lead` zeigt die Auslastung (`scripts/dev/auslastung.ps1`: GitHub wartet/läuft, belegte Plätze, freier Speicher). Kalte Läufe laufen auf GitHub-Runnern. Zwei Git-Schritte gleichzeitig in einem Worktree (Merge, Checkout, Regenerieren per post-merge-Hook) stoßen auf die Sperre des anderen.

## Leitung im Paket

- **Nachschau-Punkt** (`work.11`): Start ist allein der Eintrag `-Laeuft` im Register (`laeuft_at`). Bei jeder Notiz einer laufenden Session ruft die Leitung `.\scripts\dev\sprint_end_numbers.ps1 -NoFetch` auf; meldet es den Punkt, stößt sie bei der Session die zweite Prüfung Plan an (kurz, eine Runde). Gezählt wird die Uhrzeit seit dem Start ohne das Warten auf das Ja zum Plan; Nacht und Leerlauf zählen mit. Die Prozent des Wochen-Kontingents rechnet kein Skript: Die Leitung notiert den Startwert und meldet sie von Hand. Beim doppelten Wert bekommt der Owner die Zahlen in jedem Fall, gestrichen wird bis zu seiner Antwort nichts; Teile außerhalb des Briefs kommen als Liste zu ihm.
- **Auf der Liste** (`fallback.code`): Einen Fund der Prüfung Code außerhalb der Dateien des Briefs, der das Fertig-wenn nicht bricht, schließt nur die Leitung, mit Grund und Listen-Eintrag: zuerst `.\scripts\dev\backlog_add.ps1`, dann `.\scripts\dev\sprint_evidence.ps1 -Sprint s<n> -Paket <p> -Defer <stand12>/<nr> -Reason '<ein Satz>' -Entry '<Stück des Backlog-Eintrags>'`. Der Grund ist öffentlich. Funde in den Dateien des Pakets werden behoben oder bleiben rot. Die Einträge stehen danach in `request-<kopf12>.md` (*Release-Ablauf* 3); „von selbst im Text der Anfrage“ gilt nur, wenn die Leitung diese Datei als `--body-file` nimmt, das prüft nichts.
- **Recherche:** Es recherchiert, wer an der Sache im Einzelnen arbeitet: im Paket die bauende Session, bei Fragen ohne Paket die Leitung über `/arch-challenge`.

## Release-Ablauf

1. **Umfang:** `scripts/dev/release_ready.ps1` (in der Leit-Session bei jedem Zug eingeblendet) nennt hochlade-bereite Zweige und die fällige Version.
2. **Abholen:** Liegt der lokale `main` hinter `origin/main`, wirken veröffentlichte Commits im Zweig fremd; `git fetch origin` gleicht ab.
3. **Prüfung vor dem Einspielen:** `scripts/dev/sprint_merge_check.ps1` lehnt ab, was im Skript-Kopf steht (Brief, Dateien, Zone, Plan, Belege, Freigabe, Wissen). `.\scripts\privacy_outgoing.ps1 -Check -Ref <zweig> -Remote origin -DestRef <zweig>` heißt mit Exit 0: Die Session hat die Datenschutz-Prüfung über genau diesen Stand gestempelt; ein Fund trifft so einen kleinen Zweig statt der ganzen Kette. `.\scripts\ratchet_guard.ps1 -Report -Base <basis> -Head <zweig>` liefert die Zeile „Regel-Dateien geändert“. Anlass für die Beleg-Prüfung: In S11 hatten 5 von 22 Zweigen mit Code-Änderung ein Code-Review. `scripts/dev/sprint_merge.ps1` fährt die Prüfung mit `-Record` und schreibt den Beleg für genau den geprüften Kopf; der Punkt `main` verlangt, dass der Zweig den Kopf von `origin/main` enthält. Dateien, die nur über main hereinkommen, zählen nicht zur Anfrage (gerechnet ab dem gemeinsamen Vorfahren). Code-Funde, die die Leitung auf die Liste gesetzt hat (`sprint_evidence.ps1 -Defer`), zählen nicht als offen, solange ihr Backlog-Eintrag steht; der Punkt zeigt sie als eigene Zahl „auf der Liste“, und `sprint_merge.ps1` schreibt sie in `request-<kopf12>.md` im Beleg-Ordner, den Anfang der Beschreibung für Schritt 6.
4. **Läufe bei GitHub:** Ein Arbeitszweig bekommt nach dem Hochladen den kleinen Lauf `ci`; den großen Lauf bekommt jeder Zweig an seiner eigenen Anfrage nach `main`. Rot → erst ein Neustart der roten Jobs (`.\scripts\dev\workflow_run.ps1 -RerunFailed <id>`), bleibt es rot, geht der Zweig an seine Session zurück. Ein reiner Doku-Stand startet keinen schweren Lauf. Einen übersprungenen Prüf-Teil meldet `release_ready.ps1` mit den Workflows, die dafür ohne Auswahl auf `main` laufen.
   **Warten:** `.\scripts\check_ci_status.ps1 -Wait <workflow>[,<workflow>…] -Sha <hash>` nimmt alle Workflows in einem Aufruf und endet spätestens nach `-MaxMinutes` (Standard 12, hart 15, eigene Uhr). Exit 0 grün, 1 rot sofort, 2 nicht entschieden, 3 noch offen mit Zwischenstand; liefert die gefilterte Abfrage nach 2 Minuten nichts, nimmt es die ungefilterte Liste samt Hinweis auf githubstatus.com. Grüne Läufe wecken niemanden von selbst. In der Leit-Session lehnt `.claude/hooks/enforce_wait_bound.ps1` jede Hintergrund-Wache ohne Höchstdauer auf eigener Uhr ab (`gh run watch`, Schleife mit Sleep, Ketten); erlaubt sind ein Aufruf von `check_ci_status.ps1 -Wait`, der Starter `scripts/dev/watch_bounded.ps1 -MaxMinutes 12 -Command '<Wartebefehl>'` (Exit 3 = Frist erreicht) und ein `ScheduleWakeup` bis 900 s, eine Wache zur Zeit; Monitor ist gesperrt, `session_watch.ps1 -Follow` zählt nie als Wache. Standard-Wecker: `& '<Haupt-Checkout>\scripts\dev\watch_bounded.ps1' -MaxMinutes 12 -Command 'Start-Sleep 700'`. Die Frist beendet unter Windows über ein Job-Objekt den ganzen Prozessbaum. Fällt der Hook aus, lehnt er Hintergrund-Aufrufe sichtbar ab und schreibt `.local/wait_guard_errors.log`, das `lage.ps1 -Lead` 24 Stunden lang meldet. `answer_guard` Regel 3 verlangt für „ich warte“ eine lebende begrenzte Wache. Nicht erkannt: zur Laufzeit zusammengebaute Befehle und Wartezeit ab der zweiten Skript-Ebene.
5. **Abnahme:** Die Abnahme-Sperre prüft den Commit, der geholt wird, nicht die einzeln abgenommenen Teile; ihr Vermerk ist `.\scripts\dev\owner_vermerk.ps1 -Art abnahme -Ref <Spitze>`. `release_ready.ps1` meldet bis dahin „fast bereit“.
6. **Hochladen und Anfrage:** `.\scripts\dev\push_branch.ps1 -Branch <name>` pusht aus `.claude/worktrees/lead-push` (legt den Ordner an, stellt ihn losgelöst auf den Branch-Kopf), verweigert bei uncommitteter Arbeit oder laufendem Push dort, bei Push-Sperre und ohne Stempel, setzt eigene Test-Container, schreibt die volle Ausgabe in eine Log-Datei und startet erst nach Erfolg `ci`. Titel und Beschreibung der Anfrage sind öffentlich und landen im Merge-Commit. Die Anfrage entsteht mit `gh pr create --base main --head <zweig>` in dieser festen Form in einem PowerShell-Aufruf: `. .\scripts\lib\github_app.ps1; try { $env:GH_TOKEN = Get-GitHubAppToken -Slug (Get-GitHubRepoSlug (Get-Location).Path); gh pr create --base main --head <zweig> --title <titel> --body-file <datei> } finally { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue }`; `<datei>` ist die `request-<kopf12>.md` aus Schritt 3 mit dem Text der Leitung dazu. Das Token steht nur für diesen einen Aufruf in der Umgebung, wird nie ausgegeben und nie gespeichert. Eingespielt wird nach dem Approve des Owners und grünen Pflicht-Checks (`config/process.json` `github_gate`) nur mit `.\scripts\dev\pr_merge.ps1 -Pr <nr> -Head <kopf>`: Die Einspiel-Sperre (`scripts/lib/rule_guards.ps1`) verlangt den Beleg aus `sprint_merge.ps1` für genau diesen Kopf; `gh pr merge` nach `main` ist gesperrt, auch `--auto` (GitHub spielte nach Nachschub und neuem Approve sonst einen ungeprüften Kopf ein). Ein gepushter Text lässt sich nicht still zurückholen (`/privacy-incident`).
7. **Text der Version:** `docs/releases/<tag>.md` (Sprache laut *Sprachpolitik* in `CLAUDE.md`) kommt wie jede Änderung per Anfrage nach `main` und wird der Text des annotierten Tags. Vor der Anfrage nach `main` `.\scripts\release_notes_check.ps1 -File docs/releases/<tag>.md` fahren: Es prüft den Text und schreibt `docs/releases/<tag>.paid.json` mit (je bezahlter Suite das Datum des letzten festgehaltenen Laufs, Quelle für die Tabelle zu den bezahlten Tests im Job `overview`, Schritt 8); beide Dateien kommen in dieselbe Anfrage.
8. **Version anlegen** (`.github/workflows/version.yml`, `docs/reference/provisioning.md` *Release-Signatur*): `.\scripts\dev\workflow_run.ps1 -Workflow version -Field version=<tag>,prerelease=<true|false>` (Vorab-Tag `vX.Y.Z-rc.N` mit `true`, wird nie neuestes Release). Der Job `overview` zeigt auf der Lauf-Seite Stand, Text und die nötigen Läufe; ist er rot, geht nichts weiter. Grün → der Klick des Owners an der Lauf-Seite („Review deployments“ → „Approve and deploy“, am Rechner oder am Handy). GitHub baut dann master-Image, Pin-Commit und Tag; der Tag startet `release.yml`, dessen Job `sign` prüft, unterschreibt und veröffentlicht; einen Signier-Befehl am Rechner gibt es nicht. `v*`-Tags sind geschützt (`CONTRIBUTING.md` *Branch protection*). Scheitert nur ein Bau-Job an GitHub selbst („job was not acquired by Runner“), reicht `.\scripts\dev\workflow_run.ps1 -RerunFailed <id>`; `sign` läuft erst, wenn alle Installer-Dateien am Entwurf hängen.
9. **Live-Update:** `.\scripts\live_update.ps1 -Tag <tag>` startet `lifeagents update --version <tag>` losgelöst im master (vor dem Versionswechsel sichert das Update selbst), bricht sofort mit Grund ab, wenn binnen 90 s kein Update-Protokoll entsteht oder es einen Abbruch meldet (Exit 1), wartet mit eigener Uhr (Standard 20 min, höchstens 30), bis `lifeagents version` den Tag meldet, und zeigt `lifeagents doctor` (Exit 0 live und grün, 2 doctor rot, 3 Frist um: dann `-WaitOnly`, startet kein zweites Update).

**Push-Sperre:** `.\scripts\set_no_push.ps1 -On` hält jeden Push an; aufheben kann nur der Owner im Terminal (`-Off`).

## Hochladen über die App

Claude erreicht GitHub nur über die App `life-agents-claude` (Rechte: `config/process.json` `app_permissions`). `scripts/lib/github_app.ps1` erzeugt aus dem Schlüssel `%USERPROFILE%\.lifeagents\claude-app.pem` und der App-ID in `claude-app.json` daneben ein Installations-Token, nur im Speicher und je Repo gecacht, bis es weniger als 5 Minuten gilt. Fehlt der Schlüssel, bricht jeder Aufruf mit Meldung ab; einen Rückfall auf einen anderen Zugang gibt es nicht. `push_branch.ps1` pusht mit `-c credential.helper=` (leert die Helfer-Liste) und dem Token als `http.extraheader` über `GIT_CONFIG_*`, nie in der Befehlszeile; `gh` bekommt `GH_TOKEN`. Jede Ausgabe läuft durch `Hide-GitHubAppToken`. Ein Remote per SSH lehnt das Skript ab. Test ohne Netz und ohne echten Schlüssel: `scripts/dev/github_app_test.ps1`.

Am Hauptstand: Pflicht-Checks laut `config/process.json` `github_gate`; `free-gates` und `genericity` starten bei jeder Anfrage auf `main`, der Schritt `gate` im Job `seen` überspringt die Prüf-Jobs nach den Pfad-Filtern ihres Push-Blocks (`scripts/lib/ci_required_run.ps1`), der Sammel-Job `<workflow>-result` wertet alle Jobs. Den Check `rule-changes` setzt `.github/workflows/rules.yml` mit Skript und Zonen-Liste aus `main` (`scripts/lib/rule_changes.ps1`). Ein Lauf mit gleichem Git-Baum zählt als gesehen (`Test-CiSeenGreen -Tree`).

**Inventar der GitHub-Zugriffe am Rechner** (Stand C1):

| Stelle | Zugriff | Künftig |
|---|---|---|
| `scripts/dev/push_branch.ps1` | `git push`, `gh workflow run` | App-Token |
| `scripts/lib/github_runs.ps1` und alle Nutzer (`check_ci_status`, `main_push_guard`, `answer_guard`, `rule_guards`, `gate_timing_report`, `auslastung`, `release_ready`, `session_watch`), Anfrage-Daten für die Merge-Sperre | REST lesend, Handstart | App-Token |
| `scripts/ci_seen_green.ps1`, `scripts/ci_job_budget.ps1` | REST lesend | in der CI mit `GITHUB_TOKEN`, am Rechner nicht genutzt |
| Warten auf Läufe (`check_ci_status.ps1 -Wait`; `gh run watch` lehnt der Hook `enforce_wait_bound` ab) | REST lesend | App-Token über `github_runs.ps1`, kein `GH_TOKEN` |
| `scripts/dev/workflow_run.ps1` (Handstart, auch `version.yml`; Neustart gescheiterter Jobs; Protokolle gescheiterter Jobs mit `-LogFailed`) | `POST …/actions/workflows/<datei>/dispatches`, `POST …/actions/runs/<id>/rerun-failed-jobs`, `GET …/actions/runs/<id>/jobs` und `…/actions/jobs/<id>/logs` | App-Token |
| `scripts/dev/release_text.ps1` (Release-Text ersetzen, Skill `privacy-incident`) | `GET …/releases/tags/<tag>`, `PATCH …/releases/<id>` | App-Token |
| `scripts/live_update.ps1` | `GET …/releases/tags/<tag>` über `scripts/lib/github_public.ps1` | lesend ohne Anmeldung (öffentliches Repo); „nicht gefunden“ heißt „noch nicht veröffentlicht“ |
| Skills `privacy-deep-review`, `routine-live-findings` | `.\scripts\dev\github_public.ps1 -Path <Pfad> [-All]` (Releases, Anfragen, Issues, Kommentare, Reviews) | lesend ohne Anmeldung (60 Abrufe je Stunde) |
| Leitung: Anfrage öffnen | `gh pr create` (feste Form in *Release-Ablauf* 6) | App-Token als `GH_TOKEN` nur für diesen einen Aufruf; `gh` liest sonst nie ohne Anmeldung |
| Leitung: Einspielen (`scripts/dev/pr_merge.ps1`) | `GET …/pulls/<nr>` samt Reviews, `PUT …/pulls/<nr>/merge` mit `sha` | App-Token |
| `scripts/ci_images.ps1 -Mirror/-Check` | `crane auth login ghcr.io` | nur in der CI |
| Hooks `dev_cycle_guard`, `enforce_no_push`, `enforce_wait_bound` | erkennen `gh`-Befehle am Text | kein Zugriff |
| `provisioning/`, Desktop-App | Release- und Abbild-Download | anonym, nicht am Rechner des Owners |

Anmeldungen am Rechner (nur nachgesehen, ob es sie gibt): keine für GitHub. `gh` ist nicht angemeldet, die Benutzer-`.gitconfig` hat keinen Helfer für `github.com`, im Windows-Anmeldespeicher steht kein Eintrag für GitHub, und Docker hat keine Anmeldung für `ghcr.io`. Systemweit bleibt der Helfer `manager` ohne gespeicherten Eintrag. Lesen geht ohne Anmeldung (öffentliches Repo), alles andere über die App.

## Stehende Owner-Freigaben

Sie stehen in `config/standing-approvals.md`.

## Fremd-PRs

Ein ausgecheckter fremder Stand bringt Hooks und Skripte mit, die auf dem Rechner laufen und `.env` sehen. Ohne Auschecken lesbar sind `gh pr diff <nr>` und nach `git fetch origin pull/<nr>/head` auch `git log origin/main..FETCH_HEAD --format=fuller` (Commit-Texte, Autoren und Committer, auch der Merge-Commits: Sie kommen mit in den Verlauf). Läufe aus einem Fork sehen die Denylist nie; `privacy_lint -TextFile <datei>` und `/privacy-review` prüfen diese Texte, Titel und Beschreibung am Rechner. Einspielen tut der Owner selbst mit dem Knopf bei GitHub: Ohne Paket gibt es keinen Beleg, die Einspiel-Sperre lässt `pr_merge.ps1` dafür nicht zu (*Release-Ablauf* 6). Antworten in der Anfrage sind öffentlich wie jeder Text dort.

## Brief an eine Unter-Session

`scripts/dev/sprint_brief.ps1` schreibt den Brief (Wortlaut des Owners unverändert, Aufgabe, Weg aus der Ablauf-Datei, Zusatz, Dateien, Satz zur geschützten Zone, Modell und Denkstufe der Rolle); `sprint_slot.ps1 -Belegen` ergänzt Abzweig (immer `origin/main`, ohne Remote `main`) und Container; `sprint_brief.ps1 -Extend` ergänzt die Dateien eines offenen Pakets mit neuem Fingerabdruck und Tagebuch-Zeile. Der Brief lässt die Session den Abzweig mit `git log -1` prüfen, weil die App den Worktree nicht verlässlich vom genannten Stand schneidet. `start_session` mit `source_branch` schneidet vom Stand auf GitHub, nicht vom lokalen; ein nur lokaler Stand fehlt im neuen Worktree. Ohne eigene `DBTEST_*` trifft `db_test`, auch in `pre_push_check.ps1 -Branch`, den geteilten `lifeagents-dbtest`. Ein Fenster, das nur der Owner öffnet, öffnet nur sein in der Session selbst getippter Satz; ein weitergeleiteter Satz reicht der Berechtigungs-Prüfung dort nicht.

## Denkstufe setzen

Welche Stufe und welches Modell eine Rolle bekommt: `config/process.json` `roles`.

`start_session` setzt `effort` höchstens auf die Stufe der startenden Session und kürzt „high“ bei einer Leitung auf medium still, ohne Fehler. Was wirkt: `mcp__ccd_session_mgmt__set_session_effort` mit der `session_id` aus dem Start-Ergebnis; `get_session` zeigt im Feld `effort`, was gilt. Liegt die Stufe über der eigenen, fragt die App den Owner. Die Stufe wirkt erst ab dem zweiten Zug: Ein Bau, der im ersten Zug beginnt, läuft auf der Start-Stufe.

Ebenso still ignoriert `start_session` ein Modell über dem der Leitung. Erprobter Weg zu einem höheren Modell: Start mit kurzem Platzhalter-Auftrag („nichts tun, antworte bereit“), `set_session_model`, Feld `model` in `get_session`, dann der echte Auftrag per `SendMessage`. Lief der Auftrag schon an: `set_session_model`, `stop_session`, Auftrag neu.

## Sprint-Ende

Die Skripte des Sprint-Endes (`sprint_end_numbers.ps1`, `sprint_end_compare.ps1`, `sprint_end_cleanup_card.ps1`, `sprint_end_remove_worktree.ps1`, `sprint_end_archive.ps1`) beschreiben ihre Arbeit im Kopf. Fallen beim Aufräumen:

- **Sessions archivieren:** `archive_session` stoppt eine Session (wiederherstellbar) und löst ihren Worktree nur, Ordner und Branch bleiben. Im Auto-Modus braucht es zwei Aufrufe: Der erste wird um das Feld `session` ergänzt und abgelehnt, der zweite mit genau diesem Feld geht durch. Meldet die App „still has live work“, bleiben Session, Worktree und Branch stehen, bis der Owner sie in der Seitenleiste archiviert. Mit der Leitung oder einer Sammelgruppe archiviert die App jede daran hängende Session mit; `detach_session` löst sie vorher. Routine-Sessions tragen 🔔 im Titel. `delete_session` löscht endgültig.
- **Worktrees:** `sprint_end_remove_worktree.ps1` entfernt ohne `--force`. Meldet `git worktree remove` „Permission denied“, steht eine Session noch in dem Ordner; aus dem Haupt-Repo geht ein zweiter Aufruf durch, danach räumt `git worktree prune` den Eintrag. Ohne Aufräumen legt die App einen verwaisten Ordner beim nächsten Start wieder an und wechselt dort den Branch.
- **Erlauben-Karte:** Zu `-Remove` fragt die App (`permissions.ask` in `.claude/settings.json`, gelesen aus dem Haupt-Checkout). Die Regel sieht nur den Befehlstext: `git worktree remove` direkt und ein erst zur Laufzeit gebauter Aufruf (Variable, Splatting) kommen ohne Karte durch. Ob die Karte kam, sieht nur, wer am Rechner sitzt: Die Session bekommt mit und ohne Karte dasselbe Ergebnis. Gegencheck nach dem Einspielen einer Änderung an der Regel, ohne Risiko, durch die Leitung, nie als Rückfrage einer Arbeits-Session: Die Leitung sagt dem Owner vorher, dass gleich eine Probe-Karte kommt und nichts entfernt wird, egal was er klickt; dann `.\scripts\dev\sprint_end_remove_worktree.ps1 -Path <Ordner, den es nicht gibt> -Remove`; dann fragt die Leitung den Owner einmal, gebündelt in ihrem Zug, ob die Karte kam. Kam keine, wird das ein Fund im Backlog; solange er offen ist, bleibt es beim Probelauf. Geschlossen wird er erst nach einer Probe, bei der die Karte kam.
- **Zweige:** `git cherry main <branch>`: Jede Zeile mit `-` steckt inhaltsgleich in `main` (auch nach neu geschriebener Historie); eine Zeile mit `+` heißt, der Zweig hat Eigenes.
- **Docker:** `.\scripts\dev\docker_cleanup.ps1` listet gestoppte eigene Container (`db_test`-Container bleiben nach dem Session-Ende stehen) samt anonymen Volumes und alte eigene Bilder (`master:<Tag>` älter als die letzten zwei stabilen Tags, `<kürzel>-master:wt` und `<kürzel>-wizardtest` anderer Sessions, `substrate-base` mit einer nicht mehr gepinnten n8n-Version); `-Apply` löscht mit `docker rmi` ohne `-f`. Verwaiste anonyme Volumes räumt `-IncludeOrphanAnonymousVolumes` (Warnung im Skript-Kopf). Container mit dem Etikett `lifeagents.worktree` eines nicht mehr vorhandenen Worktrees gelten als Rest.
- **Rest-Zeilen:** Jeden nicht fertigen Teil des Umfangs trägt die Leitung vor dem Archiv ein: `.\scripts\dev\backlog_add.ps1 -Quelle 'Rest s<n>' -Text '<was offen ist>'`, eine Story mit `-Art Story -FertigWenn '<…>'`. Erledigte Rest-Zeilen streicht sie aus dem Backlog; ein noch offener Rest bleibt mit seiner alten Marke stehen. Die Übergabe zeigt alle Rest-Zeilen als ersten Abschnitt, der nächste Sprint-Anfang legt sie nach den Eil-Funden vor.
- **Übergabe zuletzt:** Eine Übergabe vor dem Aufräumen ließ Sessions, Worktrees und Zweige liegen; die neue Leitung kannte deren Stand nicht.

## Geplante Aufgaben

Routinen laufen als geplante Aufgaben der Desktop-App. Welche es gibt, mit Takt und Ergebnis, steht in `.claude/skills/routine-common/routines.json`; ihre gemeinsamen Regeln stehen in `/routine-common`, der Ablauf je Routine in ihrem Skill. Der Kalender-Eintrag (`~/.claude/scheduled-tasks/<taskId>/SKILL.md`, außerhalb des Repos) enthält nur den Zeiger aus der Liste. Jeder Lauf ist eine eigene Session im Haupt-Checkout.

- **Meldung:** Bei Befund oder gescheitertem Lauf schreibt die Routine eine Zeile ins private Backlog (`scripts/dev/backlog_add.ps1`); eilige Zeilen zeigen einen Windows-Hinweis, jede markiert den Session-Titel mit 🔔.
- **Lesen:** `.\scripts\dev\backlog_show.ps1` zeigt die Funde, `-Urgent` nur die eiligen.
- **Neue Routine anlegen:** Skill `routine-<name>` mit Verweis auf `/routine-common`, Eintrag in der Liste, Kalender-Eintrag mit dem Zeiger; danach den Wächter laufen lassen.
- **Wächter:** `.\scripts\dev\routine_check.ps1` vergleicht Liste, Skills und Kalender; Einträge zieht `update_scheduled_task` nach. Einmal-Aufgaben ohne Zeitplan zählen nicht.
