# ScheduleIT.CustomerTrust.ps1 -- the customer trust layer (framework CUSTOMER-TRUST-LAYER-1 v4; owner 2026-12-09: "this is
# an optional security option that must be opt-in with support to onboard thrugh the support app + cmdlets during setup" /
# "no gui option, but info and alerts should be shown in gui. we must also get warnings when the cert expire"). Dot-sourced
# by ScheduleIT.Common.psm1 (the deploys, the cloud jobs, the image patch job and the server agent all load it). Lane l40a,
# target 1.2.41.
#
# OFF by default: nothing here changes an install until Invardia support sets the install setting - the Key Vault secret
# customer-trust-ca in the install's OWN vault - with the customer, through the Support app and
# support/Set-ScheduleITCustomerTrustCa.ps1 (never self-service, no portal switch). Then:
#   - every caj-sit-* job but the updater carries it by the Key Vault reference route ('Env'): the secret as a Container Apps
#     Key Vault reference read by the job's OWN identity, the secret volume at /mnt/customer-trust, and the TEMPLATE env
#     SSL_CERT_DIR=/etc/ssl/certs:/mnt/customer-trust (+ NODE_EXTRA_CA_CERTS). .NET and pwsh read the PEM there (SI's proof).
#     No ScheduleIT container calls a native-libssl tool (curl, the openssl CLI, python), so none takes the init-container route.
#   - ca-sit-web (v3 point 10) AND caj-sit-updater (v4 point 13: the self-heal path never depends on the secret it repairs)
#     carry it by the VALUE route: the validated, normalised PEM as a Container Apps secret VALUE, written by the updater
#     (Sync-SitTrustValuePart). id-sit-web holds NO Key Vault right (owner decision 1b081f4f).
#   - ScheduleIT NEVER removes the layer by itself (v4 points 12 / 13): only the setup script's -Remove through the Support app
#     does. A vault read that fails or is denied, or a secret gone while a part still carries the layer, changes nothing and is
#     reported as TrustLayer state 'unreadable' with a reason.
# Every template change, validation and heartbeat block goes through the SHARED helper vendor/customer-trust/CustomerTrust.ps1
# (copied byte for byte at the version below, never edited - SHARED-METHOD-1); ScheduleIT adds no check of its own. Every
# customer-visible text is the framework's shared text set, word for word (Get-SitTrustText).

. (Join-Path $PSScriptRoot 'vendor/customer-trust/CustomerTrust.ps1')
$script:SitTrustHelperVersion = '1.0.3'          # the helper VERSION this release pins (its own tests check the bytes)
# HEARTBEAT-FIELDS TrustLayer: LIVE - Invardia 2026-12-09: the field (state / reason with helper 1.0.3) is accepted since back
# office 1.0.1726, and the optionalComponents key customer-trust is THE name for all products. Lane l41a.
$script:SitTrustLayerLive = $true
$script:SitTrustStateBlob = 'trust-state.json'   # releases/trust-state.json: the updater's read (no PEM, ever)
$script:SitTrustWebApp = 'ca-sit-web'
$script:SitTrustValueParts = @('ca-sit-web', 'caj-sit-updater')   # the value route (v3 point 10, v4 point 13)
$script:SitTrustStages = @(30, 14, 7)             # expiry warnings at 30 / 14 / 7 days and at expiry (owner 2026-12-09)
$script:SitTrustKvArmApi = '2023-07-01'
$script:SitTrustAppArmApi = '2025-01-01'         # ACA-WRITE-API-1: the GET and the PATCH of the app at 2025-01-01
$script:SitTrustMaxAgeHours = 24                  # a read older than this is "not known" (the heartbeat contract)
$script:SitTrustNotReadKey = 'trustca|notread'    # the CT-MAIL-5 alert (an unreadable layer); trustca|unreadable is CT-MAIL-2's

