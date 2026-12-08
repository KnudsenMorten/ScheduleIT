# ScheduleIT.Edition.ps1 -- dot-sourced by ScheduleIT.psm1. EDITIONS-1 (owner 2026-12-01 via Invardia: "Community + Pro as
# recommended"; framework 12.6 LICENCE-DIMENSION, 12.6a LICENCE-FEATURES, 12.6b LICENCE-REQUEST, INSTALL-1, UPDATE-1).
#
#   * The signed licence names the EDITION (sku), the validity and the limits - never the features it unlocks.
#   * THIS file maps edition -> features ($script:SitFeatures, the ONE table). web/src/Edition.cs is its C# twin; the drift
#     test (web/tests/EditionTests.cs) reads the lines between the BEGIN / END markers below and compares them.
#   * Community needs no licence. Pro = a licence that verifies (signature, product, sku ^(pro|trial)(-.+)?$, the REAL tenant,
#     dates) and is valid or in grace (validTo + graceDays).
#   * caj-sit-updater reads the licence from the install's own vault every 15 min, verifies it HERE and publishes the
#     verified result (no licence text, no tenant list) as releases/edition.json. The portal, the agents, the commands job,
#     the watcher and the shared runner read that summary; Get-SitEditionState recomputes the status from its dates, so a
#     summary that stops being refreshed still expires on time.
#   * LAPSE (Pro after its grace, or a licence that no longer verifies): no data is deleted, nothing that already runs is
#     stopped - existing jobs, including package jobs, Azure jobs and their advanced rules, keep their state and keep
#     running on their schedule. Refused: every NEW Pro configuration (Test-SitEditionChange: a Pro setting that was not
#     in the list before, or a changed one) and every Pro ACTION a person or an application starts (run with options, dry
#     run, test run, saving / approving a package version, package values). Removing or deactivating
#     Pro configuration is always allowed. Security features are never gated.

# ---- the trusted licence signers (framework 12.6a + LIC-4: CN=Invardia-Licensing). A LIST, so a key can rotate without a
# flag day; a key fetched at run time is never trusted. NOT the release-manifest key (CN=Invardia-Updates, separate on purpose).
$script:SitLicenceSigners = @(
    @{ name = 'CN=Invardia-Licensing'; thumbprint = 'BA65E6AA62128EBE89A743722E404980F6D2878D'
       certB64 = 'MIIFQDCCAyigAwIBAgIQXXs1IY0ZQE2MwtugYutXwDANBgkqhkiG9w0BAQsFADAdMRswGQYDVQQDExJJbnZhcmRpYS1MaWNlbnNpbmcwHhcNMjYxMDAzMTY1NDMxWhcNMzYxMDAzMTcwNDMxWjAdMRswGQYDVQQDExJJbnZhcmRpYS1MaWNlbnNpbmcwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQCn9X21WYLer9r3ojq9lCP3eGV5YK8UMHoyyGT/q8carwQK+ztBRweKAgHyg8rr67utZ1zZBDRei64T/63nXGZpC666efzNZjIU+Og7vtO0bTNjQm/yVD/Q4KFZachYbE5orU+99HQcgRrcwnmmltyazyun2MV2CTk2nUDeMX5IIFD/1yIT8SLNFa6b6Gy4Ms/TIlc4u3lEH3zjbTSF+phSrbv7J6ytz5Eq1ahRkKHWcdBoF9GJo2ynWP0vTGHWvvjNdeVpXP1rkGnLt9MAQj2Us/2XiTgZzf26QLNiXX9YeJeUA9IVdPWczJav+YYkcICyG4ynwhPCudI6S2iDeu8jyL54gfVT871/+RFebzKHq9teY2vB0aGsbaW9VOmV5dDQ2mVfQLFTkNd1ByeZKv9tR0vPfaiZCza+DedApF2LfoAa7Y34pb9WHGRJFAPVmG2WMSsTY90Y0VBYrktF4g4q712W2ZdQc+QIxtvP5nsz6bk1QBvJ1Hcsr/euiysxmkFxcl3NH7WM1EKzdzUaYDJpysoE9e0jkjdJpb9bNNmSE7V9IMTk7r/XOiYJ+8qOALTgwUIEyOLi/hfOihJDRn31aJ6aPvzCEYikueJV5oALrDxquiXbPi8z10aMuXLL4hfi6B7U0qo2kOTPQ9Qh/cJFVkV9pEXjtY+NwwI9EtxgaQIDAQABo3wwejAOBgNVHQ8BAf8EBAMCB4AwCQYDVR0TBAIwADAdBgNVHSUEFjAUBggrBgEFBQcDAQYIKwYBBQUHAwIwHwYDVR0jBBgwFoAUuZzWkYh3hkE0oJH42LneYVKXIzowHQYDVR0OBBYEFLmc1pGId4ZBNKCR+Ni53mFSlyM6MA0GCSqGSIb3DQEBCwUAA4ICAQCluVZnotzEyS5ux+4hMuz9mOfpSJCNg5nkS8XxIHySiE2AEjVT4ZFEyykZUFoROv5clLBkO5icvDDRBitkeKHvioZruRPtVGy0fs0VxJ4VMcOU/i5cVdJXBQeyUFE8o//4+7FXZp10ToVNv/drjdO7adcNHRVjsddm2mXPNyHmE07ErV6eInPj+r0/1dogPBW1knF+T53RTwT2O0Ppe5qK0QEdBfo5sf4nvjg7ONNXYlW38SzXGLsXy6TZphRWqxLq7u31HAwujQGy9syO+TPIzusH1WHkCsvjDDRXNI8iYhKcS2wq/P/O6O4Ebt/PFN0hxyzyuYx4kreXKKhqrfsEMDxzMUQNnUEjFgU4/4atLVJpBvoDmb/MuQDIzlhxz8obAJi5BuxyjyemR9jg6XMIE2IAhe1v+MN0ZY58tbZR3t5rF30tp541NRaJfn4DBpqNmAIFyDQMdM2FogkFoOV+Mo0IBmGzV/jyv/2z+sre1P5MncLP2qZhfFmu595gWnNoOsMdUZmEWMkbISMGvGzfpPRF3IBan+fymCZSsKNB00E3W50Sh/t2sopEYc3eSwpu6bhvPUgB2ZKU6KN49Al4Pf41uldHVY0aVVp+kpLmRntDFzkTNXUG4OWOwF5gHuGY8jIrwDR7pCPSNzDWrUf857O6DyWEsHXERWg5OPLNUg==' }
)
$script:SitLicenceProduct = 'ScheduleIT'
# The product is read from the SIGNED payload, after the signature check (framework LICENCE-PRODUCT-SIGNED, Invardia
# 2026-12-04: the first key of the signed payload); the outer `product` is a hint only. A licence whose signed payload
# names no product, or another product, is refused.
$script:SitRequireSignedProduct = $true
$script:SitUpgradeText = 'Available in ScheduleIT Pro'
# Server limits (owner 2026-12-01: "Limit Community to a few servers" -> "2 servers"): Community includes 2 enrolled
# servers; a Pro licence includes 5 plus packs of 10 (limits.servers, always written by the shop). Only a NEW enrolment is
# ever refused - servers already enrolled (also servers 3+ after a lapse to Community) keep running.
$script:SitCommunityServers = 2
$script:SitProIncludedServers = 5
# Invardia's Community channel (owner 2026-12-01): the AUTHORITATIVE source is this anonymous API (+ /<ring>), a signed
# manifest with the update key. channel.json on the public repo's update-channel branch is only a mirror, usable as an
# override (SIT_COMMUNITY_CHANNEL). The public repo is named ScheduleIT.
$script:SitCommunityChannel = 'https://invardia.com/api/updates/scheduleit/community'

