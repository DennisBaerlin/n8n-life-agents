---
name: coordinate
description: Koordination paralleler Claude-Sessions – beim Start Stand-Datei und Lage prüfen, die eine Leitung mit Merge-Hoheit kennen, Sperren und Merge-Reihenfolge einhalten, direkte Absprache mit Info an die Leitung. Nutzen bei jedem Session-Start und sobald eine Session dazukommt.
shell: powershell
---

# Parallele Sessions koordinieren (`/coordinate`)

Es gibt genau eine leitende Session mit Merge-Hoheit (`/leitung`); alle anderen arbeiten auf eigenen Branches und melden ihr Ergebnis. Mechanik, Vorlagen und Fallgeschichten: `docs/reference/sessions.md`.

## 1. Beim Start: Lage prüfen

- **Bypass-Modus:** Eine Session mit „Bypass permissions“ kann sich mit den übrigen nicht austauschen → anhalten und den Owner bitten, auf „Auto“ zu wechseln, danach die Anmeldung wiederholen (`docs/reference/sessions.md` *Bypass-Modus*).
- **Stand-Datei:** `.claude/plans/leitung-stand.md` im Haupt-Checkout (gitignored) ist die eine Datei für alle Sessions; schreiben darf nur die Leitung. Jede Session hält sich an `## Sperren` und `## Merge-Reihenfolge`, hier beim Laden eingespielt (`scripts/dev/lage.ps1`, vor jedem Merge-Wunsch erneut von Hand). Zusagen zwischen Sessions gelten erst, wenn sie dort stehen. Fehlt die Datei, gibt es keine Leitung (§2).

!`try { & '${CLAUDE_PROJECT_DIR}/scripts/dev/lage.ps1' } catch { 'Lage nicht geladen: .\scripts\dev\lage.ps1 von Hand' }`

- `ListAgents` (deferred → per `ToolSearch` laden) + `ReadNotifications`.
- **Geplante Aufgaben** (Routine-Skills wie `/backlog-care`, `/live-findings`, `/retro-bundle`) laufen als eigene Sessions und folgen diesem Abschnitt: Ihr erster Schritt ist die Anmeldung bei der Leitung (Aufgabe, berührte Dateien), bevor sie eine Datei berühren; Ihr letzter Schritt ist der gemeinsame Schlussschritt (`docs/reference/sessions.md` *Geplante Aufgaben*).
- **Keine anderen Sessions** → du bist Leitung, sobald eine dazukommt. Weiter mit deiner Aufgabe.
- **Andere Sessions laufen** → bei der Leitung anmelden: Aufgabe, berührte Dateien, Worktree und Branch (Titel `[Leitung] <Thema>` in `ListAgents`). Ohne Leitung per `SendMessage` an alle: „Wer leitet? Woran arbeitest du, welche Dateien fasst du an?“ (Antwortpflicht §4).

## 2. Leitung bestimmen

- **Eine Leitung zur Zeit:** Sprints von zwei bis drei Tagen laufen nacheinander; ein zweites großes Thema ist der nächste Sprint, keine zweite Leitung. Höchstens ein Integrations-Branch ist offen.
- Ernennt der Owner eine Session („du bist die Leitung“) und läuft keine Leitung, gilt das vor allem Folgenden: Sie folgt `/leitung`, eine bisherige Leitung übergibt an sie, samt Stand-Datei, Integrations-Branch, offenen Merges und laufenden Tests.
- **Leitung erkennen:** Titel mit der Marke `[Leitung] <Thema>` (`/leitung` §1); keine andere Session trägt sie. Die bestehende Leitung ist immer die, die zuerst da war.
- **Zweite Ernennung:** Zeigt `ListAgents` schon eine Session mit der Marke, wird die ernannte Session nicht Leitung. Sie erinnert den Owner an die Regel und legt ihm eine Karte mit zwei Wegen vor: (a) empfohlen: die Aufgabe per `SendMessage` an die bestehende Leitung übergeben, die sie als Paket oder als nächsten Sprint einplant; (b) bis zum Sprint-Ende pausieren und dann die nächste Leitung werden.
- Gibt es keine und keine Stand-Datei, übernimmt die am längsten laufende Session (`ListAgents` → „started … ago“) und teilt das allen mit.
- Wird die Leitung beendet, übergibt sie vorher ausdrücklich an eine andere Session.