# ---- the framework's shared text set (CUSTOMER-TRUST-LAYER-1 v4 "Text set"), WORD FOR WORD - only the placeholders are ours.
# support/Set-ScheduleITCustomerTrustCa.ps1 (one file) and web/src/TrustLayer.cs carry their own copies; tests keep them equal.
# (pairs, not a hashtable: {product} and {PRODUCT} differ only in case)
$script:SitTrustTextValues = @(@('{product}', 'ScheduleIT'), @('{PRODUCT}', 'SCHEDULEIT'), @('{cmdlet}', 'Set-ScheduleITCustomerTrustCa.ps1'), @('{where}', 'Settings > Web app'))
$script:SitTrustText = [ordered]@{
    'CT-MAIL-1-TITLE'    = 'The customer CA certificate is not on every part of {product}'
    'CT-MAIL-1-PROBLEM'  = 'Your company''s CA certificate for the firewall is set up in {product}, but not on: {names}. Their connections through the firewall can fail.'
    'CT-MAIL-1-TODO'     = 'Ask Invardia support to check the certificate setup for these parts of {product}.'
    'CT-MAIL-2-TITLE'    = 'Part of the customer CA certificate in {product} cannot be used'
    'CT-MAIL-2-PROBLEM'  = '{n} part(s) of the CA certificate file stored for your firewall cannot be used by {product}.'
    'CT-MAIL-2-TODO'     = 'Ask Invardia support to set up the certificate file again.'
    'CT-MAIL-3-TITLE'    = 'A customer CA certificate in {product} has expired'
    'CT-MAIL-3-PROBLEM'  = 'The CA certificate ''{subject}'' that {product} trusts for your firewall expired on {date}. Connections through the firewall can fail.'
    'CT-MAIL-3-TODO'     = 'Get the renewed CA certificate from your firewall team and ask Invardia support to update it in {product}.'
    'CT-MAIL-4-TITLE'    = 'A customer CA certificate in {product} expires in {days} days or less'
    'CT-MAIL-4-PROBLEM'  = 'The CA certificate ''{subject}'' that {product} trusts for your firewall expires on {date}.'
    'CT-MAIL-4-TODO'     = 'Get the renewed CA certificate from your firewall team and ask Invardia support to update it in {product}.'
    'CT-MAIL-5-TITLE'    = 'The customer CA certificate in {product} cannot be read'
    'CT-MAIL-5-TEXT'     = '{product} could not read your company''s CA certificate on its last check, so it kept the current setup unchanged. Ask Invardia support to check it.'
    'CT-MAIL-LABEL'      = 'Customer CA certificate needs attention'
    'CT-MAIL-LABEL-TEXT' = 'Your company''s CA certificate for the firewall expires in 30, 14 or 7 days, has expired, is not on every app and job, or cannot be read.'
    'CT-NET-INTRO'       = 'Your company''s CA certificate is set up in {product}, so your firewall may inspect {product}''s own traffic. These hosts must still be allowed outbound and must NOT be decrypted (inspected): Azure platform traffic (image pulls and builds) and Microsoft sign-in.'
    'CT-NET-OTHER'       = 'Every other {product} host must still be allowed outbound (it may be inspected): from {source}: {hosts}.'
    'CT-GUI-TITLE'       = 'Customer CA certificate (firewall TLS inspection)'
    'CT-GUI-ON'          = 'On.'
    'CT-GUI-OFF'         = 'Off: no customer CA certificate is set.'
    'CT-GUI-PARTIAL'     = 'Set, but not mounted on every app and job.'
    'CT-GUI-NOTMOUNTED'  = 'Set but not mounted on: {names}'
    'CT-GUI-INVALID'     = '{n} part(s) of the stored certificate file could not be used.'
    'CT-GUI-NOTREAD'     = 'Not read yet: the update check records it.'
    'CT-GUI-COL-CERT'    = 'Certificate'
    'CT-GUI-COL-THUMB'   = 'SHA-256 thumbprint'
    'CT-GUI-COL-EXPIRES' = 'Expires'
    'CT-GUI-COL-EXPIRED' = '(expired)'
    'CT-GUI-COL-DAYS'    = '({days} days left)'
    'CT-GUI-SUPPORT'     = 'Set up and changed only by Invardia support together with you ({cmdlet}). There is no switch in {product}.'
    'CT-GUI-ALERT-EXPIRED'  = 'Expired {date}'
    'CT-GUI-ALERT-EXPIRING' = 'Expires in {days} days or less'
    'CT-SCRIPT-SYNOPSIS'     = 'Sets up, or removes, your company''s CA certificate for {product}, for a firewall that inspects TLS. Only with Invardia support. -WhatIf shows the plan first.'
    'CT-SCRIPT-DESCRIPTION'  = 'Off by default. Invardia support runs this together with you, during setup, when your firewall inspects TLS and {product} must trust your firewall''s CA certificate. There is no switch for it in {product}. Every step is read back. Image updates keep the certificate: it lives outside the image.'
    'CT-SCRIPT-EX-WHATIF'    = 'Preview: reads everything and prints what it would do. Then the same command without -WhatIf.'
    'CT-SCRIPT-EX-REMOVE'    = 'Takes the certificate off every app and job, then deletes the vault secret.'
    'CT-SCRIPT-BANNER'       = '{PRODUCT} -- CUSTOMER CA CERTIFICATE'
    'CT-SCRIPT-REFUSED'      = 'REFUSED: {reason}'
    'CT-SCRIPT-REFUSED-END'  = 'The file was refused. Nothing was written.'
    'CT-SCRIPT-NOTARGET'     = 'NOT DONE: this install has no {product} app or job the layer could reach. Nothing was written.'
    'CT-SCRIPT-KEPT'         = 'NOT DONE: the secret customer-trust-ca is kept, because an app or job still carries the layer (deleting it would stop that app''s next start). Run -Remove again.'
    'CT-SCRIPT-WHATIF-WRITE' = 'What if: write the checked certificate(s) ({n}) to the secret customer-trust-ca and read it back'
    'CT-SCRIPT-WHATIF-ADD'   = 'What if: add the certificate to {kind} {name}, then read it back'
    'CT-SCRIPT-WHATIF-REMOVE' = 'What if: take the certificate off {kind} {name}, then read it back'
    'CT-SCRIPT-WHATIF-DELETE' = 'What if: delete the secret customer-trust-ca once every app and job is clean, then read it back'
    'CT-SCRIPT-PREVIEW'      = 'Preview only: nothing was changed.'
    'CT-SCRIPT-RESULT-PREVIEW' = 'RESULT: preview only -- nothing was changed.'
    'CT-SCRIPT-RESULT-NOTDONE' = 'RESULT: NOT DONE (see above).'
    'CT-SCRIPT-RESULT-ADD'   = 'RESULT: done -- the customer CA certificate is on {n} app(s) and job(s). Each step was read back.'
    'CT-SCRIPT-RESULT-NOTON' = 'Not on: {names} (see above).'
    'CT-SCRIPT-RESULT-REMOVE' = 'RESULT: done -- the customer CA certificate is off every app and job, the one-secret read rights are off, and the vault secret is deleted. Each step was read back.'
    'CT-SCRIPT-RESULT-GUI'   = '{product} shows the certificate and its expiry under {where}, and warns 30, 14 and 7 days before it expires.'}

function Get-SitTrustText {
    <# Pure. One text of the framework's shared text set (-Id) with its placeholders filled: {product} / {PRODUCT} / {cmdlet} /
       {where} always, the run-time ones from -Values (names, n, days, subject, date, source, hosts, ...). Word for word. #>
    param([Parameter(Mandatory)][string]$Id, [System.Collections.IDictionary]$Values = @{})
    if (-not $script:SitTrustText.Contains($Id)) { throw "no shared text $Id" }
    $t = $script:SitTrustText[$Id]
    foreach ($pr in $script:SitTrustTextValues) { $t = $t.Replace($pr[0], $pr[1]) }
    foreach ($k in $Values.Keys) { $t = $t.Replace("{$k}", "$($Values[$k])") }
    $t
}

