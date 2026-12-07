#Requires -Version 7.6
# Dot-gesourct von scripts/dev/real_ingress_test.ps1 und cron_text_test.ps1 (nach test_n8n_state.ps1): Helfer der Bild-Karten-Faelle
# (ribk* in tests/agent/core/real_ingress_cases_cards.json, card_renderer in den cron_text-Faellen). Braucht Get-TestN8nTarget aus test_n8n_state.ps1 und $Container des Treibers.

# Set-TestCardRenderer -Container <c> -On|-Off — der Bild-Maler (provisioning/card_renderer, Pod-Port 127.0.0.1:8085) fuer
# Bild-Karten-Faelle an- bzw. abschalten (abgeschaltet = Ersatz Text-Liste): der Dienst <project>-cards des Test-Verbunds
# (docker start/stop). Rueckgabe $true, wenn /health danach antwortet (On) bzw. nicht mehr antwortet (Off).
function Set-TestCardRenderer {
    param([Parameter(Mandatory)][string]$Container, [switch]$On, [switch]$Off)
    $target = Get-TestN8nTarget -Container $Container
    & docker $(if ($On) { 'start' } else { 'stop' }) "$($target.Project)-cards" 2>$null | Out-Null
    for ($i = 0; $i -lt 40; $i++) {
        & docker exec $target.Master sh -c 'curl -sf http://127.0.0.1:8085/health >/dev/null' 2>$null | Out-Null
        $up = ($LASTEXITCODE -eq 0)
        if ($up -eq [bool]$On) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

# Knopf-Daten eines gesendeten Fotos (ohne Knoepfe: leer; inline_keyboard ist dann $null, die Pipe liefe sonst einmal mit $null).
function Get-PhotoButtonData($Body) {
    @(@($Body.reply_markup.inline_keyboard) | Where-Object { $null -ne $_ } | ForEach-Object { @($_) } | ForEach-Object { "$($_.callback_data)" })
}

# Knopf-Daten gegen Anfaenge: gleiche Zahl, jeder Knopf beginnt mit seinem Anfang. Fuer Knoepfe mit erst im Lauf vergebener Id
# (q:<frage-id>:<key>); geteilt von Test-CasePhotos (data) und cron_text_test.ps1 (data, photo_data).
# Test: scripts/dev/card_case_checks_test.ps1
function Test-ButtonPrefixes([string[]]$Got, [string[]]$Want) {
    $Got = @($Got); $Want = @($Want)
    if ($Got.Count -ne $Want.Count) { return $false }
    for ($i = 0; $i -lt $Want.Count; $i++) { if (-not $Got[$i].StartsWith($Want[$i], [StringComparison]::Ordinal)) { return $false } }
    return $true
}

# Bild-Karten (agent.tool_show_list): expect_photos {count, button, texts} = genau count sendPhoto an den Fall-Chat, jedes mit
# protect_content und PNG-Datei, Knopf-Daten button nur am letzten; texts = Zahl der sendMessage an den Fall-Chat (Ankuendigung,
# Text-Liste); buttons = Knopf-Daten je Foto statt button (zweiter Versuch desselben Fotos, leer = ohne Knopf); data = Anfaenge der
# Knopf-Daten jedes Fotos (Test-ButtonPrefixes, wie im Cron-Test). Ohne Bild-Fall: count 0 heisst „kein Foto“ (Text-Liste als Ersatz).
function Test-CasePhotos($Tc, $Reqs) {
    if ($null -eq $Tc.expect_photos) { return $true }
    $e = $Tc.expect_photos
    $mine = @($Reqs | Where-Object { "$($_.body.chat_id)" -eq "$($Tc.chat_id)" })
    $photos = @($mine | Where-Object { "$($_.method)" -eq 'sendPhoto' })
    $texts = @($mine | Where-Object { "$($_.method)" -eq 'sendMessage' })
    $ok = $true
    if ($photos.Count -ne [int]$e.count) { $ok = $false; Write-Host "    sendPhoto: $($photos.Count) (erwartet $($e.count))" -ForegroundColor Red }
    for ($i = 0; $i -lt $photos.Count; $i++) {
        $b = $photos[$i].body
        if ("$($b.protect_content)" -ne 'true' -or $b.doc_png -ne $true) { $ok = $false; Write-Host "    Foto $($i + 1): protect_content=$($b.protect_content) png=$($b.doc_png)" -ForegroundColor Red }
        $data = Get-PhotoButtonData $b
        if ($null -ne $e.data) {
            $pre = @($e.data | Where-Object { $null -ne $_ })
            if (-not (Test-ButtonPrefixes $data $pre)) { $ok = $false; Write-Host "    Foto $($i + 1): Knopfdaten '$($data -join ',')' (erwartet Anfaenge '$($pre -join ',')')" -ForegroundColor Red }
            continue
        }
        $want = if ($null -ne $e.buttons) { @(@($e.buttons)[$i] | Where-Object { $_ }) } elseif ($i -eq $photos.Count - 1 -and $e.button) { @("$($e.button)") } else { @() }
        if (($data -join ',') -ne ($want -join ',')) { $ok = $false; Write-Host "    Foto $($i + 1): Knopf '$($data -join ',')' (erwartet '$($want -join ',')')" -ForegroundColor Red }
    }
    if ($null -ne $e.texts -and $texts.Count -ne [int]$e.texts) { $ok = $false; Write-Host "    sendMessage: $($texts.Count) (erwartet $($e.texts))" -ForegroundColor Red }
    return $ok
}

