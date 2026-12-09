# ScheduleIT.Signal.ps1 -- dot-sourced by ScheduleIT.psm1. "Update now" and the FORCED update (framework 8.18 UPDATE-NOW;
# Invardia DESIGN ch 10 "Update now"; Invardia 2026-11-29 as framework owner):
#   * caj-sit-updater reads GET /api/updates/scheduleit/signal on EVERY run, always fresh (no If-None-Match - review
#     2026-11-29: nothing local can make it miss or replay a signal; a cancel or expiry at Invardia ends a forced update).
#     updateNow WITHOUT force = the normal pull in the same run.
#   * force (an environment signal only), while Invardia's live signal is forced:
#       - what it replaces is the CLOUD job code (and the canary pointer); server agents are not updated by it until every
#         agent runs 1.2.3+ (Invardia answer 2), so it never stops or touches a server job
#       - NEVER over a running USER cloud execution (Invardia answer 4): stop it (ARM), re-check, stop it again, re-check
#       - still running -> "not updated: <job> still running", retried on the next run while the signal stays forced, at
#         most 4 attempts, then final
#       - nothing runs -> the verified pull. Done when the installed (signed) version is AT LEAST the signal's: a ring that
#         moved on to a newer release counts. A held release, no release (204) or a pull failure = final "not updated".
#   * the full run = the system jobs' next cycle (no new right). The report = the watcher's NORMAL heartbeat sent out of
#     cycle with the Update block (releases/update-state.json, checked by the watcher against the signed release).

function Get-SitUpdateSignal {
    # the raised signal, or $null when nothing is asked. Never logs the key. UPDATE-RETRY-AFTER-1: a 503 / 429 is waited
    # through (Invoke-SitInvardiaCall); when it stays busy - or Invardia said busy earlier in this run - $null, said as
    # 'waiting' (the check ends: the pull after it is not asked either)
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [string]$BaseUrl = 'https://invardia.com')
    $ia = Invoke-SitInvardiaCall -What 'the update signal' -Call { Invoke-WebRequest -Method Get -Uri "$BaseUrl/api/updates/scheduleit/signal" -Headers @{ 'X-Invardia-Install-Key' = $Key } -SkipHttpErrorCheck -TimeoutSec 30 }
    if ($ia.Busy) { Write-SitLog "update signal: waiting - $($ia.Why)" WARN; return $null }
    $r = $ia.Response
    $code = [int]$r.StatusCode
    $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    if ($code -ne 200) { throw "signal HTTP $code $($text.Substring(0, [math]::Min(200, $text.Length)))" }
    $sig = $text | ConvertFrom-Json
    if (-not $sig.updateNow) { return $null }
    $sig
}

function Get-SitLiveRuns {
    # the USER CLOUD runs still running (Status Running, a heartbeat in the last 3 minutes) of the jobs in the job list -
    # the code a forced update replaces. Server jobs and the system jobs never count.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)]$JobList, [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow)
    $cloudIds = @($JobList.jobs | Where-Object { $_.runner -eq 'cloud' -and $_.containerJob } | ForEach-Object { "$($_.id)" })
    $from = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId($NowUtc.AddDays(-1), 'Europe/Copenhagen').ToString('yyyyMMdd')
    @(Get-SitTableEntity -Account $Account -Table runs -Filter "PartitionKey ge '$from'" -Auth $Auth | Where-Object {
            $_.Status -eq 'Running' -and $_.Runner -eq 'cloud' -and "$($_.JobId)" -in $cloudIds -and $_.HeartbeatUtc -and
            ((ConvertTo-SitUtc $_.HeartbeatUtc) -gt $NowUtc.AddMinutes(-3)) })
}

function Get-SitSignedInstalled {
    # the version the install RUNS: cloud-latest.json's version, only when its signed manifest verifies (else '') - a
    # release of EITHER channel (Test-SitReleasePointer: 'code' or 'community'; l32d: a Community install reported none)
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [hashtable]$Keys)
    $kp = @{}; if ($Keys) { $kp.Keys = $Keys }
    try {
        $p = (Get-SitBlob -Account $Account -Container releases -Name 'cloud-latest.json' -Auth $Auth).Content | ConvertFrom-Json
        if (-not $p.PSObject.Properties['signed']) { return '' }
        "$((Test-SitReleasePointer -Pointer $p -Name 'cloud-latest.json' @kp).version)"
    } catch { '' }
}