function Get-SitTrustHelperVersion { <# .SYNOPSIS The customer trust helper version this release pins (1.0.3). #> $script:SitTrustHelperVersion }
function Get-SitTrustStateBlobName { <# .SYNOPSIS The updater's record in the releases container (no PEM, ever). #> $script:SitTrustStateBlob }

function Get-SitTrustSecretUrl {
    <# Pure. The versionless Key Vault URL of the install setting in -VaultName (the install's own vault). #>
    param([Parameter(Mandatory)][string]$VaultName)
    "https://$VaultName.vault.azure.net/secrets/$((Get-CustomerTrustConstant).SecretName)"
}

function Get-SitTrustRoute {
    <# Pure. How an app / job of ScheduleIT carries the layer: 'Value' for the internet-facing web app ca-sit-web (v3 point 10)
       and the updater caj-sit-updater (v4 point 13: it repairs the layer, so it never depends on the secret), 'Env' (the Key
       Vault reference) for every other one. #>
    param([Parameter(Mandatory)][string]$Name)
    if ($Name -cin $script:SitTrustValueParts) { 'Value' } else { 'Env' }
}

function Get-SitTrustSetting {
    <# The install setting: is the Key Vault secret customer-trust-ca set in the install's OWN vault (-VaultName in
       -ResourceGroupId)? Read on ARM (the control plane - no value): 200 = set, 404 = not set (a removed secret reads 404).
       -ReadValue: also the bundle from the vault (the data plane; the reader needs Key Vault Secrets User on that ONE secret,
       granted only while the layer is set). -> { Set; Known; VaultName; Url; Pem; ReadError } - Known $false = the ARM read
       failed: never taken as "off" (a caller keeps what the app carries). #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [AllowEmptyString()][string]$VaultName, $Auth, [switch]$ReadValue)
    $o = [pscustomobject]@{ Set = $false; Known = $true; VaultName = "$VaultName"; Url = ''; Pem = $null; ReadError = '' }
    if (-not $VaultName) { $o.Known = $false; $o.ReadError = 'the install names no Key Vault'; return $o }
    $o.Url = Get-SitTrustSecretUrl -VaultName $VaultName
    $sn = (Get-CustomerTrustConstant).SecretName
    try {
        $null = Invoke-SitRest -Uri "https://management.azure.com$($ResourceGroupId.TrimEnd('/'))/providers/Microsoft.KeyVault/vaults/$VaultName/secrets/$sn`?api-version=$($script:SitTrustKvArmApi)" -Auth $Auth -MaxRetries 2
        $o.Set = $true
    } catch {
        if ("$_" -match 'HTTP 404|SecretNotFound|ResourceNotFound|NotFound') { return $o }
        $o.Known = $false; $o.ReadError = "the install setting could not be read on $VaultName ($(("$_" -split "`n")[0]))"; return $o
    }
    if ($ReadValue) {
        try { $s = Invoke-SitRest -Uri "$($o.Url)?api-version=7.4" -Resource KeyVault -Auth $Auth -MaxRetries 2; $o.Pem = "$($s.value)" }
        catch { $o.ReadError = "the bundle could not be read from $VaultName ($(("$_" -split "`n")[0]))" }
    }
    $o
}

function Get-SitTrustSecretValue {
    <# Pure. The value of the Container Apps secret customer-trust-ca in a listSecrets answer (-Secrets: its .value items),
       '' when it holds none. #>
    param([object[]]$Secrets = @())
    $sn = (Get-CustomerTrustConstant).SecretName
    "$(@($Secrets | Where-Object { $_ -and "$($_.name)" -eq $sn })[0].value)"
}

function ConvertTo-SitTrustProperties {
    <# Pure. An app / job's ARM properties as the helper takes them (ordered hashtables) with every PLAIN secret's value
       filled from listSecrets (-Secrets: name / value items) - ARM GET never returns a plain secret's value, and a whole
       PATCH without them would lose them. A plain secret listSecrets does not name is reported in Missing. #>
    param([Parameter(Mandatory)]$Resource, [object[]]$Secrets = @())
    $p = $Resource.properties | ConvertTo-Json -Depth 40 | ConvertFrom-Json -AsHashtable -Depth 40
    $vals = @{}; foreach ($s in @($Secrets | Where-Object { $_ })) { $vals["$($s.name)"] = "$($s.value)" }
    $missing = [System.Collections.Generic.List[string]]::new()
    if ($p -and $p['configuration'] -and $p['configuration']['secrets']) {
        foreach ($s in @($p['configuration']['secrets'])) {
            if (-not $s -or $s['keyVaultUrl']) { continue }
            if ($vals.ContainsKey("$($s['name'])")) { $s['value'] = $vals["$($s['name'])"] } else { $missing.Add("$($s['name'])") }
        }
    }
    [pscustomobject]@{ Properties = $p; Missing = $missing.ToArray() }
}


