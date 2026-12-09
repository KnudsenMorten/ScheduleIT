#Requires -Version 7.2
<#
  Invoke-SitJob.ps1 -- the ScheduleIT local runner. Every \ScheduleIT\<job> scheduled task calls this, as the job's
  identity (SYSTEM or a gMSA). One run:

    1. reads the job from the local job list (C:\ProgramData\ScheduleIT\config\jobs.json, pulled by the agent)
    2. schedule gate (e.g. first workday), one-instance lock, trigger info (schedule / manual / rerun, who)
    3. per task: path must be under an ALLOWED ROOT (agent.json, admin-only) and match its pinned SHA-256 -> else REFUSED
    4. runs the task, streams stdout/stderr line by line to the local log and (every ~3 s) to Azure (append blob + run row)
    5. timeout -> kills the WHOLE process tree; stop request (queue\<job>.stop) -> same, status Stopped
    6. writes one result record (local JSON always; Azure best effort, the agent re-sends anything that did not arrive)

  Wait-for (policy.after, phase 5): a scheduled / chained / retried / caught-up start first waits for the jobs it names
  (their latest run in the run store); not met within the minutes given -> status Blocked, no task runs.
  A maintenance window in 'catchup' mode leaves queue\<job>.catchup.json; the agent starts the job ONCE when it ends.

  Exit code: 0 succeeded/skipped, 1 failed, 2 refused, 3 timed out, 4 stopped, 5 blocked (wait-for).
  Azure being unreachable NEVER fails or delays a job: live sync is best effort, the local record is the truth.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$JobId,
    [ValidateSet('schedule', 'manual', 'rerun', 'retry', 'chain', 'remote', 'catchup')][string]$Trigger = 'schedule'
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $here 'ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $here 'ScheduleIT\ScheduleIT.psm1') -Force

$paths = Get-SitPaths
$cfg   = Get-SitAgentConfig
$acct  = $cfg.storageAccount
$hostName = $env:COMPUTERNAME.ToLowerInvariant()
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name

function Write-RunnerLog([string]$Msg, [string]$Level = 'INFO') {
    $line = '[{0}] [{1}] [scheduleit] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Msg
    $script:pending.Add($line); [IO.File]::AppendAllText($script:logFile, $line + "`n")
}

# ---- job + gate -------------------------------------------------------------------------------------------------
$list = Read-SitJobList
$job = $list.jobs | Where-Object { $_.id -eq $JobId } | Select-Object -First 1
if (-not $job) { Write-Error "job '$JobId' is not in the local job list"; exit 2 }

