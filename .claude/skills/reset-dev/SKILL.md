---
name: reset-dev
description: STILLGELEGT (das Skript bricht sofort ab). Machte die Dev-Instanz (realer LXC im LAN) clean und legte den lokalen Repo-Stand als frischen Install-Baum bereit. Auf Owner-Aufforderung („mach wieder clean“, „neu bereitlegen“, /reset-dev) stattdessen den Install-Test im Test-Verbund anbieten.
---

# Dev-Instanz zuruecksetzen (`/reset-dev`)

> **Stillgelegt.** `scripts/reset_dev_instance.ps1` bricht sofort mit `throw` ab: der Ablauf unten setzt den klassischen
> Installer voraus, den es nicht mehr gibt. Ob die Dev-Instanz als Docker-Verbund wiederkommt, ist offen (Owner-Entscheid).
> Bis dahin den Install-Test im Test-Verbund fahren: `.\scripts\dev\bootstrap_test_stack.ps1 -Down`, danach ohne Schalter
> (kalte Installation, eigene Container-Namen/Ports). Der Ablauf unten bleibt als Vorlage stehen, nicht ausfuehren.

Iterations-Schleife fuer den hands-on Install-Test des Owners: Owner meldet eine Auffaelligkeit im
Installations-/CLI-Ablauf → Code aendern → **`/reset-dev`** → Owner installiert erneut interaktiv.
Der Owner faehrt die Installation selbst (TTY-Dialog, Prompts, gum-Menues) — Claude startet sie nie.

## Ablauf

1. **Vorbedingung pruefen:** wurden Build-Defs (`packages/*/build/**`) geaendert → vorher
   `.\scripts\build\build.ps1` (sonst sind die getrackten Workflow-JSONs veraltet). Sonst nicht bauen: ohne Def-Aenderung
   aendert ein Build nichts (deterministische IDs), er ist nur unnoetig.
2. **Ausfuehren** (PowerShell-Tool, ein Aufruf): `.\scripts\reset_dev_instance.ps1`
   (`-Verbose` = volles Abbau-Log). Zerstoert die Instanz-Daten bewusst (Owner-Entscheid: kein Backup) —
   deshalb nur im Owner-Fenster (Root-`CLAUDE.md` *Scripts*); sonst den Owner um das Fenster bitten und erneut starten.
   `-KeepInstance` (nichts wird abgebaut) ist vom Fenster ausgenommen.
   **Ziel-Sperre:** Das Skript bricht ohne Schreiben ab, wenn auf dem Ziel die Merkdatei `/etc/lifeagents-dev-instance` fehlt
   (oder `DEV_INSTANCE_HOST` = `LIVE_INSTANCE_HOST`). Die Datei legt nur der Owner von Hand an (Befehl in der Abbruch-Meldung und in
   `docs/reference/scripts.md` *Entwickler-Instanz vs. Produktiv-System*); Claude legt sie nie an und umgeht die Sperre nie.
   **Update-Pfad testen** (z. B. „die bestehende Instanz soll das neu fragen"): `-KeepInstance` legt denselben Stand
   bereit, baut aber NICHTS ab (kein Abbau, kein Rest-Check) — `install-dev.sh` laeuft dann als Bestands-Lauf.
3. **Auswerten:**
   - **OK** → dem Owner knapp melden: Stand (`dev-<sha>[-dirty]`), was sich seit dem letzten Durchlauf
     geaendert hat (1–3 Saetze, Owner-Sprache), und den Startbefehl im Container:
     `bash /root/lifeagents-dev/install-dev.sh` (Default `--profile release`, wie `install.sh`).
   - **FEHLER** → Ursache suchen, nicht raten: die `[x]`/`[!]`-Zeilen der Ausgabe lesen; bei Abbau-Fehlern
     read-only per SSH `/root/lifeagents-dev/uninstall.log` ansehen (Ziel/Key aus `.env` `DEV_INSTANCE_*`, nie `LIVE_INSTANCE_*`).
     Exit-Codes: 10 = Upload korrupt · 11 = Shell-Syntaxfehler im Baum · 12 = Abbau gescheitert ·
     13 = Reste nach dem Abbau. Fix im Repo → erneut `/reset-dev`.
4. **Wenn der Owner danach einen Fehler meldet:** Logs read-only pruefen (`journalctl -u n8n`,
   `lifeagents doctor`, Installer-Ausgabe, die der Owner einfuegt), Ursache im Code beheben, wieder Schritt 1.

## Grenzen

- Nur der lokale Baum wird getestet: der Download-/Token-Teil von `install.sh` laeuft dabei nicht
  (der Wrapper ersetzt genau diesen Schritt). Den echten Release-Pfad testet ein getaggtes Release.
- Die bisherigen Installer-Eingaben liegen einmalig gerettet unter `/root/lifeagents-dev/saved-env/`
  (root-only, verlassen den Server nie) — nie ausgeben oder herunterladen.
