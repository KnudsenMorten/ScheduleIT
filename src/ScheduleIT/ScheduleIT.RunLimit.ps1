# ScheduleIT.RunLimit.ps1 -- the run limit of the updater's OWN jobs, kept by the UPDATER (framework JOB-RUN-LIMIT §12.24:
# "every update raises an existing job to it"; owner 2026-12-05 "Approve (Recommended)", narrowed by Invardia's rulings the
# same day). Dot-sourced by ScheduleIT.psm1.
#
# id-sit-updater holds Container Apps Jobs Contributor ONLY on caj-sit-updater, caj-sit-events, caj-sit-intune-check and
# caj-sit-pkg-proof: jobs whose identity holds nothing the updater lacks. Jobs Contributor allows a START with an override
# (image, command, environment) under the job's own identity, so on any other job it would hand the updater that job's
# rights (the watcher's mail, the commands job's start rights, the image patch's registry, the risky-user job's
# IdentityRiskyUser.ReadWrite.All, the package runners' Graph roles and package mailbox). Every other caj-sit-* is
# separated by design (DESIGN "Security") and gets 604800 s at deploy and through the image patch.
# Each run, for each of those jobs that the rights file gives role 'updater' the right on: replicaTimeout 604800 s (Azure's
# maximum, 7 days; raised when lower) and replicaRetryLimit 0, ONE PATCH of the configuration only when something differs,
# then read back. Never the image, command, identity, environment, secrets or trigger. A job outside the four is refused in
# code too (never read), even if a rights row named it. A job that is not in this install (404) is nothing to do; a 403 /
# AuthorizationFailed is "the right is not granted yet": a WARN and a state, never a failed run. A hang is still stopped by
# the job's own watchdog (SIT_TIMEOUT_MIN in the runner), never by a shorter replica timeout.
# Everything that decides is pure here (tests/ScheduleIT.JobRunLimit.Tests.ps1); Invoke-SitJobRunLimit is the I/O.

$script:SitJobRunLimitSec = 604800
# the ONLY jobs the updater may hold Container Apps Jobs Contributor on (Invardia ruling 2026-12-05)
$script:SitUpdaterOwnJobs = @('caj-sit-updater', 'caj-sit-events', 'caj-sit-intune-check', 'caj-sit-pkg-proof')
$script:SitJobRunLimitApi = '2025-01-01'   # framework ACA-WRITE-API-1: the GET and the PATCH at 2025-01-01 or newer, so the event jobs' scale-rule identity is read and kept
$script:SitJobRunLimitNotGrantedText = 'the update job has no right on this job yet - run the installer again (or the base deploy) to grant it; the deploy keeps its run limit until then'

function Get-SitUpdaterJobs {
    <# Pure. The container jobs the updater holds Container Apps Jobs Contributor on: every '<caj>/caj-sit-*' row of role
       'updater' in the rights file (-Rights), and only those of the four it may hold (caj-sit-updater, caj-sit-events,
       caj-sit-intune-check, caj-sit-pkg-proof); sorted, unique. Its trigger sync, its fallback run / stop and the forced
       update's stop touch only these; every other job is separated by design. #>
    param([Parameter(Mandatory)]$Rights)
    @(@(@($Rights.roles | Where-Object { $_.role -eq 'updater' })[0].rights.azure) | ForEach-Object { "$_" -replace '\s*\[[^\]]*\]\s*$', '' } |
        Where-Object { $_ -match '^Container Apps Jobs Contributor@<caj>/(caj-sit-[a-z0-9-]+)$' } | ForEach-Object { $Matches[1] } |
        Where-Object { $_ -in $script:SitUpdaterOwnJobs } | Sort-Object -Unique)
}

function Get-SitRunLimitJobs {
    <# Pure. The jobs the updater keeps at the run limit = its own jobs (Get-SitUpdaterJobs). #>
    param([Parameter(Mandatory)]$Rights)
    @(Get-SitUpdaterJobs -Rights $Rights)
}

# the updater's own jobs that only the VENDOR's install deploys (deploy/SitInstall.ps1 SitInternalOnlyRoles: events,
# intune-check; the proof package's runner): never at a customer install
$script:SitVendorOnlyJobs = @('caj-sit-events', 'caj-sit-intune-check', 'caj-sit-pkg-proof')
function Select-SitInstallJobs {
    <# Pure (1.2.29; three customer installs 2026-12-06: "the update job has no right on this job yet" every 15 min for
       jobs a customer never has). Of -Jobs, only those THIS install deploys: -Deployed = the deploy's record (SIT_DEPLOYED_JOBS,
       the container jobs Deploy-SitCloudJobs put in this install, comma-separated; 1.2.29+) - only those. Without a record (a
       deploy before 1.2.29): a customer install (-Customer: SIT_CHANNEL is set) leaves out the vendor-only jobs; the internal
       install keeps all. A job that is not in this install is nothing to check - never a warning. #>
    param([AllowEmptyCollection()][string[]]$Jobs = @(), [AllowEmptyString()][string]$Deployed = '', [bool]$Customer = $false)
    $rec = @("$Deployed" -split '[,;\s]+' | Where-Object { $_ -cmatch '^caj-sit-[a-z0-9-]+$' })
    if ($rec.Count) { return @($Jobs | Where-Object { $_ -in $rec }) }
    if ($Customer) { return @($Jobs | Where-Object { $_ -notin $script:SitVendorOnlyJobs }) }
    @($Jobs)
}

