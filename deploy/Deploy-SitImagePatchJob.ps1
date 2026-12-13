#Requires -Version 7.2
<#
  Deploy-SitImagePatchJob.ps1 -- builds the image sit-imagepatch IN AZURE (ACR quick build) and converges the job
  caj-sit-imagepatch (framework SEC-PATCH-PIPELINE-1, owner yes 2026-11-27; design (A), Invardia 2026-11-27).
  The job runs AS id-sit-imagepatch (its rights: deploy/sit-identity-rights.json role 'image-patch', as THIS install uses it -
  deploy\SitInstall.ps1 Get-SitInstallRights); this script runs as the deploy identity, like every ScheduleIT deploy. ARM REST only.

  The vendor's install (-Install internal): EVENT-triggered (owner 2026-11-27: "dont run except when needed"; framework pt 8
  "The wake"): Invardia puts a wake on its queue (Invardia's queue account; deploy\internal\SitInternalInstall.ps1) when the
  Security Inspection opens ScheduleIT's image-patch task, then every 15 min while it is open; the scale rule reads it as the
  job's own identity (Invardia grants Message Processor + Reader on that queue only - never this script). It runs in
  Invardia's shared environment (its VNet reaches the wake queue); the resource stays in the install's resource group.

  A CUSTOMER install (-Install <name>; 1.2.23, Invardia ruling 2026-12-05): every install has its OWN caj-sit-imagepatch and
  id-sit-imagepatch (built-in roles on ITS registry, ITS caj-sit-* that run our images - never caj-sit-support - and ITS
  ca-sit-web). It runs in the install's OWN environment, EVENT-triggered on the install's own queue sit-imagepatch (the
  EVENTS-WAKE-1 pattern): its updater sends the signed image-only release it pulled from its ring, and the job verifies
  Invardia's signature itself before it touches anything. The queue's rights (the job's Processor + Reader, the updater's
  Sender; Invardia ruling 2026-12-05: within EVENTS-WAKE-1 / STANDING-PERMISSION-1, a dedicated queue) are granted by the
  base deploy and read back here (the updater never holds a right on this job).

  Both: maxExecutions 1, the smallest size that runs pwsh; one run builds, swaps and proves within its 3480 s budget (replica
  timeout 604800 s, framework JOB-RUN-LIMIT; the script ends itself at the budget + 60 s - Start-SitHardStop). No always-on
  compute. The vendor's tree refuses uncommitted code (the image tag is the commit); a verified release package builds from
  its own files (its tag is the release's commit). Ends with the scope check: "patch scope OK: caj-sit-imagepatch covers
  every job and app that runs our images", per install.
  -ImagePrune on|off: the install's SIT_Updater_ImagePrune default for the job (framework IMAGE-PRUNE point 1; default on).
#>
[CmdletBinding()]
param([switch]$SkipBuild, [string]$Tag, [string]$EnvironmentId, [switch]$Manual,   # -Manual: back to the Manual trigger (fallback)
      [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal', [string]$Reason = 'ScheduleIT install: converge the image patch job',
      [ValidateSet('on', 'off')][string]$ImagePrune = 'on')
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
$customer = $inst.Kind -ne 'internal'
$base = Read-SitInstallFacts $inst
$rights = Get-SitInstallRights -Profile $inst -Rights (Get-Content (Join-Path $repo 'deploy\sit-identity-rights.json') -Raw | ConvertFrom-Json)
$arm = 'https://management.azure.com'
$rgId = "/subscriptions/$($base.subscriptionId)/resourceGroups/$($base.resourceGroup)"
$acrName = $base.registry.Split('.')[0]; $acrId = "$rgId/providers/Microsoft.ContainerRegistry/registries/$acrName"
# the wake: the vendor's install on Invardia's queue (its values in deploy\internal\SitInternalInstall.ps1), a customer's on its own
$iv = if ($customer) { $null } else { Get-SitInternalValues }
if (-not $EnvironmentId) { $EnvironmentId = if ($customer) { "$($base.environmentId)" } else { "/subscriptions/$($base.subscriptionId)/resourceGroups/$($iv.EventsEnvironmentRg)/providers/Microsoft.App/managedEnvironments/$($iv.EventsEnvironmentName)" } }
# INTERNAL-VIA-SUPPORT (Invardia ruling 2026-12-08): the deploy identity holds what the Support app holds at a customer install
# - rights in the install's resource group - plus, at the internal install only, the ONE join right on Invardia's environment
# cae-invardia (owner decision cf06e931, granted by Invardia 2026-12-08; lane l36d): the internal default runs there. Any other
# environment outside rg-sit is refused before any write
if (-not (Test-SitJobEnvironmentAllowed -Profile $inst -EnvironmentId "$EnvironmentId" -ResourceGroupId $rgId)) { throw (Get-SitJobEnvironmentRefusal -What 'caj-sit-imagepatch' -EnvironmentId "$EnvironmentId") }
$id = $base.identities.'id-sit-imagepatch'
if (-not $id.clientId) { throw "id-sit-imagepatch is not in $($inst.FactsLabel) - run deploy\Deploy-ScheduleITBase.ps1 -Install $($inst.Name) first (it creates the identity and its rights)" }
$role = $rights.roles | Where-Object role -eq 'image-patch'
if (-not $role) { throw "the rights file has no role image-patch for install '$($inst.Name)'" }
# the jobs + the app it may PATCH = exactly its granted scopes (the rights file, as this install uses it, is the source)
# (never caj-sit-imagepatch itself: its right on its own job is the self-update's, 1.2.31 - granted below, never patched)
$jobs = @($role.rights.azure | Where-Object { $_ -match '^Container Apps Jobs Contributor@<caj>/(caj-sit-[a-z0-9-]+)$' } | ForEach-Object { $Matches[1] } | Where-Object { $_ -ne 'caj-sit-imagepatch' })
$apps = @($role.rights.azure | Where-Object { $_ -match '^Container Apps Contributor@<ca>/(ca-sit-[a-z0-9-]+)$' } | ForEach-Object { $Matches[1] })
if (-not $jobs -or $apps.Count -ne 1) { throw "the rights file grants imagepatch $($jobs.Count) job(s) and $($apps.Count) app(s) - expected the caj-sit-* jobs and ca-sit-web" }
if ($customer -and @($jobs | Where-Object { $_ -in $script:SitPatchExcludedJobs }).Count) { throw "the image patch would hold a right on $(@($jobs | Where-Object { $_ -in $script:SitPatchExcludedJobs }) -join ', ') - refused (Invardia ruling 2026-12-05)" }

$auth = (Get-SitInstallAuth -Profile $inst -Reason $Reason).Auth

# the code the image carries: a vendor tree's COMMITTED code (the tag is the commit), or a verified release package's files
$pkg = Get-SitPackageInfo -Repo $repo
# 1.2.47 review A-L1 (1.2.48): every input of the image is checked - VERSION too (the job reports it) - and a git that cannot
# answer stops too: the image is built from the COMMITTED HEAD tree (git archive below), so the tag is HEAD only when clean
if (-not $pkg) {
    $dirty = @(git -C $repo status --porcelain -- deploy/image-patch src/ScheduleIT.Common VERSION); if ($LASTEXITCODE) { throw 'git status failed - the tag cannot be proven to be the commit' }
    if ($dirty.Count) { throw "deploy/image-patch, src/ScheduleIT.Common or VERSION has uncommitted changes ($(@($dirty | Select-Object -First 3) -join '; ')) - commit first (the tag is the commit)" }
}
if (-not $Tag) { $Tag = if ($pkg) { "$($pkg.commit)".Substring(0, [math]::Min(12, "$($pkg.commit)".Length)) } else { git -C $repo rev-parse --short HEAD } }
$image = "$($base.registry)/sit-imagepatch:$Tag"
if (-not $SkipBuild) {
    # this run's OWN build folder (1.2.29: never a fixed %TEMP% name two installs share), removed at the end - also on a stop
    $ctx = New-SitTempPath -Prefix "sit-imagepatch-$Tag"; $tgz = "$ctx.tar.gz"
    try {
    New-Item -ItemType Directory -Path $ctx -Force | Out-Null
    if ($pkg) {
        # a verified release package: its files ARE the release's commit (the installer checked the signature and SHA-256)
        Copy-Item (Join-Path $repo 'deploy\image-patch\Dockerfile'), (Join-Path $repo 'deploy\image-patch\Invoke-SitImagePatch.ps1') $ctx
        Copy-Item (Join-Path $repo 'src\ScheduleIT.Common') "$ctx\ScheduleIT.Common" -Recurse
        Copy-Item (Join-Path $repo 'VERSION') "$ctx\VERSION"   # the code version the job runs (1.2.31 review L1)
    } else {
        # from the COMMITTED tree, never the working copy
        $zip = "$ctx.zip"; & git -C $repo archive --format=zip -o $zip HEAD deploy/image-patch src/ScheduleIT.Common VERSION; if ($LASTEXITCODE) { throw 'git archive failed' }
        Expand-Archive -LiteralPath $zip -DestinationPath "$ctx\tree" -Force; Remove-Item $zip
        Copy-Item "$ctx\tree\deploy\image-patch\Dockerfile", "$ctx\tree\deploy\image-patch\Invoke-SitImagePatch.ps1" $ctx
        Copy-Item "$ctx\tree\src\ScheduleIT.Common" "$ctx\ScheduleIT.Common" -Recurse
        Copy-Item "$ctx\tree\VERSION" "$ctx\VERSION"   # the code version the job runs (1.2.31 review L1)
        Remove-Item "$ctx\tree" -Recurse -Force
    }
    & tar.exe -czf $tgz -C $ctx . ; if ($LASTEXITCODE) { throw 'tar failed' }
    $up = Invoke-SitRest -Method POST -Uri "$arm$acrId/listBuildSourceUploadUrl?api-version=2019-06-01-preview" -Auth $auth
    Invoke-WebRequest -Method PUT -Uri $up.uploadUrl -InFile $tgz -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
    $run = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $auth -Body @{
        type = 'DockerBuildRequest'; sourceLocation = $up.relativePath; dockerFilePath = 'Dockerfile'
        imageNames = @("sit-imagepatch:$Tag"); isPushEnabled = $true; platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 1800 }
    $runId = $run.properties.runId; Write-SitLog "ACR build $runId for $image"
    do { Start-Sleep 10; $st = (Invoke-SitRest -Uri "$arm$acrId/runs/$runId`?api-version=2019-06-01-preview" -Auth $auth).properties.status } while ($st -in 'Queued', 'Started', 'Running')
    if ($st -ne 'Succeeded') {
        $log = Invoke-SitRest -Method POST -Uri "$arm$acrId/runs/$runId/listLogSasUrl?api-version=2019-06-01-preview" -Auth $auth
        throw "ACR build $st`n$(((Invoke-WebRequest -Uri $log.logLink).Content -split "`n" | Select-Object -Last 40) -join "`n")"
    }
    Write-SitLog "built $image" OK
    } finally { Remove-Item -LiteralPath $ctx, $tgz -Recurse -Force -ErrorAction SilentlyContinue }
}

# the wake (framework SEC-PATCH-PIPELINE-1 pt 8 / EVENTS-WAKE-1): the vendor's install on Invardia's queue (Invardia grants the
# queue rights); a customer install on its OWN queue sit-imagepatch in its own storage account (Deploy-ScheduleITBase makes it)
$wakeAccount = if ($customer) { "$($base.storageAccount)" } else { "$($iv.ImagePatchAccount ?? $iv.EventsAccount)" }
$wakeQueue = if ($customer) { 'sit-imagepatch' } else { 'imgpatch-scheduleit' }
$trigger = if ($Manual) { @{ triggerType = 'Manual'; manualTriggerConfig = @{ parallelism = 1; replicaCompletionCount = 1 } } }
    else { @{ triggerType = 'Event'; eventTriggerConfig = @{ parallelism = 1; replicaCompletionCount = 1
        scale = @{ minExecutions = 0; maxExecutions = 1; pollingInterval = 30
            # visibleonly (framework pt 8, ScheduleIT 2026-11-30): an expired wake must not re-launch the job every minute
            rules = @(@{ name = $wakeQueue; type = 'azure-queue'; identity = $id.id
                metadata = @{ accountName = $wakeAccount; queueName = $wakeQueue; queueLength = '1'; queueLengthStrategy = 'visibleonly' } }) } } } }
$cfgBlock = @{ replicaTimeout = 604800; replicaRetryLimit = 0; registries = @(@{ server = $base.registry; identity = $id.id }) } + $trigger
# the images the clean-up must keep although this job may not patch them (a customer's caj-sit-support): read now, kept in
# step by deploy\Deploy-SitCloudJobs.ps1 (Sync-SitPatchKeep) and checked by the scope check below
. (Join-Path $PSScriptRoot 'Test-SitPatchScope.ps1')
$keepImgs = @(Get-SitPatchKeepImages -Auth $auth -ResourceGroupId $rgId -Excluded $(if ($customer) { $script:SitPatchExcludedJobs } else { @() }))
$env = @(
    @{ name = 'AZURE_CLIENT_ID'; value = $id.clientId }, @{ name = 'SIT_RG_ID'; value = $rgId }, @{ name = 'SIT_ACR'; value = $acrName }
    @{ name = 'SIT_PATCH_JOBS'; value = ($jobs -join ',') }, @{ name = 'SIT_PATCH_APP'; value = $apps[0] }
    @{ name = 'SIT_PATCH_MODE'; value = $(if ($customer) { 'customer' } else { 'internal' }) }
    @{ name = 'SIT_SELF_IMAGE'; value = $image }
    @{ name = 'SIT_UPDATER_IMAGEPRUNE'; value = $ImagePrune }
)
if ($keepImgs.Count) { $env += @{ name = 'SIT_PATCH_KEEP'; value = ($keepImgs -join ',') } }
# 1.2.32 review round 1 (A2): the wake is verified as the install's OWN channel kind (Get-SitPatchWakeKind) - a customer's
# channel from its install profile (pro / community); none = 'code'
if ($customer -and "$($inst.Channel)") { $env += @{ name = 'SIT_CHANNEL'; value = "$($inst.Channel)" } }
# the Security image release overview (vendor's install): the job ADDS its step rows to sit.security_releases, nothing else
# (role sit_imagepatch, INSERT only; owner decision c0921405 2026-11-29). A customer's image patch holds no SQL right.
if (-not $customer -and $base.PSObject.Properties['sqlServer'] -and $base.sqlServer -and $base.sqlDatabase) { $env += @{ name = 'SIT_SQL'; value = "$($base.sqlServer)/$($base.sqlDatabase)" } }
if (-not $Manual) { $env += @{ name = 'SIT_WAKE_ACCOUNT'; value = $wakeAccount }, @{ name = 'SIT_WAKE_QUEUE'; value = $wakeQueue } }
# a workload-profile environment needs the profile named; a consumption-only one refuses it
$targetEnv = Invoke-SitRest -Uri "$arm$EnvironmentId`?api-version=2025-01-01" -Auth $auth
$profiled = @($targetEnv.properties.workloadProfiles | Where-Object { $_ }).Count -gt 0
$body = @{
    location = $base.location; tags = @{ product = 'scheduleit'; jobId = 'sit-imagepatch'; purpose = 'image-patch (SEC-PATCH-PIPELINE-1)' }
    identity = @{ type = 'UserAssigned'; userAssignedIdentities = @{ $id.id = @{} } }
    properties = @{ environmentId = $EnvironmentId; configuration = $cfgBlock
        template = @{ containers = @(@{ name = 'imagepatch'; image = $image; env = $env; resources = @{ cpu = 0.25; memory = '0.5Gi' } }) } }
}
if ($profiled) { $body.properties.workloadProfileName = 'Consumption' }
# 2025-01-01: 2024-03-01 DROPS the scale rule's identity (framework pt 8)
$uri = "$arm$rgId/providers/Microsoft.App/jobs/caj-sit-imagepatch?api-version=2025-01-01"
$prevImage = ''; $prevKnown = $true; $have = $null
try { $have = Invoke-SitRest -Uri $uri -Auth $auth; $prevImage = "$($have.properties.template.containers[0].image)" }
catch { if ("$_" -notmatch 'HTTP 404') { $prevKnown = $false; throw "caj-sit-imagepatch cannot be read: $_" } }   # 404 = a first deploy
# the customer trust layer (CUSTOMER-TRUST-LAYER-1 v4 point 5, opt-in; lane l40a): this PUT replaces the job whole - while the
# install setting is set it carries the layer (the Key Vault reference read by id-sit-imagepatch, /mnt/customer-trust,
# SSL_CERT_DIR), so a setup re-run keeps it. Off = nothing added. Through the shared helper only (Add-SitTrustLayer).
$trust = Get-SitTrustSetting -ResourceGroupId $rgId -VaultName "$(if ($base.PSObject.Properties['keyVault']) { $base.keyVault })" -Auth $auth
$tl = Add-SitTrustLayer -Body $body -Name 'caj-sit-imagepatch' -Setting $trust -Identity $id.id -LiveHasLayer:([bool]($have -and (Test-SitTrustLiveLayer -Resource $have)))
$body = $tl.Body; Write-SitLog $tl.Line $tl.Level
if ($tl.Stop) { throw "NOT DONE: $($tl.Line)" }   # B-L3: never a PUT that drops the layer
if ($have -and "$($have.properties.environmentId)" -ne $EnvironmentId) {
    # the move: only when nothing is in flight - no execution of the job runs, and no patched resource is in a proof
    $running = @((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs/caj-sit-imagepatch/executions?api-version=2024-03-01" -Auth $auth).value | Where-Object { "$($_.properties.status)" -in 'Running', 'Processing' })
    if ($running) { throw "caj-sit-imagepatch has $($running.Count) running execution(s) - not moved" }
    $inProof = @(foreach ($n in @($jobs | ForEach-Object { "jobs/$_" }) + @($apps | ForEach-Object { "containerApps/$_" })) {
            $t = (Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/$n`?api-version=2025-01-01" -Auth $auth).tags
            if ($t -and "$($t.'sit-patch-state')" -eq 'proof') { "$n (task $($t.'sit-patch-task'))" } })
    if ($inProof) { throw "a patch is in proof ($($inProof -join ', ')) - not moved" }
    # preflight BEFORE the delete: the target environment exists in the job's region, and this identity may join it
    $envr = Invoke-SitRest -Uri "$arm$EnvironmentId`?api-version=2024-03-01" -Auth $auth
    if (("$($envr.location)" -replace ' ', '') -ne ("$($have.location)" -replace ' ', '')) { throw "the target environment is in $($envr.location), the job in $($have.location) - not moved" }
    $perm = @((Invoke-SitRest -Uri "$arm$EnvironmentId/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" -Auth $auth).value)
    $act = 'Microsoft.App/managedEnvironments/join/action'
    $canJoin = @($perm | Where-Object { @($_.actions | Where-Object { $act -like $_ }).Count -and -not @($_.notActions | Where-Object { $act -like $_ }).Count })
    if (-not $canJoin) { throw "this identity may not join $($EnvironmentId.Split('/')[-1]) (managedEnvironments/join/action) - not moved" }
    # once more right before the delete (narrows the window to seconds)
    if (@((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs/caj-sit-imagepatch/executions?api-version=2024-03-01" -Auth $auth).value | Where-Object { "$($_.properties.status)" -in 'Running', 'Processing' })) { throw 'an execution started meanwhile - not moved' }
    Write-SitLog "moving caj-sit-imagepatch: $($have.properties.environmentId.Split('/')[-1]) -> $($EnvironmentId.Split('/')[-1]) (delete + recreate; nothing in flight; join right read back)" WARN
    Invoke-SitRest -Method DELETE -Uri $uri -Auth $auth | Out-Null
    $gone = $false
    for ($i = 0; $i -lt 30 -and -not $gone; $i++) { Start-Sleep 10; try { Invoke-SitRest -Uri $uri -Auth $auth -MaxRetries 1 | Out-Null } catch { if ("$_" -match 'HTTP 404') { $gone = $true } } }
    if (-not $gone) { throw 'caj-sit-imagepatch did not read back as deleted within 5 min - re-run the deploy' }
    Write-SitLog 'caj-sit-imagepatch deleted (read back 404) - recreating' OK
}
Invoke-SitRest -Method PUT -Uri $uri -Body $body -Auth $auth | Out-Null
for ($i = 0; $i -lt 30; $i++) { $b = Invoke-SitRest -Uri $uri -Auth $auth; if ("$($b.properties.provisioningState)" -notin 'InProgress', 'Updating') { break }; Start-Sleep 10 }
$c = $b.properties.configuration
Write-SitLog "caj-sit-imagepatch read back: $($b.properties.provisioningState), environment $($b.properties.environmentId.Split('/')[-1]), $($c.triggerType), timeout $($c.replicaTimeout) s, image $($b.properties.template.containers[0].image), identity id-sit-imagepatch, mode $(if ($customer) { 'customer' } else { 'internal' }), patches $($jobs -join ', ') + $($apps[0])" $(if ("$($b.properties.provisioningState)" -eq 'Succeeded') { 'OK' } else { 'ERROR' })
if ("$($b.properties.provisioningState)" -ne 'Succeeded' -or "$($b.properties.template.containers[0].image)" -ne $image -or "$($b.properties.environmentId)" -ne $EnvironmentId -or "$($c.replicaTimeout)" -ne '604800' -or "$($c.replicaRetryLimit)" -ne '0' -or ($profiled -and "$($b.properties.workloadProfileName)" -ne 'Consumption')) { throw 'caj-sit-imagepatch did not read back - the registry is not cleaned' }
# the image record (1.2.31 review M1): what the job runs now, read back above, and the base it was built on - this run's build
# context's FROM pin; -SkipBuild = an image built earlier, its base not known here (the heartbeat then leaves the job out)
try {
    $ipBase = if ($SkipBuild) { '' } else { Get-SitDockerfileBase (Get-Content -LiteralPath (Join-Path $repo 'deploy\image-patch\Dockerfile') -Raw) }
    $null = Update-SitImageRecordBlob -Account $base.storageAccount -Auth $auth -Records @(New-SitImageRecord -Repo 'sit-imagepatch' -Tag $Tag -Base $ipBase -Components @('caj-sit-imagepatch') -By 'Deploy-SitImagePatchJob')
    Write-SitLog "image record: caj-sit-imagepatch runs sit-imagepatch:$Tag on $(if ($ipBase) { $ipBase } else { 'a base not known to this deploy (-SkipBuild)' })" OK
} catch { Write-SitLog "image record NOT written ($(("$($_.Exception.Message)" -split "`n")[0])) - the heartbeat may report an earlier image for caj-sit-imagepatch; re-run the deploy" ERROR }
if (-not $Manual) {
    $sc = $c.eventTriggerConfig.scale; $rule = @($sc.rules)[0]
    $et = $c.eventTriggerConfig
    $wakeOk = "$($c.triggerType)" -eq 'Event' -and "$($et.parallelism)" -eq '1' -and "$($et.replicaCompletionCount)" -eq '1' -and
        "$($sc.maxExecutions)" -eq '1' -and "$($sc.minExecutions)" -eq '0' -and "$($sc.pollingInterval)" -eq '30' -and @($sc.rules).Count -eq 1 -and
        "$($rule.type)" -eq 'azure-queue' -and "$($rule.metadata.accountName)" -eq $wakeAccount -and "$($rule.metadata.queueName)" -eq $wakeQueue -and
        "$($rule.metadata.queueLength)" -eq '1' -and "$($rule.identity)" -eq $id.id
    Write-SitLog "wake rule read back: $($c.triggerType), queue $($rule.metadata.accountName)/$($rule.metadata.queueName) length $($rule.metadata.queueLength), max $($sc.maxExecutions), poll $($sc.pollingInterval) s, identity $(if ("$($rule.identity)" -eq $id.id) { 'id-sit-imagepatch' } else { "'$($rule.identity)'" })" $(if ($wakeOk) { 'OK' } else { 'ERROR' })
    if (-not $wakeOk) { throw 'caj-sit-imagepatch: the wake rule did not read back as written - the registry is not cleaned' }
    if ($customer) {
        # the wake queue's three rights (Invardia ruling 2026-12-05: within EVENTS-WAKE-1 / STANDING-PERMISSION-1, a dedicated
        # queue, never a package runner's queue): granted by the base deploy with every other row, READ BACK here
        $qScope = "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)/queueServices/default/queues/sit-imagepatch"
        $qWant = @(Get-SitWakeQueueRights -Rights $rights)
        if ($qWant.Count -ne 3) { throw "the rights file names $($qWant.Count) right(s) on sit-imagepatch for this install - expected the updater's Sender and the job's Processor + Reader" }
        foreach ($q in $qWant) {
            $qp = "$($base.identities.($q.Identity).principalId)"
            if ($qp -notmatch '^[0-9a-fA-F-]{36}$') { throw "$($q.Identity) has no principal id in $($inst.FactsLabel) - run deploy\Deploy-ScheduleITBase.ps1 first" }
            $rdq = [uri]::EscapeDataString("roleName eq '$($q.Role)'")
            $rd = @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$rdq" -Auth $auth).value)
            if ($rd.Count -ne 1) { throw "built-in role '$($q.Role)' not found" }
            if (-not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $qScope -PrincipalId $qp -RoleDefinitionId $rd[0].id -RoleName $q.Role -Auth $auth | Out-Null }
            Write-SitLog "$($q.Identity): $($q.Role) on queue sit-imagepatch (read back) - the wake" OK
        }
    }
}
# the image patch's OWN rights on the jobs and the app it patches (built-in roles only; the install's rights file as
# Get-SitInstallRights gives it - never caj-sit-support). Deploy-ScheduleITBase grants the same assignments (same names) on
# every run; they are made here too because a first install creates the jobs and the app AFTER the base. Read back.
$ipP = "$($id.principalId)"
if ($ipP -notmatch '^[0-9a-fA-F-]{36}$') { throw "id-sit-imagepatch has no principal id in $($inst.FactsLabel) - run deploy\Deploy-ScheduleITBase.ps1 first" }
$want = @(foreach ($j in $jobs) { foreach ($rn in @(Get-SitJobScopedRights -Rights $rights -Role 'image-patch' -Job $j)) { [pscustomobject]@{ Scope = "$rgId/providers/Microsoft.App/jobs/$j"; Role = $rn; What = $j } } }) +
    @(foreach ($a in $apps) { foreach ($rn in @(Get-SitAppScopedRights -Rights $rights -Role 'image-patch' -App $a)) { [pscustomobject]@{ Scope = "$rgId/providers/Microsoft.App/containerApps/$a"; Role = $rn; What = $a } } })
# 1.2.31 (f), owner decision a5491fd1 (2026-12-07): the ONE right on ITS OWN job - the self-update from a signed release (GET +
# PUT of its own definition, only the image changed). A customer install; granted now the job exists, read back below.
$selfRights = @(Get-SitJobScopedRights -Rights $rights -Role 'image-patch' -Job 'caj-sit-imagepatch')
if ($customer -and ($selfRights -join ',') -ne 'Container Apps Jobs Contributor') { throw "the rights file gives id-sit-imagepatch '$($selfRights -join ', ')' on caj-sit-imagepatch - expected exactly Container Apps Jobs Contributor (owner decision a5491fd1)" }
$want += @(foreach ($rn in $selfRights) { [pscustomobject]@{ Scope = "$rgId/providers/Microsoft.App/jobs/caj-sit-imagepatch"; Role = $rn; What = 'caj-sit-imagepatch (its own job: the self-update, owner decision a5491fd1)' } })
foreach ($w in $want) {
    if ($w.Role -notin $script:SitPatchRolesAllowed) { throw "role image-patch names '$($w.Role)' on $($w.What) - only the ruled built-in roles are granted (Invardia ruling 2026-12-05)" }
    $exists = try { Invoke-SitRest -Uri "$arm$($w.Scope)?api-version=2025-01-01" -Auth $auth } catch { $null }
    if (-not $exists) { Write-SitLog "id-sit-imagepatch: $($w.Role) on $($w.What) skipped - it does not exist (yet)" WARN; continue }
    $rdq = [uri]::EscapeDataString("roleName eq '$($w.Role)'")
    $rd = @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$rdq" -Auth $auth).value)
    if ($rd.Count -ne 1) { throw "built-in role '$($w.Role)' not found" }
    $an = Get-SitRoleAssignmentName -Scope $w.Scope -PrincipalId $ipP -Role $w.Role
    try { Invoke-SitRest -Method PUT -Uri "$arm$($w.Scope)/providers/Microsoft.Authorization/roleAssignments/$an`?api-version=2022-04-01" -Auth $auth -Body @{ properties = @{ roleDefinitionId = $rd[0].id; principalId = $ipP; principalType = 'ServicePrincipal' } } | Out-Null }
    catch { if ("$_" -notmatch 'RoleAssignmentExists') { throw } }
    if (-not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $w.Scope -PrincipalId $ipP -RoleDefinitionId $rd[0].id -RoleName $w.Role -Auth $auth | Out-Null }
    Write-SitLog "id-sit-imagepatch: $($w.Role) on $($w.What) (read back)" OK
}
# the updater holds NO right that can change the image patch job (Invardia ruling 2026-12-05 point 2): read back on every
# deploy. ARM's list includes the inherited assignments - the updater's Reader on the resource group (1.2.33, owner decision
# ebf4ff4a) reads only and is not counted; anything made on the job itself, or any other inherited role, is (1.2.34 hotfix)
$updP = "$($base.identities.'id-sit-updater'.principalId)"
if ($updP -match '^[0-9a-fA-F-]{36}$') {
    $jobScope = "$rgId/providers/Microsoft.App/jobs/caj-sit-imagepatch"
    $listed = @((Invoke-SitRest -Uri "$arm$jobScope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$([uri]::EscapeDataString("principalId eq '$updP'"))" -Auth $auth).value)
    $onJob = @(Select-SitRightsThatChange -Assignments $listed -Scope $jobScope -PrincipalId $updP)
    if ($onJob.Count) {
        # 1.2.34 release review follow-up: name each assignment's id, its role NAME (read from its role definition) and scope,
        # and the ready-to-run removal (Format-SitRoleAssignmentRemoval, deploy/SitInstall.ps1)
        $roleNames = @{}
        foreach ($rdId in @($onJob | ForEach-Object { "$($_.properties.roleDefinitionId)" } | Where-Object { $_ } | Select-Object -Unique)) {
            try { $roleNames[($rdId -split '/')[-1].ToLowerInvariant()] = "$((Invoke-SitRest -Uri "$arm$($rdId)?api-version=2022-04-01" -Auth $auth).properties.roleName)" } catch { }
        }
        throw "id-sit-updater holds $($onJob.Count) role assignment(s) on caj-sit-imagepatch - it must hold none (Invardia ruling 2026-12-05); remove them:`n$(@(Format-SitRoleAssignmentRemoval -Assignments $onJob -RoleNames $roleNames) -join "`n")"
    }
    Write-SitLog "id-sit-updater holds no right that can change caj-sit-imagepatch (read back; $($listed.Count - $onJob.Count) inherited read-only)" OK
}

# IMAGE-PRUNE (1.2.33; owner FINAL 2026-11-16 "we agreed NOT to keep 1 previous, only the current"; Invardia 2026-11-27:
# old images are Defender noise): the job's own repository keeps what runs (the job just read back on $image) + a pending
# self-update image, with their referrers - the SAME keep rule as the job's (Get-SitImageKeepPlan), read back.
# deploy/SitImagePrune.ps1: no new right (an ACR run deletes; pull reads through RAW-TOKEN-1's one registry token exchange)
if (-not $SkipBuild -or $prevImage -ne $image) {
    if (-not $prevKnown) { Write-SitLog "the job deployed, but its previous image could not be read - the registry is NOT cleaned (re-run to clean)" WARN }
    else {
        . (Join-Path $PSScriptRoot 'SitImagePrune.ps1')
        $pruned = @(Invoke-SitDeployImagePrune -Registry "$($base.registry)" -AcrId $acrId -RgId $rgId -Facts $base -Auth $auth -New ([ordered]@{ 'sit-imagepatch' = $Tag }))
        # a prune never fails a deploy (deploy/SitImagePrune.ps1; 1.2.33 release review round 1, minor 1): said as a WARN
        if (@($pruned | Where-Object { -not $_.Ok -and -not $_.Skipped }).Count) { Write-SitLog "the job deployed; the registry is NOT clean yet (the next deploy or the image patch job prunes again): $(@($pruned | ForEach-Object Line) -join '; ')" WARN }
    }
}
# the scope check (1.2.16; per install since 1.2.23): the deployed job, the rights file and every job / app that runs our images must agree
$scope = @(Test-SitPatchScopeLive -Auth $auth -Repo $repo -Install $inst)
if ($scope.Count) { $scope | ForEach-Object { Write-SitLog "PATCH SCOPE: $_" ERROR }; throw "caj-sit-imagepatch deployed, but its scope is NOT in step ($($scope.Count) finding(s)) - fix it before the next patch, or its clean-up deletes an image a job runs" }
Write-SitLog 'patch scope OK: caj-sit-imagepatch covers every job and app that runs our images' OK