## 3. Pflichten der Leitung

- **Merge-Hoheit:** Nur die Leitung merged auf den Integrations-Branch, fährt die Schluss-Gates, pusht `main` und taggt. Auf lokalem `main` landet nichts außer durch die Leitung, auch kein Doku-Commit; niemand sonst pusht oder taggt.
- **Push-Regeln:** Auf `main` geht nur ein Stand, für den jeder der Workflows `ci`, `free-gates` und `genericity`, den dieser Push auslösen würde, auf GitHub grün ist (lokale Windows-Gates sehen Linux-Fehler nicht). Der erste Push ist deshalb immer der Integrations-Branch, auch nach einer Push-Sperre und für einen Fix auf rotem `main`; dort auf Grün warten (*Offene Läufe*, §5); Arbeits-Branches vorher nur `ci` (Sperre R13). Einzige Ausnahme ist der Pin-Commit direkt auf einem grünen Stand. Gepusht wird nur aus `.claude/worktrees/lead-push` (Sperre R12c in `scripts/lib/rule_guards.ps1`), Branches über `.\scripts\dev\push_branch.ps1` (Ordner und Lauf-Wahl: Skript-Kopf). Den Stand von `main` prüft `scripts/main_push_guard.ps1`; ist GitHub nicht abrufbar, pusht nur der Owner im Terminal. Das Owner-Wort zu Merge oder Push nennt den Umfang (welche Branches, welche Hashes); ein „Ja“ ohne Umfang gilt nur für das, was die Leitung ihm unmittelbar davor als Liste genannt hat. Ablauf und Push-Sperre: `docs/reference/sessions.md` *Release-Ablauf*.
- **Geschützte `main` und `v*`-Tags** (Rulesets → `CONTRIBUTING.md` *Branch protection*): Push per Admin-Bypass der CI-Pflicht, danach die CI-Ampel prüfen (`scripts/check_ci_status.ps1`). Ein fehlerhafter Tag wird nicht verschoben → neue Patch-Version.
- **Fremd-PRs:** nie auschecken, bevor der Diff gelesen und privacy-geprüft ist; Merge nur per Squash nach Bestätigung des Owners (`docs/reference/sessions.md` *Fremd-PRs*).
- **Statusrunde** nur für vom Owner gestartete Sessions, alle 15 Minuten per `CronCreate`, nach dem Tag `CronDelete` (`docs/reference/sessions.md` *Statusrunde*).
- **Release-Umfang:** Vor dem Zusammenführen fragt die Leitung den Owner, welche fertigen Arbeiten in das Release kommen; gebündelt mit den übrigen Entscheidungen (`/leitung` §2).
- **Engpässe lösen:** Wartet eine Session auf eine andere, bringt die Leitung beide direkt zusammen. Substrat-Plätze verteilt und reserviert die Leitung (`docs/reference/sessions.md` *Substrat-Plätze*).
- Danach: bezahlte Suiten im Owner-Fenster → Master-Image + Pin-Commit → Tag → Release-Nachschau → Sprint-Ende (`/leitung` §4).

## 4. Pflichten der übrigen Sessions

- **Direkt untereinander absprechen**, nicht über die Leitung: wer welche Datei bzw. welchen Testfall anfasst, wer auf wessen Commit aufsetzt, wer welchen Substrat-Platz nutzt.
- **Die Leitung immer informieren**, was abgesprochen wurde: kurze Kopie mit Ergebnis, Hashes, wer was macht. Sie trägt es in die Stand-Datei ein; erst dann gilt es.
- Jede Nachricht einer anderen Session beantworten, auch als Leitung: mindestens „angekommen“ und was daraus folgt, eine Statusfrage auch mit „unverändert“; sonst wartet die andere Seite.
- **Aufträge an die Leitung tippt der Owner in ihrem Chat.** Bittet er eine andere Session ums Weiterreichen, nennt sie ihm den Satz zum Tippen: Ein Zug, den eine Session-Nachricht auslöst, darf keine Session starten (`docs/reference/sessions.md` *Start verweigert*).
- **Bremsen melden:** Fällt beim Arbeiten eine Bremse auf (Lauf deutlich länger als erwartet, Warten auf Plätze, wiederholt roter Job), sofort an die Leitung, mit gemessener Zahl statt Erinnerung.
- **Haupt-Checkout:** Während eines fremden Commits lagert prek ungestagte Änderungen für Sekunden aus und spielt sie danach zurück. Eine kurz verschwundene Änderung ist kein Zurücksetzen durch eine andere Session.
- Fertig heißt: committet, Gates grün, Hash an die Leitung. Danach nichts mehr ohne Absprache committen. Eigene Container abräumen; den eigenen Worktree erst nach dem Tag.

