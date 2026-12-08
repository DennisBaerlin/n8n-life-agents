# Provisioning-Kern — Konventionen (lädt beim Arbeiten in `provisioning/`)

Der Auslieferungs-Kern läuft byte-identisch im Test-Substrat und beim Nutzer, beide im Docker-Verbund (`compose/`); PowerShell ist die Autoren-, bash die Auslieferungs-Werkzeugkette. Mechanik, Install-UX-Details, Fallgeschichten und Entscheidungen → `docs/reference/provisioning.md`.

## Struktur

- Einstiege sind `setup.sh` (Linux) und die Start-App; beide starten den Verbund über den Kern (`compose/stack.sh` → `lib/stack_core.sh`). `provision.sh` ist der interne Applier im Container `master`, ohne Fetch und ohne Endnutzer-Einstieg; `llm_gateway/server.js` bleibt dependency-frei.
- `lib/*.sh` werden gesourct (kein Shebang, kein `set -e`); `fetch_release.sh` nur Runtime (`lifeagents update`/`reconfigure`), nie von `provision.sh`.
- **Eine Betriebsart:** Docker-Verbund (`LIFEAGENTS_RUNTIME=compose`); `lib/runtime.sh` ist die einzige Datei mit `docker` (`contract_lint` 32/33) → Referenz *Docker-Verbund*. Eine klassische Installation (ohne Docker) hält `classic_install_guard` (`lib/common.sh`) vor jeder Änderung an: sie läuft weiter, bekommt aber keine Updates.
- `templates/` mit `@@KEY@@`-Platzhaltern; `Caddyfile.tpl` liefert nur den Baustein der öffentlichen Pfade, den der Rand lädt (`reach_edge_public_write`). Das Release-Asset baut `git archive` (Pathspec = eine Quelle, `layout_lint` L6).
- **Alte Installationen:** Rücksicht nur so weit, wie das System des Owners sie braucht.

## Harte Regeln (bash-Kern)

- **`set -euo pipefail` nur in Top-Scripts** (`provision.sh`, `doctor.sh`, `setup.sh`, `lifeagents.tpl`, `compose/*.sh`, `wizard/bridge.sh`); `lib/*.sh` erben den Error-Mode, setzen ihn nie selbst.
- **Idempotenz, Zweitlauf = no-op:** jeder Schritt guarded (`write_if_changed`, `pg_roles`/`pg_database`-EXISTS); Container-Neustart nur bei echter Datei-Änderung (`write_if_changed` rc0 → `enable_start_unit … 0`).
- **`N8N_ENCRYPTION_KEY` wird einmal erzeugt und nie überschrieben** (`prepare_n8n_env` liest die bestehende Env zuerst); analog DB-Passwort. Secrets = `rand_hex`. `core.backup_key` nie rotieren.
- **Secrets nie im argv:** nur `/etc/n8n/n8n.env` bzw. `/etc/lifeagents/<pkg>.env` (Volumes `etc_n8n`/`etc_la`); First-Init-Overrides aus Prozess-Env. HTTP mit Secrets nur über `curl_secret` (`curl -K -`) bzw. `n8n_api_curl`/`tg_api_curl` (`/proc/<pid>/cmdline` ist für jeden lesbar).
- **Templates statt Heredocs** (`render_template <tpl> KEY=VAL …`); Werte sind Hex/Codenames/Pfade.
- **UTF-8 unabhängig von der System-Locale:** Top-Scripts und master-Abbild setzen `LANG/LC_ALL=C.UTF-8`; der Cluster entsteht mit `POSTGRES_INITDB_ARGS` UTF8/C.UTF-8 (`compose.yml`), die App-DB per `createdb -E UTF8 --locale=C.UTF-8 -T template0`, `require_utf8_db` bricht schon im Preflight ab. Durchgesetzt von `contract_lint` 20, doctor, Substrat und `test_db_encoding.sql`.
- **Doctor read-only** (Ausnahme: `wan`-Neustart), Exit = Anzahl ROT; der Ingress-Check misst das Outcome (Trigger aktiv + HTTPS erreichbar), nicht welcher Proxy läuft. Proxy-Allowlist → Referenz *Release-Ingress*.
- Skripte per `bash "<script>"` rufen (Exec-Bit-unabhängig). `provisioning/** text eol=lf` in `.gitattributes` — neue Dateien LF.

## Install-Ablauf (Regeln je Schritt)

