# Referenz zu `provisioning/CLAUDE.md`

On-demand lesen; **keine Regeln** (die stehen in `provisioning/CLAUDE.md`). Hier steht nur, was Code und Kopf-Kommentare nicht sagen: Gründe, Fallen, Entscheide, Handgriffe, das Zusammenspiel mehrerer Dateien. Mechanik → Kopf des Skripts; Vertrag für Pakete → `docs/package-contract.md`; Befehle der CLI → `lifeagents help`.

## Umgebung und Zeitzone

- **Eigene Overrides gehören nach `/etc/lifeagents/core.env`:** `env_upsert` lässt fremde Zeilen dort stehen. `kern.env` schreibt der Installer daraus neu und übernimmt nur Namen, die er kennt (`_kern_env_build`). Eine `n8n.env` haben nur Geräte aus der Zeit mit n8n; sie wird nur noch gelesen und bleibt für den Rückweg unverändert.
- **Datenbank-Zugang** (`DB_POSTGRESDB_DATABASE`, `_USER`, `_PASSWORD`) steht in `core.env`. Gelesen wird er nur über `db_env_value` (erst `core.env`, dann eine alte `n8n.env`); steht er nur dort, übernimmt ihn der nächste Lauf nach `core.env` (`prepare_db_access`). Von Hand geändert wird er nie: `install_postgres` setzt das Passwort der Rolle bei jedem Lauf auf den Wert aus `core.env`.
- **Internet-Adresse:** `public_url` rechnet sie aus `DOMAIN`. Was zuletzt eingespielt wurde, steht in `/etc/lifeagents/public-url` (`public_url_applied`); daran erkennt ein Lauf den Wechsel und die Vorprüfung die eigene, noch alte Adresse bei Telegram.
- **`core.env` wird gelesen, nie gesourct:** Zeilen sind roh `KEY=wert`. Ein Wert wie `OWNER_LAST_NAME=Mustermann Test` bricht ein `. core.env` mit „Test: not found“. Ad hoc: `read_env_value /etc/lifeagents/core.env <KEY>`.
- **`_owner_psql` braucht `N8N_DB_NAME`** (`lifeagents_db_name`): Sonst verbindet es mit der Standard-Datenbank und findet kein `agent`-Schema.
- **Haushalts-Zeitzone:** `HOUSEHOLD_TIMEZONE` speist den Dienst kern (Zeitpläne) und die Sitzungs-Zeitzone der App-DB (`apply_db_timezone`: `CURRENT_DATE`, `::date`, `core.fn_today()`). `ALTER DATABASE` statt `ALTER ROLE`, weil die Werkzeug-Credential dieselbe Rolle nutzt wie n8n; n8n verträgt es, seine Zeitspalten sind `timestamptz`. Ein Bestand ohne Eintrag stellt beim Update auf Berlin um (Owner-Entscheid).

## Workflows, Zugänge, Seed

- **Ein Import kostet immer eine Abmeldung:** `import:workflow` vergibt auch bei gleichem Inhalt eine neue versionId und setzt den Workflow unpublished (n8n 2.44.4, `import.service`). Darum spielt `deploy_workflows` nur Geändertes ein (Fingerabdruck in `workflow_deploy.state`).
- **Kein n8n-Neustart nach dem Deploy:** Er ist unnötig, weil die Zugänge ihre id behalten und laufende Auslöser vor dem Import abgemeldet werden (belegt an n8n 2.21.7, auf 2.44.4 beibehalten). `import:workflow` läuft in einem eigenen Prozess und erreicht den im laufenden n8n registrierten Auslöser nicht: Ein so umgestellter Zeitplan lief weiter im alten Takt, mit Abmelden vor dem Import nicht.
- **Abmelden heißt `/unpublish`** (seit dem Update auf 2.44.4; `/activate` und `/deactivate` sind veraltet und fallen mit n8n 3 weg).
- **Zugänge per CLI statt `PATCH /credentials/{id}`:** Beides wäre gleichwertig; die CLI ist erprobt und passt zu `import:workflow`. HTTP-nahe Zugänge brauchen ggf. den `allowedHttpRequestDomains`-Workaround.
- **Seed überschreibt übernommene Zeilen nie** (`managed_by='agent'`). Ein Hinweis an den Owner, dass sich der ausgelieferte Standard geändert hat (`.dpkg-dist`-Muster), ist vertagt.
- **Befund im n8n-Protokoll:** „Workflow activation failed sub-workflow validation“ = ein aufgerufener Unter-Workflow war noch nicht veröffentlicht; `_wf_publish_order` verhindert das, eine solche Zeile ist darum ein echter Befund (`genericity` zählt sie).

## Install-UX

Muster: debconf (erst alle Fragen, dann ruhig installieren), Coolify-Installer und Proxmox `core.func` (eine Zeile je Schritt, Details im Log). Primitive und ihr Vertrag: `ui_*` in `lib/common.sh`.

- **Durchklickbare Kette:** nacktes `lifeagents` → Verb-Menü → Auswahl fehlender Argumente. Ohne Terminal bleibt die Ausgabe byte-identisch zur klassischen Hilfe. `household block` hat keine Auswahl, weil es für unbekannte Anklopfer keine Liste gibt.
- **Leere gum-Auswahl:** `gum choose` schneidet per `strings.TrimSpace` über die ganze Eingabe (`internal/stdin/stdin.go`). Der Fehler blieb lange unentdeckt, weil alle Proben mit `GUM_DISABLE=1` liefen. Rezept für Proben → *Von Hand prüfen*.
- **Install-UX-Phase 6 (erste Schritte):** Der Paket-Zustand kommt für Chat-Kontext `installed_packages`, `/help` und Übersicht aus einer Regel (`seed_data.sh::_pkg_state_rows`). Kein Core-Workflow verweist literal auf einen Paket-Workflow (`workflow_lint`; `genericity.yml` zählt ins Leere zeigende Verweise in jedem Zustand), sonst risse ein deinstalliertes Paket den Bot mit.
- **Install-UX-Phase 7 (Pflichtangaben, Übersicht, `lifeagents reconfigure`):** `reconfigure core` wendet per vollem Converge an, `package reconfigure` nur per Upsert des Zugangs. Grund: Angaben des Grundsystems tragen abgeleiteten Zustand (`WEBHOOK_URL`, Befehlsmenüs, Owner-Skelett, Pairing). Es speichert erst nach „Fertig“ und nie über `_review_edit`, denn das speichert sofort.
- **Pairing-Code erst am Ende** (`lib/owner_connect.sh`): Mitten im Lauf erzeugt, wäre er bis zum Schluss abgelaufen.

## Release-Ingress

- Von außen offen ist nur die Liste `LA_PUBLIC_PATHS` (`lib/common.sh`), nie `/webhook-test/*`. Gebraucht wird davon nur noch die Übersicht unter `/webhook/*`: Tipps auf Karten kommen mit dem Abruf bei Telegram herein. Die beiden `/webhook-waiting`-Pfade bleiben für den Rückweg auf eine Version, die in n8n bestätigt.
- **Speicher der Caddy-Container** (`edge`, `wan`, `lan`, je 128 MB): Voll werden sie durch ungelesene Daten im Kernel, nicht durch Caddy. Darum ein kleines Empfangsfenster (`net.ipv4.tcp_rmem`, höchstens 128 KB je Leitung). Zusätzlich nimmt :8088 höchstens 66 KiB je Anfrage an; ohne Längenangabe hilft diese Grenze kaum, bei falschem Pfad dann gar nicht. Gemessen mit 20 Leitungen zu 20 MB ohne Längenangabe: vorher Abbruch bei 128 MB, nachher 25 MB; mit 200 Leitungen bis 86 MB. Unbegrenzt viele Leitungen hält auch das nicht aus.
- **Geräte-Erreichbarkeit** (`reach_family`/`reach_assess`) vergleicht Antworten statt IPs. Bei uns anders: keine harte Sperre wie Nextcloud AIO, weil der Chat auch ohne Weg nach außen läuft; kein Vergleich „AAAA = eigene IPv6“ wie Mailcow, weil der Proxy auf einem anderen Rechner laufen kann. Ein IPv4-Fehlschlag kann Hairpin-NAT sein; das lässt sich vom Rechner aus nicht unterscheiden, darum nennt der Hinweis die Probe am Handy ohne WLAN.
- **Domain:** Jeder Eingabeweg geht durch `normalize_domain`; `domain_problem` ist die eine Regel samt Klartext-Grund.

