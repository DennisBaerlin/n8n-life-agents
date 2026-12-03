#Requires -Version 7.6
# test_install_env.ps1 -- die eine Adresse fuer die Eingaben einer Test-Installation: welche .env-Schluessel TEST_<x> als welcher
# Kern-Schluessel in die Installation gehen, und die festen Test-Schalter. Verwender: scripts/lib/test_stack.ps1 (Zusatz-Zeilen der
# Antwort-Datei ueber tests/wizard/render_ci_answers.js --extra-stdin, ConvertTo-TestStackExtra); doc_lint 7b (Get-TestInstallEnvMap).
# Test: scripts/dev/test_stack_test.ps1.
# Dot-sourcen.

# Bot-Token einer Test-Installation: immer erfunden. n8n ruft beim Aktivieren des Orchestrators setWebhook auf und biegt den Webhook
# des Bots auf die Substrat-Adresse (Dev-Profil: https://example.com/), ein echter Test-Bot waere danach fuer jede andere Installation
# stumm. Die Suiten brauchen den echten Bot nicht: sie laufen ueber Harness-Webhooks und die Telegram-Attrappe.
$script:TestInventedBotToken = '1000001:inventedTokenForTheMockTelegram00'
# Gepairte Telegram-uid des Fixture-Owners, eine Adresse fuer Installation (OWNER_CHAT_ID, test_stack.ps1) und Treiber-Skripte
# (Set-OwnerTelegramPairing). Die Case-Daten in tests/agent/core/real_ingress_cases.json tragen denselben Wert als chat_id/from_uid.
$script:TestOwnerTelegramUid = 880055071

# Get-TestInstallEnvMap <repo> -- feste Liste + je Paket die env-Namen aus manifest.json credentials (§3.8, env[] = der
# Kern-Env-Name; das Substrat reicht TEST_<name> -> <name>, _inject_manifest_credentials liest env-override-first). doc_lint 7b
# prueft die abgeleiteten TEST_*-Schluessel gegen .env.example mit derselben Ableitung.
function Get-TestInstallEnvMap([string]$RepoRoot) {
    $map = [ordered]@{
        'TEST_N8N_OWNER_EMAIL'    = 'N8N_OWNER_EMAIL'
        'TEST_N8N_OWNER_PASSWORD' = 'N8N_OWNER_PASSWORD'
        'TEST_N8N_ENCRYPTION_KEY' = 'N8N_ENCRYPTION_KEY'
        'TEST_PG_PASSWORD'        = 'N8N_DB_PASSWORD'
        'TEST_TELEGRAM_BOT_TOKEN' = 'TELEGRAM_BOT_TOKEN'
        'TEST_TELEGRAM_CHAT_ID'   = 'OWNER_CHAT_ID'
        'TEST_GOOGLE_API_KEY'     = 'GOOGLE_API_KEY'
        'TEST_ANTHROPIC_API_KEY'  = 'ANTHROPIC_API_KEY'
        'TEST_HARNESS_SECRET'     = 'TEST_HARNESS_SECRET'
        'TEST_OWNER_FIRST_NAME'   = 'OWNER_FIRST_NAME'
        'TEST_OWNER_LAST_NAME'    = 'OWNER_LAST_NAME'
        'TEST_OWNER_BIRTH_DATE'   = 'OWNER_BIRTH_DATE'
        'TEST_OWNER_LANGUAGE'     = 'OWNER_LANGUAGE'
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | Sort-Object Name)) {
        $mfPath = Join-Path $pkgDir.FullName 'manifest.json'
        if (-not (Test-Path $mfPath)) { continue }
        $mf = [System.IO.File]::ReadAllText($mfPath, $utf8) | ConvertFrom-Json
        if ($null -eq $mf.credentials) { continue }
        foreach ($credProp in ($mf.credentials.PSObject.Properties | Where-Object { $_.Name -notlike '_*' })) {
            if ($null -eq $credProp.Value.env) { continue }
            # Property-NAME = der Kern-Env-Key (z. B. ADZUNA_APP_ID); .field ist das n8n-Credential-Datenfeld, nicht der Env-Name.
            foreach ($envKeyProp in $credProp.Value.env.PSObject.Properties) {
                if (-not $map.Contains("TEST_$($envKeyProp.Name)")) { $map["TEST_$($envKeyProp.Name)"] = [string]$envKeyProp.Name }
            }
        }
    }
    return $map
}