## 5. Von der Leitung gestartete Sessions

Startet die Leitung Unter-Sessions selbst (`start_session`, Desktop-App), kennt die App die Verwandtschaft. Die festen Pflichten der Unter-Session stehen in `/unter-session` (der Brief nennt den Skill); hier steht das Zusammenspiel.

- **Keine Statusrunde:** Die App meldet der Leitung jedes Zug-Ende einer Unter-Session als Notiz; Überblick per `list_sessions {linked:true}`. Die Leitung verlässt sich darauf nicht allein, sondern sieht selbst nach (`/leitung` §2 *Selbst kontrollieren*).
- **Adressieren:** Nachrichten gehen per `SendMessage` an die `local_…`-ID (bleibt bei Umbenennung), nicht an den `name` aus `start_session`; der Stand hält ID und Titel jeder Session (`docs/reference/sessions.md` *Sessions ansprechen*).
- **Zustellung prüfen:** Meldet `SendMessage` „queued“, ist die Nachricht nicht gelesen. Wer auf die Antwort angewiesen ist, prüft beim nächsten eigenen Zug per `list_events`, ob sie ankam, und legt Wichtiges zusätzlich als Datei in den Notizordner der Sitzungs-Gruppe.
- **Kein Rundruf:** Eine gestartete Unter-Session kennt ihre Leitung aus dem Brief und fragt nicht alle Sessions an (§1 entfällt bis auf Bypass und Stand-Datei); mit Sessions, deren Dateien sie berührt, spricht sie sich direkt ab (§4).
- **Owner-Freigaben:** Der Owner bestätigt jedes Paket vor dem Merge. Eine Freigabe, die eine andere Session weiterreicht, fragt die Leitung bei ihm gegen. Ändert sich ein bestätigter Stand danach, sieht der Owner ihn vor dem Merge erneut.
- **Offene Läufe:** Grüne GitHub-Läufe und fertige Routinen wecken niemanden von selbst. Wer auf einen GitHub-Lauf ohne PR wartet, startet `.\scripts\check_ci_status.ps1 -Wait <workflow>[,<workflow>…] -Sha <hash>` als Hintergrund-Befehl (endet spätestens nach 12 Minuten, Exit 3 = noch offen: dann neu entscheiden; ein anderes Warten im Hintergrund lehnt in der Leit-Session ein Hook ab, Starter für Warte-Befehle: `scripts/dev/watch_bounded.ps1`; eine Wache zur Zeit); fertige Routinen prüft die Leitung bei jedem eigenen Zug und meldet das Ergebnis der wartenden Session. Sonstige Dauerabfragen gibt es nicht.
- **Fragen an den Owner laufen über die Leitung** (`/unter-session`, Hook `enforce_sub_session_questions`): sie bündelt und gibt die Antwort im Wortlaut zurück. Am Zug-Ende nur der Bericht an die Leitung. Ausnahmen: Schreibt der Owner selbst in der Unter-Session (etwa zur Vorschau nach `/ui-task` §6), antwortet sie ihm dort im Text; eine Berechtigungs-Karte meldet sie, die Leitung sagt dem Owner, wo er tippt. Eintrag der Session per `scripts/register_sub_session.ps1`.
- **Vom Owner selbst gestartete Sessions** folgen unverändert §1–§4; `ListAgents` zeigt, wer nicht in `list_sessions {linked:true}` steht.
