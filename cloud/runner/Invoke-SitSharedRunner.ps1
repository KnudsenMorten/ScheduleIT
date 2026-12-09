#Requires -Version 7.2
<#
  Invoke-SitSharedRunner.ps1 -- the SHARED Azure runner of one rights profile (ADMIN-UX-1 phase 3; framework
  SHARED-AZURE-RUNNER-1 + RIGHTS-PROFILES-1, owner 2026-12-01). The command of caj-sit-pkg-<profile> (image sit-pkgrun, as
  root: the package itself runs as uid 65534 with a cleared environment, exactly as in a per-job package container).

  Event-triggered: the azure-queue scale rule on sit-pkg-<profile> (visible messages only) starts one execution per message.
  One execution:
    1. takes ONE message, hidden for the longest run + 15 min (no right to change a message is needed)
    2. checks it against the job list (Test-SitRunMessage): the job runs on this runner and profile, the run id is the one its
       (job, start) gives, a scheduled start is one of the job's schedule's times, the job is active, no maintenance window,
       not more than an hour late; parameters only on a manual run, allow-listed by the job. A refused message is DELETED
       (it would only be refused again) and logged - nothing runs
    3. one run of a job at a time: a run of the same job that is still alive (heartbeat within 3 min) -> skipped, deleted
    4. runs it through the cloud runner (Invoke-SitCloudJob.ps1, in this process): the run record is INSERTED first (the
       claim; a second run of the same slot exits 75 and runs nothing), the job's own timeout, live log, final record
    5. reads the run record back: final -> the message is deleted. A record left Running (the run was cut off) is closed
       as Failed first, then the message is deleted - never before the record is written.
  ADMIN-UX-1 phase 4, wired here:
    * a DRY RUN message (a manual start with dryRun: true, from a 'dryrun' command) runs like a manual start with
      SIT_RUN_DRYRUN=1: the package runner prepares it with -DryRun (refused for a version without supportsDryRun) and
      only the PACKAGE's process gets SIT_DRYRUN=1. The run record says DryRun.
    * a TEST RUN message ({ test, package, version, requestedBy }, from the portal's author-only 'test-run' command) is
      taken only by the runner WITHOUT rights (profile none), after Test-SitTestRunRequest on the version as read from
      sit.vPackageTestCandidates. Never scheduled; recorded under the job id test-<hash of package@version> with Trigger
      'test' and Test = true; one per version.
  1.2.22 (framework ONE-SENDER-1 point 5): a SCOPE CHECK message ({ scopeProbe = 'mail-send'; probe; askedUtc }, asked once a
  day by caj-sit-updater) is taken only by the mail-send runner: two test sends that can never be delivered, as its mailbox
  (SIT_PKG_MAILBOX) and as the probe mailbox (the message's, else SIT_MAIL_PROBE), with its OWN identity; the result goes to
  the logs container (_scope/mail-send.json) for the watcher. No job runs (Test-SitMailSendProbeMessage refuses anything else).
  Environment: SIT_PKG_PROFILE, SIT_STORAGE, SIT_SQL, AZURE_CLIENT_ID (id-sit-pkg-<profile>); mail-send: SIT_PKG_MAILBOX, SIT_MAIL_PROBE.
  Exit code: the run's, or 0 when nothing ran (refused, duplicate, no message).
#>
$ErrorActionPreference = 'Stop'
# the image's layout (/app/runner, /app/ScheduleIT*) or the repo's (cloud/runner, src/ScheduleIT*)
$modRoot = @((Join-Path $PSScriptRoot '..'), (Join-Path $PSScriptRoot '../../src')) | Where-Object { Test-Path (Join-Path $_ 'ScheduleIT.Common/ScheduleIT.Common.psm1') } | Select-Object -First 1
if (-not $modRoot) { throw 'ScheduleIT.Common not found next to the runner' }
Import-Module (Join-Path $modRoot 'ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $modRoot 'ScheduleIT/ScheduleIT.psm1') -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
$acct = $env:SIT_STORAGE; $rp = "$env:SIT_PKG_PROFILE"
if ($rp -cnotin (Get-SitRightsProfileNames)) { throw "SIT_PKG_PROFILE '$rp' is not a rights profile" }
$queue = "sit-pkg-$rp"
$take = 255 * 60   # the longest run (240 min) + 15 min: the message stays hidden while it runs

$m = Receive-SitQueueMessage -Account $acct -Queue $queue -VisibilitySec $take -Auth $auth
if (-not $m) { Write-SitLog "$queue`: no visible message (another execution took it)"; exit 0 }
function Drop([string]$Why, [string]$Level = 'WARN') {
    Write-SitLog "$queue message $($m.MessageId) (taken $($m.DequeueCount)x): $Why - deleted, nothing run" $Level
    Remove-SitQueueMessage -Account $acct -Queue $queue -Message $m -Auth $auth
}

try { $msg = ConvertFrom-SitQueueText $m.Text } catch { Drop "not a run message ($($_.Exception.Message))"; exit 0 }
if ($msg.Contains('scopeProbe')) {
    # the DAILY scope check of the mail-send runner's ONE mailbox (framework ONE-SENDER-1 point 5, Invardia ruling 2026-12-05;
    # asked by caj-sit-updater): two test sends that can never be delivered, AS its mailbox and AS the install's probe
    # mailbox, with THIS runner's own identity - no job, no package, nothing unpacked. Only the mail-send runner takes it.
    $why = Test-SitMailSendProbeMessage -Message $msg -RightsProfile $rp
    if ($why) { Drop "refused: $why"; exit 0 }
    $probe = if ("$($msg['probe'])".Trim()) { "$($msg['probe'])".Trim() } else { "$env:SIT_MAIL_PROBE".Trim() }
    $rec = Invoke-SitMailSendScopeProbe -Mailbox "$env:SIT_PKG_MAILBOX" -Probe $probe -Send { param($mb) Invoke-SitGraphProbeSend -Mailbox $mb -Auth $auth }
    Set-SitBlob -Account $acct -Container logs -Name '_scope/mail-send.json' -Content ($rec | ConvertTo-Json -Compress) -Auth $auth | Out-Null   # a failure here leaves the message for the next try
    Write-SitLog "$queue`: mail-send scope check for $($rec.from): $($rec.state) ($($rec.why))" $(if ($rec.state -eq 'verified') { 'OK' } else { 'WARN' })
    Remove-SitQueueMessage -Account $acct -Queue $queue -Message $m -Auth $auth
    exit 0
}
$test = $msg.Contains('test')
if ($test) {
    # an author-only TEST RUN (ADMIN-UX-1 phase 4): { test, package, version, requestedBy }, only on the runner WITHOUT
    # rights. The version comes from sit.vPackageTestCandidates (checked, no decision, not withdrawn, container + profile
    # none) and Test-SitTestRunRequest decides BEFORE anything is unpacked; one per version (its own job id counts them).
    $why = Test-SitTestRunMessage -Message $msg -RightsProfile $rp
    if ($why) { Drop "refused: $why"; exit 0 }
    $row = Get-SitPackageTestCandidate -PackageId $msg.package -Version $msg.version -Auth $auth   # a failure here leaves the message for the next try
    if (-not $row) { Drop "refused: $($msg.package) $($msg.version) is not a checked version that waits for approval and runs in a container without rights"; exit 0 }
    $tj = Get-SitTestRunJobId -PackageId $msg.package -Version $msg.version
    $prev = @(Get-SitTableEntity -Account $acct -Table runs -Filter "JobId eq '$tj'" -Auth $auth).Count
    $why = Test-SitTestRunRequest -Request $msg -Version $row -Decisions @() -RunnerProfile $rp -PreviousTestRuns $prev
    if ($why) { Drop "refused: $why"; exit 0 }
    $lim = [int](($row.Manifest | ConvertFrom-Json).limits.timeoutMinutes); if ($lim -lt 1 -or $lim -gt 240) { $lim = 30 }
    $job = @{ id = $tj; name = "$($msg.package) $($msg.version) (test run)"; group = 'Package tests'; timeoutMinutes = $lim }
    $now = [datetime]::UtcNow
    # the run id from package@version only: a second test run's claim insert is refused (review 1.2.16 L)
    $v = [pscustomobject]@{ Ok = $true; Job = $job; ScheduledUtc = $now; RunId = (Get-SitTestRunId -PackageId $msg.package -Version $msg.version); Day = (Get-SitSharedRunDay $now)
        Trigger = 'test'; By = "$($msg.requestedBy)"; Attempt = 1; Params = [ordered]@{}; DryRun = $false }
} else {
    $list = Read-SitJobListBlob -Account $acct -Auth $auth -AsHashtable   # a failure here leaves the message for the next try
    $listMissing = Test-SitJobListMissing
    # 1.2.28 review S1: NO job list (not even an empty one) is no reason to drop a run: the message stays for the next try
    if ($listMissing) { Write-SitLog 'the job list does not exist (yet) - the run message stays on the queue for the next try' WARN; exit 0 }
    $v = Test-SitRunMessage -Message $msg -JobList $list -RightsProfile $rp
    if (-not $v.Ok) { Drop "refused: $($v.Reason)"; exit 0 }
    $job = $v.Job
}

# EDITIONS-1: a test run, a dry run and run with options need Pro (a scheduled or run-now start of an existing job keeps
# running after a lapse). The commands worker checked it when it queued the message; checked again here when this runner's
# identity can read the published edition (the runner without rights can; a profile that cannot relies on that check).
$edWhy = $null
try { $edWhy = Test-SitEditionRun -Action $(if ($test) { 'test-run' } elseif ($v.DryRun) { 'dryrun' } else { 'run' }) -Params $v.Params -RequestedBy "$($v.By)" -State { Get-SitEditionNow -Account $acct -Auth $auth } }
catch { Write-SitLog "edition: not readable by this runner ($(($_.Exception.Message -split "`n")[0])) - the check made when the run was queued stands" }
if ($edWhy) { Drop "refused: $edWhy"; exit 0 }

# one run of a job at a time (the server runner's per-job lock): a live run of the same job skips this start
$days = @($v.Day, (Get-SitSharedRunDay ([datetime]::UtcNow)), (Get-SitSharedRunDay ([datetime]::UtcNow.AddDays(-1)))) | Select-Object -Unique
$live = @(foreach ($d in $days) { Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey eq '$d' and JobId eq '$($job.id)' and Status eq 'Running'" -Auth $auth }) |
    Where-Object { $_.RowKey -ne $v.RunId -and $_.HeartbeatUtc -and ([datetime]::UtcNow - (ConvertTo-SitUtc $_.HeartbeatUtc)).TotalMinutes -lt 3 }
if ($live) { Drop "$($job.id) is still running ($(@($live)[0].RowKey)) - this start ($($v.RunId)) is skipped" 'INFO'; exit 0 }

# the run, through the cloud runner in this process: it claims the record, keeps the log and the job's own timeout
$env:SIT_JOB_ID = $job.id; $env:SIT_JOB_NAME = $job.name; $env:SIT_GROUP = $job.group
$env:SIT_SCRIPT = 'sit/Invoke-SitPackageRun.ps1'; $env:SIT_ARGS = ''; $env:SIT_TIMEOUT_MIN = "$([int]$job.timeoutMinutes)"
$env:SIT_TRIGGER = $v.Trigger; $env:SIT_TRIGGERED_BY = $v.By
$env:SIT_RUN_CLAIM = '1'; $env:SIT_RUN_ID = $v.RunId; $env:SIT_RUN_PK = $v.Day; $env:SIT_SCHEDULED_UTC = ([datetime]$v.ScheduledUtc).ToUniversalTime().ToString('o'); $env:SIT_ATTEMPT = "$($v.Attempt)"
$env:SIT_RUN_PARAMS = if ($v.Params.Count) { ConvertTo-Json -Compress -InputObject $v.Params } else { '' }
# a dry run (phase 4): SIT_RUN_DRYRUN tells the package runner to prepare it with -DryRun, which puts SIT_DRYRUN=1 on the
# PACKAGE's process only (as the server runner does) - never SIT_DRYRUN here: the run's own records must be written
$env:SIT_RUN_DRYRUN = if ($v.DryRun) { '1' } else { '' }
# a test run (phase 4): the package runner runs exactly this checked version and checks the request again first
$env:SIT_TEST_PACKAGE = if ($test) { "$($msg.package)" } else { '' }; $env:SIT_TEST_VERSION = if ($test) { "$($msg.version)" } else { '' }; $env:SIT_TEST_BY = if ($test) { $v.By } else { '' }
Write-SitLog "$queue`: $($job.id) run $($v.RunId) ($($v.Trigger) by $($v.By), start $env:SIT_SCHEDULED_UTC, attempt $($v.Attempt))$(if ($v.DryRun) { ' - DRY RUN' })$(if ($test) { " - test run of $($msg.package) $($msg.version)" })"
$code = 1; $err = $null
try { & (Join-Path $PSScriptRoot 'Invoke-SitCloudJob.ps1'); $code = $LASTEXITCODE } catch { $err = ($_.Exception.Message -split "`n")[0] }
if ($code -eq 75) { Drop "run $($v.RunId) exists already (a duplicate of the same planned start)" 'INFO'; exit 0 }

# the message goes only once the run record is final
$rec = @(Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey eq '$($v.Day)' and RowKey eq '$($v.RunId)'" -Auth $auth)[0]
if (-not $rec -or $rec.Status -eq 'Running') {
    $why = if ($err) { "the runner stopped: $err" } else { 'the runner stopped before the run finished' }
    $e = @{}; if ($rec) { foreach ($p in $rec.PSObject.Properties) { if ($p.Name -ne 'Timestamp') { $e[$p.Name] = $p.Value } } }
    else { $e = @{ PartitionKey = $v.Day; RowKey = $v.RunId; JobId = $job.id; JobName = $job.name; Group = $job.group; Host = ($env:CONTAINER_APP_JOB_EXECUTION_NAME ?? [Environment]::MachineName)
        Runner = 'cloud'; RunnerPool = "shared:$rp"; Trigger = $v.Trigger; TriggeredBy = $v.By; StartUtc = [datetime]::UtcNow; ScheduledUtc = $v.ScheduledUtc; Attempt = $v.Attempt; LogLines = 0 } }
    $e.Status = 'Failed'; $e.ExitCode = 1; $e.EndUtc = [datetime]::UtcNow; $e.CurrentTask = ''; $e.Message = $why; $e.FailKind = $(if (Test-SitPlatform5xx "$err") { 'platform-5xx' } else { 'platform' }); $e.HeartbeatUtc = [datetime]::UtcNow   # platform-5xx only when Azure itself answered 5xx (UPLINK-CAUSES-1238)
    if ($err) { $e.ErrorDetail = "$err" }
    if ($test) { $e.Test = $true }; if ($v.DryRun) { $e.DryRun = $true }   # History marks them (phase 4)
    # a record that does not exist yet is inserted (the claim), never written over another execution's run
    if ($rec) { Set-SitTableEntity -Account $acct -Table runs -Entity $e -Auth $auth } elseif (-not (Add-SitTableEntity -Account $acct -Table runs -Entity $e -Auth $auth)) { Drop "run $($v.RunId) is another execution's" 'INFO'; exit 0 }
    Write-SitLog "$($job.id) run $($v.RunId): $why - recorded as Failed" ERROR
    $code = 1
}
Remove-SitQueueMessage -Account $acct -Queue $queue -Message $m -Auth $auth
exit $code