## Release-Asset und Download

- `setup.sh` und `compose.yml` sind eigene Assets, damit der Einstieg aus dem letzten Release kommt statt aus `main`.
- Der Download ist immer anonym (Owner-Entscheid, öffentliches Repo). Status `000` ist ein Netzfehler oder ein abgebrochener Download und wird nie als „manipuliert“ gemeldet.
- Tags vor `RELEASE_HISTORY_START` gibt es im Repo nicht mehr: Dann druckt der Hinweis nach einem gescheiterten Update keine Kommandos, die Sicherung bleibt unberührt.

## Backup/Restore

Format, Teile und Grenzen: Köpfe in `lib/backup_cli.sh` und `lib/backup_snapshot.sh`, Auswahl der Tabellen im `backup`-Block der Manifeste.

- **Notfallblatt, Token-Format** (`backup_key_token`): eine Zeile zum Kopieren, `labk1_` + 56 Zeichen Crockford-Base32 über 32 Schlüssel-Bytes + 3 Prüf-Bytes (Anfang des SHA-256), Aufbau nach dem GitHub-Token-Format. Das Einlesen nimmt weiter das alte Blatt (4 Zeilen à 16 Hex + 2 Hex Prüfzeichen, Borg-Muster), denn gedruckte Blätter bleiben gültig. Die Schritte heißen `1:` … `3:`, solange Start-Apps vor dem Ein-Feld-Fenster laufen: Sie speichern nur ein Blatt mit einer `1:`-Zeile.
- **Schlüssel-Wechsel:** Ein beim Restore übernommener Schlüssel wird aktiv, der bisherige bleibt als `backup_encryption_key_prev_<UTC>`. Entschlüsselt wird mit allen, verschlüsselt mit dem aktiven. Bei uns anders als restic/LUKS: keine Tabelle mit Schlüssel-Slots, diese Zeilen in `core.backup_key` genügen und ihre Rechte gelten weiter.
- **Diagnose am Dateinamen** (`k<id>`): fremde ID = „gehört nicht zu dieser Sicherung“, eigene ID und Fehlschlag = „beschädigt“. Der Name muss so bleiben: Die ID trägt das Aufräumen (`_bkp_rotate_victims`), die Release den Satz einer abgelehnten Wiederherstellung.
- **Ein Stand für alle Abfragen** ([PostgreSQL: Snapshot Synchronization](https://www.postgresql.org/docs/17/functions-admin.html#FUNCTIONS-SNAPSHOT-SYNCHRONIZATION)): Schreibt ein Zeitplan oder eine Nachricht zwischen getrennten Abfragen, passt die Zählung nie zum Inhalt und jede Wiederherstellung der Datei bricht ab. Vor dem Verschlüsseln zählt `_bkp_bundle_check` nach.
- **Kopie im Owner-Chat = eine angeheftete Nachricht,** deren Datei jede Nacht getauscht wird: Auch `disable_notification` erzeugt bei einer neuen Nachricht einen Hinweis, ein Bearbeiten nicht. Datenschutz: Die Datei liegt dauerhaft im Telegram-Speicher, aber gpg-verschlüsselt, der Schlüssel nie dabei. Telegram endet bei 50 MB, darum warnt `doctor` ab 40 MB. Schalter: `/reminders` oder `lifeagents config set cron_enable backup_telegram_copy`.
- **Aufbau-Abgleich vor dem Einspielen** (`_bkp_schema_check`): Paket-Versionen zählen nicht, sie ändert kein Release. Verträglich ist auch eine ältere Sicherung, deren Ziel nur leer erlaubte Spalten oder Tabellen dazu hat. Entfernte und umbenannte Tabellen und Spalten rechnet der Abgleich heraus, wenn der `backup`-Block des Manifests sie erklärt (`removed_tables`, `removed_columns`, `renamed_columns`; Wächter `scripts/backup_migration_lint.ps1`). **Nicht erkannt:** Migrationen, die Zeilen umformen, und Gesetze, die nur als Trigger oder Fremdschlüssel bestehen.
- **Restore ist eine Transaktion mit COMMIT als letzter Zeile:** Ein abgerissener Strom rollt zurück, `psql -1` schriebe ihn fest. `--disable-triggers` schaltet auch die Fremdschlüssel-Trigger ab, darum braucht es keine Reihenfolge der Tabellen.
- **Danach gleicht `_bkp_converge` an wie ein Update:** Sonst blieben vom Seed gefüllte Werte im Stand der Sicherung. Scheitert der Abgleich, endet der Lauf mit Warnung statt `fail`: Die Daten sind eingespielt, und die App sagt bei jedem Fehlschlag „Deine Daten sind unverändert“. Abhilfe `lifeagents update`.
- **Vorab-Sicherung vor einer Wiederherstellung** (`…_vorher.nla.enc`): räumt nie auf und setzt `LAST_OK` nicht, sonst fiele die gewählte Datei bzw. die nächste Tages-Sicherung weg. Scheitert sie, bricht der Lauf vorher ab.
- **Wiederherstellen aus der Start-App** (`--detach`): eine Unterschale ohne `exec`, damit der Schlüssel nur in ihrem Speicher bleibt. Die App reicht die Datei über stdin, so braucht Docker keine Freigabe des Ordners.
- **Handgriffe:** Schlüssel erneut anzeigen `lifeagents backup key`; nicht eingespielte Teile nachholen `backup restore <datei> --parts`; ohne Zugang eingerichtetes Paket `lifeagents package reconfigure <pkg>`; zwei Stände vergleichen `backup fingerprint`. Prüfen: `scripts/dev/backup_roundtrip_test.ps1` (Docker, mit `-AgainstRef` gegen einen alten Stand).
- **Ordner auf dem Rechner:** Die Docker-Platte hält nie die einzige Kopie, sie kann samt Volumes verschwinden. Sicherungen eines anderen Rechners im selben Ordner bleiben (andere Schlüssel-ID).

## Versionswechsel

Muster GitLab Omnibus (Sicherung vor jedem Paket-Upgrade, <https://docs.gitlab.com/update/package/>). Mechanik, Merkzettel und seine Felder: `lib/upgrade_guard.sh`.

- **Gesichert wird bei jedem Release-Wechsel,** auch ohne neues n8n- oder Postgres-Image: Ein Release bringt nicht umkehrbare Migrationen. Erneut anwenden (gleiches Tag, `reconfigure`) sichert nicht. Gibt es eine `VERSION`, aber die Datenbank antwortet nicht, bricht das Update ab, statt ohne Sicherung umzubauen.
- **Images werden vor dem Stopp geladen:** Scheitert der Pull, läuft n8n noch.
- **Merkzettel erst nach `install_cli` weg** (`upgrade_finish`): Früher aufgeräumt, sicherte ein wiederholtes Update die halb umgebauten Daten, und der Rückweg nähme diese Sicherung.
- **Er bleibt auch, wenn eine ältere Version als `TO_RELEASE` fertig wird:** Der Lauf endet ok, aber Terminal, `doctor` (ROT) und Chat sagen, worauf die Daten schon umgebaut sind. Vorab abgelehnt wird sie nicht, denn ohne Sicherung oder altes Abbild gäbe es dann keinen Weg mehr.
- **Grenzen:** Entwickler-Stände sind nicht vergleichbar, dann geht der Merkzettel. Der Code kommt aus dem Baum der Version, die gerade eingespielt wird; eine Version ohne diese Regel löscht ihn nach ihrer eigenen.
- **Rückweg-Ziel ist das Abbild mit der Nummer aus `VERSION`,** nicht das laufende: Nach einem früh gescheiterten Update läuft schon das neue Programm. Ohne eindeutigen Treffer hält `lifeagents rollback` an.
- **Nach einem Abbruch** übernimmt der nächste Lauf die vorhandene Sicherung. Fehlt sie, zieht er sie nur neu, solange `SWAPPING` fehlt; danach sind die Daten schon umgebaut.
- **Workflow löschen:** Seit n8n 2.4x lehnt `DELETE /workflows/{id}` einen veröffentlichten Workflow ab, also vorher `unpublish`. 2.44.4 meldet dafür 200, bevor die Abmeldung fertig ist (DELETE = 409 „still being unpublished“); `n8n_delete_workflow` wiederholt darum bei 409.
- **Steht danach n8n oder der Dienst kern,** startet der Minuten-Lauf beide, solange der Merkzettel liegt, die Update-Sperre frei ist und keine Pause gesetzt ist.
- **Notschalter** `UPGRADE_ALLOW_NO_BACKUP=1`: nur wenn der Schlüssel trotz vorhandener Daten fehlt und das bewusst hingenommen wird.

### Rückweg

`lifeagents rollback [--yes]`, nie automatisch und nicht aus dem Chat: Daten seit der Sicherung gehen verloren. Die Start-App ruft ihn nicht auf (ihr „rollback“ nimmt eine abgebrochene Einrichtung zurück). `--yes` nur für `docker exec` ohne Terminal.

Einzelschritte, falls der Befehl hängen bleibt:

1. Quelle bestimmen: Merkzettel eines offenen Updates, sonst `rollback.pending`, sonst die Begleitdatei `<sicherung>.meta` der jüngsten `pre-upgrade-*`-Sicherung. Hat das Update die Daten noch nicht angefasst, geht nur das Programm zurück (weiter bei 9).
2. Zusammenfassung und Rückfrage.
3. Schlüssel an der Sicherung prüfen (voll entschlüsseln).
4. Vorheriges master-Image, seine `compose.yml` und die Dienst-Images daraus bereitlegen, dann prüfen, ob Telegram antwortet und der Platz reicht; fehlt etwas, Abbruch vor jeder Änderung.
5. Sicherung mit `pg_restore` in eine neue Datenbank neben der laufenden einspielen; n8n läuft weiter.
6. n8n stoppen.
7. Schlüssel-Zeilen der laufenden Datenbank übernehmen, sonst wäre ein inzwischen geändertes Notfallblatt falsch.
8. Beide Datenbanken in einer Transaktion umbenennen. Ein Abbruch davor lässt die Daten, wie sie waren.
9. master auf das vorherige Image wechseln.
10. Der vorherige master spielt seinen Stand ein, löscht erst danach die beiseitegelegte Datenbank und meldet sich in Telegram. Damit ist der Rückweg fertig, auch wenn der Bot noch nicht empfängt; diesen Stand hält `BOT_WAIT` (die Version) in `update-tick.state`: Der Minuten-Lauf meldet n8n neu bei Telegram an oder startet den stehenden Dienst und schickt `core.update.rollback.bot_back`, sobald der Bot empfängt. Bis dahin rät `doctor` zu `reconfigure core` statt zu `update`. Ein neues Update, das fertig wird, löscht den Eintrag still. Kennt die eingespielte Version `BOT_WAIT` noch nicht, geht sofort die Fertig-Nachricht hinaus.

### Zwischenschritt

Manche Versionen nehmen Daten nur von einer bestimmten Vorversion an. Welche Zwischenversion nötig ist, steht in `LA_STEP_RELEASES`; `lib/update_step.sh` geht sie von selbst, jede in ihrem eigenen Abbild und mit eigener Sicherung. Muster `master_swap.sh`: Zustandsdatei, der nächste Durchlauf setzt fort.

- **Zustand:** `/var/lib/lifeagents/update-step.state` (woher, Zwischenversion, Ziel, Auftrag, Datenbank-Kennung, Versuche, Frist, Grund des letzten Fehlschlags, `waiting` oder `gave_up`). Sie geht, sobald das Ziel keinen Schritt mehr braucht.
- **Geparkt wird in der neuen Version:** `schema_baseline_guard` hält vor der ersten Änderung an, schreibt die Datei, schließt den Auftrag als `superseded`, sagt einmal Bescheid (`core.update.step.auto`) und endet mit 0. Nur für stabile Ziele und nur, wenn der Lauf die Update-Sperre geerbt hat (Chat, `lifeagents update`). Wizard, `stack install`, `reconfigure`, offener Rückweg und ein fremder Merkzettel bekommen den Halt mit Befehl, ebenso Vorab-Ziele.
- **Angestoßen wird aus der Schleife des master, vor dem Tick:** Nach dem master-Wechsel ist die installierte CLI samt Tick noch die alte, erst `install_cli` tauscht sie. Der Anstoß läuft darum aus dem Abbild-Baum, öffnet den Auftrag für das Ziel wieder und ruft `lifeagents update --version <Zwischenversion>`. Deren Runner nimmt den Auftrag danach mit derselben Nummer; fehlt noch ein Schritt, wird erneut geparkt.
- **Ende ohne Erfolg:** nach zwei Versuchen, bei falscher Unterschrift, Prüfsumme oder fehlender Version sofort. Netz, Telegram und belegte Sperre zählen nicht, zusammen aber höchstens 24 Stunden. Das gilt für den Anstoß; nach dem master-Wechsel hat der gewöhnliche Runner den Auftrag, und der meldet auch einen kurzen Netzausfall gleich als gescheitert, mit „Erneut versuchen“. `gave_up` gilt erst, wenn der gescheiterte Auftrag in der Datenbank steht, sonst endete es stumm. Die Meldung nennt Grund und Befehl, bei falscher Unterschrift oder Prüfsumme nur den Grund: Von Hand soll dann niemand installieren. Bei fehlender Version auch, denn der Befehl fände sie genauso wenig. Endet es erst nach dem master-Wechsel an der Sperre, lautet der Grund `unknown`, nicht `master_image`: Ein neuer Auftrag beginnt bei null Versuchen, und nur so bietet die Meldung „Erneut versuchen“ an.
- **Riegel nach einem Rückweg:** Jeder Rückweg der Daten legt die Datenbank neu an. Ein Auftrag, der älter ist als seine Datenbank, stammt darum aus der Sicherung, und die Sperre hält an, statt von selbst einzuspielen; ein jüngerer ist ein neuer Wunsch und beginnt bei null. Nötig ist das, weil ein Rückweg hinter die Zwischenversion mit deren CLI läuft, und die lässt den Auftrag aus der Sicherung offen. Wann die Datenbank entstand, sagt ihre Datei `PG_VERSION` (`pg_stat_file`). Verworfen: der Vergleich mit der Merkdatei, denn die Zwischenversion schreibt sie nicht und sichert trotzdem. Den Anstoß hält die gemerkte Datenbank-Kennung an. Nicht erfasst ist ein Rückweg nur des Programms in der Minute, nachdem die Zwischenversion vor ihrer ersten Änderung gescheitert ist: Dann bleibt die Datenbank dieselbe, und es folgt der zweite Versuch.
- **Grenze:** Nach einem Rückweg nimmt der alte Runner den Auftrag aus der Sicherung noch einmal auf. Der Programmteil wechselt, die Sperre hält mit einer Meldung an, eingespielt wird nichts. Bricht der Wechsel zur Zwischenversion ab, meldet der alte Runner bei einem Lauf ohne Auftrag „nicht fertig geworden“ samt Befehl (`core.update.unfinished`), obwohl nichts zu tun ist; der alte Code ist nicht mehr zu ändern, der Bescheid beim Parken nimmt es vorweg. Liegt ein halb umgebautes Update auf eine andere Version und startet jemand `update` im Terminal, nennt die Nachricht im Chat nur `update`; den Befehl für den Zwischenschritt zeigt das Terminal.

## Update im Chat

Muster Home Assistant *update entity*: Kurzfassung und Link, Installation nur auf Tap. Dienst kern und n8n bleiben ohne Rechte, alles mit root-Rechten liegt im Runner. Mechanik: Köpfe von `lib/update_runner.sh` und `lib/update_progress.sh`; Texte, Klassen und Knöpfe: `core.fn_update_report`, `core.fn_release_card`.

- **Der Runner traut der Auftrags-Zeile nicht,** denn der Chat-Weg kann sie schreiben: Er installiert nur `releases/latest`, und nur wenn es neuer ist als `VERSION`. Ist `latest` älter als der Auftrag, wurde die Version zurückgezogen.
- **Gemerkt wird erst nach dem 2xx von Telegram,** bei der Karte wie bei der Meldung. Telegram hat keinen Idempotenz-Schlüssel: Eine doppelte Meldung ist möglich, eine verlorene nicht.
- **Fortschritt als Teilschale des Runners** ohne fd 9 (sonst hielte sie die Update-Sperre, `flock(2)`). Bei uns anders als ein eigener Prozess außerhalb: Mitsterben mit dem master ist gewollt, die Ergebnis-Meldung hängt nicht daran. Texte und Prozente kommen vorab aus der Datenbank, weil sie während des Updates zeitweise weg ist. Der Zustand liegt auf `var_la`, damit der neue master dieselbe Nachricht weiterführt.
- **Zweite Auftragsart, Menü-Knöpfe der Übersicht:** eigene Sperre, damit ein Terminal-Update nie auf Telegram wartet (→ `docs/reference/core.md` *Mini-App*).
- **Update-Sperre** `/run/lifeagents-update.lock` umfasst Terminal-Update, `reconfigure`, `package install`, Sicherung, Wiederherstellung und Chat-Update. Terminal-Läufe warten bis 30 s, weil der minütliche Runner sie kurz hält; der Runner wartet nie.
- **`changed` in der Ergebnis-Datei** entscheidet, ob die Meldung „System unverändert“ sagt: ab dem Merkzettel `true`, auch schon beim Laden, wenn ein früheres Update noch offen ist.
- **Den Rückweg nennt die Meldung nur,** wenn zu diesem Update eine Sicherung bekannt ist und der Befehl laufen kann. Sonst nähme `rollback` die Sicherung des vorigen Updates.
- **Kein Rückschritt** ohne `--allow-downgrade`; der Vergleich braucht keine Datenbank, damit er auch bei kaputter geht.
- **Zu alt für den direkten Weg:** Der Auftrag wird geparkt und für dasselbe Ziel wieder geöffnet (→ *Zwischenschritt*). Ist inzwischen eine neuere Version da, schickt der Runner deren Karte; ein im Terminal gestarteter Lauf gibt mit Befehl auf.
- **Lebenszeichen** (`core.heartbeats`) wertet ein Zeitplan des Dienstes kern aus, kein dritter Prozess (→ `docs/reference/core.md` *Wächter des Hintergrund-Teils*).
- **Test:** `scripts/dev/update_chat_test.ps1`.

## Release-Signatur

Muster Debian SecureApt: eine Prüfsummenliste mit Unterschrift, jede Installation prüft mit `gpgv` gegen genau einen Schlüssel. Eine Sigstore-Attestation allein reicht nicht: Sie hängt an der Workflow-Identität, und Debian prüft sie nicht.

- **Unterschrieben wird nur bei GitHub** (Umgebung `release-sign`, nur `v*`-Tags), am Rechner liegt kein privater Schlüssel. Grenze (Owner-Entscheid): Ein gekapertes GitHub-Konto des Owners könnte unterschreiben lassen. Die Alternative, ein offline gehaltener Schlüssel, kostete je Version einen Schritt am Rechner.
- **Zwei Workflows, ein Klick:** `version.yml` baut das master-Image, trägt den Pin ein und legt den Tag an; der Tag startet `release.yml`, das bis zur Unterschrift ein Entwurf bleibt. So zeigt `/releases/latest` nie auf ein unsigniertes Release. Prüfungen und Reihenfolge stehen in den Köpfen der beiden Dateien.
- **Ohne Schlüsselbund bricht `lifeagents update` ab;** ein Ausweichen auf eine bloße Prüfsumme gibt es nicht. Fehlt die Unterschrift, endet der Lauf vor dem Entpacken (`signature`).
- **Schlüsselbund** `/etc/lifeagents/release-signing.gpg`: Der Installer legt ihn nur an, wenn er fehlt. Ein Update überschreibt ihn nie, ein abweichender Schlüssel im Baum gibt nur eine Warnung.
- **Bewusster Schlüsselwechsel:** GitHub gibt einen Umgebungs-Schlüssel nicht zurück; geht er verloren, entsteht ein neuer mit `scripts/new_release_key.ps1` (Ablauf und Handgriff des Owners im Kopf). Das Skript bricht ab, solange `provisioning/keys/release-signing.gpg` im Baum liegt oder der gpg-Speicher einen Schlüssel gleichen Namens hat: im Zweig des Wechsels zuerst die Datei entfernen, bei gleichem Namen `-Name` anders wählen. Sein öffentlicher Teil kommt per Anfrage ins Repo, der Text der Version nennt den Wechsel. Installationen vertrauen nur dem Bund, den sie haben: Auf jeder muss `/etc/lifeagents/release-signing.gpg` von Hand ersetzt werden, einen Befehl dafür gibt es nicht.
- **Vorab-Release** (`vX.Y.Z-<suffix>`, Haken *Vorab* in `version.yml`) für Proben auf Test-Maschinen: wird nie `latest`, also bekommt es keine Installation angeboten. Installieren auf der Probe-Maschine nur über den Tag (frisches Debian hat kein curl; das `setup.sh` des Tags trägt dessen Abbild-Pin):
  `apt-get update && apt-get install -y curl && curl -fsSL https://github.com/<slug>/releases/download/<tag>/setup.sh -o setup.sh && bash setup.sh`
  Verglichen wird auf dem Host nur über `release_cmp`, denn `sort -V` ordnete `-rc.1` hinter das stabile Release. Von dort bekommt die Maschine die Karte für das nächste stabile Release.

## Einrichtungs-Wizard

Schutz, Zustand und Seiten: Köpfe von `wizard/server.js`, `flow.js`, `ctl.js`. Fragen und Prüfregeln kommen über `bridge.sh` aus derselben Quelle wie die CLI.

- **Vertrag der Antwort-Datei** (Schreiber `flow.js`, Leser `install_answers_load`): Zeile 1 `# lifeagents-answers v1`, danach nur `KEY=wert` roh wie `core.env`, je Schlüssel einmal, keine Steuerzeichen, je Wert höchstens 4096 Byte, gesperrter Schlüssel = Abbruch. Die zweite Form (`KEY='wert'` ohne Kopfzeile, `--unattended`) überspringt gesperrte Schlüssel mit Warnung. Beide werden gelesen, nie ausgeführt.
- **Fortschritt nur aus der Ergebnis-Datei** (`LIFEAGENTS_RESULT_FILE`), nie aus Log-Text.
- **Eigene Texte statt der CLI-Texte** (`core.wizard.*`, `<pkg>.wizard.*`), weil das Fenster anders spricht als das Terminal: „Rechner“ statt „Server“, keine Befehle.
- **Grenze des Schutzes:** Ein n8n-Knoten im selben Namensraum kann den Host-Kopf fälschen, kommt aber ohne Einmal-Wert an keine Sitzung.
- **Vorschläge vom Rechner** (`hints.env`) sind nie Umgebungsvariablen, die stünden dauerhaft in `docker inspect`. Eine MyFRITZ!-Adresse wird nur eingetragen, wenn sie öffentlich auflöst und auf diesen Anschluss zeigt.
- **Prüfen:** `scripts/dev/wizard_test.ps1`; Bilder der Seiten: `build_ui_review.ps1 -Surface wizard`.

## LLM-Gateway

Mechanik, Messung und Privacy: Kopf und Abschnitts-Kommentare von `llm_gateway/server.js`. Die Agenten laufen im Dienst kern und fragen Claude direkt; `model.ts`, `keepalive.ts` und `ingress/markers.ts` tragen dort dieselben Regeln. Aus n8n braucht den Gateway nur noch der Telegram-Relay und `/__llm_status`. Hier die Entscheide und Messwerte; sie gelten für beide.

- **Eigener Dienst statt eines fertigen Gateways:** Keines setzt den Werkzeug-Haltepunkt für Anthropic direkt (LiteLLM nur System und Nachrichten, dazu Python-Lieferkette; Portkey und Envoy reichen `cache_control` nur durch).
- **Ein Werkzeug je Antwort** (`LLM_GATEWAY_SERIAL_TOOLS`): Offen ist, ob n8n ab 2.45 ([#41241](https://github.com/n8n-io/n8n/pull/41241)) parallele Aufrufe trägt. Probe (bezahlt, Fall tc122 mit `0`, im Substrat `$env:LLM_GATEWAY_SERIAL_TOOLS=0` vor `bootstrap_test_stack.ps1`): Bleiben die Angaben beider Buchungen erhalten und kommt je Bestätigung genau eine Karte, fällt der Standard weg. Der Dienst kern verlangt ein Werkzeug je Antwort selbst; dass er zwei Blöcke trotzdem zurückspielt, bewacht `loop.test.ts`.
- **Frische Verbindung je Anfrage:** Eine Anfrage, die direkt nach dem Ende einer anderen Antwort startet, kann auf der wiederverwendeten Verbindung minutenlang hängen. Verworfen: ein Leerlauf-Limit allein (Node, undici, Anthropic-SDKs), weil es beim gerade frei gewordenen Socket nicht greift; ein Zeitlimit bis zum ersten Byte, weil das ohne Stream erst mit der ganzen Antwort kommt (Opus bis etwa 35 s) und ein Abbruch doppelt kostete; `TCP_USER_TIMEOUT`, weil Node 24 es nicht bietet.
- **Strenge Router-Aufrufe** (`strict: true`, nur Werkzeuge mit reinen Text-Feldern): gemessen an einer Kontofrage mit je 200 gleichen Anfragen an Haiku 5.5. Ohne: 9-mal `tool_use` ohne Werkzeug-Block und 5-mal ein unbekannter Name; mit: keins von beiden (`strict` und Pflichtfeld nicht getrennt gemessen). Ein zweiter Versuch mit `tool_choice: any` half nicht. Quelle: [strict tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/strict-tool-use).
- **Leere Router-Antwort** wird einmal neu gefragt, solange noch nichts im Gedächtnis liegt und kein Werkzeug gelaufen ist. Bleibt auch die zweite leer, greift `core.orch.relay_empty`. Quelle: [handling stop reasons](https://platform.claude.com/docs/en/build-with-claude/handling-stop-reasons).
- **Anbieter-Fehler** (KI-Pause): `classifyUpstreamError` gibt jeder Nicht-200-Antwort einen festen Code (`spend_limit`, `credit_empty`, `auth`, `overloaded`, `upstream_error`, `unreachable`, `rate_limited`, sonst `other`); `GET /__llm_status` liefert den letzten Fehler mit `resume_at` und den letzten Erfolg.
  - Bei uns anders: ein Status-Endpunkt neben dem angereicherten Fehler, weil der Fehler-Ausgang des n8n-Agentenknotens nur `{error:"Bad request - please check your parameters"}` trägt (gemessen).
  - Kein Wiederholen im Gateway: n8n wiederholt 529 schon 7× über etwa 81 s (gemessen), zwei Schichten multiplizieren sich (Google SRE *Handling Overload*).
  - `count_tokens` ist keine Nachschau-Probe: Ob es Sperren zeigt, ist widersprüchlich belegt.
  - Pause, Texte und gemerkte Nachrichten macht der Core → `docs/reference/core.md` *KI-Pause*. Quellen: [Errors](https://platform.claude.com/docs/en/api/errors), [Rate limits](https://platform.claude.com/docs/en/api/rate-limits).
- **Keep-Alive** spart je kaltem Finanz-Start etwa 0,19 $ (gemessen): Lesepreis statt erneutem Schreiben des 1h-Caches.
- **Workflow-Kennung als Kennzeile statt einer Credential je Workflow** (Virtual-Key-Muster): Das wären lauter Kopien desselben Schlüssels ohne Gewinn bei Zugriff oder Budget. `install_llm_gateway` muss vor `deploy_workflows` laufen, sonst erreicht die Kennzeile einmal das Modell.
- **Telegram-Relay** (`/__telegram/<methode>`): nur für Aufrufe, die n8n nicht oder nicht mit Zeitlimit kann. Verworfen: Community-Node für Reaktionen (Ein-Autor-Paket, Community-Pakete bleiben aus), lokaler Telegram-Bot-API-Server (C++-Build, `api_id` nötig, das Token stünde weiter im Pfad), Token im Workflow (Secret-Regel), eigener Prozess (kein zusätzlicher Schutz gegenüber dem Entfernen des Headers, aber ein zweiter Dienst). Alle Telegram-Nachrichten über den Relay zu schicken, ist vertagt. Die Credential `Telegram relay (gateway)` setzt jeder Lauf aus `TELEGRAM_BOT_TOKEN`, ein Token-Wechsel zieht also mit.
- **Test-Weiche `LIFEAGENTS_LLM_UPSTREAM`** biegt das Ziel auf die KI-Attrappe, erlaubt ist nur `http://127.0.0.1:<port>`. Der Dienst kern merkt sie sich in `core.env`, wie `LIFEAGENTS_TELEGRAM_API` und mitgegebene Warmhalte-Stunden (`kern_switches_keep`): Trennen und Koppeln schreiben `kern.env` neu und kennen die Umgebung der Installation nicht. Zurück auf das echte Ziel geht es nur, wenn die Zeilen aus `core.env` und `gateway.env` verschwinden. Das Gateway kennt sie nur aus der Umgebung: Jeder weitere Lauf von `provision.sh` oder `lifeagents update` im Test muss sie wieder mitgeben, sonst zeigt es auf das echte Ziel.
- **Blick ins Betriebs-Log:** `docker logs lifeagents-gateway`.

## Docker-Verbund

Die einzige Betriebsart: `provision.sh` läuft im Container `master` und steuert die übrigen über den Docker-Socket (Muster Nextcloud All-in-One). Aufbau, Netze und Volumes: Kommentare in `compose/compose.yml`; erlaubte Docker-Aufrufe: Kopf von `lib/runtime.sh`.

- **Version im Verbund:** Das Tag steckt im master-Image (`ENV RELEASE_TAG`, Build-Argument aus `version.yml`), `provision.sh` schreibt es in `VERSION`. Ohne Tag gäbe es nie eine Update-Karte.
- **Attrappen im Pod** (`tests/mock_pod/start_mocks.sh`): eigene Container im Namensraum des `anchor`, bei uns anders als ein Compose-Override. Der master ruft Compose mit seiner eingebauten `compose.yml`; ein Override risse beim nächsten `up --no-deps` oder `down --remove-orphans` mit. Die Weichen für Telegram und KI kommen als Umgebung (`stack install` reicht nur die Namen aus `SC_TEST_SWITCHES` durch), Paperless braucht keine Weiche, sondern `CONFIG_GENERAL_PAPERLESS_URL` in der Antwort-Datei.
- **Fremde Bauart:** Liegt lokal ein Image anderer Bauart (z. B. arm64 aus einer Emulations-Probe), nimmt Docker es statt der passenden Fassung. Abhilfe: `docker pull --platform <bauart> <image>@<digest>`.
- **Fehler beim Laden in der CI:** Bei einem Aussetzer des Spiegels meldet Docker nur den Rückfall auf den gesperrten Hub; den Zustand zeigt `scripts/ci/hub_mirror.sh status`.
- **n8n-Korrektur:** Die korrigierte Kopie liegt unter `<id>@<n8n-Version>/` im Volume `n8n_patches`. Die Version im Namen verhindert, dass nach Abbruch, Rechner-Neustart oder Rückweg Dateien einer anderen n8n-Fassung eingehängt werden (→ *n8n-Patches*).
- **Antwort-Datei:** Format → *Einrichtungs-Wizard*. Der Weg `proxy` geht nur darüber.
- **Bot schon anderswo verbunden:** Der Installer prüft das vor der ersten Änderung nur lesend. Unbeaufsichtigt bricht eine Erstinstallation ab, außer mit `TELEGRAM_WEBHOOK_TAKEOVER=1`; die alte Adresse steht danach in `/etc/lifeagents/telegram-webhook-before`. Hat ein anderes System den Bot übernommen: `lifeagents telegram relink` (löst die fremde Webadresse und startet den Dienst neu; Wartendes bleibt).

### Erreichbarkeit

Wege, Anmeldung und Prüfungen: Kopf von `lib/reach.sh`. `:8088` am Rand ist die eine Liste öffentlicher Pfade, auf der alle Wege enden (`contract_lint` 34 verbietet eine zweite). Ein Neustart von `edge` risse `tailscale` den Namensraum ab, darum lädt der Rand Änderungen ohne Neustart.

Steuerung im master: `compose/reach_ctl.sh status|start|stop|relogin`. **Format von `status`** (`reach_status_json`, gelesen von Wizard und Start-App), eine JSON-Zeile:

`{mode, state, url, dns_name, key_expiry, key_days_left, ipv4, ipv4_reason, ts_hostname, reason}`

- `state`: `unavailable` · `starting` · `needs_login` · `needs_machine_auth` · `needs_funnel` · `key_expired` · `ports_busy` · `ready` (der Weg steht).
- `url` nur `https://login.tailscale.com/…`; `ts_hostname` leer, wenn ungültig.
- `ports_busy` ist das Ergebnis der letzten Prüfung, der Status selbst probt keine Ports.
- `ipv4`: `own` · `none` · `unknown`, nur vor der Wahl und beim FritzBox-Weg. `unknown` heißt immer: von Hand fragen, nie raten.

### Kern (`stack`)

Jeder Einstieg (Start-App, `setup.sh`, CI, Test-Substrat) startet, prüft und entfernt den Verbund nur über diesen Kurzlauf. Aufruf-Form und Verben: Kopf von `compose/stack.sh`; Gründe einer Ablehnung: `SC_REASONS` in `lib/stack_core.sh`.

- **Vertrag der Ausgabe** mit `--json`: nur JSON-Zeilen auf stdout, jede mit `"v":1`; Fortschritt `{"type":"progress","verb","step"}`, zuletzt genau ein `{"type":"result","verb","ok",…}`, auch nach einem Abbruch (`reason:internal`). `ok:false` trägt `reason` und einen Satz `detail`. Text für Menschen steht auf stderr. Exit 0 = ok, 1 = abgelehnt, 2 = Aufruf falsch (ohne JSON), 125–127 kommen von Docker selbst.
- **Felder je Verb:**

| Verb | Felder im `result` |
|---|---|
| `check` | `checks[{id,ok,reason?}]`, `warnings` |
| `up` | `changed`, `pulled`, `ports{edge,wizard}`, `version` |
| `start` | `started` |
| `status` | `installed`, `running`, `version`, `core`, `ports`, `services[{name,state,health?}]`, `wizard{phase}` (nur bei laufendem master), `update_running` |
| `wizard-url` | `url` |
| `install` | `provision_exit` |
| `uninstall` | `removed{containers,volumes,images}`, `kept[{what,reason}]` (`volume_busy`, `inspect_failed`, `image_in_use`, `webhook_failed`) |

- **Änderungen am Vertrag:** Neue Felder dürfen dazukommen. Ein Feld umbenennen oder einen Grund ändern heißt `"v":2`; Leser lehnen ein höheres `v` ab. Nach einer Weitergabe kommt `delegated_from` dazu.
- **Weitergabe:** Läuft ein master mit anderem Abbild, macht dessen Kern die Arbeit. So legt kein älterer oder neuerer Einstieg einen Verbund mit eigenen Pins an; neue Stände kommen nur über das signierte Update.
  - `legacy_installation`: Abbild ohne Kern-Etikett bei `up` und `install`.
  - `newer_installation`/`older_installation`: kein master, aber andere `VERSION`. Ältere Daten bekämen sonst neue Pins ohne Sicherung.
  - Ein nie eingerichteter, älterer Verbund endet ebenfalls mit `older_installation`. Handgriff: `setup.sh --uninstall --delete-data --yes`, dann `setup.sh --yes`.
- **Gegensperre zum master-Wechsel:** Kern und Wechsel prüfen einander, jeder erst, nachdem er selbst sichtbar ist (laufender Container bzw. geschriebene Zustandsdatei); so sieht einer von beiden immer den anderen. Ohne laufenden master zählt eine offene Zustandsdatei nicht, sonst bliebe der Verbund für immer gesperrt.
- **Lesefehler ist nie „fehlt“:** `up` und `install` brechen dann mit `internal` ab, sonst entstünden ein neues Datenbank-Passwort und neue Ports neben den alten Daten.
- **`docker stop` auf den Kern** beendet ihn sofort mit einem `result`; ein laufendes `provision.sh` im master läuft zu Ende, weil `docker exec` kein Signal weiterreicht.
- **Nach einem Neustart von Docker:** `restart: unless-stopped` reicht nicht. Startet Docker einen Pod-Container vor seinem `anchor`, scheitert er mit Exit 128 („cannot join network namespace of a non running container“) und wird nicht wiederholt. Darum läuft nach dem Hochfahren einmal `stack start`: am Desktop durch die App bei jeder Anmeldung, unter Linux durch `lifeagents-stack.service` von `setup.sh` (CI `compose-stack-cold`, Schritt *Docker restart*).
- **`setup.sh`** ist in sich geschlossen und darum die einzige Ausnahme von `contract_lint` 32. Den Erfolgsweg von `--answers` prüft `linux-setup-debian.yml` auf einem kalten Debian.

### Update, Entfernen, doctor

- **Update = Wechsel des master-Images** (`lib/master_swap.sh`): Der master kann sich nicht selbst ersetzen, darum übernimmt ein kurzlebiger Helfer aus dem alten Image. Ein Abbruch während der Einrichtung wird nie still wiederholt.
- **Entfernen** nur über den Kern (`stack uninstall [--delete-data]`), im master wäre es Selbst-Abbau. Alle Compose-Profile müssen aktiv sein: Container wie `tailscale` oder `wan` sind für Compose keine Waisen und blieben sonst stehen. Abbilder, die beim allerersten `up` schon auf dem Rechner lagen (`core-foreign-images`), bleiben; ohne diese Liste bleibt jedes Abbild.
- **Pod-Dienste laufen, erreichen sich aber nicht:** Der `anchor` wurde einzeln mit `docker restart` neu gestartet, die übrigen Container hängen am alten Namensraum. Abhilfe: den Rechner neu starten oder den Befehl aus `doctor` nehmen (`docker restart` mit genau diesen Containern). Nicht `docker compose restart anchor`: Das startet auch angehaltene Container wie ein altes n8n. `stack start` hilft nicht, es fasst laufende Container nicht an.
- **FritzBox-Weg, Messung über die Adresse des Rechners** (`reach_lan_doctor`): Nach einem Docker-Neustart kann 127.0.0.1 antworten, während Heimnetz und Internet nicht durchkommen. Auf Docker Desktop kennt der Container die Adresse im Heimnetz nur aus den Hinweisen der Start-App; ohne sie misst er die Port-Weiterleitung von Docker statt der Netzkarte.

### Dienst kern

Eingang, Agenten, Karten und Zeitpläne (`provisioning/kern/README.md`). Nicht zu verwechseln mit dem Kern des Einrichtens oben. Einspielen und Prüfen: `lib/install_kern.sh`; Anhalten und Starten: `kern_stop`/`kern_start` in `lib/runtime.sh`, weil `rollback` jene Datei nicht einbindet und `update` nur für den Wächter im Minuten-Lauf.

- **Zwei Listen gegen doppelte Zeitpläne:** `KERN_CRONS` in `compose.yml` sagt, was eine Version erlaubt, und geht mit dem Rückweg zurück. `KERN_CRONS_READY` in `kern.env` sagt, was auf diesem Gerät frei ist. Es läuft nur die Schnittmenge; ob Liste, Grabsteine und Abläufe zusammenpassen, prüft `provisioning/kern/test/crons_shipped.test.ts`.
- **Vermerk `kern-takeover.<pkg>`** (in `var_la`): Nur die Umschalt-Version v0.66.0 schreibt ihn und räumt ihn nach geglückter Übernahme weg. Liegt noch einer für ein installiertes Paket, fehlt die Übernahme: `takeover_step_release` hält das Update an und nennt den Zwischenschritt. Der Vermerk eines entfernten Pakets zählt nicht, den räumte dort niemand mehr weg.
- **Ohne `kern.env` wartet der Container**, statt zu enden: Sonst liefe er vor dem Koppeln in einer Neustart-Schleife, und `stack start` meldete einen Fehler für den ganzen Verbund.
- **Ein Ausfall hält kein Update auf**, solange ein anderer die Nachrichten annimmt: Läuft kein Paket im Dienst, warnt der Installer nur; danach endet der Lauf unvollständig (`partial`), im Bericht genannt mit `core.update.part.kern`. Holt der Dienst die Nachrichten ab und empfängt nach einem Versionswechsel nicht, bricht `install_kern_run` vor `install_cli` ab: Der Merkzettel bleibt, `update` und `rollback` gehen beide noch. Lehnt Telegram den Bot-Schlüssel ab, endet auch dieser Lauf nur unvollständig: Den Schlüssel ändert `reconfigure core`, und das sperrt der Merkzettel. Fehlt nach einem Rückweg nur der Empfang, gilt er als eingespielt, und `BOT_WAIT` übernimmt.
- **Ausfälle meldet der master** (`kern_watch`, Schritt im Minuten-Lauf): Fehlt zehnmal in Folge die Antwort auf `/health`, bekommt der Owner eine Nachricht (`core.heartbeat.alert.kern.compose`), je Ausfall eine; erst eine gesunde Antwort macht wieder scharf. Der Stand steht als `KERN_DOWN` in `update-tick.state`. Außerhalb des Erinnerungs-Fensters zählt er weiter und sendet später; bei belegter Update-Sperre beginnt er neu; braucht kein Paket den Dienst, ist niemand gekoppelt oder fehlt `kern.env`, während n8n die Nachrichten annimmt oder ein Rückweg offen ist, bleibt er still. Nicht erkannt: ein Dienst, der abstürzt und dazwischen kurz antwortet. Antwortet er, nennt aber seinen App-Eingang nicht lauschend (`app.listening: false`), gelten dieselben Regeln mit eigenem Stand `APP_DOWN` und eigener Nachricht (`core.heartbeat.alert.overview.compose`); das Feld fehlt bei Versionen ohne App-Eingang und zählt dann nicht.
- **`doctor` zu den API-Schlüsseln:** Er fragt Anthropic und Google einmal, ob sie den gespeicherten Schlüssel noch annehmen (kostenlose Modell-Liste). Rot ist nur eine Ablehnung durch Anthropic; ohne Netz, bei Überlastung oder Störung steht „nicht geprüft“ da. Mit der Test-Weiche `LIFEAGENTS_LLM_UPSTREAM` fragt er nie.
- **`doctor` zur Übersicht:** Er fragt zuerst `/health`, dann die Seite unter der Adresse, die der Knopf im Chat trägt. Port 5678 allein beweist nichts, dort kann ein Rest von n8n antworten. Ist sie schon auf dem Rechner weg, schweigen die Prüfungen am Rand und über die Domain. Ein laufender Container `n8n` oder `gateway` ist rot.
- **Versionswechsel und Rückweg:** n8n hält zuerst an, dann der Dienst, damit keine Nachricht mehr an ihn geht. Beim Rückweg steht er vor dem Tausch der Datenbank, denn beendete Sitzungen baute er sofort neu auf. Direkt danach geht `kern.env` weg, noch vor jedem Vermerk: Mit ihr liefen seine Zeitpläne auf den zurückgeholten Daten neben denen von n8n. Startete ihn nach einem Abbruch schon jemand mit ihr, hält ihn der nächste Minuten-Lauf an. Die alte Version schreibt sie beim Einspielen neu, falls sie den Dienst kennt.
- **Owner getrennt:** Nennt `kern.env` ein anderes Telegram-Konto als die Datenbank, hält der Dienst an und die Datei geht, auch wenn die Update-Sperre belegt ist oder der Abgleich sonst ausfällt. Lässt er sich nicht anhalten (`compose.yml` nicht lesbar), startet er ohne die Datei neu und wartet nur noch. Geht auch das nicht, bleibt sie liegen, damit `doctor` und der nächste Lauf es sehen.
- **Eingang im Dienst** (`KERN_INGRESS` in `compose.yml`): Bei `on` holt der Dienst die Nachrichten selbst ab, darum läuft er auch ohne Owner (`OWNER_CHAT_ID` und `KERN_CRONS_READY` leer, also ohne Zeitpläne), und Trennen tauscht nur das Konto, statt ihn anzuhalten (nur wenn sich `kern.env` nicht schreiben lässt, hält er doch an). Der Einbau löst vorher die Webadresse bei Telegram und gilt erst nach einem echten Abruf als gelungen (`kern_receives` in `lib/runtime.sh`). Ein Update auf eine solche Version hält vor dem master-Wechsel und vor jedem weiteren Versuch an, wenn Telegram nicht antwortet (Grund `telegram`). Solange das laufende master-Abbild und `VERSION` verschiedene Versionen nennen, gleichen Paket-Befehle und Koppeln den Dienst nicht ab.
- **`KERN_SECRET`** (`core.env`) schützt die Adressen des Dienstes und wird wie `INGRESS_ID_KEY` einmal erzeugt; aus n8n ruft ihn kein Ablauf mehr.
- **npm-Pakete** stecken im master-Abbild (`/opt/lifeagents/kern_modules`), gebaut nach Sperrdatei und ohne Installations-Skripte. Auf dem Gerät wird nie etwas nachgeladen.
- **Nachsehen:** `lifeagents runs` (letzte Läufe, `-n 200` mehr davon, `--errors` nur gescheiterte), `docker logs lifeagents-kern`.

### Auslieferung des master-Images

- **Ablauf je Release** (Job `freigabe` in `version.yml`, ein Klick des Owners): Image für amd64 und arm64 bauen → hochladen (GitHub Container Registry, anonym ladbar) → Pin-Commit in `compose.yml` → Tag → `release.yml` → Job `sign`.
- **Henne-Ei:** Das Image enthält `compose.yml` immer mit der neutralen Zeile, sonst änderte das Eintragen des Pins seinen eigenen Digest. Zwischen dem Commit im Label `org.opencontainers.image.revision` und dem Tag darf sich darum nur die Pin-Zeile ändern (`scripts/lib/release_images.ps1`).
- **Sperre:** Einen Release-Tag ohne frischen Pin weisen schon das Anlegen und der Push ab (`scripts/release_pin_guard.ps1`, gerufen von `dev_cycle_guard` und dem pre-push-Haken). Nicht umgehen: Tags legt nur `version.yml` an.
- Das Image ist nicht bit-reproduzierbar (apt lädt die aktuellen Debian-Pakete); der Digest im signierten Tag ist die Wahrheit.

## n8n-Patches

Mechanik und Tabelle: `lib/n8n_patches.sh`. Verworfen: patch-package, `pnpm patch` und npm `overrides` (setzen ein eigenes Projekt-Manifest voraus, n8n liegt im unveränderlichen Image); ein Fork oder der Community-Ersatz-Agent ([better-ai-agent](https://github.com/fjrdomingues/n8n-nodes-better-ai-agent), seit 2025 ungepflegt, eigener Node-Typ), der mehr kostet als er nützt.

Die vier verbliebenen Abläufe nutzen weder Karten-Knoten noch Chat-Memory; die beiden Patches fallen mit dem Ende von n8n weg.

- **`hitl-chat-no-link-fallback`:** Scheitert Telegrams Vorprüfung, stoppt n8n nach drei Versuchen mit Fehler, statt still auf Link-Knöpfe auszuweichen. `doctor` prüft die Patches nicht mehr, weil n8n still steht. Test `scripts/dev/n8n_patch_test.ps1`.
- **`memory-revive-ai-message`** ([#41554](https://github.com/n8n-io/n8n/issues/41554)): Kommt eine frühere Werkzeug-Runde serialisiert zurück, bricht die Postgres-Chat-Memory mit `message.toDict is not a function` ab. Der Attrappen-Weg löst den Abbruch nicht aus, auch nicht auf 2.45.7 mit Karte (Probe). Die Korrektur bleibt, weil der n8n-Quelltext den Weg offen lässt.
- **Von n8n behoben, bei uns weiter bewacht:** Speichern nur der letzten Werkzeug-Runde ([#43536](https://github.com/n8n-io/n8n/pull/43536), Gratis-Fall `[memory-all-rounds]`) und verlorene Angaben nach einem Denkblock ([#41241](https://github.com/n8n-io/n8n/pull/41241), Mock-Feld `replay_lost`; Symptom: Das Modell wiederholt den Aufruf mit neuer Bestätigungskarte).
- **Denkblöcke im Chat-Speicher** filtert die Datenbank (`agent.chat_memory_guard_init.sql`), nicht der Patch: Die Sperre gilt für jeden Schreiber und überlebt das Löschen des Patches. Symptom ohne sie: 400 von Anthropic, weil die Signatur eines Denkblocks nur für den unveränderten Gesprächsanfang gilt.
- **Pin-Wechsel:** neue Fassung hashen (`sha256sum` im Substrat) und eintragen, oder den Patch löschen, wenn n8n den Fehler behoben hat; dazu den `subpath` jedes Patch-Mounts in `compose.yml` auf `<id>@<neue Version>` (`contract_lint` 33). amd64 und arm64 liefern dieselbe Datei; weichen sie ab, braucht die Korrektur je Fassung eine Zeile.
- **Probe beim Pin-Wechsel:** im Test-Verbund alter Verbund → Abbild des Branches → `lifeagents rollback --yes`. Nur sie fand, dass n8n einen Workflow nicht veröffentlicht, dessen Knoten einen nicht vorhandenen Zugang nennt. Test-Weichen gehen beim Update verloren.

## Von Hand prüfen

**Terminal-Installer mit gum:** Wegwerf-Container `docker run --rm -v <repo>:/repo:ro -v <proben>:/probe:ro debian:12 bash /probe/<probe>.sh`; unter PowerShell die Befehle in eine Skript-Datei legen, nie inline `bash -c`.

- Darin jq und gum (Version und Prüfsumme aus `lib/common.sh`, nach `$LIFEAGENTS_LIB/bin`), `LIFEAGENTS_DIR`, `LIFEAGENTS_LIB` und `REPO_ROOT` setzen, die Bibliotheken wie der passende Arm in `lifeagents.tpl` sourcen.
- Eingaben per `script -qec "<befehl>" /dev/null`. Ohne gum: `GUM_DISABLE=1 TERM=dumb`; mit gum: `TERM=xterm-256color`.
- Tasten verzögert senden: `( sleep N; printf '\r' ) | script …` (Esc `\x1b`, Pfeil runter `\x1b[B`). gum verwirft beim Start gepufferte Eingaben; über einen Windows-Bind-Mount mindestens 8 s je Taste.

## Entscheidungen (bei uns anders — belegt)

- **1.1/1.4 Nacktes `lifeagents` und nacktes Nomen öffnen ein Verb-Menü** statt des Hilfetexts (gh, npm, kubectl): Kommando-geübte Nutzer hat die Ein-Owner-Appliance nicht. Das gilt nur, solange die Ausgabe ohne Terminal byte-identisch bleibt, Argumente das Menü immer umgehen und Esc zur klassischen Hilfe führt. Kein eigenes Verb `menu`.
- **Abbruch einer Auswahl = leere Ausgabe und `return 0`,** kein Exit-Code: In einer Kommandosubstitution unter `set -e` beendete er das Skript. Ebenso kein `die` bei leerem Wert, es verpufft in der Subshell; stattdessen prüft `contract_lint` 12e die Manifeste.
- **`household` bündelt Personen und die Sperre unbekannter Anklopfer** unter einem Nomen, wie `package` mehrere Belange bündelt.
- **Kein whiptail/dialog, gum nur optional:** Unser Genre ist der lineare Installer (rustup, Coolify). Ein Alternate-Screen verdrängte Pairing-Code und Zugänge aus dem Scrollback; `gum choose` zeichnet inline.
- **Keine Vorab-Frage „<Zugang> einrichten? [j/N]“** (Copier `when:`): Enter auf die erste Frage ist die Entscheidung. `value_prefix` ist flach statt eines Template-Strings. `package reconfigure` ist ein eigenes Verb, weder erneutes `install` noch Teil von `config`.
- **Kein `NONINTERACTIVE`/`CI`-Schalter** (Homebrew): `--unattended` und „kein Terminal“ decken CI und Substrat. Kein RFC-8628-Code-Alphabet, weil der Code im Deep-Link steckt. Vertagt: Owner-chat_id zur Laufzeit statt eingebacken.
- **Fehlender Pflicht-Schlüssel ohne Terminal:** Abbruch nur bei der Erstinstallation, ein Bestand hält das Update an (Muster unattended-upgrades). Sonst legte ein Release mit neuem Pflicht-Schlüssel den Bot lahm. Host-Fragen bleiben eine Tabelle (`_host_key_def`), kein Manifest-Block.
- **`setMyCommands` ist ein Deploy-Schritt** (Discord.js `deploy-commands`), kein Workflow-Node. **Je Sprache über `language_code`, nicht je Person:** Ein Menü je Person müsste der Bot bei jedem Sprachwechsel neu setzen.
- **Menü, Bot-Name und Knopf setzt ein Lauf einmal am Ende,** nicht je Paket: Ein Update mit fünf Paketen brauchte sonst etwa 80 Telegram-Aufrufe.
- **Kein mengen-basiertes Prune** (kubectl ApplySet, Flux) für Workflows und Zugänge: Workflows tragen kein Besitz-Etikett, Namen fremder API-Zugänge nicht einmal ein Paket-Präfix. Stattdessen explizite Tombstones im Manifest.
- **Owner-Anlage über `/rest/owner/setup`** statt `N8N_INSTANCE_OWNER_MANAGED_BY_ENV`: Das wirkt nur beim allerersten Start (n8n PR #27859), danach scheitert das Erzeugen des API-Schlüssels mit 401.
- **Paket-Zustand als gespeicherte Projektion** (`installed_packages`, `/help`) statt einer Render-fn zur Laufzeit.
- **`TRUSTED_PROXIES`** ist kein Vertrauen in X-Forwarded-For wie bei Home Assistant, Gitea, Immich (das regelt bei uns `N8N_PROXY_HOPS`) und keine Firewall: Der Rand gibt ohnehin nur die Pfad-Liste frei.
- **Eigener Reverse Proxy nur als Hintertür:** Tunnel und FritzBox decken Familien ohne Server-Wissen; wer schon einen Proxy betreibt, setzt `REACH_MODE=proxy`, `DOMAIN` und `TRUSTED_PROXIES` per Antwort-Datei.
- **Backup mit `pg_dump` und `gpg`** statt einer eigenen Engine in der Datenbank (deren einziger Grund war die Sicherung über den Chat). Über Versionen hinweg nur bei passendem Tabellen-Aufbau: Im Manifest erklärte Entfernungen und Umbenennungen rechnet der Restore um, danach gleicht er an wie ein Update. Migrationen, die Zeilen umformen, holt er nicht nach.
- **Die Sicherung nimmt keine n8n-Geheimnisse mit** (anders als GitLab `gitlab-secrets.json`, Nextcloud AIO, Home Assistant und n8n selbst mit `N8N_ENCRYPTION_KEY`): Sie enthält keine n8n-Tabellen. Zugänge reisen als env-Werte und werden auf dem Ziel neu angelegt, der Mini-App-Schlüssel folgt dem Bot-Schlüssel, der Sicherungs-Schlüssel kommt über das Notfallblatt. n8n-Protokolle, -Benutzer und -API-Schlüssel entstehen neu.
- **Gateway-Messung mit Anthropic-Feldnamen** statt OTel-GenAI (dort noch „Development“).
- **Kern im Container ohne gespiegelte Rechner-Pfade** (anders als Coolify, dessen Upgrade-Skript relative Bind-Pfade gleich benennen muss): nur benannte Volumes, einziger Bind ist der Socket. Den Sicherungs-Ordner erreichen Kurzlauf-Container (`rt_host_*`).
- **Kein Update per neuem `docker run` aus dem Einstieg** (Nextcloud AIO, Coolify): Updates kommen signiert im Chat, ohne App und mit Sicherung vorher. Darum gibt der Kern an das Abbild der Installation weiter und legt nie selbst einen anderen Stand an.
- **Node-Entscheid (Owner):** Wir bleiben bei Node 24 LTS für master und Gateway (`contract_lint` 33). Nur das n8n-Image bringt sein eigenes Node 26 mit; Patches und Installer rechnen damit nicht.
