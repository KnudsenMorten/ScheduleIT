# ScheduleIT.QueueStart.ps1 -- QUEUE-START-1 (owner decision d9d532f5, 2026-12-11 "A) Queue start"; framework RIGHTS-1 v2
# point 7b, second half): an engine starts a job that runs as ANOTHER identity only through that job's queue. Dot-sourced by
# ScheduleIT.psm1.
#
# The three jobs the engine (caj-sit-commands, id-sit-commands) starts today with Container Apps Jobs Contributor:
#   caj-sit-intune-check      (id-sit-intune-check: Intune read)            -> queue sit-intune-check
#   caj-sit-dismiss-riskyuser (id-sit-dismiss-riskyuser: IdentityRiskyUser.ReadWrite.All) -> queue sit-dismiss-riskyuser
#   caj-sit-pkg-proof         (id-sit-pkg-none, the proof package's runner)  -> queue sit-pkg-proof
# A start right allows a start WITH an override (image / command / env) under the job's identity = that job's rights. The
# queue start replaces it: id-sit-commands holds Storage Queue Data Message Sender on the job's ONE queue, the job is
# event-triggered by an azure-queue scale rule on that queue with its OWN identity (Queue Data Reader + Message Processor on
# that queue only), and the job checks each message itself (Test-SitQueueStartMessage: the schema, its own job name, the
# allowed fields, size and age); anything else is refused, recorded as a Refused run and never run.
#
# The SWITCH is the rights file (Get-SitQueueStartState): a job is started through its queue only when the file holds every
# row the queue start needs - the starter's sender, the job's own receive, the PLANNER's sender (the job's SCHEDULED runs must
# reach its queue too: an event-triggered job has no cron) - and no longer lists the starter's Jobs Contributor on it. The
# planner is id-sit-updater (owner decision f750ea9c, 2026-12-11 "A) Updater may send to the 3 queues (recommended)"): its
# Message Sender on the three queues, and the shared runner's planner (Get-SitSharedRunPlan -QueueStartJobs) enqueues each
# scheduled run as a delayed start message. Since 1.2.48 the file lists all of it and no Jobs Contributor of the engine on
# the three jobs, so all three are ON. The updater's OWN job rights and fallback starts are not part of this (Invardia
# 2026-12-11, d9d532f5 covers the engine and web).
# Everything that decides is pure here (tests/ScheduleIT.QueueStart.Tests.ps1); Send-SitQueueStart is the one IO.

$script:SitQueueStartJobs = [ordered]@{
    'caj-sit-intune-check'      = @{ Queue = 'sit-intune-check'; Role = 'intune-check' }
    'caj-sit-dismiss-riskyuser' = @{ Queue = 'sit-dismiss-riskyuser'; Role = 'dismiss-riskyuser' }
    'caj-sit-pkg-proof'         = @{ Queue = 'sit-pkg-proof'; Role = 'pkg-none' }
}
$script:SitQueueStartStarter = 'commands'   # the engine: the only starter the decision covers
$script:SitQueueStartPlanner = 'updater'    # who would enqueue the scheduled runs - its sender is the OPEN question
$script:SitQueueStartFields = @('v', 'job', 'trigger', 'triggeredBy', 'runId', 'atUtc')
$script:SitQueueStartTriggers = @('manual', 'rerun', 'chain', 'schedule')
$script:SitQueueStartMaxBytes = 1024        # a start message is ~250 bytes; anything larger is not ours
$script:SitQueueStartMaxAgeMin = 15         # a manual start picked up later than this is refused (never a surprise run)
$script:SitQueueStartLateMin = 60           # a scheduled start: the shared runner's late limit
$script:SitQueueStartAheadMin = 5           # a start dated further ahead than this (clock skew allowed) is refused

function Get-SitQueueStartJobs { @($script:SitQueueStartJobs.Keys) }

function Get-SitQueueStartQueue {
    <# Pure. The queue of a queue-start job (-ContainerJob), $null for any other job. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ContainerJob)
    if ($script:SitQueueStartJobs.Contains($ContainerJob)) { return $script:SitQueueStartJobs[$ContainerJob].Queue }
    $null
}