# ---- the product map: feature -> the edition that has it ('all' = Community and Pro, 'pro' = Pro only) ------------------
$script:SitFeatures = [ordered]@{
    # BEGIN SIT-FEATURES (one line per feature: 'id' = 'all'|'pro'; the C# twin's drift test parses these lines)
    'jobs' = 'all'                  # jobs and tasks, all schedule types, groups
    'run-control' = 'all'           # run, stop, activate, deactivate
    'retries-chains' = 'all'
    'today-history' = 'all'         # the Today board, logs, history and trends
    'health' = 'all'                # Health, the error codes, the health report
    'maintenance-once' = 'all'      # one-off maintenance windows
    'alerts-basic' = 'all'          # a mail on a failed, silent or missed run; a job's own recipients
    'servers' = 'all'               # enrolling servers (the licence's server limit applies to Pro)
    'runas-gmsa' = 'all'            # SYSTEM and gMSA with the check
    'roles-audit' = 'all'           # the roles and the audit
    'security' = 'all'              # script approval by SHA-256, no stored passwords, isolation, signed releases, security updates
    'packages' = 'pro'              # script packages and their approval workflow, values, library, convert, dry run, Developer, test runs
    'cloud-jobs' = 'pro'            # Azure cloud jobs and the shared runner
    'advanced-scheduling' = 'pro'   # repeating windows, named calendars, wait-for, finish-by, catch-up
    'advanced-alerting' = 'pro'     # digest, quiet hours, findings, slow-run, recipients per group
    'run-options' = 'pro'           # run with options (parameters) and dry run
    # END SIT-FEATURES
}
$script:SitFeatureNames = @{
    'packages' = 'script packages'; 'cloud-jobs' = 'Azure jobs'
    'advanced-scheduling' = 'advanced scheduling'; 'advanced-alerting' = 'advanced alerting'; 'run-options' = 'run with options'
}
function Get-SitFeatureTable { $script:SitFeatures }

function ConvertTo-SitCanonicalJson($Value) {
    # one text per value whatever the key order (hashtables keep no order): keys sorted, compressed
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = foreach ($k in (@($Value.Keys) | ForEach-Object { "$_" } | Sort-Object -CaseSensitive)) { (ConvertTo-Json -Compress -InputObject $k) + ':' + (ConvertTo-SitCanonicalJson $Value[$k]) }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Value -is [pscustomobject]) { $h = [ordered]@{}; foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = $p.Value }; return ConvertTo-SitCanonicalJson $h }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) { return '[' + ((@($Value) | ForEach-Object { ConvertTo-SitCanonicalJson $_ }) -join ',') + ']' }
    ConvertTo-Json -Compress -InputObject $Value
}

