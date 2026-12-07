---
title: "FritzBox einrichten"
---

Diese Seite führt dich Schritt für Schritt durch die FritzBox, damit dein Assistent von außen erreichbar ist: für Telegram **und** für Handy und Laptop (zum Beispiel die [Übersicht](uebersicht-app.html)). Du brauchst dafür kein Technikwissen. Die Menünamen stehen hier genau so, wie die FritzBox sie zeigt (gemessen mit FRITZ!OS 8.25; ältere Versionen können leicht abweichen).

Es gibt **einen** richtigen Weg: eine **MyFRITZ!-Freigabe** für den Rechner, auf dem dein Assistent läuft. Eine normale „Portfreigabe" reicht nicht, warum, steht [weiter unten](#warum-nicht-die-adresse-der-fritzbox).

**Du nutzt die [Start-App](start-app.html) auf einem Mac oder PC?** Dann läuft dein Assistent auf diesem Rechner, und für dich gilt der eigene Abschnitt [Mit der Start-App](#start-app). Er beginnt mit zwei Prüfungen, ob der FritzBox-Weg bei dir überhaupt geht. Die folgenden Abschnitte bis dahin sind für einen eigenen Server.

## Vorher wissen

- **Welcher Rechner ist gemeint?** Der Rechner, auf dem dein Assistent läuft. Läuft er in einer virtuellen Maschine (ein Rechner im Rechner), zählt diese als eigener Rechner, so wie die FritzBox sie in der Geräteliste zeigt. Auf diesem Rechner läuft auch der Türsteher (Reverse Proxy), der Anfragen aus dem Internet annimmt. Die Einrichtung bringt ihn selbst mit, einen eigenen brauchst du nicht. Im Folgenden heißt dieser Rechner deshalb „Proxy-Rechner".
- **Feste Adresse im Heimnetz:** Der Proxy-Rechner sollte immer dieselbe IPv4-Adresse bekommen. In der FritzBox: *Heimnetz → Netzwerk → Stift beim Gerät → „Diesem Netzwerkgerät immer die gleiche IPv4-Adresse zuweisen"*.
- **Anschluss ohne eigene IPv4 (DS-Lite):** Manche Kabel- und Glasfaser-Anschlüsse haben keine eigene öffentliche IPv4-Adresse (Fachwort „DS-Lite"). Telegram erreicht deinen Assistenten dann über die FritzBox gar nicht. Frag in diesem Fall deinen Anbieter nach einer eigenen IPv4-Adresse. Ob es dich betrifft, zeigt die FritzBox unter *Internet → Online-Monitor* („DS-Lite" steht dann dort).
- **Nichts zuerst löschen.** Hast du schon Freigaben für den Proxy-Rechner (zum Beispiel für Home Assistant), lösche sie **nicht** vorab. Sonst sind Chat und andere Dienste offline, bis die neue Freigabe steht. Die Reihenfolge unten hält die Lücke bei wenigen Sekunden.

## Schritt für Schritt

1. **MyFRITZ! einschalten:** *Internet → MyFRITZ!-Konto*. Ist dort schon ein Konto angemeldet, ist nichts zu tun. Sonst die Anmeldung durchklicken, wie die FritzBox sie vorschlägt.
2. **Zu den Freigaben:** *Internet → Freigaben → Reiter „Portfreigaben"*.
3. **Den Proxy-Rechner öffnen:**
   - Steht er schon in der Liste: rechts in seiner Zeile auf den **Stift** klicken. Achtung, die Seite „Gerät für Freigaben hinzufügen" sieht fast genauso aus, ist aber für einen **neuen** Rechner gedacht. Steht dein Rechner schon in der Liste, ist sie die falsche Seite.
   - Steht er noch nicht in der Liste: „Gerät für Freigaben hinzufügen" und den Proxy-Rechner auswählen.
   - Der Stift an einer **einzelnen bestehenden Freigabe** hilft hier nicht: Dort fehlt die MyFRITZ!-Wahl. Du brauchst den Stift beim **Gerät**.
4. **Neue Freigabe anlegen:** unten „**Neue Freigabe**" klicken. Ganz oben im Fenster „**MyFRITZ!-Freigabe**" wählen, **nicht** „Portfreigabe".
5. **Anwendung „HTTP-Server"** (Port 80) auswählen, Haken bei „**Freigabe aktivieren**" setzen, „OK". Port 80 braucht der Türsteher, um sein Sicherheits-Zertifikat zu holen. Alles andere, was dort ankommt, leitet er nur auf die verschlüsselte Seite (HTTPS) um.
   - Meldet die FritzBox „Freigabe existiert bereits", gibt es auf diesem Rechner noch eine alte Portfreigabe für Port 80. Für denselben Port erlaubt die FritzBox nicht beides. Lösche die alte (Mülleimer in ihrer Zeile) und lege die MyFRITZ!-Freigabe sofort an. Über Port 80 läuft nur die Zertifikats-Erneuerung, die kurze Lücke schadet nicht.
6. **Noch einmal „Neue Freigabe" → „MyFRITZ!-Freigabe" → Anwendung „HTTPS-Server"** (Port 443), „Freigabe aktivieren" angehakt, „OK".
   - Meldet die FritzBox „Freigabe existiert bereits", gibt es noch eine alte Portfreigabe für Port 443. Erst **jetzt** löschst du sie und legst die MyFRITZ!-Freigabe **sofort** danach an. Dazwischen ist alles hinter dem Türsteher kurz offline, Telegram liefert verpasste Nachrichten danach nach. Weil der Rechner aus Schritt 5 schon seinen eigenen Namen hat, musst du nicht zusätzlich warten.
7. **Die drei IPv6-Haken nicht anhaken:** Auf der Geräteseite stehen oberhalb der Freigaben unter „**IPv6-Einstellungen**“ Haken für **PING6**, für **delegierte Präfixe** und für **Exposed Host**. Alle drei bleiben leer. Sie öffnen mehr als nötig, Exposed Host sogar alle Ports des Rechners.
8. **Speichern:** auf der Geräteseite unten „**Übernehmen**". Die FritzBox fragt eventuell eine Bestätigung am Gerät oder per Telefon ab.
9. **Den neuen Namen ablesen:** Er steht in der Freigabe im Feld „**MyFRITZ!-Adresse**" und in der Liste beim Proxy-Rechner, zum Beispiel `meinproxy.deine-domain.myfritz.net`. Das ist deine **Internet-Adresse** für den Assistenten. Sie hat vorne den Namen des Rechners, die Adresse der FritzBox selbst (`deine-domain.myfritz.net`) hat ihn nicht.
10. **Eine Minute warten.** Den IPv6-Teil des Namens trägt MyFRITZ! etwa eine Minute später nach. Prüfst du sofort, kann die IPv6-Prüfung noch fehlschlagen.
11. **Den Namen eintragen:** Bei einer neuen Installation gibst du den Namen im Fragebogen ein, den die Einrichtung im Browser zeigt (siehe [Neu installieren](#neu-installieren)). Läuft dein Assistent schon, steht der Weg unter [Schon installiert?](#schon-installiert-so-stellst-du-um). Das Zertifikat für den Namen holt der Türsteher selbst, am Türsteher musst du nichts einstellen.

## Neu installieren

Wähl im Fragebogen bei der Frage „Wie soll Telegram deinen Rechner erreichen?“ **Über meine FritzBox**. Er prüft dann zuerst selbst, ob dein Anschluss eine eigene IPv4-Adresse hat (bei DS-Lite bietet er den [Tunnel](tunnel.html) an), zeigt dir die Schritte oben in Kurzform und fragt nach der MyFRITZ!-Adresse. Die Endung (`deine-domain.myfritz.net`) liest er aus deiner FritzBox, du tippst nur noch den vorderen Teil aus Schritt 9 ein (im Beispiel `meinproxy`). Übernommen wird die Adresse, sobald sie auf deinen Anschluss zeigt; ist sie noch nicht eingetragen, wartest du die Minute aus Schritt 10 und wählst „Erneut prüfen“.

## Schon installiert? So stellst du um

1. Die Schritte oben durchgehen, bis du den neuen Namen hast (Schritt 1 bis 10).
2. Auf dem Server `sudo lifeagents reconfigure core` ausführen, „Angaben ändern …" wählen, dann „**Internet-Adresse**", den neuen Namen eintragen und „**Fertig — speichern und anwenden**". Die anderen Angaben fragt der Befehl dabei nicht ab. Vom Tunnel auf die FritzBox wechseln kannst du hier nicht: Den Weg legt der Fragebogen bei der Einrichtung fest.
3. Der Befehl richtet alles neu ein. Der Chat und der Knopf „📊 Übersicht" ziehen automatisch mit um. Am Ende prüft er, ob Handy und Laptop unter dem neuen Namen ankommen (siehe unten).

## So sieht es richtig aus

- In der FritzBox stehen beim Proxy-Rechner zwei **MyFRITZ!-Freigaben**: „HTTP-Server" (Port 80) und „HTTPS-Server" (Port 443). Darüber steht sein eigener Name `<gerät>.<kennung>.myfritz.net`.
- Eine alte „Portfreigabe" für Port 443 auf diesen Rechner gibt es nicht mehr.
- Im Terminal zeigt `sudo lifeagents reconfigure core` am Ende „**Erreichbarkeit für Handy und Laptop prüfen ✓ (IPv4 + IPv6)**". Der Fragebogen im Browser zeigt diese Zeile nicht.
- Der Befehl `lifeagents doctor`, auf dem Server eingegeben, meldet „**Übersicht (Mini-App) lädt über … (IPv4 + IPv6)**".
- Die Übersicht öffnet sich auf dem Handy im WLAN **und** unterwegs (mobile Daten), immer dieselbe Seite, nie eine FritzBox-Seite.

## Was der Installer prüft

Im Terminal (dem Textfenster, in dem du auf dem Server Befehle eingibst), zum Beispiel nach `sudo lifeagents reconfigure core` oder bei einem Update, schaut der Installer, ob auch Handy und Laptop bei deinem Server ankommen. Der Fragebogen im Browser zeigt diese Prüfung nicht. Je Punkt steht ein Zeichen:

| Zeichen | Bedeutung |
|---|---|
| ✓ | in Ordnung |
| ✗ | hier ist etwas zu tun, darunter steht genau ein Handgriff |
| – | von diesem Server aus nicht prüfbar, kein Fehler |

Geprüft wird:

1. **IPv4:** Antwortet unter deinem Namen der Türsteher auf deinem Server? Klappt das vom Server aus nicht, obwohl Telegram ankommt, leitet dein Router Anfragen aus dem Heimnetz nicht an die eigene Adresse zurück. Das ist harmlos und erscheint als „–".
2. **IPv6:** Landet IPv6 beim Türsteher auf deinem Server? Hat der Name gar keinen IPv6-Eintrag, ist das auch in Ordnung, dann nehmen alle Geräte IPv4. Antwortet über IPv6 die FritzBox, zeigt der Installer den Handgriff „MyFRITZ!-Freigabe" von dieser Seite.
3. **Zertifikat:** Passt das HTTPS-Zertifikat zum Namen?

Bei einem ✗ wählst du „**Erneut prüfen**", sobald du die Einstellung geändert hast, oder „**Später**". Die Installation hält dafür nie an, der Chat funktioniert ohnehin. Bei einem normalen Update zeigt der Installer nur den Befund, ohne Rückfrage. `lifeagents doctor` prüft dasselbe jederzeit.

## Warum nicht die Adresse der FritzBox?

Die MyFRITZ!-Adresse der FritzBox (`deine-domain.myfritz.net`) zeigt über IPv6 auf die **FritzBox selbst**. Telegram stellt Nachrichten nur über IPv4 zu, dort fällt das nie auf. Handy und Laptop nehmen aber oft IPv6. Dann erscheint zufällig eine FritzBox-Seite statt deines Servers: im Heimnetz „Die angegebene URL ist nicht verfügbar", unterwegs die Anmeldung zum Fernzugang der FritzBox. Auch die Zertifikats-Erneuerung kann daran scheitern, denn Let's Encrypt fragt zuerst über IPv6 an ([Let's Encrypt zu IPv6](https://letsencrypt.org/docs/ipv6-support/)).

Erst die **MyFRITZ!-Freigabe** legt für den Proxy-Rechner einen eigenen Namen an, der über IPv4 auf deinen Anschluss und über IPv6 direkt auf den Proxy-Rechner zeigt. Eine normale Portfreigabe öffnet zwar Ports, legt aber keinen solchen Namen an. Eine andere Port-Nummer für den Fernzugang der FritzBox hilft auch nicht: Im Heimnetz antwortet die Box auf ihrer eigenen Adresse immer selbst. Dein Fernzugang zur FritzBox bleibt mit dem neuen Weg, wie er ist.

## Mit der Start-App (Mac oder PC) {#start-app}

Dieser Abschnitt ist für dich, wenn du den Assistenten mit der [Start-App](start-app.html) auf einem Mac oder PC betreibst und in der App bei der Frage „Wie soll Telegram deinen Rechner erreichen?“ **Über meine FritzBox** wählst. Die App führt dich mit dem Link „Ausführliche Anleitung öffnen“ hierher. Der Rechner mit der App ist dann zugleich der Rechner, für den du die Freigaben anlegst: Die App bringt ihren Türsteher (Reverse Proxy) selbst mit und holt auch das Zertifikat selbst. Du richtest nur die FritzBox ein. Im Folgenden steht „Mac“; für einen Windows-PC gilt dasselbe.

{{< explain name="reach-fritzbox" width="280" height="560" alt="Deine Nachricht geht vom Handy über Telegram und eine Freigabe in deiner FritzBox zu deinem Rechner zu Hause." >}}

**Die Regel für diesen Weg: Du löschst nichts.** Ist in der FritzBox schon etwas für Port 80 oder 443 eingerichtet, gehört das zu einem anderen Gerät oder Programm, zum Beispiel Home Assistant. Löschst du es, ist dieses offline. Nimm in diesem Fall den [Tunnel](tunnel.html), er braucht keine Freigabe.

### Zuerst prüfen: Geht der FritzBox-Weg bei dir?

{{< schema name="fritzbox-entscheidung" caption="Eigene Schema-Zeichnung: Steht im Online-Monitor „DS-Lite“, nimm den Tunnel. Sind Port 80 oder 443 schon vergeben, nimm ebenfalls den Tunnel. Nur wenn beides nein ist, richtest du die FritzBox-Freigaben ein." >}}

Öffne die Oberfläche deiner FritzBox im Browser (meist `http://fritz.box`) und melde dich an.

1. **Hat dein Anschluss eine eigene IPv4-Adresse?** *Internet → Online-Monitor*.

   *Erwartet:* Bei IPv4 steht eine Adresse, und nirgends steht „DS-Lite“.
   - Steht dort „DS-Lite“, erreicht Telegram deinen Mac über die FritzBox nicht, denn Telegram stellt nur über IPv4 zu. Nimm den [Tunnel](tunnel.html). Die App fragt dasselbe („Steht in deiner FritzBox „DS-Lite“?“); bei **Ja** nimmt sie den Tunnel.
   - Dasselbe gilt, wenn die IPv4-Adresse mit `100.` beginnt und die zweite Zahl zwischen 64 und 127 liegt: Dann teilst du dir die Adresse mit anderen Kunden deines Anbieters.
2. **Sind Port 80 und 443 noch frei?** *Internet → Freigaben → Reiter „Portfreigaben“*.

   *Erwartet:* Bei keinem Gerät in der Liste steht eine Freigabe „HTTP-Server“, „HTTPS-Server“, Port 80 oder Port 443.
   - Steht dort schon eine, ist der Port vergeben. **Nicht löschen**, nimm den [Tunnel](tunnel.html).
   - Auch auf dem Mac selbst müssen die beiden Ports frei sein. Das prüft die App. Sind sie dort belegt, zeigt sie „Der FritzBox-Weg ist auf diesem Rechner schon belegt“; klick dann auf **Den Tunnel nehmen**.

### Einrichten

1. **Den Mac im Heimnetz festmachen:** *Heimnetz → Netzwerk → Stift beim Mac*. Deinen Mac erkennst du am Namen, den er unter *Systemeinstellungen → Allgemein → Info* zeigt.
   - Trag bei „**Name**“ einen neutralen Namen ein, zum Beispiel `heimserver`. Er wird Teil der Internet-Adresse, und die ist öffentlich sichtbar (warum, steht beim [Tunnel](tunnel.html#neutraler-name)). Ein Name wie „MacBook von …“ verrät sonst deinen Vornamen.
   - Setz den Haken bei „**Diesem Netzwerkgerät immer die gleiche IPv4-Adresse zuweisen**“ und klick „**Übernehmen**“.
   - *Erwartet:* In der Liste steht der Mac unter dem neuen Namen, mit derselben Adresse wie vorher.
   - Am zuverlässigsten hängt der Mac per **Netzwerkkabel** an der FritzBox. Im WLAN wechselt ein Mac sonst unter Umständen seine Geräte-Kennung und erscheint der FritzBox als neues Gerät. **Wird geprüft:** welche WLAN-Einstellung des Macs das verhindert.
2. **MyFRITZ! einschalten:** *Internet → MyFRITZ!-Konto*. Ist dort schon ein Konto angemeldet, ist nichts zu tun. Sonst die Anmeldung durchklicken, wie die FritzBox sie vorschlägt.

   *Erwartet:* Die Seite zeigt ein angemeldetes MyFRITZ!-Konto.
3. **Den Mac für Freigaben öffnen:** *Internet → Freigaben → Reiter „Portfreigaben“*. Unten „**Gerät für Freigaben hinzufügen**“ klicken und den Mac auswählen. Steht der Mac schon in der Liste, klick stattdessen rechts in seiner Zeile auf den **Stift**.

   *Erwartet:* Eine Seite mit dem Namen des Macs oben und dem Knopf „Neue Freigabe“ unten.
4. **Freigabe für Port 80:** „**Neue Freigabe**“ klicken, ganz oben „**MyFRITZ!-Freigabe**“ wählen (**nicht** „Portfreigabe“), als Anwendung „**HTTP-Server**“, Haken bei „**Freigabe aktivieren**“, „**OK**“. Über Port 80 holt die App ihr Zertifikat.

   *Erwartet:* Die Freigabe „HTTP-Server“ steht in der Liste des Macs.
   - Meldet die FritzBox, dass die Freigabe schon existiert oder der Port vergeben ist: „Abbrechen“, nichts löschen, und den [Tunnel](tunnel.html) nehmen.
5. **Freigabe für Port 443:** noch einmal „**Neue Freigabe**“ → „**MyFRITZ!-Freigabe**“ → Anwendung „**HTTPS-Server**“, „**Freigabe aktivieren**“ angehakt, „**OK**“. Über Port 443 kommen die Nachrichten von Telegram.

   *Erwartet:* Jetzt stehen „HTTP-Server“ und „HTTPS-Server“ in der Liste. Bei einer Meldung wie in Schritt 4 gilt dasselbe: abbrechen, Tunnel.
6. **Die drei IPv6-Haken leer lassen und speichern:** Unter „**IPv6-Einstellungen**“ bleiben **PING6**, **delegierte Präfixe** und **Exposed Host** ohne Haken. Dann unten „**Übernehmen**“. Die FritzBox fragt eventuell eine Bestätigung am Gerät oder per Telefon ab.

   *Erwartet:* In der Liste der Portfreigaben steht der Mac mit zwei MyFRITZ!-Freigaben.
7. **Die Adresse ablesen und in die App einfügen:** Die Adresse steht in der Freigabe im Feld „**MyFRITZ!-Adresse**“, zum Beispiel `heimserver.deine-domain.myfritz.net`. Vorne steht der Name aus Schritt 1. Warte eine Minute, denn den IPv6-Teil trägt MyFRITZ! etwas später nach. Dann in der App auf **Ich habe die Freigaben angelegt** klicken und die Adresse auf der Seite „Füge die MyFRITZ!-Adresse deines Rechners ein“ einfügen.

   *Erwartet:* Die App nimmt die Adresse an und zeigt sie in der Übersicht als „MyFRITZ!-Adresse“. Am Türsteher musst du auf diesem Weg nichts einstellen.

Zeigt die App beim Einrichten einen Hinweis, dass eine Freigabe bereits existiert, gilt die Regel oben: nichts löschen, den Tunnel nehmen.

### Prüfen, ob es klappt

- Vor der Installation prüft die App die Erreichbarkeit noch nicht. Erst nach der Installation, im Schritt „Verbinden“, schaut sie, ob Telegram deinen Mac erreicht. Kommt Telegram nicht durch, geh die Schritte oben noch einmal durch und klick dann auf **Noch einmal prüfen**.
- Nach dem Verbinden mit Telegram: Schalt am Handy das WLAN aus und schreib dem Bot über mobile Daten. Er antwortet. Auch die [Übersicht](uebersicht-app.html) öffnet sich dann im WLAN und unterwegs, nie eine FritzBox-Seite.

### Rückgängig machen

1. *Internet → Freigaben → Reiter „Portfreigaben“ → Stift beim Mac*.
2. Bei den beiden Freigaben „**HTTP-Server**“ und „**HTTPS-Server**“, die du in Schritt 4 und 5 angelegt hast, auf den **Mülleimer** klicken. Andere Freigaben nicht anfassen. Dann „**Übernehmen**“.
3. *Erwartet:* Beim Mac stehen keine Freigaben mehr. Die feste Adresse und der Name aus Schritt 1 schaden nicht und dürfen bleiben.
4. Ab jetzt erreicht Telegram deinen Bot nicht mehr über die FritzBox. Brauchst du den Bot nicht mehr, entferne die App über **Deinstallieren** (siehe [Start-App → Entfernen](start-app.html#entfernen)). Nach der Installation auf den Tunnel umzustellen, bietet die App noch nicht an.

## Andere Router

Für jeden anderen Router gilt dieselbe Regel, nur mit anderen Menüs:

- Der Name zeigt über IPv4 (A-Eintrag) auf deinen Anschluss, und Port 443 (und 80) ist auf den Proxy-Rechner weitergeleitet.
- Hat der Name einen IPv6-Eintrag (AAAA), muss er auf den **Proxy-Rechner** zeigen, und die IPv6-Firewall des Routers muss Port 443 (und 80) zu ihm durchlassen. Sonst den IPv6-Eintrag beim DynDNS-Dienst **weglassen**.
- Ob es passt, zeigt der Befehl `lifeagents doctor` auf dem Server.
