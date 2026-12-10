#Requires -Version 7.2
<#
  Test-SitPatchScope.ps1 -- the image patch's scope must be EVERY container job and app that runs one of our images
  (REQUIREMENTS 1.2.16 item; 2026-12-02: caj-sit-events was in the rights file but not in the deployed SIT_PATCH_JOBS, so
  caj-sit-imagepatch did not patch it and its registry clean-up deleted the image it ran).

  caj-sit-imagepatch cannot list the resource group (it has rights on named resources only), so the check runs where the
  deploy identity can: at the end of every deploy that creates or changes a container job (Deploy-SitCloudJobs,
  Deploy-SitImagePatchJob), and by hand. Three lists must agree:
    1. the rights file: role image-patch's 'Container Apps Jobs Contributor@<caj>/<job>' + 'Container Apps Contributor@<ca>/<app>'
    2. the DEPLOYED caj-sit-imagepatch: its env SIT_PATCH_JOBS + SIT_PATCH_APP
    3. the resource group: every Container Apps job / app whose image is in this install's registry (but the patch job itself)
  Any difference is a finding; the caller throws (a patch that misses a job would delete the image that job runs).

  . deploy\Test-SitPatchScope.ps1                         # the functions only
  pwsh -File deploy\Test-SitPatchScope.ps1 -Check         # the live check (the install's Support app); exit 1 on drift
