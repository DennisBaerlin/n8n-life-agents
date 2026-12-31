---
title: "Wenn ein Update fehlschlägt"
---

Tippst du in der Update-Karte im Chat auf **Jetzt aktualisieren**, zeigt eine Nachricht mit Ladebalken, wie weit das Update ist. Sie aktualisiert sich selbst; bei langen Schritten bleibt die Zahl eine Weile stehen. Sobald der Bot wieder antwortet, kommt eine kurze Ergebnis-Nachricht. Fällt Telegram während des Updates aus, läuft es trotzdem normal durch, und die Nachricht kommt später. Geht etwas schief, beantwortet seine Nachricht drei Fragen: Was ist passiert? Läuft mein System noch? Was kann ich tun? Diese Seite erklärt jeden Fall etwas ausführlicher. Die Nachricht verlinkt direkt auf den passenden Abschnitt.

Zwei Dinge gelten immer:

- **Vor jedem Update, das die Version wechselt, wird gesichert.** Die ganze Datenbank wird verschlüsselt auf dem Rechner abgelegt, auf dem dein Assistent läuft; die letzten zwei Sicherungen bleiben liegen. Suchen musst du sie nie: `lifeagents rollback` holt sich die passende selbst.
- **Das vollständige Protokoll** eines Updates aus dem Chat steht in einer Datei. Wo sie liegt (der „Pfad“), nennt die Nachricht. Zum Ansehen öffnest du auf dem Rechner, auf dem dein Assistent läuft, ein Fenster für Befehle (Mac: „Terminal“, Windows: „PowerShell“, Server: sein Terminal) und gibst dort `docker exec lifeagents-master cat <Pfad>` ein. Statt `<Pfad>` setzt du den Pfad aus der Nachricht ein.

## So gibst du einen Befehl ein {#befehle}

Die Befehle auf dieser Seite beginnen mit `lifeagents`. Wie du sie eingibst, hängt davon ab, wie du installiert hast:

- **Docker-Verbund (Linux-Server mit `setup.sh`, Start-App auf dem Mac oder Windows-PC):** Setze `docker exec -it lifeagents-master` davor, also zum Beispiel `docker exec -it lifeagents-master lifeagents doctor`. Auf dem Mac gibst du das im Terminal ein, unter Windows in der PowerShell. Heißt dein Projekt anders als `lifeagents`, steht der Name vor `-master`; die Update-Meldung im Terminal (`lifeagents doctor`) zeigt dir den Befehl fertig.
- **Klassische Installation auf dem Server:** Gib den Befehl direkt als root ein (meist mit `sudo` davor), zum Beispiel `sudo lifeagents doctor`.

## Nichts wurde geändert {#unchanged}

Das Update ist abgebrochen, **bevor** es etwas am System geändert hat. Dein System läuft unverändert auf der bisherigen Version. Die Nachricht nennt den Grund:

