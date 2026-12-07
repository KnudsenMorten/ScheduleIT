# ScheduleIT scheduling depth (ADMIN-UX-1 phase 5; owner 2026-12-01 "i agree to phase 1-5"). Dot-sourced by
# ScheduleIT.psm1. Pure functions (no I/O) so the agent, the runner, the watcher and the tests share ONE set of rules;
# the portal's mirror (web/src/wwwroot/app.js, the "schedule engine" block) follows the same rules, and both are checked
# against tests/fixtures/schedule-cases.json.
#
#   rules.maintenance[]  one-off { fromUtc, toUtc } (as before) or repeating { repeat: { type: weekly, days, from, to }
#                        | { type: patchTuesday, offsetDays 0..7, from, to } }; mode skip (default) | catchup
#   rules.calendars      { "<name>": { holidays: dk|none, extraDays: [MM-dd], timeZone: Europe/Copenhagen } };
#                        job.policy.calendar.name picks one. Only Europe/Copenhagen is supported: every schedule time
#                        is Copenhagen wall-clock (Task Scheduler and the cloud cron read it so), the zone is fixed.
#   rules.alerting.groups { "<group>": { to: [mail] } } - extra alert recipients for every job of the group
#   job.policy.after     [{ job, status: Succeeded|Finished, withinMinutes 1..1440 }] - wait-for, else 'Blocked'
#   job.policy.sla       { finishBy: "HH:mm" } - the watcher's LATE alert
# Absent fields = the behaviour before phase 5.