#>
[CmdletBinding()]
param([switch]$Check, [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$CheckInstall = 'internal', [string]$CheckReason = 'ScheduleIT: image patch scope check')
. (Join-Path $PSScriptRoot 'SitInstall.ps1')   # which install (-Install; default internal)

function Get-SitPatchScopeFromRights($Rights) {
    $role = @($Rights.roles | Where-Object role -eq 'image-patch')[0]
    if (-not $role) { throw 'the rights file has no role image-patch' }
    [pscustomobject]@{
        # never caj-sit-imagepatch: its right on itself is the self-update's (1.2.31, owner decision a5491fd1), it never patches itself
        Jobs = @($role.rights.azure | ForEach-Object { "$_" -replace '\s*\[[^\]]*\]\s*$', '' } | Where-Object { $_ -match '^Container Apps Jobs Contributor@<caj>/(caj-sit-[a-z0-9-]+)$' } | ForEach-Object { $Matches[1] } | Where-Object { $_ -ne 'caj-sit-imagepatch' } | Sort-Object -Unique)
        Apps = @($role.rights.azure | Where-Object { $_ -match '^Container Apps Contributor@<ca>/(ca-sit-[a-z0-9-]+)$' } | ForEach-Object { $Matches[1] } | Sort-Object -Unique)
    }
}

function Get-SitPatchScopeDrift {
    # -Rights  = Get-SitPatchScopeFromRights;  -DeployedJobs / -DeployedApp = the patch job's env (SIT_PATCH_JOBS split, SIT_PATCH_APP);
    # -InRg    = @{ name; kind = 'jobs' | 'containerApps'; image } for every job / app in the resource group;
    # -Registry = this install's registry host (e.g. acrsit1234.azurecr.io). Returns the findings (strings); none = in step.
    # -Excluded = the jobs the image patch may NEVER hold a right on (a customer's caj-sit-support, Invardia ruling
    #             2026-12-05): they run our image, so the clean-up must KEEP what they run - -DeployedKeep (the patch job's
    #             SIT_PATCH_KEEP) must name exactly their images; a right on one of them is a finding.
    param([Parameter(Mandatory)]$Rights, [string[]]$DeployedJobs, [string]$DeployedApp, [object[]]$InRg, [Parameter(Mandatory)][string]$Registry,
          [string[]]$Excluded = @(), [string[]]$DeployedKeep = @())
    $f = [System.Collections.Generic.List[string]]::new()
    $dj = @($DeployedJobs | Where-Object { $_ } | Sort-Object -Unique)
    foreach ($j in $Rights.Jobs) { if ($j -notin $dj) { $f.Add("$j is in the rights file but NOT in the deployed SIT_PATCH_JOBS (re-deploy caj-sit-imagepatch)") } }
    foreach ($j in $dj) { if ($j -notin $Rights.Jobs) { $f.Add("$j is in the deployed SIT_PATCH_JOBS but not in the rights file") } }
    foreach ($j in @(@($Rights.Jobs) + @($dj) | Where-Object { $_ -in $Excluded } | Sort-Object -Unique)) { $f.Add("$j must never be in the image patch's scope (Invardia ruling 2026-12-05) - remove it") }
    if ("$DeployedApp" -ne "$(@($Rights.Apps)[0])") { $f.Add("the deployed SIT_PATCH_APP is '$DeployedApp', the rights file says '$(@($Rights.Apps)[0])'") }
    $reg = $Registry.ToLowerInvariant().TrimEnd('/') + '/'
    $dk = @($DeployedKeep | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    $needKeep = [System.Collections.Generic.List[string]]::new()
    foreach ($r in @($InRg | Where-Object { $_ })) {
        if ($r.name -eq 'caj-sit-imagepatch') { continue }                       # it patches the others, never itself
        if (-not "$($r.image)".ToLowerInvariant().StartsWith($reg)) { continue }  # not one of our images
        if ($r.kind -ne 'containerApps' -and $r.name -in $Excluded) { $needKeep.Add("$($r.image)"); if ("$($r.image)" -notin $dk) { $f.Add("$($r.name) (never patched) runs $($r.image), but the patch job's SIT_PATCH_KEEP does not keep it - its clean-up would delete it (re-run Deploy-SitCloudJobs or Deploy-SitImagePatchJob)") }; continue }
        $in = if ($r.kind -eq 'containerApps') { $r.name -in $Rights.Apps } else { $r.name -in $Rights.Jobs }
        if (-not $in) { $f.Add("$($r.name) runs $($r.image) but the image patch does not cover it (add it to role image-patch in deploy/sit-identity-rights.json, re-run Deploy-ScheduleITBase, then Deploy-SitImagePatchJob)") }
    }
    foreach ($k in $dk) { if ($k -notin $needKeep) { $f.Add("the patch job's SIT_PATCH_KEEP names $k, which no excluded job runs (re-run Deploy-SitCloudJobs or Deploy-SitImagePatchJob)") } }
    @($f)
}

function Split-SitPatchScopeDrift {
    <# RERUN-PATCH-SCOPE (1.2.45; a customer install re-run 2026-12-10): a customer install's re-run deploys the cloud jobs BEFORE it
       redeploys caj-sit-imagepatch, so the patch job's env may still carry an earlier deploy's list (a vendor-only
       caj-sit-pkg-proof). Deploy-SitImagePatchJob re-writes SIT_PATCH_JOBS / SIT_PATCH_APP / SIT_PATCH_KEEP from the rights
       file and the excluded jobs' images, then ends with its own scope check (a hard stop). This splits the findings:
         Stop     = the drift that is STILL there once the env is what Deploy-SitImagePatchJob writes (a job that runs our image
                    outside the rights file, an excluded job in the rights file, ...): never fixed by that step - a stop now
         Deferred = the rest: only the patch job's env is stale, and the image patch job step that follows fixes it
       Same parameters as Get-SitPatchScopeDrift. -> [pscustomobject]@{ Stop; Deferred } #>
    param([Parameter(Mandatory)]$Rights, [string[]]$DeployedJobs, [string]$DeployedApp, [object[]]$InRg, [Parameter(Mandatory)][string]$Registry,
          [string[]]$Excluded = @(), [string[]]$DeployedKeep = @())
    $all = @(Get-SitPatchScopeDrift -Rights $Rights -DeployedJobs $DeployedJobs -DeployedApp $DeployedApp -InRg $InRg -Registry $Registry -Excluded $Excluded -DeployedKeep $DeployedKeep)
    # what Deploy-SitImagePatchJob writes: the rights file's jobs + app, and what the excluded jobs run (Get-SitPatchKeepImages)
    $keepAfter = @($InRg | Where-Object { $_ -and $_.kind -ne 'containerApps' -and $_.name -in $Excluded } | ForEach-Object { "$($_.image)" } | Where-Object { $_ } | Sort-Object -Unique)
    $stop = @(Get-SitPatchScopeDrift -Rights $Rights -DeployedJobs @($Rights.Jobs) -DeployedApp "$(@($Rights.Apps)[0])" -InRg $InRg -Registry $Registry -Excluded $Excluded -DeployedKeep $keepAfter)
    [pscustomobject]@{ Stop = @($stop); Deferred = @($all | Where-Object { $_ -notin $stop }) }
}

function Get-SitPatchKeepImages {
    # what the jobs the image patch may never touch run now (a customer's caj-sit-support): the images its clean-up keeps
    param([Parameter(Mandatory)]$Auth, [Parameter(Mandatory)][string]$ResourceGroupId, [string[]]$Excluded = @())
    @($(foreach ($n in @($Excluded | Where-Object { $_ })) {
        $x = try { Invoke-SitRest -Uri "https://management.azure.com$ResourceGroupId/providers/Microsoft.App/jobs/$n`?api-version=2025-01-01" -Auth $Auth } catch { if ("$_" -match 'HTTP 404') { $null } else { throw } }
        if ($x) { "$($x.properties.template.containers[0].image)" }
    }) | Where-Object { $_ } | Sort-Object -Unique)
}

function Sync-SitPatchKeep {
    <# A customer deploy that changed an excluded job's image (Deploy-SitCloudJobs re-deploys caj-sit-support) brings the
       patch job's SIT_PATCH_KEEP in step: ONE PATCH of the job's container env (nothing else), read back. No patch job yet
       (a first install deploys it after the cloud jobs) = nothing to do. -> the line said #>
    param([Parameter(Mandatory)]$Auth, [Parameter(Mandatory)][string]$ResourceGroupId, [string[]]$Excluded = @())
    $u = "https://management.azure.com$ResourceGroupId/providers/Microsoft.App/jobs/caj-sit-imagepatch?api-version=2025-01-01"
    $pj = try { Invoke-SitRest -Uri $u -Auth $Auth } catch { if ("$_" -match 'HTTP 404') { return 'caj-sit-imagepatch is not deployed yet - Deploy-SitImagePatchJob writes what it keeps' } else { throw } }
    $want = (@(Get-SitPatchKeepImages -Auth $Auth -ResourceGroupId $ResourceGroupId -Excluded $Excluded) -join ',')
    $t = $pj.properties.template | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
    $envs = [System.Collections.Generic.List[object]]::new(); foreach ($e in @($t.containers[0].env)) { if ($e.name -ne 'SIT_PATCH_KEEP') { $envs.Add($e) } }
    $have = "$(@($pj.properties.template.containers[0].env | Where-Object name -eq 'SIT_PATCH_KEEP')[0].value)"
    if ($have -eq $want) { return "the patch job keeps what the excluded jobs run ($(if ($want) { $want } else { 'nothing' }))" }
    if ($want) { $envs.Add(@{ name = 'SIT_PATCH_KEEP'; value = $want }) }
    $t.containers[0].env = @($envs); $t.Remove('revisionSuffix')
    Invoke-SitRest -Method PATCH -Uri $u -Auth $Auth -Body @{ properties = @{ template = $t } } | Out-Null
    $rb = "$(@((Invoke-SitRest -Uri $u -Auth $Auth).properties.template.containers[0].env | Where-Object name -eq 'SIT_PATCH_KEEP')[0].value)"
    if ($rb -ne $want) { throw "caj-sit-imagepatch's SIT_PATCH_KEEP reads back '$rb', not '$want'" }
    "caj-sit-imagepatch now keeps $(if ($want) { $want } else { 'nothing extra' }) (was '$have'; read back)"
}

function Test-SitPatchScopeLive {
    # the live check with the deploy identity ($Auth); returns the findings. -Install: the install's profile
    # (deploy\SitInstall.ps1), default the internal install. -Split (RERUN-PATCH-SCOPE, 1.2.45): returns
    # Split-SitPatchScopeDrift's { Stop; Deferred } instead - only for a caller that deploys caj-sit-imagepatch next.
    # -Removed (1.2.45 review B-L4, lane l47b): the jobs THIS run deleted and read back as gone (supportQuery on -> off deletes
    # caj-sit-support-query): the resource group's job LIST may still show one for a while after its GET answers 404, and it
    # must never count - its image needs no keeping. A removed job still NAMED in the patch job's SIT_PATCH_JOBS is said (WARN)
    # and left out (the patch job skips a job that does not exist; Deploy-SitImagePatchJob re-writes the list)
    param([Parameter(Mandatory)]$Auth, [Parameter(Mandatory)][string]$Repo, $Install, [switch]$Split, [string[]]$Removed = @())
    if (-not $Install) { $Install = Get-SitInstallProfile -Install internal -Repo $Repo }
    $gone = @($Removed | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    $base = Read-SitInstallFacts $Install
    $rights = Get-SitPatchScopeFromRights (Get-SitInstallRights -Profile $Install -Rights (Get-Content (Join-Path $Repo 'deploy\sit-identity-rights.json') -Raw | ConvertFrom-Json))
    $arm = 'https://management.azure.com'
    $rgId = "/subscriptions/$($base.subscriptionId)/resourceGroups/$($base.resourceGroup)"
    $inRg = @(foreach ($k in 'jobs', 'containerApps') {
            foreach ($x in @((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/$k`?api-version=2025-01-01" -Auth $Auth).value)) {
                if ($k -eq 'jobs' -and "$($x.name)" -in $gone) { continue }   # deleted by this run (read back 404): never counted
                [pscustomobject]@{ name = $x.name; kind = $k; image = "$($x.properties.template.containers[0].image)"; env = @($x.properties.template.containers[0].env) }
            }
        })
    $pj = @($inRg | Where-Object name -eq 'caj-sit-imagepatch')[0]
    if (-not $pj) {
        $none = 'caj-sit-imagepatch is not deployed: nothing patches the images'
        if ($Split) { return [pscustomobject]@{ Stop = @($none); Deferred = @() } }
        return @($none)
    }
    $envv = { param($n) "$(@($pj.env | Where-Object name -eq $n)[0].value)" }
    # a customer's caj-sit-support is never patched (Invardia ruling 2026-12-05): kept by the clean-up instead
    $excl = if ($Install.Kind -ne 'internal') { @($script:SitPatchExcludedJobs) } else { @() }
    $dj = @((& $envv 'SIT_PATCH_JOBS') -split ',' | Where-Object { $_ })
    foreach ($g in @($dj | Where-Object { $_ -in $gone })) { Write-SitLog "patch scope: $g was deleted by this run but caj-sit-imagepatch's SIT_PATCH_JOBS still names it - the patch job skips a job that does not exist ('not patched'); deploy\Deploy-SitImagePatchJob.ps1 re-writes the list" WARN }
    $da = @{ Rights = $rights; DeployedJobs = @($dj | Where-Object { $_ -notin $gone }); DeployedApp = (& $envv 'SIT_PATCH_APP'); InRg = $inRg; Registry = $base.registry
        Excluded = $excl; DeployedKeep = ((& $envv 'SIT_PATCH_KEEP') -split ',') }
    if ($Split) { return (Split-SitPatchScopeDrift @da) }
    Get-SitPatchScopeDrift @da
}

if ($Check) {
    $ErrorActionPreference = 'Stop'
    $repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
    $inst = Get-SitInstallProfile -Install $CheckInstall -Repo $repo
    $auth = (Get-SitInstallAuth -Profile $inst -Reason $CheckReason).Auth
    $f = @(Test-SitPatchScopeLive -Auth $auth -Repo $repo -Install $inst)
    if ($f.Count) { $f | ForEach-Object { Write-SitLog "PATCH SCOPE: $_" ERROR }; exit 1 }
    Write-SitLog 'PATCH SCOPE OK: the image patch covers every job and app that runs one of our images' OK
}