| Grund | Was du tun kannst |
|---|---|
| GitHub war nicht erreichbar | Internet-Verbindung des Servers prüfen, dann **Erneut versuchen** tippen. |
| Telegram war nicht erreichbar | Internet-Verbindung des Servers prüfen. Ist sie in Ordnung, hat vielleicht Telegram selbst eine Störung: später **Erneut versuchen** tippen. |
| GitHub hat zu viele Anfragen gemeldet | Etwa eine Stunde warten, dann **Erneut versuchen**. |
| Nicht genug Speicherplatz | Platz schaffen (`df -h` zeigt, wie voll der Server ist; alte Dateien in `/tmp` oder Container-Abbilder sind typische Platzfresser), dann **Erneut versuchen**. Das Update braucht mindestens 2 GB frei. |
| Diese Version gibt es bei GitHub nicht (mehr) | Kam die Version über die Karte im Chat, wurde sie zurückgezogen. Du musst nichts tun, für die nächste Version kommt eine neue Karte. Hast du sie selbst eingetippt, prüfe den Namen. |
| Das wäre eine ältere Version als die installierte | Ein Update spielt nie von selbst eine ältere Version ein. Brauchst du die ältere bewusst, geht das nur im Terminal mit `lifeagents update --version <Version> --allow-downgrade`. |
| Dieser Version fehlt ein Teil, den deine Installation mit Docker braucht | Meist ist deine Version zu alt für den direkten Weg, und der nötige [Zwischenschritt](#zwischenschritt) ging nicht von selbst. Steht unter „Technische Details“ ein Befehl, gib ihn von Hand ein. |
| Ein anderes Update läuft schon | Warten, bis es fertig ist, dann **Erneut versuchen**. |
| Die Datenbank war nicht erreichbar | `lifeagents doctor` zeigt, was mit der Datenbank los ist. |
| Die Sicherung ist fehlgeschlagen | Meist fehlt Speicherplatz. Platz schaffen (wie bei „Nicht genug Speicherplatz“), dann **Erneut versuchen**. Ohne Sicherung wird bewusst nicht aktualisiert. |

Nach zwei vergeblichen Wiederholungen bietet der Bot keinen Knopf mehr an. Versuche es dann später im Terminal mit `lifeagents update` (siehe [So gibst du einen Befehl ein](#befehle)).

### Erst ein Zwischenschritt {#zwischenschritt}

Von einer älteren Version geht es nicht direkt auf die neueste. **Den Zwischenschritt macht dein Assistent von selbst** und schreibt dir vorher eine Nachricht. Ist deine Version älter als v0.67.0, installiert er erst v0.67.0 und danach die neueste. Ist sie sogar älter als v0.66.0, sind es zwei Schritte: erst v0.66.1, dann v0.67.0, danach die neueste. Du startest das Update nur einmal, mit **Jetzt aktualisieren** im Chat oder mit dem Befehl im Textfenster. Es dauert länger als ein gewöhnliches Update, und der Bot antwortet zwischendurch zeitweise nicht. Lass den Rechner so lange an.

**Kommt dabei eine Nachricht, dass das Update auf die Zwischenversion nicht fertig geworden ist, musst du nichts tun,** auch wenn dort ein Befehl steht. Dein Assistent versucht es noch einmal. Klappt es auch dann nicht, schreibt er dir, dass das Update auf die neueste Version nicht geklappt hat, und sagt dir, wie es weitergeht. Hat diese Nachricht den Knopf **Erneut versuchen**, tippe zuerst darauf. Ist es eine **Sicherheitswarnung**, installiere nichts von Hand und lies [Sicherheitswarnung](#security).

**Von Hand** gehst du den Zwischenschritt nur, wenn eine Nachricht sagt, dass das Update auf die neueste Version nicht geklappt hat oder nicht direkt geht, und dabei einen Befehl mit `update --version` nennt. Vielleicht steht dort auch „Du musst jetzt nichts tun“. Dein Assistent läuft zwar weiter, neue Versionen bekommst du aber erst nach dem Zwischenschritt. Das Gleiche gilt, wenn du nach einem Tag noch gar nichts gehört hast.

1. Öffne auf dem Rechner, auf dem dein Assistent läuft, das Textfenster: mit der Start-App auf dem Mac das Programm „Terminal“, unter Windows die „PowerShell“, auf einem Linux-Server dessen Terminal. In der Start-App selbst und im Chat geht dieser Schritt nicht.
2. Gib den Befehl aus der Nachricht ein. Hast du keinen, sieh zuerst nach, welche Version du hast: `docker exec -it lifeagents-master lifeagents version`. Dann gib den passenden Befehl ein:
   - älter als v0.66.0: `docker exec -it lifeagents-master lifeagents update --version v0.66.1`
   - v0.66.0 oder v0.66.1: `docker exec -it lifeagents-master lifeagents update --version v0.67.0`
   - v0.67.0 oder neuer: Der Zwischenschritt ist schon fertig, weiter mit Schritt 4
3. Warte ein paar Minuten und gib dann `docker exec -it lifeagents-master lifeagents version` ein. Steht dort die Version aus dem Befehl, ist der Zwischenschritt fertig. Steht dort nach einer halben Stunde noch die alte Version, [melde das Problem](#melden).
4. Aktualisiere jetzt wie gewohnt: `docker exec -it lifeagents-master lifeagents update`. Hält das Update noch einmal an, wiederhole die Schritte mit dem Befehl aus der neuen Nachricht.

Solange der Zwischenschritt läuft oder noch aussteht, kann `lifeagents doctor` Rotes zeigen, obwohl der Bot läuft. Das ist in dieser Zeit normal. Prüfe erst wieder, wenn die neueste Version installiert ist.

## Sicherheitswarnung: nicht installiert {#security}

Das Update wurde **nicht** installiert, weil die heruntergeladene Datei keine gültige Unterschrift des Projekts trägt oder nicht zu ihrer Prüfsumme passt. Dein System läuft unverändert weiter. Steht in der Nachricht, dass ein früheres Update noch nicht fertig ist, läuft dein Assistent bis dahin vielleicht nicht vollständig.

**Bitte nichts weiter tun** und das Update auch nicht von Hand einspielen. Ein solcher Fall kann heißen, dass jemand eine veränderte Version untergeschoben hat. Melde es über den Knopf **Problem melden** (siehe [unten](#melden)). Der Bot bietet hier absichtlich keinen Wiederholen-Knopf an.

## Wartet auf eine Angabe {#held}

Die neue Version braucht eine Angabe, die noch fehlt, zum Beispiel einen neuen Pflicht-Schlüssel. Dieser Versuch hat an deinen Daten nichts geändert, dein System läuft weiter. Steht in der Nachricht, dass ein früheres Update noch nicht fertig ist, läuft dein Assistent bis dahin vielleicht nicht vollständig. So geht es weiter:

1. Gib `lifeagents update` ein (siehe [So gibst du einen Befehl ein](#befehle)).
2. Der Befehl fragt dich nach der fehlenden Angabe. Trag sie ein und wähle in der Übersicht **Stimmt so — Installation starten**. Erst dann wird das Update eingespielt.
3. Fragt der Befehl nichts, ist inzwischen eine noch neuere Version erschienen. Warte ein paar Minuten und gib ihn noch einmal ein.

Welche Angabe fehlt, steht in der Nachricht im Chat.

Bis das Update fertig ist, kannst du mit `lifeagents reconfigure core` keine Angaben ändern; der Befehl sagt dir das, bevor er etwas fragt. Willst du das Update doch nicht, bringt dich `lifeagents rollback` auf die vorherige Version. Deine Daten bleiben dabei, wie sie sind, außer ein früheres Update ist noch offen (siehe [Zurück zur vorherigen Version](#rollback)).

## Teilweise eingespielt {#partial}

Die neue Version läuft, aber ein Teil davon (zum Beispiel ein Paket wie Finanzen) ließ sich nicht einrichten. Dieser Teil funktioniert eventuell nicht.

1. **Erneut versuchen** tippen. Ein zweiter Lauf setzt dort an, wo es gehakt hat, und behebt kurze Netz- oder Zeitprobleme meistens.
2. Hilft das nicht: `lifeagents doctor` zeigt, was noch nicht stimmt (siehe [So gibst du einen Befehl ein](#befehle)).

Steht in der Nachricht, dass außerdem ein früheres Update noch nicht fertig ist, lies auch [Installiert, aber ein früheres Update ist noch offen](#done-open).

## Mittendrin abgebrochen {#midway}

Das Update hat schon angefangen, das System umzubauen, und ist dann in einem Schritt abgebrochen (zum Beispiel, weil ein Teil nach dem Update nicht wieder gestartet ist). Die Nachricht nennt den Schritt. Dein System läuft, aber vielleicht nicht vollständig.

Steht in der Nachricht, dass es die Version nicht mehr gibt, lässt sich dieses Update nicht fortsetzen. Schritt 1 gilt dann nicht: Warte auf eine neuere Version und installiere sie mit `lifeagents update`. Willst du nicht warten und nennt die Nachricht den Weg zurück, siehe [Zurück zur vorherigen Version](#rollback).

1. **Erneut versuchen** tippen. Das Update macht dort weiter, wo es stehen geblieben ist, und nutzt dieselbe Sicherung. Gibt es den Knopf nicht mehr, gib `lifeagents update` ein (siehe [So gibst du einen Befehl ein](#befehle)).
2. Klappt das nicht und nennt die Nachricht den Weg zurück, siehe [Zurück zur vorherigen Version](#rollback). Nennt sie ihn nicht, gibt es hier keinen sicheren Weg zurück. Gib `lifeagents rollback` dann nicht ein, sonst könntest du viel ältere Daten bekommen. Gib stattdessen `lifeagents doctor` ein: Es zeigt, was noch nicht läuft.

## Unterbrochen {#interrupted}

Das Update wurde mittendrin unterbrochen, zum Beispiel weil der Server neu gestartet ist. Der Bot merkt das beim nächsten Start und meldet sich. Weiter geht es wie bei [Mittendrin abgebrochen](#midway).

## Installiert, aber der Bot antwortet nicht {#done-not-ready}

Das Update ist eingespielt, aber der Bot meldet sich danach nicht richtig zurück. Oft braucht er nach dem Start noch ein, zwei Minuten. Schreib dem Bot nach kurzer Wartezeit etwas; antwortet er, ist alles gut.

Antwortet er auch dann nicht, hilft `lifeagents doctor` (siehe [So gibst du einen Befehl ein](#befehle)). Es zeigt, was noch nicht läuft. Bringt das keine Lösung, gehst du wie bei [Der Bot läuft nicht mehr](#bot-down) vor und kehrst notfalls [zur vorherigen Version zurück](#rollback).

## Installiert, aber ein früheres Update ist noch offen {#done-open}

Ein früheres Update ist mittendrin abgebrochen. Danach hast du eine andere, ältere Version installiert. Deine Daten sind aber schon zum Teil für die neuere Version umgebaut. Programm und Daten passen deshalb nicht ganz zusammen, und dein Assistent läuft vielleicht nicht vollständig. Die Sicherung von vor dem früheren Update bleibt liegen, bis das geklärt ist.

Steht in der Nachricht, dass der Bot noch nicht richtig antwortet, lies zuerst [Installiert, aber der Bot antwortet nicht](#done-not-ready).

1. Installiere die neuere der beiden Versionen aus der Nachricht oder eine noch neuere, sobald es sie gibt. Für eine noch neuere kommt eine Karte im Chat, außer du hast Update-Hinweise ausgeschaltet. Du kannst auch `lifeagents update` eingeben (siehe [So gibst du einen Befehl ein](#befehle)). Achtung, der Befehl fragt nicht erst: Er installiert sofort die neueste Version, die es gibt. Ist das noch die jetzige, spielt er sie nur noch einmal ein. Mit der neueren Version passt wieder alles zusammen.
2. Willst du nicht warten und nennt die Nachricht den Weg zurück, siehe [Zurück zur vorherigen Version](#rollback). Alles, was du seit der Sicherung gespeichert hast, geht dabei verloren, auch was nach der Installation der jetzigen Version dazukam. Nennt sie ihn nicht, gibt es hier keinen sicheren Weg zurück. Warte dann auf die neuere Version aus Schritt 1.

## Der Bot läuft nicht mehr {#bot-down}

Das Update ist abgebrochen, und der Bot selbst läuft gerade nicht richtig. Die Nachricht kommt trotzdem an, weil der Server sie direkt an Telegram schickt. Knöpfe im Chat würden aber niemanden erreichen. Deshalb geht es nur im Terminal weiter (siehe [So gibst du einen Befehl ein](#befehle)).

Steht in der Nachricht, dass es die Version nicht mehr gibt, lässt sich dieses Update nicht fortsetzen. Schritt 1 gilt dann nicht: Warte auf eine neuere Version und installiere sie mit `lifeagents update`. Willst du nicht warten und nennt die Nachricht den Weg zurück, siehe [Zurück zur vorherigen Version](#rollback).

1. `lifeagents update` ausführen. Das setzt das Update dort fort, wo es stehen geblieben ist.
2. Klappt das nicht und nennt die Nachricht den Weg zurück, siehe [Zurück zur vorherigen Version](#rollback). Nennt sie ihn nicht, gibt es hier keinen sicheren Weg zurück. Gib `lifeagents rollback` dann nicht ein, sonst könntest du viel ältere Daten bekommen. Gib stattdessen `lifeagents doctor` ein: Es zeigt, was noch nicht läuft.

## Der Bot meldet: Hintergrund steht {#hintergrund-steht}

Diese Meldung kommt nicht nach einem Update, sondern von selbst. Der Bot hat einen **Hintergrund-Teil**: Er nimmt Updates aus dem Chat entgegen, schaut nach neuen Versionen und macht die tägliche Sicherung. Dabei beobachtet er sich selbst und meldet sich, wenn einer dieser Teile zu lange nichts von sich hören lässt. Schreiben kannst du ihm in dieser Zeit meist trotzdem; es fehlen nur Updates aus dem Chat, Update-Hinweise und die frische Sicherung. Deine Daten sind nicht weg, aber die letzte Kopie wird älter.

| Der Bot meldet sich nach … | wenn |
|---|---|
| 15 Minuten | der Hintergrund-Teil, der Updates aus dem Chat entgegennimmt, nicht mehr arbeitet |
| 12 Stunden | er nicht nachsehen konnte, ob es eine neue Version gibt (meist ein Internet-Problem, das sich von selbst erledigt) |
| 26 Stunden | die tägliche Sicherung nicht angelaufen ist |
| 1 Stunde | er nicht weiß, welche Version er ist (dann bekommst du keine Update-Hinweise) |

Gezählt wird nur die Zeit, in der der Bot selbst zugeschaut hat. Gemeldet wird nur zwischen 10 und 20 Uhr (die Zeiten stellst du bei den [Erinnerungen](so-funktionierts.html) ein) und nur an dich als Besitzer. Bleibt das Problem, erinnert er nach einem Tag und danach einmal pro Woche. Sobald alles wieder läuft, schreibt er „Läuft wieder“.

**Was du tun kannst:**

- **Start-App (Mac oder Windows-PC):** Den Rechner neu starten und dich dort anmelden. Die Start-App bringt dann Docker und den Bot wieder hoch. Die App nur zu schließen und neu zu öffnen, reicht nicht.
- **Linux-Server mit `setup.sh` (Docker):** Auf dem Server `sudo systemctl restart lifeagents-stack.service` ausführen. Läuft dort kein systemd, startest du den Verbund mit `lifeagents boot-start`.
- **Klassische Installation auf dem Server:** `lifeagents doctor` ausführen. Es zeigt, was fehlt. Dahinter stecken drei Zeitgeber (Timer): `lifeagents-update-run`, `lifeagents-update-check` und `lifeagents-backup`.
- **Der Bot weiß seine Version nicht:** Einmal `lifeagents update` von Hand ausführen.

**Eine Grenze:** Ist der Rechner aus, oder stehen auf ihm das Programm des Assistenten oder die Datenbank still, kann der Bot das hier nicht melden. Nachrichten an ihn hebt Telegram bis zu 24 Stunden auf; die holt er nach, sobald er wieder läuft. War er etwa einen Tag oder länger weg, sagt er dir das einmal. Schick Wichtiges, das älter ist, dann noch einmal.

## Der Bot meldet: Ein wichtiger Teil ist ausgefallen {#teil-ausgefallen}

Der Teil, der dir antwortet und dich an Termine erinnert, reagiert seit mindestens 10 Minuten nicht. Bis er wieder läuft, bekommst du vielleicht keine Antwort. Deine Daten sind nicht weg.

1. Starte den Rechner, auf dem der Bot läuft, einmal ganz neu. Auf einem Mac oder Windows-PC mit der Start-App meldest du dich danach an, erst dann startet der Bot.
2. Warte ein paar Minuten und schreib dem Bot. Antwortet er, ist alles in Ordnung. Was du ihm in der Zwischenzeit geschrieben hast, holt er bis zu 24 Stunden lang selbst nach. Kommt zu etwas Wichtigem keine Antwort, schick es noch einmal.
3. Antwortet er weiter nicht, gib `lifeagents doctor` ein (siehe [So gibst du einen Befehl ein](#befehle)). Es zeigt, was noch nicht läuft.

Die Meldung kommt je Ausfall nur einmal und nur an dich als Besitzer. Ein „Läuft wieder“ schickt der Bot hier nicht. Normalerweise meldet er sich nur in der Zeit für [Erinnerungen](so-funktionierts.html); steht auch die Datenbank still, kommt die Meldung zu jeder Uhrzeit.

## Der Bot meldet: Die Übersicht lässt sich nicht öffnen {#uebersicht-ausgefallen}

Der Chat und die Erinnerungen laufen, aber die [Übersicht](uebersicht-app.html) lädt seit mindestens 10 Minuten nicht. Deine Daten sind nicht weg.

1. Starte den Rechner, auf dem der Bot läuft, einmal ganz neu. Auf einem Mac oder Windows-PC mit der Start-App meldest du dich danach an, erst dann startet der Bot.
2. Warte ein paar Minuten und öffne die Übersicht im Chat.
3. Lädt sie weiter nicht, gib `lifeagents doctor` ein (siehe [So gibst du einen Befehl ein](#befehle)). In der Zeile mit „Übersicht“ steht, was fehlt und was hilft.

Die Meldung kommt je Ausfall nur einmal, nur an dich als Besitzer und nur in der Zeit für [Erinnerungen](so-funktionierts.html). Ein „Läuft wieder“ schickt der Bot hier nicht.

Der Bot prüft das nur auf deinem eigenen Rechner. Lädt die Übersicht nur unterwegs nicht, kommt keine Meldung: Dann liegt es am Weg von außen. Auch das zeigt `lifeagents doctor`.

## Zurück zur vorherigen Version {#rollback}

Gib diesen Befehl ein (siehe [So gibst du einen Befehl ein](#befehle)):

```bash
lifeagents rollback
```

Der Befehl zeigt dir zuerst, auf welche Version er zurückgeht und von wann die Sicherung ist, und fragt dann nach. **Alles, was seit dieser Sicherung gespeichert wurde, geht verloren** (meist sind das nur die wenigen Minuten des Updates). Hast du ein gescheitertes Update mehrmals versucht, stammt die Sicherung von **vor dem ersten Versuch**: Auch was du seitdem gespeichert hast, ist dann weg. Dasselbe gilt, wenn [ein früheres Update noch offen](#done-open) ist: Dann stammt die Sicherung von vor diesem früheren Update, und eine ältere Version ist hier richtig.

Ist kein früheres Update offen, und der Befehl nennt trotzdem eine ältere Version als die, die du vor dem Update hattest? Dann brich ab: Die Sicherung gehört zu einem älteren Update, und du würdest zu viel verlieren. Setze das Update stattdessen mit `lifeagents update` fort.

Hat das letzte Update an deinen Daten noch gar nichts geändert, weil es auf eine Angabe wartet, geht nur das Programm zurück. Der Befehl sagt dann ausdrücklich: „Deine Daten bleiben, wie sie sind.“

Sagst du Ja, baut er deine Daten zuerst neben den jetzigen auf. Dein Assistent läuft so lange weiter und pausiert erst, wenn getauscht und danach die vorherige Version eingespielt wird. Am Ende meldet sich der Bot im Chat. Vorübergehend braucht der Rechner dafür noch einmal so viel freien Speicher, wie deine Daten belegen, dazu bis zu 1 GB. Reicht er nicht, hält der Befehl vorher an und ändert nichts.

Ist das Programm der vorherigen Version nicht mehr da, hält der Befehl an und ändert nichts. Setze das Update dann mit `lifeagents update` fort.

**Wird der Rückweg unterbrochen**, zum Beispiel durch einen Stromausfall, geht nichts verloren. Dein Assistent räumt in den nächsten Minuten selbst auf, startet wieder und schreibt dir, wie weit er kam. Meist genügt es, `lifeagents rollback` noch einmal einzugeben. Trag bis dahin nichts Neues ein, es ginge dabei verloren. Nennt die Nachricht stattdessen `lifeagents reconfigure core`, gib das ein und wähle „Unverändert neu anwenden“: Deine Daten bleiben dabei, wie sie sind.

Bis der Rückweg geklappt hat, bleiben deine Daten von vorher aufgehoben. Hat alles geklappt, werden sie gelöscht: Was nach der Sicherung dazukam, ist dann endgültig weg.

## Problem melden {#melden}

Den Knopf **Problem melden** gibt es nur bei der Sicherheitswarnung. Er öffnet auf GitHub das private Meldeformular des Projekts, dafür brauchst du ein GitHub-Konto. Schreib hinein, von welcher auf welche Version du wolltest und was die Nachricht sagt. Willst du das Protokoll anhängen, lies es vorher selbst durch: Es kann deine Internet-Adresse, Namen oder IP-Adressen enthalten.
