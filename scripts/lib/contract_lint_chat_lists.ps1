#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $pkgDir, Read-Manifest, $errors): Pruefung (43).
# ---------------------------------------------------------------
# (43) LISTEN IM CHAT (docs/package-contract.md §3.13): jeder chat_lists-Eintrag ist ein Objekt {handler_fn, ord, picture,
#     description}; handler_fn zeigt ins eigene Paket-Schema und hat eine R__fn-Datei; der Schluessel ist
#     paket-uebergreifend eindeutig (core.chat_lists.list_key ist PK, der Seeder wuerde sonst still umhaengen);
#     description (englisch, Werkzeug-Beschreibung von agent.tool_show_list) ist nicht leer und ohne Apostroph/Backtick
#     ($fromAI-Parser); picture ist leer oder ein Schluessel aus provides.pictures desselben Manifests oder von core
#     (Kern-Vorlagen list/progress); list:<pkg>:<key> passt in 64 Bytes (callback_data des Knopfs „Als Text zeigen“,
#     gleiche Regel als CHECK chat_lists_button_fits); jede gemeldete Vorlage hat ihre Datei; der Titel
#     <pkg>.list.title.<key> steht im Katalog (de.json; locale_lint haelt en/ko gleich).
# ---------------------------------------------------------------
$chatListOwner = @{}
$corePics = @((Read-Manifest 'core').provides.pictures | ForEach-Object { [string]$_.key })
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.provides -or -not $mf.provides.pictures) { continue }
    foreach ($pic in @($mf.provides.pictures)) {
        $f = [string]$pic.file
        if ([string]$pic.key -notmatch '^[a-z][a-z0-9_]*$' -or -not $f -or -not (Test-Path (Join-Path $RepoRoot $f))) {
            $errors.Add("PICTURES: packages/$($pdir.Name)/manifest.json provides.pictures '$($pic.key)': Schluessel ^[a-z][a-z0-9_]*$ und vorhandene Datei (file, ab Repo-Wurzel) noetig.")
        }
    }
}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not $mf.chat_lists) { continue }
    $deF  = Join-Path $pdir.FullName 'locales\de.json'
    $deL  = if (Test-Path $deF) { [System.IO.File]::ReadAllText($deF, $Utf8NoBom) | ConvertFrom-Json } else { $null }
    $pics = @($mf.provides.pictures | ForEach-Object { [string]$_.key })
    foreach ($p in $mf.chat_lists.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        $ctx = "CHAT-LIST: packages/$pkg/manifest.json chat_lists '$($p.Name)'"
        if ($p.Name -notmatch '^[a-z][a-z0-9_]*$') { $errors.Add("${ctx}: Key muss ^[a-z][a-z0-9_]*$ sein.") }
        if ($chatListOwner.ContainsKey($p.Name)) { $errors.Add("${ctx}: Key schon von Paket '$($chatListOwner[$p.Name])' belegt (Listen-Keys sind paket-uebergreifend eindeutig).") }
        else { $chatListOwner[$p.Name] = $pkg }
        $v = $p.Value
        if ($v -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("${ctx}: muss ein Objekt { handler_fn, ord, picture, description } sein."); continue }
        $fn = [string]$v.handler_fn
        if ($fn -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { $errors.Add("${ctx}: handler_fn fehlt/ungueltig (schema.fn erwartet)."); continue }
        $sch = $Matches[1]; $fname = $Matches[2]
        if ($sch -ne $pkg) { $errors.Add("${ctx}: handler_fn '$fn' liegt nicht im eigenen Schema (Boundary wie callback_handlers).") }
        elseif (-not (Test-Path (Join-Path $pdir.FullName "db\migrations\R__$fname.sql"))) { $errors.Add("${ctx}: handler_fn '$fn' hat keine Datei packages/$pkg/db/migrations/R__$fname.sql.") }
        if ($null -ne $v.ord -and $v.ord -isnot [int] -and $v.ord -isnot [long]) { $errors.Add("${ctx}: ord muss eine ganze Zahl sein.") }
        $d = [string]$v.description
        if ([string]::IsNullOrWhiteSpace($d)) { $errors.Add("${ctx}: description fehlt (englischer Text fuer die Werkzeug-Beschreibung).") }
        elseif ($d -match "['``]") { $errors.Add("${ctx}: description ohne Apostroph/Backtick (bricht den `$fromAI-Parser).") }
        if (-not $deL -or [string]::IsNullOrWhiteSpace([string]$deL."$pkg.list.title.$($p.Name)")) { $errors.Add("${ctx}: Titel '$pkg.list.title.$($p.Name)' fehlt in packages/$pkg/locales/de.json.") }
        $pic = [string]$v.picture
        if ($pic -and $pics -notcontains $pic -and $corePics -notcontains $pic) { $errors.Add("${ctx}: picture '$pic' steht weder in provides.pictures des Pakets noch von core.") }
        if ([System.Text.Encoding]::UTF8.GetByteCount("list:${pkg}:$($p.Name)") -gt 64) { $errors.Add("${ctx}: list:${pkg}:$($p.Name) ist laenger als 64 Bytes (callback_data des Knopfs).") }
    }
}