# ---- the licence: ONE function reads and verifies it (adjust the shape here only) ----------------------------------------
# File: { product, payloadB64, signature, signer } (Invardia packages/core/src/licence.ts). The signature is RSA-SHA256
# PKCS#1 v1.5 over the RAW bytes of payloadB64; the payload is parsed only after it verifies, and never re-serialised.
# Payload: { licenseId, customer, sku, features[], tenantIds[], validFrom, validTo (yyyy-MM-dd), graceDays (default 30),
# limits? { servers } }. features[] is informational ("*" today) and never the gate.
function ConvertFrom-SitLicence {
    <#
    .SYNOPSIS
    Reads and verifies a ScheduleIT licence file (pure). Returns Status (Missing | Invalid | WrongProduct | WrongTenant |
    NotPro | NotYetValid | Valid | Grace | Expired), Edition (pro only when Valid or Grace), the dates, the server limit.
    .PARAMETER TenantId
    The REAL tenant, read from the runtime identity's own token (Get-SitTokenTenant) - never from the licence or a setting.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][AllowNull()][string]$Text, [AllowEmptyString()][string]$TenantId = '', [datetime]$NowUtc = [datetime]::UtcNow,
          [object[]]$Signers = $script:SitLicenceSigners)
    $r = [ordered]@{ Status = 'Missing'; Edition = 'community'; Sku = ''; LicenceId = ''; Customer = ''; ValidFrom = $null; ValidTo = $null; GraceUntil = $null
        ServerLimit = $null; LimitProblem = ''; Features = @(); Signer = ''; Reason = 'no licence: the Community edition' }
    $out = { [pscustomobject]$r }
    $t = "$Text".Trim()
    if (-not $t -or $t -eq 'not-issued') { return (& $out) }
    try { $doc = $t | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { $r.Status = 'Invalid'; $r.Reason = 'the licence is not a licence file (not JSON)'; return (& $out) }
    if ($doc -isnot [System.Collections.IDictionary] -or -not "$($doc['payloadB64'])" -or -not "$($doc['signature'])") { $r.Status = 'Invalid'; $r.Reason = 'the licence file has no payloadB64 / signature'; return (& $out) }
    # the envelope's product is NOT signed: nothing is decided from it (framework LICENCE-PRODUCT-SIGNED: "no reader may
    # decide anything from it") - only the product inside the verified payload counts (below)
    try { $payload = [Convert]::FromBase64String("$($doc['payloadB64'])"); $sig = [Convert]::FromBase64String("$($doc['signature'])") }
    catch { $r.Status = 'Invalid'; $r.Reason = 'the licence payload or signature is not base64'; return (& $out) }
    $who = $null
    foreach ($s in @($Signers | Where-Object { $_ -and $_.certB64 -and $_.certB64 -notlike '@@*' })) {
        try {
            $c = [Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($s.certB64))
            $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($c)
            try { if ($rsa -and $rsa.VerifyData($payload, $sig, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)) { $who = $s.name } }
            finally { if ($rsa) { $rsa.Dispose() }; $c.Dispose() }
        } catch { }
        if ($who) { break }
    }
    if (-not $who) { $r.Status = 'Invalid'; $r.Reason = 'the licence signature does not verify with a trusted Invardia licensing key'; return (& $out) }
    $r.Signer = $who
    try { $p = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { $r.Status = 'Invalid'; $r.Reason = 'the signed payload is not JSON'; return (& $out) }
    # the product named INSIDE the signed payload must be ours (the outer one is not signed); an absent one is refused
    # ($script:SitRequireSignedProduct, on since 1.2.17; off only for a test).
    if ($p.Contains('product') -and "$($p['product'])" -and "$($p['product'])" -cne $script:SitLicenceProduct) { $r.Status = 'WrongProduct'; $r.Reason = "the signed licence is for '$($p['product'])'"; return (& $out) }
    if ($script:SitRequireSignedProduct -and -not "$($p['product'])") { $r.Status = 'WrongProduct'; $r.Reason = 'the signed licence does not name its product'; return (& $out) }
    $r.Sku = "$($p['sku'])"; $r.LicenceId = "$($p['licenseId'])".ToLowerInvariant(); $r.Customer = "$($p['customer'])"
    $r.Features = @(@($p['features']) | Where-Object { $_ } | ForEach-Object { "$_" })
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $d = { param($v) $x = [datetime]::MinValue; if ([datetime]::TryParseExact("$v", 'yyyy-MM-dd', $ci, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$x)) { $x.Date } else { $null } }
    $from = & $d $p['validFrom']; $to = & $d $p['validTo']
    if (-not $from -or -not $to -or $to -lt $from) { $r.Status = 'Invalid'; $r.Reason = 'the licence has no valid validFrom / validTo (yyyy-MM-dd)'; return (& $out) }
    $grace = 30; if ($p.Contains('graceDays') -and "$($p['graceDays'])" -match '^\d{1,3}$') { $grace = [int]"$($p['graceDays'])" }
    $r.ValidFrom = $from; $r.ValidTo = $to; $r.GraceUntil = $to.AddDays($grace)
    # limits.servers: 5 + 10 x packs. Absent = no limit. Present but not a whole number = the limit cannot be read: new
    # servers are refused until Invardia corrects it; nothing running stops (LimitProblem)
    if ($p.Contains('limits') -and $p['limits'] -is [System.Collections.IDictionary] -and $p['limits'].Contains('servers')) {
        $sv = $p['limits']['servers']
        if ("$sv" -match '^\d{1,6}$' -and [int]"$sv" -ge 1) { $r.ServerLimit = [int]"$sv" } else { $r.LimitProblem = "the licence's server limit '$sv' is not a whole number" }
    }
    # the licence names the tenant(s) it is for: an EMPTY list binds to nothing and is refused (review 1.2.17, low)
    $tids = @(@($p['tenantIds']) | Where-Object { $_ } | ForEach-Object { "$_".ToLowerInvariant() })
    if (-not $tids.Count) { $r.Status = 'WrongTenant'; $r.Reason = 'the licence names no Microsoft Entra tenant'; return (& $out) }
    if (-not $TenantId) { $r.Status = 'WrongTenant'; $r.Reason = 'the tenant this install runs in could not be read, so the licence''s tenant cannot be checked'; return (& $out) }
    if ($TenantId.ToLowerInvariant() -notin $tids) { $r.Status = 'WrongTenant'; $r.Reason = 'the licence is for another Microsoft Entra tenant'; return (& $out) }
    # Pro: pro / pro-*; the 60-day trial (1.2.29, SITE-PARITY-1 row 4) is Pro with a shorter licence - Invardia may name its
    # sku Trial (as SecurityInsight reads it) or pro-trial; the portal shows a trial by its sku
    if ($r.Sku -notmatch '^(?i)(pro|trial)(-.+)?$') { $r.Status = 'NotPro'; $r.Reason = "the licence is a '$($r.Sku)' licence, not Pro"; return (& $out) }
    $today = $NowUtc.ToUniversalTime().Date
    $fmt = { param($x) $x.ToString('yyyy-MM-dd', $ci) }
    if ($today -lt $from) { $r.Status = 'NotYetValid'; $r.Reason = "the licence starts $(& $fmt $from)" }
    elseif ($today -le $to) { $r.Status = 'Valid'; $r.Edition = 'pro'; $r.Reason = "valid until $(& $fmt $to)" }
    elseif ($today -le $r.GraceUntil) { $r.Status = 'Grace'; $r.Edition = 'pro'; $r.Reason = "ended $(& $fmt $to) - in grace until $(& $fmt $r.GraceUntil); renew it" }
    else { $r.Status = 'Expired'; $r.Reason = "ended $(& $fmt $to) (grace ended $(& $fmt $r.GraceUntil))" }
    & $out
}

function Get-SitLicenceCheck {
    <#
    .SYNOPSIS
    What the updater would publish for a licence (pure, read-only; tools/Test-SitLicence.ps1): edition, status, dates,
    server limit, signer and whether the given tenant matches - never the licence text, signature or tenant list.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [Parameter(Mandatory)][string]$TenantId, [datetime]$NowUtc = [datetime]::UtcNow, [object[]]$Signers = $script:SitLicenceSigners)
    $r = ConvertFrom-SitLicence -Text $Text -TenantId $TenantId -NowUtc $NowUtc -Signers $Signers
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $day = { param($x) if ($x) { ([datetime]$x).ToString('yyyy-MM-dd', $ci) } else { '' } }
    # the tenant check comes after the signature and product checks and before the sku and the dates
    $match = if ($r.Status -eq 'WrongTenant') { 'no' } elseif ($r.Status -in 'Missing', 'Invalid', 'WrongProduct') { 'not checked' } else { 'yes' }
    [pscustomobject]@{ edition = $r.Edition; status = $r.Status; validFrom = (& $day $r.ValidFrom); validTo = (& $day $r.ValidTo); graceUntil = (& $day $r.GraceUntil)
        serverLimit = $(if ($null -eq $r.ServerLimit) { 'no limit' } else { $r.ServerLimit }); limitProblem = $r.LimitProblem; tenantMatch = $match; signer = $r.Signer; reason = $r.Reason }
}