- **Owner-Bootstrap** (`bootstrap_owner.sh`, nach `apply_schema`, vor dem Deploy): Owner-Setup über n8ns `/rest/owner/setup`-Flow (nicht `N8N_INSTANCE_OWNER_MANAGED_BY_ENV`); `N8N_API_KEY` override-first in `/etc/lifeagents/core.env`. Host-RO-Rollen (`core_ro`/`context_ro`) entstehen hier, Paket-Rollen erst in `pkg_install_one`. Den produktiven `setWebhook` setzt n8n selbst beim Aktivieren des Telegram-Triggers. Das Owner-Skelett existiert vor dem Pairing; Pairing-Code nur im Terminal, nie über Telegram; unattended wird kein Code armiert.
- **Schema + Workflows + Credentials:** `apply_schema.sh` fährt das Flyway-3-Phasen-Modell (+ util) als Superuser in einer psql-Session; der Grundstand ist `LA_SCHEMA_BASELINE` (Regeln → `.claude/rules/sql.md` *Baseline*). Credential-Upsert ist id-stabil und fail-closed (ein GET-Fehlschlag bricht ab, Secrets werden nie adoptiert), jede Credential wird nach dem Import per `/credentials/{id}/test` validiert. `deploy_workflows.sh` nutzt `import:workflow` (id-erhaltend, nie REST-POST) nur für neue/geänderte Workflows (Mechanik → Referenz), meldet laufende Auslöser vor dem Import per REST-`unpublish` ab (sonst liefe ein geänderter Zeitplan doppelt), veröffentlicht alle in Aufruf-Reihenfolge (`_wf_publish_order`, Fixpunkt nur als Netz); Rest-Platzhalter `__CFG_*` → `die`, bevor live etwas geändert wird. Stillgelegtes nur über Manifest-Tombstones (`retired_workflows`/`retired_credentials`), nie Prune.
- **Daten-Seed** (`seed_data.sh`): `ai_models` zuerst, dann `.config`-Blöcke aller Manifeste, Contexts, Registry-Seeder (Katalog, Zweitlauf: Kopf der Datei). Seed enthält keine PII; Onboarding-Contexts (`family`/`finance_profile`/…) werden nie geseedet. Conffile-Guard `managed_by <> 'agent'`: vom Owner/Agenten übernommene Zeilen überschreibt ein Re-Seed nie. `packages/*/contexts/**.md` sind LF-gepinnt (roh gelesen).

## Install-UX (Regeln)

- **Eingabe nur über die sanktionierten Primitive** `ui_input`/`ui_choose`/`ui_wait_key` (`contract_lint` 12d); `ui_choose`-Vertrag: leer + `return 0` = Abbruch/kein TTY, Strg-C = `ui_abort`; ein leerer Wert heißt „nichts gewählt". gum ist optional und nie fatal; unattended/kein TTY = immer plain (deterministische Substrat-Ausgabe). `ui_wait_key` nie per `$(...)`.
- **Quiet-Modus:** `ui_box` und Recap gehen nur auf fd3, nie ins Log (Pairing-Code, Passwörter); `--verbose`/non-TTY = volle Ausgabe.
- **Fragen vorab** (`collect_release_inputs` → `collect_package_inputs`), Seen-Gate (`KEY=`-Zeile = schon gefragt); Pflicht-Host-Keys (`_REQUIRED_HOST_KEYS`: Name, Geburtsdatum, Telegram-Token, Anthropic) haben interaktiv kein Seen-Gate. Fehlt ein Pflicht-Key nicht-interaktiv: Erstinstallation `die`, Bestand hält das Update an (`exit 0` + Telegram). Live-Checks nur für Neu-Eingaben; 3× ungültig wird nie still übernommen.
- **Weg nach außen:** den Weg (`REACH_MODE` tunnel|fritzbox) wählt der Wizard; `proxy` (eigener Reverse Proxy) ist eine nicht beworbene Hintertür, nur per Antwort-Datei, ohne Firewall und ohne Befehl zum Ändern (`lifeagents proxy show` liest nur). Mechanik im Kopf von `lib/reach.sh`.
- **Install-UX-Phase 6/7:** Begrüßung erst nach `_oc_finalize` (vorher steht die Owner-chat_id in den Workflows auf 0); Paket-Zustand aus genau einer Regel (`_pkg_state_rows`, Registry). `_is_first_install` = VERSION-Marker fehlt. Re-Ask (`reask=1`) speichert erst nach der letzten Antwort; Esc in der Übersicht = Abbrechen, nichts installiert. `lifeagents reconfigure core` wendet per vollem Converge an.
- **Geräte-Erreichbarkeit** (`reach_*`, doctor + Installer) blockiert nie, vergleicht Antworten statt IPs (anders als Nextcloud AIO/Mailcow → Referenz *Release-Ingress*).
- `--profile` steuert nur Netzwerk/Ingress; `--unattended <env-file>` ist der nicht-interaktive Modus (Pfad Pflicht; gelesen, nie ausgeführt); `--yes` ist nicht `--unattended`. `INSTALL_PROFILE` persistiert in core.env, ebenso `HOUSEHOLD_TIMEZONE` (Standard Berlin, nie die Container-Zeitzone; daraus n8n-Zeitpläne und die DB-Sitzungs-Zeitzone für „heute“, Mechanik → `docs/reference/provisioning.md`).
- **Release-Download** (`fetch_release.sh`): Unterschrift und SHA256 vor dem Entpacken; Download immer anonym aus dem öffentlichen Repo (kein Token, keine Frage). Release-Asset = nur getrackte Dateien (`git archive`).

