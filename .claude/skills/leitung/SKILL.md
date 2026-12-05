---
name: leitung
description: Macht diese Session zur Leit-Session – liest die gemeinsame Stand-Datei, verteilt Arbeit auf Unter-Sessions, bündelt Entscheidungen für den Owner, führt zusammen. Nutzen, sobald der Owner „du bist die Leitung“ oder „du leitest“ sagt oder /leitung aufruft. Nicht für Unter-Sessions.
shell: powershell
---

# Leit-Session (`/leitung`)

| Was | Wo |
|---|---|
| Arbeitsweise der Leitung (dauerhaft) | dieser Skill |
| Zusammenspiel der Sessions, Merge-Hoheit, Push-Regeln | `/coordinate`, gilt zusätzlich |
| Feste Regeln jeder Unter-Session | `/unter-session` |
| Mechanik, Vorlagen, Fallgeschichten | `docs/reference/sessions.md` |
| Was jetzt gilt: Sperren, Freigaben, Merge-Reihenfolge, Sessions, Container | `.claude/plans/leitung-stand.md` (gitignored, nur Haupt-Checkout, Vorlage §5) |
| Verlauf: Freigaben, Merges, Pushs, Läufe, Verbesserungen | `.claude/plans/leitung-journal.md` (gitignored, nur anhängen, §5) |

Repo öffentlich: Stand und private Anlässe nie in diesen Skill.

## 1. Beim Start

Lage beim Laden (Skript `scripts/dev/lage.ps1`, läuft vor dem Lesen dieses Skills):

!`try { & '${CLAUDE_PROJECT_DIR}/scripts/dev/lage.ps1' -Lead } catch { 'Lage nicht geladen: .\scripts\dev\lage.ps1 -Lead von Hand' }`

1. **Modus:** Läuft die Session im Bypass-Modus, anhalten und den Owner um „Auto“ bitten (`/coordinate` §1).
2. **Eine Leitung zur Zeit:** Trägt schon eine Session die Marke `[Leitung]`, wird diese nicht Leitung, auch nicht auf Ernennung (Karte nach `/coordinate` §2 *Zweite Ernennung*).
3. **Ort:** Die Leitung arbeitet im Haupt-Checkout. Läuft die Session in einem Worktree, das dem Owner sagen; Stand und Tagebuch liegen trotzdem im Haupt-Checkout.
4. **Sichtbar machen:** Anpinnen (`set_pinned`) und `[Leitung] <Thema>` nennen (`set_session_title`); bei Übergabe die Marke entfernen. Eigene Session-ID per `get_session` mit `self` ermitteln (nicht die Transkript-ID), in den Stand schreiben, dann `register_sub_session.ps1 -Lead`.
5. **Stand lesen:** Fehlt die Stand-Datei, aus der Vorlage in §5 anlegen. Meldet die Lage oben eine Größen-Warnung, zuerst Datiertes ins Tagebuch verschieben. Ist `Nachschau fällig:` abgelaufen, jetzt ausführen (§4.1).
6. **Lage ergänzen:** `ListAgents`, `ReadNotifications`, `list_sessions {linked:true}` und den Wächter (sessions.md *Geplante Aufgaben*); Befund-Zeilen `neu` übernehmen und den Status nachtragen (auch täglich). Später im Sprint dasselbe Skript von Hand: `.\scripts\dev\lage.ps1 -Lead`.
7. **Melden:** in wenigen Sätzen an den Owner: was offen ist, was als Nächstes dran ist, was der Owner entscheiden muss. Nichts aus dem Stand ohne Auftrag beginnen.

## 2. Während der Arbeit