function New-SitForceStoppedRun {
    <# Pure (UPLINK-CAUSES-1238 / framework UPDATE-NOW point 7). The run record of a run the FORCED update stopped: the run
       row as read (still Running - its container was stopped, so its runner wrote no end), now Stopped with StopKind
       force-update, its end and duration, and a message naming the version and who ordered it. The uplink sends it as
       Outcome warning, ErrorClass force-cancelled and a Reports item sit-run-0009 / force-cancelled (Get-SitRunCodeClass);
       the heartbeat's LastRun step says cancelled with the same code. $null for a row that is not Running any more (it
       ended by itself - its own record stands). #>
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][string]$Version, [string]$By = '', [datetime]$NowUtc = [datetime]::UtcNow)
    if ("$($Run.Status)" -ne 'Running') { return $null }
    $e = @{}; foreach ($p in $Run.PSObject.Properties) { if ($p.Name -notin 'Timestamp', 'odata.etag') { $e[$p.Name] = $p.Value } }
    $e.Status = 'Stopped'; $e.StopKind = 'force-update'; $e.ExitCode = 4; $e.CurrentTask = ''; $e.EndUtc = $NowUtc; $e.HeartbeatUtc = $NowUtc
    if ($Run.PSObject.Properties['StartUtc'] -and $Run.StartUtc) { $e.DurationSec = [int][math]::Max(0, ($NowUtc - (ConvertTo-SitUtc $Run.StartUtc)).TotalSeconds) }
    $e.Message = "stopped by the forced update to $Version$(if ($By) { " (ordered by $By)" })"
    $e
}