function Get-SitTokenTenant {
    <# The tenant id ('tid') of an access token - the runtime identity's REAL tenant (pure; '' when it cannot be read). #>
    param([AllowEmptyString()][string]$Token)
    $parts = "$Token".Split('.'); if ($parts.Count -lt 2) { return '' }
    $b = $parts[1].Replace('-', '+').Replace('_', '/'); $b += '=' * ((4 - $b.Length % 4) % 4)
    try { $t = "$(([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b)) | ConvertFrom-Json).tid)".ToLowerInvariant(); if ($t -match '^[0-9a-f-]{36}$') { $t } else { '' } } catch { '' }
}

# ---- the published summary (releases/edition.json) and the state every reader works with --------------------------------
function New-SitEditionSummary {
    <#
    .SYNOPSIS
    The verified licence as the summary caj-sit-updater publishes (pure): no licence text, no tenant list, no signature.
    lastProUtc remembers the last time a Pro licence verified, so a lapse reads "your Pro licence ended" in the portal.
    #>
    param([Parameter(Mandatory)]$Licence, $Previous, [datetime]$NowUtc = [datetime]::UtcNow,
          # INSTALL-1 (owner 2026-12-01): a Pro install has its install key but no licence yet = "waiting for its licence"
          # (status WaitingForLicence) - it gates like Community but is never labelled Community
          [switch]$InstallKeyPresent)
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $day = { param($x) if ($x) { ([datetime]$x).ToString('yyyy-MM-dd', $ci) } else { $null } }
    if ($InstallKeyPresent -and "$($Licence.Status)" -eq 'Missing') {
        $Licence = [pscustomobject]@{ Edition = 'community'; Status = 'WaitingForLicence'; Reason = 'ScheduleIT Pro - waiting for its licence; Pro features start when it arrives'
            Sku = ''; LicenceId = ''; Customer = ''; ValidFrom = $null; ValidTo = $null; GraceUntil = $null; ServerLimit = $null; LimitProblem = ''; Features = @(); Signer = '' }
    }
    $pl = if ($Previous) { $Previous.lastProUtc } else { $null }
    $last = if ($Licence.Edition -eq 'pro') { $NowUtc.ToUniversalTime().ToString('o') } elseif ($pl -is [datetime]) { $pl.ToUniversalTime().ToString('o') } elseif ("$pl") { "$pl" } else { $null }
    [ordered]@{ schema = 1; edition = "$($Licence.Edition)"; status = "$($Licence.Status)"; reason = "$($Licence.Reason)"; sku = "$($Licence.Sku)"
        licenceId = "$($Licence.LicenceId)"; customer = "$($Licence.Customer)"; validFrom = (& $day $Licence.ValidFrom); validTo = (& $day $Licence.ValidTo)
        graceUntil = (& $day $Licence.GraceUntil); serverLimit = $Licence.ServerLimit; limitProblem = "$($Licence.LimitProblem)"
        features = @($Licence.Features); signer = "$($Licence.Signer)"; checkedUtc = $NowUtc.ToUniversalTime().ToString('o'); lastProUtc = $last }
}

function Get-SitEditionState {
    <#
    .SYNOPSIS
    The effective edition from the published summary (pure). NO summary = "not known yet" (known = $false): no gate
    refuses anything (review 1.2.17, high: a Pro install must never run as Community while the updater has not published
    yet). Only a summary that SAYS Community (no licence, a licence that does not verify) or whose dates have lapsed gates.
    A summary of a licence that verified (Valid / Grace / NotYetValid / Expired) has its status recomputed from its dates
    NOW, so it expires on time even when nobody refreshes it.
    Returns { known, edition, status, pro, inGrace, lapsed, serverLimit, limitProblem, ... }.
    #>
    param($Summary, [datetime]$NowUtc = [datetime]::UtcNow)
    $g = { param($n) if ($null -eq $Summary) { return $null }; if ($Summary -is [System.Collections.IDictionary]) { $Summary[$n] } else { $p = $Summary.PSObject.Properties[$n]; if ($p) { $p.Value } } }
    $st = [ordered]@{ known = $true; unreadable = $false; waiting = $false; edition = 'community'; status = 'Missing'; pro = $false; inGrace = $false; lapsed = $false; reason = 'no licence: the Community edition'
        sku = ''; licenceId = ''; validFrom = $null; validTo = $null; graceUntil = $null; serverLimit = $null; limitProblem = ''; checkedUtc = $null }
    if ($null -eq $Summary) { $st.known = $false; $st.edition = 'unknown'; $st.status = 'Unknown'; $st.reason = 'the edition has not been published yet - nothing is refused'; return [pscustomobject]$st }
    foreach ($k in 'status', 'reason', 'sku', 'licenceId', 'validFrom', 'validTo', 'graceUntil', 'limitProblem', 'checkedUtc') { $v = & $g $k; if ($null -ne $v) { $st[$k] = "$v" } }
    $sl = & $g 'serverLimit'; if ("$sl" -match '^\d{1,6}$' -and [int]"$sl" -ge 1) { $st.serverLimit = [int]"$sl" }
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $d = { param($v) $x = [datetime]::MinValue; if ([datetime]::TryParseExact("$v", 'yyyy-MM-dd', $ci, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$x)) { $x.Date } else { $null } }
    if ($st.status -in 'Valid', 'Grace', 'NotYetValid', 'Expired') {
        $from = & $d $st.validFrom; $to = & $d $st.validTo; $gu = & $d $st.graceUntil
        $today = $NowUtc.ToUniversalTime().Date
        if (-not $from -or -not $to -or -not $gu) { $st.status = 'Invalid'; $st.reason = 'the published licence summary has no dates' }
        elseif ($today -lt $from) { $st.status = 'NotYetValid' }
        elseif ($today -le $to) { $st.status = 'Valid' }
        elseif ($today -le $gu) { $st.status = 'Grace' }
        else { $st.status = 'Expired' }
    }
    $st.pro = $st.status -in 'Valid', 'Grace'
    $st.edition = if ($st.pro) { 'pro' } else { 'community' }
    $st.inGrace = $st.status -eq 'Grace'
    # Unreadable (N1): the licence could not be read and no edition was published before - it gates like Community
    $st.unreadable = $st.status -eq 'Unreadable'
    # WaitingForLicence (INSTALL-1, owner 2026-12-01): a Pro install before its licence - gates like Community, labelled waiting
    $st.waiting = $st.status -eq 'WaitingForLicence'
    $st.lapsed = -not $st.pro -and ($st.status -eq 'Expired' -or [bool]"$(& $g 'lastProUtc')")
    # Community (and everything that gates like it: lapsed, Unreadable, waiting) includes 2 servers (owner 2026-12-01)
    if (-not $st.pro) { $st.serverLimit = $script:SitCommunityServers; $st.limitProblem = '' }
    [pscustomobject]$st
}