# Get-TestDevSwitches -- feste Schalter jeder Test-Installation, Reihenfolge = Zeilen-Reihenfolge der Zusatz-Zeilen:
#   TEST_HARNESS_HEADER=X-Test-Auth     die Harness-Webhooks nutzen httpHeaderAuth und alle Test-Skripte senden X-Test-Auth;
#                                       inject_credentials.sh nimmt sonst x-harness-secret -> infra_test bekaeme 403.
#   LIFEAGENTS_HITL_CHAT_APPROVAL       true nur mit -HitlChatApproval: das Substrat hat keine echte Domain, die Selbst-Probe in
#                                       deploy_workflows.sh (_hitl_chat_approval) bliebe sonst bei Link-Knoepfen (Prod-Weg ohne Domain).
#   LIFEAGENTS_DEPLOY_FULL              1 nur mit -FullDeploy (Not-Schalter, sonst nur neue/geaenderte Workflows).
#   LLM_GATEWAY_KEEPALIVE_HOURS=0       ein stundenlang laufendes Substrat stupste sonst bis zu 24 h den Cache auf dem
#                                       Entwickler-Schluessel an (kostet ohne Nutzen); die Mechanik prueft llm_gateway_test (k).
#   LLM_GATEWAY_SERIAL_TOOLS            nur wenn gesetzt (0|1): Probelauf parallele Werkzeug-Aufrufe; ungesetzt = Standard an.
#   BOT_PROFILE_PHOTO=0                 eine Installation mit echtem Test-Bot setzte ihm sonst ein Bild (bot_profile_photo_test
#                                       prueft die Mechanik gegen den Mock).
#   TELEGRAM_WEBHOOK_TAKEOVER=1         der Test-Bot ist vom vorigen oder einem parallelen Substrat noch verbunden; ohne den
#                                       Schalter bricht die Erstinstallation vor jeder Aenderung ab (telegram_webhook_preflight).
#   CRON_DISABLE=refresh_fx_rates …     Liste von cron_enable-Schluesseln, die der Seed auf false setzt. Der Wechselkurs-Cron holt 30 s nach dem
#                                       n8n-Start Feed und 5 Jahre EZB aus dem echten Netz: ~160 Waehrungen und ~38000 Kurse in jedem
#                                       Substrat, Faelle mit eigenen Kursen (ON CONFLICT DO NOTHING) liefen gegen Zufallswerte. Der Seed setzt den
#                                       Wert, bevor das Paket seine Workflows bekommt (ein `config set` danach kaeme zu spaet); ein Fall, der den
#                                       Abruf braucht, schaltet ihn selbst ein und danach wieder aus (cron_text_cases ctf09). Der Marktpreis-Abruf
#                                       bleibt per cron_enable an: tool_book_stock_buy ruft ihn beim Kauf als Sofort-Abruf, die e2e-Faelle nutzen
#                                       das. Der Substrat-Unterschied zur Auslieferung (Kurs-Abruf aus) ist gewollt; fn_fx_feed_gap und die
#                                       Berater-Hinweise pruefen die DB-Tests mit eigener Config. Waechter: scripts/dev/test_stack_test.ps1
#                                       (Schluessel steht im Manifest), tests/mock_runtime/seed_cron_disable_cases.sh (SQL-Text),
#                                       backup_roundtrip_test.ps1 (Fall fxcfg); Mechanik: _seed_cron_disable in seed_data.sh.
#   CRON_DISABLE=… backup_telegram_copy Die Tick-Schleife schickt sonst bei der ersten faelligen Tages-Sicherung die Kopie in den Chat des
#                                       gepaarten Test-Owners, mitten in eine Suite.
#   SCHEDULE_QUIET_DEFAULTS=1           Zeitgeber mit Standard-Zeitplan werden abgeschaltet eingespielt (provisioning/lib/quiet_schedules.sh):
#                                       Suiten sehen so zu jeder Uhrzeit nur Nachrichten, die sie selbst ausloesen. Suiten starten Crons ueber
#                                       'Test run' (Start-TestCron); wer den echten Zeitgeber braucht, stellt ihn per `lifeagents config set
#                                       schedule` auf einen anderen Wert, `reset` stellt ihn wieder still. Waechter: scripts/infra_test.ps1,
#                                       tests/mock_runtime/quiet_schedule_cases.sh.
function Get-TestDevSwitches {
    param([switch]$HitlChatApproval, [switch]$FullDeploy, [string]$SerialTools = '')
    if ($SerialTools -and $SerialTools -notin @('0', '1')) { throw "LLM_GATEWAY_SERIAL_TOOLS nur 0 oder 1, nicht '$SerialTools'." }
    $s = [ordered]@{
        'TEST_HARNESS_HEADER'           = 'X-Test-Auth'
        'LIFEAGENTS_HITL_CHAT_APPROVAL' = $(if ($HitlChatApproval) { 'true' } else { 'false' })
        'LIFEAGENTS_DEPLOY_FULL'        = $(if ($FullDeploy) { '1' } else { '0' })
        'LLM_GATEWAY_KEEPALIVE_HOURS'   = '0'
    }
    if ($SerialTools) { $s['LLM_GATEWAY_SERIAL_TOOLS'] = $SerialTools }
    $s['BOT_PROFILE_PHOTO'] = '0'
    $s['TELEGRAM_WEBHOOK_TAKEOVER'] = '1'
    $s['CRON_DISABLE'] = 'refresh_fx_rates backup_telegram_copy'
    $s['SCHEDULE_QUIET_DEFAULTS'] = '1'
    return $s
}