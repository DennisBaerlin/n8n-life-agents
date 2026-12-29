---
title: "Tunnel einrichten (empfohlen)"
---

Mit der [Start-App](start-app.html) erreicht dein Handy die [Übersicht](uebersicht-app.html) am einfachsten über einen **Tunnel**. Dein Rechner baut dabei selbst eine verschlüsselte Verbindung nach außen zu einem Dienst namens **Tailscale** auf (genauer: Tailscale Funnel). Dein Handy öffnet eine öffentliche Adresse bei Tailscale, und Tailscale reicht die Anfrage durch diese Verbindung an deinen Rechner weiter. Der Chat braucht den Tunnel nicht: Seine Nachrichten holt der Bot selbst bei Telegram ab. An deiner FritzBox oder deinem Router änderst du nichts, und der Weg ist auch bei Anschlüssen ohne eigene IPv4-Adresse (DS-Lite) möglich.

{{< explain name="reach-tunnel" width="280" height="560" alt="Dein Handy lädt deine Übersicht über das Internet und einen Tunnel durch deinen Router von deinem Rechner zu Hause." >}}

**Du richtest einen eigenen Linux-Server ein?** Dann bietet dir der Fragebogen im Browser denselben Tunnel als ersten Weg an; der Ablauf steht unter [Installation → Weg 1: Tunnel](installation.html#tunnel), den Rest unter [Auf einem Linux-Server](linux.html). Kosten, der neutrale Name und die Grenzen unten gelten genauso.

## Was du brauchst

- Die [Start-App](start-app.html), die bis zur Frage „Wie soll dein Handy deine Übersicht erreichen?“ gekommen ist.
- Ein **Tailscale-Konto**. Tailscale hat keine eigenen Passwörter: Du meldest dich mit einem Konto an, das du schon hast, zum Beispiel bei Google, Microsoft oder Apple. Das legst du im nächsten Schritt an, falls du noch keins hast.

## Schritt für Schritt

1. **Tunnel wählen:** In der App bei der Frage „Wie soll dein Handy deine Übersicht erreichen?“ **Über einen sicheren Tunnel** wählen. Diese Wahl ist schon vorausgewählt.

   *Erwartet:* Die App fragt die restlichen Angaben ab. Auf der Übersicht steht, dass als Nächstes die Anmeldung bei Tailscale kommt.
2. **Anmelden:** Nach **Alles richtig, weiter zu Tailscale** zeigt die App „Melde dich bei Tailscale an“, noch vor der Installation. Klick auf **Tailscale-Anmeldung öffnen**; der Knopf öffnet die Anmeldeseite von Tailscale in einem neuen Fenster. Am Handy kannst du stattdessen den QR-Code scannen. Melde dich an oder leg dort ein Konto an. Der Link bleibt gültig, bis du ihn benutzt.

   *Erwartet:* Tailscale fragt, ob du das neue Gerät mit deinem Konto verbinden willst. Bestätige das.
3. **Empfang erlauben:** Die App zeigt „Erlaube deinem Rechner den Empfang“. Klick auf **Freigabe-Seite öffnen**. Für eine öffentliche Adresse verlangt Tailscale, dass in deinem Konto Zertifikate (HTTPS) und Funnel erlaubt sind ([Tailscale Funnel](https://tailscale.com/kb/1223/funnel)). Stimme auf dieser Seite zu. Dabei weist Tailscale darauf hin, dass Rechnernamen öffentlich sichtbar werden. Das ist normal; warum dich das nicht stört, steht [unten](#neutraler-name).
4. **Zurück zur App:** Die App gibt deinem Rechner bei Tailscale einen neutralen Namen. Seine öffentliche Adresse endet auf `.ts.net`. Danach installiert die App, gleich mit dieser Adresse. Antwortet Tailscale zwei Minuten lang nicht, zeigt die App **Erneut prüfen**; mit **Zurück** kommst du zur Übersicht und kannst den Weg ändern. Hat die App vorher gemessen, dass dein Anschluss für die FritzBox taugt, schlägt sie diesen Weg vor.

   *Erwartet:* Die App prüft, ob dein Bot Nachrichten empfängt, und zeigt dann den QR-Code. Bei einem neuen Konto kann es laut Tailscale bis zu 10 Minuten dauern, bis die Adresse im Internet bekannt ist; so lange lädt die Übersicht noch nicht.

Die Adresse brauchst du dir nicht zu merken.

## Ein neutraler Name {#neutraler-name}

Für die verschlüsselte Verbindung bekommt jede Adresse ein Zertifikat. Zertifikate werden in öffentliche Protokolle eingetragen, die jeder durchsuchen kann. Tailscale schreibt dazu selbst, dass Rechnernamen und der Name deines Tailscale-Netzes öffentlich werden ([Tailscale zu HTTPS](https://tailscale.com/kb/1153/enabling-https)).

Darum gibt die App deinem Rechner bei Tailscale einen neutralen Namen, in dem weder dein Name noch dein Wohnort steht. Den Namen deines Tailscale-Netzes (der zweite Teil der Adresse) vergibt Tailscale zufällig. Änderst du ihn in deinem Tailscale-Konto, wähl nichts Persönliches. Dasselbe gilt für den [FritzBox-Weg](fritzbox.html#start-app).

## Was der Tunnel kostet

- Das Paket **Personal** von Tailscale kostet nichts, für bis zu 6 Nutzer und beliebig viele Geräte ([Tailscale-Preise](https://tailscale.com/pricing)).
- Funnel, also die öffentliche Adresse, gibt es laut Tailscale in allen Paketen ([Tailscale Funnel](https://tailscale.com/kb/1223/funnel)).
- Tailscale begrenzt die Datenmenge über Funnel und nennt dafür keine Zahl.

Preise und Bedingungen legt Tailscale fest und kann sie ändern. Maßgeblich sind die verlinkten Seiten.

## Grenzen

- **Du brauchst ein Konto bei Tailscale**, und Tailscale sieht, dass Verbindungen zu deinem Rechner laufen.
- **Fällt Tailscale aus**, lädt die Übersicht so lange nicht; der Chat geht weiter.
- **Dein Rechner muss laufen**, sonst antwortet niemand (siehe [Dauerbetrieb](start-app.html#dauerbetrieb)).
- **Nur die Übersicht und die Wege für Bestätigungen sind von außen erreichbar.** Den Rest, etwa die Verwaltungsoberfläche, lässt der Türsteher der App nicht durch.

## Rückgängig machen

In der App **Deinstallieren** wählen (siehe [Entfernen](start-app.html#entfernen)). Danach in deinem Tailscale-Konto in der Geräteliste den Rechner entfernen. Dein Tailscale-Konto selbst bleibt, bis du es dort löschst.
