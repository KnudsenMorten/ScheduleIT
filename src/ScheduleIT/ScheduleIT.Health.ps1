# ScheduleIT -- the uplink Kinds 'health' (framework 12.11d HEALTH, HEALTH-ALL-1) and 'guard' (GUARD-1), 1.2.35 lane l35b.
# Owner 2026-12-08: "health telemetry must be on across all solutions" / "dont overcomplicate things". Invardia back office
# 1.0.1676 takes both Kinds from ScheduleIT (datahealth.ts HEALTH_SENDERS; uplinkalert.ts EPS_KINDS for identified-only
# products). caj-sit-watcher sends them inside the heartbeat's identified block, behind the setup report's consent gate
# (Test-SitSetupReportOn: ON unless SIT_SETUP_REPORT is 'off'). All functions here are PURE (tested in the Azure runner).
#
# HEALTH (Invardia datahealth.ts parseDataHealth): ScheduleIT's verdict on its OWN data, from facts the watcher already
# reads - counts and verdicts only, never a name. One cycle per UTC day ('sit-yyyy-MM-dd', judged over the last 24 h),
# sent once per cycle; the state changes only at a cycle, so a change goes out with that cycle's record.
#   runs         planned starts of the user jobs in the last 24 h (New-SitUserRuns24h): sampled = started + missed,
#                found = started, missing = missed                                          margin 5 % / at least 5
#   runs-stuck   runs 'Running' now: found = a heartbeat within 10 min, missing = none for longer (the SILENT rule)  0 % / 1
#   job-list     servers with an enabled job (not paused, not on demand): found = reporting within 5 min, on the job
#                list's current version and no refusal, missing = the rest                                       0 % / 1
#   database     the SQL store answered the watcher's read (1 / 1 / 0) or not (1 / 0 / 1); no SQL store = left out  0 % / 1
#   uplink       finished user-job runs of the last 2 days: missing = run records owed to Invardia for over 60 min  0 % / 1
#   run-results  results the servers could not send to Azure (the agents' Undelivered): sampled = server runs
#                finished in the window + undelivered, found = the former, missing = undelivered                  0 % / 1
#   A source whose input could not be read (no job list, an Undelivered that is not JSON) is LEFT OUT and counted in
#   cycle.notChecked (SI's addition 2, accepted by Invardia). A job list that does not exist YET (a brand-new install) is
#   the empty list (0 / 0), never notChecked (1.2.35 review round 1). reports = [] (ScheduleIT has no Risk Analysis reports);
#   dataOut = { held: false, overrides: [] } (ScheduleIT holds no data-out channel).
#   State: Unhealthy -> Healthy after ONE good cycle; Healthy -> Unhealthy after THREE anomalous cycles in a row.
#
# GUARD (GUARD-1.1 / 1.3): a check that holds, refuses or skips to protect data - the ones a ScheduleIT run row or agent row
# records, so the watcher sees them:
#   sit.run.refused            the latest run of a user job was REFUSED (a script changed since it was approved, a path
#                              outside the allowed folders, a package that failed its re-check)    refused / critical
#   sit.run.blocked            the latest run of a user job was BLOCKED (its wait-for job did not finish in time: it never
#                              ran on an unfinished job's data)                                    skipped / warning
#   sit.agent.joblist-refused  a reporting server refused the newest job list and keeps the one it had  held / warning
#   A trip record when a guard starts tripping or what it holds changes; one 'cleared' record (ClearedBy 'passed') when it
#   holds nothing any more. Measured / HeldCount are counts (never a job or server name); Job only when ONE job trips.