function Test-SitEditionGates {
    <# Can a gate refuse anything under this state? (pure) Only a KNOWN state that is not Pro gates; "not known yet" and
       Pro refuse nothing. -State may be a scriptblock that reads it (Get-SitEditionNow): it is invoked only here, so the
       edition is read only when a gate could refuse. #>
    param($State)
    if ($State -is [scriptblock]) { $State = & $State }
    [bool]($State -and $State.known -ne $false -and -not $State.pro)
}
function Test-SitFeature {
    <# Does this edition have the feature? (pure) An unknown feature id throws - a typo must never open or close a gate. #>
    param([Parameter(Mandatory)][string]$Feature, $State)
    if (-not $script:SitFeatures.Contains($Feature)) { throw "unknown feature '$Feature'" }
    if ($script:SitFeatures[$Feature] -eq 'all') { return $true }
    -not (Test-SitEditionGates $State)
}
function Get-SitUpgradeMessage {
    <# The ONE plain refusal text for a Pro feature on Community (the portal shows it as is; error code 'upgrade'). #>
    param([Parameter(Mandatory)][string[]]$Feature, [string]$What = '')
    $n = (@($Feature | Select-Object -Unique | ForEach-Object { $script:SitFeatureNames[$_] ?? $_ })) -join ', '
    "$script:SitUpgradeText`: $n$(if ($What) { " ($What)" }). This install runs ScheduleIT Community - a ScheduleIT Pro licence adds it. Nothing that already runs is changed."
}

# ---- what in a job list uses Pro (pure): key = one Pro setting with its value, value = the feature ------------------------
function Get-SitProUsage {
    <#
    .SYNOPSIS
    Every Pro setting in a job list (pure), as keys that carry the setting's value: a new or CHANGED Pro setting is a key
    the list did not have before. Defaults the portal always sends (slow-run factor 3, empty quiet hours) are not Pro.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$List)
    $u = [ordered]@{}
    $cj = { param($v) ConvertTo-SitCanonicalJson $v }
    foreach ($j in @($List['jobs'])) {
        if (-not $j) { continue }
        $id = "$($j['id'])"
        if ("$($j['runner'])" -eq 'cloud') { $u["job:$id`:cloud:$(& $cj $j['cloud'])|$($j['containerJob'])"] = 'cloud-jobs' }
        foreach ($t in @($j['tasks'])) { if ($t -and "$($t['type'])" -eq 'package') { $u["job:$id`:package:$($t['name'])=$($t['package'])@$($t['version'])"] = 'packages' } }
        $pol = $j['policy']
        if ($pol -is [System.Collections.IDictionary]) {
            if ($pol['after'] -and @($pol['after']).Count) { $u["job:$id`:after:$(& $cj $pol['after'])"] = 'advanced-scheduling' }
            if ($pol['sla'] -is [System.Collections.IDictionary] -and "$($pol['sla']['finishBy'])") { $u["job:$id`:sla:$($pol['sla']['finishBy'])"] = 'advanced-scheduling' }
            if ($pol['calendar'] -is [System.Collections.IDictionary] -and "$($pol['calendar']['name'])") { $u["job:$id`:calendar:$($pol['calendar']['name'])"] = 'advanced-scheduling' }
            if ($pol['params'] -and @($pol['params'] | Where-Object { $_ }).Count) { $u["job:$id`:params:$(& $cj $pol['params'])"] = 'run-options' }
            $al = $pol['alerts']
            if ($al -is [System.Collections.IDictionary]) {
                if ("$($al['quietFrom'])" -or "$($al['quietTo'])") { $u["job:$id`:quiet:$($al['quietFrom'])-$($al['quietTo'])"] = 'advanced-alerting' }
                if ($al['digestOnly'] -eq $true) { $u["job:$id`:digestOnly"] = 'advanced-alerting' }
                if ($null -ne $al['durationFactor'] -and "$($al['durationFactor'])" -ne '' -and [double]"$($al['durationFactor'])" -ne 3) { $u["job:$id`:slow:$($al['durationFactor'])"] = 'advanced-alerting' }
            }
        }
    }
    $rules = $List['rules']
    if ($rules -is [System.Collections.IDictionary]) {
        foreach ($w in @($rules['maintenance'])) {
            if (-not $w) { continue }
            if ($w['repeat']) { $u["rules:window:$($w['id']):$(& $cj $w['repeat'])"] = 'advanced-scheduling' }
            if ("$($w['mode'])" -eq 'catchup') { $u["rules:catchup:$($w['id'])"] = 'advanced-scheduling' }
        }
        if ($rules['calendars'] -is [System.Collections.IDictionary]) { foreach ($n in @($rules['calendars'].Keys)) { $u["rules:calendar:$n`:$(& $cj $rules['calendars'][$n])"] = 'advanced-scheduling' } }
        $ra = $rules['alerting']
        if ($ra -is [System.Collections.IDictionary]) {
            if ($ra['groups'] -is [System.Collections.IDictionary]) { foreach ($g in @($ra['groups'].Keys)) { $u["rules:group:$g`:$(& $cj $ra['groups'][$g])"] = 'advanced-alerting' } }
            if ("$($ra['digestAt'])") { $u["rules:digestAt:$($ra['digestAt'])"] = 'advanced-alerting' }
        }
    }
    $u
}