# ---- Copenhagen wall clock <-> UTC -------------------------------------------------------------------------------
$script:CphZone = $null
function Get-SitCphZone {
    if (-not $script:CphZone) { $script:CphZone = try { [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Copenhagen') } catch { [TimeZoneInfo]::FindSystemTimeZoneById('Romance Standard Time') } }
    $script:CphZone
}
function ConvertTo-SitCphWall([datetime]$Utc) {
    # an instant -> its Copenhagen wall-clock time (Kind Unspecified). A value of Kind Unspecified is read as UTC.
    $u = if ($Utc.Kind -eq 'Local') { $Utc.ToUniversalTime() } else { [datetime]::SpecifyKind($Utc, 'Utc') }
    [TimeZoneInfo]::ConvertTimeFromUtc($u, (Get-SitCphZone))
}
function ConvertFrom-SitCphWall([datetime]$Wall) {
    # a Copenhagen wall-clock time -> UTC. A time that does not exist (the spring-forward hour) moves one hour on, as
    # Task Scheduler does; an ambiguous one (autumn) is read as standard time.
    $w = [datetime]::SpecifyKind($Wall, 'Unspecified'); $tz = Get-SitCphZone
    if ($tz.IsInvalidTime($w)) { $w = $w.AddHours(1) }
    [TimeZoneInfo]::ConvertTimeToUtc($w, $tz)
}

# ---- repeating maintenance windows -------------------------------------------------------------------------------
function Get-SitPatchTuesday([int]$Year, [int]$Month) {
    # Microsoft's patch day: the SECOND Tuesday of the month
    $first = [datetime]::new($Year, $Month, 1)
    $first.AddDays(((2 - [int]$first.DayOfWeek + 7) % 7) + 7)
}
function Get-SitWindowStart($Window, [datetime]$Day) {
    # the wall-clock start of the window's occurrence that STARTS on this date, or $null. weekly: days = start days;
    # patchTuesday: Patch Tuesday of the month + offsetDays. A window whose 'to' is not after 'from' ends the next day.
    $r = $Window['repeat']; if (-not $r) { return $null }
    $d = $Day.Date
    switch ($r['type']) {
        'weekly'       { if ($script:DayNames[[int]$d.DayOfWeek] -notin @($r['days'])) { return $null } }
        'patchTuesday' { if ((Get-SitPatchTuesday $d.Year $d.Month).AddDays([int]$r['offsetDays']) -ne $d) { return $null } }
        default        { return $null }
    }
    $d.AddMinutes((ConvertTo-SitMinutes $r['from']))
}
function Get-SitWindowEnd($Window, [datetime]$Start) {
    $m = (ConvertTo-SitMinutes $Window['repeat']['to']) - (ConvertTo-SitMinutes $Window['repeat']['from'])
    if ($m -le 0) { $m += 1440 }
    $Start.AddMinutes($m)
}
function Get-SitMaintenanceMode($Window) { if ($Window -and $Window['mode'] -eq 'catchup') { 'catchup' } else { 'skip' } }
function Test-SitWindowScope($Window, $Job) {
    switch ($Window['scope']) {
        'all'   { $true }
        'group' { $Job.group -eq $Window['name'] }
        'host'  { ([string]$Job['host']).ToLowerInvariant() -eq ([string]$Window['name']).ToLowerInvariant() }
        default { $false }
    }
}
function Get-SitMaintenanceAt {
    <# The maintenance window that covers this job at this instant, or $null. A one-off window is returned as it is; a
       repeating one as a copy that carries the occurrence: fromUtc / toUtc (ISO), fromLocal / toLocal (Copenhagen), mode. #>
    param([hashtable]$JobList, $Job, [datetime]$AtUtc = [datetime]::UtcNow)
    if (-not $JobList -or -not $JobList.rules -or -not $JobList.rules.Contains('maintenance')) { return $null }
    $wall = $null
    foreach ($w in @($JobList.rules.maintenance)) {
        if (-not $w -or -not (Test-SitWindowScope $w $Job)) { continue }
        if ($w['repeat']) {
            if ($null -eq $wall) { $wall = ConvertTo-SitCphWall $AtUtc }
            foreach ($back in 0, 1) {   # an occurrence is at most 24 h: it started today or yesterday
                $s = Get-SitWindowStart $w $wall.Date.AddDays(-$back); if ($null -eq $s) { continue }
                $e = Get-SitWindowEnd $w $s
                if ($wall -ge $s -and $wall -lt $e) {
                    $o = @{}; foreach ($k in @($w.Keys)) { $o[$k] = $w[$k] }
                    $o.fromUtc = (ConvertFrom-SitCphWall $s).ToString('o'); $o.toUtc = (ConvertFrom-SitCphWall $e).ToString('o')
                    $o.fromLocal = $s.ToString('yyyy-MM-dd HH:mm'); $o.toLocal = $e.ToString('yyyy-MM-dd HH:mm'); $o.mode = Get-SitMaintenanceMode $w
                    return $o
                }
            }
        }
        elseif ($w['fromUtc'] -and $w['toUtc'] -and $AtUtc -ge (ConvertTo-SitUtc $w['fromUtc']) -and $AtUtc -lt (ConvertTo-SitUtc $w['toUtc'])) { return $w }
    }
    return $null
}
function Test-SitMaintenanceWindow($Window) {
    # problems (strings) of one maintenance window; a repeating window is checked in full, a one-off one for its mode
    $p = [System.Collections.Generic.List[string]]::new(); $w = $Window
    if ($w['scope'] -notin 'all', 'group', 'host') { $p.Add('scope must be all|group|host') }
    elseif ($w['scope'] -ne 'all' -and -not "$($w['name'])".Trim()) { $p.Add("a $($w['scope']) window names its $($w['scope'])") }
    if ($w['mode'] -and $w['mode'] -notin 'skip', 'catchup') { $p.Add('mode must be skip|catchup') }
    $r = $w['repeat']
    if ($r) {
        switch ($r['type']) {
            'weekly' {
                $ds = @($r['days'] | Where-Object { $_ })
                if (-not $ds) { $p.Add('a weekly window needs at least one day') }
                foreach ($d in $ds) { if ($d -notin $script:DayNames) { $p.Add("bad weekday '$d'") } }
            }
            'patchTuesday' { $o = "$($r['offsetDays'])" -as [int]; if ("$($r['offsetDays'])" -notmatch '^\d+$' -or $o -lt 0 -or $o -gt 7) { $p.Add('offsetDays must be 0..7') } }
            default { $p.Add("repeat type must be weekly|patchTuesday") }
        }
        foreach ($k in 'from', 'to') { try { $null = ConvertTo-SitMinutes $r[$k] } catch { $p.Add("$k must be HH:mm") } }
    }
    elseif (-not ($w['fromUtc'] -and $w['toUtc'])) { $p.Add('a window is one-off (fromUtc, toUtc) or repeating (repeat)') }
    , $p.ToArray()
}
function New-SitRepeatingWindow($Window) {
    # a repeating window from a portal / CLI edit: checked, then only the known fields are kept
    $bad = Test-SitMaintenanceWindow $Window
    if ($bad) { throw "maintenance window: $($bad -join '; ')" }
    $r = $Window['repeat']
    $rep = [ordered]@{ type = [string]$r['type']; from = [string]$r['from']; to = [string]$r['to'] }
    if ($rep.type -eq 'weekly') { $rep.days = @($r['days'] | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object { [array]::IndexOf($script:DayNames, $_) } -Unique) }
    else { $rep.offsetDays = [int]$r['offsetDays'] }
    [ordered]@{ id = [guid]::NewGuid().ToString('N').Substring(0, 8); scope = [string]$Window['scope']; name = "$($Window['name'])"; repeat = $rep
        mode = (Get-SitMaintenanceMode $Window); reason = "$($Window['reason'])" }
}
function Format-SitWindow($Window) {
    $r = $Window['repeat']
    $when = if (-not $r) { "$($Window['fromUtc']) - $($Window['toUtc'])" }
        elseif ($r['type'] -eq 'weekly') { "every $(@($r['days']) -join ',') $($r['from'])-$($r['to'])" }
        else { "Patch Tuesday$(if ([int]$r['offsetDays']) { " +$([int]$r['offsetDays']) days" }) $($r['from'])-$($r['to'])" }
    "$($Window['scope'])$(if ($Window['scope'] -ne 'all') { " $($Window['name'])" }) $when ($(Get-SitMaintenanceMode $Window))"
}
function New-SitCatchUpRequest {
    # what the runner leaves in queue\<job>.catchup.json when a 'catchup' window skipped a run: the agent starts the job
    # ONCE when the window ends (one file per job, so several skipped slots give one catch-up run)
    param([Parameter(Mandatory)][string]$JobId, [Parameter(Mandatory)]$Window, [string]$Trigger = 'schedule', [datetime]$NowUtc = [datetime]::UtcNow)
    [ordered]@{ jobId = $JobId; notBeforeUtc = (ConvertTo-SitUtc $Window['toUtc']).ToString('o'); windowId = "$($Window['id'])"
        requestedBy = "catch-up after maintenance window $($Window['id']) ($Trigger run skipped)"; queuedUtc = $NowUtc.ToString('o') }
}
function Test-SitCatchUpMissed {
    # the watcher: a 'catchup' window's run is due when the window ends; MISSED when 15 min after the end no run started
    # within [end - 2 min, end + 60 min]
    param($Window, [AllowEmptyCollection()][object[]]$Runs = @(), [Parameter(Mandatory)][datetime]$NowUtc)
    if ((Get-SitMaintenanceMode $Window) -ne 'catchup') { return $false }
    $end = ConvertTo-SitUtc $Window['toUtc']
    if ($NowUtc -lt $end.AddMinutes(15) -or $end -lt $NowUtc.AddHours(-26)) { return $false }
    -not (@($Runs | Where-Object { $_ -and $_.StartUtc -and (ConvertTo-SitUtc $_.StartUtc) -ge $end.AddMinutes(-2) -and (ConvertTo-SitUtc $_.StartUtc) -le $end.AddMinutes(60) }).Count)
}
function Get-SitMaintenancePreview {
    <# The next -Days days (Copenhagen) of every ENABLED job's planned runs that a maintenance window covers: one row per
       job and window occurrence, with the number of runs skipped and, for a catchup window, when the catch-up starts.
       The portal's "Schedule rules" preview shows the same (maintenancePreview in app.js). #>
    param([Parameter(Mandatory)][hashtable]$JobList, [Parameter(Mandatory)][datetime]$FromWall, [int]$Days = 14)
    $rows = [ordered]@{}
    foreach ($j in @($JobList.jobs | Where-Object { $_ -and $_.enabled -and $_.schedule -and $_.schedule.type -ne 'manual' })) {
        $cal = Get-SitJobCalendar $j $JobList
        for ($i = 0; $i -lt $Days; $i++) {
            foreach ($t in @(Get-SitRunTimesOnDate $j.schedule $FromWall.Date.AddDays($i) $cal)) {
                if ($t -lt $FromWall) { continue }
                $w = Get-SitMaintenanceAt $JobList $j (ConvertFrom-SitCphWall $t); if (-not $w) { continue }
                $k = "$($j.id)|$($w['id'])|$($w['fromUtc'])"
                if (-not $rows.Contains($k)) {
                    $mode = Get-SitMaintenanceMode $w
                    $rows[$k] = [ordered]@{ job = $j.id; window = "$($w['id'])"; first = $t.ToString('yyyy-MM-dd HH:mm'); runs = 0; mode = $mode
                        catchUpAt = $(if ($mode -eq 'catchup') { (ConvertTo-SitCphWall (ConvertTo-SitUtc $w['toUtc'])).ToString('yyyy-MM-dd HH:mm') } else { $null }) }
                }
                $rows[$k]['runs'] = [int]$rows[$k]['runs'] + 1
            }
        }
    }
    , @($rows.Values)
}

# ---- named calendars -----------------------------------------------------------------------------------------------
function Resolve-SitCalendar($Calendar, $JobList) {
    # a job's policy.calendar -> the calendar the engine uses. { name } picks rules.calendars[name] (its holidays; its
    # extra days plus the job's own); an inline calendar stays as it is. An unknown name keeps the inline fields (the
    # validator refuses such a list, so this happens only to a list nobody has checked).
    if (-not $Calendar) { return $null }
    $name = [string]$Calendar['name']; if (-not $name) { return $Calendar }
    $cals = if ($JobList -and $JobList.rules -and $JobList.rules['calendars']) { $JobList.rules['calendars'] } else { $null }
    $n = if ($cals) { $cals[$name] } else { $null }
    if (-not $n) { return $Calendar }
    @{ name = $name; holidays = $(if ($n['holidays']) { [string]$n['holidays'] } else { 'none' })
       extraDays = @(@($n['extraDays']) + @($Calendar['extraDays']) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique) }
}
function Test-SitCalendarOff([datetime]$Date, $Calendar) {
    # a day off in this calendar: a Danish public holiday when holidays = dk; an extra day when holidays = dk or the
    # calendar is a NAMED one (an inline 'none' calendar keeps ignoring its extra days, as before phase 5)
    if (-not $Calendar) { return $false }
    $dk = $Calendar['holidays'] -eq 'dk'
    if ($dk -and (Get-SitHolidays $Date.Year).Contains($Date.ToString('yyyy-MM-dd'))) { return $true }
    if (($dk -or $Calendar['name']) -and $Date.ToString('MM-dd', [Globalization.CultureInfo]::InvariantCulture) -in @($Calendar['extraDays'])) { return $true }
    return $false
}

# ---- wait-for (job.policy.after) -----------------------------------------------------------------------------------
function Get-SitAfterState {
    # one dependency: its LATEST run that started at most 24 h before this job began waiting. Succeeded: that run
    # succeeded. Finished: it ended in any state (and no retry is pending). Running / none / another result = not yet.
    param([Parameter(Mandatory)]$Rule, [AllowEmptyCollection()][object[]]$Runs = @(), [Parameter(Mandatory)][datetime]$StartUtc)
    $since = $StartUtc.AddHours(-24)
    $mine = @($Runs | Where-Object { $_ -and $_.JobId -eq $Rule['job'] -and $_.StartUtc -and (ConvertTo-SitUtc $_.StartUtc) -ge $since } | Sort-Object { ConvertTo-SitUtc $_.StartUtc })
    if (-not $mine) { return @{ ok = $false; reason = 'no run in the last 24 hours' } }
    $last = $mine[-1]
    if ($last.Status -eq 'Running') { return @{ ok = $false; reason = 'still running' } }
    if ($last.RetryPending) { return @{ ok = $false; reason = "its latest run $($last.Status), a retry is pending" } }
    if ($Rule['status'] -eq 'Finished' -or $last.Status -eq 'Succeeded') { return @{ ok = $true; reason = "its latest run $($last.Status)" } }
    @{ ok = $false; reason = "its latest run $($last.Status)" }
}
function Get-SitWaitDecision {
    <# The runner's wait-for: 'run' when every dependency is met; 'blocked' when one is still not met after its own
       withinMinutes (counted from -StartUtc, when the job began waiting); else 'wait'. #>
    param([AllowEmptyCollection()][object[]]$After = @(), [AllowEmptyCollection()][object[]]$Runs = @(), [Parameter(Mandatory)][datetime]$StartUtc, [Parameter(Mandatory)][datetime]$NowUtc)
    $waited = ($NowUtc - $StartUtc).TotalMinutes; $pending = @()
    foreach ($a in @($After | Where-Object { $_ })) {
        $s = Get-SitAfterState -Rule $a -Runs $Runs -StartUtc $StartUtc
        if ($s.ok) { continue }
        if ($waited -ge [int]$a['withinMinutes']) { return @{ decision = 'blocked'; job = $a['job']; reason = "waited $([int]$a['withinMinutes']) min for $($a['job']) to be $(([string]$a['status']).ToLowerInvariant()): $($s.reason)" } }
        $pending += "$($a['job']): $($s.reason)"
    }
    if ($pending) { return @{ decision = 'wait'; reason = $pending -join '; ' } }
    @{ decision = 'run'; reason = '' }
}

# ---- deadline alert (job.policy.sla.finishBy) ----------------------------------------------------------------------
function Get-SitLateRuns {
    <# The watcher's LATE: for the plan dates yesterday and today (Copenhagen), the job's first planned run of that date
       should have FINISHED SUCCESSFULLY by finishBy (the first finishBy at or after that run; e.g. a 23:00 run with
       finishBy 01:00 is due the next day). Not counted: a deadline still to come or more than 26 h ago, a date the job
       is not planned, a first run inside a 'skip' maintenance window, a run planned before the job was activated. #>
    param([Parameter(Mandatory)]$Job, [hashtable]$JobList, [AllowEmptyCollection()][object[]]$Runs = @(), [Parameter(Mandatory)][datetime]$NowUtc, [datetime]$SinceUtc = [datetime]::MinValue)
    $out = [System.Collections.Generic.List[object]]::new()
    $fb = if ($Job['policy'] -and $Job.policy['sla']) { [string]$Job.policy.sla['finishBy'] } else { '' }
    if (-not $fb -or -not $Job.enabled -or -not $Job.schedule -or $Job.schedule.type -eq 'manual') { return }
    $nowL = ConvertTo-SitCphWall $NowUtc; $cal = Get-SitJobCalendar $Job $JobList; $fbm = ConvertTo-SitMinutes $fb
    foreach ($d in $nowL.Date.AddDays(-1), $nowL.Date) {
        $times = @(Get-SitRunTimesOnDate $Job.schedule $d $cal); if (-not $times) { continue }
        $first = $times[0]; $firstUtc = ConvertFrom-SitCphWall $first
        $mw = Get-SitMaintenanceAt $JobList $Job $firstUtc
        if ($mw -and (Get-SitMaintenanceMode $mw) -eq 'skip') { continue }
        $dl = $d.AddMinutes($fbm); if ($dl -lt $first) { $dl = $dl.AddDays(1) }
        if ($dl -gt $nowL -or $dl -lt $nowL.AddHours(-26) -or $firstUtc -lt $SinceUtc) { continue }
        $dlUtc = ConvertFrom-SitCphWall $dl
        $ok = @($Runs | Where-Object { $_ -and $_.JobId -eq $Job.id -and $_.Status -eq 'Succeeded' -and $_.StartUtc -and $_.EndUtc -and (ConvertTo-SitUtc $_.StartUtc) -ge $firstUtc.AddMinutes(-2) -and (ConvertTo-SitUtc $_.EndUtc) -le $dlUtc }).Count
        if (-not $ok) { $out.Add([ordered]@{ jobId = $Job.id; planned = $first; deadline = $dl; key = "late|$($Job.id)|$($d.ToString('yyyyMMdd'))" }) }
    }
    $out.ToArray()   # emitted as items: callers use @() or foreach (gate 16fab03)
}

# ---- recipients per group (rules.alerting.groups) ------------------------------------------------------------------
function Get-SitAlertRecipients {
    # the base recipients (SIT_ALERT_TO) + the job's own (policy.alerts.to) + its group's (rules.alerting.groups); unique
    param([hashtable]$JobList, $Job, [AllowEmptyCollection()][string[]]$BaseTo = @())
    $all = [System.Collections.Generic.List[string]]::new(); foreach ($m in $BaseTo) { if ($m) { $all.Add($m) } }
    if ($Job) {
        if ($Job['policy'] -and $Job.policy['alerts'] -and $Job.policy.alerts['to']) { foreach ($m in @($Job.policy.alerts['to'])) { if ($m) { $all.Add([string]$m) } } }
        $al = if ($JobList -and $JobList.rules) { $JobList.rules['alerting'] } else { $null }
        $g = if ($al -and $al['groups']) { $al['groups'][[string]$Job.group] } else { $null }
        if ($g -and $g['to']) { foreach ($m in @($g['to'])) { if ($m) { $all.Add([string]$m) } } }
    }
    @($all | Sort-Object -Unique)   # emitted as items: callers use @() (gate 16fab03)
}

# ---- validation of the phase-5 fields ------------------------------------------------------------------------------
$script:MailRx = '^[^@\s]+@[^@\s]+\.[a-z]{2,}$'
$script:CalNameRx = '^[A-Za-z0-9][A-Za-z0-9 _-]{0,39}$'
function Test-SitSchedulePolicy {
    # problems (strings) in one job's policy.after / policy.sla / policy.calendar.name (called by Test-SitJobPolicy)
    param([Parameter(Mandatory)]$Job, [string[]]$AllIds = @())
    $p = [System.Collections.Generic.List[string]]::new(); $id = $Job.id
    $pol = if ($Job['policy']) { $Job.policy } else { $null }
    if (-not $pol) { return , $p.ToArray() }
    if ($pol.Contains('after') -and $pol.after) {
        $items = @($pol.after | Where-Object { $_ })
        if ($items.Count -gt 10) { $p.Add("$($id): wait for at most 10 jobs") }
        if ($Job.runner -eq 'cloud') { $p.Add("$($id): wait-for is available for jobs on a server (the server's runner waits); a job in Azure starts at its time") }
        foreach ($a in $items) {
            $dep = [string]$a['job']
            if (-not $dep) { $p.Add("$($id): a wait-for names its job") }
            elseif ($dep -eq $id) { $p.Add("$($id): a job cannot wait for itself") }
            elseif ($AllIds -and $dep -notin $AllIds) { $p.Add("$($id): waits for unknown job '$dep'") }
            if ($a['status'] -notin 'Succeeded', 'Finished') { $p.Add("$($id): wait-for status must be Succeeded|Finished") }
            $wm = "$($a['withinMinutes'])"
            if ($wm -notmatch '^\d+$' -or [int]$wm -lt 1 -or [int]$wm -gt 1440) { $p.Add("$($id): wait-for minutes 1..1440") }
        }
    }
    if ($pol.Contains('sla') -and $pol.sla) {
        foreach ($k in @($pol.sla.Keys)) { if ($k -ne 'finishBy') { $p.Add("$($id): unknown sla '$k'") } }
        try { $null = ConvertTo-SitMinutes ([string]$pol.sla['finishBy']) } catch { $p.Add("$($id): finishBy must be HH:mm") }
    }
    if ($pol.Contains('calendar') -and $pol.calendar -and $pol.calendar['name'] -and "$($pol.calendar['name'])" -notmatch $script:CalNameRx) { $p.Add("$($id): calendar name '$($pol.calendar['name'])' (letters, digits, space, _ and -, at most 40)") }
    , $p.ToArray()
}
function Test-SitScheduleRules {
    <# problems (strings) in the list-wide phase-5 rules: named calendars, repeating maintenance windows, recipients per
       group, a job's calendar name that does not exist, and wait-for cycles (a -> b -> a would block both forever). #>
    param([Parameter(Mandatory)][hashtable]$JobList)
    $p = [System.Collections.Generic.List[string]]::new(); $rules = $JobList.rules
    $cals = if ($rules -and $rules['calendars']) { $rules['calendars'] } else { @{} }
    if ($cals -isnot [System.Collections.IDictionary]) { $p.Add('rules.calendars must be an object of named calendars'); $cals = @{} }
    foreach ($n in @($cals.Keys)) {
        $c = $cals[$n]
        if ("$n" -notmatch $script:CalNameRx) { $p.Add("calendar '$n': the name (letters, digits, space, _ and -, at most 40)") }
        if (-not $c -or $c['holidays'] -notin 'dk', 'none') { $p.Add("calendar '$n': holidays must be dk|none"); continue }
        foreach ($d in @($c['extraDays'])) { if ($d -and "$d" -notmatch '^(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$') { $p.Add("calendar '$n': extra day '$d' must be MM-dd") } }
        if ($c['timeZone'] -and $c['timeZone'] -ne 'Europe/Copenhagen') { $p.Add("calendar '$n': only the time zone Europe/Copenhagen is supported (every schedule time is Copenhagen wall-clock)") }
    }
    if ($rules -and $rules['maintenance']) {
        foreach ($w in @($rules.maintenance | Where-Object { $_ })) {
            if (-not ($w['repeat'] -or $w['mode'])) { continue }   # a one-off window as before: checked when it is added
            foreach ($x in (Test-SitMaintenanceWindow $w)) { $p.Add("maintenance window $($w['id']): $x") }
        }
    }
    $al = if ($rules) { $rules['alerting'] } else { $null }
    if ($al -and $al['groups']) {
        foreach ($g in @($al['groups'].Keys)) {
            $to = @($al['groups'][$g]['to'] | Where-Object { $_ })
            if ($to.Count -gt 20) { $p.Add("alert recipients of group '$g': at most 20") }
            foreach ($m in $to) { if ("$m" -notmatch $script:MailRx) { $p.Add("alert recipients of group '$g': '$m' is not a mail address") } }
        }
    }
    $after = @{}
    foreach ($j in @($JobList.jobs | Where-Object { $_ })) {
        $pol = $j['policy']; if (-not $pol) { continue }
        $cn = if ($pol['calendar']) { [string]$pol.calendar['name'] } else { '' }
        if ($cn -and -not $cals.Contains($cn)) { $p.Add("$($j.id): calendar '$cn' does not exist in the schedule rules") }
        if ($pol['after']) { $after[$j.id] = @($pol.after | Where-Object { $_ } | ForEach-Object { [string]$_['job'] }) }
    }
    # wait-for cycles: depth-first, each cycle reported once
    $state = @{}; $seen = @{}
    $visit = $null
    $visit = {
        param([string]$n, [string[]]$path)
        $state[$n] = 1
        foreach ($m in @($after[$n])) {
            if (-not $after.Contains($m)) { continue }
            if ($state[$m] -eq 1) {
                $cyc = @($path[([array]::IndexOf($path, $m))..($path.Count - 1)]) + $m; $key = (@($cyc | Select-Object -Unique) | Sort-Object) -join '|'
                if (-not $seen.Contains($key)) { $seen[$key] = $true; $p.Add("wait-for cycle: $($cyc -join ' -> ') (each would wait for the other)") }
            }
            elseif (-not $state[$m]) { & $visit $m (@($path) + $m) }
        }
        $state[$n] = 2
    }
    foreach ($n in @($after.Keys | Sort-Object)) { if (-not $state[$n]) { & $visit $n @($n) } }
    , $p.ToArray()
}

# ---- the list-wide edit 'set-rules' (SuperAdmin, from Settings > Schedule rules) ----------------------------------------
function Invoke-SitScheduleRulesEdit {
    <# { op: 'set-rules', calendars?: { name: {holidays, extraDays} | null }, alertingGroups?: { group: { to: [] } | null } }
       Each name given replaces that calendar / group; null removes it. The caller validates the whole list afterwards
       (a calendar still used by a job is refused there). An older agent refuses the op ("unknown edit"). #>
    param([Parameter(Mandatory)][hashtable]$List, [Parameter(Mandatory)][hashtable]$Edit)
    if (-not $List.rules) { $List.rules = @{} }
    $d = @()
    if ($Edit.Contains('calendars') -and $Edit.calendars) {
        if (-not $List.rules['calendars']) { $List.rules.calendars = [ordered]@{} }
        foreach ($n in @($Edit.calendars.Keys)) {
            $c = $Edit.calendars[$n]
            if ($null -eq $c) { $List.rules.calendars.Remove($n); $d += "calendar '$n' removed"; continue }
            $nc = [ordered]@{ holidays = $(if ($c['holidays'] -eq 'dk') { 'dk' } elseif ($c['holidays']) { [string]$c['holidays'] } else { 'none' })
                extraDays = @($c['extraDays'] | Where-Object { $_ } | ForEach-Object { "$_".Trim() } | Select-Object -Unique) }
            if ($c['timeZone']) { $nc.timeZone = [string]$c['timeZone'] }
            $List.rules.calendars[$n] = $nc; $d += "calendar '$n': $($nc.holidays)$(if ($nc.extraDays) { ' + ' + ($nc.extraDays -join ',') })"
        }
        if ($List.rules.calendars.Count -eq 0) { $List.rules.Remove('calendars') }
    }
    if ($Edit.Contains('alertingGroups') -and $Edit.alertingGroups) {
        if (-not $List.rules['alerting']) { $List.rules.alerting = [ordered]@{} }
        if (-not $List.rules.alerting['groups']) { $List.rules.alerting.groups = [ordered]@{} }
        foreach ($g in @($Edit.alertingGroups.Keys)) {
            $v = $Edit.alertingGroups[$g]; $to = if ($v) { @($v['to'] | Where-Object { $_ } | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique) } else { @() }
            if (-not $to) { $List.rules.alerting.groups.Remove($g); $d += "group '$g': no extra alert recipients"; continue }
            $List.rules.alerting.groups[$g] = [ordered]@{ to = $to }; $d += "group '$g' alerts also to $($to -join ', ')"
        }
        if ($List.rules.alerting.groups.Count -eq 0) { $List.rules.alerting.Remove('groups') }
    }
    if (-not $d) { throw 'nothing to change' }
    "set-rules: $($d -join '; ')"
}