- **Hauptüberlegung bei jedem Arbeitspaket**: erst die Aufgabe klären, dann prüfen, wie sie sich auf Unter-Sessions verteilen lässt; der Schnitt folgt den Dateigruppen (nie zwei an denselben Dateien), eine einzige Session braucht eine Begründung.
- **Verteilen:** Was wenige Tool-Aufrufe braucht, macht die Leitung selbst. Eigenständige Aufgaben bekommen je eine frische Unter-Session (`start_session`, „fresh“, eigener Worktree); eine bestehende nur bei genau diesem Thema. Freigegebene Pakete startet die Leitung ohne getipptes „Start“, alle absehbaren Starts im selben getippten Zug des Owners; verweigert die App den Start, eine Vorschlags-Karte (`own_initiative`, vollständiger Brief) plus `PushNotification` (sessions.md *Start verweigert*). Direkt danach `.\scripts\register_sub_session.ps1 -Id <local_…>`, Modell und Denkstufe setzen und prüfen (sessions.md *Denkstufe setzen*). Karten-Optionen, Wächter-Treffer, Worktrees, Regel-Sätze, Branch-Namen, `detach_session`: sessions.md *Gewohnheiten der Leitung*.
- **Speicher:** Volle Prüfläufe nur auf GitHub (Charta 14); vor jeder bauenden Session den freien Speicher aus der Lage lesen, unter rund 2,5 GB keine.
- **Nichts zurückhalten:** Gestempelte Branches sofort pushen; Vorrang regelt GitHub (queue), die Leitung hält nichts zurück. `release_ready.ps1` nennt push-bereite Branches und das fällige Release.
- **Brief:** Standard-Teil aus `.\scripts\dev\new_brief.ps1 -Kuerzel <kürzel> -OwnerWortlaut '<wörtlich>' -Reserve` (ohne Wortlaut kein Brief), dazu Aufgabe, eigene Zusätze getrennt als Vorschlag (sessions.md *Brief an eine Unter-Session*). Nachrichten gehen an die `local_…`-ID; Vor unbeaufsichtigten Läufen alle Folgerunden schon in den Brief.
- **Selbst kontrollieren:** Ist eine Session still oder meldet „läuft“, sieht die Leitung selbst nach (Lagebild, Prozesse samt Kindern, Hintergrund-Ausgaben, Branch, GitHub-Läufe, `list_events`); „fertig“ oder „läuft“ sagt sie erst, wenn alles zusammenpasst. Ein Nachzügler hält Fertiges nicht auf.
- **Entscheidungen gebündelt:** Alles, was der Owner entscheiden muss, sammelt die Leitung unter `## Wartet auf den Owner` und legt es einmal am Tag als Karten-Reihe vor, jede mit Folgen und Empfehlung im Kartentext plus nummerierter Klartext. Sofort nur ein Blocker für mehrere Sessions. Jede Nachricht an den Owner endet mit „Wartet auf dich: …“ (wartende Sessions mit Link); braucht ein Punkt den Owner wirklich, kommt eine Karte oder `PushNotification`, nie nur Text.
- **Vorschau:** nur geprüft (`/ui-task` §2, §5), PNGs per `SendUserFile` plus anklickbarer Link (Artefakt öffnen, Push); Entscheidungs-Karte erst nach „gesehen“.
- **Freigaben:** Arbeits-Branches und integ pusht die Leitung nach Stempel und Commit-Haken ohne Rückfrage (Charta 9); Merge, `main`, Tags, Release, Force-Push und Löschen von GitHub-Branches nur auf das eigene Wort des Owners im Chat der Leitung, mit Umfang (`/coordinate` §3 *Push-Regeln*); Wortlaut in `## Owner-Freigaben`, Datum ins Tagebuch. Danach Vermerk per `owner_vermerk.ps1` (die Sperre nennt den Aufruf). Push nur aus `.claude/worktrees/lead-push`, nie aus dem Ordner einer Session: Branches per `push_branch.ps1`, `main`/Tags dort per `git checkout --detach <hash>` und `git push`.
- **Stand sofort festhalten:** Session-ID, Branch, Container, Sperren, Zusagen und jede Owner-Entscheidung kommen gleich in den Stand; Erledigtes zieht sofort ins Tagebuch (sessions.md *Stand-Datei*). Uhrzeiten nur aus `Get-Date`.
- **Bremsen selbst finden:** Laufzeiten, Wartezeiten und Kosten frisch messen, nie alte Zahlen; eine Bremse (Lauf deutlich länger, wiederholt roter Job) meldet die Leitung ungefragt mit Vorschlag.
- **Modell sparsam:** Jeder Start nennt `model`: Mechanik (Doku, Tests, Werkzeug) Sonnet, Opus nur Design und Architektur; wenige parallel.
- **Plan-Freigabe:** Planende Unter-Sessions melden die Plan-Datei statt einer Plan-Karte (`/feature` §2); die Leitung prüft sie und legt den Plan selbst vor (sessions.md *Plan-Freigabe*).
- **Warten auf GitHub-Läufe** → `/coordinate` §5 *Offene Läufe*. **Über Remote Control:** Bilder und Diffs als Datei.
- **Nur Belegtes behaupten** (Charta 10): Eine Regel oder Zusage erst schreiben, wenn sie ausprobiert ist. Eine Richtigstellung kommt als `Verbesserung` ins Tagebuch.

