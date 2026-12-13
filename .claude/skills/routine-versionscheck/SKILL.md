---
name: routine-versionscheck
description: Routine jeden Montag – prüft alle gepinnten Bausteine (n8n, Postgres, Node, Caddy, Tailscale, Basis-Images, Rust-Pakete) auf neue Versionen samt Release-Notes. Für den geplanten Lauf oder auf Zuruf „Versionscheck“.
---

# Versions-Check der Bausteine (`/routine-versionscheck`)

Rahmen (Grenzen, Bericht, letzter Schritt): `/routine-rahmen`. Zusätzlich hier: nichts installieren, kein Image ziehen. Maßstab ist der Stand `origin/main`; entschieden und angehoben wird nichts, das ist Sache des Owners.

## 1. Bestand: was ist gepinnt

Die Pins aus dem Repo lesen, nicht raten:

- `provisioning/provision.sh`: die eine Quelle der Versionen von n8n, PostgreSQL und Node (`scripts/lib/version_pins.ps1`); wer sie anhebt, ändert sie dort.
- `provisioning/compose/compose.yml`, Abschnitt `x-images`: n8n, postgres, node, caddy, tailscale, busybox (Tag plus `@sha256`-Digest). Das eigene `master`-Image auslassen.
- `provisioning/compose/master.Dockerfile`, `tests/util/faketime.Dockerfile`, `tests/wizard/Dockerfile`: alle `FROM`-Zeilen (z. B. node, docker:cli, debian, jrei/systemd-debian) und dort gepinnte Paketversionen (PostgreSQL, Node, n8n im Test-Verbund).
- `provisioning/desktop/app/Cargo.toml` und `provisioning/desktop/core/Cargo.toml`: direkte Abhängigkeiten, nicht die transitive Lock-Datei.

GitHub Actions auslassen, die hält Dependabot aktuell. Je Abhängigkeit Datei und gepinnten Stand nennen. Weichen Compose und Test-Verbund voneinander ab (z. B. andere n8n- oder Postgres-Version), ist das selbst ein Fund.

## 2. Neue Versionen finden, auch Hauptversionen

Je Abhängigkeit per Web-Suche (GitHub-Releases, Docker Hub, crates.io, offizielle Release-Seiten):

- die neueste stabile Version im gleichen Zweig (z. B. postgres:17 → neueste 17.x; bei einem Digest-Pin: ist der gepinnte Digest noch der aktuelle des Tags, sonst kommen Patches nicht an),
- die neueste Minor- und die neueste Hauptversion (z. B. Postgres 18, die nächste Node-LTS, Caddy 3, Debian 13),
- das Support-Ende des gepinnten Zweigs, falls in den nächsten 6 Monaten.

## 3. Release-Notes lesen: entsteht ein Problem?

Für jede Abhängigkeit mit neuerem Stand die Release-Notes aller Zwischenversionen lesen und gegen die tatsächliche Nutzung im Repo bewerten (mit Grep prüfen, nicht annehmen):

- **n8n** ausführlich: Breaking Changes, AI-Agent-Nodes, Anthropic-Chat-Model-Node, Telegram-Node, Webhook- und Wait-Nodes, Postgres-Node, Expressions, Ausführungs- und Pruning-Verhalten, Sicherheitsfixes.
- **Postgres:** Breaking Changes, Änderungen an genutzten Funktionen und Erweiterungen, ob eine Hauptversion ein Upgrade der Daten braucht.
- **Node:** entfernte oder geänderte APIs, die Code-Nodes oder Repo-Skripte nutzen; Verträglichkeit mit der gepinnten n8n-Version.
- **Caddy, Tailscale:** Änderungen an Konfiguration oder Verhalten, die Caddyfile oder Compose im Repo betreffen.
- **Basis-Images und Rust-Pakete:** Sicherheitsfixes (CVE) und Breaking Changes in genutzten APIs.

Sicherheitsfixes, die den Stack betreffen, immer oben nennen, mit Schwere. Alles Unerhebliche nur in einem Satz.

## 4. Empfehlung je Abhängigkeit

Eine Zeile je Abhängigkeit: anheben ja oder nein, auf welche Version, Risiko (niedrig, mittel, hoch) mit Grund, nötige Handarbeit (z. B. Daten-Upgrade), und welche Prüfungen dafür nötig wären (die freien Prüfläufe bei GitHub, danach Owner-Fenster für die bezahlten Suiten). Releases jünger als 7 Tage nur nennen, noch nicht empfehlen.

## Bericht

Privates Artefakt „Versionscheck Stack <Datum>“: oben drei Sätze Kurzfassung und die Sicherheitsfixes, dann eine Tabelle (Abhängigkeit, gepinnt, neueste im Zweig, neueste Hauptversion, Risiko, Empfehlung), darunter je Abhängigkeit mit Neuerungen die Zusammenfassung mit Quellen-Links. Die Antwort nennt den Link und die Kurzfassung. Ist alles aktuell, reicht ein Satz „Kein Update: alle Pins aktuell (Stand <Datum>)“ ohne Artefakt.

## Befund

Mindestens eine Abhängigkeit hat einen neueren Stand (Patch, Minor oder Haupt), ein Sicherheitsfix betrifft den Stack, ein Support-Ende naht, oder Compose und Test-Verbund weichen ab. Im Kern stehen Sicherheitsfixes zuerst, dann Hauptversionen, dann die Zahl der übrigen Updates.