function Get-SitRunLimitConfig {
    # replicaTimeout / replicaRetryLimit / triggerType of a job as read (ARM shape); $null values when absent
    param($Job)
    $c = if ($Job -and $Job.properties) { $Job.properties.configuration } else { $null }
    [pscustomobject]@{
        Timeout = $(if ($c -and $null -ne $c.replicaTimeout -and "$($c.replicaTimeout)" -match '^\d+$') { [int]$c.replicaTimeout } else { $null })
        Retry = $(if ($c -and $null -ne $c.replicaRetryLimit -and "$($c.replicaRetryLimit)" -match '^\d+$') { [int]$c.replicaRetryLimit } else { $null })
        Trigger = $(if ($c) { "$($c.triggerType)" } else { '' })
    }
}

function New-SitRunLimitPatch {
    <# Pure. The ONE PATCH body that brings a job as read (-Job, ARM shape) to the run limit, or $null when it already has
       it: configuration.replicaTimeout 604800 (only RAISED - a lower value, or none) and replicaRetryLimit 0, with the
       job's own triggerType (a configuration PATCH keeps everything else). Returns { Body; Changes; Before; After }. #>
    param([Parameter(Mandatory)]$Job)
    $have = Get-SitRunLimitConfig $Job
    $cfg = [ordered]@{}; $changes = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $have.Timeout -or $have.Timeout -lt $script:SitJobRunLimitSec) { $cfg.replicaTimeout = $script:SitJobRunLimitSec; $changes.Add("replicaTimeout $(if ($null -eq $have.Timeout) { 'none' } else { $have.Timeout }) -> $($script:SitJobRunLimitSec)") }
    if ($have.Retry -ne 0) { $cfg.replicaRetryLimit = 0; $changes.Add("replicaRetryLimit $(if ($null -eq $have.Retry) { 'none' } else { $have.Retry }) -> 0") }
    if (-not $cfg.Count) { return $null }
    if ($have.Trigger) { $cfg.triggerType = $have.Trigger }
    [pscustomobject]@{ Body = @{ properties = @{ configuration = $cfg } }; Changes = $changes.ToArray()
        Before = [ordered]@{ replicaTimeout = $have.Timeout; replicaRetryLimit = $have.Retry }
        After = [ordered]@{ replicaTimeout = $(if ($cfg.Contains('replicaTimeout')) { $script:SitJobRunLimitSec } else { $have.Timeout }); replicaRetryLimit = 0 } }
}

function Test-SitRunLimitApplied {
    <# Pure. The read-back: what of the run limit the job as read (-Job) does NOT show. Empty = applied. With -Before (the
       job as read before the PATCH): every scale rule that had an identity must still read back with it (framework
       ACA-WRITE-API-1 pt 3 - caj-sit-events' queue rule). #>
    param($Job, $Before)
    if (-not $Job -or -not $Job.properties) { return @('the job could not be read back') }
    $have = Get-SitRunLimitConfig $Job
    $d = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $have.Timeout -or $have.Timeout -lt $script:SitJobRunLimitSec) { $d.Add("replicaTimeout $($have.Timeout), not $($script:SitJobRunLimitSec)") }
    if ($have.Retry -ne 0) { $d.Add("replicaRetryLimit $($have.Retry), not 0") }
    if ($Before) {
        $exp = @{}; foreach ($r in @(Get-SitScaleRuleIdentity $Before | Where-Object { $_.Identity })) { $exp[$r.Rule] = $r.Identity }
        if ($exp.Count) { foreach ($x in @(Test-SitScaleRuleIdentity -Resource $Job -Expected $exp)) { $d.Add($x) } }
    }
    $d.ToArray()
}