function Add-SitTrustLayer {
    <# The layer on ONE app / job a DEPLOY is about to PUT whole (-Body: the PUT body; its .properties change), from the
       install setting (-Setting: Get-SitTrustSetting) - so a setup re-run keeps it (framework point 5). Route by -Name
       (Get-SitTrustRoute): a job by the Key Vault reference read by -Identity (its OWN user-assigned identity's resource id);
       the web app and the updater by the value: the vault bundle (-Setting.Pem), else -KeepPem (the value the running part
       holds, from listSecrets), else it is not added and said (the updater writes it on its next check). Added while the
       setting is set OR the running part carries it (-LiveHasLayer): a deploy NEVER takes the layer off (v4 point 12 - only
       the setup script's -Remove through the Support app does). Through the shared helper only.
       Stop (B-L3, 1.2.41 review): a value-route part that CARRIES the layer (-LiveHasLayer) while no PEM is at hand - the
       setting unknown, or its bundle unreadable, and the running value's listSecrets read failed too - gets Stop $true, Level
       ERROR: the caller must NOT send this PUT (a whole PUT without the secret would take the layer off); it skips that part
       and ends the deploy step NOT DONE. -> { Body; Added; Stop; Line; Level } #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Body, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Setting,
          [string]$Identity, [AllowNull()][AllowEmptyString()][string]$KeepPem, [switch]$LiveHasLayer)
    $route = Get-SitTrustRoute -Name $Name
    $want = ($Setting.Known -and $Setting.Set) -or $LiveHasLayer
    if (-not $want) {
        $line = if ($Setting.Known) { "$Name`: customer trust layer not set (off)" } else { "$Name`: customer trust layer - $($Setting.ReadError); the part carries none, none added" }
        return [pscustomobject]@{ Body = $Body; Added = $false; Stop = $false; Line = $line; Level = $(if ($Setting.Known) { 'INFO' } else { 'WARN' }) }
    }
    if ($route -eq 'Value') {
        $pem = if ("$($Setting.Pem)") { "$($Setting.Pem)" } else { "$KeepPem" }
        if (-not $pem -and $LiveHasLayer) {
            # B-L3: the part carries the layer, but neither the vault bundle nor its running value could be read here - a PUT
            # now would drop the layer (v4 point 12). Not sent: the caller skips this part and ends the step NOT DONE.
            return [pscustomobject]@{ Body = $Body; Added = $false; Stop = $true; Level = 'ERROR'
                Line = "$Name`: NOT deployed - it carries the customer trust layer, but neither the bundle in the vault$(if ($Setting.ReadError) { " ($($Setting.ReadError))" }) nor the value it runs with could be read here, and a deploy without it would take the layer off. Nothing was changed on $Name; run the deploy again once the vault or the part can be read" }
        }
        if (-not $pem) {
            return [pscustomobject]@{ Body = $Body; Added = $false; Stop = $false; Level = 'WARN'
                Line = "$Name`: customer trust layer is set, but its bundle could not be read here$(if ($Setting.ReadError) { " ($($Setting.ReadError))" }) - not added by this deploy; the update job writes it on its next check" }
        }
        $r = Update-CustomerTrustTemplate -Properties $Body['properties'] -Action Add -Route Value -Pem $pem
    } else {
        if (-not $Identity) { throw "$Name`: the customer trust layer needs the job's own identity (its resource id)" }
        $r = Update-CustomerTrustTemplate -Properties $Body['properties'] -Action Add -KeyVaultSecretUrl $Setting.Url -Identity $Identity -ExpectedVaultName $Setting.VaultName
    }
    $Body['properties'] = $r.Properties
    [pscustomobject]@{ Body = $Body; Added = $true; Stop = $false; Level = $(if ($Setting.Known -and $Setting.Set) { 'OK' } else { 'WARN' })
        Line = "$Name`: customer trust layer carried ($(if ($route -eq 'Value') { 'the bundle as its secret value' } else { 'Key Vault reference' }), /mnt/customer-trust, SSL_CERT_DIR)$(if (-not ($Setting.Known -and $Setting.Set)) { ' - KEPT as the running part carries it although the install setting reads as not set: only the setup script''s -Remove takes it off' })" }
}

function Test-SitTrustLiveLayer {
    <# Pure. Does an app / job as ARM returns it (-Resource) carry the Container Apps secret customer-trust-ca? #>
    param($Resource)
    $sn = (Get-CustomerTrustConstant).SecretName
    [bool]@(@($Resource.properties.configuration.secrets) | Where-Object { $_ -and "$($_.name)" -eq $sn }).Count
}

function Sync-SitTrustValuePart {
    <# The UPDATER's step for a VALUE-route part - ca-sit-web (v3 point 10) and its own job caj-sit-updater (v4 point 13) - on
       every check: a GET (no secret value); ONLY while the setting is set and its bundle was read, POST listSecrets (the plain
       secret values - never with the layer off, B-L1), then the shared helper Add -Route Value -Pem <the vault bundle> and - only when that changes something - ONE whole PATCH
       { configuration, template } with every plain secret filled, read back with Test-CustomerTrustMounted -Route Value -Pem
       (the SHA-256 of the stored value equals the vault bundle's), audited (webapp.apply; never the PEM).
       It NEVER removes or changes the layer otherwise (v4 points 12 / 13): a setting that cannot be read (unknown), a vault
       read that fails or is denied (unreadable), a secret gone while the part still carries the layer (unreadable: removed
       past the setup script), or a bundle changed past it (refused) leave the part exactly as it is. Its rights: Container Apps
       Contributor on ca-sit-web and Container Apps Jobs Contributor on caj-sit-updater (listSecrets + PATCH) - no new right.
       -> { Name; Action (none | off | absent | applied | unreadable | refused | unknown | not-granted | failed); Carries;
       Mounted; Line; Level; Properties (with the secret values, for the heartbeat's read-back) } #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Setting, $Auth,
          [scriptblock]$Audit, [int]$ReadBackTries = 12, [int]$ReadBackSec = 5)
    $kind = if ($Name -like 'ca-*') { 'containerApps' } else { 'jobs' }
    $u = "https://management.azure.com$($ResourceGroupId.TrimEnd('/'))/providers/Microsoft.App/$kind/$Name"
    $sn = (Get-CustomerTrustConstant).SecretName
    $out = [pscustomobject]@{ Name = $Name; Action = 'none'; Carries = $false; Mounted = $false; Line = ''; Level = 'INFO'; Properties = $null }
    # B-L1 (1.2.41 review): the GET alone (secret NAMES, volumes, env - never a value) decides every path that cannot write;
    # listSecrets (the plain secret VALUES) is called only on the one path that can PATCH - the setting set AND its bundle read
    # (the value route's read-back compares the stored value's SHA-256, which only listSecrets returns). So a layer that is
    # off - every install by default - costs one GET per part per check, no secret read, and no WARN where the right is missing.
    $get = { Invoke-SitRest -Uri "$u`?api-version=$($script:SitTrustAppArmApi)" -Auth $Auth }
    $list = { param($a) ConvertTo-SitTrustProperties -Resource $a -Secrets @((Invoke-SitRest -Method POST -Uri "$u/listSecrets?api-version=2024-03-01" -Auth $Auth).value) }
    $read = { & $list (& $get) }
    $carries = { param($p) [bool]@(@($p['configuration']['secrets']) | Where-Object { $_ -and $_['name'] -eq $sn }).Count }
    $failed = {
        param($Err)
        $e = ("$Err" -split "`n")[0]
        if ($e -match 'HTTP 404|ResourceNotFound') { $out.Action = 'absent'; $out.Line = "$Name`: not there - nothing to carry"; return $out }
        $out.Action = $(if ($e -match 'HTTP 403|AuthorizationFailed') { 'not-granted' } else { 'failed' }); $out.Level = 'WARN'
        $out.Line = "$Name`: the customer trust layer could not be checked ($e) - nothing changed"
        $out
    }
    try { $a = & $get } catch { return (& $failed $_) }
    $props = (ConvertTo-SitTrustProperties -Resource $a).Properties; $out.Properties = $props; $out.Carries = & $carries $props
    $keep = { param($Action, $Why) $out.Action = $Action; $out.Level = 'WARN'; $out.Line = "$Name`: $Why - the layer is left exactly as it is (only the setup script's -Remove takes it off)"; $out }
    if (-not $Setting.Known) { return (& $keep 'unknown' "the install setting could not be read ($($Setting.ReadError))") }
    if (-not $Setting.Set) {
        if ($out.Carries) { return (& $keep 'unreadable' 'the secret customer-trust-ca is gone, but this part still carries the layer (not removed with the setup script)') }
        $out.Action = 'off'; $out.Line = "$Name`: customer trust layer not set (off)"; return $out
    }
    if (-not "$($Setting.Pem)") { return (& $keep 'unreadable' "the update job cannot read the secret customer-trust-ca ($($Setting.ReadError))") }
    # set and its bundle read: only now the plain secret values (the mount check and a whole PATCH need them)
    try { $cur = & $list $a } catch { return (& $failed $_) }
    $props = $cur.Properties; $out.Properties = $props
    if (Test-CustomerTrustMounted -Properties $props -Route Value -Pem $Setting.Pem) { $out.Mounted = $true; $out.Line = "$Name`: customer trust layer carried (its value matches the vault bundle, SHA-256 $(Get-CustomerTrustValueHash -Value $Setting.Pem))"; return $out }
    # the vault holds what the setup script wrote: the helper's NORMALISED bundle. One changed past it (refused by the check, or
    # valid but not in its normalised form) is never copied - the read-back could never match it
    $chk = Test-CustomerTrustPem -Pem $Setting.Pem -Now ([DateTimeOffset]::UtcNow)
    if (-not $chk.Ok -or $chk.NormalizedPem -cne "$($Setting.Pem)") {
        return (& $keep 'refused' "the CA bundle in the vault $(if (-not $chk.Ok) { "is refused by the check ($(@($chk.Errors) -join '; '))" } else { 'is not in the form the setup script writes' })")
    }
    if ($cur.Missing.Count) { $out.Action = 'failed'; $out.Level = 'WARN'; $out.Line = "$Name`: plain secret(s) $($cur.Missing -join ', ') not returned by listSecrets - not changed (a whole PATCH would lose them)"; return $out }
    $r = Update-CustomerTrustTemplate -Properties $props -Action Add -Route Value -Pem $Setting.Pem
    if (@($r.NeedsSecretValues).Count) { $out.Action = 'failed'; $out.Level = 'WARN'; $out.Line = "$Name`: plain secret(s) $(@($r.NeedsSecretValues) -join ', ') have no value - not changed"; return $out }
    $hash = Get-CustomerTrustValueHash -Value $Setting.Pem
    try {
        $null = Invoke-SitRest -Method PATCH -Uri "$u`?api-version=$($script:SitTrustAppArmApi)" -Auth $Auth -Body @{ properties = @{ configuration = $r.Properties['configuration']; template = $r.Properties['template'] } }
        $ok = $false; $back = $null
        for ($i = 0; $i -lt [Math]::Max(1, $ReadBackTries); $i++) {
            if ($i) { Start-Sleep -Seconds $ReadBackSec }
            $back = & $read
            $ok = Test-CustomerTrustMounted -Properties $back.Properties -Route Value -Pem $Setting.Pem
            if ($ok) { break }
        }
        $out.Properties = $back.Properties
        if (-not $ok) { throw 'the change did not read back' }
        $out.Action = 'applied'; $out.Mounted = $true; $out.Carries = $true; $out.Level = 'OK'
        $out.Line = "$Name`: customer trust layer written as its secret value and read back (SHA-256 $hash = the vault bundle)"
        if ($Audit) { try { & $Audit 'webapp.apply' $out.Line @{ Target = "$(if ($kind -eq 'jobs') { 'job' } else { 'webapp' })|$Name"; After = @{ customerTrust = 'on'; valueSha256 = $hash } } } catch { } }
    } catch {
        $e = ("$_" -split "`n")[0]
        $out.Action = $(if ($e -match 'HTTP 403|AuthorizationFailed') { 'not-granted' } else { 'failed' }); $out.Level = 'WARN'
        $out.Line = "$Name`: the customer trust layer could not be written ($e) - the next check tries again"
    }
    $out
}

function Get-SitTrustResourceNames {
    <# Pure. The apps / jobs of THIS install that carry the layer: the jobs the deploy recorded (SIT_DEPLOYED_JOBS, comma
       list), the image patch job, the updater, the watcher and the web app - only ScheduleIT's own names (caj-sit-* /
       ca-sit-*), each once. #>
    param([AllowEmptyString()][string]$DeployedJobs = '', [string[]]$Extra = @('caj-sit-imagepatch', 'caj-sit-updater', 'caj-sit-watcher'))
    @(@("$DeployedJobs" -split ',') + $Extra + @($script:SitTrustWebApp) | ForEach-Object { "$_".Trim() } | Where-Object { $_ -cmatch '^(caj|ca)-sit-[a-z0-9-]+$' } | Select-Object -Unique)
}

function New-SitTrustState {
    <# Pure. The record the updater writes to releases/trust-state.json for the portal's card, the watcher's expiry mails and
       the heartbeat (NEVER the PEM): the helper's TrustLayer block (-Block, Get-CustomerTrustHeartbeat, its state / reason
       included - v4 point 6) + known, readError and the value-route parts' last sync (-Parts: Sync-SitTrustValuePart).
       -Setting not known = known $false, nothing listed. #>
    param([Parameter(Mandatory)]$Setting, [System.Collections.IDictionary]$Block, [object[]]$Parts = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $read = $NowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $r = [ordered]@{ version = 1; readUtc = $read; known = [bool]$Setting.Known; enabled = $false; certs = @(); notMounted = @(); invalidBlocks = 0; readError = "$($Setting.ReadError)" }
    if ($Setting.Known -and $Block) {
        $r.enabled = [bool]$Block['enabled']; $r.certs = @($Block['certs']); $r.notMounted = @($Block['notMounted']); $r.invalidBlocks = [int]$Block['invalidBlocks']
        if ($Block['readUtc']) { $r.readUtc = "$($Block['readUtc'])" }
        if ($Block.Contains('state')) { $r.state = "$($Block['state'])" }
        if ($Block.Contains('reason')) { $r.reason = "$($Block['reason'])" }
    }
    $r.parts = @(foreach ($p in @($Parts | Where-Object { $_ })) { [ordered]@{ name = "$($p.Name)"; route = 'Value'; action = "$($p.Action)"; mounted = [bool]$p.Mounted } })
    $r
}

function Get-SitTrustUnreadableReason {
    <# Pure. The heartbeat's short plain reason (v4 point 6 / 13) for a layer the install cannot read - no secret value, no vault
       detail: the HTTP status of a failed vault read when there is one. #>
    param([AllowEmptyString()][string]$ReadError, [switch]$Gone)
    if ($Gone) { return 'the secret customer-trust-ca is gone while parts still carry the layer (not removed with the setup script)' }
    if ("$ReadError" -match 'HTTP (\d{3})') { return "Key Vault answered $($Matches[1]) when the update job read the secret customer-trust-ca" }
    'the update job could not read the secret customer-trust-ca'
}

function Invoke-SitTrustCheck {
    <# The updater's whole step on its check: the install setting (Get-SitTrustSetting -ReadValue), the value-route parts kept in
       step (Sync-SitTrustValuePart: ca-sit-web, caj-sit-updater), and - while the layer is set, or was (-Previous: the last
       record), or a value part still carries it - every app / job read (-Names: Get-SitTrustResourceNames; the updater's Reader
       on the resource group, no new right) into the helper's Get-CustomerTrustHeartbeat. A layer the install cannot read (the
       vault read failed or was denied, or the secret is gone while a part still carries it) is NEVER stripped: the block says
       state 'unreadable' with a reason (helper 1.0.3, -Unreadable -Reason; v4 points 6 / 12 / 13).
       -> { Record (New-SitTrustState); Lines [{ Text; Level }] } #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [AllowEmptyString()][string]$VaultName, [string[]]$Names = @(), $Auth, [scriptblock]$Audit,
          $Previous, [datetime]$NowUtc = [datetime]::UtcNow)
    $lines = [System.Collections.Generic.List[object]]::new()
    $s = Get-SitTrustSetting -ResourceGroupId $ResourceGroupId -VaultName $VaultName -Auth $Auth -ReadValue
    $g = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $wasOn = [bool](& $g $Previous 'enabled') -or "$(& $g $Previous 'state')" -eq 'unreadable'
    $parts = @(foreach ($n in @($script:SitTrustValueParts | Where-Object { $_ -in $Names })) { Sync-SitTrustValuePart -ResourceGroupId $ResourceGroupId -Name $n -Setting $s -Auth $Auth -Audit $Audit })
    foreach ($p in $parts) { if ($p.Line) { $lines.Add([pscustomobject]@{ Text = $p.Line; Level = $p.Level }) } }
    $block = $null
    if (-not $s.Known) {
        $lines.Add([pscustomobject]@{ Text = "customer trust layer: $($s.ReadError) - not known this check, nothing changed"; Level = 'WARN' })
    } else {
        $res = [System.Collections.Generic.List[object]]::new()
        $partCarries = [bool]@($parts | Where-Object Carries).Count
        if ($s.Set -or $wasOn -or $partCarries) {
            foreach ($n in @($Names | Where-Object { $_ })) {
                $vp = @($parts | Where-Object Name -eq $n)
                if ($vp.Count) { if ($vp[0].Action -ne 'absent') { $res.Add(@{ Name = $n; Route = 'Value'; Properties = $vp[0].Properties }) }; continue }
                $kind = if ($n -like 'ca-*') { 'containerApps' } else { 'jobs' }
                try {
                    $x = Invoke-SitRest -Uri "https://management.azure.com$($ResourceGroupId.TrimEnd('/'))/providers/Microsoft.App/$kind/$n`?api-version=$($script:SitTrustAppArmApi)" -Auth $Auth -MaxRetries 2
                    $res.Add(@{ Name = $n; Route = 'Env'; Properties = ($x.properties | ConvertTo-Json -Depth 40 | ConvertFrom-Json -AsHashtable -Depth 40) })
                } catch {
                    if ("$_" -match 'HTTP 404|ResourceNotFound') { continue }   # not deployed at this install: nothing to carry
                    $res.Add(@{ Name = $n; Route = 'Env'; Properties = $null })      # unreadable = not known to carry it: listed
                }
            }
        }
        $envCarries = [bool]@($res | Where-Object { $_.Route -eq 'Env' -and $_.Properties -is [System.Collections.IDictionary] -and @(@($_.Properties['configuration']['secrets']) | Where-Object { $_ -and $_['name'] -eq (Get-CustomerTrustConstant).SecretName }).Count }).Count
        $now = [DateTimeOffset]$NowUtc
        if ($s.Set -and "$($s.Pem)") {
            $block = Get-CustomerTrustHeartbeat -Pem $s.Pem -Resources $res.ToArray() -Now $now
        } elseif ($s.Set) {
            $block = Get-CustomerTrustHeartbeat -Unreadable -Reason (Get-SitTrustUnreadableReason -ReadError $s.ReadError) -Resources $res.ToArray() -Now $now
            if (-not $block['enabled'] -and $partCarries) { $block['enabled'] = $true }   # a value part carries it (the helper counts the reference route only)
        } elseif ($envCarries -or $partCarries) {
            $block = Get-CustomerTrustHeartbeat -Unreadable -Reason (Get-SitTrustUnreadableReason -Gone) -Resources $res.ToArray() -Now $now
            if (-not $block['enabled'] -and $partCarries) { $block['enabled'] = $true }
        } else {
            $block = Get-CustomerTrustHeartbeat -Pem $null -Now $now
        }
        if ("$($block['state'])" -eq 'unreadable') { $lines.Add([pscustomobject]@{ Text = "customer trust layer: UNREADABLE - $($block['reason']); nothing was changed (only the setup script's -Remove takes the layer off)"; Level = 'WARN' }) }
        elseif ($block['enabled']) {
            $lines.Add([pscustomobject]@{ Text = "customer trust layer: set - $(@($block['certs']).Count) CA certificate(s)$(if (@($block['notMounted']).Count) { "; NOT carried by $(@($block['notMounted']) -join ', ')" })$(if ([int]$block['invalidBlocks']) { "; $($block['invalidBlocks']) block(s) that are not a readable CA certificate" })"
                Level = $(if (@($block['notMounted']).Count -or [int]$block['invalidBlocks'] -or -not @($block['certs']).Count) { 'WARN' } else { 'OK' }) })
        }
    }
    [pscustomobject]@{ Record = (New-SitTrustState -Setting $s -Block $block -Parts $parts -NowUtc $NowUtc); Lines = $lines.ToArray() }
}

