#Requires -Version 7.2
<#
  Invoke-SitCloudJob.ps1 -- ScheduleIT runner inside a Container Apps job (entrypoint of the sit-jobs image).
  Same run record + live log as the local runner, so local and cloud runs sit side by side on one board.

  Environment (set per Container Apps job by deploy\Deploy-SitCloudJobs.ps1):
    SIT_JOB_ID, SIT_JOB_NAME, SIT_GROUP, SIT_STORAGE, SIT_SCRIPT (path under /app/jobs), SIT_ARGS, SIT_TIMEOUT_MIN,
    AZURE_CLIENT_ID (the job's user-assigned identity), SIT_TRIGGER (schedule | manual; a manual start overrides it)
    CONTAINER_APP_JOB_EXECUTION_NAME (set by Container Apps)
  The script runs as a child pwsh; output is streamed line by line. Exit code = the task's (timeout -> 3).
  The SHARED Azure runner (ADMIN-UX-1 phase 3, cloud/runner/Invoke-SitSharedRunner.ps1) calls this script for one checked
  message with SIT_RUN_CLAIM=1, SIT_RUN_ID / SIT_RUN_PK (the run id of the planned slot), SIT_SCHEDULED_UTC, SIT_ATTEMPT
  and SIT_RUN_PARAMS: the run record is then INSERTED first (the claim) - a second run of the same slot finds it and
  exits 75 without running anything; the date gate is skipped (the message was checked against the schedule).
#>
$ErrorActionPreference = 'Stop'
Import-Module /app/ScheduleIT.Common/ScheduleIT.Common.psm1 -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
$acct = $env:SIT_STORAGE; $jobId = $env:SIT_JOB_ID
$timeout = [int]($env:SIT_TIMEOUT_MIN ?? 30)
$exec = $env:CONTAINER_APP_JOB_EXECUTION_NAME ?? [Environment]::MachineName
$start = Get-Date
$runId = '{0}-{1}-{2}' -f $start.ToString('yyyyMMdd-HHmmss'), $jobId, ([guid]::NewGuid().ToString('N').Substring(0, 4))
$claim = $env:SIT_RUN_CLAIM -eq '1'   # the shared runner: the run id of the planned slot, claimed by inserting the record
if ($claim) {
    if ("$env:SIT_RUN_ID" -notmatch "^\d{8}-\d{6}-$([regex]::Escape($jobId))-[0-9a-f]{4}$" -or "$env:SIT_RUN_PK" -notmatch '^\d{8}$') { throw 'SIT_RUN_ID / SIT_RUN_PK are not a planned run of this job' }
    $runId = $env:SIT_RUN_ID
}
$logBlob = "$jobId/$runId.log"
$pending = [System.Collections.Generic.List[string]]::new()
$rec = [ordered]@{
    PartitionKey = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([datetime]::UtcNow, 'Europe/Copenhagen').ToString('yyyyMMdd'); RowKey = $runId; JobId = $jobId; JobName = $env:SIT_JOB_NAME; Group = $env:SIT_GROUP
    Host = $exec; Runner = 'cloud'; RunAs = $env:AZURE_CLIENT_ID; Trigger = ($env:SIT_TRIGGER ?? 'schedule'); TriggeredBy = ($env:SIT_TRIGGERED_BY ?? 'schedule')
    Status = 'Running'; StartUtc = $start.ToUniversalTime(); CurrentTask = '1/1 main'; TaskCount = 1; LogBlob = $logBlob; LogLines = 0
    HeartbeatUtc = [datetime]::UtcNow; Message = ''
}
if ($claim) {
    $rec.PartitionKey = $env:SIT_RUN_PK; $rec.RunnerPool = "shared:$env:SIT_PKG_PROFILE"
    $rec.ScheduledUtc = [datetime]::Parse("$env:SIT_SCHEDULED_UTC", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal'); $rec.Attempt = [int]($env:SIT_ATTEMPT ?? 1)
}
if ($env:SIT_RUN_PARAMS) { $rec.Params = $env:SIT_RUN_PARAMS }   # the run's parameters, as on a server's run record
# ADMIN-UX-1 phase 4 on the shared runner: History marks a dry run and an author's test run (never SIT_DRYRUN here)
if ($claim -and $env:SIT_RUN_DRYRUN -eq '1') { $rec.DryRun = $true }
if ($claim -and $env:SIT_TEST_PACKAGE) { $rec.Test = $true; $rec.TestPackage = "$env:SIT_TEST_PACKAGE"; $rec.TestVersion = "$env:SIT_TEST_VERSION" }
# QUEUE-START-1 (owner decision d9d532f5 "A) Queue start"; 1.2.48): a job started through its OWN queue (SIT_START_QUEUE, set by
# the deploy only for such a job) takes ONE message off it FIRST and checks it with the image's own code
# (Test-SitQueueStartMessage: the schema, THIS job's name, the allowed fields, size and age). The message is deleted whatever
# the verdict; a refused one is recorded as a Refused run and nothing runs; no message = nothing to do (no record).
$qsRefused = ''; $qsClaim = $false
if ($env:SIT_START_QUEUE) {
    Import-Module /app/ScheduleIT/ScheduleIT.psm1 -Force
    $qsJob = @(Get-SitQueueStartJobs | Where-Object { (Get-SitQueueStartQueue $_) -ceq "$env:SIT_START_QUEUE" })[0]
    if (-not $qsJob) { $qsRefused = "SIT_START_QUEUE '$env:SIT_START_QUEUE' is not the queue of a job started through a queue" }
    else {
        $qm = Receive-SitQueueMessage -Account $acct -Queue $env:SIT_START_QUEUE -VisibilitySec (($timeout + 5) * 60) -Auth $auth
        if (-not $qm) { [Console]::Out.WriteLine("[scheduleit] $jobId woken with no start message on $env:SIT_START_QUEUE - nothing run"); exit 0 }
        Remove-SitQueueMessage -Account $acct -Queue $env:SIT_START_QUEUE -Message $qm -Auth $auth
        $qv = Test-SitQueueStartMessage -Text $qm.Text -ContainerJob $qsJob -JobId $jobId
        if (-not $qv.Ok) { $qsRefused = "start message refused: $($qv.Reason)" }
        else {
            $runId = $qv.RunId; $logBlob = "$jobId/$runId.log"
            $rec.RowKey = $runId; $rec.PartitionKey = $runId.Substring(0, 8); $rec.LogBlob = $logBlob; $rec.Trigger = $qv.Trigger; $rec.TriggeredBy = $qv.TriggeredBy
            # EVERY start message's run record is INSERTED first (below), never replaced: a second message of the same scheduled
            # slot, or a manual / rerun / chain message that reuses a run id, finds it and runs nothing (exit 75) - a run's
            # history is never rewritten by a later message (1.2.48 review A L5; the scheduled claim: owner decision f750ea9c)
            $qsClaim = $true
            if ($qv.Trigger -ceq 'schedule') { $rec.ScheduledUtc = $qv.AtUtc }
        }
    }
}
# Day partition = the Europe/Copenhagen date, the same as the local runner (one board for both).
$script:ok = $true; $script:created = $false
function Sync {
    $rec.HeartbeatUtc = [datetime]::UtcNow
    if (-not $script:ok) { return }
    try {
        if (-not $script:created) { Add-SitAppendBlob -Account $acct -Container logs -Name $logBlob -Text '' -Create -Auth $auth; $script:created = $true }
        if ($pending.Count) { $t = ($pending -join "`n") + "`n"; $pending.Clear(); Add-SitAppendBlob -Account $acct -Container logs -Name $logBlob -Text $t -Auth $auth }
        Set-SitTableEntity -Account $acct -Table runs -Entity $rec -Auth $auth
    } catch { $script:ok = $false; [Console]::Error.WriteLine("live sync stopped: $($_.Exception.Message)") }
}
$findings = [System.Collections.Generic.List[string]]::new()
# UPLINK-CAUSES-1238: the run's LAST error line (stderr or an ERROR log line) is its deciding error - ErrorDetail on the
# record (the uplink sends it redacted, at most 500, as the Reports item's Detail) and the source of FailKind platform-5xx
$script:lastErr = ''
function Out([string]$l) { [Console]::Out.WriteLine($l); $pending.Add($l); $rec.LogLines++; $f = Get-SitFinding $l; if ($f) { $findings.Add($f) }; $el = Select-SitRunErrorLine $l; if ($el) { $script:lastErr = $el } }
# a run ScheduleIT could not start: FailKind platform-5xx when Azure itself answered 5xx (Test-SitPlatform5xx, from the
# error's own text), else platform = ScheduleIT's own start code (sit-run-0006, a fix request)
function Get-StartFailKind([string]$why) { if (Test-SitPlatform5xx $why) { 'platform-5xx' } else { 'platform' } }

Out ('[{0}] [INFO] [scheduleit] run {1} of {2} on {3} ({4})' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $runId, $jobId, $exec, $rec.Trigger)
# QUEUE-START-1: a refused start message is never run - its record (Refused, sit-run-0002) is the audit of the refusal
if ($qsRefused) {
    Out ('[{0}] [ERROR] [scheduleit] {1} - not run' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $qsRefused)
    $rec.Trigger = 'manual'; $rec.TriggeredBy = "start queue $env:SIT_START_QUEUE (refused)"
    $rec.Status = 'Refused'; $rec.ExitCode = 2; $rec.EndUtc = [datetime]::UtcNow; $rec.DurationSec = [int]((Get-Date) - $start).TotalSeconds; $rec.CurrentTask = ''
    $rec.Message = $qsRefused; $rec.ErrorDetail = $qsRefused; $script:ok = $true; Sync; exit 2
}
# the job CODE comes from the released cloud package (releases/cloud-latest.json -> cloud-<version>.zip, SHA-256 checked),
# so a changed cloud script needs no image build (owner 2026-11-19: "i dont have to rebuild the image when changing").
# The image keeps only the runner (owner 2026-11-29: "we dont keep scripts in the image"): no verified release -> the run fails.
$root = '/app'
# the script-package runner image (sit-pkgrun) starts as ROOT to drop the package to uid 65534: it runs ONLY its own /app,
# the code its isolation self-test proved - never released code from Storage, which an older release (or anyone who can
# write 'releases') could make run a package as root with the identity (review B 2026-11-27)
$isRoot = $IsLinux -and ((& id -u) -eq '0')
try {
    if ($isRoot) { throw 'this is the package runner image (root): it runs only the code its isolation self-test proved' }
    $l = Get-SitBlob -Account $acct -Container releases -Name 'cloud-latest.json' -Auth $auth
    if ($l) {
        $rel = $l.Content | ConvertFrom-Json
        if ("$($rel.version)" -notmatch '^[0-9a-z.-]{1,40}$' -or "$($rel.file)" -notmatch '^cloud-[0-9a-z.-]{1,40}\.zip$') { throw 'cloud-latest.json is malformed' }
        # ONLY a release from Invardia's Pro channel (SIT-PRO-CHANNEL): the code comes from INSIDE the signed archive, checked
        # against the update key pinned in THIS image. A pointer without a valid signature is refused, so whoever can write
        # 'releases' cannot ship code (review 2026-11-29: no unsigned path in an image that can check signatures)
        if (-not $rel.PSObject.Properties['signed']) { throw 'cloud-latest.json is not an Invardia-signed release (deploy/Publish-SitRelease.ps1)' }
        $part = Get-SitSignedPart -Pointer $rel -Part cloud -Account $acct -OutDir (Join-Path ([IO.Path]::GetTempPath()) "sit-rel-$($rel.version)") -Auth $auth
        $zip = $part.Zip; $how = "Invardia signature + SHA-256 checked, sequence $($part.Sequence)"
        $dir = Join-Path ([IO.Path]::GetTempPath()) "sit-code-$($rel.version)"
        Expand-SitZipSafe -Path $zip -DestinationPath $dir   # no entry outside its folder (ARCHIVE-READERS-BOTH, 1.2.37)
        $root = $dir
        Out ('[{0}] [INFO] [scheduleit] job code {1} ({2})' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $rel.version, $how)
    }
} catch { $relErr = $_.Exception.Message }
# no script in the image (owner 2026-11-29: "we dont keep scripts in the image"): without a verified release the run FAILS,
# never an older copy. Only the root package runner keeps its own proven code (its isolation design, above).
if (-not $isRoot -and $root -eq '/app') {
    $why = if ($relErr) { $relErr } else { 'releases/cloud-latest.json is missing' }
    Out ('[{0}] [ERROR] [scheduleit] the released job code could not be loaded ({1}) - not run' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $why)
    $rec.Status = 'Failed'; $rec.ExitCode = 1; $rec.EndUtc = [datetime]::UtcNow; $rec.DurationSec = [int]((Get-Date) - $start).TotalSeconds; $rec.CurrentTask = ''
    $rec.Message = "released job code: $why"; $rec.FailKind = Get-StartFailKind $why; $rec.ErrorDetail = "$why"; $script:ok = $true; Sync; exit 1
}
# the version that RUNS (1.2.25, RING0-PROOF-1 / PERF-REGRESS-1): the signed job code loaded above, else - the package
# runner, which runs only its image's code - the image's own VERSION. Never a guess: none = no SitVersion on the record.
$imgVer = if (Test-Path -LiteralPath '/app/VERSION') { "$(Get-Content -LiteralPath '/app/VERSION' -TotalCount 1 -ErrorAction SilentlyContinue)" } else { '' }
$runVer = Get-SitRunCodeVersion -ReleaseVersion $(if ($root -ne '/app' -and $rel) { "$($rel.version)" } else { '' }) -ImageVersion $(if ($isRoot) { $imgVer } else { '' })
if ($runVer) { $rec.SitVersion = $runVer }
$script = Join-Path "$root/jobs" $env:SIT_SCRIPT
# the DATE gate for a scheduled start: the cron fires daily for monthDays / firstWorkday / lastWorkday (and every day for
# daily / weekly); the Copenhagen date decides, Danish holidays included (policy.calendar). Not due -> no run record.
# The job list cannot be read -> FAILED, never a guess (a monthly job must not run every day).
if ($rec.Trigger -eq 'schedule' -and -not $claim -and $jobId -notin 'sit-watcher', 'sit-updater', 'sit-commands', 'sit-events', 'sit-watch-apis') {   # the system jobs are not in the job list; a shared-runner run was checked against the schedule already
    try {
        Import-Module (Join-Path $root 'ScheduleIT/ScheduleIT.psm1') -Force
        $jl = Read-SitJobListBlob -Account $acct -Auth $auth -AsHashtable
        $job = @($jl.jobs | Where-Object { $_.id -eq $jobId })[0]
        if (-not $job) { throw "job $jobId is not in the job list" }
        $today = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([datetime]::UtcNow, 'Europe/Copenhagen').Date
        if ($job.schedule.type -ne 'interval' -and -not (Test-SitDateMatch $job.schedule $today (Get-SitJobCalendar $job $jl))) {
            [Console]::Out.WriteLine("[scheduleit] $jobId is not due on $($today.ToString('yyyy-MM-dd')) ($(Format-SitSchedule $job.schedule)) - nothing run")
            exit 0   # before the first Sync: no record, no log blob
        }
    } catch {
        Out ('[{0}] [ERROR] [scheduleit] the date gate could not check today ({1}) - not run' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $_.Exception.Message)
        $rec.Status = 'Failed'; $rec.ExitCode = 1; $rec.EndUtc = [datetime]::UtcNow; $rec.DurationSec = [int]((Get-Date) - $start).TotalSeconds; $rec.CurrentTask = ''
        $rec.Message = "date gate: $($_.Exception.Message)"; $rec.FailKind = Get-StartFailKind $_.Exception.Message; $rec.ErrorDetail = "$($_.Exception.Message)"; $script:ok = $true; Sync; exit 1
    }
}
# the shared runner's claim: the run record is INSERTED, never replaced - a second run of the same planned slot stops here
if ($claim -or $qsClaim) {   # QUEUE-START-1: a scheduled start message claims its slot the same way (its run id is the one (job, start) gives)
    if (-not (Get-Command Add-SitTableEntity -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $root 'ScheduleIT/ScheduleIT.psm1') -Force }
    $first = [ordered]@{}; foreach ($k in $rec.Keys) { $first[$k] = $rec[$k] }
    if (-not (Add-SitTableEntity -Account $acct -Table runs -Entity $first -Auth $auth)) {
        [Console]::Out.WriteLine("[scheduleit] run $runId of $jobId exists already - this start is a duplicate and runs nothing")
        exit 75
    }
}
Sync
$psi = [Diagnostics.ProcessStartInfo]::new('pwsh')
foreach ($a in @('-NoProfile', '-NonInteractive', '-File', $script)) { $psi.ArgumentList.Add($a) }
if ($env:SIT_ARGS) { foreach ($a in ($env:SIT_ARGS -split ' ' | Where-Object { $_ })) { $psi.ArgumentList.Add($a) } }
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
$p = [Diagnostics.Process]::Start($psi)
$o = $p.StandardOutput.ReadLineAsync(); $e = $p.StandardError.ReadLineAsync(); $od = $false; $ed = $false
$deadline = $start.AddMinutes($timeout); $killed = $false; $last = Get-Date
while (-not ($od -and $ed)) {
    $got = $false
    if (-not $od -and $o.IsCompleted) { if ($null -eq $o.Result) { $od = $true } else { Out $o.Result; $o = $p.StandardOutput.ReadLineAsync(); $got = $true } }
    if (-not $ed -and $e.IsCompleted) { if ($null -eq $e.Result) { $ed = $true } else { Out "[stderr] $($e.Result)"; $e = $p.StandardError.ReadLineAsync(); $got = $true } }
    if (-not $killed -and (Get-Date) -gt $deadline) { $killed = $true; Out "[scheduleit] TIMEOUT after $timeout min - killing the process tree"; try { $p.Kill($true) } catch { } }
    if (((Get-Date) - $last).TotalSeconds -ge 3) { Sync; $last = Get-Date }
    if (-not $got) { Start-Sleep -Milliseconds 150 }
}
$p.WaitForExit()
$code = if ($killed) { 3 } else { $p.ExitCode }
$end = Get-Date
$rec.Status = if ($killed) { 'TimedOut' } elseif ($code -eq 0) { 'Succeeded' } else { 'Failed' }
$rec.ExitCode = $code; $rec.EndUtc = $end.ToUniversalTime(); $rec.DurationSec = [int]($end - $start).TotalSeconds; $rec.CurrentTask = ''
$rec.CpuSec = [math]::Round($p.TotalProcessorTime.TotalSeconds, 1)
$rec.TaskResults = (@(@{ name = 'main'; status = $rec.Status; exitCode = $code; durationSec = $rec.DurationSec }) | ConvertTo-Json -Compress -AsArray)
if ($code -ne 0) { $rec.Message = "exit $code" }
# UPLINK-CAUSES-1238: a run that did not succeed keeps its deciding error line (ErrorDetail). 1.2.38 review A-L4 (lane l39d):
# FailKind platform-5xx is decided ONLY from an exception of the runner's own helpers (the start failures above, through
# Get-StartFailKind; the shared runner's catch; the server runner's Key Vault read) - never from a line the JOB printed: a
# job's output is the job's own text (it may print any "HTTP 503" it likes), so a failed job stays job-failed (sit-run-0001).
if ($rec.Status -ne 'Succeeded' -and $script:lastErr) { $rec.ErrorDetail = $script:lastErr }
$rec.Findings = $findings.Count; $rec.FindingsHash = Get-SitFindingsHash $findings.ToArray()
if ($findings.Count) { $rec.Message = (@("$($findings.Count) finding(s) need action: $($findings[0])") + @($rec.Message | Where-Object { $_ })) -join ' - ' }
Out ('[{0}] [{1}] [scheduleit] run {2} finished: {3} in {4} s' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $(if ($code -eq 0) { 'OK' } else { 'ERROR' }), $runId, $rec.Status, $rec.DurationSec)
$script:ok = $true; Sync
exit $code
