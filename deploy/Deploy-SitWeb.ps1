#Requires -Version 7.2
<#
  Deploy-SitWeb.ps1 -- the ScheduleIT portal ca-sit-web, framework SECURE-WEB-1 (the EPS/PIM-proven pattern):
    1. image sit-web built IN AZURE (ACR quick build)
    2. app registration 'ScheduleIT' (single tenant, own scope user_impersonation, ID-token issuance on, no secret)
       + federated credential = the web identity id-sit-web (secretless built-in sign-in, 5c)
       + enterprise app: assignment REQUIRED; the people in -Users are assigned
    3. container app ca-sit-web (one container, 8080, scale 0..1, the FIC secret NAME holds only the identity's client id)
    4. authConfigs/current: Microsoft's sign-in on every path, token store in our storage through the web identity
    5. ScheduleIT's own role store: -SuperAdmins get SuperAdmin
  Idempotent. ARM + Graph REST through ScheduleIT.Common as the install's Invardia Support app (the internal install
  too since 1.2.36, INTERNAL-VIA-SUPPORT - never the Tier-0 management identity). -Install <name>
  (deploy\SitInstall.ps1): a customer install, in its own tenant, through the Invardia Support app; it names its own
  -Users and -SuperAdmins.
  The app registration's owner at a customer install (SECAUDIT-1a 2, Invardia ruling 2026-11-07): the install's own
  updater id-sit-updater, set and read back; the Invardia Support app is then removed as owner and read back. A later run
  through the Support app changes the registration only while it is still owner; otherwise it says what differs and the
  one step a customer Application Administrator takes, and the rest of the run goes on.