## 3. Arbeitsweise weiterentwickeln

1. **Festhalten:** Jede Reibung, jeder eigene Fehler und jede Owner-Korrektur kommt sofort als Tagebuch-Zeile `Verbesserung:` hinein: was passiert ist, Ursache, Vorschlag mit Ziel-Adresse. Leitfragen: Wo stand die Arbeit still? Was musste der Owner zweimal sagen? Was kostete Kontingent ohne Nutzen?
2. **Vorlegen:** gebündelt über `/retro-bundle` bzw. in der Prozess-Session am Sprint-Ende (§4), höchstens drei Vorschläge je Runde, einzeln zur Entscheidung; was sich sonst im selben Sprint wiederholen würde, sofort (§2 *Entscheidungen gebündelt*).
3. **Richtige Adresse wählen (ein Fakt, eine Adresse):** Alltag der Leitung → hier; Zusammenspiel der Sessions → `/coordinate`; Pflichten jeder Unter-Session → `/unter-session`; Mechanik und Fallgeschichten → `docs/reference/sessions.md`; Ablauf einer Aufgabenart → deren Skill; gilt für jede Session → Root-`CLAUDE.md`; wiederkehrende Handarbeit → Skript; hartes Verbot → Hook, nur nach ausdrücklicher Owner-Freigabe.
4. **Umbauen statt anhängen:** Die Regel ersetzt, was ihr widerspricht. Anlass nur ohne Privates.
5. **Sichern:** auf das Ja des Owners committen, unabhängig von laufenden Paketen. Laufende Unter-Sessions bekommen die Regel per `SendMessage`.

## 4. Sprint-Ende: Checkliste, Übergabe zuletzt

Die Zeile `Sprint-Ende: <Get-Date>` im Stand beginnt die Checkliste. `.\scripts\dev\sprint_end_check.ps1` nennt je Schritt OK oder OFFEN mit Fund; der Hook sperrt Archivieren (7) bis 1–6, das Memory (8) bis 1–7 und jede Übergabe (Titel ohne `[Leitung]`, Abpinnen, Leeren, `register_sub_session.ps1 -Handover`) bis 1–8. Befehle und Grenzen → sessions.md *Sprint-Ende*.

1. **Nachschau** nach dem Tag in den Stand, danach im Tagebuch `Erledigt: Nachschau <Tag>` (sessions.md *Release-Ablauf* 10); live läuft der neueste Tag (*Release-Ablauf* 9, `live_update.ps1`).
2. **Sessions:** Unter- und Routine-Sessions (🔔) auf das Ja des Owners archivieren (weiterlaufende vorher `detach_session`), sonst im Stand `bleibt: <Grund>`.
3. **Worktrees** fertiger Sessions entfernen.
4. **Zweige** lokal und auf GitHub aufräumen (GitHub nur auf Owner-Wort), Reste als `Owner klärt: <Zweig>`.
5. **Container und Docker**, Befund-Eingang, Abmeldung (`-Clear -All`; einzelne Session: `-Clear -Id <local_…>`).
6. **Prozess-Session** (eigene Session, „fresh“): Brief mit den `Verbesserung`-Zeilen des Sprints, den Feedback-Memorys seit dem letzten Sprint-Ende und den Leitfragen aus §3.1; sie legt höchstens drei Vorschläge (§3.3) vor und baut die freigegebenen ein; Tagebuch `Erledigt: Prozess-Session <Sprint> <local_ID>`.
7. **Stand und Tagebuch archivieren**, frischen Stand beginnen (§5).
8. **Memory** so, dass eine neue Session ohne dieses Gespräch weitermacht.
9. **Übergabe:** erst jetzt; die neue Leitung startet der Owner (sessions.md).
## 5. Vorlagen: Stand und Tagebuch

Vorlage mit den Markern, die `sprint_end_check.ps1` liest, und die Tagebuch-Zeile → sessions.md *Stand-Datei*. Der Stand bleibt unter 15 KB (die Lage warnt darüber); er sagt, was jetzt gilt, nicht wie es dazu kam.
