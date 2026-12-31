# Provisioning-Kern — Konventionen (lädt beim Arbeiten in `provisioning/`)

Der Auslieferungs-Kern läuft byte-identisch im Test-Substrat und beim Nutzer, beide im Docker-Verbund (`compose/`). Gründe, Fallen, Handgriffe, Entscheidungen → `docs/reference/provisioning.md`.

## Struktur

- Einstiege sind `setup.sh` (Linux) und die Start-App; beide starten den Verbund über den Kern (`compose/stack.sh` → `lib/stack_core.sh`). `provision.sh` ist der interne Applier im Container `master`, ohne Fetch, kein Endnutzer-Einstieg.
- `lib/*.sh` werden gesourct (kein Shebang, kein `set -e`); `fetch_release.sh` nur Runtime (`lifeagents update`/`reconfigure`).
- **Eine Betriebsart:** Docker-Verbund (`LIFEAGENTS_RUNTIME=compose`); `lib/runtime.sh` ist die einzige Datei mit `docker` (`contract_lint` 32/33) → Referenz *Docker-Verbund*. Installationen ohne Docker hält `classic_install_guard` vor jeder Änderung an: Sie laufen ohne Updates weiter.
- **Dienst kern** (`provisioning/kern`, `lib/install_kern.sh`): `KERN_CRONS` (`compose.yml`) erlaubt, `KERN_CRONS_READY` gibt je Gerät frei → Referenz *Dienst kern*.
- `templates/` mit `@@KEY@@`-Platzhaltern; `Caddyfile.tpl` liefert nur den Baustein der öffentlichen Pfade, den der Rand lädt (`reach_edge_public_write`). Das Release-Asset baut `git archive` (Pathspec = eine Quelle, `layout_lint` L6).
- **Alte Installationen:** Rücksicht nur, soweit das System des Owners sie braucht.

## Harte Regeln (bash-Kern)

- **`set -euo pipefail` nur in Top-Scripts** (`provision.sh`, `doctor.sh`, `setup.sh`, `lifeagents.tpl`, `compose/*.sh`, `wizard/bridge.sh`).
- **Idempotenz, Zweitlauf = no-op:** jeder Schritt guarded (`write_if_changed`, `pg_roles`/`pg_database`-EXISTS); Container-Neustart nur bei echter Datei-Änderung (`write_if_changed` rc0 → `enable_start_unit … 0`).
- **Geheimnisse der Instanz werden einmal erzeugt und nie überschrieben** (`INGRESS_ID_KEY`, `KERN_SECRET`; Datenbank-Zugang über `db_env_value`: `core.env`, dann eine alte `n8n.env`). Secrets = `rand_hex`. `core.backup_key` nie rotieren.
- **Secrets nie im argv:** nur `/etc/lifeagents/<pkg>.env` (Volume `etc_la`) und daraus erzeugt `kern.env` (Volume `kern_code`); First-Init-Overrides aus Prozess-Env. HTTP mit Secrets nur über `curl_secret` (`curl -K -`) bzw. `tg_api_curl` (`/proc/<pid>/cmdline` ist für jeden lesbar).
- **Templates statt Heredocs** (`render_template <tpl> KEY=VAL …`); Werte sind Hex/Codenames/Pfade.
- **UTF-8 unabhängig von der System-Locale:** Top-Scripts und master-Abbild setzen `LANG/LC_ALL=C.UTF-8`; der Cluster entsteht mit `POSTGRES_INITDB_ARGS` UTF8/C.UTF-8 (`compose.yml`), die App-DB per `createdb -E UTF8 --locale=C.UTF-8 -T template0`, `require_utf8_db` bricht schon im Preflight ab. Durchgesetzt von `contract_lint` 20, doctor, Substrat und `test_db_encoding.sql`.
- **Doctor read-only** (Ausnahme: `wan`-Neustart), Exit = Anzahl ROT; der Ingress-Check misst das Outcome (Übersicht per HTTPS erreichbar), nicht welcher Proxy läuft. Proxy-Allowlist → Referenz *Release-Ingress*.
- Skripte per `bash "<script>"` rufen (ohne Exec-Bit).

## Install-Ablauf (Regeln je Schritt)