$script:SitHealthRedCycles = 3        # Invardia datahealth.ts HEALTH_RED_CYCLES
$script:SitGuardDefs = @(
    [ordered]@{ Id = 'sit.run.refused'; Outcome = 'refused'; Severity = 'critical'; Area = 'runner'; Unit = 'jobs'; View = 'health'
        Action = 'ScheduleIT refused to start {0} job(s): a script changed since it was approved, a path outside the server''s allowed folders, or a package that failed its re-check. Nothing ran. Approve the change or correct the job, then press Run again.' }
    [ordered]@{ Id = 'sit.run.blocked'; Outcome = 'skipped'; Severity = 'warning'; Area = 'runner'; Unit = 'jobs'; View = 'health'
        Action = 'ScheduleIT did not start {0} job(s) because the job each waits for did not finish in time, so none ran on unfinished data. See why the awaited job did not finish, then press Run again.' }
    [ordered]@{ Id = 'sit.agent.joblist-refused'; Outcome = 'held'; Severity = 'warning'; Area = 'agent'; Unit = 'servers'; View = 'agents'
        Action = '{0} server(s) refused the newest job list and keep running the list they had, so no job ran from a list that could not be checked. Correct the job that was changed last; the server takes the list again within a minute.' }
)
function Format-SitIsoUtc([datetime]$Utc) { $Utc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
function ConvertTo-SitIsoText($Value) {
    # a kept time back as ISO UTC text ('' when none or unreadable): the table read turns ISO text into a DateTime
    try { $u = ConvertTo-SitUtc $Value; if ($u) { Format-SitIsoUtc $u } else { '' } } catch { '' }
}
function Get-SitRowValue($Row, [string]$Name) {
    if ($null -eq $Row) { return $null }
    if ($Row -is [System.Collections.IDictionary]) { return $Row[$Name] }
    $p = $Row.PSObject.Properties[$Name]; if ($p) { $p.Value } else { $null }
}

function New-SitHealthSource {
    <# Pure. One source in Invardia's shape: anomalous when missing >= Minimum AND (missing / sampled) > Percent. #>
    param([Parameter(Mandatory)][string]$Source, [int64]$Sampled = 0, [int64]$Found = 0, [int64]$Missing = 0, [double]$Percent = 0, [int]$Minimum = 1)
    $anom = $Missing -ge $Minimum -and ($Sampled -le 0 -or (100.0 * $Missing / $Sampled) -gt $Percent)
    [ordered]@{ source = $Source; sampled = [int64]$Sampled; found = [int64]$Found; missing = [int64]$Missing; fieldMismatches = [int64]0
        margin = [ordered]@{ percent = [double]$Percent; minimum = [int]$Minimum }; verdict = $(if ($anom) { 'anomalous' } else { 'ok' }) }
}

function Get-SitHealthSources {
    <# Pure. The health sources from the watcher's own reads (see the file head). -Database: $true = the SQL store answered,
       $false = it did not, $null = no SQL store (left out). -Watermark: the uplink's { EndUtc; RunKey } ($null = left out).
       Returns @{ Sources; NotChecked }. #>
    param([System.Collections.IDictionary]$List, [object[]]$Runs = @(), [object[]]$Agents = @(), [string[]]$QuietHosts = @(), [string[]]$OnDemandHosts = @(),
        [switch]$ListMissing, $Database = $null, $Watermark = $null, [datetime]$NowUtc = [datetime]::UtcNow)
    $now = $NowUtc.ToUniversalTime()
    $src = [System.Collections.Generic.List[object]]::new(); $nc = 0
    $Runs = @($Runs | Where-Object { $_ })
    $quiet = @($QuietHosts | ForEach-Object { "$_".ToLowerInvariant() })
    $od = @($OnDemandHosts | ForEach-Object { "$_".ToLowerInvariant() })
    # 1.2.35 review round 1 (B 1): a job list that does not exist YET (a brand-new install) is the empty list - runs and
    # job-list report 0 / 0, never notChecked; only a list that could not be read is left out
    if ($ListMissing -and -not $List) { $List = [ordered]@{ jobs = @(); version = '' } }
    $haveList = [bool]$List
    # runs: the planned starts of the last 24 h
    if ($haveList) {
        $u = New-SitUserRuns24h -List $List -Runs $Runs -NowUtc $now -QuietHosts $QuietHosts
        $src.Add((New-SitHealthSource -Source 'runs' -Sampled ([int64]$u.started + $u.missed) -Found $u.started -Missing $u.missed -Percent 5 -Minimum 5))
    } else { $nc++ }
    # runs-stuck: 'Running' with no heartbeat for more than 10 min
    $running = @($Runs | Where-Object { "$(Get-SitRowValue $_ 'Status')" -eq 'Running' })
    $stuck = @($running | Where-Object { $hb = ConvertTo-SitUtc (Get-SitRowValue $_ 'HeartbeatUtc'); if (-not $hb) { $hb = ConvertTo-SitUtc (Get-SitRowValue $_ 'StartUtc') }; -not $hb -or ($now - $hb).TotalMinutes -gt 10 }).Count
    $src.Add((New-SitHealthSource -Source 'runs-stuck' -Sampled $running.Count -Found ($running.Count - $stuck) -Missing $stuck))
    # job-list: every server that should run a job holds the current list
    if ($haveList) {
        $hosts = @(@($List['jobs']) | Where-Object { $_ -and "$(Get-SitRowValue $_ 'runner')" -eq 'local' -and (Get-SitRowValue $_ 'enabled') } |
            ForEach-Object { "$(Get-SitRowValue $_ 'host')".ToLowerInvariant() } | Where-Object { $_ -and $_ -notin $quiet -and $_ -notin $od } | Sort-Object -Unique)
        $ver = "$($List['version'])".Trim()
        $inSync = @($hosts | Where-Object { $h = $_
            $a = @($Agents | Where-Object { "$(Get-SitRowValue $_ 'RowKey')".ToLowerInvariant() -eq $h })[0]
            $hb = if ($a) { ConvertTo-SitUtc (Get-SitRowValue $a 'HeartbeatUtc') } else { $null }
            $a -and $hb -and ($now - $hb).TotalMinutes -le 5 -and -not "$(Get-SitRowValue $a 'LastError')".Trim() -and (-not $ver -or "$(Get-SitRowValue $a 'JobListVersion')".Trim() -eq $ver) }).Count
        $src.Add((New-SitHealthSource -Source 'job-list' -Sampled $hosts.Count -Found $inSync -Missing ($hosts.Count - $inSync)))
    } else { $nc++ }
    # database: reachable (no SQL store = not part of this install)
    if ($null -ne $Database) { $ok = [bool]$Database; $src.Add((New-SitHealthSource -Source 'database' -Sampled 1 -Found ([int]$ok) -Missing ([int](-not $ok)))) }
    # uplink: run records owed to Invardia for more than 60 min
    $fin = @($Runs | Where-Object { "$(Get-SitRowValue $_ 'Status')" -ne 'Running' -and (Get-SitRowValue $_ 'EndUtc') -and "$(Get-SitRowValue $_ 'JobId')" -notin $script:SitSystemJobs })
    if ($null -ne $Watermark) {
        $wmEnd = ConvertTo-SitUtc (Get-SitRowValue $Watermark 'EndUtc'); $wmKey = "$(Get-SitRowValue $Watermark 'RunKey')"
        $owed = @($fin | Where-Object { $e = ConvertTo-SitUtc (Get-SitRowValue $_ 'EndUtc'); $k = "$(Get-SitRowValue $_ 'RowKey')"
            (-not $wmEnd -or $e -gt $wmEnd -or ($e -eq $wmEnd -and [string]::CompareOrdinal($k, $wmKey) -gt 0)) -and ($now - $e).TotalMinutes -gt 60 }).Count
        $src.Add((New-SitHealthSource -Source 'uplink' -Sampled $fin.Count -Found ($fin.Count - $owed) -Missing $owed))
    }
    # run-results: what the servers could not deliver to Azure
    $und = 0; $bad = $false
    foreach ($a in @($Agents | Where-Object { "$(Get-SitRowValue $_ 'RowKey')".ToLowerInvariant() -notin $quiet })) {
        $u = "$(Get-SitRowValue $a 'Undelivered')".Trim()
        if (-not $u) { continue }
        try { $und += @($u | ConvertFrom-Json -ErrorAction Stop).Count } catch { $bad = $true }
    }
    if ($bad) { $nc++ } else {
        $local = @($fin | Where-Object { "$(Get-SitRowValue $_ 'Runner')" -ne 'cloud' -and ($now - (ConvertTo-SitUtc (Get-SitRowValue $_ 'EndUtc'))).TotalHours -le 24 }).Count
        $src.Add((New-SitHealthSource -Source 'run-results' -Sampled ($local + $und) -Found $local -Missing $und))
    }
    @{ Sources = @($src); NotChecked = $nc }
}

function Step-SitHealthState {
    <# Pure. The state machine (framework 12.11d). -Prior = the kept state { State; Since; Consecutive; CycleId } ($null =
       none yet: Healthy from now). The same cycle twice changes nothing. Returns the new state + Changed. #>
    param($Prior, [Parameter(Mandatory)][string]$CycleId, [bool]$Anomalous, [datetime]$NowUtc = [datetime]::UtcNow)
    $now = Format-SitIsoUtc $NowUtc
    $ps = "$(Get-SitRowValue $Prior 'State')"
    $p = if ($ps -in 'Healthy', 'Unhealthy') { [ordered]@{ State = $ps; Since = (ConvertTo-SitIsoText (Get-SitRowValue $Prior 'Since')); Consecutive = [int]"0$(Get-SitRowValue $Prior 'Consecutive')"; CycleId = "$(Get-SitRowValue $Prior 'CycleId')" } }
        else { [ordered]@{ State = 'Healthy'; Since = $now; Consecutive = 0; CycleId = '' } }
    if (-not $p.Since) { $p.Since = $now }
    if ($p.CycleId -eq $CycleId) { $p.Changed = $false; return $p }
    $old = $p.State
    $p.Consecutive = if ($Anomalous) { $p.Consecutive + 1 } else { 0 }
    if ($old -eq 'Unhealthy' -and -not $Anomalous) { $p.State = 'Healthy'; $p.Since = $now }
    elseif ($old -eq 'Healthy' -and $p.Consecutive -ge $script:SitHealthRedCycles) { $p.State = 'Unhealthy'; $p.Since = $now }
    $p.CycleId = $CycleId
    $p.Changed = $p.State -ne $old
    $p
}

