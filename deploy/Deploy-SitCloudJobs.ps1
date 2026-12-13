#Requires -Version 7.2
<#
  Deploy-SitCloudJobs.ps1 -- builds the sit-jobs image IN AZURE (ACR quick build; nothing is built on the deploy host) and
  converges one Container Apps job per cloud job in the job list (config/jobs.json), each with ITS OWN user-assigned
  identity (id-sit-<role>) for both the image pull and its work. ARM REST only.

  Schedules: Container Apps cron runs in UTC. The local wall-clock time of the job list is converted with today's
  Europe/Copenhagen offset; re-run this script after a DST change (last Sunday of March / October) - the watcher flags it.
  A job's 'enabled' flag maps to: enabled = cron trigger; disabled = Manual trigger (still startable on demand).
  -Install (deploy\SitInstall.ps1): internal (default) as before; a customer install reads its own facts, signs in through
  the Invardia Support app, and never gets the vendor-only jobs (caj-sit-watch-apis, caj-sit-events).
#>
[CmdletBinding()]
param(
    [switch]$SkipBuild, [string]$Tag,
    [string]$AlertFrom,                       # the M365 shared mailbox the watcher sends from (owner 2026-11-19)
    [string[]]$AlertTo,                       # default (internal install only): the owner; a customer install names its own
    [string]$MailScopeProbe,                  # ONE mailbox of the tenant OUTSIDE the watcher's Exchange scope: the scope self-check tries to send as it (1.2.19, security round 2 N-M1); kept in the facts
    [switch]$NoSetupReport,                  # 1.2.32: switch Invardia's Kind 'setup' report OFF (SIT_SETUP_REPORT=off); default ON, like the heartbeat (§8.7)
    [switch]$SetupReport,                    # switch the setup report back ON after an earlier -NoSetupReport (a deploy keeps a live 'off' otherwise; review round 1 A4)
    [string]$UplinkKeyVaultUrl,               # versionless secret URI of the install key; default: kv-sit-<t>/invardia-install-key (the install's facts)
    [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal',
    [string]$Reason = 'ScheduleIT install: converge the cloud jobs',
    [switch]$PatchJobFollows                  # RERUN-PATCH-SCOPE (1.2.45): support\Install-ScheduleIT.ps1 deploys caj-sit-imagepatch right after this step (customer install only; see the scope check at the end)
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\ScheduleIT\ScheduleIT.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
$base = Read-SitInstallFacts $inst
$toGiven = $PSBoundParameters.ContainsKey('AlertTo')
if (-not $toGiven -and $inst.Kind -eq 'internal') { $AlertTo = @((Get-SitInternalValues).AlertTo); $toGiven = $true }
$arm = 'https://management.azure.com'
$rgId = "/subscriptions/$($base.subscriptionId)/resourceGroups/$($base.resourceGroup)"
$acrName = $base.registry.Split('.')[0]
$acrId = "$rgId/providers/Microsoft.ContainerRegistry/registries/$acrName"
$script:SitScopeRemoved = @()   # the container jobs this run deleted and read back as gone (B-L4: the scope check never counts them)
# 1.2.45 review A-L2 (lane l47b): -PatchJobFollows is the INSTALLER's promise that Deploy-SitImagePatchJob runs right after this
# step; given by hand nothing follows, so the deferred scope findings would stay - said loudly, with the step to run
$byHandFollows = $PatchJobFollows -and -not (Test-SitCalledByInstaller)
if ($byHandFollows) { Write-SitLog "-PatchJobFollows was given outside the installer (support\Install-ScheduleIT.ps1): this run defers the image patch job's env findings to a step that will NOT run by itself - run deploy\Deploy-SitImagePatchJob.ps1 -Install $($inst.Name) right after it$(if ($inst.Kind -eq 'internal') { ' (the internal install ignores the switch: its scope check stays a hard stop)' })" WARN }

$deployAuth = Get-SitInstallAuth -Profile $inst -Reason $Reason
$auth = $deployAuth.Auth
# the watcher's mail (install review HIGH): only an explicit -AlertFrom / -AlertTo / -MailScopeProbe changes it; a run
# without them keeps what the LIVE watcher sends with (else the facts) - a re-run never silently stops the alert mail, and
# never clears the mail check mailbox (1.2.20, review E/F low: the internal install keeps no facts of its own)
$liveFrom = ''; $liveTo = ''; $liveProbe = ''; $liveSetup = ''
# 1.2.32 review round 1 (A4): the same read carries the install's setup report choice (SIT_SETUP_REPORT) forward
if (-not $PSBoundParameters.ContainsKey('AlertFrom') -or -not $toGiven -or -not $PSBoundParameters.ContainsKey('MailScopeProbe') -or -not ($SetupReport -or $NoSetupReport)) {
    try {
        $lj = Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs/caj-sit-watcher?api-version=2025-01-01" -Auth $auth
        $le = @(@($lj.properties.template.containers)[0].env)
        $liveFrom = "$(@($le | Where-Object name -eq 'SIT_ALERT_FROM')[0].value)"; $liveTo = "$(@($le | Where-Object name -eq 'SIT_ALERT_TO')[0].value)"
        $liveProbe = "$(@($le | Where-Object name -eq 'SIT_MAIL_PROBE')[0].value)"
        $liveSetup = "$(@($le | Where-Object name -eq 'SIT_SETUP_REPORT')[0].value)"
    } catch { if ("$_" -notmatch 'HTTP 404|ResourceNotFound') { throw "the live watcher's settings could not be read - name -AlertFrom, -AlertTo and -MailScopeProbe (and -SetupReport or -NoSetupReport), or run again: $(("$_" -split "`n")[0])" } }
}
$am = Resolve-SitAlertMail -From $AlertFrom -FromGiven $PSBoundParameters.ContainsKey('AlertFrom') -To $AlertTo -ToGiven $toGiven -LiveFrom $liveFrom -LiveTo $liveTo `
    -FactsFrom "$(Get-SitInstallFactValue -Facts $base -Key 'alertFrom')" -FactsTo "$(Get-SitInstallFactValue -Facts $base -Key 'alertTo')"
$AlertFrom = $am.From; $AlertTo = @($am.To)
# the scope self-check's fixed probe mailbox (1.2.19): the parameter, else the LIVE watcher's, else the facts (as the
# sender and the recipients above); never a sender or a recipient
$MailScopeProbe = Resolve-SitMailScopeProbe -Probe $MailScopeProbe -ProbeGiven $PSBoundParameters.ContainsKey('MailScopeProbe') -LiveProbe $liveProbe -FactsProbe "$(Get-SitInstallFactValue -Facts $base -Key 'mailScopeProbe')"
if ($MailScopeProbe -and ($MailScopeProbe -ieq $AlertFrom -or @($AlertTo) -contains $MailScopeProbe)) { throw "-MailScopeProbe must be a mailbox that is neither the sender nor a recipient (it must be OUTSIDE ScheduleIT's Exchange scope)" }
if (-not $MailScopeProbe -and $AlertFrom) { Write-SitLog 'no -MailScopeProbe: the scope self-check cannot prove the mail right is limited (not-verified), and a sender change in the portal is refused until it can' WARN }
if ($AlertFrom -and -not $AlertTo.Count) { throw "install '$($inst.Name)': the watcher sends from $AlertFrom but has no recipient - name who gets the watcher's mails (-AlertTo)" }
Write-SitLog "watcher mail: $(if ($AlertFrom) { "from $AlertFrom to $($AlertTo -join ', ') ($($am.Source))" } else { 'not configured (no sender mailbox)' })" OK
if ($PSBoundParameters.ContainsKey('AlertFrom') -or $toGiven) { Write-SitLog 'once the portal has Alerts settings (Settings > Alert mail), they win over -AlertFrom / -AlertTo: change the sender and recipients there; until a portal sender is verified, alerts go from this install sender' WARN }
if ($inst.Kind -ne 'internal') {
    $base | Add-Member -NotePropertyName alertFrom -NotePropertyValue $AlertFrom -Force
    $base | Add-Member -NotePropertyName alertTo -NotePropertyValue ($AlertTo -join ',') -Force
    if ($MailScopeProbe) { $base | Add-Member -NotePropertyName mailScopeProbe -NotePropertyValue $MailScopeProbe -Force }
    Save-SitInstallFacts -Profile $inst -Facts $base
}
# the rights file as THIS install uses it (a customer: without the vendor-only roles and jobs)
$rightsDoc = Get-SitInstallRights -Profile $inst -Rights (Get-Content (Join-Path $repo 'deploy\sit-identity-rights.json') -Raw | ConvertFrom-Json) -SupportQuery (Test-SitSupportQueryOn $base)
# INTERNAL-CONFIG-STORE (1.2.48; the 1.2.47 ring 0 deploy from a worktree whose config had no `store` dropped SIT_SQL from every
# job): what the RUNNING jobs carry - the data store (SIT_SQL) and the mail-send runner's mailbox - is read ONCE before anything
# is deployed. A config without `store` keeps the running SQL store or is REFUSED (Resolve-SitDeployStore); a config without
# pkgMailbox keeps the running runner's (Resolve-SitDeployPkgMailbox); each job's PUT below is stopped when it would drop SIT_SQL
$liveJobs = @()
try { $liveJobs = @(@((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs?api-version=2025-01-01" -Auth $auth).value) | Where-Object { $_ -and "$($_.name)" -like 'caj-sit-*' }) }
catch { Write-SitLog "the running jobs could not be listed ($(("$_" -split "`n")[0])) - each job's own read below still stops a PUT that would drop its SIT_SQL" WARN }
$storeSwitch = "$env:SIT_STORE_SWITCH" -eq '1'   # tools\Switch-SitStore.ps1's own redeploy: the one way the store may change
$storeRes = Resolve-SitDeployStore -Facts $base -Label $inst.FactsLabel -LiveSql @($liveJobs | ForEach-Object { Get-SitLiveEnvValue -Resource $_ -Name 'SIT_SQL' }) -StoreSwitch:$storeSwitch
Write-SitLog $storeRes.Line $(if ($storeRes.Source -eq 'live') { 'WARN' } else { 'OK' })
$mbRes = Resolve-SitDeployPkgMailbox -Facts $base -Live (Get-SitLiveEnvValue -Resource @($liveJobs | Where-Object { "$($_.name)" -eq 'caj-sit-pkg-mail-send' })[0] -Name 'SIT_PKG_MAILBOX') -Label $inst.FactsLabel
if ($mbRes.Source -eq 'live') { $base | Add-Member -NotePropertyName pkgMailbox -NotePropertyValue $mbRes.Mailbox -Force; Write-SitLog $mbRes.Line WARN }

# ---- the cloud jobs: job id -> container job, identity, script ------------------------------------------------
$cloud = @{
    'entra-dismiss-riskyuser-niels' = @{ identity = 'id-sit-dismiss-riskyuser'; script = 'entra/Invoke-DismissRiskyUser.ps1'; args = '' }
    'intune-check-connectors'       = @{ identity = 'id-sit-intune-check'; script = 'intune/Test-IntuneConnectors.ps1'; args = '' }
}
# the settings a cloud SCRIPT needs, whatever the job's id (review 2026-11-29): the weekly API retirement watch
# (RECURRING-VALUE-1, owner yes 2026-11-29) uses Invardia's shared AI, keyless (AOAI-CHAT-1)
$scriptEnv = @{}
if ($inst.Kind -eq 'internal') {
    # the vendor's own backend jobs (deploy\internal\SitInternalInstall.ps1; security review L-C, M-A): the API watch's AI
    # and the users the risky-user job looks after
    $ivj = Get-SitInternalValues
    $scriptEnv['sit/Invoke-SitWatchApis.ps1'] = @(@{ name = 'SIT_AOAI_ENDPOINT'; value = "$($ivj.AoaiEndpoint)" }, @{ name = 'SIT_AOAI_DEPLOYMENT'; value = 'chat' }
        @{ name = 'SIT_AOAI_API_VERSION'; value = '2024-10-21' })
    $scriptEnv['entra/Invoke-DismissRiskyUser.ps1'] = @(@{ name = 'SIT_RISKY_UPNS'; value = (@($ivj.RiskyUsers) -join ',') })
}
# the updater pulls Invardia's signed releases with the install key + licence from the install's own vault (SIT-PRO-CHANNEL)
# ... and its OWN ring (framework UPDATE-1.7), from the resource-group tag 'ring' (the install's facts 'ring')
if (-not ($base.PSObject.Properties['ring'] -and "$($base.ring)" -match '^[0-3]$')) { throw "$($inst.FactsLabel) names no ring (0-3) - run deploy/Deploy-ScheduleITBase.ps1" }
if ($base.PSObject.Properties['keyVault'] -and $base.keyVault) { $scriptEnv['sit/Invoke-SitUpdater.ps1'] = @(@{ name = 'SIT_KEYVAULT'; value = "$($base.keyVault)" }, @{ name = 'SIT_RING'; value = "$($base.ring)" }) }
$scriptEnv['sit/Invoke-SitWatcher.ps1'] = @(@{ name = 'SIT_RING'; value = "$($base.ring)" })   # the heartbeat's ring until the updater has written releases/ring-state.json (RING-AUTHORITY-1)
# a customer install (SIT-CUSTOMER-INSTALL-1): its channel (pro = the licence knock + install-key claim, then the Pro
# channel; community = the public channel), its lasting install id (the watcher's) and version for the knock
if ($inst.Kind -ne 'internal' -and $scriptEnv.Contains('sit/Invoke-SitUpdater.ps1')) {
    $scriptEnv['sit/Invoke-SitUpdater.ps1'] += @(@{ name = 'SIT_CHANNEL'; value = "$($inst.Channel)" }
        @{ name = 'SIT_INSTALL_ID'; value = ([guid][Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("scheduleit|$($base.installId)"))).ToString() }
        @{ name = 'SIT_PRODUCT_VERSION'; value = (Get-Content (Join-Path $repo 'VERSION') -TotalCount 1).Trim() })
}
# EDITIONS-1 / UPDATE-1.1: a Community install (no install key) takes Invardia's signed Community channel, anonymously - by
# default its API (owner 2026-12-01). The install's facts 'communityChannel' (https only) is an OPTIONAL override,
# e.g. the mirror's channel.json on the public ScheduleIT repo's update-channel branch
if ($scriptEnv.Contains('sit/Invoke-SitUpdater.ps1') -and $base.PSObject.Properties['communityChannel'] -and "$($base.communityChannel)" -match '^https://[^\s''"]+$') {
    $scriptEnv['sit/Invoke-SitUpdater.ps1'] += @(@{ name = 'SIT_COMMUNITY_CHANNEL'; value = "$($base.communityChannel)" })
}

# ---- the released job code must exist first: the image holds no job script (owner 2026-11-29), so every cloud job -
# the watcher included - fails without it (review 2026-11-29: a fresh install would fail silently) ---------------
. (Join-Path $PSScriptRoot 'Get-SitReleaseVersion.ps1')
$relVer = (Get-SitReleaseVersion -Repo $repo).Version
$cl = Get-SitBlob -Account $base.storageAccount -Container releases -Name 'cloud-latest.json' -Auth $auth
# the runner in THIS image takes ONLY an Invardia-signed release (1.2.3, SIT-PRO-CHANNEL): deploy it only when the live
# pointer is signed, verifies with the key pinned in this repo, and is not older than VERSION - otherwise every cloud job,
# the updater that would fix it included, stops (review 2026-11-29). The order: Publish-SitCloudCode (the one-time
# bootstrap of the pull code) -> the licence + key in kv-sit-<t> -> Publish-SitRelease (ring 0) -> the updater's first
# signed pull (or deploy/Invoke-SitProPullNow.ps1) -> THEN this deploy.
# The way out depends on the install's channel (its install profile, as SIT_CHANNEL above): Publish-SitRelease and
# Invoke-SitProPullNow are the vendor's Pro / internal tools; a Community install gets its release from its own updater
# (COMMUNITY-POINTER-KIND follow-up 1, 1.2.32 - message text only)
$fix = if ("$($inst.Channel)" -eq 'community') {
    'wait for the update job to apply the Community release (it checks every 15 minutes), then run the installer again'
} else {
    'publish with deploy/Publish-SitRelease.ps1 (ring 0), let the updater apply it (or run deploy/Invoke-SitProPullNow.ps1), then deploy'
}
if (-not $cl) { throw "no released job code (releases/cloud-latest.json) - $fix" }
$clp = $cl.Content | ConvertFrom-Json
if (-not $clp.PSObject.Properties['signed']) { throw "the live job code $($clp.version) is not Invardia-signed, and this image's runner takes only a signed release - $fix" }
# a release of EITHER channel (Test-SitReleasePointer: 'code' or 'community'): a Community install's pointer carries the
# Community channel's signed manifest (l32d, 2026-12-08: the Community 1.2.31 install stopped here on kind 'code' only)
$clm = try { Test-SitReleasePointer -Pointer $clp -Name 'cloud-latest.json' } catch { throw "$($_.Exception.Message) - $fix" }
if ((Compare-SitVersion "$($clm.version)" $relVer) -lt 0) { throw "the signed job code is $($clm.version), older than VERSION $relVer - $fix" }
Write-SitLog "released job code $($clm.version) is Invardia-signed (sequence $($clm.sequence)) - deploying the runner" OK

# ---- build in ACR ---------------------------------------------------------------------------------------------
# a verified release package has no git: its tag is the release's commit
if (-not $Tag -and (Get-SitPackageInfo -Repo $repo)) { $Tag = "$((Get-SitPackageInfo -Repo $repo).commit)" }
if (-not $Tag) { $Tag = (git -C $repo rev-parse --short HEAD 2>$null) ?? (Get-Date).ToString('yyyyMMddHHmm'); if (git -C $repo status --porcelain 2>$null) { $Tag = (Get-Date).ToString('yyyyMMddHHmm') + '-dirty' } }
$image = "$($base.registry)/sit-jobs:$Tag"
$pkgImage = "$($base.registry)/sit-pkgrun:$Tag"   # script-package jobs only (part 3): starts as root to run the package as uid 65534
function Wait-AcrRun([string]$RunId, [string]$What) {
    do {
        Start-Sleep 10
        $st = (Invoke-SitRest -Uri "$arm$acrId/runs/$RunId`?api-version=2019-06-01-preview" -Auth $auth).properties.status
    } while ($st -in 'Queued', 'Started', 'Running')
    $log = Invoke-SitRest -Method POST -Uri "$arm$acrId/runs/$RunId/listLogSasUrl?api-version=2019-06-01-preview" -Auth $auth
    $text = (Invoke-WebRequest -Uri $log.logLink).Content
    if ($st -ne 'Succeeded') { throw "$What $st`n$(($text -split "`n") | Select-Object -Last 40)" }
    $text
}
if (-not $SkipBuild) {
    # this run's OWN build folder (1.2.29: two installs of one release never share %TEMP%\sit-build-<commit>), removed at the end
    $ctx = New-SitTempPath -Prefix "sit-build-$Tag"; $tgz = "$ctx.tar.gz"
    try {
    New-Item -ItemType Directory -Path "$ctx\src", "$ctx\cloud" -Force | Out-Null
    Copy-Item (Join-Path $repo 'src\ScheduleIT.Common'), (Join-Path $repo 'src\ScheduleIT') "$ctx\src\" -Recurse
    Copy-Item (Join-Path $repo 'cloud\runner'), (Join-Path $repo 'cloud\jobs') "$ctx\cloud\" -Recurse
    Copy-Item (Join-Path $repo 'cloud\Dockerfile') "$ctx\Dockerfile"
    Copy-Item (Join-Path $repo 'cloud\Dockerfile.pkgrun') "$ctx\Dockerfile.pkgrun"
    New-Item -ItemType Directory -Force "$ctx\deploy" | Out-Null; Copy-Item (Join-Path $repo 'deploy\sit-identity-rights.json') "$ctx\deploy\"
    # Dockerfile.pkgrun COPYs VERSION (1.2.25: the package runner records the version it runs) - every COPY source must be here
    Copy-Item (Join-Path $repo 'VERSION') "$ctx\VERSION"
    & tar.exe -czf $tgz -C $ctx . ; if ($LASTEXITCODE) { throw 'tar failed' }
    foreach ($b in @(@{ file = 'Dockerfile'; name = "sit-jobs:$Tag"; image = $image }, @{ file = 'Dockerfile.pkgrun'; name = "sit-pkgrun:$Tag"; image = $pkgImage })) {
        # one upload per build: ACR consumes an uploaded source (live 2026-11-27: the second build got SourceLocationNotFound)
        $up = Invoke-SitRest -Method POST -Uri "$arm$acrId/listBuildSourceUploadUrl?api-version=2019-06-01-preview" -Auth $auth
        Invoke-WebRequest -Method PUT -Uri $up.uploadUrl -InFile $tgz -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
        $run = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $auth -Body @{
            type = 'DockerBuildRequest'; sourceLocation = $up.relativePath; dockerFilePath = $b.file
            imageNames = @($b.name); isPushEnabled = $true; platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 1800
        }
        Write-SitLog "ACR build $($run.properties.runId) started for $($b.image)"
        $null = Wait-AcrRun $run.properties.runId "ACR build of $($b.image)"
        Write-SitLog "image built: $($b.image)" OK
    }
    } finally { Remove-Item -LiteralPath $ctx, $tgz -Recurse -Force -ErrorAction SilentlyContinue }
}
# the isolation proof (owner 2026-11-27): the sit-pkgrun image runs its self-test AS ROOT in an ACR task, with a fake
# identity header; a package must see none of it. Only when a package job is deployed; a failure skips the package jobs
# (with an error), never the system jobs (review A 2026-11-27).
function Test-PkgIsolation {
    try {
        $yaml = "version: v1.1.0`nsteps:`n  - cmd: {{.Run.Registry}}/sit-pkgrun:$Tag -NoProfile -NonInteractive -File /app/runner/Test-SitIsolation.ps1`n    entryPoint: pwsh`n    disableWorkingDirectoryOverride: true`n    timeout: 600`n"
        $iso = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $auth -Body @{ type = 'EncodedTaskRunRequest'; encodedTaskContent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml)); platform = @{ os = 'Linux' }; timeout = 900 }
        $isoLog = Wait-AcrRun $iso.properties.runId "isolation self-test of $pkgImage"
        foreach ($l in @(($isoLog -split "`n") | Where-Object { $_ -match '\s(OK|FAILED)\s*$|RESULT ISOLATION' })) { Write-SitLog "isolation: $($l.Trim())" }
        if ($isoLog -match 'RESULT ISOLATION OK') { Write-SitLog "isolation self-test passed on $pkgImage (ACR run $($iso.properties.runId))" OK; return $true }
        Write-SitLog "isolation self-test of $pkgImage did NOT pass" ERROR; $false
    } catch { Write-SitLog "isolation self-test of $pkgImage could not run: $(($_.Exception.Message -split "`n")[0])" ERROR; $false }
}
# ---- jobs -----------------------------------------------------------------------------------------------------
# a fresh install has no job list yet: no job-list jobs, only the system jobs
$jl = Get-SitBlob -Account $base.storageAccount -Container config -Name jobs.json -Auth $(if ($inst.Kind -eq 'internal') { @{ Kind = 'Auto' } } else { $auth })
$list = if ($jl) { $jl.Content | ConvertFrom-Json -AsHashtable } else { Write-SitLog 'no job list yet (a new install) - the system jobs only' INFO; @{ jobs = @() } }
function ConvertTo-UtcCron([hashtable]$S) { ConvertTo-SitUtcCron $S }   # core module; caj-sit-updater keeps it current (DST)
# The watcher is ScheduleIT's own system job (not in the job list, so it cannot be deactivated by a list edit).
$jobsToDeploy = @($list.jobs | Where-Object runner -eq 'cloud')
# a script-package job that is not fully set up is SKIPPED with an error, never a reason to stop the system jobs' deploy
# (review 2026-11-27): its container job must be caj-sit-pkg-<name>, unique, in the patch scope; its identity must exist
$cajSeen = @{}
# the SHARED Azure runner's container jobs (ADMIN-UX-1 phase 3): caj-sit-pkg-<profile> is never a job-list job's own
$sharedProfiles = @(Get-SitRightsProfiles -Rights $rightsDoc)
$jobsToDeploy = @(foreach ($j in $jobsToDeploy) {
    $why = $null
    if (Test-SitSharedRunnerJob $j) { continue }   # a job on the shared runner has no container job: it runs on caj-sit-pkg-<profile> (below)
    if ($j.containerJob -and $cajSeen.ContainsKey($j.containerJob)) { $why = "container job $($j.containerJob) is also used by $($cajSeen[$j.containerJob])" }
    elseif ($j.containerJob -in @($sharedProfiles.ContainerJob)) { $why = "$($j.containerJob) is the shared Azure runner of a rights profile - never a job's own container job" }
    elseif ($j.containerJob -in 'caj-sit-watcher', 'caj-sit-updater', 'caj-sit-commands', 'caj-sit-support', 'caj-sit-imagepatch', 'caj-sit-events', 'caj-sit-watch-apis') { $why = "$($j.containerJob) is one of ScheduleIT's own system jobs - never a job-list job" }
    elseif ($j.Contains('cloud') -and $j.cloud.profile) {
        if ($j.containerJob -cnotmatch '^caj-sit-pkg-[a-z0-9-]{1,20}$') { $why = "a package job's container job is caj-sit-pkg-<name> (got '$($j.containerJob)')" }
        elseif (-not $base.identities.PSObject.Properties[[string]$j.cloud.identity]) { $why = "identity $($j.cloud.identity) does not exist yet (deploy\Deploy-ScheduleITBase.ps1 creates it from the rights file)" }
    }
    if ($why) { Write-SitLog "$($j.id): NOT deployed - $why" ERROR; continue }
    if ($j.containerJob) { $cajSeen[$j.containerJob] = $j.id }
    $j
})
# caj-sit-imagepatch patches (and its registry clean-up keeps) only the jobs in its rights scope: a cloud job outside it
# would be left on an image the clean-up later deletes (review 2026-11-27). Add it to role 'image-patch' first.
$rightsRoles = @($rightsDoc.roles)
$patchScope = @(($rightsRoles | Where-Object role -eq 'image-patch').rights.azure |
    Where-Object { $_ -match '^Container Apps Jobs Contributor@<caj>/(caj-sit-[a-z0-9-]+)$' } | ForEach-Object { $Matches[1] })
# every install has its own image patch job (1.2.23, Invardia ruling 2026-12-05), so every install keeps its jobs in the
# patch scope - its own scope (the install's rights file); a customer's caj-sit-support is never in it, by the ruling
$noPatchJob = $false
$pkgOutside = @($jobsToDeploy | Where-Object { -not $noPatchJob -and $_.Contains('cloud') -and $_.cloud.profile -and $_.containerJob -notin $patchScope })
foreach ($x in $pkgOutside) { Write-SitLog "$($x.id): NOT deployed - $($x.containerJob) is not in caj-sit-imagepatch's scope (rights file role 'image-patch')" ERROR }
$jobsToDeploy = @($jobsToDeploy | Where-Object { $_ -notin $pkgOutside })
$pkgJobs = @($jobsToDeploy | Where-Object { $_.Contains('cloud') -and $_.cloud.profile })
$pkgSkipped = $false
$pkgIso = $null   # the isolation self-test runs once per deploy, for the per-job package jobs and the shared runners alike
if ($pkgJobs) { $pkgIso = Test-PkgIsolation }
if ($pkgJobs -and -not $pkgIso) {
    $pkgSkipped = $true   # they stay on their current image: the clean-up below then keeps every tag
    foreach ($x in $pkgJobs) { Write-SitLog "$($x.id): NOT deployed - the isolation self-test did not pass" ERROR }
    $jobsToDeploy = @($jobsToDeploy | Where-Object { $_ -notin $pkgJobs })
}
# ---- the SHARED Azure runner (ADMIN-UX-1 phase 3; framework SHARED-AZURE-RUNNER-1 + RIGHTS-PROFILES-1, owner 2026-12-01):
# one Container Apps job per rights profile, caj-sit-pkg-<profile>, identity id-sit-pkg-<profile>, image sit-pkgrun (the
# part-3 isolation), EVENT-triggered by its queue sit-pkg-<profile> (visible messages only). Up to 10 executions at once
# (one per message; one run per job at a time is the runner's own check); each takes one message. Its replica timeout
# covers the longest Azure job (240 min). A profile whose identity or image-patch scope is missing is skipped with an error.
$sharedDeployed = [System.Collections.Generic.List[string]]::new()
$mailSendSkipped = $false   # 1.2.25: the mail-send runner was skipped with an error this run (its flag is then unknown, never '0')
function Get-SitMailSendDeployFlag([bool]$Deployed, [switch]$Skipped, [string]$JobUri, $Auth) {
    # '1' deployed; '' unknown (skipped with an error, or the job could not be read); '0' only on a read-back 404 of the job
    if ($Deployed) { return '1' }
    if ($Skipped) { return '' }
    try { $null = Invoke-SitRest -Uri $JobUri -Auth $Auth; return '' } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { return '0' }; return '' }
}
foreach ($sp in $sharedProfiles) {
    $why = if (-not $base.identities.PSObject.Properties[$sp.Identity]) { "identity $($sp.Identity) does not exist yet (deploy\Deploy-ScheduleITBase.ps1 creates it from the rights file)" }
        elseif (-not $noPatchJob -and $sp.ContainerJob -notin $patchScope) { "$($sp.ContainerJob) is not in caj-sit-imagepatch's scope (rights file role 'image-patch')" }
        # azure-reader reads NAMED resource groups only (review 1.2.16 M2): without them its Reader was never granted
        elseif ($sp.Name -eq 'azure-reader' -and -not @($base.PSObject.Properties['pkgReaderResourceGroups'].Value | Where-Object { $_ }).Count) { 'the base config names no resource groups for it (pkgReaderResourceGroups: run deploy\Deploy-ScheduleITBase.ps1)' }
        # mail-send sends from ONE mailbox the install names: without it the runner could send nothing, and the portal would
        # offer a profile that cannot work (owner 2026-12-03: mail-send waits for his mailbox choice)
        elseif ($sp.Name -eq 'mail-send' -and "$($base.PSObject.Properties['pkgMailbox'].Value)" -notmatch '^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$') { "the base config names no mailbox for it (pkgMailbox in $($inst.FactsLabel))" }
    if (-not $why -and $null -eq $pkgIso) { $pkgIso = Test-PkgIsolation }
    if (-not $why -and -not $pkgIso) { $why = 'the isolation self-test did not pass'; $pkgSkipped = $true }
    if ($why) { Write-SitLog "shared runner $($sp.ContainerJob): NOT deployed - $why" ERROR; if ($sp.Name -eq 'mail-send') { $mailSendSkipped = $true }; continue }
    $sid = "sit-pkg-$($sp.Name)"
    $cloud[$sid] = @{ identity = $sp.Identity; script = 'sit/Invoke-SitPackageRun.ps1'; args = ''
        extraEnv = @(@{ name = 'SIT_PKG_PROFILE'; value = $sp.Name }, @{ name = 'SIT_PKG_QUEUE'; value = $sp.Queue }) }
    # mail-send (ONE-SENDER-1 point 5, Invardia ruling 2026-12-05): its one-mailbox scope is checked DAILY by its own identity
    # (the updater asks once a day; Invoke-SitSharedRunner -> Invoke-SitMailSendScopeProbe): the mailbox it may send as, and
    # the install's probe mailbox outside that scope (the portal's MailScopeProbe setting wins; the updater sends it along)
    if ($sp.Name -eq 'mail-send') { $cloud[$sid].extraEnv += @(@{ name = 'SIT_PKG_MAILBOX'; value = "$($base.pkgMailbox)" }, @{ name = 'SIT_MAIL_PROBE'; value = $MailScopeProbe }) }
    $jobsToDeploy += @{ id = $sid; name = "ScheduleIT shared runner ($($sp.Name))"; group = 'ScheduleIT'; enabled = $true; containerJob = $sp.ContainerJob
        timeoutMinutes = 250; schedule = @{ type = 'event'; queue = $sp.Queue; maxExecutions = 10; poll = 30 }; shared = $sp }
    $sharedDeployed.Add($sp.Name)
}
$outside = @(@($jobsToDeploy.containerJob) + 'caj-sit-updater', 'caj-sit-commands', 'caj-sit-watcher' | Where-Object { $_ -and -not $noPatchJob -and $_ -notin $patchScope -and $_ -notin $script:SitPatchExcludedJobs })
if ($outside) { throw "cloud job(s) $($outside -join ', ') are not in caj-sit-imagepatch's scope (deploy/sit-identity-rights.json role 'image-patch') - add them there first" }
# the watcher runs on EVERY install (Invardia 2026-12-04: a customer install always sends its heartbeat, with Sizing).
# Without -AlertFrom it runs its checks and sends the heartbeat but no mail; its setup report says "alert mail not
# configured" until a sender mailbox is given (run this again with -AlertFrom / -AlertTo).
if (-not $AlertFrom) { Write-SitLog 'watcher deployed WITHOUT alert mail (no -AlertFrom): it sends the heartbeat but no mail' WARN }
    # client id -> identity name, so the watcher's mails name the identity instead of a GUID
    $idMap = ($base.identities.PSObject.Properties | ForEach-Object { "$($_.Value.clientId)=$($_.Name)" }) -join ';'
    $cloud['sit-watcher'] = @{ identity = 'id-sit-watcher'; script = 'sit/Invoke-SitWatcher.ps1'; args = ''; extraEnv = @(
        @{ name = 'SIT_ALERT_FROM'; value = $AlertFrom }, @{ name = 'SIT_ALERT_TO'; value = ($AlertTo -join ',') }, @{ name = 'SIT_MAIL_PROBE'; value = $MailScopeProbe }, @{ name = 'SIT_IDENTITY_NAMES'; value = $idMap }
        # Invardia backend (SCHEDULEIT-BACKEND-1): fixed install GUID derived from our install id, product version, tenant
        @{ name = 'SIT_INSTALL_ID'; value = ([guid][Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("scheduleit|$($base.installId)"))).ToString() }
        @{ name = 'SIT_PRODUCT_VERSION'; value = (Get-Content (Join-Path $repo 'VERSION') -TotalCount 1).Trim() }
        @{ name = 'SIT_TENANT_ID'; value = $base.tenantId }
        # ENV-NAME-MASTER: the install's own name, shown only until Invardia's name is read (releases/environment.json)
        @{ name = 'SIT_ENVIRONMENT_NAME'; value = (Get-SitConfiguredEnvironmentName -Profile $inst) }
        # 1.2.32 (UPLINK-SETUP): the setup report is ON by default (the watcher still sends it only from an identified install);
        # review round 1 (A4): until the portal has its own setting, a deploy keeps a live 'off' unless -SetupReport is given
        @{ name = 'SIT_SETUP_REPORT'; value = (Get-SitSetupReportSetting -Existing $liveSetup -SetupReport:$SetupReport -NoSetupReport:$NoSetupReport) }
        # 1.2.33: the setup report's findings are ON (Invardia stored the catalogue with their ids); the watcher also treats an
        # empty / missing value as on (Test-SitSetupFindingsOn), so 'off' is the only value that stops them
        @{ name = 'SIT_SETUP_FINDINGS'; value = 'on' }
        # setupSteps 'portal-deployed': the watcher checks the portal answers (its address from the container app)
        @{ name = 'SIT_PORTAL_URL'; value = $(try { 'https://' + (Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/containerApps/ca-sit-web?api-version=2025-01-01" -Auth $auth).properties.configuration.ingress.fqdn } catch { '' }) }
        # ENDPOINTS (framework §8.9, 1.2.48): the heartbeat's / setup report's resourceGroup until the updater has read ca-sit-web
        @{ name = 'SIT_RESOURCE_GROUP'; value = "$($base.resourceGroup)" }
        # 1.2.25 (release review: a SECURITY alert closes only on evidence): '1' = this deploy deployed the mail-send runner;
        # '0' ONLY when caj-sit-pkg-mail-send was read back as NOT existing (GET 404); '' (unknown) when the runner was skipped
        # with an error or its existence could not be read - the watcher then keeps an open mailsend-scope alert open
        @{ name = 'SIT_PKG_MAILSEND'; value = $(Get-SitMailSendDeployFlag -Deployed ('mail-send' -in $sharedDeployed) -Skipped:$mailSendSkipped -JobUri "$arm$rgId/providers/Microsoft.App/jobs/caj-sit-pkg-mail-send?api-version=2025-01-01" -Auth $auth) }) }
    $jobsToDeploy += @{ id = 'sit-watcher'; name = 'ScheduleIT watcher'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-watcher'; timeoutMinutes = 4; schedule = @{ type = 'interval'; everyMinutes = 5 } }
# the updater: enrolls / removes servers (grants or revokes their data rights); a system job, every 2 minutes
$cloud['sit-updater'] = @{ identity = 'id-sit-updater'; script = 'sit/Invoke-SitUpdater.ps1'; args = ''
    extraEnv = @(@{ name = 'SIT_STORAGE_ID'; value = "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)" }
        # 1.2.22 (SECURITY-BASELINE-1 P8): the install's identities (client id -> name) and tenant, so the SQL audit the
        # updater keeps leaves out exactly web, the watcher and the package runners, and refuses a host that is any other
        @{ name = 'SIT_IDENTITY_NAMES'; value = $idMap }, @{ name = 'SIT_TENANT_ID'; value = "$($base.tenantId)" }
        # the install's own fixed server (the vendor's install only; a customer's servers are all enrolled through the updater)
        @{ name = 'SIT_HOST_APPID'; value = "$(@($rightsDoc.roles | Where-Object role -eq 'host')[0].appId)" }
        # ONE-SENDER-1 point 5: whether this deploy deployed the mail-send runner, so the updater asks its daily scope check
        # (it holds no right on the runner job to look: separated by design, Invardia 2026-12-05)
        @{ name = 'SIT_PKG_MAILSEND'; value = $(if ('mail-send' -in $sharedDeployed) { '1' } else { '' }) }
        # security review B2 (1.2.22): the ids that always stay fully audited and are never a server - the same list
        # Deploy-SitSql passes to -KeepAudited: this deploy's principal, the SQL server's Entra admin, the Support app
        @{ name = 'SIT_KEEP_AUDITED'; value = (Get-SitKeepAuditedIds -DeployAppId "$($deployAuth.AppId)" -SupportAppId "$($inst.SupportAppId)" -AdminSid $(try { $sn = (("$($base.sqlServer)") -split '\.', 2)[0]; if ($sn) { "$((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.Sql/servers/$sn`?api-version=2023-08-01-preview" -Auth $auth).properties.administrators.sid)" } } catch { '' })) -join ';' }
        # what the SQL deploy found as a customer's own audit target ('' = none): the updater cannot read master's
        # diagnostic settings itself, so it writes nothing while this says there is one
        @{ name = 'SIT_SQL_AUDIT_CUSTOMER_TARGET'; value = "$(Get-SitInstallFactValue -Facts $base -Key 'sqlAuditCustomerTarget')" }
        # 1.2.23 (Invardia ruling 2026-12-05): a customer install's updater wakes ITS image patch job on this queue with the
        # signed image-only release it pulled (the vendor's install is woken by Invardia; '' = no wake from the updater)
        @{ name = 'SIT_IMAGEPATCH_QUEUE'; value = $(if ($inst.Kind -ne 'internal') { 'sit-imagepatch' } else { '' }) }) }
# every 15 min (owner 2026-11-24: "scheduleit should not check every minute. that will be too much"); cloud run-now /
# stop no longer wait for it - caj-sit-commands (below) does them within seconds, the updater is their fallback
# 10 min (1.2.5): a forced update waits at most 2 x 120 s for running cloud jobs to stop, inside this run (review 2026-11-29)
$jobsToDeploy += @{ id = 'sit-updater'; name = 'ScheduleIT updater'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-updater'; timeoutMinutes = 10; schedule = @{ type = 'interval'; everyMinutes = 15 } }
# the commands worker: EVENT-triggered by a wake-up on the storage queue sit-commands (owner/Invardia 2026-11-24, option B')
$cloud['sit-commands'] = @{ identity = 'id-sit-commands'; script = 'sit/Invoke-SitCommands.ps1'; args = ''
    extraEnv = @(@{ name = 'SIT_STORAGE_ID'; value = "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)" }, @{ name = 'SIT_COMMANDS_QUEUE'; value = 'sit-commands' }
        # the vendor's own install only: its package repo delivers ScheduleIT's managed packages (source vendor, the Sit naming)
        @{ name = 'SIT_PACKAGE_INBOX_SOURCE'; value = $(if ($base.PSObject.Properties['packageInboxSource']) { [string]$base.packageInboxSource }) }) }
$jobsToDeploy += @{ id = 'sit-commands'; name = 'ScheduleIT commands'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-commands'; timeoutMinutes = 5; schedule = @{ type = 'event'; queue = 'sit-commands' } }
# the support grant job (SECAUDIT-1a 4b, SUPPORT-ACCESS-1; part D, 1.2.18), customer installs only: EVENT-triggered by ONE
# request on its own queue sit-support, the only queue the Invardia Support app may send to. It opens / closes the Support
# app's just-in-time admin through the signed procedures; the Support app holds no right on the job itself.
# 1.2.48 (SUPPORT-CHANGE-SIGNED-1 point 5): a signed open is bound to THIS install - its install id (the heartbeat's) and
# Invardia's environment id (the updater's cache, releases/environment.json). Not read yet = not set: caj-sit-support then refuses
# every signed open 'install' until the next installer run (fails closed; a close needs neither)
$supEnvId = if ($inst.Kind -ne 'internal') { try { "$(((Get-SitBlob -Account $base.storageAccount -Container releases -Name 'environment.json' -Auth $auth).Content | ConvertFrom-Json).environmentId)".Trim() } catch { '' } } else { '' }
if ($inst.Kind -ne 'internal' -and -not $supEnvId) { Write-SitLog "caj-sit-support: Invardia's environment id is not read yet (releases/environment.json) - a signed support open is refused 'install' until the next installer run" WARN }
if ($inst.Kind -ne 'internal') {
    $cloud['sit-support'] = @{ identity = 'id-sit-support'; script = 'sit/Invoke-SitSupport.ps1'; args = ''
        extraEnv = @(@{ name = 'SIT_SUPPORT_QUEUE'; value = 'sit-support' }
            @{ name = 'SIT_INSTALL_ID'; value = ([guid][Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("scheduleit|$($base.installId)"))).ToString() }
            @{ name = 'SIT_ENVIRONMENT_ID'; value = $supEnvId }) }
    $jobsToDeploy += @{ id = 'sit-support'; name = 'ScheduleIT support access'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-support'; timeoutMinutes = 5; schedule = @{ type = 'event'; queue = 'sit-support' } }
}
# the support-query job (framework PRIVATE-SUPPORT-READ-1 v2, lane l44a; EPS finding S4): ONLY while the install setting
# supportQuery is on (its role support-read is in this install's rights copy; default off = not deployed; NEW rights, owner
# decision 15f4b90b). EVENT-triggered by its OWN queue sit-support-query (the Invardia Support app holds Message Sender on it,
# never a right on the job), one execution at a time; its command is the image's own script (no released code, no
# override), replicaTimeout 900 s - the ONE declared run-limit exception (framework JOB-RUN-LIMIT, clarified 2026-12-12: kind
# framework-required, rule PRIVATE-SUPPORT-READ-1 point 3; ScheduleIT.Common Get-SitJobRunLimitExceptions); the job also
# stops ITSELF at 120 s (inline) or its 15-minute export ceiling and reports the stop (cloud/runner/Invoke-SitSupportQuery.ps1),
# no retry. A new install gets it at setup, an install without it at its next
# installer run (Invardia ruling 2026-12-10: the update path; the updater holds no right to create a job).
if (@($rightsDoc.roles | Where-Object role -eq 'support-read').Count) {
    $cloud['sit-support-query'] = @{ identity = 'id-sit-support-read'; script = ''; args = ''
        extraEnv = @(@{ name = 'SIT_SUPPORT_QUERY_QUEUE'; value = 'sit-support-query' }) }
    $jobsToDeploy += @{ id = 'sit-support-query'; name = 'ScheduleIT support query'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-support-query'; timeoutMinutes = 15; schedule = @{ type = 'event'; queue = 'sit-support-query' }; supportQuery = $true }
} else {
    # supportQuery off (the default, or back from on: 1.2.44 review A-M1, lane l45a): caj-sit-support-query is deleted when it
    # exists and read back as gone - an 'off' install never keeps a job its queue could still wake
    $sqJob = Remove-SitSupportQueryJob -Auth $auth -JobId "$rgId/providers/Microsoft.App/jobs/caj-sit-support-query"
    Write-SitLog "support-query off: caj-sit-support-query $(if ($sqJob -eq 'removed') { 'deleted (read back)' } else { 'is not there' })" OK
    # 1.2.45 review B-L3 (lane l47b): ... and what the read path left: id-sit-support-read's AcrPull and every right on its queue
    # (read back), then the queue sit-support-query itself - kept only when that is not safe yet, and said so (a customer
    # install only: the internal install never has the read path)
    if ($sqJob -eq 'removed') { $script:SitScopeRemoved = @('caj-sit-support-query') }   # B-L4: the scope check below never counts it
    if ($inst.Kind -ne 'internal') {
        foreach ($l in @(Remove-SitSupportReadLeftovers -Auth $auth -ResourceGroupId $rgId -AcrId $acrId -JobId "$rgId/providers/Microsoft.App/jobs/caj-sit-support-query" `
                -QueueId "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)/queueServices/default/queues/sit-support-query")) { Write-SitLog $l $(if ($l -match 'KEPT') { 'WARN' } else { 'OK' }) }
    }
}
# the events job (framework EVENTS-WAKE-1; Invardia 2026-11-30): EVENT-triggered by Invardia's doorbell on ITS queue account
# (its queue on Invardia's queue account, deploy\internal\SitInternalInstall.ps1; Invardia grants this job's identity Processor + Reader on that queue only),
# in ScheduleIT's own environment; it reads the support events with events_next (audience: the Invardia API).
# The vendor's install only for now: the queue and its environment are in the vendor's tenant (SIT-CUSTOMER-INSTALL-1 part B)
if ($inst.Kind -ne 'internal') { Write-SitLog "caj-sit-events NOT deployed: Invardia's event queue is in Invardia's tenant - a customer install's support events are an open question (SIT-CUSTOMER-INSTALL-1 part B)" WARN }
else {
$cloud['sit-events'] = @{ identity = 'id-sit-events'; script = 'sit/Invoke-SitEvents.ps1'; args = ''
    extraEnv = @(@{ name = 'SIT_EVENTS_ACCOUNT'; value = "$($ivj.EventsAccount)" }, @{ name = 'SIT_EVENTS_QUEUE'; value = "$($ivj.EventsQueue)" }, @{ name = 'SIT_INVARDIA_AUDIENCE'; value = "$($ivj.InvardiaAudience)" }) }
$jobsToDeploy += @{ id = 'sit-events'; name = 'ScheduleIT events'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-events'; timeoutMinutes = 8; schedule = @{ type = 'event'; queue = "$($ivj.EventsQueue)"; account = "$($ivj.EventsAccount)"; poll = 30 }
    environmentId = "/subscriptions/$($base.subscriptionId)/resourceGroups/$($ivj.EventsEnvironmentRg)/providers/Microsoft.App/managedEnvironments/$($ivj.EventsEnvironmentName)" }   # replicaTimeout 604800 s (JOB-RUN-LIMIT); the runner stops it after 8 min
}
# the weekly API retirement watch (framework RECURRING-VALUE-1; owner 2026-11-29: "should it nt be a container job that runs
# in the backend - not with all customers" -> "Yes, move it"): a SYSTEM job of the vendor's own install only (edition
# 'internal'), never in a customer install and never in the job list. Mondays 07:15 Copenhagen; its AI settings come from
# $scriptEnv. The cron is set at deploy time in UTC, so it moves one hour with summer / winter time (a weekly report).
# No edition known = refused, never a silent customer path (review 2026-11-30: the watch would quietly never be deployed).
# A job-list entry for it is refused in EVERY edition: in the vendor install it must be removed first (scheduleit job remove),
# or the updater would keep syncing that entry's trigger onto the system job.
if (-not ($base.PSObject.Properties['edition'] -and "$($base.edition)")) { throw "$($inst.FactsLabel) names no edition - run deploy/Deploy-ScheduleITBase.ps1 first" }
# a customer install is never edition internal (its profile refuses it; a hand-edited facts file too)
if ($inst.Kind -ne 'internal' -and $base.edition -eq 'internal') { throw "install '$($inst.Name)' is a customer install, but its facts say edition internal - refused" }
if ($list.jobs | Where-Object { $_.id -eq 'sit-watch-apis' -or $_.containerJob -eq 'caj-sit-watch-apis' }) {
    throw "the job list still has sit-watch-apis - it is $(if ($base.edition -eq 'internal') { 'a system job now: run  scheduleit job remove -Name sit-watch-apis  first' } else { 'the vendor install''s backend job, not for this install' })"
}
if ($base.edition -eq 'internal') {
    $cloud['sit-watch-apis'] = @{ identity = 'id-sit-watch-apis'; script = 'sit/Invoke-SitWatchApis.ps1'; args = ''; extraEnv = @() }
    $jobsToDeploy += @{ id = 'sit-watch-apis'; name = 'API retirement watch'; group = 'ScheduleIT'; enabled = $true; containerJob = 'caj-sit-watch-apis'; timeoutMinutes = 120; schedule = @{ type = 'weekly'; days = @('Mon'); at = '07:15' } }
}
# SIZING-1 + WEBAPP-ONDEMAND-1 point 4: what this install reserves (the web app as the portal deploy set it, the database's
# tier, every job this run deploys) - handed to the watcher, which puts it on every heartbeat. Read only; a part that
# cannot be read is left out.
if ($cloud.Contains('sit-watcher')) {
    $szWeb = try { $wa = Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/containerApps/ca-sit-web?api-version=2025-01-01" -Auth $auth
        $c0 = @($wa.properties.template.containers)[0]
        @{ name = 'ca-sit-web'; cpu = $c0.resources.cpu; memory = "$($c0.resources.memory)"; minReplicas = [int]$wa.properties.template.scale.minReplicas
           alwaysOn = $(if ($wa.tags -and $wa.tags.PSObject.Properties['invardia-webapp-alwayson']) { "$($wa.tags.'invardia-webapp-alwayson')" -eq 'true' } else { [int]$wa.properties.template.scale.minReplicas -ge 1 }) } } catch { $null }
    $szSql = try { $srvN = (("$($base.sqlServer)") -split '\.', 2)[0]; if ($srvN) { $d = Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.Sql/servers/$srvN/databases/sqldb-sit?api-version=2023-08-01-preview" -Auth $auth; @{ name = 'sqldb-sit'; sku = "$($d.sku.name)" } } } catch { $null }
    $szJobs = @(foreach ($j in $jobsToDeploy) {
        $isSh = $j.Contains('shared'); $isPk = ($j.Contains('cloud') -and $j.cloud.profile) -or $isSh
        $n = "$($j.containerJob)"
        if ($n) { if ($isSh) { @{ name = $n; cpu = $j.shared.Cpu; memory = "$($j.shared.Memory)" } } elseif ($isPk) { @{ name = $n; cpu = 0.5; memory = '1Gi' } } else { @{ name = $n; cpu = 0.25; memory = '0.5Gi' } } }
    })
    $sz = New-SitSizingBlock -Web $szWeb -Jobs $szJobs -Sql $szSql -CountedUtc ([datetime]::UtcNow)
    $cloud['sit-watcher'].extraEnv = @($cloud['sit-watcher'].extraEnv) + @(@{ name = 'SIT_SIZING'; value = ($sz | ConvertTo-Json -Depth 5 -Compress) })
    Write-SitLog "Sizing for the heartbeat: $(@($sz.items).Count) item(s), web app $(if ($sz.Contains('webAppAlwaysOn')) { if ($sz.webAppAlwaysOn) { '24x7' } else { 'on demand' } } else { 'not read' })" OK
}
# 1.2.29: the updater keeps the run limit of only the jobs THIS install deploys (its record, SIT_DEPLOYED_JOBS) - a job a
# customer never has is no "not granted" warning every 15 min (three customer installs, 2026-12-06)
if ($cloud.Contains('sit-updater')) { $cloud['sit-updater'].extraEnv = @($cloud['sit-updater'].extraEnv) + @(@{ name = 'SIT_DEPLOYED_JOBS'; value = (@($jobsToDeploy | ForEach-Object { "$($_.containerJob)" } | Where-Object { $_ } | Sort-Object -Unique) -join ',') }) }
# QUEUE-START-1 (owner decision d9d532f5 "A) Queue start"; framework RIGHTS-1 v2 point 7b; 1.2.48): a job that runs as ANOTHER
# identity than its starter is started through its OWN queue once the rights file switches it on (Get-SitQueueStartState: the
# starter's sender, the job's own receive, the planner's sender for its scheduled runs, and no Jobs Contributor of the starter
# on it). Such a job is event-triggered by its queue with its own identity; its runner takes and checks one message
# (SIT_START_QUEUE); caj-sit-commands and caj-sit-updater learn which jobs go through a queue (SIT_QUEUE_START). A job that is
# off is deployed exactly as before. 1.2.48: all three are on (owner decisions d9d532f5 + f750ea9c) - at the vendor's install.
$qsState = @(Get-SitQueueStartState -Rights $rightsDoc)
$qsOn = @($qsState | Where-Object On | ForEach-Object Job)
foreach ($s in $qsState) { if (-not $s.On -and @($jobsToDeploy | Where-Object { $_.containerJob -eq $s.Job }).Count) { Write-SitLog "$($s.Job): started as before (its queue start is off - $($s.Missing -join '; '))" INFO } }
foreach ($j in @($jobsToDeploy | Where-Object { $_.containerJob -in $qsOn })) {
    $j.schedule = @{ type = 'event'; queue = (Get-SitQueueStartQueue $j.containerJob) }   # its runs (Run now AND the planned ones) arrive as messages
    $j.queueStart = $true
}
foreach ($w in 'sit-commands', 'sit-updater') { if ($cloud.Contains($w)) { $cloud[$w].extraEnv = @($cloud[$w].extraEnv) + @(@{ name = 'SIT_QUEUE_START'; value = ($qsOn -join ',') }) } }
$acaReadBack = [System.Collections.Generic.List[string]]::new()   # ACA-WRITE-API-1 pt 3: event jobs whose scale rule did not read back with its identity
$qsReadBack = [System.Collections.Generic.List[string]]::new()    # QUEUE-START-1: the queue-start jobs whose event trigger read back
$trustStopped = [System.Collections.Generic.List[string]]::new()  # B-L3: parts NOT deployed because the PUT would have dropped the trust layer
# the customer trust layer's install setting (CUSTOMER-TRUST-LAYER-1 v4, opt-in; lane l40a): read ONCE on ARM (no value is
# needed for the jobs' Key Vault reference route; the bundle for caj-sit-updater's value route, readable while the deploy holds
# its run-time vault right); each job below carries it while it is set or while it already carries it - a deploy never takes
# it off (CUSTOMER-TRUST-LAYER-1 v4 point 12; Add-SitTrustLayer)
$trust = Get-SitTrustSetting -ResourceGroupId $rgId -VaultName "$(if ($base.PSObject.Properties['keyVault']) { $base.keyVault })" -Auth $auth -ReadValue
Write-SitLog "customer trust layer: $(if (-not $trust.Known) { "$($trust.ReadError) - each job keeps what it carries" } elseif ($trust.Set) { 'set - every job carries it (Key Vault reference; caj-sit-updater by its value; /mnt/customer-trust, SSL_CERT_DIR)' } else { 'not set (off; opt-in, onboarded by Invardia support)' })" $(if ($trust.Known) { 'OK' } else { 'WARN' })
$imgSet = [ordered]@{}   # job -> the image this deploy set (1.2.31 review M1: read back and recorded after the loop)
foreach ($j in $jobsToDeploy) {
    # the job list is the source (job.cloud.script / .identity, shown in the portal); the table above is the fallback
    $c = $cloud[$j.id]
    if ($j.Contains('cloud') -and $j.cloud.script) { $c = @{ identity = $j.cloud.identity; script = $j.cloud.script; args = ''; extraEnv = $c.extraEnv } }
    # a script-package job (part 3, owner yes 2026-11-27): the runner script is fixed, its identity is the rights profile's
    $isShared = $j.Contains('shared')   # the shared Azure runner of one rights profile (phase 3): its env is set above
    $isPkg = ($j.Contains('cloud') -and $j.cloud.profile) -or $isShared
    if ($isPkg -and -not $isShared) {
        if ($j.cloud.profile -cnotmatch '^[a-z][a-z0-9-]{1,30}$' -or $j.cloud.identity -cne "id-sit-pkg-$($j.cloud.profile)" -or $j.cloud.script -cne 'sit/Invoke-SitPackageRun.ps1') { Write-SitLog "$($j.id): NOT deployed - a package job runs sit/Invoke-SitPackageRun.ps1 as id-sit-pkg-<profile>" ERROR; continue }
        $c.extraEnv = @($c.extraEnv) + @(@{ name = 'SIT_PKG_PROFILE'; value = [string]$j.cloud.profile })
    }
    if (-not $c) { Write-SitLog "$($j.id): no cloud script/identity in the job list - skipped" WARN; continue }
    # one identity per cloud job (framework §5.5): a job runs only as the identity the rights file names for its container
    # job, never as another job's (e.g. the updater's) - review 2026-11-29 (script packages have their own check above)
    if (-not $isPkg) {
        $own = @($rightsRoles | Where-Object { ("$($_.job)" -split ' ')[0] -eq $j.containerJob })
        if ($own.Count -ne 1 -or "$($own[0].identity)" -cne "$($c.identity)") { Write-SitLog "$($j.id): NOT deployed - $($j.containerJob) runs as the identity its rights role names ($(if ($own) { $own[0].identity } else { 'no role names this container job' })), not $($c.identity)" ERROR; continue }
    }
    if ($scriptEnv.ContainsKey([string]$c.script)) { $c.extraEnv = @($c.extraEnv) + @($scriptEnv[[string]$c.script]) }
    # QUEUE-START-1: the runner takes ONE start message off this queue and checks it (Test-SitQueueStartMessage) before it runs
    if ($j.Contains('queueStart')) { $c.extraEnv = @($c.extraEnv) + @(@{ name = 'SIT_START_QUEUE'; value = (Get-SitQueueStartQueue $j.containerJob) }) }
    $idInfo = $base.identities.($c.identity)
    $env = @(
        @{ name = 'SIT_JOB_ID'; value = $j.id }, @{ name = 'SIT_JOB_NAME'; value = $j.name }, @{ name = 'SIT_GROUP'; value = $j.group }
        @{ name = 'SIT_STORAGE'; value = $base.storageAccount }, @{ name = 'SIT_SCRIPT'; value = $c.script }, @{ name = 'SIT_ARGS'; value = $c.args }
        @{ name = 'SIT_TIMEOUT_MIN'; value = "$($j.timeoutMinutes)" }, @{ name = 'AZURE_CLIENT_ID'; value = $idInfo.clientId }
    ) + @($c.extraEnv) + @(if ($storeRes.Sql) { @{ name = 'SIT_SQL'; value = $storeRes.Sql } }) | Where-Object { $_ -and $_.value }   # data store: Resolve-SitDeployStore above (the facts' store, else the running install's; never dropped)
    $cfgBlock = @{
        # framework JOB-RUN-LIMIT: every job gets Azure's maximum run limit, 7 days (604800 s) - a hang is stopped by the job's
        # own watchdog (SIT_TIMEOUT_MIN in the runner), never by a shorter replicaTimeout; the ONLY other value is a job in the
        # declared exception list (Get-SitJobRunLimitSec: caj-sit-support-query 900 s, framework-required)
        replicaTimeout = (Get-SitJobRunLimitSec "$($j.containerJob)"); replicaRetryLimit = 0
        registries = @(@{ server = $base.registry; identity = $idInfo.id })
    }
    # framework ACA-WRITE-API-1 (owner 2026-12-06): the job's GET, PUT and DELETE at 2025-01-01 for EVERY job - 2024-03-01
    # neither returns nor keeps a scale rule's identity (Invoke-SitRest refuses an older write)
    $api = '2025-01-01'
    if ($j.schedule.type -eq 'event') {
        # azure-queue scale rule authenticated with the job's OWN managed identity (no connection string, no secret);
        # read back after the PUT (ACA-WRITE-API-1 pt 3). One execution at a time; polled every 10 s.
        $cfgBlock.triggerType = 'Event'
        $cfgBlock.eventTriggerConfig = @{ parallelism = 1; replicaCompletionCount = 1; scale = @{ minExecutions = 0; maxExecutions = $(if ($j.schedule.Contains('maxExecutions')) { [int]$j.schedule.maxExecutions } else { 1 }); pollingInterval = 10
            rules = @(@{ name = 'wake'; type = 'azure-queue'; identity = $idInfo.id; metadata = @{ accountName = $(if ($j.schedule.Contains('account')) { $j.schedule.account } else { $base.storageAccount }); queueName = $j.schedule.queue; queueLength = '1'; queueLengthStrategy = 'visibleonly' } }) } }
        # visibleonly (Invardia 2026-11-30): an EXPIRED wake stays in the approximate count until Azure purges it - counting it,
        # the scaler re-launched caj-sit-events every minute while the job's GET (visible only) found nothing
        if ($j.schedule.Contains('poll')) { $cfgBlock.eventTriggerConfig.scale.pollingInterval = [int]$j.schedule.poll }   # Invardia's queue: 30 s (EVENTS-WAKE-1)
    } elseif ($j.enabled -and $j.schedule.type -ne 'manual') {
        $cfgBlock.triggerType = 'Schedule'
        $cfgBlock.scheduleTriggerConfig = @{ cronExpression = (ConvertTo-UtcCron $j.schedule); parallelism = 1; replicaCompletionCount = 1 }
    } else {
        $cfgBlock.triggerType = 'Manual'
        $cfgBlock.manualTriggerConfig = @{ parallelism = 1; replicaCompletionCount = 1 }
    }
    $name = $j.containerJob
    # secrets written by others (Invardia's uplink key on the watcher) are carried forward - a PUT without them drops them.
    # The values pass only through this process, never a log.
    $jobUri = "$arm$rgId/providers/Microsoft.App/jobs/$name"
    # Key Vault references come from the job's GET (name + keyVaultUrl + identity); plain values only from listSecrets
    $have = $null; try { $have = Invoke-SitRest -Uri "$jobUri`?api-version=$api" -Auth $auth } catch { }
    $secrets = @(); $vals = @{}
    if ($have -and $have.properties.configuration.secrets) {
        $vals = @{}; try { foreach ($s in (Invoke-SitRest -Method POST -Uri "$jobUri/listSecrets?api-version=2024-03-01" -Auth $auth).value) { $vals[$s.name] = $s.value } } catch { }
        $secrets = @(foreach ($s in $have.properties.configuration.secrets) {
                if ($s.keyVaultUrl) { @{ name = $s.name; keyVaultUrl = $s.keyVaultUrl; identity = $s.identity } }
                elseif ($vals.ContainsKey($s.name)) { @{ name = $s.name; value = $vals[$s.name] } }
                else { throw "$name has secret '$($s.name)' whose value cannot be read - not redeploying over it" } })
    }
    # the install key lives in the install's OWN vault (kv-sit-<t>, Invardia 2026-11-29); id-sit-watcher reads that ONE
    # secret (Key Vault Secrets User on the secret) ITSELF on every run (1.2.29): the job gets the secret's versionless URI
    # (SIT_INSTALL_KEY_URL), never a Container Apps secret reference - Azure refreshed that only every ~30 min, so a freshly
    # claimed key was sent stale (two customer installs 2026-12-06: 401). The old reference is dropped. -UplinkKeyVaultUrl
    # overrides the URI.
    if (-not $UplinkKeyVaultUrl -and $base.PSObject.Properties['keyVault'] -and $base.keyVault) { $UplinkKeyVaultUrl = "https://$($base.keyVault).vault.azure.net/secrets/$($base.installKeySecret)" }
    if ($j.id -eq 'sit-watcher') {
        $secrets = @($secrets | Where-Object { $_.name -ne 'invardia-uplink-key' })
        if ($UplinkKeyVaultUrl) { $env = @($env) + @{ name = 'SIT_INSTALL_KEY_URL'; value = $UplinkKeyVaultUrl } }
    }
    if ($secrets) { $cfgBlock.secrets = $secrets }
    # a job on Invardia's queue account runs in Invardia's environment, whose subnet the account's firewall admits (framework
    # SEC-PATCH-PIPELINE-1 / EVENTS-WAKE-1; Invardia 2026-11-30) - the resource stays in rg-sit
    $envId = if ($j.Contains('environmentId')) { $j.environmentId } else { $base.environmentId }
    # INTERNAL-VIA-SUPPORT (Invardia ruling 2026-12-08): the deploy identity holds what the Support app holds at a customer
    # install - rights in the install's resource group - plus, at the internal install only, the ONE join right on Invardia's
    # environment cae-invardia (owner decision cf06e931, granted by Invardia 2026-12-08; lane l36d): caj-sit-events runs there.
    # A job in any other environment outside rg-sit is refused and left as it is
    if (-not (Test-SitJobEnvironmentAllowed -Profile $inst -EnvironmentId "$envId" -ResourceGroupId $rgId)) { Write-SitLog (Get-SitJobEnvironmentRefusal -What $name -EnvironmentId "$envId") ERROR; continue }
    $body = @{
        location = $base.location; tags = @{ product = 'scheduleit'; jobId = $j.id }
        identity = @{ type = 'UserAssigned'; userAssignedIdentities = @{ $idInfo.id = @{} } }
        properties = @{
            environmentId = $envId; configuration = $cfgBlock
            template = @{ containers = @(@{ name = 'job'; image = $(if ($isPkg) { $pkgImage } else { $image }); env = $env; resources = $(if ($isShared) { @{ cpu = $j.shared.Cpu; memory = $j.shared.Memory } } elseif ($isPkg) { @{ cpu = 0.5; memory = '1Gi' } } else { @{ cpu = 0.25; memory = '0.5Gi' } }) }) }
        }
    }
    # the shared runner's command: its own script in the image (/app/runner), never released code (the image's isolation design)
    if ($isShared) { $body.properties.template.containers[0].command = @('pwsh', '-NoProfile', '-NonInteractive', '-File', '/app/runner/Invoke-SitSharedRunner.ps1') }
    # the support-query job: the image's own script with the vendored helper and the signed pack (never released code)
    if ($j.Contains('supportQuery')) { $body.properties.template.containers[0].command = @('pwsh', '-NoProfile', '-NonInteractive', '-File', '/app/runner/Invoke-SitSupportQuery.ps1') }
    # the image patch's image records on caj-sit-updater (sit-img-*, 1.2.31 review M1) are carried over the PUT until the updater
    # has copied them (a PUT replaces the tags)
    if ($have -and $have.tags) { foreach ($tp in $have.tags.PSObject.Properties) { if ($tp.Name -like 'sit-img-*') { $body.tags[$tp.Name] = "$($tp.Value)" } } }
    if ($j.Contains('environmentId')) { $body.properties.workloadProfileName = 'Consumption' }
    # the customer trust layer (CUSTOMER-TRUST-LAYER-1 v4 point 5, opt-in; lane l40a): this PUT replaces the job whole, so
    # the deploy writes the layer from the install setting (the Key Vault secret customer-trust-ca, read once above) - a
    # setup re-run keeps it. The Key Vault reference is read by the job's OWN identity (Key Vault Secrets User on that one
    # secret while the layer is set). Off = nothing added; through the shared helper only (Add-SitTrustLayer).
    # caj-sit-updater takes the VALUE route (v4 point 13): the vault bundle, else the value it runs with (listSecrets above)
    # the support-query job never carries it: its identity holds no Key Vault right (PRIVATE-SUPPORT-READ-1 point 3)
    $tl = if ($j.Contains('supportQuery')) { [pscustomobject]@{ Body = $body; Added = $false; Level = 'INFO'; Line = ''; Stop = $false } }
          else { Add-SitTrustLayer -Body $body -Name $name -Setting $trust -Identity $idInfo.id -KeepPem "$($vals['customer-trust-ca'])" -LiveHasLayer:([bool]($have -and (Test-SitTrustLiveLayer -Resource $have))) }
    $body = $tl.Body
    if ($tl.Added -or $tl.Level -ne 'INFO') { Write-SitLog $tl.Line $tl.Level }
    # B-L3 (1.2.41 review): it carries the layer but no PEM could be read here - never a PUT that drops it (v4 point 12); the
    # other jobs deploy on, and the step ends NOT DONE below naming this one
    if ($tl.Stop) { $trustStopped.Add($name); continue }
    # INTERNAL-CONFIG-STORE (2), 1.2.48: a PUT that would REMOVE SIT_SQL from a job that runs with it = STOP (throws here,
    # before this job's PUT and every later one)
    Assert-SitKeepsSqlStore -Name $name -Live $have -Env $env -StoreSwitch:$storeSwitch
    # a job's environment cannot change in place: one that sits in another environment is deleted first - only when none of
    # its executions runs - then created again (its secrets were read above and are carried into the new one)
    if ($have -and "$($have.properties.environmentId)" -ne $envId) {
        $running = @((Invoke-SitRest -Uri "$jobUri/executions?api-version=2024-03-01" -Auth $auth).value | Where-Object { $_.properties.status -eq 'Running' })
        if ($running) { Write-SitLog "$name`: NOT moved to $($envId.Split('/')[-1]) - $($running.Count) execution(s) running; run the deploy again later" ERROR; continue }
        Write-SitLog "$name`: moving from $("$($have.properties.environmentId)".Split('/')[-1]) to $($envId.Split('/')[-1]) (delete, then create)" WARN
        Invoke-SitRest -Method DELETE -Uri "$jobUri`?api-version=$api" -Auth $auth | Out-Null
        for ($w = 0; $w -lt 30; $w++) { Start-Sleep 10; $g = $null; try { $g = Invoke-SitRest -Uri "$jobUri`?api-version=$api" -Auth $auth -MaxRetries 1 } catch { }; if (-not $g) { break } }
    }
    Invoke-SitRest -Method PUT -Uri "$arm$rgId/providers/Microsoft.App/jobs/$name`?api-version=$api" -Body $body -Auth $auth | Out-Null
    $imgSet[$name] = $body.properties.template.containers[0].image   # read back and recorded after the loop (1.2.31 review M1)
    Write-SitLog "$name ->$($cfgBlock.triggerType) $(if ($cfgBlock.scheduleTriggerConfig) { $cfgBlock.scheduleTriggerConfig.cronExpression + ' UTC' } elseif ($cfgBlock.eventTriggerConfig) { "queue $($j.schedule.queue)" }) image $Tag identity $($c.identity)" OK
    # ACA-WRITE-API-1 pt 3 (owner 2026-12-06): after a trigger / scale-rule write, the rule's identity is READ BACK with a
    # GET at 2025-01-01 and logged; a rule without it would never start an execution, with no error anywhere
    if ($cfgBlock.eventTriggerConfig -and -not (Test-SitDryRun)) {
        $rb = $null; $rbErr = ''
        for ($w = 0; $w -lt 30; $w++) {
            try { $rb = Invoke-SitRest -Uri "$jobUri`?api-version=$api" -Auth $auth; $rbErr = '' } catch { $rbErr = ("$_" -split "`n")[0] }
            if ($rb -and "$($rb.properties.provisioningState)" -notin 'InProgress', 'Updating') { break }
            Start-Sleep 5
        }
        $miss = if ($rbErr) { @("the job could not be read back: $rbErr") } else { @(Test-SitScaleRuleIdentity -Resource $rb -Expected @{ wake = $idInfo.id }) }
        if ($miss.Count) { $acaReadBack.Add("$name`: $($miss -join '; ')"); Write-SitLog "$name scale rule read back (api $api): $($miss -join '; ')" ERROR }
        else { Write-SitLog "$name scale rule 'wake' read back (api $api): identity $($c.identity) kept" OK; if ($j.Contains('queueStart')) { $qsReadBack.Add($name) } }
    }
    # the updater keeps this job at the run limit on every update (JOB-RUN-LIMIT; owner 2026-12-05 "Approve (Recommended)"):
    # its rights-file right on THIS job (every caj-sit-* except watch-apis, support and the 5 shared package runners, separated
    # by design - a start with an override would run under that job's identity; Invardia 2026-12-05), granted here
    # because a first install creates the job after the base deploy (which grants the same assignment name later). Read back.
    # ... and the install's image patch its right on THIS job (1.2.23, Invardia ruling 2026-12-05: every caj-sit-* of the install
    # that runs our image, never caj-sit-support - the install's rights file as Get-SitInstallRights gives it), for the same reason
    $scoped = @(foreach ($rr in 'updater', 'image-patch') { foreach ($x in @(Get-SitJobScopedRights -Rights $rightsDoc -Role $rr -Job $name)) { [pscustomobject]@{ Role = $rr; Name = $x; Id = $(if ($rr -eq 'updater') { 'id-sit-updater' } else { 'id-sit-imagepatch' }) } } })
    foreach ($sr in $scoped) {
        $rn = $sr.Name
        $updP = "$($base.identities.($sr.Id).principalId)"
        if ($updP -notmatch '^[0-9a-fA-F-]{36}$') { Write-SitLog "$($sr.Id) has no principal id - its $rn on $name is granted by the next base deploy" WARN; continue }
        $rdq = [uri]::EscapeDataString("roleName eq '$rn'")
        $rd = @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$rdq" -Auth $auth).value)
        if ($rd.Count -ne 1) { throw "built-in role '$rn' not found" }
        $jobScope = "$rgId/providers/Microsoft.App/jobs/$name"
        $an = Get-SitRoleAssignmentName -Scope $jobScope -PrincipalId $updP -Role $rn
        try { Invoke-SitRest -Method PUT -Uri "$arm$jobScope/providers/Microsoft.Authorization/roleAssignments/$an`?api-version=2022-04-01" -Auth $auth -Body @{ properties = @{ roleDefinitionId = $rd[0].id; principalId = $updP; principalType = 'ServicePrincipal' } } | Out-Null }
        catch { if ("$_" -notmatch 'RoleAssignmentExists') { throw } }
        if (-not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $jobScope -PrincipalId $updP -RoleDefinitionId $rd[0].id -RoleName $rn -Auth $auth | Out-Null }
        Write-SitLog "$($sr.Id): $rn on $name (read back) - $(if ($sr.Role -eq 'updater') { 'it keeps the run limit on every update' } else { 'the image patch may move its image (only its image)' })" OK
    }
}
# the image records (1.2.31 review M1): each job whose image READS BACK as set, with the base its image was built on - the
# FROM pin of this run's build context (cloud/Dockerfile, cloud/Dockerfile.pkgrun); -SkipBuild = images built earlier, their
# base not known here (the heartbeat then leaves those jobs out, never reports an older record). releases/running-images.json.
if ($imgSet.Count) {
    try {
        $recBase = @{ 'sit-jobs' = ''; 'sit-pkgrun' = '' }
        if (-not $SkipBuild) { $recBase['sit-jobs'] = Get-SitDockerfileBase (Get-Content -LiteralPath (Join-Path $repo 'cloud\Dockerfile') -Raw); $recBase['sit-pkgrun'] = Get-SitDockerfileBase (Get-Content -LiteralPath (Join-Path $repo 'cloud\Dockerfile.pkgrun') -Raw) }
        $onImg = @{}
        foreach ($n in @($imgSet.Keys)) {
            $rb = try { "$((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs/$n`?api-version=2025-01-01" -Auth $auth).properties.template.containers[0].image)" } catch { '' }
            if ($rb -ne $imgSet[$n]) { Write-SitLog "image record: $n does not read back on $($imgSet[$n]) ('$rb') - not recorded" WARN; continue }
            if (-not $onImg.ContainsKey($rb)) { $onImg[$rb] = [System.Collections.Generic.List[string]]::new() }; $onImg[$rb].Add($n)
        }
        $recs = @(foreach ($im in $onImg.Keys) { $rp = ($im -split '/', 2)[1] -split ':', 2; New-SitImageRecord -Repo $rp[0] -Tag $rp[1] -Base "$($recBase[$rp[0]])" -Components @($onImg[$im]) -By 'Deploy-SitCloudJobs' })
        if ($recs) { $null = Update-SitImageRecordBlob -Account $base.storageAccount -Auth $auth -Records $recs; Write-SitLog "image records: $(@($recs | ForEach-Object { "$($_.repo):$($_.tag) on $(if ($_.base) { $_.base.Substring(0, 19) } else { 'an unknown base (-SkipBuild)' }) x$(@($_.components).Count)" }) -join '; ')" OK }
    } catch { Write-SitLog "image records NOT written ($(("$($_.Exception.Message)" -split "`n")[0])) - the heartbeat may report earlier images for these jobs; re-run the deploy" ERROR }
}
# B-L3 (1.2.41 review): the jobs skipped for the customer trust layer end the step NOT DONE - since 1.2.42 (review R2-L1, lane
# l42c) AFTER the ACA read-back and the shared-profiles step below, so the jobs that WERE deployed are read back and recorded
$trustNotDone = if ($trustStopped.Count) { "NOT DONE: $($trustStopped -join ', ') NOT deployed - each carries the customer trust layer, but neither its bundle in the vault nor the value it runs with could be read, and a deploy without it would take the layer off (nothing was changed on them; the other jobs are deployed). Run the deploy again once the vault or the part can be read." } else { '' }
if ($acaReadBack.Count) { throw "ACA-WRITE-API-1: $($acaReadBack.Count) event job(s) did not read back with the scale rule's identity - their queue trigger would start nothing: $($acaReadBack -join ' | ')$(if ($trustNotDone) { " | ALSO $trustNotDone" })" }
# QUEUE-START-1 (owner decision d9d532f5): the starter's OLD job right on a queue-start job goes only now - after the job read
# back event-triggered by its own queue (above) AND the starter's sender + the job's own receive read back here; read back gone
if ($qsReadBack.Count -and -not (Test-SitDryRun)) {
    $starterP = "$($base.identities.'id-sit-commands'.principalId)"
    foreach ($qj in $qsReadBack) {
        $s = @($qsState | Where-Object Job -eq $qj)[0]
        $jobP = "$($base.identities.(@($rightsDoc.roles | Where-Object role -eq $s.Role)[0].identity).principalId)"
        $qScope = "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)/queueServices/default/queues/$($s.Queue)"
        $rdId = { param($n) $q = [uri]::EscapeDataString("roleName eq '$n'"); "$(@((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$q" -Auth $auth).value)[0].id)" }
        Confirm-SitRoleAssignment -Scope $qScope -PrincipalId $starterP -RoleDefinitionId (& $rdId 'Storage Queue Data Message Sender') -RoleName 'Storage Queue Data Message Sender' -Auth $auth | Out-Null
        foreach ($rn in 'Storage Queue Data Message Processor', 'Storage Queue Data Reader') { Confirm-SitRoleAssignment -Scope $qScope -PrincipalId $jobP -RoleDefinitionId (& $rdId $rn) -RoleName $rn -Auth $auth | Out-Null }
        $gone = Remove-SitQueueStartOldRight -Auth $auth -JobScope "$rgId/providers/Microsoft.App/jobs/$qj" -PrincipalId $starterP -RoleDefinitionId (& $rdId 'Container Apps Jobs Contributor')
        Write-SitLog "$qj`: started through its queue $($s.Queue) (read back); id-sit-commands' Container Apps Jobs Contributor on it $(if ($gone) { "removed ($gone assignment(s), read back gone)" } else { 'is not there' })" OK
    }
}
# the profiles whose shared runner is deployed: the portal offers only those (deploy/Deploy-SitWeb.ps1 -> SIT_RIGHTS_PROFILES)
if ($sharedProfiles) {
    $bj = Read-SitInstallFacts $inst
    $bj | Add-Member -NotePropertyName pkgProfilesDeployed -NotePropertyValue @($sharedDeployed) -Force
    Save-SitInstallFacts -Profile $inst -Facts $bj
    Write-SitLog "shared runner profiles deployed: $(if ($sharedDeployed.Count) { $sharedDeployed -join ', ' } else { '(none)' }) - redeploy the portal (Deploy-SitWeb) to offer them" OK
    # mail-send: Exchange's own answer for its ONE-mailbox scope is REPORTED, never assumed (review 1.2.16, Invardia)
    if ('mail-send' -in $sharedDeployed) {
        $msv = @(& (Join-Path $PSScriptRoot 'Test-SitMailSendScope.ps1') -Auth $auth -Install $inst.Name)[-1]
        if (-not $msv.Ok) { Write-SitLog "mail-send runner is deployed, but its mailbox scope is NOT confirmed: $($msv.Detail)" WARN }
    }
}
if ($trustNotDone) { throw $trustNotDone }
# ---- IMAGE-PRUNE (1.2.33; owner FINAL 2026-11-16 "we agreed NOT to keep 1 previous, only the current"): the two repositories
# this deploy BUILT keep what runs (every job and app of the install, read fresh - a package job skipped above keeps its image)
# + the image just built, with their referrers; read back. deploy/SitImagePrune.ps1: no new right (an ACR run deletes; pull
# reads through the registry's token exchange - RAW-TOKEN-1's one raw token, to THIS install's own registry only)
if (-not $SkipBuild) {
    . (Join-Path $PSScriptRoot 'SitImagePrune.ps1')
    $pruned = @(Invoke-SitDeployImagePrune -Registry "$($base.registry)" -AcrId $acrId -RgId $rgId -Facts $base -Auth $auth -New ([ordered]@{ 'sit-jobs' = $Tag; 'sit-pkgrun' = $Tag }))
    # IMAGEPRUNE-FRESH (1.2.48): the clean-up recorded for the heartbeat (imagePrune of THIS version)
    Save-SitDeployPruneState -Results $pruned -Account "$($base.storageAccount)" -Auth $auth -Repo $repo
}
# the image patch's scope (1.2.16; 2026-12-02 caj-sit-events was missed; per install since 1.2.23): a job deployed here must
# be one the patch covers. A customer's caj-sit-support is never patched (Invardia ruling 2026-12-05): the patch job keeps the
# image it runs (SIT_PATCH_KEEP), brought in step here because this deploy may have moved it.
. (Join-Path $PSScriptRoot 'Test-SitPatchScope.ps1')
if ($inst.Kind -ne 'internal') {
    Write-SitLog (Sync-SitPatchKeep -Auth $auth -ResourceGroupId $rgId -Excluded $script:SitPatchExcludedJobs) OK
    # a first install deploys the image patch job after this step (support\Install-ScheduleIT.ps1): nothing to compare yet
    $pjNow = try { Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs/caj-sit-imagepatch?api-version=2025-01-01" -Auth $auth } catch { $null }
    if (-not $pjNow) { Write-SitLog 'caj-sit-imagepatch is not deployed yet - deploy\Deploy-SitImagePatchJob.ps1 deploys it and ends with the scope check' WARN; return }
}
# RERUN-PATCH-SCOPE (1.2.45; a customer install re-run 2026-12-10 stopped here on "caj-sit-pkg-proof is in the deployed SIT_PATCH_JOBS
# but not in the rights file"): a customer installer re-run deploys caj-sit-imagepatch right AFTER this step (-PatchJobFollows),
# and that step re-writes the patch job's env from the rights file and ends with its own scope check - a hard stop. So here a
# finding that only a stale env makes is said (WARN) and left to that step; every finding that remains once the env is what
# that step writes (a job that runs our image outside the rights file, ...) still stops now. The internal install, and a run
# by hand, keep the full hard stop.
$deferred = @()
# B-L4 (1.2.45 review, lane l47b): a job this run deleted (supportQuery on -> off) is never counted, also while the resource
# group's list still shows it
$scopeGone = @($script:SitScopeRemoved | Where-Object { $_ })
if ($PatchJobFollows -and $inst.Kind -ne 'internal') {
    $sp = Test-SitPatchScopeLive -Auth $auth -Repo $repo -Install $inst -Split -Removed $scopeGone
    $scope = @($sp.Stop); $deferred = @($sp.Deferred)
    $deferred | ForEach-Object { Write-SitLog "PATCH SCOPE (the image patch job step that follows re-writes caj-sit-imagepatch's env from the rights file and checks the scope again): $_" WARN }
}
else { $scope = @(Test-SitPatchScopeLive -Auth $auth -Repo $repo -Install $inst -Removed $scopeGone) }
if ($scope.Count) { $scope | ForEach-Object { Write-SitLog "PATCH SCOPE: $_" ERROR }; throw "the jobs deployed, but the image patch's scope is NOT in step ($($scope.Count) finding(s)) - run deploy\Deploy-SitImagePatchJob.ps1 -Install $($inst.Name) -SkipBuild -Tag <its tag> (after Deploy-ScheduleITBase if the rights file changed)" }
if ($deferred.Count -and $byHandFollows) { Write-SitLog "patch scope: $($deferred.Count) finding(s) left to the image patch job step - this run is NOT the installer, so nothing follows by itself: run deploy\Deploy-SitImagePatchJob.ps1 -Install $($inst.Name) now (A-L2)" WARN }
elseif ($deferred.Count) { Write-SitLog "patch scope: $($deferred.Count) finding(s) left to the image patch job step that follows (its env only); nothing else to fix" OK }
else { Write-SitLog 'patch scope OK: caj-sit-imagepatch covers every job and app that runs our images' OK }