- **Owner-Bootstrap** (`bootstrap_owner.sh`, nach `apply_schema`, vor den Paketen): Host-RO-Rollen (`core_ro`/`context_ro`) entstehen hier, Paket-Rollen erst in `pkg_install_one`. Telegram bekommt keine Webadresse: Der Dienst kern holt die Nachrichten ab, der Einbau löst eine alte Adresse. Das Owner-Skelett existiert vor dem Pairing; Pairing-Code nur im Terminal, nie über Telegram; unattended wird kein Code armiert.
- **Schema:** `apply_schema.sh` fährt das Flyway-3-Phasen-Modell (+ util) als Superuser in einer psql-Session; der Grundstand ist `LA_SCHEMA_BASELINE` (Regeln → `.claude/rules/sql.md` *Baseline*).
- **Daten-Seed** (`seed_data.sh`): `ai_models` zuerst, dann `.config`-Blöcke aller Manifeste, Contexts, Registry-Seeder (Katalog, Zweitlauf: Kopf der Datei). Seed enthält keine PII; Onboarding-Contexts (`family`/`finance_profile`/…) werden nie geseedet. Conffile-Guard `managed_by <> 'agent'`: vom Owner/Agenten übernommene Zeilen überschreibt ein Re-Seed nie.

## Install-UX (Regeln)

- **Eingabe nur über die sanktionierten Primitive** `ui_input`/`ui_choose`/`ui_wait_key` (`contract_lint` 12d); `ui_choose`-Vertrag: leer + `return 0` = Abbruch/kein TTY, Strg-C = `ui_abort`; ein leerer Wert heißt „nichts gewählt". gum ist optional und nie fatal; unattended/kein TTY = immer plain (deterministische Substrat-Ausgabe). `ui_wait_key` nie per `$(...)`.
- **Quiet-Modus:** `ui_box` und Recap gehen nur auf fd3, nie ins Log (Pairing-Code, Passwörter); `--verbose`/non-TTY = volle Ausgabe.
- **Fragen vorab** (`collect_release_inputs` → `collect_package_inputs`), Seen-Gate (`KEY=`-Zeile = schon gefragt); Pflicht-Host-Keys (`_REQUIRED_HOST_KEYS`: Name, Geburtsdatum, Telegram-Token, Anthropic) haben interaktiv kein Seen-Gate. Fehlt ein Pflicht-Key nicht-interaktiv: Erstinstallation `die`, Bestand hält das Update an (`exit 0` + Telegram). Live-Checks nur für Neu-Eingaben; 3× ungültig wird nie still übernommen.
- **Weg nach außen:** den Weg (`REACH_MODE` tunnel|fritzbox) wählt der Wizard; `proxy` (eigener Reverse Proxy) ist eine nicht beworbene Hintertür, nur per Antwort-Datei, ohne Firewall und ohne Befehl zum Ändern (`lifeagents proxy show` liest nur). Mechanik im Kopf von `lib/reach.sh`.
- **Install-UX-Phase 6/7:** Begrüßung erst nach `_oc_finalize` (vorher kennt der Dienst die Owner-chat_id nicht); Paket-Zustand aus genau einer Regel (`_pkg_state_rows`, Registry). `_is_first_install` = VERSION-Marker fehlt. Re-Ask (`reask=1`) speichert erst nach der letzten Antwort; Esc in der Übersicht = Abbrechen, nichts installiert. `lifeagents reconfigure core` wendet per vollem Converge an.
- **Geräte-Erreichbarkeit** (`reach_*`, doctor + Installer) blockiert nie, vergleicht Antworten statt IPs (→ Referenz *Release-Ingress*).
- `--profile` steuert nur Netzwerk/Ingress; `--unattended <env-file>` ist der nicht-interaktive Modus (Pfad Pflicht; gelesen, nie ausgeführt); `--yes` ist nicht `--unattended`. `INSTALL_PROFILE` persistiert in core.env, ebenso `HOUSEHOLD_TIMEZONE` (Standard Berlin, nie die Container-Zeitzone; daraus die Zeitpläne des Dienstes und die DB-Sitzungs-Zeitzone für „heute“ → Referenz).
- **Release-Download** (`fetch_release.sh`): Unterschrift und SHA256 vor dem Entpacken; Download immer anonym aus dem öffentlichen Repo (kein Token, keine Frage).

## Update im Chat + Release-Signatur