function New-SitUplinkHealth {
    <# Pure. The Kind 'health' record in Invardia's shape (datahealth.ts parseDataHealth): the envelope + sentUtc, state,
       since, cycle { id, startedUtc, finishedUtc, anomalous, consecutiveAnomalous, complete, notChecked }, sources[],
       reports [] and dataOut { held: false, overrides: [] }. installId / tenantId only when they are GUIDs. #>
    param([Parameter(Mandatory)][hashtable]$Install, [Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$CycleId, [object[]]$Sources = @(), [int]$NotChecked = 0, [datetime]$NowUtc = [datetime]::UtcNow)
    $guid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    $r = Get-SitUplinkEnvelope 'health' $Install
    if ("$($r.InstallId)" -notmatch $guid) { $r.Remove('InstallId') }
    if ("$($Install.TenantId)" -match $guid) { $r.tenantId = "$($Install.TenantId)".ToLowerInvariant() }
    $src = @($Sources | Where-Object { $_ } | Select-Object -First 50)
    $anom = [bool]@($src | Where-Object { $_.verdict -eq 'anomalous' }).Count
    $r.sentUtc = Format-SitIsoUtc $NowUtc
    $r.state = "$($State.State)"; $r.since = "$($State.Since)"
    $r.cycle = [ordered]@{ id = $CycleId; startedUtc = (Format-SitIsoUtc $NowUtc.AddHours(-24)); finishedUtc = (Format-SitIsoUtc $NowUtc); anomalous = $anom
        consecutiveAnomalous = [int]$State.Consecutive; complete = ($NotChecked -eq 0); notChecked = [int]$NotChecked }
    $r.sources = $src
    $r.reports = @()
    $r.dataOut = [ordered]@{ held = $false; overrides = @() }
    $r
}

function Get-SitGuardTrips {
    <# Pure. What each ScheduleIT guard holds RIGHT NOW (see the file head): one entry per guard, also when it holds nothing
       (Tripped empty). Tripped = what was tripped (a job with a refused / blocked latest run, by job id; a server 'host|listVersion'). #>
    param([System.Collections.IDictionary]$List, [object[]]$Runs = @(), [object[]]$Agents = @(), [string[]]$QuietHosts = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $now = $NowUtc.ToUniversalTime()
    $quiet = @($QuietHosts | ForEach-Object { "$_".ToLowerInvariant() })
    $last = @{}
    foreach ($g in @($Runs | Where-Object { $_ -and "$(Get-SitRowValue $_ 'Status')" -ne 'Running' -and "$(Get-SitRowValue $_ 'JobId')" -notin $script:SitSystemJobs } | Group-Object { "$(Get-SitRowValue $_ 'JobId')" })) {
        $last[$g.Name] = $g.Group | Sort-Object { ConvertTo-SitUtc (Get-SitRowValue $_ 'StartUtc') } | Select-Object -Last 1
    }
    $byStatus = { param($st) @($last.Keys | Sort-Object | Where-Object { "$(Get-SitRowValue $last[$_] 'Status')" -eq $st }) }
    $ver = if ($List) { "$($List['version'])".Trim() } else { '' }
    $srv = @($Agents | Where-Object { $h = "$(Get-SitRowValue $_ 'RowKey')".ToLowerInvariant(); $hb = ConvertTo-SitUtc (Get-SitRowValue $_ 'HeartbeatUtc')
            $h -and $h -notin $quiet -and $hb -and ($now - $hb).TotalMinutes -le 5 -and "$(Get-SitRowValue $_ 'LastError')".Trim() } | ForEach-Object { "$(Get-SitRowValue $_ 'RowKey')".ToLowerInvariant() } | Sort-Object -Unique)
    foreach ($d in $script:SitGuardDefs) {
        $t = [ordered]@{}; foreach ($k in $d.Keys) { $t[$k] = $d[$k] }
        switch ($d.Id) {
            'sit.run.refused' { $jobs = & $byStatus 'Refused' }
            'sit.run.blocked' { $jobs = & $byStatus 'Blocked' }
            default { $jobs = @() }
        }
        # 1.2.35 review round 1 (B 3): keyed by JOB, not by run - an interval job refused every 5 min is ONE ongoing trip
        if ($d.Unit -eq 'jobs') { $t.Jobs = @($jobs); $t.Tripped = @($jobs) }
        else { $t.Jobs = @(); $t.Tripped = @($srv | ForEach-Object { "$_|$ver" }) }
        $t
    }
}

function Get-SitGuardRecords {
    <# Pure. The guard records to send this run and the state row each one leaves (alerts table, PartitionKey 'uplink',
       RowKey 'guard|<GuardId>': Sig = the tripped keys, SinceUtc, Trips) - saved only after Invardia answered.
       -State: the watcher's uplink rows by RowKey. A guard whose keys did not change sends nothing. #>
    param([object[]]$Trips = @(), [hashtable]$State = @{}, [Parameter(Mandatory)][hashtable]$Install, [datetime]$NowUtc = [datetime]::UtcNow, [AllowEmptyString()][string]$PortalUrl = '')
    $now = Format-SitIsoUtc $NowUtc
    foreach ($t in @($Trips | Where-Object { $_ })) {
        $rk = "guard|$($t.Id)"
        $prev = if ($State.ContainsKey($rk)) { $State[$rk] } else { $null }
        $prevSig = "$(Get-SitRowValue $prev 'Sig')"
        $keys = @($t.Tripped | Sort-Object -Unique)
        $sig = $keys -join ','
        if ($sig -eq $prevSig) { continue }
        # 1.2.35 review round 1 (B 3): at most one record an hour per guard unless what it HOLDS changes in number (a clear is
        # always sent: its count changes to 0). 1.2.35 review minor (1.2.36): or in MEMBERSHIP - another job / server held at
        # the same count goes at once (the record names the job when it holds one); only a key that changed in its version
        # part alone ('host|listVersion' after a job-list save, the same servers) waits for the hour
        $prevKeysAll = @($prevSig -split ',' | Where-Object { $_ })
        $member = { param($ks) @($ks | ForEach-Object { ("$_" -split '\|', 2)[0] } | Sort-Object -Unique) -join ',' }
        $sent = ConvertTo-SitUtc (Get-SitRowValue $prev 'SentUtc')
        if ($keys.Count -and $prevSig -and $keys.Count -eq $prevKeysAll.Count -and (& $member $keys) -eq (& $member $prevKeysAll) -and $sent -and ($NowUtc.ToUniversalTime() - $sent).TotalMinutes -lt 60) { continue }
        $r = Get-SitUplinkEnvelope 'guard' $Install
        $r.GuardId = $t.Id
        if ($keys.Count) {
            $prevKeys = @($prevSig -split ',' | Where-Object { $_ })
            $since = if ($prevSig -and (ConvertTo-SitIsoText (Get-SitRowValue $prev 'SinceUtc'))) { ConvertTo-SitIsoText (Get-SitRowValue $prev 'SinceUtc') } else { $now }
            $tripN = $(if ($prevSig) { [int]"0$(Get-SitRowValue $prev 'Trips')" } else { 0 }) + @($keys | Where-Object { $_ -notin $prevKeys }).Count
            $r.GuardOutcome = $t.Outcome; $r.Severity = $t.Severity; $r.Area = $t.Area
            if ($t.Unit -eq 'jobs' -and @($t.Jobs).Count -eq 1) { $r.Job = Get-SitUplinkSlug "$(@($t.Jobs)[0])" }
            $r.Measured = [ordered]@{ "$($t.Unit)" = $keys.Count }
            $r.HeldCount = $keys.Count; $r.TripCount = $tripN; $r.FirstSeenUtc = $since
            $r.ActionText = $t.Action -f $keys.Count
            $link = Get-SitViewLink -PortalUrl $PortalUrl -View $t.View
            if ($link -match '^https://[^\s"<>]+$') { $r.Link = $link }
            $row = @{ PartitionKey = 'uplink'; RowKey = $rk; Sig = $sig; SinceUtc = $since; Trips = $tripN; SentUtc = $now }
        } else {
            $r.GuardOutcome = 'cleared'; $r.ClearedBy = 'passed'; $r.ClearedUtc = $now
            $r.Detail = "Back to normal: the guard holds nothing on version $($Install.Version)."
            $row = @{ PartitionKey = 'uplink'; RowKey = $rk; Sig = ''; SinceUtc = ''; Trips = 0; SentUtc = $now }
        }
        [pscustomobject]@{ Id = $t.Id; Record = $r; Row = $row }
    }
}