function Get-SitQueueStartState {
    <# Pure. Per queue-start job, which rows of the rights file (-Rights) its queue start needs are there:
         Starter  = id-sit-commands: Storage Queue Data Message Sender@<st>/queues/<q>
         Receive  = the job's own identity: Storage Queue Data Message Processor + Reader@<st>/queues/<q>
         Planner  = id-sit-updater: Storage Queue Data Message Sender@<st>/queues/<q> (its scheduled runs; owner decision f750ea9c)
         OldRight = id-sit-commands still lists Container Apps Jobs Contributor@<caj>/<job>
       On = Starter, Receive and Planner there AND OldRight gone. -> [ { Job; Queue; Role; Starter; Receive; Planner;
       OldRight; On; Missing = [what keeps it off] } ] in the order of the three jobs. #>
    param([Parameter(Mandatory)]$Rights)
    $rows = { param($role) @(@(@($Rights.roles | Where-Object { "$($_.role)" -eq $role })[0].rights.azure) | Where-Object { $_ } | ForEach-Object { ("$_" -replace '\s*\[[^\]]*\]', '').Trim() }) }
    $starter = & $rows $script:SitQueueStartStarter; $planner = & $rows $script:SitQueueStartPlanner
    foreach ($job in $script:SitQueueStartJobs.Keys) {
        $q = $script:SitQueueStartJobs[$job].Queue; $role = $script:SitQueueStartJobs[$job].Role
        $own = & $rows $role
        $s = "Storage Queue Data Message Sender@<st>/queues/$q" -cin $starter
        $r = ("Storage Queue Data Message Processor@<st>/queues/$q" -cin $own) -and ("Storage Queue Data Reader@<st>/queues/$q" -cin $own)
        $p = "Storage Queue Data Message Sender@<st>/queues/$q" -cin $planner
        $o = "Container Apps Jobs Contributor@<caj>/$job" -cin $starter
        $miss = @(
            if (-not $s) { "id-sit-commands' Message Sender on $q" }
            if (-not $r) { "the job's own Queue Data Reader + Message Processor on $q" }
            if (-not $p) { "the planner's (id-sit-updater) Message Sender on $q (its scheduled runs; owner decision f750ea9c)" }
            if ($o) { "id-sit-commands still lists Container Apps Jobs Contributor on $job" }
        )
        [pscustomobject]@{ Job = $job; Queue = $q; Role = $role; Starter = $s; Receive = $r; Planner = $p; OldRight = $o; On = (-not $miss.Count); Missing = $miss }
    }
}

function Get-SitQueueStartOn {
    <# Pure. The queue-start jobs the rights file (-Rights) switches ON (Get-SitQueueStartState), sorted. #>
    param([Parameter(Mandatory)]$Rights)
    @(Get-SitQueueStartState -Rights $Rights | Where-Object On | ForEach-Object Job | Sort-Object)
}

function ConvertFrom-SitQueueStartList {
    <# Pure. The deploy's SIT_QUEUE_START value ('caj-sit-a,caj-sit-b') -> the queue-start jobs it names; anything that is
       not one of the three is dropped (an env value never widens what goes through a queue). #>
    param([AllowEmptyString()][AllowNull()][string]$Value = '')
    @("$Value" -split '[,;\s]+' | Where-Object { $_ -and $script:SitQueueStartJobs.Contains($_) } | Sort-Object -Unique)
}

function New-SitQueueStartRunId {
    <# Pure. A run id as the cloud runner writes one: yyyyMMdd-HHmmss (Copenhagen) - job id - 4 hex. #>
    param([Parameter(Mandatory)][string]$JobId, [datetime]$NowUtc = [datetime]::UtcNow, [string]$Hex = ([guid]::NewGuid().ToString('N').Substring(0, 4)))
    '{0}-{1}-{2}' -f (ConvertTo-SitCphTime $NowUtc).ToString('yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture), $JobId, $Hex.ToLowerInvariant()
}

function New-SitQueueStartMessage {
    <# Pure. The ONE message that starts a queue-start job: { v = 1; job = <its container job>; trigger; triggeredBy; runId;
       atUtc } - nothing else (no image, command, env or parameter: the job runs as deployed). #>
    param([Parameter(Mandatory)][string]$ContainerJob, [Parameter(Mandatory)][string]$JobId, [ValidateSet('manual', 'rerun', 'chain', 'schedule')][string]$Trigger = 'manual',
        [string]$TriggeredBy = '', [datetime]$AtUtc = [datetime]::UtcNow, [string]$RunId = '')
    if (-not $script:SitQueueStartJobs.Contains($ContainerJob)) { throw "$ContainerJob is not started through a queue" }
    $by = (("$TriggeredBy" -replace '[\x00-\x1f]', ' ').Trim()); if ($by.Length -gt 200) { $by = $by.Substring(0, 200) }
    if (-not $by) { $by = $Trigger }
    [ordered]@{ v = 1; job = $ContainerJob; trigger = $Trigger; triggeredBy = $by
        runId = $(if ($RunId) { $RunId } else { New-SitQueueStartRunId -JobId $JobId -NowUtc $AtUtc }); atUtc = (Get-SitUtcStamp $AtUtc) }
}