# trigger info written by the agent for run-now / rerun (consumed; ignored when older than 10 min)
$by = 'schedule'; $attempt = 1; $runParams = @{}; $dryRun = $false
$policy = if ($job.Contains('policy') -and $job.policy) { $job.policy } else { @{} }
$trigFile = Join-Path $paths.Queue "$JobId.trigger.json"
if (Test-Path -LiteralPath $trigFile) {
    $trigText = try { Get-Content -LiteralPath $trigFile -Raw } catch { '' }
    try {
        $ti = $trigText | ConvertFrom-Json -AsHashtable
        $fresh = ([datetime]::UtcNow - (ConvertTo-SitUtc $ti.queuedUtc)).TotalMinutes -lt 10
        # a dry run that cannot be honoured is never started as a real run (phase 4: fail closed)
        if ($ti.dryRun -and -not $fresh) { Remove-Item -LiteralPath $trigFile -Force -ErrorAction SilentlyContinue; Write-Error "job '$JobId': the dry-run request is older than 10 minutes - not started"; exit 2 }
        if ($fresh) {
            $Trigger = $ti.trigger; $by = $ti.requestedBy
            if ($ti.attempt) { $attempt = [int]$ti.attempt }
            if ($ti.params) { $runParams = $ti.params }
            if ($ti.dryRun) { $dryRun = $true }
        }
    } catch { if ("$trigText" -match 'dryRun') { Remove-Item -LiteralPath $trigFile -Force -ErrorAction SilentlyContinue; Write-Error "job '$JobId': the dry-run request cannot be read - not started"; exit 2 } }
    Remove-Item -LiteralPath $trigFile -Force -ErrorAction SilentlyContinue
}
# a PAUSED server runs nothing (the agent writes state\paused from the portal's Pause; triggers are also off)
$pausedFlag = Join-Path $paths.State 'paused'
if (Test-Path -LiteralPath $pausedFlag) { Write-Host "this server is PAUSED in ScheduleIT ($((Get-Content -LiteralPath $pausedFlag -Raw).Trim())) - '$JobId' not started"; exit 0 }
# a MAINTENANCE WINDOW (rules.maintenance: all / this group / this server) stops scheduled AND chained starts; run-now still works
$mw = Test-SitInMaintenance $list $job
if ($mw -and $Trigger -in 'schedule', 'chain', 'retry', 'catchup') {
    # a 'catchup' window (phase 5): the skipped start runs ONCE when the window ends - only for an active job that was due
    $cu = ''
    if ((Get-SitMaintenanceMode $mw) -eq 'catchup' -and $job.enabled -and ($Trigger -ne 'schedule' -or (Test-SitDateMatch $job.schedule (Get-Date).Date (Get-SitJobCalendar $job $list)))) {
        try { New-SitCatchUpRequest -JobId $JobId -Window $mw -Trigger $Trigger | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $paths.Queue "$JobId.catchup.json") -Encoding utf8; $cu = ' - it starts once when the window ends' }
        catch { $cu = " - the catch-up could not be queued: $($_.Exception.Message)" }
    }
    Write-Host "job '$JobId': maintenance window $($mw.id) ($($mw.scope) $($mw.name), until $($mw.toUtc): $($mw.reason)) - not started$cu"; exit 0
}
if ($Trigger -eq 'catchup' -and -not $job.enabled) { Write-Host "job '$JobId' is disabled in the job list; catch-up start ignored"; exit 0 }
if ($Trigger -eq 'schedule') {
    if (-not $job.enabled) { Write-Host "job '$JobId' is disabled in the job list; scheduled start ignored"; exit 0 }
    if (-not (Test-SitDateMatch $job.schedule (Get-Date).Date (Get-SitJobCalendar $job $list))) { Write-Host "job '$JobId': not due today ($(Format-SitSchedule $job.schedule)$(if (Test-SitHoliday (Get-Date).Date) { ', public holiday' }))"; exit 0 }
}
# run parameters: only what the job declares, only allowed values (the web checked them; checked again here)
foreach ($k in @($runParams.Keys)) {
    $d = @($policy.params) | Where-Object { $_ -and $_.name -eq $k } | Select-Object -First 1
    $v = [string]$runParams[$k]
    $ok = $d -and $v -notmatch '[\r\n\x00`"'']' -and ((-not $d['values']) -or $v -cin @($d['values'])) -and ((-not $d['pattern']) -or $v -match "^(?:$($d['pattern']))$")   # ['x']: not the hashtable's own properties
    if (-not $ok) { Write-Error "parameter '$k' = '$v' is not allowed for $JobId - run refused"; exit 2 }
}

# ---- one instance per job ---------------------------------------------------------------------------------------
$mutex = [Threading.Mutex]::new($false, "Global\ScheduleIT-job-$JobId")
if (-not $mutex.WaitOne(0)) { Write-Host "job '$JobId' is already running; this start is skipped"; exit 0 }

# ---- run record -------------------------------------------------------------------------------------------------
$runId   = New-SitRunId $JobId
$start   = Get-Date
$day     = $start.ToString('yyyyMMdd')
$logDir  = Join-Path $paths.Logs $JobId
$runDir  = Join-Path $paths.Runs $start.ToString('yyyy-MM')
foreach ($d in $logDir, $runDir, $paths.Pending) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
$script:logFile = Join-Path $logDir "$runId.log"
$script:pending = [System.Collections.Generic.List[string]]::new()
$logBlob = "$JobId/$runId.log"
$stopFile = Join-Path $paths.Queue "$JobId.stop"
if (Test-Path -LiteralPath $stopFile) { Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue }   # stale