## Update im Chat + Release-Signatur

- **Brücke n8n → root = Daten-Zeile, nie Datei/sudo:** der Tap endet über die Callback-Registry in `core.update_requests`, die Tick-Schleife des master (`lifeagents update --tick`, minütlich) übernimmt sie (`flock` + `core.fn_update_request_claim`). Bei uns anders als ein Spool-Ordner (eine Datei bräuchte den ersten Datei-Node in n8n). Der Runner traut der Zeile nicht (installiert nur `releases/latest` > `VERSION`). Mechanik → Referenz *Update im Chat*.
- **Ein Tick, mehrere Auftragsarten:** ohne Update-Auftrag setzt der Runner die Übersicht-Knöpfe neu (`core.menu_refresh`); Release-Check und tägliche Sicherung laufen im selben Tick. Jede neue DB→root-Brücke oder Zeitplan-Aufgabe = weiterer Schritt im Tick, kein eigener Prozess (Sperr-Regel: `timer_lock_lint`).
- **Der Tick hängt nicht an n8n** (ein Update startet n8n neu) und läuft je Minute als frischer Prozess, damit nach einem Update sofort der neue Code greift.
- **Ergebnis statt Exit-Code:** neue Abbruchstellen mit festem Grund → `die_because <code>`; neuer Schritt in `provision.sh main` → `ui_step <text> <stage>` (+ Key `core.update.stage.<code>` und Prozent in `v_stages`, `core.fn_update_report`). `die` zählt nur in der Haupt-Shell als gescheitertes Update.
- **Fortschritt nie im Update-Pfad** (`lib/update_progress.sh`): erst das Ergebnis in die DB, dann Telegram.
- **Release-Schlüsselbund** `/etc/lifeagents/release-signing.gpg`: einmal anlegen, nie durch ein Update überschreiben; die Prüfung lebt in `fetch_release.sh` (`_release_fetch_verify`). Schlüssel nur über `scripts/new_release_key.ps1`.

## Backup/Restore

- Nur die Nutzerdaten-Teilmenge aus dem Manifest-`backup`-Block; `pg_dump` ignoriert `-n`, sobald `-t` gesetzt ist. Restore ist atomar (eine `psql -1`-TX); Entschlüsselung, Pre-Flight und Aufbau-Abgleich (`_bkp_schema_check`) vor dem Wipe; Unpassendes bricht ab.

## LLM-Gateway

- Inhalte gehen nur an api.anthropic.com (Privacy-Hard-Rule; externe Gateways ausgeschlossen). Nie Header, Schlüssel oder Inhalte loggen; Fehler nur als feste Codes. Die n8n-Built-in-Cache-Option auch nach einem Update aus lassen (setzt nur den oberen Haltepunkt). `install_llm_gateway` bricht ab, bevor die Credential umgestellt wird, wenn `/__health` nicht antwortet.
- Einzige Datei des Gateways ist `usage.jsonl` (62 Tage): nur Zahlen, Modell, Workflow-Name, Zeit. Die Workflow-Kennung (Header `x-lifeagents-workflow` bzw. Kennzeile `<<la-wf:…>>` vorn in der System-Nachricht) geht nie an Anthropic; die Kennzeile wird vor Caching/Keep-Alive-Schlüssel entfernt. Telegram-Relay und Begründungen → Referenz *LLM-Gateway*.
- Keep-Alive hält Anfang + Auth-Header nur im RAM (nie Gespräch, nie Platte); Schalter `LLM_GATEWAY_KEEPALIVE_HOURS` (Install-Env vor `core.env`, Standard 24, `0` = aus). Tests setzen `0` (`scripts/lib/test_install_env.ps1`), sonst stupst ein liegengelassenes Substrat den Cache auf dem Entwickler-Schlüssel an.