function Test-SitQueueStartMessage {
    <# Pure. The job's own check of ONE message off its queue (-Text: the queue message text, base64 JSON), for THIS job
       (-ContainerJob, -JobId: the deploy's SIT_JOB_ID). -> { Ok; Reason; Trigger; TriggeredBy; RunId; AtUtc }. Refused:
       not base64 JSON, larger than 1 KB, a field outside v / job / trigger / triggeredBy / runId / atUtc or one missing, another
       version, ANOTHER job's name, an unknown trigger, a triggeredBy that is empty, longer than 200 or holds control
       characters, a run id that is not one of this job's, a start older than 15 min (a scheduled one: 60 min) or more than
       5 min ahead. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$ContainerJob, [Parameter(Mandatory)][string]$JobId, [datetime]$NowUtc = [datetime]::UtcNow)
    $no = { param($why) [pscustomobject]@{ Ok = $false; Reason = $why; Trigger = ''; TriggeredBy = ''; RunId = ''; AtUtc = $null } }
    $raw = "$Text".Trim()
    if (-not $raw) { return (& $no 'the message is empty') }
    if ($raw.Length -gt [math]::Ceiling($script:SitQueueStartMaxBytes / 3) * 4) { return (& $no "the message is larger than $($script:SitQueueStartMaxBytes) bytes") }
    $m = $null; $bad = ''
    try { $m = ConvertFrom-SitQueueText $raw } catch { $bad = "$($_.Exception.Message)" }
    if ($bad) { return (& $no $bad) }
    foreach ($k in @($m.Keys)) { if ("$k" -cnotin $script:SitQueueStartFields) { return (& $no "unknown field '$k' in a start message") } }
    foreach ($k in $script:SitQueueStartFields) { if (-not $m.Contains($k)) { return (& $no "the start message has no '$k'") } }
    if ("$($m['v'])" -cne '1') { return (& $no "start message version '$($m['v'])' is not 1") }
    if ($m['job'] -isnot [string] -or $m['job'] -cne $ContainerJob) { return (& $no "the message names '$($m['job'])', not this job ($ContainerJob)") }
    if ($m['trigger'] -isnot [string] -or $m['trigger'] -cnotin $script:SitQueueStartTriggers) { return (& $no "trigger '$($m['trigger'])' is not allowed") }
    $by = $m['triggeredBy']
    if ($by -isnot [string] -or -not $by.Trim() -or $by.Length -gt 200 -or $by -match '[\x00-\x1f]') { return (& $no 'triggeredBy is missing, too long or holds control characters') }
    $rid = $m['runId']
    if ($rid -isnot [string] -or $rid -cnotmatch "^\d{8}-\d{6}-$([regex]::Escape($JobId))-[0-9a-f]{4}$") { return (& $no 'the run id is not one of this job''s') }
    $at = [datetime]::MinValue
    if ($m['atUtc'] -isnot [string] -or -not [datetime]::TryParseExact($m['atUtc'], [string[]]@("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", "yyyy-MM-dd'T'HH:mm:ss'Z'"), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal', [ref]$at)) {
        return (& $no 'atUtc is not an ISO-8601 UTC time') }
    $now = $NowUtc.ToUniversalTime()
    $late = if ($m['trigger'] -ceq 'schedule') { $script:SitQueueStartLateMin } else { $script:SitQueueStartMaxAgeMin }
    if (($now - $at).TotalMinutes -gt $late) { return (& $no "the start is from $($m['atUtc']), more than $late minutes ago") }
    if (($at - $now).TotalMinutes -gt $script:SitQueueStartAheadMin) { return (& $no "the start is dated $($m['atUtc']), in the future") }
    [pscustomobject]@{ Ok = $true; Reason = ''; Trigger = $m['trigger']; TriggeredBy = $by.Trim(); RunId = $rid; AtUtc = $at }
}

function Get-SitQueueStartCommandRefusal {
    <# Pure. Why a claimed cloud command (-Action) cannot be carried out for a queue-start job, $null = it can (a message):
       run with options sends no parameter (a message carries none); a dry run does not exist for a per-job Azure job; a stop
       is the updater's for its own jobs (-UpdaterOwns: the updater's fallback with its kept right) - else the job's own time
       limit ends the run (the engine holds no right on the job any more). #>
    param([Parameter(Mandatory)][string]$Action, [AllowNull()][System.Collections.IDictionary]$Params, [bool]$UpdaterOwns = $false, [string]$JobId = 'the job')
    if ($Action -in 'run', 'rerun', 'chain') {
        if ($Params -and $Params.Count) { return "$JobId is started through its queue, which carries no run parameter - use Run now without options" }
        return $null
    }
    if ($Action -eq 'stop') {
        if ($UpdaterOwns) { return 'leave' }   # left Queued for caj-sit-updater (its fallback; Invardia 2026-12-11: not in this item)
        return "$JobId is started through its queue and nothing holds a right on the job to stop it - its own time limit ends the run"
    }
    "unknown action '$Action'"
}

function Send-SitQueueStart {
    <# IO. One start message (New-SitQueueStartMessage) on the job's own queue, visible at once, kept 1 hour (the job refuses
       it after 15 min anyway). Sent with the starter's ONE right on that queue (Storage Queue Data Message Sender).
       -> the run id the job's run record will carry. #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$ContainerJob, [Parameter(Mandatory)][string]$JobId,
        [ValidateSet('manual', 'rerun', 'chain')][string]$Trigger = 'manual', [string]$TriggeredBy = '', [hashtable]$Auth = @{ Kind = 'Auto' })
    $m = New-SitQueueStartMessage -ContainerJob $ContainerJob -JobId $JobId -Trigger $Trigger -TriggeredBy $TriggeredBy
    Send-SitQueueMessage -Account $Account -Queue (Get-SitQueueStartQueue $ContainerJob) -Text (ConvertTo-SitQueueText $m) -VisibilitySec 0 -TtlSec 3600 -Auth $Auth
    $m.runId
}