function Test-SitEditionChange {
    <#
    .SYNOPSIS
    The agent's gate on a job-list edit (pure): $null = allowed; else the plain upgrade text. On Community (and after a
    lapse) a Pro setting that is NEW or CHANGED is refused; what was already there stays, and removing it is allowed.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Before, [Parameter(Mandatory)][System.Collections.IDictionary]$After, $State)
    $old = Get-SitProUsage $Before; $new = Get-SitProUsage $After
    $added = @($new.Keys | Where-Object { -not $old.Contains($_) })
    if (-not $added) { return $null }   # nothing new: the edition is not even read (-State as a scriptblock)
    if (-not (Test-SitEditionGates $State)) { return $null }
    $jobs = @($added | Where-Object { $_ -like 'job:*' } | ForEach-Object { ($_ -split ':')[1] } | Select-Object -Unique)
    Get-SitUpgradeMessage -Feature @($added | ForEach-Object { $new[$_] }) -What $(if ($jobs) { "job $($jobs -join ', ')" } elseif (@($added | Where-Object { $_ -like 'rules:*' })) { 'schedule rules' } else { '' })
}

function Test-SitEditionRun {
    <#
    .SYNOPSIS
    The gate on a run a person or an application starts (pure): $null = allowed. Run now / rerun / chain of any existing
    job is in every edition (a job keeps running after a lapse); run with options, a dry run and a test run need Pro.
    #>
    param([Parameter(Mandatory)][string]$Action, [System.Collections.IDictionary]$Params, [string]$RequestedBy = '', $State)
    $f = @()
    if ($Action -in 'dryrun') { $f += 'run-options' }
    if ($Action -eq 'test-run') { $f += 'packages' }
    if ($Params -and $Params.Count) { $f += 'run-options' }
    # a plain run / rerun / chain / stop never reads the edition (review 1.2.17 M1: a storage error must not fail it)
    if (-not $f) { return $null }
    if (-not (Test-SitEditionGates $State)) { return $null }
    Get-SitUpgradeMessage -Feature $f
}

function Test-SitAlertAllowed {
    <# The watcher: digest, findings (ACTION) and slow-run (DURATION) mails are Pro; failed / silent / missed / late / agent
       alerts are in every edition (pure). Not known yet = sent. #>
    param([Parameter(Mandatory)][string]$Kind, $State)
    if ($Kind -in 'DIGEST', 'ACTION', 'DURATION') { return -not (Test-SitEditionGates $State) }
    $true
}
function Test-SitAlertPolicyApplies {
    <# A job's digest-only and quiet hours (advanced alerting) hold an alert back only when the digest exists, i.e. not on
       Community: there a FAILED / SILENT / MISSED / LATE / AGENT mail is never swallowed by a setting that is Pro (review
       1.2.17 M2). Pure. #>
    param($State)
    -not (Test-SitEditionGates $State)
}

# ---- the server count (EDITIONS-1: 5 enrolled Windows servers included, packs of 10; Azure jobs are not counted) ----------
function Get-SitServerCount {
    <#
    .SYNOPSIS
    The enrolled servers (pure): hosts rows Active, Paused or Enrolling, plus a server whose agent reports without a hosts
    row (installed before the hosts table). Pending (a code not used yet), Removing, Removed and Azure jobs do not count.
    #>
    param([object[]]$Hosts = @(), [object[]]$Agents = @(), [string]$Except = '')
    $g = { param($o, $n) if ($o -is [System.Collections.IDictionary]) { $o[$n] } else { $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } } }
    $rows = @{}; foreach ($h in @($Hosts | Where-Object { $_ })) { $rows["$(& $g $h 'RowKey')".ToLowerInvariant()] = "$(& $g $h 'State')" }
    $n = @($rows.Keys | Where-Object { $rows[$_] -in 'Active', 'Paused', 'Enrolling' })
    $n += @($Agents | Where-Object { $_ } | ForEach-Object { "$(& $g $_ 'RowKey')".ToLowerInvariant() } | Where-Object { $_ -and -not $rows.ContainsKey($_) })
    @($n | Where-Object { $_ -and $_ -ne $Except.ToLowerInvariant() } | Select-Object -Unique).Count
}
function Test-SitServerEnrol {
    <#
    .SYNOPSIS
    May one MORE server be enrolled? (pure) $null = yes; else the plain refusal naming the limit and how to add a pack.
    Only a new server is ever refused: servers already enrolled and their jobs never stop (framework 12.6) - also servers
    3+ of a Pro install that fell back to Community. Not known yet: no limit (nothing is refused before the first publish).
    #>
    param([Parameter(Mandatory)][int]$Enrolled, $State)
    if (-not $State -or $State.known -eq $false) { return $null }
    if (-not $State.pro) {
        # Community, and what gates like it (a lapsed licence, Unreadable, waiting for the licence): 2 servers (owner 2026-12-01)
        if ($Enrolled -lt $script:SitCommunityServers) { return $null }
        return "ScheduleIT Community includes $script:SitCommunityServers servers; a Pro licence includes $script:SitProIncludedServers. $Enrolled are enrolled, so a new server is not added until there are fewer than $script:SitCommunityServers or the install has its Pro licence. Servers already enrolled keep running."
    }
    if ("$($State.limitProblem)") { return "A new server cannot be added: $($State.limitProblem). Your servers keep running; ask Invardia to correct the licence." }
    $lim = $State.serverLimit
    if ($null -eq $lim) { return $null }
    if ($Enrolled -lt [int]$lim) { return $null }
    "Your ScheduleIT Pro licence includes $lim server(s), and $Enrolled are enrolled. Add a pack of 10 servers to your licence at Invardia, or remove a server first. Servers already enrolled keep running."
}
function Get-SitServerUse {
    <# used / limit / percent / state (ok | warn from 90 % | at | over | none) for the portal and the heartbeat (pure). #>
    param([Parameter(Mandatory)][int]$Enrolled, $State)
    $lim = if ($State -and $State.known -ne $false) { if ($State.pro) { $State.serverLimit } else { $script:SitCommunityServers } } else { $null }
    if ($null -eq $lim) { return [pscustomobject]@{ used = $Enrolled; limit = $null; percent = $null; state = 'none' } }
    $pct = [int][math]::Floor(100.0 * $Enrolled / [int]$lim)
    $s = if ($Enrolled -gt $lim) { 'over' } elseif ($Enrolled -eq $lim) { 'at' } elseif ($pct -ge 90) { 'warn' } else { 'ok' }
    [pscustomobject]@{ used = $Enrolled; limit = [int]$lim; percent = $pct; state = $s }
}

