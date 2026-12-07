#Requires -Version 7.2
<#
  Invoke-SitPackageRun.ps1 -- runs an APPROVED script package in a container (script packages part 3; owner yes
  2026-11-27: 0.5 vCPU / 1 GiB). The cloud runner (cloud/runner/Invoke-SitCloudJob.ps1) starts it as the job's script
  and keeps the run record + live log; this script only decides WHAT runs and runs it:

    1. the job comes from the job list by SIT_JOB_ID (set per container job by the deploy) - never from a message
    2. its one task must be a 'package' task; the job's rights profile (job.cloud.profile) must be SIT_PKG_PROFILE,
       the profile this container job's identity was built for
    3. Initialize-SitPackageRun -Target container: the newest READY approved version, whose manifest allows 'container'
       and asks for exactly this profile; unpacked into the run's own temp folder and checked again there
    4. the package runs as uid 65534 (nobody) with a CLEARED environment - no managed-identity endpoint or header, no token
       (owner 2026-11-27, 'Separate user in container'); ScheduleIT.Common + its libraries load in FullLanguage, the package in
       ConstrainedLanguage (the bootstrap); the exit code is the package's. The image sit-pkgrun starts as root for this.

  Environment: SIT_JOB_ID, SIT_PKG_PROFILE, SIT_SQL, AZURE_CLIENT_ID (the profile's identity), SIT_RUN_PARAMS (JSON, the
  run's parameters: Run with options, or the shared runner's message). Arguments: SIT_ARGS as -Name value pairs.
  ADMIN-UX-1 phase 4 (from the shared runner): SIT_RUN_DRYRUN=1 = a dry run (prepared with -DryRun; SIT_DRYRUN=1 reaches
  the package's process only). SIT_TEST_PACKAGE / SIT_TEST_VERSION / SIT_TEST_BY = the author's test run: no job in the
  job list; the version is read from sit.vPackageTestCandidates and Test-SitTestRunRequest is checked again here, before
  anything is unpacked, on the runner without rights only.
  Run parameters (ADMIN-UX-1 phase 3 fix: they were dropped before the package): from SIT_ARGS and SIT_RUN_PARAMS, only
  what the job declares with an allowed value (Test-SitRunParams, the server runner's rule), then passed to the package
  as named parameters and SIT_PARAM_<NAME> (New-SitIsolationCommand).
#>
$ErrorActionPreference = 'Stop'
# the image's layout (/app/jobs/sit, /app/ScheduleIT*) or the repo's (cloud/jobs/sit, src/ScheduleIT*) - the tests run it from the repo
$modRoot = @((Join-Path $PSScriptRoot '../..'), (Join-Path $PSScriptRoot '../../../src')) | Where-Object { Test-Path (Join-Path $_ 'ScheduleIT.Common/ScheduleIT.Common.psm1') } | Select-Object -First 1
if (-not $modRoot) { throw 'ScheduleIT.Common not found next to the job code' }
Import-Module (Join-Path $modRoot 'ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $modRoot 'ScheduleIT/ScheduleIT.psm1') -Force
$auth = if ($env:AZURE_CLIENT_ID) { New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID } else { @{ Kind = 'Auto' } }
$jobId = $env:SIT_JOB_ID; $rp = $env:SIT_PKG_PROFILE
if ($jobId -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw 'SIT_JOB_ID is not a job id' }
if ($rp -notmatch '^[a-z][a-z0-9-]{1,30}$') { throw 'SIT_PKG_PROFILE is not a rights profile name' }

$dryRun = $env:SIT_RUN_DRYRUN -eq '1'   # phase 4: set by the shared runner for a dry-run message (never SIT_DRYRUN here)
$testRow = $null
if ($env:SIT_TEST_PACKAGE) {
    # an author-only TEST RUN (phase 4): no job in the job list - exactly the named checked version that waits for approval,
    # checked AGAIN here (Test-SitTestRunRequest) before anything is unpacked; its earlier test runs are counted without this one
    if ($dryRun) { throw 'a test run is not a dry run - run refused' }
    $msg = @{ test = $true; package = "$env:SIT_TEST_PACKAGE"; version = "$env:SIT_TEST_VERSION"; requestedBy = "$env:SIT_TEST_BY" }
    $why = Test-SitTestRunMessage -Message $msg -RightsProfile $rp; if ($why) { throw "test run refused: $why" }
    if ($jobId -cne (Get-SitTestRunJobId -PackageId $msg.package -Version $msg.version)) { throw 'SIT_JOB_ID is not the test-run id of this version - run refused' }
    $testRow = Get-SitPackageTestCandidate -PackageId $msg.package -Version $msg.version -Auth $auth
    if (-not $testRow) { throw "test run refused: $($msg.package) $($msg.version) is not a checked version that waits for approval and runs in a container without rights" }
    # every test run of a version has the same run id (Get-SitTestRunId): only THIS run's record (day + id) is not counted
    $prev = @(Get-SitTableEntity -Account $env:SIT_STORAGE -Table runs -Filter "JobId eq '$jobId'" -Auth $auth | Where-Object { -not ($_.PartitionKey -eq $env:SIT_RUN_PK -and $_.RowKey -eq $env:SIT_RUN_ID) }).Count
    if ($env:SIT_RUN_ID -cne (Get-SitTestRunId -PackageId $msg.package -Version $msg.version)) { throw 'SIT_RUN_ID is not the test-run id of this version - run refused' }
    $why = Test-SitTestRunRequest -Request $msg -Version $testRow -Decisions @() -RunnerProfile $rp -PreviousTestRuns $prev
    if ($why) { throw "test run refused: $why" }
    $job = @{ id = $jobId; timeoutMinutes = [int]($env:SIT_TIMEOUT_MIN ?? 30); policy = @{} }   # no run parameters: a test run has none
    $t = @{ package = $msg.package; version = $msg.version }
} else {
    $list = Read-SitJobListBlob -Account $env:SIT_STORAGE -Auth $auth -AsHashtable
    $job = @($list.jobs) | Where-Object { $_.id -eq $jobId -and $_.runner -eq 'cloud' } | Select-Object -First 1
    if (-not $job) { throw "'$jobId' is not a cloud job in the job list" }
    $tasks = @($job.tasks)
    if ($tasks.Count -ne 1 -or $tasks[0].type -ne 'package') { throw "$jobId is not a package job (one task of type 'package')" }
    if ("$($job.cloud.profile)" -cne $rp) { throw "$jobId runs rights profile '$($job.cloud.profile)', this container job is built for '$rp'" }
    $t = $tasks[0]
}
# the run's parameters: SIT_ARGS (-Name value pairs, from Invoke-SitCloudJob) and SIT_RUN_PARAMS; allow-listed by the job
$runParams = [ordered]@{}
for ($i = 0; $i -lt $args.Count; $i++) {
    $a = "$($args[$i])"
    if ($a -notmatch '^-([A-Za-z][A-Za-z0-9_]{0,31})$' -or $i + 1 -ge $args.Count) { throw "SIT_ARGS: '$a' is not -Name value - run refused" }
    $runParams[$Matches[1]] = "$($args[$i + 1])"; $i++
}
if ($env:SIT_RUN_PARAMS) {
    # (not $rp: that holds the rights profile - review 1.2.16 M1)
    $rpJson = $env:SIT_RUN_PARAMS | ConvertFrom-Json -AsHashtable
    if ($rpJson -isnot [System.Collections.IDictionary]) { throw 'SIT_RUN_PARAMS is not a JSON object - run refused' }
    foreach ($k in $rpJson.Keys) { $runParams["$k"] = [string]$rpJson[$k] }
}
$why = Test-SitRunParams -Job $job -Params $runParams
if ($why) { throw "$why - run refused" }

# phase 4: a dry run is prepared with -DryRun (refused for a version without "supportsDryRun": true); Invoke-SitIsolatedPackage
# then sets SIT_DRYRUN=1 on the PACKAGE's process only. A test run gets the checked version row instead of an approved one.
$runId = ($env:CONTAINER_APP_JOB_EXECUTION_NAME ?? [guid]::NewGuid().ToString('N')) -replace '[^A-Za-z0-9._-]', '-'
$r = Initialize-SitPackageRun -PackageId $t.package -Version $t.version -WorkRoot (Join-Path ([IO.Path]::GetTempPath()) 'sit-work') -RunId $runId -Target container -RightsProfile $rp -JobTimeoutMinutes ([int]$job.timeoutMinutes) -Auth $auth -DryRun:$dryRun -TestCandidate $testRow
if ($dryRun) { Write-SitLog 'DRY RUN: reads run, every change through ScheduleIT.Common is only recorded (PLANNED CHANGE lines)' }
if ($testRow) { Write-SitLog "TEST RUN of $($t.package) $($t.version) for $env:SIT_TEST_BY: not approved, without rights, never scheduled" WARN }
try {
    foreach ($w in $r.Waiting) { Write-SitLog "package $($t.package) $w - the newest ready version runs instead" WARN }
    # profile 'none' has no Key Vault right, and the package runs without any token (isolation): a secret cannot reach it
    if ($r.SecretRefs.Count) { throw "needs input: a secret reference needs a rights profile with Key Vault access; profile '$rp' has none" }
    # a rights profile with rights (ADMIN-UX-1 phase 3): the package gets a token for ONLY the APIs the rights file names for
    # it (sharedRunner.tokens: Graph or Azure Resource Manager) - never the identity endpoint, a Storage, SQL or Key Vault token
    $rf = @('/app/sit-identity-rights.json', (Join-Path $PSScriptRoot '../../../deploy/sit-identity-rights.json')) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $prof = if ($rf) { Get-SitRightsProfiles -Rights (Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json) | Where-Object Name -ceq $rp }
    if (-not $prof) { throw "rights profile '$rp' is not in the rights file - run refused" }
    $tokens = @(foreach ($res in $prof.Tokens) {
        $tk = Get-SitAccessToken -Resource $res -Auth $auth
        $exp = Get-SitJwtExpiry $tk; if ($exp -le 0) { $exp = [DateTimeOffset]::UtcNow.AddMinutes(50).ToUnixTimeSeconds() }
        [ordered]@{ resource = $res; token = $tk; expiresOn = $exp } })
    $r | Add-Member -NotePropertyName Tokens -NotePropertyValue $tokens -Force
    if ($tokens) { Write-SitLog "rights profile $rp`: the package gets a token for $(@($prof.Tokens) -join ', ') only" }
    Write-SitLog "package $($t.package) $($r.Version) (hash $($r.PackageHash.Substring(0, 12)), $(if ($r.Test) { 'NOT approved: the author''s test run' } else { "approved by $($r.ApprovedBy)" })$(if ($r.SingleAdmin) { ', single-admin mode' }))$(if ($r.LibraryInfo) { " with $($r.LibraryInfo -join ', ')" }) - profile $rp, re-checked, ConstrainedLanguage, as uid 65534 with a cleared environment$(if ($runParams.Count) { "; parameters $(@($runParams.Keys) -join ', ')" })"
    # the log never shows a token (review 1.2.16 M1): every token handed to the package (the token file's contents) and
    # every token this process obtained (ScheduleIT.Common's cache: the runner's own Storage / SQL ones too) is masked
    # in each line BEFORE it reaches the cloud runner's log - as the server runner masks job secrets (Hide)
    $cached = @(& (Get-Module ScheduleIT.Common) { @($script:TokenCache.Values | ForEach-Object { $_.Token }) })
    $mask = @(Get-SitMaskValues -Tokens (@($tokens | ForEach-Object { $_.token }) + $cached))
    $onLine = { param($l) [Console]::Out.WriteLine((Protect-SitLogLine -Line $l -Mask $mask)) }   # runs in this script's scope: sees $mask
    $code = Invoke-SitIsolatedPackage -Run $r -Common (Join-Path $modRoot 'ScheduleIT.Common/ScheduleIT.Common.psm1') -RunParams $runParams -OnLine $onLine   # to the cloud runner's log, masked; never into $code
} finally {
    Remove-Item -LiteralPath $r.Dir -Recurse -Force -ErrorAction SilentlyContinue
}
exit $code