## Gotchas

- **Owner-Setup:** `N8N_SECURE_COOKIE=false` Pflicht (UI/REST nur über localhost-http); Owner-Email muss FQDN sein + Passwort-Policy 8–64/≥1 Ziffer/≥1 Großbuchstabe; API-Key braucht `scopes` (erst `GET /rest/api-keys/scopes`).
- **Credential-`data`-Validator:** `postgres` braucht `sshTunnel:false`; `googlePalmApi`/`httpHeaderAuth` brauchen `allowedDomains:""`; `anthropicApi` `headerName/headerValue/allowedDomains`.
- **publish-Modell:** `executeWorkflow`-Ziele müssen vor dem Referrer published sein → `_wf_publish_order` (`deploy_workflows`) ordnet Aufgerufene zuerst, der Fixpunkt ist nur Netz; `toolWorkflow` prüft n8n nicht.
- **In-Memory-Trigger:** `import:workflow` meldet einen laufenden Auslöser nicht ab → REST-`unpublish` vor dem Import (Deploy; schadet auch unter dem 2.40-Veröffentlichungs-Dienst nicht); ein Paket-Uninstall löscht Workflows wirklich → `pkg_teardown.sh` startet n8n einmal neu.
- **gum `choose` verschluckt ein leeres Label** (`TrimSpace` über die ganze Eingabe) → `_UI_EMPTY_VALUE`; Picker-Änderungen immer auch mit gum proben, nicht nur `GUM_DISABLE=1` (Rezept → Referenz).
- **`[ -r /dev/tty ]` ist kein TTY-Test** (crw-rw-rw-, ENXIO beim Zugriff) → `tty_usable`.
- **Dev-Ingress:** Route `<webhookId>/webhook` (nicht blosser `<webhookId>`); Secret-Fehler = 403, nicht 404; `secret_token` = `<wfId>_<nodeId>` — Knoten-id + webhookId des Triggers leitet `deploy_workflows` je Instanz aus `INGRESS_ID_KEY` (core.env) ab, die Repo-Werte sind öffentlich; Tests lesen die ids live per API; der Trigger aktiviert sich nur mit https-`WEBHOOK_URL` (Dev: `https://example.com/`).
- **Pairing-Pre-Router braucht `core_ro`** (Credential `Postgres core_ro (read-only)`; `finance_ro` wäre für `agent.*` permission-denied).
- **n8n-Rolle braucht `CREATE ON SCHEMA agent`:** der Chat-Memory-Node legt `agent.<agent>_chat_memory` zur Laufzeit an (`apply_schema.sh` Phase 4 grantet es; nur agent).
- **Attrappen im Pod nie als Compose-Override** (`up` risse sie mit), sondern eigene Container → Referenz *Docker-Verbund*; Weiche `LIFEAGENTS_LLM_UPSTREAM` → *LLM-Gateway*.
- **Versionswechsel = erst sichern, dann tauschen** (`lib/upgrade_guard.sh`, Ablauf + Rückweg → Referenz *Versionswechsel*); auf n8n immer über `/healthz/readiness` warten (`/healthz` ist grün, bevor die Migrationen fertig sind). `DELETE /workflows/{id}` → Referenz *Versionswechsel*.
- **n8n-Pin-Wechsel ⟹ `lib/n8n_patches.sh` prüfen:** je Patch die Original-/Ziel-sha256 der neuen Fassung eintragen oder den Patch löschen (n8n hat behoben), dazu den `subpath` der Patch-Mounts in `compose.yml`; sonst lässt der Installer die Datei unangetastet und doctor meldet ROT. Mechanik → Referenz *n8n-Patches*.

## Verifikation

- Lokal: `bash -n` aller Skripte + CRLF-Check + Helfer-Smoke. Volle Abnahme kalt läuft auf GitHub (Charta 14): `genericity` mit `doctor.sh` grün und Zweitlauf no-op, `infra_test` in `free-gates` (`bootstrap_test_stack.ps1 -Reset` spielt einen Schnappschuss zurück und testet die Erstinstallations-Zweige nicht).