# ---- IO: the updater publishes, everyone else reads -------------------------------------------------------------------
$script:SitEditionBlob = 'edition.json'
$script:SitEditionCache = $null; $script:SitEditionCacheUtc = [datetime]::MinValue
function Read-SitEditionSummary {
    <#
    .SYNOPSIS
    releases/edition.json -> the summary, or $null when there is none (= not known yet: nothing is refused). Cached 5
    minutes per process. A read that FAILS returns the last good summary this process read (review 1.2.17 M1), and
    $null (not known yet) when it never read one - never "Community" because of a network error. -Throw: fail instead.
    #>
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [switch]$Refresh, [switch]$Throw)
    if (-not $Refresh -and $script:SitEditionCacheUtc -gt [datetime]::UtcNow.AddMinutes(-5)) { return $script:SitEditionCache }
    try {
        $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitEditionBlob -Auth $Auth
        $s = if ($b -and "$($b.Content)".Trim()) { $b.Content | ConvertFrom-Json } else { $null }
    } catch {
        if ($Throw) { throw }
        Write-SitLog "edition: releases/$script:SitEditionBlob could not be read ($(($_.Exception.Message -split "`n")[0])) - the last summary read is used" WARN
        return $script:SitEditionCache
    }
    $script:SitEditionCache = $s; $script:SitEditionCacheUtc = [datetime]::UtcNow
    $s
}
function Get-SitEditionNow {
    <# Read-SitEditionSummary + Get-SitEditionState in one call (the agent, the commands job, the watcher). #>
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' })
    Get-SitEditionState -Summary (Read-SitEditionSummary -Account $Account -Auth $Auth)
}
function Publish-SitEdition {
    <#
    .SYNOPSIS
    caj-sit-updater, every run: the licence from the install's own vault (invardia-licence), verified with the pinned
    licensing keys against the REAL tenant of the updater's own token, published as releases/edition.json on every run
    (Community included). The licence text never reaches a log or the summary. Returns the summary.
    When the licence or the tenant cannot be READ (a vault error such as 403, a token without a tenant):
      - a summary ALREADY published is kept (a passing vault error never downgrades a working Pro install) - throws;
      - with NO summary yet, status 'Unreadable' is published (the reason, nothing secret), which gates exactly like
        Community (review 1.2.17 round 2, N1: deleting edition.json and removing the updater's vault right must not leave
        "not known yet" for ever) - then throws, so the run is a failure. A deleted summary is therefore rewritten at the
        next run: Pro when the licence can be read, Unreadable when it cannot.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName, [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow)
    $prev = $null; $pb = Get-SitBlob -Account $Account -Container releases -Name $script:SitEditionBlob -Auth $Auth
    if ($pb -and "$($pb.Content)".Trim()) { try { $prev = $pb.Content | ConvertFrom-Json } catch { } }
    $write = { param($s) Set-SitBlob -Account $Account -Container releases -Name $script:SitEditionBlob -Content ($s | ConvertTo-Json -Depth 4) -ContentType 'application/json' -Auth $Auth | Out-Null }
    $fail = {
        param([string]$why)
        if ($prev) { throw "$why - the published edition is kept" }
        & $write (New-SitEditionUnreadable -Reason $why -NowUtc $NowUtc)
        throw "$why - no edition was published yet, so it is published as Unreadable (Pro features are paused until the licence can be read)"
    }
    $text = $null
    try { $text = Read-SitLicenceText -VaultName $VaultName -Account $Account -Auth $Auth -Channel "$env:SIT_CHANNEL" }   # the vault, or a Pro customer's knocked licence
    catch { if ("$($_.Exception.Message)" -notmatch '(?i)SecretNotFound|404|not found') { & $fail "the licence could not be read from the install's vault ($(($_.Exception.Message -split "`n")[0] -replace '(?i)bearer\s+\S+', 'bearer ***'))" } }
    $tid = try { Get-SitTokenTenant (Get-SitAccessToken -Resource Storage -Auth $Auth) } catch { '' }
    if (-not $tid) { & $fail 'the tenant of the updater''s own token could not be read' }
    $lic = ConvertFrom-SitLicence -Text $text -TenantId $tid -NowUtc $NowUtc
    # INSTALL-1: an install key without a licence = a Pro install waiting for its licence (only "missing" or the placeholder
    # counts as no key; a key that cannot be read is treated as none - the label is then Community, the gates the same)
    $key = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim() } catch { '' }
    $sum = New-SitEditionSummary -Licence $lic -Previous $prev -NowUtc $NowUtc -InstallKeyPresent:($key -and $key -ne 'not-issued')
    $key = $null
    # written on EVERY run, Community included (review 1.2.17, high): the readers know the edition from the first run on
    & $write $sum
    $sum
}
function Test-SitEditionRepublish {
    <# Pure. 1.2.31 (h) (trial install 2026-12-07): the updater publishes releases/edition.json FIRST, before the licence knock,
       so the run that first pulls a licence (or claims the install key) left 'community' / waiting published until the next
       run (~15 min of Pro features refused, a heartbeat that said community). Publish AGAIN in the same run when the knock
       may have changed what the edition reads:
         -Knock 'claimed'                 the install key was claimed (the licence is stored) -> yes
         -Knock 'renewed <old>-><new>' / 'superseded <old>-><new>'  1.2.31 (p): a renewed or re-issued licence was stored
                                          (an upgrade such as Pro -> Pro Business changes the edition while it stays Valid) -> yes
         -Knock 'has-key'                 nothing was knocked -> no
         any other result (waiting / pending / rejected / no newer licence / failed: a licence may have been stored before the
                                          claim stopped) -> yes while the edition published this run is not Pro (Valid / Grace) or none was
       #>
    param([AllowEmptyString()][string]$Knock = '', $Published)
    if ($Knock -eq 'claimed' -or $Knock -match '^(renewed|superseded) ') { return $true }
    if (-not $Knock -or $Knock -eq 'has-key') { return $false }
    $st = if ($null -eq $Published) { '' } elseif ($Published -is [System.Collections.IDictionary]) { "$($Published['status'])" } else { "$($Published.status)" }
    $st -notin 'Valid', 'Grace'
}
function New-SitEditionUnreadable {
    <# The summary published when no summary exists yet and the licence cannot be read (pure): status Unreadable, edition
       community, the reason only - it gates exactly like Community (Get-SitEditionState / Test-SitEditionGates). #>
    param([Parameter(Mandatory)][string]$Reason, [datetime]$NowUtc = [datetime]::UtcNow)
    [ordered]@{ schema = 1; edition = 'community'; status = 'Unreadable'; reason = "the licence could not be read - Pro features are paused until it can ($Reason)"
        sku = ''; licenceId = ''; customer = ''; validFrom = $null; validTo = $null; graceUntil = $null; serverLimit = $null; limitProblem = ''
        features = @(); signer = ''; checkedUtc = $NowUtc.ToUniversalTime().ToString('o'); lastProUtc = $null }
}