#>
[CmdletBinding()]
param(
    [string[]]$Users,          # default (internal install only): the owner
    [string[]]$SuperAdmins,    # default (internal install only): the owner
    [switch]$SkipBuild, [string]$Tag,
    [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal',
    # WEBAPP-ONDEMAND-1: true = 24x7 (min 1 replica), false = on demand (min 0, the default); left out = the recorded choice
    [ValidateSet('', 'true', 'false')][string]$WebAppAlwaysOn = '',
    [string]$Reason = 'ScheduleIT install: converge the portal'
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
foreach ($pn in 'Users', 'SuperAdmins') {
    if ($PSBoundParameters.ContainsKey($pn)) { continue }
    if ($inst.Kind -ne 'internal') { throw "install '$($inst.Name)' is a customer install: name its portal people (-Users and -SuperAdmins)" }
    Set-Variable -Name $pn -Value @((Get-SitInternalValues).PortalUsers)
}
$base = Read-SitInstallFacts $inst
# a customer install's role store is its own SQL: without it there is no store this deploy may write, and the deploy
# host's own identity is never used for it (security review L2) - checked before anything is written
if ($inst.Kind -ne 'internal' -and -not (Test-SitSqlStore)) { throw "install '$($inst.Name)': its SQL is not set up yet - run deploy\Deploy-SitSql.ps1 -Install $($inst.Name) first" }
$arm = 'https://management.azure.com'
$rgId = "/subscriptions/$($base.subscriptionId)/resourceGroups/$($base.resourceGroup)"
$acrName = $base.registry.Split('.')[0]; $acrId = "$rgId/providers/Microsoft.ContainerRegistry/registries/$acrName"
$tid = $base.tenantId
$ia = Get-SitInstallAuth -Profile $inst -Reason $Reason -ResolveObjectId; $auth = $ia.Auth   # INTERNAL-VIA-SUPPORT: the internal install's deploy identity is its Support app too
$web = $base.identities.'id-sit-web'
if (-not $web) { throw "id-sit-web missing in $($inst.FactsLabel) - run Deploy-ScheduleITBase.ps1 first" }
$ficSecret = 'override-use-mi-fic-assertion-client-id'   # lowercase: the App Service name fails on Container Apps
$scopeValue = 'user_impersonation'
function Retry409([scriptblock]$b) { for ($i = 1; ; $i++) { try { return & $b } catch { if ($i -ge 8 -or "$_" -notmatch 'HTTP 409|ContainerAppOperationInProgress') { throw }; Start-Sleep 15 } } }

# ---- 0. the release's version (owner 2026-11-29; framework PUB-8): never other code under the live version ---------
. (Join-Path $PSScriptRoot 'Get-SitReleaseVersion.ps1')
$rv = Get-SitReleaseVersion -Repo $repo
# a verified release package (the installer, deploy\SitInstall.ps1 Get-SitPackageInfo) has no git: its files ARE the commit
$pkg = Get-SitPackageInfo -Repo $repo
if (-not $pkg -and (git -C $repo status --porcelain VERSION RELEASENOTES.md)) { throw 'VERSION or RELEASENOTES.md has uncommitted changes - commit first' }
$webCommit = if ($SkipBuild -and $PSBoundParameters.ContainsKey('Tag')) { ($Tag -replace '-dirty$', '') } else { $rv.Commit }   # -SkipBuild -Tag <image>: the image's own commit
# the live portal's version: a read failure stops the deploy (never a silently skipped check); only "no app yet" passes
$liveApp = try { Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/containerApps/ca-sit-web?api-version=2025-01-01" -Auth $auth } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { $null } else { throw "the live portal could not be read for its version: $_" } }
$liveEnv = @(if ($liveApp) { $liveApp.properties.template.containers[0].env })
$live = [pscustomobject]@{ version = "$(@($liveEnv | Where-Object name -eq 'SIT_VERSION')[0].value)"; commit = "$(@($liveEnv | Where-Object name -eq 'SIT_COMMIT')[0].value)" }
# DEPLOY-AFTER-FAILED-RING0 (1.2.48): a failed ring 0 attempt that deployed the portal at build commit A blocks the next build
# commit B of the same version no longer when A and B have the same image inputs (git; a release package has no git: refused as before)
$sameInputs = if (-not $pkg) { { param($PrevCommit) . (Join-Path $PSScriptRoot 'SitBuild.ps1'); Test-SitSameImageInputs -Repo $repo -From $PrevCommit -To $webCommit } } else { $null }
Assert-SitNewVersion -Version $rv.Version -Commit $webCommit -Previous $(if ($live.version) { $live }) -SameImageInputs $sameInputs

# ---- 1. image ----------------------------------------------------------------------------------------------------
if (-not $Tag -and $pkg) { $Tag = $rv.Commit }
if (-not $Tag) { $Tag = (git -C $repo rev-parse --short HEAD); if (git -C $repo status --porcelain web) { $Tag = (Get-Date).ToString('yyyyMMddHHmm') + '-dirty' } }
$image = "$($base.registry)/sit-web:$Tag"
if (-not $SkipBuild) {
    # the server installer is served by the portal (signed-in download) - one source: support/Install-SitAgent.ps1
    $instDir = Join-Path $repo 'web\src\wwwroot\install'; New-Item -ItemType Directory -Force $instDir | Out-Null   # never $inst (the install's profile)
    Copy-Item (Join-Path $repo 'support\Install-SitAgent.ps1') $instDir -Force
    # the Help area (WHATS-NEW-1, BRAND-2.13): every released version's What's new card + the product docs, from the
    # COMMITTED files (git show HEAD:<path>, so an uncommitted edit never reaches the portal)
    [Console]::OutputEncoding = [Text.Encoding]::UTF8   # git show's bytes are UTF-8 (the docs carry non-ASCII text)
    $wn = Join-Path $repo 'web\src\wwwroot\whats-new'; $dd = Join-Path $repo 'web\src\wwwroot\docs'
    foreach ($d in $wn, $dd) { if (Test-Path $d) { Remove-Item -LiteralPath $d -Recurse -Force }; New-Item -ItemType Directory -Force $d | Out-Null }
    try {   # build-only copies: removed in finally, so a throw below never leaves them in the working tree (review 2026-11-30)
        $cardFiles = @(Get-SitTreeFiles -Repo $repo -Commit $webCommit -Dir 'whats-new' | Where-Object { $_ -match '\.json$' })
        $cards = foreach ($f in $cardFiles) {
            $txt = Get-SitTreeText -Repo $repo -Commit $webCommit -Path $f
            if ($null -eq $txt -or -not $txt.Trim()) { throw "what's new file $f could not be read from $webCommit" }
            try { $txt | ConvertFrom-Json } catch { throw "what's new file $f does not parse: $_" }
        }
        if (@($cards).Count -ne $cardFiles.Count) { throw "$($cardFiles.Count) what's new files, $(@($cards).Count) cards read - none is left out" }
        if (-not @($cards | Where-Object { "$($_.version)" -eq $rv.Version })) { throw "whats-new/$($rv.Version).json is missing in $webCommit - every release ships its What's new (framework WHATS-NEW-1)" }
        ConvertTo-Json -InputObject @($cards) -Depth 6 | Set-Content -LiteralPath (Join-Path $wn 'index.json') -Encoding utf8NoBOM
        $docList = @([ordered]@{ file = 'FEATURES.md'; title = 'Features'; src = 'docs/FEATURES.md' }, [ordered]@{ file = 'DESIGN.md'; title = 'Design'; src = 'docs/DESIGN.md' },
                     [ordered]@{ file = 'README.md'; title = 'Overview'; src = 'README.md' }, [ordered]@{ file = 'RELEASENOTES.md'; title = 'Release notes'; src = 'RELEASENOTES.md' })
        # a release package ships only the customer documents (security review H1): the Help area then shows those it has
        if ($pkg) { $docList = @($docList | Where-Object { $null -ne (Get-SitTreeText -Repo $repo -Commit $webCommit -Path $_.src) }) }
        foreach ($d in $docList) { $dt = Get-SitTreeText -Repo $repo -Commit $webCommit -Path $d.src; if ($null -eq $dt) { throw "$($d.src) could not be read from $webCommit" }; $dt | Set-Content -LiteralPath (Join-Path $dd $d.file) -Encoding utf8NoBOM }
        ConvertTo-Json -InputObject @($docList | ForEach-Object { [ordered]@{ file = $_.file; title = $_.title } }) | Set-Content -LiteralPath (Join-Path $dd 'index.json') -Encoding utf8NoBOM
        # this run's OWN build file (1.2.29; support host 2026-12-05 22:28: two installs of one release removed each other's
        # %TEMP%\sit-web-<commit>.tar.gz): a unique name, removed at the end - also when the build fails
        $tgz = New-SitTempPath -Prefix "sit-web-$Tag" -Extension '.tar.gz'
        & tar.exe -czf $tgz --exclude=bin --exclude=obj -C (Join-Path $repo 'web') . ; $tarExit = $LASTEXITCODE
    } finally { foreach ($d in $wn, $dd) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } } }
    try {
        if ($tarExit) { throw 'tar failed' }
        $up = Invoke-SitRest -Method POST -Uri "$arm$acrId/listBuildSourceUploadUrl?api-version=2019-06-01-preview" -Auth $auth
        Invoke-WebRequest -Method PUT -Uri $up.uploadUrl -InFile $tgz -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
    } finally { if ($tgz) { Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue } }
    $run = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $auth -Body @{
        type = 'DockerBuildRequest'; sourceLocation = $up.relativePath; dockerFilePath = 'Dockerfile'; imageNames = @("sit-web:$Tag"); isPushEnabled = $true
        platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 1800 }
    Write-SitLog "ACR build $($run.properties.runId) for $image"
    do { Start-Sleep 10; $st = (Invoke-SitRest -Uri "$arm$acrId/runs/$($run.properties.runId)?api-version=2019-06-01-preview" -Auth $auth).properties.status } while ($st -in 'Queued', 'Started', 'Running')
    if ($st -ne 'Succeeded') {
        $log = Invoke-SitRest -Method POST -Uri "$arm$acrId/runs/$($run.properties.runId)/listLogSasUrl?api-version=2019-06-01-preview" -Auth $auth
        throw "ACR build $st`n$(((Invoke-WebRequest -Uri $log.logLink).Content -split "`n" | Select-Object -Last 40) -join "`n")"
    }
    Write-SitLog "image built: $image" OK
}

# ---- address ------------------------------------------------------------------------------------------------------
$cae = Invoke-SitRest -Uri "$arm$($base.environmentId)?api-version=2024-03-01" -Auth $auth
$fqdn = "ca-sit-web.$($cae.properties.defaultDomain)"
$url = "https://$fqdn"

# ---- 2. app registration + FIC + enterprise app --------------------------------------------------------------------
# THIS install's app registration, never another one in the tenant (install review H2: a second install - DEV / PROD - or a
# customer's own app named ScheduleIT is never taken over): found by its per-install tag, or by the id this deploy kept
# in the install's portal facts (the tag index can lag right after a create); never by name
$appTag = "scheduleit:web:$($base.installId)"
$app = @((Invoke-SitGraph -Path "applications?`$filter=tags/any(t:t eq '$appTag')" -Auth $auth).value)[0]
if (-not $app -and (Test-Path -LiteralPath $inst.WebFile)) {
    $keptId = "$((Get-Content -LiteralPath $inst.WebFile -Raw | ConvertFrom-Json).appObjectId)"
    if ($keptId -match '^[0-9a-fA-F-]{36}$') { $k = try { Invoke-SitGraph -Path "applications/$keptId" -Auth $auth } catch { $null }; if ($k -and @($k.tags) -contains $appTag) { $app = $k } }
}
if (-not $app -and $inst.Kind -eq 'internal') {
    # the internal install's app from before the per-install tag: the one tagged scheduleit:web that ALSO answers this
    # portal's redirect - it gets the tag, once (the internal install only)
    $old = @(@((Invoke-SitGraph -Path "applications?`$filter=tags/any(t:t eq 'scheduleit:web')" -Auth $auth).value) | Where-Object { @($_.web.redirectUris) -contains "$url/.auth/login/aad/callback" })
    if ($old.Count -eq 1) {
        $app = $old[0]
        Invoke-SitGraph -Method PATCH -Path "applications/$($app.id)" -Auth $auth -Body @{ tags = @(@($app.tags) + $appTag | Select-Object -Unique) } | Out-Null
        Write-SitLog "app registration $($app.appId): tagged $appTag (the internal install's app from before the per-install tag)" OK
    } elseif ($old.Count -gt 1) { throw "$($old.Count) app registrations tagged scheduleit:web answer $url - nothing is changed; tag the right one $appTag by hand" }
}
$created = $false
if (-not $app) {
    $created = $true
    $app = Invoke-SitGraph -Method POST -Path 'applications' -Auth $auth -Body @{
        displayName = 'ScheduleIT'; signInAudience = 'AzureADMyOrg'; tags = @('scheduleit:web', $appTag); groupMembershipClaims = 'None'
        api = @{ oauth2PermissionScopes = @(@{ id = [guid]::NewGuid().ToString(); value = $scopeValue; type = 'User'; isEnabled = $true
            adminConsentDisplayName = 'Use ScheduleIT'; adminConsentDescription = 'Lets the ScheduleIT portal and admin script act for the signed-in user.'
            userConsentDisplayName = 'Use ScheduleIT'; userConsentDescription = 'Lets ScheduleIT act for you.' }) }
        requiredResourceAccess = @(@{ resourceAppId = '00000003-0000-0000-c000-000000000000'; resourceAccess = @(@{ id = 'e1fe6dd8-ba31-4d61-89e7-88639da4683d'; type = 'Scope' }) })
    }
    Write-SitLog "app registration ScheduleIT created: $($app.appId)" OK
    for ($i = 0; $i -lt 12; $i++) { try { $null = Invoke-SitGraph -Path "applications/$($app.id)" -Auth $auth; break } catch { Start-Sleep 5 } }   # Entra replication
}
$appId = $app.appId
$fic = @{ name = 'id-sit-web'; issuer = "https://login.microsoftonline.com/$tid/v2.0"; subject = $web.principalId; audiences = @('api://AzureADTokenExchange') }
# a customer install run through the Support app changes the registration only while the app is still its owner (the run
# that created it); once id-sit-updater owns it, the Support app never changes it (SECAUDIT-1a 2, ruling 2026-11-07)
$regOwner = $inst.Kind -eq 'internal' -or $ia.Kind -ne 'support' -or $created -or ($ia.ObjectId -in @(Invoke-SitGraph -Path "applications/$($app.id)/owners?`$select=id" -Auth $auth -All | ForEach-Object { "$($_.id)" }))
$regDrift = @()
if (-not $regOwner) {
    $regDrift = @(Get-SitWebAppDrift -App (Invoke-SitGraph -Path "applications/$($app.id)" -Auth $auth) -Url $url -FicSubject $fic.subject -Fics @((Invoke-SitGraph -Path "applications/$($app.id)/federatedIdentityCredentials" -Auth $auth).value))
    if ($regDrift.Count) { Write-SitLog "the app registration ScheduleIT ($appId) lacks: $($regDrift -join '; ') - the Invardia Support app is no longer its owner, so this run does not change it: a customer Application Administrator adds it (the rest of the run goes on)" WARN }
    else { Write-SitLog "the app registration ScheduleIT ($appId) is as this release wants it - owned by id-sit-updater, not changed by the Support app" OK }
}
if ($regOwner) {
# 1.2.31 (SEC-DEVIATION-1 b): the remote trigger is gone, so its app role ScheduleIT.Trigger leaves the registration.
# Entra refuses removing an ENABLED role: a registration that still has it enabled gets it disabled first, then the PATCH
# below leaves it out (Get-SitTriggerRoleRemoval; every other app role is kept)
$roleCut = Get-SitTriggerRoleRemoval -AppRoles @((Invoke-SitGraphNewObjectCall -What 'the portal''s app roles' -Call { Invoke-SitGraph -Path "applications/$($app.id)?`$select=appRoles" -Auth $auth }).appRoles)
if ($null -ne $roleCut.Disable) {
    $null = Invoke-SitGraphNewObjectCall -What 'the retired app role ScheduleIT.Trigger' -Call { Invoke-SitGraph -Method PATCH -Path "applications/$($app.id)" -Auth $auth -Body @{ appRoles = @($roleCut.Disable) } }
    Write-SitLog 'the retired app role ScheduleIT.Trigger disabled (removed next)' OK
}
# every Graph write below names an object this run may have created moments ago (the app, its service principal): through
# Invoke-SitGraphNewObjectCall - a 404 / NoBackingApplicationObject is Entra replication, tried again 5 s apart for about a
# minute (customer installs 2026-12-05: the app PATCH answered 404 after the GET wait had passed); any other error at once
$null = Invoke-SitGraphNewObjectCall -What 'the portal''s app registration' -Call { Invoke-SitGraph -Method PATCH -Path "applications/$($app.id)" -Auth $auth -Body @{
    identifierUris = @("api://$appId")
    web = @{ redirectUris = @("$url/.auth/login/aad/callback"); logoutUrl = "$url/.auth/logout"; implicitGrantSettings = @{ enableIdTokenIssuance = $true; enableAccessTokenIssuance = $false } }
    # public client for the admin script's browser sign-in (auth code + PKCE on http://localhost)
    publicClient = @{ redirectUris = @('http://localhost') }; isFallbackPublicClient = $false
    # no app role: the remote trigger and its role ScheduleIT.Trigger are gone (1.2.31); any other role is kept
    appRoles = @($roleCut.Final)
    # idtyp in access tokens: the API tells an app-only token from a user token with certainty
    optionalClaims = @{ accessToken = @(@{ name = 'idtyp'; essential = $false; additionalProperties = @() }) }
} }
$fics = @((Invoke-SitGraphNewObjectCall -What 'the portal''s federated credentials' -Call { Invoke-SitGraph -Path "applications/$($app.id)/federatedIdentityCredentials" -Auth $auth }).value)
if (-not ($fics | Where-Object { $_.subject -eq $fic.subject })) { $null = Invoke-SitGraphNewObjectCall -What 'the portal''s federated credential' -Call { Invoke-SitGraph -Method POST -Path "applications/$($app.id)/federatedIdentityCredentials" -Body $fic -Auth $auth }; Write-SitLog 'federated credential (id-sit-web) added' OK }
}
$sp = @((Invoke-SitGraph -Path "servicePrincipals?`$filter=appId eq '$appId'" -Auth $auth).value)[0]
# an app created moments ago: the POST can answer 400 NoBackingApplicationObject until Entra has replicated it (a customer install,
# 2026-12-05) - tried again 5 s apart for about a minute, any other error at once
if (-not $sp) { $sp = Invoke-SitGraphNewObjectCall -What 'the portal''s service principal' -Call { Invoke-SitGraph -Method POST -Path 'servicePrincipals' -Body @{ appId = $appId; tags = @('WindowsAzureActiveDirectoryIntegratedApp') } -Auth $auth }; Start-Sleep 10 }
$null = Invoke-SitGraphNewObjectCall -What 'the portal''s service principal' -Call { Invoke-SitGraph -Method PATCH -Path "servicePrincipals/$($sp.id)" -Body @{ appRoleAssignmentRequired = $true } -Auth $auth }
$assigned = @((Invoke-SitGraphNewObjectCall -What 'the portal''s assignments' -Call { Invoke-SitGraph -Path "servicePrincipals/$($sp.id)/appRoleAssignedTo" -Auth $auth }).value)
foreach ($u in $Users) {
    $usr = Invoke-SitGraph -Path "users/$u`?`$select=id,userPrincipalName" -Auth $auth
    if ($assigned | Where-Object principalId -eq $usr.id) { continue }
    $null = Invoke-SitGraphNewObjectCall -What "the portal's assignment of $u" -Call { Invoke-SitGraph -Method POST -Path "servicePrincipals/$($sp.id)/appRoleAssignedTo" -Auth $auth -Body @{ principalId = $usr.id; resourceId = $sp.id; appRoleId = '00000000-0000-0000-0000-000000000000' } }
    Write-SitLog "assigned $u to the ScheduleIT enterprise app" OK
}
# tenant-wide consent for the app's own scope + Graph sign-in scopes (so nobody gets a consent prompt); best effort
try {
    $graphSp = @((Invoke-SitGraph -Path "servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'" -Auth $auth).value)[0]
    $grants = @((Invoke-SitGraph -Path "oauth2PermissionGrants?`$filter=clientId eq '$($sp.id)'" -Auth $auth).value)
    foreach ($g in @(@{ res = $sp.id; scope = $scopeValue }, @{ res = $graphSp.id; scope = 'openid profile email offline_access User.Read' })) {
        if ($grants | Where-Object resourceId -eq $g.res) { continue }
        $null = Invoke-SitGraphNewObjectCall -What 'the portal''s admin consent' -Call { Invoke-SitGraph -Method POST -Path 'oauth2PermissionGrants' -Auth $auth -Body @{ clientId = $sp.id; consentType = 'AllPrincipals'; resourceId = $g.res; scope = $g.scope } }
    }
    Write-SitLog 'admin consent recorded' OK
} catch { Write-SitLog "admin consent not recorded ($($_.Exception.Message)) - the first sign-in asks for consent once" WARN }
# the owner (SECAUDIT-1a 2, Invardia ruling 2026-11-07), customer installs: id-sit-updater set and read back, then the Invardia
# Support app removed and read back - after every Graph change above, which still needed it as owner
$webOwner = $null
if ($inst.Kind -ne 'internal') {
    $webOwner = Set-SitWebAppOwner -Auth $auth -AppObjectId $app.id -AppId $appId -UpdaterId "$($base.identities.'id-sit-updater'.principalId)" -SupportId $(if ($ia.Kind -eq 'support') { $ia.ObjectId } else { '' })
    if ($webOwner.Action) { Write-SitLog "app registration owner: $($webOwner.Action) (the rest of the run goes on)" WARN }
    else { Write-SitLog "app registration ScheduleIT ($appId): owner id-sit-updater read back$(if ($webOwner.SupportRemoved) { '; the Invardia Support app is not an owner (read back)' })" OK }
    # ... and never owner of the enterprise app (service principal) either (Invardia 2026-12-04): removed, read back
    if ($ia.Kind -eq 'support') {
        $webOwner | Add-Member -NotePropertyName SpSupportRemoved -NotePropertyValue (Remove-SitSpOwner -Auth $auth -SpObjectId "$($sp.id)" -SupportId $ia.ObjectId) -Force
        Write-SitLog "enterprise app ScheduleIT: the Invardia Support app is not an owner (read back)" OK
    }
}

# ---- release info shown in the GUI: the VERSION (owner 2026-11-29: "a real version number"; framework PUB-8) and its
# "what's new" = the newest RELEASENOTES section's first-level lines, in plain words (never commit subjects or hashes)
$rn = @(Get-Content (Join-Path $repo 'RELEASENOTES.md'))
$s = ($rn | Select-String -Pattern '^## ' | Select-Object -First 1).LineNumber
$notes = [System.Collections.Generic.List[string]]::new()
if ($s) {
    foreach ($line in $rn[$s..($rn.Count - 1)]) {
        if ($line -match '^## ') { break }   # the next release's section
        if ($line -match '^- (.+)$' -and $notes.Count -lt 10) {
            # the bold headline; a short one ("Security") keeps the start of its sentence; never markdown, at most 110 characters
            $t = ($Matches[1] -replace '\*\*|`', '' -replace '\[([^\]]+)\]\([^)]+\)', '$1').Replace('|', '/').Trim()
            $head, $rest = $t -split ':\s*', 2
            $n = if ($rest -and $head.Length -lt 14) { "$head`: $rest" } else { $head }
            $notes.Add($(if ($n.Length -gt 110) { $n.Substring(0, 107) + '...' } else { $n }))
        }
    }
}
if (-not $notes) { $notes = @('maintenance release') }
# the data store: the install's facts "store" = sql (set at the cut-over) -> SIT_SQL; otherwise Storage. INTERNAL-CONFIG-STORE
# (1.2.48): facts without `store` keep the RUNNING portal's SIT_SQL or are refused, and a portal that runs with SIT_SQL never
# loses it (Resolve-SitDeployStore / Assert-SitKeepsSqlStore, deploy\SitInstall.ps1)
$storeSwitch = "$env:SIT_STORE_SWITCH" -eq '1'   # tools\Switch-SitStore.ps1's own redeploy: the one way the store may change
$storeRes = Resolve-SitDeployStore -Facts $base -Label $inst.FactsLabel -LiveSql @(Get-SitLiveEnvValue -Resource $liveApp -Name 'SIT_SQL') -StoreSwitch:$storeSwitch
Write-SitLog $storeRes.Line $(if ($storeRes.Source -eq 'live') { 'WARN' } else { 'OK' })
$storeEnv = @(if ($storeRes.Sql) { @{ name = 'SIT_SQL'; value = $storeRes.Sql } })
Assert-SitKeepsSqlStore -Name 'ca-sit-web' -Live $liveApp -Env $storeEnv -StoreSwitch:$storeSwitch
# the header's ENVIRONMENT group (BRAND-2.2): the install's edition name and its OWN ring (internal\azure-base.json)
# ENV-NAME-MASTER: the header shows Invardia's name for the environment (releases/environment.json, kept by the updater);
# SIT_ENVIRONMENT is the install's own name, shown only until Invardia's is read - never the edition
$installEnv = @(@{ name = 'SIT_ENVIRONMENT'; value = (Get-SitConfiguredEnvironmentName -Profile $inst) }, @{ name = 'SIT_RING'; value = "$($base.ring)" })
$releaseEnv = $installEnv + @(@{ name = 'SIT_VERSION'; value = $rv.Version }, @{ name = 'SIT_COMMIT'; value = $webCommit },@{ name = 'SIT_RELEASED_UTC'; value = [datetime]::UtcNow.ToString('o') }, @{ name = 'SIT_RELEASE_NOTES'; value = ($notes -join '|') })
# the Security page's "Base images" card (ADMIN-UX-1 point 7): each part's pinned Microsoft image vs the tag's current
# one, read from Microsoft's registry NOW (anonymous REST), from the Dockerfiles of the released commit. The portal never
# calls out; between deploys Invardia's image-patch notice detects a newer image. A failed read is shown as "not
# checked", never a failed deploy.
# the functions ship in ScheduleIT.Common (ScheduleIT.BaseImages.ps1, imported above) - also in a release package, which has
# no tools/ (1.2.31 (g): the installer said "base images not checked: Get-SitBaseImages is not recognized")
$baseImages = try {
    $dockerfiles = @{}
    foreach ($p in (Get-SitBaseImageParts)) { $t = Get-SitTreeText -Repo $repo -Commit $webCommit -Path $p.file; if ($null -ne $t) { $dockerfiles[$p.file] = $t } }
    $bi = Get-SitBaseImages -Dockerfiles $dockerfiles
    foreach ($r in $bi.parts) { Write-SitLog "base image $($r.label): $($r.image) $($r.state)$(if ($r.error) { " ($($r.error))" })" $(if ($r.state -eq 'current') { 'OK' } else { 'WARN' }) }
    ConvertTo-SitBaseImagesSetting -State $bi
} catch { Write-SitLog "base images not checked: $($_.Exception.Message)" WARN; ConvertTo-Json -Compress -InputObject ([ordered]@{ checkedUtc = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); parts = @(); error = 'the registry could not be read at deploy' }) }
$releaseEnv += @(@{ name = 'SIT_BASE_IMAGES'; value = $baseImages })
# New job "In Azure" (ADMIN-UX-1 phase 3): the rights profiles in plain language, which ones have a deployed shared runner
# (internal\azure-base.json pkgProfilesDeployed, written by Deploy-SitCloudJobs) and the cost rate when one is configured
# (azure-base.json costRate { currency, perVcpuSecond, perGibSecond } - a person's input, never a price in the code)
Import-Module (Join-Path $repo 'src\ScheduleIT\ScheduleIT.psm1') -Force
$rpSetting = ConvertTo-SitRightsProfilesSetting -Rights (Get-Content (Join-Path $repo 'deploy\sit-identity-rights.json') -Raw | ConvertFrom-Json) `
    -Deployed @(if ($base.PSObject.Properties['pkgProfilesDeployed']) { $base.pkgProfilesDeployed }) -Rate $(if ($base.PSObject.Properties['costRate']) { $base.costRate })
$releaseEnv += @(@{ name = 'SIT_RIGHTS_PROFILES'; value = $rpSetting })
# SECURITY-BASELINE-1 v2 point 2 (Invardia 11bdd108b + e2f00080c; 1.2.44 lane l44b): the app registration's
# api.requestedAccessTokenVersion decides the sign-in's allowed audiences (step 4) and the portal's own (SIT_ACCESS_TOKEN_VERSION,
# web/src/TokenCheck.cs): unset / 1 = api://<client id> only; 2 = the bare client id kept, reported. An unreadable value =
# api://<client id> only (the narrower list; a v2 token would then be refused, never an ID token let in).
$atvRead = try { (Invoke-SitGraphNewObjectCall -What 'the portal''s token version' -Call { Invoke-SitGraph -Path "applications/$($app.id)?`$select=api" -Auth $auth }).api.requestedAccessTokenVersion }
           catch { Write-SitLog "the app registration's requestedAccessTokenVersion could not be read ($(("$_" -split "`n")[0])) - allowed audiences: api://$appId only" WARN; $null }
$audPlan = Get-SitWebAudiencePlan -ClientId $appId -AccessTokenVersion $atvRead
if ($null -eq $audPlan.Audiences) { Write-SitLog "$($audPlan.Line) - this deploy uses api://$appId only" WARN; $audPlan = Get-SitWebAudiencePlan -ClientId $appId -AccessTokenVersion $null }
Write-SitLog $audPlan.Line $(if ($audPlan.KeepBare) { 'WARN' } else { 'OK' })
$releaseEnv += @(@{ name = 'SIT_ACCESS_TOKEN_VERSION'; value = $(if ($audPlan.KeepBare) { '2' } else { '1' }) })

# ---- 3. container app ---------------------------------------------------------------------------------------------
$appPath = "$rgId/providers/Microsoft.App/containerApps/ca-sit-web"
# WEBAPP-ONDEMAND-1 + WEBAPP-ALWAYSON-APPLY-1: ONE stored setting (Invardia's ruling 2026-12-05, like SI) - sit.settings
# WebAppAlwaysOn, written by the portal only; the updater applies it within ~15 min. The deploy reads the row as the
# updater does and applies it; the installer's -WebAppAlwaysOn (this run's, else the profile's) is only the FIRST value,
# which the portal seeds once, audited and insert-only, when no row exists (SIT_WEBAPP_ALWAYSON_SEED, web/src/Seed.cs).
# A row that cannot be read: min replicas stay as found, the installer's value is never applied.
$waRow = $null; $waRead = $true
if (Test-SitSqlStore) {
    $fwW = $null; $sqlSrvW = (("$env:SIT_SQL" -split '/', 2)[0] -split '\.', 2)[0]
    try {
        if ($ia.Kind -eq 'browser') { $fwW = Open-SitInstallerSqlFirewall -Auth $auth -ServerId "$rgId/providers/Microsoft.Sql/servers/$sqlSrvW" -Probe { Invoke-SitSql -Query 'SELECT 1 AS one' -Auth $auth | Out-Null } }
        # its own row, which only the portal (sit_web) may write (security review of bf02d4f): never an audit row
        $waRow = @(Invoke-SitSql -Auth $auth -Query "SELECT Value AS v FROM sit.settings WHERE Name = N'WebAppAlwaysOn'")[0]
    } catch { $waRead = $false; Write-SitLog "web app: the portal setting WebAppAlwaysOn could not be read ($(("$_" -split "`n")[0])) - min replicas are left AS FOUND and the installer's value is NOT applied; the updater applies the setting once it can read it" WARN }
    finally { if ($fwW) { Close-SitInstallerSqlFirewall -Auth $auth -ServerId "$rgId/providers/Microsoft.Sql/servers/$sqlSrvW" -Name $fwW } }
}
$liveTag = if ($liveApp -and $liveApp.tags -and $liveApp.tags.PSObject.Properties[$script:SitWebAppAlwaysOnTag]) { "$($liveApp.tags.($script:SitWebAppAlwaysOnTag))" } else { '' }
$liveMin = if ($liveApp -and $liveApp.properties.template.scale -and $null -ne $liveApp.properties.template.scale.minReplicas) { [int]$liveApp.properties.template.scale.minReplicas } else { $null }
$waSeed = if ($WebAppAlwaysOn -in 'true', 'false') { $WebAppAlwaysOn } elseif ($inst.PSObject.Properties['WebAppAlwaysOn'] -and $null -ne $inst.WebAppAlwaysOn -and "$($inst.WebAppAlwaysOn)" -ne '') { if ([bool]$inst.WebAppAlwaysOn) { 'true' } else { 'false' } } else { '' }
$wao = Resolve-SitWebAppAlwaysOn -SqlStore (Test-SitSqlStore) -SettingRead $waRead -Setting $(if ($waRow) { "$($waRow.v)" } else { '' }) -Seed $waSeed -Tag $liveTag -LiveMinReplicas $liveMin
if ($waRow -and $waSeed -and "$($waRow.v)" -ne $waSeed) { Write-SitLog "web app: the installer's -WebAppAlwaysOn $waSeed is not applied - the portal setting ($($waRow.v)) counts; change it in the portal (Settings, Portal availability)" WARN }
elseif ((Test-SitSqlStore) -and $waRead -and -not $waRow -and $waSeed) { Write-SitLog "web app: no portal setting yet - the installer's -WebAppAlwaysOn $waSeed is only its first value: the portal writes it at a SuperAdmin's first visit and the updater then applies it (within about 15 minutes); until then the app runs as $($wao.Source) says" INFO }
$webTags = @{ product = 'scheduleit'; role = 'web'; $script:SitWebAppAlwaysOnTag = $(if ($wao.Value) { 'true' } else { 'false' }) }
# min replicas 0 (on demand): ScheduleIT relies on Azure's default HTTP scale rule for an app with ingress (it wakes on a request); SI adds an explicit http-on-demand rule instead (1.2.21 review F2 (b))
$minReplicas = if ($wao.Value) { 1 } else { 0 }
Write-SitLog "web app: $(if ($wao.Value) { '24x7 (min 1 replica)' } else { 'on demand (min 0 replicas)' }) - from $($wao.Source) (WebAppAlwaysOn)" $(if ($wao.Kept) { 'WARN' } else { 'OK' })
$probe = { param($t) @{ type = $t; httpGet = @{ path = '/healthz'; port = 8080; scheme = 'HTTP' }; initialDelaySeconds = 3; periodSeconds = 10; failureThreshold = 3; timeoutSeconds = 3 } }
$body = @{
    location = $base.location; tags = $webTags
    identity = @{ type = 'UserAssigned'; userAssignedIdentities = @{ $web.id = @{} } }
    properties = @{ environmentId = $base.environmentId; workloadProfileName = 'Consumption'
        configuration = @{ activeRevisionsMode = 'Single'
            ingress = @{ external = $true; targetPort = 8080; transport = 'auto'; allowInsecure = $false; traffic = @(@{ latestRevision = $true; weight = 100 }) }
            registries = @(@{ server = $base.registry; identity = $web.id })
            secrets = @(@{ name = $ficSecret; value = "$($web.clientId)" }) }
        template = @{ containers = @(@{ name = 'web'; image = $image; resources = @{ cpu = 0.25; memory = '0.5Gi' }; probes = @((& $probe 'Liveness'), (& $probe 'Readiness'))
                env = @(@{ name = 'SIT_STORAGE'; value = $base.storageAccount }, @{ name = 'SIT_TENANT_ID'; value = $tid }, @{ name = 'SIT_APP_ID'; value = $appId }, @{ name = 'AZURE_CLIENT_ID'; value = "$($web.clientId)" }
                    @{ name = 'SIT_WEBAPP_ALWAYSON'; value = $(if ($wao.Value) { 'true' } else { 'false' }) }) + @(if ($waSeed) { @{ name = 'SIT_WEBAPP_ALWAYSON_SEED'; value = $waSeed } }) + $releaseEnv + $storeEnv })
            scale = @{ minReplicas = $minReplicas; maxReplicas = 1 } } }
}
# the customer trust layer (CUSTOMER-TRUST-LAYER-1 v4 points 5 + 10, opt-in; lane l40a): this PUT replaces the app whole, so
# while the install setting is set the deploy carries the layer by the VALUE route - the vault bundle (readable while the
# deploy holds its run-time Key Vault right), else the value the running app holds (listSecrets) - as the app's secret value,
# mounted at /mnt/customer-trust with SSL_CERT_DIR. id-sit-web holds NO Key Vault right. The updater keeps it in step on
# every check. Off = nothing added (a PUT without it takes it off). Through the shared helper only (Add-SitTrustLayer).
# v5 point 14 (helper 1.0.4, lane l42d): the running value is read whenever the app carries the layer, so a value
# byte-identical to the vault bundle is carried as it is - an expired certificate never blocks the deploy.
$trust = Get-SitTrustSetting -ResourceGroupId $rgId -VaultName "$(if ($base.PSObject.Properties['keyVault']) { $base.keyVault })" -Auth $auth -ReadValue
$keepPem = ''
if ($liveApp -and (Test-SitTrustLiveLayer -Resource $liveApp)) {
    try { $keepPem = Get-SitTrustSecretValue -Secrets @((Invoke-SitRest -Method POST -Uri "$arm$appPath/listSecrets?api-version=2024-03-01" -Auth $auth).value) }
    catch { Write-SitLog "customer trust layer: the running portal's value could not be read ($(("$_" -split "`n")[0]))" WARN }
}
$tl = Add-SitTrustLayer -Body $body -Name 'ca-sit-web' -Setting $trust -KeepPem $keepPem -LiveHasLayer:([bool]($liveApp -and (Test-SitTrustLiveLayer -Resource $liveApp)))
$body = $tl.Body; Write-SitLog $tl.Line $tl.Level
# B-L3 (1.2.41 review): the portal carries the layer but no PEM could be read (setting unknown / bundle unreadable AND the
# running value's listSecrets failed) - the whole PUT would take the layer off (v4 point 12). The step ends NOT DONE here.
# 1.2.41 review R2-L2 (lane l42c): an installer run stops here too, so the text names it
if ($tl.Stop) { throw "NOT DONE: $($tl.Line) (an installer run stops at this step: run the installer again then)" }
Retry409 { Invoke-SitRest -Method PUT -Uri "$arm$appPath`?api-version=2025-01-01" -Body $body -Auth $auth } | Out-Null
for ($i = 0; $i -lt 60; $i++) { $s = (Invoke-SitRest -Uri "$arm$appPath`?api-version=2025-01-01" -Auth $auth).properties.provisioningState; if ($s -eq 'Succeeded') { break }; if ($s -eq 'Failed') { throw 'ca-sit-web provisioning failed' }; Start-Sleep 5 }
Write-SitLog "ca-sit-web running image $Tag" OK
# the image record (1.2.31 review M1): the image the app READS BACK, with the base it was built on - the FROM pin of this run's
# build context (web/Dockerfile); -SkipBuild = an image built earlier, its base not known here (the heartbeat leaves it out)
try {
    $webRb = "$((Invoke-SitRest -Uri "$arm$appPath`?api-version=2025-01-01" -Auth $auth).properties.template.containers[0].image)"
    if ($webRb -ne $image) { Write-SitLog "image record: ca-sit-web reads back '$webRb', not $image - not recorded" WARN }
    else {
        $webBase = if ($SkipBuild) { '' } else { Get-SitDockerfileBase (Get-Content -LiteralPath (Join-Path $repo 'web\Dockerfile') -Raw) }
        $null = Update-SitImageRecordBlob -Account $base.storageAccount -Auth $auth -Records @(New-SitImageRecord -Repo 'sit-web' -Tag $Tag -Base $webBase -Components @('ca-sit-web') -By 'Deploy-SitWeb')
        Write-SitLog "image record: ca-sit-web runs sit-web:$Tag on $(if ($webBase) { $webBase } else { 'a base not known to this deploy (-SkipBuild)' })" OK
    }
} catch { Write-SitLog "image record NOT written ($(("$($_.Exception.Message)" -split "`n")[0])) - the heartbeat may report an earlier image for ca-sit-web; re-run the deploy" ERROR }

# ---- 3b. the updater's ONE right on this app (framework WEBAPP-ALWAYSON-APPLY-1 §12.4e; owner 2026-12-04, decision
# 371a80f9): exactly the rights file's '<ca>/ca-sit-web' rights of role 'updater' (Container Apps Contributor), so the
# updater applies the portal's availability choice within ~15 min. Deploy-ScheduleITBase grants the same assignment (the
# same name) on every run; it is made here too because a first install creates this app AFTER the base. Read back.
$upd = $base.identities.'id-sit-updater'
if (-not $upd -or "$($upd.principalId)" -notmatch '^[0-9a-fA-F-]{36}$') { throw "id-sit-updater missing in $($inst.FactsLabel) - run Deploy-ScheduleITBase.ps1 first" }
foreach ($rn in @(Get-SitAppScopedRights -Rights (Get-Content (Join-Path $repo 'deploy\sit-identity-rights.json') -Raw | ConvertFrom-Json) -Role 'updater' -App 'ca-sit-web')) {
    $rdq = [uri]::EscapeDataString("roleName eq '$rn'")
    $rd = @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$rdq" -Auth $auth).value)
    if ($rd.Count -ne 1) { throw "built-in role '$rn' not found" }
    $sc = $appPath   # this app ALONE - never the resource group
    $an = Get-SitRoleAssignmentName -Scope $sc -PrincipalId $upd.principalId -Role $rn
    try { Invoke-SitRest -Method PUT -Uri "$arm$sc/providers/Microsoft.Authorization/roleAssignments/$an`?api-version=2022-04-01" -Auth $auth -Body @{ properties = @{ roleDefinitionId = $rd[0].id; principalId = $upd.principalId; principalType = 'ServicePrincipal' } } | Out-Null }
    catch { if ("$_" -notmatch 'RoleAssignmentExists') { throw } }
    if (-not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $sc -PrincipalId $upd.principalId -RoleDefinitionId $rd[0].id -RoleName $rn -Auth $auth | Out-Null }
    Write-SitLog "id-sit-updater: $rn on ca-sit-web (read back) - it applies the portal's availability choice" OK
}

# ---- 4. built-in sign-in -------------------------------------------------------------------------------------------
$authBody = @{ properties = @{
    platform = @{ enabled = $true }
    globalValidation = @{ unauthenticatedClientAction = 'RedirectToLoginPage'; redirectToProvider = 'azureactivedirectory' }
    identityProviders = @{ azureActiveDirectory = @{ enabled = $true
        registration = @{ clientId = $appId; clientSecretSettingName = $ficSecret; openIdIssuer = "https://login.microsoftonline.com/$tid/v2.0" }
        validation = @{ allowedAudiences = @($audPlan.Audiences) }   # SECURITY-BASELINE-1 v2 point 2: api://<client id> only (v2 tokens: + the bare id)
        login = @{ loginParameters = @("scope=openid profile email offline_access api://$appId/$scopeValue", 'prompt=select_account') } } }
    login = @{ cookieExpiration = @{ convention = 'FixedTime'; timeToExpiration = '08:00:00' }
        tokenStore = @{ enabled = $true; azureBlobStorage = @{ blobContainerUri = "https://$($base.storageAccount).blob.core.windows.net/sit-signin-sessions"; managedIdentityResourceId = $web.id } } }
} }
Retry409 { Invoke-SitRest -Method PUT -Uri "$arm$appPath/authConfigs/current?api-version=2024-10-02-preview" -Body $authBody -Auth $auth } | Out-Null
$back = Invoke-SitRest -Uri "$arm$appPath/authConfigs/current?api-version=2024-10-02-preview" -Auth $auth
if (-not $back.properties.platform.enabled) { throw 'built-in sign-in is not on after the write' }
# the allowed audiences as read back - judged AFTER the revision wait below (a sign-in write is always followed by it)
$audLeft = @(Get-SitWebAudienceDrift -AuthConfig $back -Audiences $audPlan.Audiences)
Write-SitLog 'built-in sign-in on (Entra, secretless via id-sit-web, token store via the managed identity)' OK
# WEBAPP-ONDEMAND-1 point 7 (a lesson from another product): a sign-in write while the revision starts can leave it never pulling.
# Every run (also a re-run that changed nothing) waits until the latest revision's REPLICAS all run; a revision scaled to
# zero (on demand) is ready. Stuck twice = one restart, then "run the install again".
$wr = Wait-SitWebRevision -Read {
    $a = Invoke-SitRest -Uri "$arm$appPath`?api-version=2025-01-01" -Auth $auth
    $rn = "$($a.properties.latestRevisionName)"
    $rev = if ($rn) { try { Invoke-SitRest -Uri "$arm$appPath/revisions/$rn`?api-version=2024-03-01" -Auth $auth } catch { $null } }
    $ok = $true; $reps = @(if ($rn) { try { @((Invoke-SitRest -Uri "$arm$appPath/revisions/$rn/replicas?api-version=2024-03-01" -Auth $auth).value) } catch { $ok = $false } })
    @{ Revision = $rev; Replicas = $reps; ReplicasRead = $ok; MinReplicas = [int]$a.properties.template.scale.minReplicas }
} -Restart {
    $rn = "$((Invoke-SitRest -Uri "$arm$appPath`?api-version=2025-01-01" -Auth $auth).properties.latestRevisionName)"
    Invoke-SitRest -Method POST -Uri "$arm$appPath/revisions/$rn/restart?api-version=2024-03-01" -Auth $auth | Out-Null
}
Write-SitLog "web app revision: $($wr.reason)" OK
# SECURITY-BASELINE-1 v2 point 2 (lane l44b): the allowed audiences read back after the sign-in write (checked here, after the wait)
if ($audLeft.Count -and -not (Test-SitDryRun)) { throw "the sign-in's allowed audiences read back differ: $($audLeft -join '; ')" }
Write-SitLog "sign-in allowed audiences read back: $($audPlan.Audiences -join ', ')" OK

# ---- 5. role store ------------------------------------------------------------------------------------------------
# a customer admin's browser install: the same temporary SQL firewall rule as Deploy-SitSql, for this one write (install review H3)
$fwRule = $null; $sqlSrvName = (("$env:SIT_SQL" -split '/', 2)[0] -split '\.', 2)[0]
try {
if ($ia.Kind -eq 'browser' -and (Test-SitSqlStore)) {   # inside the try: whatever fails, the rule is removed (security review L-A)
    $fwRule = Open-SitInstallerSqlFirewall -Auth $auth -ServerId "$rgId/providers/Microsoft.Sql/servers/$sqlSrvName" -Probe { Invoke-SitSql -Query 'SELECT 1 AS one' -Auth $auth | Out-Null }
}
foreach ($a in $SuperAdmins) {
    # SQL: the deploy SPN was the setup admin; since the Support app is admin it cannot write -> a warning, not a failure
    # 1.2.24: the role store is keyed by the Entra object id; the deploy only knows an address, so it writes a PENDING row
    # (keyed by the object id at that person's first sign-in) - and none for a person who is keyed already
    try {
        $keyed = @(Get-SitTableEntity -Account $base.storageAccount -Table roles -Filter "PartitionKey eq 'oid'" -Auth $(if (Test-SitSqlStore) { $auth } else { @{ Kind = 'Auto' } }) | Where-Object { "$($_.Upn)" -eq $a.ToLowerInvariant() })
        if ($keyed.Count) { Write-SitLog "SuperAdmin $a is in the role store already (keyed by the object id)" OK; continue }
    } catch { Write-SitLog "the role store could not be read for $a - writing the pending row: $_" WARN }
    try { Set-SitTableEntity -Account $base.storageAccount -Table roles -Entity @{ PartitionKey = 'user'; RowKey = $a.ToLowerInvariant(); Role = 'SuperAdmin'; By = 'deploy'; AtUtc = [datetime]::UtcNow } -Auth $(if (Test-SitSqlStore) { $auth } else { @{ Kind = 'Auto' } }) }
    catch { Write-SitLog "SuperAdmin $a not seeded: the deploy identity cannot write the role store (SQL admin = the Invardia Support app) - add SuperAdmins in the portal (Users)" WARN }
}
} finally { if ($fwRule) { Close-SitInstallerSqlFirewall -Auth $auth -ServerId "$rgId/providers/Microsoft.Sql/servers/$sqlSrvName" -Name $fwRule } }
Write-SitLog "SuperAdmin: $($SuperAdmins -join ', ')" OK

# unauthenticated probe: must be answered by Microsoft's layer, never by our code
# WEBAPP-ONDEMAND-1 point 6: an on-demand app starts on this call - at least 90 s for it, plus one retry
$r = Invoke-SitColdStartCall -Call { param($sec) Invoke-WebRequest -Uri "$url/api/me" -MaximumRedirection 0 -SkipHttpErrorCheck -TimeoutSec $sec -ErrorAction SilentlyContinue } -Accept { param($x) [int]$x.StatusCode -in 302, 401 }
Write-SitLog "unauthenticated GET /api/me -> HTTP $([int]$r.StatusCode) (expected 302/401 from the platform)" $(if ([int]$r.StatusCode -in 302, 401) { 'OK' } else { 'ERROR' })
# ---- 6. nothing old answers (framework SEC-PATCH-PIPELINE-1 point 6, owner 2026-11-26) ------------------------------
# Single revision mode, exactly 1 active revision at 100 %, and no older revision's own hostname answers. Single mode
# deactivates the previous revision a little after the new one is ready, so this waits up to 5 min before it fails.
$domain = ([uri]$url).Host -replace '^ca-sit-web\.', ''
for ($i = 0; ; $i++) {
    $a = Invoke-SitRest -Uri "$arm$appPath`?api-version=2025-01-01" -Auth $auth
    $revs = @((Invoke-SitRest -Uri "$arm$appPath/revisions?api-version=2024-03-01" -Auth $auth).value)
    $active = @($revs | Where-Object { $_.properties.active })
    $ok = $a.properties.configuration.activeRevisionsMode -eq 'Single' -and $active.Count -eq 1 -and $active[0].properties.trafficWeight -eq 100 -and $active[0].name -eq $a.properties.latestReadyRevisionName
    if ($ok -or $i -ge 30) { break }
    Start-Sleep 10
}
if (-not $ok) { throw "after the swap: mode $($a.properties.configuration.activeRevisionsMode), $($active.Count) active revision(s) ($(($active | ForEach-Object { "$($_.name) $($_.properties.trafficWeight) %" }) -join ', ')) - expected Single with 1 at 100 %" }
$old = @($revs | Where-Object { -not $_.properties.active } | Sort-Object { $_.properties.createdTime } -Descending | Select-Object -First 3)
$hc = [System.Net.Http.HttpClient]::new([System.Net.Http.HttpClientHandler]@{ AllowAutoRedirect = $false }); $hc.Timeout = [timespan]::FromSeconds(20)
foreach ($o in $old) {
    # 404 from the platform = gone; no connection = gone; anything else (200, 302 to sign-in, ...) = it still answers
    $code = try { [int]$hc.GetAsync("https://$($o.name).$domain/").GetAwaiter().GetResult().StatusCode } catch { 0 }
    if ($code -ne 404 -and $code -ne 0) { throw "old revision $($o.name) still answers at https://$($o.name).$domain/ (HTTP $code)" }
}
$hc.Dispose()
Write-SitLog "after the swap: Single, 1 active revision $($active[0].name) at 100 %; $($old.Count) older revision hostname(s) do not answer" OK
# ---- 7. IMAGE-PRUNE (1.2.33; owner FINAL 2026-11-16 "we agreed NOT to keep 1 previous, only the current"): sit-web keeps what
# runs + the image just built, with their referrers; read back. Only after the swap is proven above (the old revision is gone).
# deploy/SitImagePrune.ps1: no new right (an ACR run deletes; pull reads through RAW-TOKEN-1's one registry token exchange)
if (-not $SkipBuild) {
    . (Join-Path $PSScriptRoot 'SitImagePrune.ps1')
    $pruned = @(Invoke-SitDeployImagePrune -Registry "$($base.registry)" -AcrId $acrId -RgId $rgId -Facts $base -Auth $auth -New ([ordered]@{ 'sit-web' = $Tag }))
    # IMAGEPRUNE-FRESH (1.2.48): the clean-up recorded for the heartbeat (imagePrune of THIS version)
    Save-SitDeployPruneState -Results $pruned -Account "$($base.storageAccount)" -Auth $auth -Repo $repo
}

$out = $inst.WebFile   # the install's own portal facts
@{ url = $url; appId = $appId; appObjectId = $app.id; servicePrincipalId = $sp.id; image = $image; webAppAlwaysOn = [bool]$wao.Value; minReplicas = $minReplicas
   appOwnerUpdater = $(if ($webOwner) { [bool]$webOwner.UpdaterOwner }); supportAppOwnerRemoved = $(if ($webOwner) { $webOwner.SupportRemoved }); supportSpOwnerRemoved = $(if ($webOwner -and $webOwner.PSObject.Properties['SpSupportRemoved']) { $webOwner.SpSupportRemoved }); ownerAction = $(if ($webOwner) { $webOwner.Action }) } | ConvertTo-Json | Set-Content $out -Encoding utf8
Write-SitLog "PORTAL: $url" OK