function ConvertTo-SitTrustUtc {
    <# Pure. A time of the record as UTC [datetime], $null when it is none: an ISO text, or the [datetime] ConvertFrom-Json
       makes of one (PowerShell 7 turns ISO-looking strings into dates - the record is read both ways). #>
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { return $d }
    $null
}
function Format-SitTrustUtc { param($Value) $d = ConvertTo-SitTrustUtc $Value; if ($null -eq $d) { '' } else { $d.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) } }

function Test-SitTrustRecordFresh {
    <# Pure. Is releases/trust-state.json (-Record) a read the update job made within the last 24 h, of a setting it could
       read (known)? A stale or unknown record is no evidence for anything (the heartbeat leaves the block out, the watcher
       keeps its open alerts). #>
    param($Record, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $Record) { return $false }
    $g = { param($o, $n) if ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if (-not [bool](& $g $Record 'known')) { return $false }
    $ru = ConvertTo-SitTrustUtc (& $g $Record 'readUtc')
    if ($null -eq $ru) { return $false }
    $age = ($NowUtc.ToUniversalTime() - $ru).TotalHours
    $age -le $script:SitTrustMaxAgeHours -and $age -ge (-10 / 60)   # more than 10 min in the future = not known (the contract)
}

function Get-SitTrustStage {
    <# Pure. The expiry stage of a certificate's notAfter at -NowUtc: 'expired', '7', '14', '30' (days or fewer left) or '' (more
       than 30 days). #>
    param([Parameter(Mandatory)][AllowNull()]$NotAfter, [datetime]$NowUtc = [datetime]::UtcNow)
    $na = ConvertTo-SitTrustUtc $NotAfter
    if ($null -eq $na) { return '' }
    $days = ($na - $NowUtc.ToUniversalTime()).TotalDays
    if ($days -le 0) { return 'expired' }
    foreach ($d in @($script:SitTrustStages | Sort-Object)) { if ($days -le $d) { return "$d" } }
    ''
}

