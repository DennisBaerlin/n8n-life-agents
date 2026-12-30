#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, $RepoRoot, Read-Manifest, $errors): Pruefung (44).
# ---------------------------------------------------------------
# (44) KNOPF-AUSGANG (docs/reference/packages.md *Knopf-Ausgang*, Vertrag docs/package-contract.md §2 callback_handlers):
#     Nach einem Tipp bleibt der Text der alten Nachricht stehen; ein Handler liefert hoechstens eine Ergebnis-Zeile
#     (edit.append) oder eine neue Nachricht (reply), nie einen Ersatz-Text (edit.text). Geprueft wird der Rumpf jeder
#     handler_fn aus den callback_handlers-Bloecken und jeder answer_fn aus core.prompt_kinds (Core-Arten im Seed von
#     agent.chat_prompts_init.sql, Paket-Arten im Manifest-Block prompt_kinds). Nicht erkannt: ein edit-Objekt, das erst in einer Variable entsteht (dafuer der DB-Test des Handlers).
#     Dazu: jeder Knopf-Text hat seine Vergangenheitsform <key>_done, kein Knopf-Text ist allgemein, und nach einem Tipp steht nichts
#     doppelt (unten). Die Gegenproben (Selbst-Asserts) laufen bei jedem Lauf.
# ---------------------------------------------------------------
$beBad = "'edit'\s*,\s*jsonb_build_object\((?:[^()]|\([^()]*\))*?'text'\s*,|'edit'\s*,\s*'\{[^}]*`"text`""
function Get-FnBody([string]$Fn) {
    $pat = 'FUNCTION\s+' + [regex]::Escape($Fn) + '\s*\('
    foreach ($f in (Get-ChildItem (Join-Path $pkgDir '*\db\migrations\R__fn_*.sql') -ErrorAction SilentlyContinue)) {
        $t = [System.IO.File]::ReadAllText($f.FullName)
        $m = [regex]::Match($t, $pat)
        if ($m.Success) { $e = $t.IndexOf('$$;', $m.Index); return @{ File = $f.Name; Body = $(if ($e -gt 0) { $t.Substring($m.Index, $e - $m.Index) } else { $t.Substring($m.Index) }) } }
    }
    $null
}
$beFns = @{}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.callback_handlers) { continue }
    foreach ($p in $mf.callback_handlers.PSObject.Properties) { if ($p.Value.handler_fn) { $beFns["$($p.Value.handler_fn)"] = "callback_handlers '$($p.Name)' ($($pdir.Name))" } }
}
# Paket-Arten der offenen Frage: Manifest-Block prompt_kinds { "<kind>": { answer_fn, on_reply } }.
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.prompt_kinds) { continue }
    foreach ($p in $mf.prompt_kinds.PSObject.Properties) { if ($p.Name -ne '_comment' -and $p.Value.answer_fn) { $beFns["$($p.Value.answer_fn)"] = "prompt_kinds '$($p.Name)' ($($pdir.Name))" } }
}
$pkInit = Join-Path $pkgDir 'core\db\agent.chat_prompts_init.sql'
if (Test-Path $pkInit) {
    foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($pkInit), "\(\s*'([a-z_]+)'\s*,\s*'([a-z][a-z0-9_]*\.[a-z][a-z0-9_]*)'\s*,\s*'[a-z_]+'\s*\)")) {
        $beFns[$m.Groups[2].Value] = "prompt_kinds '$($m.Groups[1].Value)'"
    }
}
if ($beFns.Count -lt 5) { $errors.Add("KNOPF-AUSGANG: nur $($beFns.Count) Handler gefunden -- Manifest- oder Seed-Form geaendert? (Pruefung (44) liefe sonst leer)") }
foreach ($fn in $beFns.Keys) {
    $b = Get-FnBody $fn
    if (-not $b) { $errors.Add("KNOPF-AUSGANG: $fn ($($beFns[$fn])) ohne R__fn-Datei -- Rumpf nicht pruefbar."); continue }
    if ($b.Body -match $beBad) { $errors.Add("KNOPF-AUSGANG: $fn ($($beFns[$fn]), $($b.File)) ersetzt den Text der getippten Nachricht (edit.text) -- nur edit.append (Ergebnis-Zeile) oder reply (neue Nachricht).") }
}
# Gegenprobe: Ersatz-Text wird erkannt, Ergebnis-Zeile und reply nicht.
foreach ($c in @(@{ t = "RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('text', v));"; bad = $true },
                 @{ t = "RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', f(a, b), 'text', v));"; bad = $true },
                 @{ t = "RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('append', v), 'reply', jsonb_build_object('text', w));"; bad = $false })) {
    if (($c.t -match $beBad) -ne $c.bad) { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Pruefung (44) verfehlt: $($c.t)") }
}

# Vergangenheitsform je Knopf-Text (Owner-Entscheid, Lesen zur Laufzeit core.fn_tap_line): jeder Katalog-Key, der als Knopf-Text
# dient, hat in derselben Paket-Datei ein Geschwister <key>_done (locale_lint (4) haelt en/ko gleich). Knopf-Text ist jeder Key
# mit Namensteil btn/button, auch als Wortteil (loan_end_btn_full, pause_btn), jeder Key in einer Tastatur der gebauten Workflows
# und die Bestaetigungs-Knoepfe ohne diesen Namensteil ($beBtnExtra, nur mit Grund ergaenzen). Ausgenommen: die Start-App
# core.desktop.* und der Menue-Knopf der Mini-App core.app.menu_button (oeffnet die App, kein Tipp mit callback_data).
$beBtnExtra = @('core.hitl.cancel', 'finance.hitl.accept_depot_risk', 'finance.dialog.emoji_more')
function Get-ButtonKey([hashtable]$Cat, [string[]]$Used) {
    # Ein Key ist selbst eine Vergangenheitsform, wenn es ihn ohne '_done' als Knopf gibt (estate.dialog.btn_done ist ein Knopf).
    $own = @($Cat.Keys | Where-Object { $_ -match '[._](btn|button)([._]|$)' -and $_ -notmatch '^core\.desktop\.|^core\.app\.menu_button$' -and -not ($_ -match '^(.+)_done$' -and $Cat.ContainsKey($Matches[1])) })
    @(@($own) + @($Used) | Sort-Object -Unique | Where-Object { $Cat.ContainsKey($_) })
}
function Get-MissingDoneKey([hashtable]$Cat, [string[]]$Used) {
    @(Get-ButtonKey $Cat $Used | Where-Object { -not $Cat.ContainsKey("${_}_done") })
}
$beCat = @{}
foreach ($lf in (Get-ChildItem (Join-Path $pkgDir '*\locales\de.json') -ErrorAction SilentlyContinue)) {
    $j = [System.IO.File]::ReadAllText($lf.FullName) | ConvertFrom-Json
    foreach ($q in $j.PSObject.Properties) { if (-not $q.Name.StartsWith('_')) { $beCat[$q.Name] = $true } }
}
$beUsed = @($beBtnExtra)
foreach ($wf in (Get-ChildItem (Join-Path $pkgDir '*\workflows\*.json') -ErrorAction SilentlyContinue)) {
    $w = $null; try { $w = [System.IO.File]::ReadAllText($wf.FullName) | ConvertFrom-Json } catch { continue }
    foreach ($n in @($w.nodes)) {
        $t = @(foreach ($r in @($n.parameters.inlineKeyboard.rows)) { foreach ($b in @($r.row.buttons)) { "$($b.text)" } }) +
             @("$($n.parameters.approvalOptions.values.approveLabel)", "$($n.parameters.approvalOptions.values.disapproveLabel)")
        foreach ($x in $t) { foreach ($m in [regex]::Matches($x, "\['([a-z0-9_]+\.[a-z0-9_.]+)'\]")) { $beUsed += $m.Groups[1].Value } }
    }
}
# Knoepfe an Fotos (Bild-Karten ueber das Relay, New-TelegramSendPhotoNode -ButtonsJs): die Texte entstehen im Code davor; in
# Workflows mit Relay-Foto zaehlt jeder Katalog-Key auf einer Code-Zeile mit button/btn als Knopf-Text.
function Get-PhotoButtonKey([string]$Code) {
    @(foreach ($ln in ($Code -split "`n")) { if ($ln -match '(?i)\b(button|buttons|btn\w*)\b') { foreach ($m in [regex]::Matches($ln, "'([a-z0-9_]+\.[a-z0-9_.]+)'")) { $m.Groups[1].Value } } })
}
foreach ($wf in (Get-ChildItem (Join-Path $pkgDir '*\workflows\*.json') -ErrorAction SilentlyContinue)) {
    $raw = [System.IO.File]::ReadAllText($wf.FullName)
    if ($raw -notmatch '__telegram/sendPhoto') { continue }
    $w = $null; try { $w = $raw | ConvertFrom-Json } catch { continue }
    foreach ($n in @($w.nodes)) { if ($n.parameters.jsCode) { $beUsed += @(Get-PhotoButtonKey "$($n.parameters.jsCode)" | Where-Object { $beCat.ContainsKey($_) }) } }
}
$gp = @(Get-PhotoButtonKey "const a = U.t('x.list.show');`nreturn { btn_text: U.t('x.list.show_text'), button: { text: U.t(n ? 'x.a' : 'x.b') } };")
if ((@($gp) -join ',') -ne 'x.list.show_text,x.a,x.b') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Foto-Knopf-Erkennung verfehlt: $(@($gp) -join ',')") }
# Dienst kern: Knoepfe stehen als { text: ...text('<key>'), data: ... } im Code.
function Get-KernButtonKey([string]$Code) {
    @(foreach ($m in [regex]::Matches($Code, "\{\s*text:\s*([^{}]*(?:\{[^{}]*\}[^{}]*)*?),\s*data:")) { foreach ($k in [regex]::Matches($m.Groups[1].Value, "'([a-z0-9_]+\.[a-z0-9_.]+)'")) { $k.Groups[1].Value } })
}
foreach ($src in $kernFiles) { $beUsed += @(Get-KernButtonKey $src.Text | Where-Object { $beCat.ContainsKey($_) }) }
$gn = @(Get-KernButtonKey "note({ text: t.text('x.note') }); buttons: [[{ text: t.text(n ? 'x.a' : 'x.b', { n: 1 }), data: ``help:`${n}`` }]]") -join ','
if ($gn -ne 'x.a,x.b') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Knopf-Erkennung im Dienst verfehlt: $gn") }
foreach ($k in (Get-MissingDoneKey $beCat $beUsed)) { $errors.Add("KNOPF-AUSGANG: Knopf-Text '$k' ohne Vergangenheitsform '${k}_done' im Katalog (de/en/ko) -- die getippte Nachricht zeigte sonst nur 'Gewählt: <Knopftext>'.") }
# Gegenprobe: ein Knopf ohne _done wird gemeldet, mit _done nicht, Start-App-Knoepfe und benutzte Keys werden mitgezaehlt.
$g = Get-MissingDoneKey @{ 'x.a.btn_go' = 1; 'x.a.btn_ok' = 1; 'x.a.btn_ok_done' = 1; 'core.desktop.kit.button' = 1; 'x.hitl.yes' = 1; 'x.a.pause_btn' = 1; 'core.app.menu_button' = 1 } @('x.hitl.yes')
if ((@($g) -join ',') -ne 'x.a.btn_go,x.a.pause_btn,x.hitl.yes') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Vergangenheits-Pruefung verfehlt: $(@($g) -join ',')") }
# Eindeutigkeit (core.fn_tap_line sucht ueber den Knopftext): ein Knopftext darf nicht zu zwei verschiedenen Vergangenheitsformen
# fuehren, und ein Knopftext mit Platzhaltern braucht festen Text daneben (sonst passte '{label}' auf jeden Knopf).
function Get-AmbiguousTapText([hashtable]$Txt) {
    $byText = @{}; $bad = @()
    foreach ($k in $Txt.Keys) {
        if ($k -notmatch '^(.+)_done$' -or -not $Txt.ContainsKey($Matches[1])) { continue }
        $btn = [string]$Txt[$Matches[1]]
        if (($btn -replace '\{[a-z_]+\}', '').Trim() -eq '') { $bad += "Knopftext nur aus Platzhaltern: $($Matches[1])" }
        if ($byText.ContainsKey($btn) -and $byText[$btn].done -ne [string]$Txt[$k]) { $bad += "Knopftext '$btn' fuehrt zu zwei Vergangenheitsformen ($($byText[$btn].key), $($Matches[1]))" }
        else { $byText[$btn] = @{ key = $Matches[1]; done = [string]$Txt[$k] } }
    }
    return ,$bad
}
foreach ($lang in 'de', 'en', 'ko') {
    $txt = @{}
    foreach ($lf in (Get-ChildItem (Join-Path $pkgDir "*\locales\$lang.json") -ErrorAction SilentlyContinue)) {
        $j = [System.IO.File]::ReadAllText($lf.FullName) | ConvertFrom-Json
        foreach ($q in $j.PSObject.Properties) { if (-not $q.Name.StartsWith('_')) { $txt[$q.Name] = $q.Value } }
    }
    foreach ($x in (Get-AmbiguousTapText $txt)) { $errors.Add("KNOPF-AUSGANG ($lang): $x -- Knopftext oder Vergangenheitsform angleichen.") }
}
$ga = Get-AmbiguousTapText @{ 'a.btn_x' = 'Aus'; 'a.btn_x_done' = 'Aus A'; 'b.btn_y' = 'Aus'; 'b.btn_y_done' = 'Aus B'; 'c.btn_z' = '{label}'; 'c.btn_z_done' = 'Z' }
if (@($ga).Count -ne 2) { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Eindeutigkeits-Pruefung verfehlt: $(@($ga) -join '; ')") }

# Spezifische Knopf-Texte (Owner-Entscheid, Regel docs/reference/ui.md *Knopf-Text*): ein Knopf sagt, was man bekommt oder was
# passiert, nie nur "Weiter", "OK" oder "Was jetzt?". Deterministisch geprueft wird eine Sperrliste allgemeiner Texte (de/en,
# ohne Emoji/Satzzeichen, Gross-/Kleinschreibung egal); ko und neue allgemeine Formulierungen liest der Agent reviewer.
# Ausnahmen nur mit Grund je Key (der Text um den Knopf nennt die Handlung).
$beGeneric = @{
    de = @('was jetzt', 'was nun', 'was kann ich tun', 'was mache ich damit', 'was ist jetzt zu tun', 'mehr', 'details', 'ok', 'okay',
           'weiter', 'los', 'start', 'starten', 'ja', 'nein', 'später', 'nicht jetzt', 'pause', 'übernehmen', 'bestätigen', 'ablehnen',
           'abbrechen', 'speichern', 'verwerfen', 'einschalten', 'ausschalten', 'abschalten', 'wieder an', 'erledigt', 'fertig', 'hilfe',
           'rückgängig', 'anders', 'nein anders', 'so lassen', 'jetzt prüfen', 'öffnen', 'zurück', 'sperren', 'entsperren', 'nicht zutreffend')
    en = @('what now', 'what can i do', 'what should i do with it', 'what needs doing now', 'more', 'details', 'ok', 'okay', 'next',
           'continue', 'go', 'start', 'yes', 'no', 'later', 'not now', 'pause', 'resume', 'accept', 'add', 'use it', 'confirm', 'approve',
           'decline', 'reject', 'cancel', 'save', 'discard', 'switch on', 'turn on', 'turn off', 'done', 'help', 'undo', 'no different',
           'leave as is', 'check now', 'open', 'back', 'block', 'unblock', 'not applicable')
}
$beGenericOk = Get-LintAllowMap 'contract_lint' 'beGenericOk'
function Get-GenericButtonText([hashtable]$Txt, [string[]]$Keys, [string[]]$Bad, [hashtable]$Ok) {
    @(foreach ($k in $Keys) {
        if ($Ok.ContainsKey($k) -or -not $Txt.ContainsKey($k)) { continue }
        $n = ([string]$Txt[$k]).ToLowerInvariant() -replace '[^\p{L}\p{N} ]', ' ' -replace '\s+', ' '
        if ($Bad -contains $n.Trim()) { "$k ('$($Txt[$k])')" }
    })
}
foreach ($lang in 'de', 'en') {
    $txt = @{}
    foreach ($lf in (Get-ChildItem (Join-Path $pkgDir "*\locales\$lang.json") -ErrorAction SilentlyContinue)) {
        $j = [System.IO.File]::ReadAllText($lf.FullName) | ConvertFrom-Json
        foreach ($q in $j.PSObject.Properties) { if (-not $q.Name.StartsWith('_')) { $txt[$q.Name] = $q.Value } }
    }
    foreach ($x in (Get-GenericButtonText $txt (Get-ButtonKey $beCat $beUsed) $beGeneric[$lang] $beGenericOk)) {
        $errors.Add("KNOPF-AUSGANG ($lang): allgemeiner Knopf-Text $x -- sagen, was man bekommt oder was passiert (docs/reference/ui.md *Knopf-Text*).")
    }
}
# Koreanisch: die Ergebnis-Zeile eines Knopfs ist ein Etikett in Kurzform (-함/-됨/-음), ganze Saetze bleiben hoeflich (-요,
# docs/reference/ui.md *Sprache*). Geprueft wird nur <knopf>_done der Knopf-Keys; die Satz-Keys auf _done (core.toast.step_done
# u. a.) haben keinen Knopf-Key ohne _done als Geschwister und fallen nicht darunter.
function Get-PoliteDoneKey([hashtable]$Txt, [string[]]$Keys) {
    @(foreach ($k in $Keys) {
        $v = [string]$Txt["${k}_done"]
        if ($Txt.ContainsKey("${k}_done") -and ($v -replace '[\s\p{P}\p{S}]+$', '').EndsWith([string][char]0xC694)) { "${k}_done ('$v')" }
    })
}
$koTxt = @{}
foreach ($lf in (Get-ChildItem (Join-Path $pkgDir '*\locales\ko.json') -ErrorAction SilentlyContinue)) {
    $j = [System.IO.File]::ReadAllText($lf.FullName) | ConvertFrom-Json
    foreach ($q in $j.PSObject.Properties) { if (-not $q.Name.StartsWith('_')) { $koTxt[$q.Name] = $q.Value } }
}
foreach ($x in (Get-PoliteDoneKey $koTxt (Get-ButtonKey $beCat $beUsed))) {
    $errors.Add("KNOPF-AUSGANG (ko): Ergebnis-Zeile $x endet hoeflich auf -요 -- Kurzform -함/-됨/-음 (docs/reference/ui.md *Sprache*).")
}
# Gegenprobe: hoefliche Zeile wird gemeldet (auch mit Satzzeichen am Ende), Kurzform und Nicht-Knopf-Satz nicht.
$gk = Get-PoliteDoneKey @{ 'a.btn_x_done' = "$([char]0xD655)$([char]0xC778)$([char]0xD588)$([char]0xC5B4)$([char]0xC694)."; 'a.btn_y_done' = "$([char]0xD655)$([char]0xC778)$([char]0xD568)"; 'a.note_done' = "$([char]0xD588)$([char]0xC5B4)$([char]0xC694)" } @('a.btn_x', 'a.btn_y')
if ((@($gk) -join '|') -notlike 'a.btn_x_done*') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Koreanisch-Pruefung verfehlt: $(@($gk) -join '|')") }
if (@($gk).Count -ne 1) { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Koreanisch-Pruefung meldet $(@($gk).Count) statt 1 Treffer") }

# Gegenprobe: allgemein (auch mit Emoji/Satzzeichen) wird gemeldet; spezifisch, Ausnahme und Nicht-Knopf nicht.
$gg = Get-GenericButtonText @{ 'a.btn_x' = 'Was jetzt?'; 'b.btn_y' = '✅ Weiter'; 'c.btn_z' = 'Weiter einrichten'; 'd.btn_w' = 'OK'; 'e.note' = 'Weiter' } `
    @('a.btn_x', 'b.btn_y', 'c.btn_z', 'd.btn_w') $beGeneric.de @{ 'd.btn_w' = 'Grund' }
if ((@($gg) -join ',') -ne "a.btn_x ('Was jetzt?'),b.btn_y ('✅ Weiter')") { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Allgemein-Pruefung verfehlt: $(@($gg) -join ',')") }

# Nichts doppelt nach einem Tipp (Owner-Grundsatz, docs/reference/packages.md *Knopf-Ausgang*): die Bestaetigung des Tipps steht
# als Zeile unter der getippten Nachricht (edit.append bzw. Vergangenheitsform); eine neue Nachricht danach bringt nur Neues.
# Eine neue Nachricht mit Knopf beginnt mit dem Neuen und wiederholt die Zeile nicht (liest der Agent reviewer).
# Deterministisch: jede reply eines Handlers ($beFns) traegt Knoepfe ('buttons') oder ihr Text-Key steht mit Grund in $beReplyOk;
# jede Sende-Stelle der festen Arme (provisioning/kern/src/ingress/callbacks/fixed.ts) steht mit Grund in $beFixedSendOk. Nicht erkannt:
# eine reply, die erst in einer Variable entsteht (dafuer der DB-Test des Handlers), und ob ein Knopf-Text die Tatsache wiederholt.
$beReplyOk = Get-LintAllowMap 'contract_lint' 'beReplyOk'
$beFixedSendOk = Get-LintAllowMap 'contract_lint' 'beFixedSendOk'
function Get-ReplyWithoutButton([string]$Body, [hashtable]$Ok) {
    # Je 'reply', jsonb_build_object(...) das ausbalancierte Objekt (SQL-Strings uebersprungen); ohne 'buttons' -> erster Text-Key.
    @(foreach ($m in [regex]::Matches($Body, "'reply'\s*,\s*jsonb_build_object\(")) {
        $i = $m.Index + $m.Length; $d = 1; $q = $false
        while ($i -lt $Body.Length -and $d -gt 0) {
            $ch = $Body[$i]
            if ($ch -eq "'") { $q = -not $q } elseif (-not $q -and $ch -eq '(') { $d++ } elseif (-not $q -and $ch -eq ')') { $d-- }
            $i++
        }
        $obj = $Body.Substring($m.Index, $i - $m.Index)
        if ($obj -match "'buttons'") { continue }
        $k = if ($obj -match "fn_ui_text\(\s*'([^']+)'") { $Matches[1] } else { '<Ausdruck>' }
        if (-not $Ok.ContainsKey($k)) { $k }
    })
}
foreach ($fn in $beFns.Keys) {
    $b = Get-FnBody $fn
    if (-not $b) { continue }
    foreach ($k in (Get-ReplyWithoutButton $b.Body $beReplyOk)) {
        $errors.Add("KNOPF-AUSGANG: $fn ($($b.File)) schickt nach dem Tipp eine neue Nachricht ohne Knopf ($k) -- die Bestaetigung gehoert als Zeile in edit.append (nichts doppelt); nur eine Frage mit Grund in `$beReplyOk.")
    }
}
# Sende-Stellen der festen Arme ohne Eintrag, als '<Funktion>: <Text-Key>', ohne woertlichen Key mit dem Ausdruck.
function Get-FixedArmSend([string]$Code, [hashtable]$Ok) {
    $mask = Get-TsMask $Code
    @(foreach ($m in [regex]::Matches($mask, '\.send[A-Z]\w*\(')) {
        $what = Get-Span $Code (Get-ArgSpans $mask ($m.Index + $m.Length - 1))[1]
        if ($what -match "'([a-z0-9_]+\.[a-z0-9_.]+)'") { $what = $Matches[1] }
        $arm = @([regex]::Matches($mask.Substring(0, $m.Index), '(?m)^(?:export )?(?:async function|function|const) (\w+)'))[-1]
        $k = "$($arm.Groups[1].Value): $what"
        if (-not $Ok.ContainsKey($k)) { $k }
    })
}
$gf = @(Get-FixedArmSend "async function one(t) {`n  tg.sendText(t.uid, await t.text('x.done', { a: 1 })); tg.sendText(r.member_chat_id, hi);`n}`nconst two = (k) => async (t) => {`n  tg.sendText(t.uid, await t.text(k), { buttons: [[]] }); tg.sendPhoto(to, png); tg.sendText(t.uid, t.text('x.ok'));`n};" @{ 'two: x.ok' = 'Grund' }) -join ','
if ($gf -cne 'one: x.done,one: hi,two: await t.text(k),two: png') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der festen Arme im Dienst verfehlt: $gf") }
$beArms = @($kernSources['core'] | Where-Object { $_.Rel -ceq 'provisioning/kern/src/ingress/callbacks/fixed.ts' })
if (-not $beArms.Count) { $errors.Add('KNOPF-AUSGANG: provisioning/kern/src/ingress/callbacks/fixed.ts fehlt -- Pruefung der festen Arme liefe leer.') }
foreach ($k in @($beArms | ForEach-Object { Get-FixedArmSend $_.Text $beFixedSendOk })) { $errors.Add("KNOPF-AUSGANG: ein fester Arm (callbacks/fixed.ts) sendet nach dem Tipp eine neue Nachricht ($k) -- die Bestaetigung gehoert als Zeile unter die getippte Nachricht (t.mark mit append); Ausnahme nur mit Grund in `$beFixedSendOk.") }
# Gegenprobe: reply ohne Knopf wird gemeldet (auch mit Klammern im Text), mit Knopf, erlaubter Frage oder edit.append nicht.
$gr = Get-ReplyWithoutButton ("RETURN jsonb_build_object('ok', true, 'reply', jsonb_build_object('text', core.fn_ui_text('x.done', l, jsonb_build_object('a', '(b'))));" +
    " RETURN jsonb_build_object('ok', true, 'reply', jsonb_build_object('text', core.fn_ui_text('x.guide', l), 'buttons', jsonb_build_array()));" +
    " RETURN jsonb_build_object('ok', true, 'reply', jsonb_build_object('text', core.fn_ui_text('x.ask', l)));" +
    " RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true, 'append', core.fn_ui_text('x.line', l)));") @{ 'x.ask' = 'Frage' }