function Get-SitHeartbeatLicence {
    <# Pure. The heartbeat's licence fields (1.2.31 (k), trial proof 2026-12-07: a trial in grace showed as plain 'trial'),
       from Get-SitEditionState, in the shape Invardia's uplink validator takes (uplink.ts):
         LicenceState  top-level, Invardia's CLOSED list valid | grace | expired | none | waiting | unreadable (1.2.32 (u)3:
                       Invardia 1.0.1661 takes waiting - a Pro install before its licence - and unreadable; any other value
                       refuses the WHOLE heartbeat, so only these six are ever sent);
         LicenceStatus top-level detail field (kept in the record's Detail, never refused): the same finer state, kept for
                       the readers that already use it;
         GraceUntil    top-level, optional, yyyy-MM-dd: the last day of the grace period - sent ONLY with LicenceState
                       grace (HEARTBEAT-FIELDS 2026-12-07), never with valid / expired.
       Every field is left out while the edition is not known yet (no summary published). -> ordered dictionary. #>
    param($State)
    $o = [ordered]@{}
    if (-not $State -or $State.known -eq $false) { return $o }
    $st = "$($State.status)"
    $fine = if ($State.waiting) { 'waiting' } elseif ($State.unreadable) { 'unreadable' } else {
        switch ($st) { 'Valid' { 'valid' } 'Grace' { 'grace' } 'Expired' { 'expired' } default { 'none' } } }
    if ($fine -in 'valid', 'grace', 'expired', 'none', 'waiting', 'unreadable') { $o.LicenceState = $fine }
    $o.LicenceStatus = $fine
    # HEARTBEAT-FIELDS (2026-12-07): GraceUntil goes only WITH LicenceState grace - never with valid / expired / none.
    if ($fine -eq 'grace' -and "$($State.graceUntil)" -match '^\d{4}-\d{2}-\d{2}$') { $o.GraceUntil = "$($State.graceUntil)" }
    $o
}
function Get-SitHeartbeatLicenceId {
    <# 12.6b: an identified heartbeat names the installed licence (a lower-case GUID), left OUT when there is none (pure). #>
    param($Summary)
    $id = if ($Summary) { "$(if ($Summary -is [System.Collections.IDictionary]) { $Summary['licenceId'] } else { $Summary.licenceId })".ToLowerInvariant() } else { '' }
    if ($id -match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { $id } else { $null }
}

# ---- the update source (UPDATE-1.1: the SOURCE is decided by the edition) ---------------------------------------------
function Get-SitUpdateSource {
    <#
    .SYNOPSIS
    'invardia' (the Pro channel) or 'community' (Invardia's signed Community channel, anonymous) - pure.
    An install KEY decides (owner 2026-12-01, INSTALL-1): a Pro install with its key but no licence yet takes the PRO source
    and waits for its licence (Test-SitWaitingForLicence); it never falls back to Community silently. No key = Community.
    (COMMUNITY-INSTALL-KEY, an opt-in key for a Community install, is not built; when it is, it needs its own marker.)
    #>
    param([AllowEmptyString()][AllowNull()][string]$InstallKey, [AllowEmptyString()][AllowNull()][string]$LicenceText)
    $k = "$InstallKey".Trim()
    if ($k -and $k -ne 'not-issued') { 'invardia' } else { 'community' }
}
function Test-SitWaitingForLicence {
    <# A Pro install that has its install key but no licence yet (pure): it takes no update and no Pro feature until the
       licence arrives. A Pro CUSTOMER install knocks for it itself (Invoke-SitLicenceKnock, framework 12.6b, 1.2.18). #>
    param([AllowEmptyString()][AllowNull()][string]$InstallKey, [AllowEmptyString()][AllowNull()][string]$LicenceText)
    $k = "$InstallKey".Trim(); $l = "$LicenceText".Trim()
    [bool]($k -and $k -ne 'not-issued' -and (-not $l -or $l -eq 'not-issued'))
}
function Get-SitCommunityChannel {
    <# The Community channel address (pure): SIT_COMMUNITY_CHANNEL when it is an https address (e.g. the mirror's
       channel.json), else Invardia's authoritative API (owner 2026-12-01). Never empty. #>
    param([AllowEmptyString()][AllowNull()][string]$Override)
    if ("$Override" -match '^https://[^\s''"]+$') { "$Override" } else { $script:SitCommunityChannel }
}
function Select-SitCommunityOffer {
    <#
    .SYNOPSIS
    The Community channel's entry for THIS install's ring (pure): from channel.json ({ "ring2": {..}, "ring3": {..} }, each
    entry Invardia's Pro answer shape { manifestB64, signature, keyId, downloadUrl }) or from a single answer of that shape.
    Community rings are 2 and 3 only. $null = nothing released to the ring.
    #>
    param([Parameter(Mandatory)]$Channel, [Parameter(Mandatory)][int]$Ring)
    if ($Ring -notin 2, 3) { throw "a Community install takes ring 2 or 3, not ring $Ring" }
    $get = { param($o, $n) if ($o -is [System.Collections.IDictionary]) { $o[$n] } else { $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } } }
    $e = if (& $get $Channel 'manifestB64') { $Channel } else { & $get $Channel "ring$Ring" }
    if (-not $e) { return $null }
    foreach ($k in 'manifestB64', 'signature', 'keyId', 'downloadUrl') { if (-not "$(& $get $e $k)") { throw "the Community channel's ring $Ring entry has no $k" } }
    [pscustomobject]@{ manifestB64 = "$(& $get $e 'manifestB64')"; signature = "$(& $get $e 'signature')"; keyId = "$(& $get $e 'keyId')"; downloadUrl = "$(& $get $e 'downloadUrl')" }
}