function Invoke-SitForcedUpdate {
    # ONE attempt of a forced update; returns the state it wrote to releases/update-state.json
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName, [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring,
          [Parameter(Mandatory)]$Signal, [Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)]$JobList,
          [int]$Attempt = 1, [int]$MaxAttempts = 4, [hashtable]$Auth = @{ Kind = 'Auto' }, [scriptblock]$Audit = { param($Action, $Details, $More) },
          [int]$WaitSec = 120, [int]$PollSec = 15, [string]$BaseUrl = 'https://invardia.com', [hashtable]$Keys,
          # 1.2.22 (Invardia ruling 2026-12-05): the container jobs the caller holds a right on; a running job outside them
          # is not stopped here (it is waited for, as any run). $null = every job.
          [AllowNull()][AllowEmptyCollection()][string[]]$OwnJobs = $null)
    $arm = 'https://management.azure.com'
    $reason = "$($Signal.forceReason)".Trim(); $want = "$($Signal.version)"
    $kp = @{}; if ($Keys) { $kp.Keys = $Keys }
    Write-SitLog "FORCED update to $want (by $($Signal.by), $($Signal.raisedAt); attempt $Attempt of $MaxAttempts): $reason" WARN
    if ($Attempt -eq 1) { & $Audit 'release.force.start' "to $want by $($Signal.by): $reason" @{ Target = "release|$want"; Actor = "$($Signal.by)"; Reason = $reason; After = @{ version = $want; raisedAt = "$($Signal.raisedAt)" } } }
    $stoppedJobs = [System.Collections.Generic.HashSet[string]]::new()   # the jobs whose execution THIS update stopped
    $stopCloud = {
        param($runs)
        foreach ($cj in @($runs | ForEach-Object JobId | Select-Object -Unique)) {
            $job = $JobList.jobs | Where-Object { $_.id -eq $cj -and $_.runner -eq 'cloud' } | Select-Object -First 1
            if (-not $job -or -not $job.containerJob) { continue }
            if ($null -ne $OwnJobs -and "$($job.containerJob)" -notin @($OwnJobs)) { Write-SitLog "forced update: $($job.containerJob) is not this job's to stop (separated by design) - waiting for it to end" WARN; continue }
            $jp ="$ResourceGroupId/providers/Microsoft.App/jobs/$($job.containerJob)"
            try {
                foreach ($e in @((Invoke-SitRest -Uri "$arm$jp/executions?api-version=2024-03-01" -Auth $Auth).value | Where-Object { $_.properties.status -eq 'Running' })) {
                    Invoke-SitRest -Method POST -Uri "$arm$jp/executions/$($e.name)/stop?api-version=2024-03-01" -Auth $Auth -Body @{} | Out-Null   # a JSON body (ACA-STUCK-RUN-1)
                    [void]$stoppedJobs.Add("$cj")
                }
            } catch { Write-SitLog "forced update: stopping $($job.containerJob) failed: $($_.Exception.Message)" WARN }
        }
    }
    # UPDATE-NOW point 7 (UPLINK-CAUSES-1238): a run whose execution this update stopped and that no longer runs is closed
    # as Stopped / StopKind force-update (New-SitForceStoppedRun) - read fresh first, so a run that ended by itself keeps its
    # own record; the uplink then sends it as a warning with the class force-cancelled, never a failure
    $closeStopped = {
        param($before, $stillLive)
        $liveKeys = @($stillLive | ForEach-Object { "$($_.PartitionKey)|$($_.RowKey)" })
        foreach ($r in @($before | Where-Object { "$($_.JobId)" -in $stoppedJobs -and "$($_.PartitionKey)|$($_.RowKey)" -notin $liveKeys })) {
            try {
                $now = @(Get-SitTableEntity -Account $Account -Table runs -Filter "PartitionKey eq '$("$($r.PartitionKey)".Replace("'", "''"))' and RowKey eq '$("$($r.RowKey)".Replace("'", "''"))'" -Auth $Auth)[0]
                $e = if ($now) { New-SitForceStoppedRun -Run $now -Version $want -By "$($Signal.by)" }
                if ($e) { Set-SitTableEntity -Account $Account -Table runs -Entity $e -Auth $Auth; Write-SitLog "forced update: run $($r.RowKey) of $($r.JobId) recorded as stopped by the forced update (force-cancelled)" WARN }
            } catch { Write-SitLog "forced update: the run record $($r.RowKey) of $($r.JobId) could not be closed: $($_.Exception.Message)" WARN }
        }
    }
    $waitClear = {
        $until = [datetime]::UtcNow.AddSeconds($WaitSec)
        do { $l = @(Get-SitLiveRuns -Account $Account -JobList $JobList -Auth $Auth); if (-not $l) { return }; Start-Sleep -Seconds $PollSec } while ([datetime]::UtcNow -lt $until)
        Get-SitLiveRuns -Account $Account -JobList $JobList -Auth $Auth
    }
    $live = @(Get-SitLiveRuns -Account $Account -JobList $JobList -Auth $Auth)
    if ($live) {
        $firstLive = $live
        Write-SitLog "forced update: stopping $($live.Count) running cloud run(s): $(@($live | ForEach-Object JobId) -join ', ')" WARN
        & $stopCloud $live; $live = @(& $waitClear)
        if ($live) { Write-SitLog "forced update: still running - stopping the execution again: $(@($live | ForEach-Object JobId) -join ', ')" WARN; & $stopCloud $live; $live = @(& $waitClear) }
        & $closeStopped $firstLive $live
    }
    $res = [ordered]@{ id = "$($Signal.raisedAt)|$want"; forced = $true; forceReason = $reason; signalVersion = $want; by = "$($Signal.by)"; raisedAt = "$($Signal.raisedAt)"
        attempt = $Attempt; final = $true; atUtc = [datetime]::UtcNow.ToString('o') }
    if ($live) {
        # never over a running job (Invardia 2026-11-29): retried while the signal stays forced, at most $MaxAttempts times
        $res.lastResult = 'not updated'; $res.reason = "$(@($live | ForEach-Object JobId | Select-Object -Unique) -join ', ') still running"
        $res.final = $Attempt -ge $MaxAttempts
        if ($res.final) { $res.reason += " after $Attempt attempts" }
    } else {
        $out = try { Invoke-SitProPull -Account $Account -VaultName $VaultName -Ring $Ring -Auth $Auth -Audit $Audit -BaseUrl $BaseUrl @kp } catch { "failed: $($_.Exception.Message)" }
        $now = Get-SitSignedInstalled -Account $Account -Auth $Auth @kp
        if ($now -match '^\d+(\.\d+){2,3}$' -and $want -match '^\d+(\.\d+){2,3}$' -and [version]$now -ge [version]$want) { $res.lastResult = 'updated'; $res.reason = "$now installed ($out)" }
        else {
            $res.lastResult = 'not updated'; $res.reason = "the install runs $(if ($now) { $now } else { 'no signed release' }), the signal names $want ($out)"
            # UPDATE-RETRY-AFTER-1: Invardia was busy (503 / 429) - not a final 'not updated': tried again next run while forced
            if ("$out" -eq 'waiting') { $res.reason += ' - Invardia was busy (503 / 429)'; $res.final = $Attempt -ge $MaxAttempts; if ($res.final) { $res.reason += " after $Attempt attempts" } }
        }
    }
    $res.installed = Get-SitSignedInstalled -Account $Account -Auth $Auth @kp
    Set-SitBlob -Account $Account -Container releases -Name 'update-state.json' -Content ($res | ConvertTo-Json -Compress) -Auth $Auth | Out-Null
    if ($res.final) { & $Audit 'release.force.end' "$($res.lastResult): $($res.reason) - $reason" @{ Target = "release|$want"; Actor = "$($Signal.by)"; Reason = $reason; Outcome = $(if ($res.lastResult -eq 'updated') { 'ok' } else { 'error' }) } }
    Write-SitLog "forced update: $($res.lastResult.ToUpperInvariant()) - $($res.reason)$(if (-not $res.final) { ' (tried again next run while the signal stays forced)' }) - the watcher reports it on its next run" $(if ($res.lastResult -eq 'updated') { 'OK' } else { 'ERROR' })
    [pscustomobject]$res
}