function Get-SitTrustAlerts {
    <# Pure. The alerts of a releases/trust-state.json record (-Record, parsed) at -NowUtc - what the watcher mails the
       customer's admins (one open alert each, ALERT-MAIL-1; one alert type customer-ca-cert, "Action needed"), in the
       framework's shared words (CT-MAIL-1..4): per certificate its expiry stage (30 / 14 / 7 days -> CT-MAIL-4, expired ->
       CT-MAIL-3), parts that do not carry it (CT-MAIL-1), blocks that cannot be used (CT-MAIL-2). A layer the install cannot
       read (state 'unreadable', v4 points 6 / 12 / 13; lane l41a, Invardia 2026-12-09) = ONLY CT-MAIL-5 (title + text, no
       separate to-do): one key trustca|notread with ONE variant, so the alerts' de-dup (ALERT-MAIL-1) mails it once per
       unreadable episode - it resolves on the first fresh readable record, and a later episode mails again. Off, not known or a
       read older than 24 h = none. -> @({ Key; Variant; Severity (amber | red); Id; Title; Problem; ToDo }) #>
    param($Record, [datetime]$NowUtc = [datetime]::UtcNow)
    $g = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if (-not $Record -or -not (Test-SitTrustRecordFresh -Record $Record -NowUtc $NowUtc)) { return @() }
    if ("$(& $g $Record 'state')" -eq 'unreadable') {
        return @([pscustomobject]@{ Key = $script:SitTrustNotReadKey; Variant = 'unreadable'; Severity = 'red'; Id = 'CT-MAIL-5'
            Title = (Get-SitTrustText 'CT-MAIL-5-TITLE'); Problem = (Get-SitTrustText 'CT-MAIL-5-TEXT'); ToDo = '' })
    }
    if (-not [bool](& $g $Record 'enabled')) { return @() }
    $mk = { param($Key, $Variant, $Sev, $Id, $V) [pscustomobject]@{ Key = $Key; Variant = $Variant; Severity = $Sev; Id = $Id
            Title = (Get-SitTrustText "$Id-TITLE" $V); Problem = (Get-SitTrustText "$Id-PROBLEM" $V); ToDo = (Get-SitTrustText "$Id-TODO" $V) } }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($c in @(& $g $Record 'certs' | Where-Object { $_ })) {
        $tp = "$(& $g $c 'thumbprint')"
        if ($tp -notmatch '^[0-9a-f]{64}$') { continue }
        $na = ConvertTo-SitTrustUtc (& $g $c 'notAfter'); $st = Get-SitTrustStage -NotAfter $na -NowUtc $NowUtc
        if (-not $st) { continue }
        $v = @{ subject = "$(& $g $c 'subject')"; date = $na.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture); days = $st }
        $out.Add((& $mk "trustca|$($tp.Substring(0, 16))" $st $(if ($st -eq 'expired') { 'red' } else { 'amber' }) $(if ($st -eq 'expired') { 'CT-MAIL-3' } else { 'CT-MAIL-4' }) $v))
    }
    $nm = @(& $g $Record 'notMounted' | Where-Object { $_ } | ForEach-Object { "$_" } | Sort-Object)
    if ($nm.Count) { $out.Add((& $mk 'trustca|notmounted' ($nm -join ',') 'red' 'CT-MAIL-1' @{ names = ($nm -join ', ') })) }
    $ib = [int](& $g $Record 'invalidBlocks')
    if ($ib -gt 0) { $out.Add((& $mk 'trustca|unreadable' "$ib" 'red' 'CT-MAIL-2' @{ n = $ib })) }
    @($out)
}