function Invoke-SitJobRunLimit {
    <# Every updater run (JOB-RUN-LIMIT): for each job of -Jobs (Get-SitRunLimitJobs; any job outside the updater's four own
       jobs is refused here as well, never read) in -ResourceGroupId: read, and when New-SitRunLimitPatch has a change, ONE PATCH, wait for
       the job's provisioning (up to -WaitSeconds) and read it back. A PATCH that was sent writes its job.runlimit row (ok /
       error / refused; framework AUDIT-1; -Audit { param($Action, $Details, $More) }). Never throws. Returns { Results =
       @({ Job; Action = none | keep | applied | failed | not-granted | separated; Line }); Lines; Applied; Failed;
       NotGranted }. #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Jobs, [hashtable]$Auth = @{ Kind = 'Auto' },
          [scriptblock]$Audit, [int]$WaitSeconds = 120, [int]$PollSeconds = 5)
    $results = [System.Collections.Generic.List[object]]::new()
    $add = { param($j, $a, $l) $results.Add([pscustomobject]@{ Job = $j; Action = $a; Line = $l }) }
    foreach ($name in @($Jobs | Where-Object { $_ } | Sort-Object -Unique)) {
        if ($name -cnotmatch '^caj-sit-[a-z0-9-]+$') { & $add $name 'failed' "$name is not a ScheduleIT job - left alone"; continue }
        if ($name -notin $script:SitUpdaterOwnJobs) { & $add $name 'separated' "$name is separated by design - the updater never changes it (the deploy and the image patch keep its run limit)"; continue }
        $uri = "https://management.azure.com$($ResourceGroupId.TrimEnd('/'))/providers/Microsoft.App/jobs/$name`?api-version=$($script:SitJobRunLimitApi)"
        $p = $null
        try {
            $denied = $false
            $job = try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { $null } elseif (Test-SitWebAppNotGranted "$_") { $denied = $true; $null } else { throw } }
            if ($denied) { & $add $name 'not-granted' "$name`: $($script:SitJobRunLimitNotGrantedText)"; continue }
            if (-not $job) { & $add $name 'none' "$name is not in this install - nothing to keep"; continue }
            $p = New-SitRunLimitPatch -Job $job
            if (-not $p) { & $add $name 'keep' "$name runs with the run limit ($($script:SitJobRunLimitSec) s, no retry)"; continue }
            $row = { param($msg, $outcome, $err)
                if (-not $Audit) { return }
                $m = @{ Target = "job|$name"; Before = $p.Before; After = $p.After }
                if ($outcome -ne 'ok') { $m.Outcome = $outcome; if ("$err".Trim()) { $m.ErrorText = "$err".Trim() } }
                try { & $Audit 'job.runlimit' $msg $m } catch { } }
            try { Invoke-SitRest -Method PATCH -Uri $uri -Body $p.Body -Auth $Auth | Out-Null }
            catch {
                $em = ("$($_.Exception.Message)" -split "`n")[0]
                $how = if ($em -match '\bHTTP 4\d\d\b') { 'refused' } else { 'error' }
                & $row "$name was NOT set to the run limit ($($p.Changes -join ', ')): the change was $(if ($how -eq 'refused') { 'refused' } else { 'not made' })" $how $em
                if (Test-SitWebAppNotGranted $em) { & $add $name 'not-granted' "$name`: $($script:SitJobRunLimitNotGrantedText)"; continue }
                & $add $name 'failed' "$name was NOT set to the run limit ($em) - the next run tries again"; continue
            }
            $now = $null; $state = ''
            $deadline = [datetime]::UtcNow.AddSeconds([math]::Max(0, $WaitSeconds))
            do {
                try { $now = Invoke-SitRest -Uri $uri -Auth $Auth; $state = "$($now.properties.provisioningState)" } catch { $state = '' }
                if ($state -in 'Succeeded', 'Failed', 'Canceled') { break }
                if ($PollSeconds -gt 0) { Start-Sleep -Seconds $PollSeconds }
            } while ([datetime]::UtcNow -lt $deadline)
            $diff = @(Test-SitRunLimitApplied -Job $now -Before $job)
            if ($diff.Count -or $state -ne 'Succeeded') {
                $why = if ($diff.Count) { $diff -join '; ' } else { "provisioning $(if ($state) { $state } else { 'not finished' })" }
                & $row "$name was set to the run limit ($($p.Changes -join ', ')); the read-back differs" 'error' $why
                & $add $name 'failed' "$name was set to the run limit, but the read-back differs ($why) - the next run tries again"; continue
            }
            $msg = "$name set to the run limit ($($p.Changes -join ', ')); read back"
            & $row $msg 'ok' ''
            & $add $name 'applied' $msg
        } catch { & $add $name 'failed' "$name could not be checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" }
    }
    $r = $results.ToArray()
    [pscustomobject]@{ Results = $r; Lines = @($r | ForEach-Object Line)
        Applied = @($r | Where-Object Action -eq 'applied').Count; Failed = @($r | Where-Object Action -eq 'failed').Count; NotGranted = @($r | Where-Object Action -eq 'not-granted').Count }
}

function New-SitRunLimitState {
    <# Pure. What the updater records in releases/runlimit-state.json after every run (non-secret; the portal reads the
       releases container): { state = ok | applied | failed | not-granted; message; jobs = @({ job; action }); atUtc }. #>
    param([Parameter(Mandatory)]$Result, [datetime]$NowUtc = [datetime]::UtcNow)
    $state = if ($Result.Failed) { 'failed' } elseif ($Result.NotGranted) { 'not-granted' } elseif ($Result.Applied) { 'applied' } else { 'ok' }
    $msg = switch ($state) {
        'failed' { 'the run limit of a job could not be kept - the update job tries again on its next run' }
        'not-granted' { $script:SitJobRunLimitNotGrantedText }
        default { '' }
    }
    [ordered]@{ state = $state; message = $msg; limitSec = $script:SitJobRunLimitSec
        jobs = @($Result.Results | ForEach-Object { [ordered]@{ job = "$($_.Job)"; action = "$($_.Action)" } })
        atUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}