$rec = [ordered]@{
    PartitionKey = $day; RowKey = $runId; JobId = $JobId; JobName = $job.name; Group = $job.group; Host = $hostName
    Runner = 'local'; RunAs = $me; Trigger = $Trigger; TriggeredBy = $by; Status = 'Running'
    StartUtc = $start.ToUniversalTime(); EndUtc = $null; DurationSec = $null; ExitCode = $null
    CurrentTask = ''; TaskCount = @($job.tasks).Count; TaskResults = '[]'; LogBlob = $logBlob; LogLines = 0
    HeartbeatUtc = [datetime]::UtcNow; PeakWorkingSetMB = $null; CpuSec = $null; Message = ''
    JobListVersion = ($list.version ?? '')
    Attempt = $attempt; Params = $(if ($runParams.Count) { $runParams | ConvertTo-Json -Compress } else { $null })
    DryRun = $(if ($dryRun) { $true } else { $null })   # phase 4: History marks it; a dry run changes nothing
    # PERF-REGRESS-1: the ScheduleIT version that RAN this run (the agent's VERSION), sent as the heartbeat's LastRun.version
    SitVersion = "$(Get-Content (Join-Path $here 'VERSION') -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
}
$script:azureOk = $true
$script:logCreated = $false
function Sync-Azure([switch]$Final) {
    $rec.HeartbeatUtc = [datetime]::UtcNow
    if (-not $acct -or -not $script:azureOk) { return }
    try {
        if (-not $script:logCreated) { Add-SitAppendBlob -Account $acct -Container logs -Name $logBlob -Text '' -Create; $script:logCreated = $true }
        if ($script:pending.Count) {
            $text = ($script:pending -join "`n") + "`n"; $script:pending.Clear()
            Add-SitAppendBlob -Account $acct -Container logs -Name $logBlob -Text $text
        }
        Set-SitTableEntity -Account $acct -Table runs -Entity $rec
    } catch {
        # never fail the job over telemetry: stop live sync, the agent uploads the full record + log later
        $script:azureOk = $false
        [IO.File]::AppendAllText($script:logFile, ('[{0}] [WARN] [scheduleit] live sync to Azure stopped: {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $_.Exception.Message) + "`n")
    }
}
function Save-Record {
    $json = $rec | ConvertTo-Json -Depth 5
    Set-Content -LiteralPath (Join-Path $runDir "$runId.json") -Value $json -Encoding utf8
    if (-not $script:azureOk -or -not $acct) { Set-Content -LiteralPath (Join-Path $paths.Pending "$runId.json") -Value $json -Encoding utf8 }
}

Write-RunnerLog "run $runId of '$($job.name)' ($JobId) started by $Trigger ($by) as $me on $hostName"
if ($dryRun) { Write-RunnerLog 'DRY RUN: reads run, every change through ScheduleIT.Common is only recorded (PLANNED CHANGE lines)' }
Save-Record; Sync-Azure

# ---- tasks ------------------------------------------------------------------------------------------------------
$deadline = $start.AddMinutes([int]$job.timeoutMinutes)
$results = [System.Collections.Generic.List[object]]::new()
$final = 'Succeeded'; $finalExit = 0; $msg = ''; $failKind = ''; $errDetail = ''   # FailKind: secret = a job secret not readable (the uplink's sit-run-0007), platform-5xx = Key Vault answered 5xx (sit-run-0008); ErrorDetail = the deciding error (UPLINK-CAUSES-1238)
$findings = [System.Collections.Generic.List[string]]::new()   # "ACTION REQ:" lines (Get-SitFinding) - the run stays green, the watcher mails them
$peakWs = 0L; $cpu = 0.0
$pwshExe = Join-Path $PSHOME 'pwsh.exe'

# job secrets: Key Vault secrets the job NAMES, read with THIS server's managed identity at run time, handed to the
# task as environment variables; their values are masked in every log line. Never in the job list, never on disk.
$secretEnv = @{}; $script:mask = [System.Collections.Generic.List[string]]::new()
foreach ($s in @($policy.secrets)) {
    if (-not $s) { continue }
    try { $v = Get-SitKeyVaultSecret -VaultName $s.vault -Name $s.name; $secretEnv[$s.env] = $v; if ("$v".Length -ge 4) { $script:mask.Add("$v") } }
    catch { Write-RunnerLog "secret $($s.vault)/$($s.name) could not be read with this server's identity: $($_.Exception.Message)" 'ERROR'; $final = 'Failed'; $finalExit = 1; if (Test-SitKeyVaultRefusal "$($_.Exception.Message)") { $failKind = 'secret' } elseif (Test-SitPlatform5xx "$($_.Exception.Message)") { $failKind = 'platform-5xx' }   # only Key Vault's own refusal is the customer's configuration; Key Vault's own 5xx after the retries = platform-5xx (UPLINK-CAUSES-1238); a token / network error stays a plain failure (reviews 2026-11-30)
        $errDetail = "$($_.Exception.Message)"
        $msg = "secret $($s.vault)/$($s.name) not readable" }
}
if ($secretEnv.Count) { Write-RunnerLog "$($secretEnv.Count) secret(s) handed to the task as environment variables: $(@($secretEnv.Keys) -join ', ') (values masked)" }
function Hide([string]$l) { foreach ($m in $script:mask) { $l = $l.Replace($m, '***') }; $l }

# ---- wait-for (policy.after, ADMIN-UX-1 phase 5): the dependencies' latest runs, from the run store -----------------
# A start by a person (run now / rerun / remote) does not wait. The decision is Get-SitWaitDecision (ScheduleIT.Schedule.ps1).
function Get-DependencyRuns([string[]]$Ids) {
    $from = (Get-Date).AddDays(-2).ToString('yyyyMMdd')   # run rows are partitioned by their local start day
    if ($acct) {
        try { return @(foreach ($d in $Ids) { Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey ge '$from' and JobId eq '$d'" }) }   # ids are [a-z0-9-] (validated)
        catch { Write-RunnerLog "wait-for: the run store could not be read ($($_.Exception.Message)) - using this server's own run records" 'WARN' }
    }
    @(foreach ($m in (Get-Date), (Get-Date).AddMonths(-1)) {
        foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $paths.Runs $m.ToString('yyyy-MM')) -Filter *.json -ErrorAction SilentlyContinue)) {
            try { $r = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json; if ($r.JobId -in $Ids) { $r } } catch { }
        }
    })
}
$after = @($policy.after | Where-Object { $_ })
if ($after.Count -and $final -eq 'Succeeded' -and $Trigger -in 'schedule', 'chain', 'retry', 'catchup') {
    $waitFrom = [datetime]::UtcNow; $lastSay = ''; $ids = @($after | ForEach-Object { [string]$_['job'] } | Select-Object -Unique)
    Write-RunnerLog "wait-for: $(($after | ForEach-Object { "$($_['job']) $(([string]$_['status']).ToLowerInvariant()) (up to $($_['withinMinutes']) min)" }) -join ', ')"
    while ($true) {
        $wd = Get-SitWaitDecision -After $after -Runs (Get-DependencyRuns $ids) -StartUtc $waitFrom -NowUtc ([datetime]::UtcNow)
        if ($wd.decision -eq 'run') { if ($lastSay) { Write-RunnerLog "wait-for: met after $([int]([datetime]::UtcNow - $waitFrom).TotalMinutes) min" 'OK' }; break }
        if ($wd.decision -eq 'blocked') { $final = 'Blocked'; $finalExit = 5; $msg = "blocked: $($wd.reason)"; Write-RunnerLog "BLOCKED: $($wd.reason) - no task started" 'ERROR'; break }
        if (Test-Path -LiteralPath $stopFile) { $final = 'Stopped'; $finalExit = 4; $msg = "Stopped while waiting ($((Get-Content -LiteralPath $stopFile -Raw).Trim()))"; Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue; Write-RunnerLog $msg 'ERROR'; break }
        if ($wd.reason -ne $lastSay) { Write-RunnerLog "wait-for: waiting - $($wd.reason)"; $lastSay = $wd.reason }
        $rec.CurrentTask = "waiting for $($ids -join ', ')"; Sync-Azure
        Start-Sleep -Seconds 30
    }
    $rec.CurrentTask = ''
    $deadline = (Get-Date).AddMinutes([int]$job.timeoutMinutes)   # the job's own timeout counts from when its tasks start
}

$i = 0
foreach ($t in @($job.tasks)) {
    if ($final -ne 'Succeeded') { break }   # a secret could not be read: do not start
    $i++
    $rec.CurrentTask = "$i/$($rec.TaskCount) $($t.name)"
    $tr = [ordered]@{ name = $t.name; status = ''; exitCode = $null; startUtc = [datetime]::UtcNow.ToString('o'); durationSec = $null }

    # -- gate: allowed root + pinned hash
    $refuse = $null; $pr = $null
    # a dry run runs ONLY package tasks whose version supports it (phase 4): any other task would change things for real
    if ($dryRun -and $t.type -ne 'package') { $refuse = "dry run: task '$($t.name)' is a $($t.type) task - only a package that supports a dry run can run as one" }
    elseif ($t.type -eq 'package') {
        # an approved script package (part 2e): the server's own opt-in, then the approved version unpacked into this
        # run's own folder and re-checked there; it runs in ConstrainedLanguage after its libraries load
        $refuse = Test-SitPackageOptIn -Config $cfg -RunAs $me
        if (-not $refuse) {
            try {
                $pr = Initialize-SitPackageRun -PackageId $t.package -Version $t.version -WorkRoot (Join-Path $paths.Root 'work') -RunId $runId -JobTimeoutMinutes ([int]$job.timeoutMinutes) -DryRun:$dryRun
                foreach ($w in $pr.Waiting) { Write-RunnerLog "package $($t.package) $w - the newest ready version runs instead" 'WARN' }
                # secret values: resolved here ONLY to mask them in the log (the job resolves them itself); unreadable = needs input
                foreach ($sr in $pr.SecretRefs) {
                    try { $sv = Get-SitKeyVaultSecret -VaultName ([string]$sr.vault) -Name ([string]$sr.name); if ("$sv".Length -ge 4) { $script:mask.Add("$sv") } }
                    catch { throw "needs input: the secret $($sr.vault)/$($sr.name) cannot be read with this job's identity" }
                }
                Write-RunnerLog "package $($t.package) $($pr.Version) (hash $($pr.PackageHash.Substring(0, 12)), approved by $($pr.ApprovedBy)$(if ($pr.SingleAdmin) { ', single-admin mode' }))$(if ($pr.LibraryInfo) { " with $($pr.LibraryInfo -join ', ')" }) - re-checked, ConstrainedLanguage"
            } catch {
                $refuse = "package $($t.package): $(($_.Exception.Message -split "`n")[0])"
                Remove-Item -LiteralPath (Join-Path (Join-Path $paths.Root 'work') $runId) -Recurse -Force -ErrorAction SilentlyContinue   # a half-made run folder
            }
        }
    }
    elseif (-not (Test-SitAllowedPath $t.path @($cfg.allowedRoots))) { $refuse = "path '$($t.path)' is outside the allowed roots ($(@($cfg.allowedRoots) -join '; '))" }
    elseif (-not (Test-Path -LiteralPath $t.path)) { $refuse = "file not found: $($t.path)" }
    else { $refuse = Test-SitTaskPin -Task $t -AllowedRoots @($cfg.allowedRoots) -JobId $JobId }   # the script AND every file it loads
    if ($refuse) {
        Write-RunnerLog "REFUSED task '$($t.name)': $refuse" 'ERROR'
        $tr.status = 'Refused'; $results.Add($tr); $final = 'Refused'; $finalExit = 2; $msg = $refuse; break
    }

    # -- start
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $q = "`"$($t.path)`""; $a = [string]$t.arguments
    switch ($t.type) {
        'package'    { $psi.FileName = $pwshExe; $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$($pr.Bootstrap)`" -Entry `"$($pr.Entry)`" -Common `"$(Join-Path $here 'ScheduleIT.Common\ScheduleIT.Common.psm1')`" -Library `"$($pr.Libraries -join ';')`" -CustomerLibrary `"$(@($pr.CustomerLibraries) -join ';')`"" }
        'pwsh'       { $psi.FileName = $pwshExe; $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File $q $a" }
        'powershell' { $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'; $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File $q $a" }
        'python'     {   # agent.json 'python' (full path) wins; else the py launcher; else python.exe on PATH
            $py = if ($cfg.PSObject.Properties['python'] -and $cfg.python) { $cfg.python } elseif (Test-Path (Join-Path $env:SystemRoot 'py.exe')) { Join-Path $env:SystemRoot 'py.exe' } else { 'python.exe' }
            $psi.FileName = $py; $psi.Arguments = "$(if ($py -like '*py.exe' -and $py -notlike '*python.exe') { '-3 ' })-u $q $a"; $psi.Environment['PYTHONUNBUFFERED'] = '1' }
        'azcli'      {   # ScheduleIT's own az runner: signs az in with THIS server's managed identity, private config per run
            $psi.FileName = $pwshExe; $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot 'Invoke-SitAzCli.ps1')`" -File $q -RunId $runId" }
        'cmd'        { $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'; $psi.Arguments = "/d /c `"$q $a`"" }
        default      { $psi.FileName = $t.path; $psi.Arguments = $a }
    }
    # run parameters (already validated): PowerShell gets them as named parameters, every type also as SIT_PARAM_<NAME>
    foreach ($k in @($runParams.Keys)) {
        $psi.Environment["SIT_PARAM_$($k.ToUpperInvariant())"] = [string]$runParams[$k]
        if ($t.type -in 'pwsh', 'powershell', 'package') { $psi.Arguments += " -$k `"$([string]$runParams[$k])`"" }   # double quotes: -File does not strip single quotes; values never contain quotes (validated)
    }
    foreach ($k in $secretEnv.Keys) { $psi.Environment[$k] = $secretEnv[$k] }
    $psi.Arguments = $psi.Arguments.TrimEnd()
    $psi.WorkingDirectory = if ($pr) { $pr.PackageDir } elseif ($t.workingDirectory) { $t.workingDirectory } else { Split-Path -Parent $t.path }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.Environment['SCHEDULEIT_RUN_ID'] = $runId; $psi.Environment['SCHEDULEIT_JOB_ID'] = $JobId
    if ($pr) { $psi.Environment['SIT_VARIABLES_FILE'] = $pr.ValuesFile }
    if ($dryRun) { $psi.Environment['SIT_DRYRUN'] = '1' } else { [void]$psi.Environment.Remove('SIT_DRYRUN') }   # the package's process only
    Write-RunnerLog "task $i/$($rec.TaskCount) '$($t.name)': $($psi.FileName) $($psi.Arguments)"

    $p = [Diagnostics.Process]::Start($psi)
    $tStart = Get-Date
    $outTask = $p.StandardOutput.ReadLineAsync(); $errTask = $p.StandardError.ReadLineAsync()
    $outDone = $false; $errDone = $false
    $lastSync = Get-Date; $killedFor = $null
    while (-not ($outDone -and $errDone)) {
        $got = $false
        if (-not $outDone -and $outTask.IsCompleted) {
            $line = $outTask.Result
            if ($null -eq $line) { $outDone = $true } else { $line = Hide $line; $fi = Get-SitFinding $line; if ($fi) { $findings.Add($fi) }; $script:pending.Add($line); [IO.File]::AppendAllText($script:logFile, $line + "`n"); $rec.LogLines++; $outTask = $p.StandardOutput.ReadLineAsync(); $got = $true }
        }
        if (-not $errDone -and $errTask.IsCompleted) {
            $line = $errTask.Result
            if ($null -eq $line) { $errDone = $true } else { $l2 = "[stderr] $(Hide $line)"; $fi = Get-SitFinding $l2; if ($fi) { $findings.Add($fi) }; $script:pending.Add($l2); [IO.File]::AppendAllText($script:logFile, $l2 + "`n"); $rec.LogLines++; $errTask = $p.StandardError.ReadLineAsync(); $got = $true }
        }
        try { $p.Refresh(); if (-not $p.HasExited) { $peakWs = [math]::Max($peakWs, $p.PeakWorkingSet64) } } catch { }
        if (-not $killedFor) {
            if ((Get-Date) -gt $deadline) { $killedFor = 'TimedOut' }
            elseif (Test-Path -LiteralPath $stopFile) { $killedFor = 'Stopped' }
            if ($killedFor) {
                $who = if ($killedFor -eq 'Stopped') { try { (Get-Content -LiteralPath $stopFile -Raw).Trim() } catch { '?' } } else { "timeout $($job.timeoutMinutes) min" }
                Write-RunnerLog "$($killedFor.ToUpper()): killing the process tree of pid $($p.Id) ($who)" 'ERROR'
                try { $p.Kill($true) } catch { Write-RunnerLog "kill failed: $($_.Exception.Message)" 'ERROR' }
                Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue
                $msg = "$killedFor ($who)"
            }
        }
        if (((Get-Date) - $lastSync).TotalSeconds -ge 3) { Sync-Azure; $lastSync = Get-Date }
        if (-not $got) { Start-Sleep -Milliseconds 150 }
    }
    $p.WaitForExit()
    try { $cpu += $p.TotalProcessorTime.TotalSeconds } catch { }
    if ($pr) { Remove-Item -LiteralPath $pr.Dir -Recurse -Force -ErrorAction SilentlyContinue }   # the run's copy goes with the run
    $code = $p.ExitCode
    $tr.exitCode = $code; $tr.durationSec = [int]((Get-Date) - $tStart).TotalSeconds
    if ($killedFor) { $tr.status = $killedFor; $final = $killedFor; $finalExit = if ($killedFor -eq 'TimedOut') { 3 } else { 4 } }
    elseif ($code -eq 0) { $tr.status = 'Succeeded' }
    else { $tr.status = 'Failed' }
    $results.Add($tr)
    Write-RunnerLog "task $i/$($rec.TaskCount) '$($t.name)' -> $($tr.status) (exit $code, $($tr.durationSec) s)" $(if ($tr.status -eq 'Succeeded') { 'OK' } else { 'ERROR' })
    if ($killedFor) { break }
    if ($tr.status -eq 'Failed') {
        if ($t.continueOnError) { if ($final -eq 'Succeeded') { $final = 'Failed'; $finalExit = 1; $msg = "task '$($t.name)' exit $code (continued)" } }
        else { $final = 'Failed'; $finalExit = 1; $msg = "task '$($t.name)' exit $code"; break }
    }
}

# ---- finish -----------------------------------------------------------------------------------------------------
$end = Get-Date
$rec.Status = $final; $rec.ExitCode = $finalExit; $rec.EndUtc = $end.ToUniversalTime(); if ($failKind) { $rec.FailKind = $failKind }; if ($errDetail) { $rec.ErrorDetail = Hide $errDetail }
$rec.DurationSec = [int]($end - $start).TotalSeconds; $rec.CurrentTask = ''
$rec.TaskResults = ($results | ConvertTo-Json -Depth 4 -Compress -AsArray)
$rec.PeakWorkingSetMB = [int]($peakWs / 1MB); $rec.CpuSec = [math]::Round($cpu, 1); $rec.Message = $msg
$rec.Findings = $findings.Count; $rec.FindingsHash = Get-SitFindingsHash $findings.ToArray()
if ($findings.Count) { $rec.Message = (@("$($findings.Count) finding(s) need action: $($findings[0])") + @($msg | Where-Object { $_ })) -join ' - ' }

# ---- retry policy: a Failed / TimedOut run is tried again (never a Refused or Stopped one: those need a person) -------
$retry = $policy.retry
if (-not $dryRun -and $final -in 'Failed', 'TimedOut' -and $retry -and $attempt -le [int]$retry['count']) {   # a dry run is never retried (a retry would be a real run)
    $nb = [datetime]::UtcNow.AddMinutes([int]$retry.delayMinutes)
    @{ jobId = $JobId; attempt = $attempt + 1; notBeforeUtc = $nb.ToString('o'); requestedBy = $by } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $paths.Queue "$JobId.retry.json") -Encoding utf8
    $rec.RetryPending = $true
    $rec.Message = "$msg - retry $attempt/$($retry['count']) at $($nb.ToLocalTime().ToString('HH:mm'))"
    Write-RunnerLog "attempt $attempt failed; retry $($attempt)/$($retry['count']) in $($retry.delayMinutes) min" 'WARN'
}
Write-RunnerLog "run $runId finished: $final in $($rec.DurationSec) s$(if ($msg) { " - $msg" })" $(if ($final -eq 'Succeeded') { 'OK' } else { 'ERROR' })
Sync-Azure -Final
Save-Record
$mutex.ReleaseMutex(); $mutex.Dispose()

# ---- chains: start the next job(s) - on success, on failure (after the last retry), or always ------------------------
$chain = $policy.chain
if ($chain -and $dryRun) { Write-RunnerLog 'chain: not started after a dry run (the next jobs would run for real)' 'WARN' }
elseif ($chain -and -not $rec['RetryPending'] -and $final -notin 'Refused', 'Blocked') {   # refused / blocked need a person, as a retry does
    $next = @(@($chain.onFinish) + @(if ($final -eq 'Succeeded') { $chain.onSuccess } else { $chain.onFailure })) | Where-Object { $_ } | Select-Object -Unique
    foreach ($n in $next) {
        $target = $list.jobs | Where-Object { $_.id -eq $n } | Select-Object -First 1
        # a job on the SHARED Azure runner (ADMIN-UX-1 phase 3) is started through the cloud commands ('cloud' partition):
        # the commands job (or the updater within 15 min) enqueues it on its profile's queue
        $shared = $target -and (Get-Command Test-SitSharedRunnerJob -ErrorAction SilentlyContinue) -and (Test-SitSharedRunnerJob $target)
        if (-not $target -or ($target.runner -ne 'local' -and -not $shared)) { Write-RunnerLog "chain: '$n' is not a local job or an Azure job on the shared runner - skipped" 'WARN'; continue }
        $th = if ($shared) { 'cloud' } else { ([string]$target.host).ToLowerInvariant() }
        try {
            Set-SitTableEntity -Account $acct -Table commands -Entity @{ PartitionKey = $th; RowKey = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmssfff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
                Action = 'chain'; JobId = $n; RequestedBy = "chain:$JobId ($final)"; Status = 'Queued'; QueuedUtc = [datetime]::UtcNow }
            Write-RunnerLog "chain: $final -> started '$n' on $th" 'OK'
        } catch { Write-RunnerLog "chain to '$n' could not be queued: $($_.Exception.Message)" 'ERROR' }
    }
    if ($next) { Sync-Azure -Final }
}
exit $finalExit