if ((@($gr) -join ',') -ne 'x.done') { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Doppel-Pruefung verfehlt: $(@($gr) -join ',')") }

# Der Knopf-Ausgang im Dienst; die Logik von Listen und Markieren prueft provisioning/kern/test.
# Verstoesse der Quellen (Get-KernSources von core; leer = ok).
#   1. jeder feste Arm (FIXED) ruft .mark(, ebenso registryTap in dispatch.ts;
#   2. auf jede Quittung (.ack( bzw. .answerCallback() in callbacks/ folgt .mark( vor dem naechsten return; ausgenommen der fremde Absender
#      (handleCallback) und die Definition von ack (makeTap);
#   3. Quittungen und Aenderungen an gesendeten Nachrichten gibt es nur in den Dateien der zwei Listen.
$kernAnswerFiles = 'ingress/callbacks/dispatch.ts', 'ingress/callbacks/fixed.ts', 'ingress/callbacks/onboarding.ts', 'tap.ts', 'ingress/ingress.ts', 'ingress/poll.ts'   # tap = Bestaetigungskarte (markiert park.ts), ingress und poll = Tipp in einer Gruppe
$kernEditFiles = 'ingress/callbacks/mark.ts', 'park.ts', 'ingress/due_prompt.ts'   # Ausgang, Ausgang der Bestaetigungskarte, veraltete Karten
function Get-KernTapExitViolation($Files) {
    $v = @(); $blocks = @{}; $arms = @()
    foreach ($f in $Files) {
        $rel = $f.Rel -replace '^provisioning/kern/src/', ''; $mask = Get-TsMask $f.Text
        if ($mask -cmatch '\.answerCallback\b|\.ack\(' -and $kernAnswerFiles -cnotcontains $rel) { $v += "$($f.Rel): Quittung liegt neben dem Knopf-Ausgang" }
        if ($mask -cmatch '\.edit(Text|Caption|Buttons)\b' -and $kernEditFiles -cnotcontains $rel) { $v += "$($f.Rel): aendert eine gesendete Nachricht neben dem Knopf-Ausgang" }
        if ($rel -cnotmatch '^ingress/callbacks/(dispatch|fixed|onboarding)\.ts$') { continue }
        foreach ($b in ($mask -split '(?m)^(?=(?:export )?(?:async function|function|const) \w)')) {
            $name = [regex]::Match($b, '^(?:export )?(?:async function|function|const) (\w+)').Groups[1].Value; $blocks[$name] = $b
            if ($name -cin 'handleCallback', 'makeTap') { continue }
            foreach ($a in [regex]::Matches($b, '\.(?:ack|answerCallback)\(')) {
                if (($b.Substring($a.Index) -split '\breturn\b', 2)[0] -cnotmatch '\.mark\(') { $v += "$rel, ${name}: Quittung ohne Markieren" }
            }
        }
        if ($rel -clike '*/fixed.ts') { $arms = @(Get-KernFixedArms $f.Text) }
    }
    if (-not $arms.Count) { $v += 'callbacks/fixed.ts: keine festen Arme gefunden' }
    foreach ($a in $arms) { if ("$($blocks[$a.Fn])" -cnotmatch '\.mark\(') { $v += "fester Arm '$($a.Prefix)' ohne Markieren" } }
    if ("$($blocks['registryTap'])" -cnotmatch '\.mark\(') { $v += 'registryTap ohne Markieren' }
    return ,$v
}
foreach ($kv in (Get-KernTapExitViolation $kernSources['core'])) { $errors.Add("KNOPF-AUSGANG: $kv -- jeder Tipp-Weg markiert, Quittungen und Aenderungen stehen nur an ihrem Ort.") }
# Gegenprobe an erfundenen Quellen: sauber still, sonst je genau ein Verstoss.
$kFixed = "const X = [['nein', 1]];`nasync function ok(t) {`n  await t.ack('');`n  await t.mark('choice');`n}`nconst sw = (on) => async (t) => {`n  if (!on) { await t.ack('x'); await t.mark('plain'); return; }`n  await t.mark('choice');`n};`nexport const FIXED = new Map([`n  ['zza', ok], ['zzb', sw(true)],`n]);"
$kDispatch = "export async function handleCallback(c, d) {`n  await d.tg.answerCallback(c.id);`n  return undefined;`n}`nconst ROUTES = [];`nasync function registryTap(t) {`n  await t.ack('');`n  if (t.x) await t.mark('choice');`n  return undefined;`n}"
$kRun = { param($Fix, $Dis, $Extra, $ExtraText) (Get-KernTapExitViolation @(@{ Rel = 'provisioning/kern/src/ingress/callbacks/fixed.ts'; Text = $Fix }, @{ Rel = 'provisioning/kern/src/ingress/callbacks/dispatch.ts'; Text = $Dis }, @{ Rel = $Extra; Text = $ExtraText })) -join ' | ' }
$kGot = @(
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/callbacks/mark.ts' 'd.tg.editText(1);')
    (& $kRun $kFixed.Replace("await t.mark('plain'); ", '') $kDispatch 'x.ts' '')
    (& $kRun $kFixed.Replace("['zzb', sw(true)]", "['zzb', sw(true)], ['zzc', async (t) => {}]") $kDispatch 'x.ts' '')
    (& $kRun $kFixed ($kDispatch -replace "if \(t\.x\) await t\.mark\('choice'\);", '') 'x.ts' '')
    (& $kRun $kFixed $kDispatch 'packages/core/kern/tools/x.ts' 'ctx.tg.answerCallback(id);')   # lint-ignore: erfundener Pfad
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/callbacks/handoff.ts' "await t.ack('');")
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/help.ts' 'd.tg.editCaption(1);')) -join "`n"
$kWant = @(
    ''
    'ingress/callbacks/fixed.ts, sw: Quittung ohne Markieren'
    "fester Arm 'zzc' ohne Markieren"
    'ingress/callbacks/dispatch.ts, registryTap: Quittung ohne Markieren | registryTap ohne Markieren'
    'packages/core/kern/tools/x.ts: Quittung liegt neben dem Knopf-Ausgang'   # lint-ignore: erfundener Pfad
    'provisioning/kern/src/ingress/callbacks/handoff.ts: Quittung liegt neben dem Knopf-Ausgang'
    'provisioning/kern/src/ingress/help.ts: aendert eine gesendete Nachricht neben dem Knopf-Ausgang') -join "`n"
if ($kGot -cne $kWant) { $errors.Add("KNOPF-AUSGANG: Selbst-Assert der Tipp-Wege verfehlt: $kGot") }