function Test-SitTrustAlertKeep {
    <# Pure. Does an OPEN customer CA alert (-Key trustca|...) that this check did not raise stay open (no evidence it cleared)?
       Yes when the record could not be read (-Read $false), is not fresh / not known, or says the layer is unreadable - then
       nothing about the certificates is known, so the expiry / not-carried / invalid-block alerts stay open and only the
       unreadable alert itself (trustca|notread) is current. No = a fresh readable record no longer shows it: resolved. #>
    param([Parameter(Mandatory)][string]$Key, $Record, [bool]$Read = $true, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $Read -or -not (Test-SitTrustRecordFresh -Record $Record -NowUtc $NowUtc)) { return $true }
    $g = { param($o, $n) if ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    "$(& $g $Record 'state')" -eq 'unreadable' -and $Key -ne $script:SitTrustNotReadKey
}

function ConvertTo-SitHeartbeatTrustLayer {
    <# Pure. The heartbeat's TrustLayer block (HEARTBEAT-FIELDS, soft) from the updater's record (-Record): EXACTLY
       { enabled, certs[] { subject, thumbprint, notAfter }, notMounted[], invalidBlocks, [state, reason,] readUtc } - never the
       PEM; v4 point 6: state 'unreadable' + reason when the install cannot read its layer (nothing listed then). The layer OFF
       (every install without it) = the helper's own off shape { enabled false, certs [], notMounted [], invalidBlocks 0, readUtc }
       (HEARTBEAT-FIELDS: off = nothing listed). $null (left out) when the switch $script:SitTrustLayerLive is off (LIVE since
       lane l41a; -Live forces it), there is no record, it was not known, or the read is more than 24 h old. #>
    param($Record, [datetime]$NowUtc = [datetime]::UtcNow, [switch]$Live)
    if (-not ($Live -or $script:SitTrustLayerLive)) { return $null }
    $g = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if (-not (Test-SitTrustRecordFresh -Record $Record -NowUtc $NowUtc)) { return $null }
    $on = [bool](& $g $Record 'enabled'); $bad = "$(& $g $Record 'state')" -eq 'unreadable'
    $b = [ordered]@{
        enabled = $on
        certs = @(if ($on -and -not $bad) { @(& $g $Record 'certs' | Where-Object { $_ } | Select-Object -First 10 | ForEach-Object { [ordered]@{ subject = "$(& $g $_ 'subject')"; thumbprint = "$(& $g $_ 'thumbprint')"; notAfter = (Format-SitTrustUtc (& $g $_ 'notAfter')) } }) })
        notMounted = @(if ($on -and -not $bad) { @(& $g $Record 'notMounted' | Where-Object { $_ } | ForEach-Object { "$_" } | Select-Object -First 40) })
        invalidBlocks = $(if ($on -and -not $bad) { [Math]::Min(100, [Math]::Max(0, [int](& $g $Record 'invalidBlocks'))) } else { 0 })
    }
    if ($bad) {
        $b.state = 'unreadable'
        $why = (("$(& $g $Record 'reason')" -replace '\p{Cc}', '?').Trim()); if ($why.Length -gt 200) { $why = $why.Substring(0, 200) }
        if ($why) { $b.reason = $why }
    }
    $b.readUtc = (Format-SitTrustUtc (& $g $Record 'readUtc'))
    $b
}

function Get-SitTrustOptionalState {
    <# Pure. The heartbeat's optionalComponents state of the key customer-trust (RIGHTS-LIVE-1: Invardia judges the rights rows
       marked feature customer-trust only while it is on): 'on' / 'off' from a fresh, known record (-Record), '' (left out)
       otherwise - and always '' if the TrustLayer field's switch is off ($script:SitTrustLayerLive, LIVE since lane l41a;
       -Live forces it): the key is sent together with the field. #>
    param($Record, [datetime]$NowUtc = [datetime]::UtcNow, [switch]$Live)
    if (-not ($Live -or $script:SitTrustLayerLive) -or -not (Test-SitTrustRecordFresh -Record $Record -NowUtc $NowUtc)) { return '' }
    $g = { param($o, $n) if ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if ([bool](& $g $Record 'enabled')) { 'on' } else { 'off' }
}