function Get-SitEventAction {
    # caj-sit-events: what ScheduleIT does with one Invardia support event (Invardia 2026-11-30):
    #   'docs' = fleet.notice docs-daily: run the docs check, then acknowledge
    #   'info' = release.*, the other fleet.notice kinds, and fixrequest.closed / fixrequest.ticket-linked (they report,
    #            they ask nothing; Invardia 2026-12-02: "Ack fixrequest.closed and fixrequest.ticket-linked as
    #            information (logged). Only a fixrequest.* that asks you to act stays unacked."): acknowledged
    #   'act'  = any other fixrequest.* and anything else: needs action, NEVER acknowledged (Invardia chases it)
    #   'claim' = fleet.notice fix-unclaimed: claim the request it names, acknowledged once the claim is settled; and (1.2.29,
    #            RUN-WATCHDOG-1) fleet.notice install-watch / stuck-run that names a run-watchdog TASK (-HasTask: payload.taskId):
    #            the task is claimed AT ONCE (unclaimed 30 min = an owner alert), the session works it
    param([string]$Type, [string]$Kind, [switch]$HasTask)
    if ($Type -eq 'fleet.notice' -and $Kind -eq 'docs-daily') { return 'docs' }
    if ($Type -eq 'fleet.notice' -and $Kind -eq 'fix-unclaimed') { return 'claim' }
    if ($Type -eq 'fleet.notice' -and $Kind -in 'install-watch', 'stuck-run' -and $HasTask) { return 'claim' }
    if ($Type -eq 'fleet.notice' -or $Type -like 'release.*') { return 'info' }
    if ($Type -in 'fixrequest.closed', 'fixrequest.ticket-linked') { return 'info' }
    'act'
}
function Get-SitFixClaims {
    # caj-sit-events claims ScheduleIT's own fix requests (framework FIXREQ-UNCLAIMED-1, Invardia 2026-11-30), the claim only:
    #   -Requests = GET /api/fixrequests/scheduleit?status=open -> the TELEMETRY requests still waiting for a claim: status
    #               open or regressed (acknowledged = claimed already), id a GUID (the route takes nothing else)
    #   -Event    = one event -> the SUPPORT request to claim: fixrequest.created (also a hand-over to ScheduleIT), its
    #               payload.id a plain id; any other event, or an id that is not plain, = nothing
    # Returns @{ Kind = 'telemetry' | 'support'; Id } items; the caller claims each and never anything else.
    param($Requests, $Event)
    if ($PSBoundParameters.ContainsKey('Requests')) {
        foreach ($r in @($Requests | Where-Object { $_ })) {
            $id = "$($r.id)"
            if ("$($r.status)" -in 'open', 'regressed' -and $id -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
                [pscustomobject]@{ Kind = 'telemetry'; Id = $id.ToLowerInvariant() }
            }
        }
    }
    if ($Event -and "$($Event.type)" -eq 'fixrequest.created' -and $Event.payload -and $Event.payload.PSObject.Properties['id']) {
        $id = "$($Event.payload.id)"
        if ($id -match '^[A-Za-z0-9-]{1,64}$') { [pscustomobject]@{ Kind = 'support'; Id = $id } }
    }
    # the 4 h alarm (Invardia 2026-11-30): fleet.notice kind fix-unclaimed names a TELEMETRY cause (payload.causeId, a GUID)
    # or a SUPPORT request (payload.fixRequestId)
    if ($Event -and "$($Event.type)" -eq 'fleet.notice' -and $Event.payload -and "$($Event.payload.kind)" -eq 'fix-unclaimed') {
        $pl = $Event.payload
        if ($pl.PSObject.Properties['causeId'] -and "$($pl.causeId)" -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
            [pscustomobject]@{ Kind = 'telemetry'; Id = "$($pl.causeId)".ToLowerInvariant() }
        } elseif ($pl.PSObject.Properties['fixRequestId'] -and "$($pl.fixRequestId)" -match '^[A-Za-z0-9-]{1,64}$') {
            [pscustomobject]@{ Kind = 'support'; Id = "$($pl.fixRequestId)" }
        }
    }
    # RUN-WATCHDOG-1 (Invardia 1.0.1603 / 1.0.1608, 2026-12-06): a stuck run or an install that stopped reporting opens ONE
    # urgent task on ScheduleIT's board, named by fleet.notice install-watch / stuck-run (payload.taskId, a GUID). The events
    # role may CLAIM it (never close it): POST /api/products/scheduleit/tasks/<taskId> { action: claim }.
    if ($Event -and "$($Event.type)" -eq 'fleet.notice' -and $Event.payload -and "$($Event.payload.kind)" -in 'install-watch', 'stuck-run') {
        $pl = $Event.payload
        if ($pl.PSObject.Properties['taskId'] -and "$($pl.taskId)" -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
            [pscustomobject]@{ Kind = 'task'; Id = "$($pl.taskId)".ToLowerInvariant() }
        }
    }
}
function Get-SitTaskClaimVerdict {
    <# caj-sit-events: Invardia's answer to the claim of a run-watchdog task (POST /api/products/scheduleit/tasks/<id>
       { action: claim }, Invardia productpending.ts; pure) -> { Settled (the event may be acknowledged); Failed (the run
       counts it); Level; Line }. 2xx = claimed; 409 alreadyClaimed / closed = settled (the session holds it, or it is done);
       404 = gone, settled; 401 / 403 = not allowed for this identity yet, left for the session; anything else = failed,
       tried again on the next wake. #>
    param([Parameter(Mandatory)][string]$Id, [int]$Status, [AllowEmptyString()][AllowNull()][string]$Body = '')
    $err = try { "$(("$Body" | ConvertFrom-Json).error)" -replace '[^A-Za-z0-9]', '' } catch { '' }   # data: letters and digits only reach the log
    if ($err.Length -gt 40) { $err = $err.Substring(0, 40) }
    if ($Status -ge 200 -and $Status -lt 300) { return [pscustomobject]@{ Settled = $true; Failed = $false; Level = 'OK'; Line = "run-watchdog task $Id claimed - the session works it" } }
    if ($Status -eq 409 -and $err -in 'alreadyClaimed', 'closed') { return [pscustomobject]@{ Settled = $true; Failed = $false; Level = 'INFO'; Line = "run-watchdog task $Id is $(if ($err -eq 'closed') { 'closed already' } else { 'claimed already (the session holds it)' })" } }
    if ($Status -eq 404) { return [pscustomobject]@{ Settled = $true; Failed = $false; Level = 'INFO'; Line = "run-watchdog task $Id no longer exists (HTTP 404)" } }
    if ($Status -in 401, 403) { return [pscustomobject]@{ Settled = $false; Failed = $false; Level = 'WARN'; Line = "run-watchdog task $Id`: the claim is not allowed for this identity (HTTP $Status$(if ($err) { " $err" })) - left for the session" } }
    [pscustomobject]@{ Settled = $false; Failed = $true; Level = 'ERROR'; Line = "run-watchdog task $Id NOT claimed (HTTP $Status$(if ($err) { " $err" })) - tried again on the next wake" }
}