- **Brücke Chat → root = Daten-Zeile, nie Datei/sudo:** der Tap endet über die Callback-Registry in `core.update_requests`, die Tick-Schleife des master (`lifeagents update --tick`, minütlich) übernimmt sie (`flock` + `core.fn_update_request_claim`). Bei uns anders als ein Spool-Ordner. Der Runner traut der Zeile nicht (installiert nur `releases/latest` > `VERSION`). Gründe → Referenz *Update im Chat*.
- **Ein Tick, mehrere Auftragsarten:** ohne Update-Auftrag setzt der Runner die Übersicht-Knöpfe neu (`core.menu_refresh`); Release-Check und tägliche Sicherung laufen im selben Tick. Jede neue DB→root-Brücke oder Zeitplan-Aufgabe = weiterer Schritt im Tick, kein eigener Prozess (Sperr-Regel: `installer_shell_lint`).
- **Der Tick hängt nicht am Dienst kern** (ein Update startet ihn neu) und läuft je Minute als frischer Prozess, damit nach einem Update sofort der neue Code greift.
- **Ergebnis statt Exit-Code:** neue Abbruchstellen mit festem Grund → `die_because <code>`; neuer Schritt in `provision.sh main` → `ui_step <text> <stage>` (+ Key `core.update.stage.<code>` und Prozent in `v_stages`, `core.fn_update_report`). `die` zählt nur in der Haupt-Shell als gescheitertes Update.
- **Fortschritt nie im Update-Pfad** (`lib/update_progress.sh`): erst das Ergebnis in die DB, dann Telegram.
- **Release-Schlüsselbund** `/etc/lifeagents/release-signing.gpg`: einmal anlegen, nie durch ein Update überschreiben; die Prüfung lebt in `fetch_release.sh` (`_release_fetch_verify`). Schlüssel nur über `scripts/new_release_key.ps1`.

## Backup/Restore

- Nur die Nutzerdaten-Teilmenge aus dem Manifest-`backup`-Block; `pg_dump` ignoriert `-n`, sobald `-t` gesetzt ist. Restore ist atomar (BEGIN/COMMIT, nie `psql -1`); Entschlüsselung, Pre-Flight und Aufbau-Abgleich (`_bkp_schema_check`) vor dem Wipe; Unpassendes bricht ab.

## KI-Anfragen

- Inhalte gehen nur an api.anthropic.com (Privacy-Hard-Rule; externe Gateways ausgeschlossen, `model.ts` lehnt jedes andere Ziel ab, außer der KI-Attrappe auf dem eigenen Gerät). Nie Header, Schlüssel oder Inhalte loggen; Fehler nur als feste Codes.
- Gespeichert wird je Anfrage nur in `core.llm_usage` (13 Monate): Zahlen, Modell, Name des Agenten, Zeit, nie ein Inhalt. Begründungen → Referenz *KI-Anfragen des Dienstes kern*.
- Keep-Alive hält den Anfang einer Anfrage nur im RAM (nie Gespräch, nie Platte); Schalter `LLM_GATEWAY_KEEPALIVE_HOURS` (Install-Env vor `core.env`, Standard 24, `0` = aus).

## Gotchas

- **gum `choose` verschluckt ein leeres Label** (`TrimSpace` über die ganze Eingabe) → `_UI_EMPTY_VALUE`; Picker-Änderungen immer auch mit gum proben, nicht nur `GUM_DISABLE=1` (Rezept → Referenz).
- **`[ -r /dev/tty ]` ist kein TTY-Test** (crw-rw-rw-, ENXIO beim Zugriff) → `tty_usable`.
- **`INGRESS_ID_KEY`** (core.env): Daraus leitet `common.sh` die Adresse der Übersicht je Instanz ab (`_app_path`), der Dienst kern bekommt nur den fertigen Pfad (`KERN_APP_PATH`); die Repo-Werte sind öffentlich.
- **Die App-Rolle (`N8N_DB_USER`) braucht `CREATE ON SCHEMA agent`:** `agent.fn_memory_append` legt `agent.<agent>_chat_memory` zur Laufzeit an (`apply_schema.sh` Phase 4 grantet es; nur agent).
- **Attrappen im Pod nie als Compose-Override** (`up` risse sie mit), sondern eigene Container → Referenz *Docker-Verbund*; Weiche `LIFEAGENTS_LLM_UPSTREAM` → Referenz *KI-Anfragen des Dienstes kern*.
- **Versionswechsel = erst sichern, dann tauschen** (`lib/upgrade_guard.sh`, Ablauf + Rückweg → Referenz *Versionswechsel*).

## Verifikation

- Lokal: `bash -n` aller Skripte + CRLF-Check + Helfer-Smoke. Volle Abnahme kalt läuft auf GitHub: `genericity` mit `doctor.sh` grün und Zweitlauf no-op (`bootstrap_test_stack.ps1 -Reset` spielt einen Schnappschuss zurück und testet die Erstinstallations-Zweige nicht).