function Get-SitTrustNoDecryptList {
    <# Pure. The printed exempt list for a customer's TLS inspection (framework point 8, v4 text set CT-NET-INTRO / CT-NET-OTHER,
       word for word): the hosts that must NOT be decrypted - platform traffic the layer does not cover - and ScheduleIT's other
       hosts, which must stay allowed (they may be inspected). -Registry: the install's registry (<name>.azurecr.io).
       support/Set-ScheduleITCustomerTrustCa.ps1 prints the same (a test keeps the two equal). -> { Intro; Hosts[]; Other } #>
    param([string]$Registry = '<your registry>.azurecr.io')
    $r = "$Registry".Trim(); $n = ($r -split '\.')[0]
    [pscustomobject]@{
        Intro = (Get-SitTrustText 'CT-NET-INTRO')
        Hosts = @('mcr.microsoft.com', '*.data.mcr.microsoft.com', $r, "$n.<region>.data.azurecr.io", 'api.nuget.org',
            'the registry build agent pool''s service tags AzureKeyVault, Storage, EventHub, AzureActiveDirectory, AzureMonitor (ports 443 and 12000)',
            'login.microsoftonline.com (login.*)')
        Other = (Get-SitTrustText 'CT-NET-OTHER' @{ source = 'the install''s Azure Container Apps environment'
            hosts = 'invardia.com, <your storage>.blob.core.windows.net, <your storage>.table.core.windows.net, <your storage>.queue.core.windows.net, <your vault>.vault.azure.net, <your SQL server>.database.windows.net, graph.microsoft.com, management.azure.com' })
    }
}

function Test-SitHostCustomerTrust {
    <# Pure. A Windows host (a server with the ScheduleIT agent) uses the Windows certificate store, never the layer: ScheduleIT
       only CHECKS that the customer's CA certificates of the install setting (-Record: releases/trust-state.json) are in
       LocalMachine\Root (an intermediate also counts in LocalMachine\CA) and says so - the customer imports them (framework
       point 8). -Root / -Intermediate: the stores' certificates. -> { State (off | complete | missing | unknown); Missing[];
       Line; Level } #>
    param($Record, [System.Security.Cryptography.X509Certificates.X509Certificate2[]]$Root = @(), [System.Security.Cryptography.X509Certificates.X509Certificate2[]]$Intermediate = @())
    $g = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if (-not $Record) { return [pscustomobject]@{ State = 'unknown'; Missing = @(); Level = 'INFO'; Line = 'customer trust layer: no record from the update job yet - nothing to check on this server' } }
    if (-not [bool](& $g $Record 'enabled')) { return [pscustomobject]@{ State = 'off'; Missing = @(); Level = 'INFO'; Line = 'customer trust layer: not set - nothing to check on this server' } }
    $sha = { param($c) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]$c.RawData)).ToLowerInvariant() }
    $inRoot = @{}; foreach ($c in @($Root | Where-Object { $_ })) { $inRoot[(& $sha $c)] = $true }
    $inCa = @{}; foreach ($c in @($Intermediate | Where-Object { $_ })) { $inCa[(& $sha $c)] = $true }
    $certs = @(& $g $Record 'certs' | Where-Object { $_ })
    $missing = @($certs | Where-Object { $t = "$(& $g $_ 'thumbprint')"; -not ($inRoot.ContainsKey($t) -or $inCa.ContainsKey($t)) } | ForEach-Object { "$(& $g $_ 'subject')" })
    if (-not $certs.Count) { return [pscustomobject]@{ State = 'unknown'; Missing = @(); Level = 'WARN'; Line = 'customer trust layer: set, but the update job read no CA certificate - nothing to check on this server' } }
    if (-not $missing.Count) { return [pscustomobject]@{ State = 'complete'; Missing = @(); Level = 'OK'; Line = "customer trust layer: all $($certs.Count) customer CA certificate(s) are in this server's LocalMachine\Root (or LocalMachine\CA) store" } }
    [pscustomobject]@{ State = 'missing'; Missing = $missing; Level = 'WARN'
        Line = "customer trust layer: $($missing.Count) of $($certs.Count) customer CA certificate(s) are NOT in this server's LocalMachine\Root store ($($missing -join '; ')) - import them on this server (your own step; ScheduleIT only checks, it never imports)" }
}

function Get-SitTrustPassEnv {
    <# The layer's TEMPLATE env a script package's isolated process keeps (its environment is cleared): only
       SSL_CERT_DIR / NODE_EXTRA_CA_CERTS, and only when they hold EXACTLY the layer's values (non-secret paths), so a package
       run behind the customer's TLS inspection trusts the same CAs as its runner. -Environment: name -> value (default: this
       process). -> 'NAME=value' items. #>
    param([System.Collections.IDictionary]$Environment)
    $k = Get-CustomerTrustConstant
    $want = [ordered]@{ SSL_CERT_DIR = $k.SslCertDir; NODE_EXTRA_CA_CERTS = $k.FilePath }
    @(foreach ($n in $want.Keys) {
        $v = if ($Environment) { "$($Environment[$n])" } else { [Environment]::GetEnvironmentVariable($n) }
        if ($v -ceq $want[$n]) { "$n=$v" }
    })
}
