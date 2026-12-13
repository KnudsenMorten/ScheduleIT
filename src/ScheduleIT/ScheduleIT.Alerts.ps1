# ScheduleIT.Alerts.ps1 -- alert mails that help (framework ALERT-MAIL-1, owner 2026-12-05: "why dont you clear prblems pr
# mail", "or analyze", "to help customers troubleshoot, maybe also avoid it becomes too noicy", "alerting level in
# settings", "so cust can choose"). ScheduleIT builds the pattern first, in 1.2.22.
#   1. every alert mail explains: what happened, the likely cause (from the run's log and the run data), what ScheduleIT
#      already did, and ONE next step with a link into the portal          (New-SitAlertMail, Get-SitRunAnalysis, ...)
#   2. one problem, one mail: ONE open alert per problem type + object (alerts table, PartitionKey 'open'); repeats while it
#      is open send nothing; at most one "still happening (N times)" reminder per 24 h; a "resolved" mail when it clears
#      (ConvertTo-SitProblemKey, Step-SitOpenAlerts, Resolve-SitAlertSend)
#   3. the alert level (Settings > Mail & notifications > Alert level, sit.settings AlertLevel): Critical only / Standard
#      (the default) / Everything, per install and optionally per job group (ConvertFrom-SitAlertLevelSetting,
#      Test-SitAlertMailable). Critical alerts always go out.
#   4. a lower level filters MAILS only: every alert is still recorded (the open row + a record row per event, the portal's
#      Health > Alerts, the watcher's log)
#   5. the install's one sender (Select-SitAlertSender) and MAIL-UTF8-1 (Send-SitMail sends UTF-8 bytes; the HTML says so)
#   ALERT-QUIET-1 (1.2.29, owner 2026-12-06): FAILED / MISSED mail only after 3 in a row (1 for a job that runs once a day or
#      less often; policy.alerts.failAfter 1-5 wins), SILENT only after 60 min; below that the alert is recorded, not mailed
#      (Get-SitAlertMailAfter, Get-SitAlertQuietHold, Get-SitMissedStarts; the heartbeat's Alerts: New-SitHeartbeatAlerts)
# Also here: the run a machine restart killed, closed by the agent at its start (Get-SitInterruptedRuns, New-SitInterruptedRun).
# Also here: the agent's result delivery (the re-send of a run that did not reach Azure live): the log is appended, never
# PUT over the runner's live append blob, and a failing upload never holds back the run row; after a few tries the agent
# stops trying every cycle and the watcher raises ONE alert (Get-SitLogUploadPlan, Send-SitRunLog, Step-SitPendingTry).
# All functions are pure unless their help says otherwise.

# ---- the alert level ------------------------------------------------------------------------------------------------
$script:SitAlertLevels = @('critical', 'standard', 'everything')
# which level an alert kind belongs to. Critical = data at risk, security, a guard that held data, the agent down, a run
# that failed / timed out / was refused / was blocked or died (SILENT), and a run result that never arrived (UNDELIVERED)
$script:SitAlertKindClass = @{
    FAILED = 'critical'; SILENT = 'critical'; AGENT = 'critical'; SECURITY = 'critical'; UNDELIVERED = 'critical'; GUARD = 'critical'
    MISSED = 'standard'; LATE = 'standard'; ACTION = 'standard'; DIGEST = 'standard'
    DURATION = 'everything'
}
$script:SitAlertGroupRx = '^[A-Za-z0-9][A-Za-z0-9 _.-]{0,39}$'
# ALERT-MAIL-1 point 3: the framework's critical alerts (security, a guard that held data) mail at once at every level and
# are never held back by the ALERT-QUIET-1 threshold
$script:SitAlertAlwaysMail = @('SECURITY', 'GUARD')
# ALERT-QUIET-1 (owner 2026-12-06): the kinds that wait for their threshold, and SILENT's minutes before it mails
$script:SitAlertQuietKinds = @('FAILED', 'MISSED', 'SILENT')
$script:SitSilentMailAfterMin = 60
function Get-SitAlertLevels { $script:SitAlertLevels }
function Get-SitAlertClass {
    <# The level an alert kind belongs to: critical | standard | everything. An unknown kind is standard. Pure. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Kind)
    $k = "$Kind".ToUpperInvariant()
    if ($script:SitAlertKindClass.ContainsKey($k)) { $script:SitAlertKindClass[$k] } else { 'standard' }
}
function ConvertFrom-SitAlertLevelSetting {
    <# sit.settings AlertLevel -> { Level; Groups }. The stored text is "<level>[;<group>=<level>...]", e.g.
       "standard;BACKUP=critical;BILLING=everything". Nothing stored, or a value that cannot be read = Standard, no group
       levels (the default). A group entry that cannot be read is left out, never guessed. Pure. #>
    param([AllowEmptyString()][AllowNull()][string]$Value)
    $groups = [ordered]@{}; $level = 'standard'
    $parts = @("$Value" -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($parts.Count -and $parts[0] -notmatch '=' -and $parts[0].ToLowerInvariant() -in $script:SitAlertLevels) { $level = $parts[0].ToLowerInvariant() }
    foreach ($p in $parts) {
        if ($p -notmatch '^(?<g>[^=]+)=(?<l>[A-Za-z]+)$') { continue }
        $g = $Matches.g.Trim(); $l = $Matches.l.ToLowerInvariant()
        if ($g -match $script:SitAlertGroupRx -and $l -in $script:SitAlertLevels) { $groups[$g] = $l }
    }
    [pscustomobject]@{ Level = $level; Groups = $groups }
}
function ConvertTo-SitAlertLevelSetting {
    <# { Level; Groups } -> the stored text (the inverse of ConvertFrom-SitAlertLevelSetting). Throws on a level that is not
       critical / standard / everything, a group name that is not 1-40 letters, digits, space . _ -, or more than 400
       characters (the setting's column). A group whose level equals the install's is left out (it adds nothing). Pure. #>
    param([Parameter(Mandatory)][string]$Level, [System.Collections.IDictionary]$Groups = @{})
    $l = $Level.Trim().ToLowerInvariant()
    if ($l -notin $script:SitAlertLevels) { throw "the alert level: one of $($script:SitAlertLevels -join ', ')" }
    $out = [System.Collections.Generic.List[string]]::new(); $out.Add($l)
    foreach ($k in @($Groups.Keys | Sort-Object)) {
        $g = "$k".Trim(); $gl = "$($Groups[$k])".Trim().ToLowerInvariant()
        if ($g -notmatch $script:SitAlertGroupRx) { throw "the group name '$g': 1-40 letters, digits, space . _ -" }
        if ($gl -notin $script:SitAlertLevels) { throw "the alert level of group '$g': one of $($script:SitAlertLevels -join ', ')" }
        if ($gl -ne $l) { $out.Add("$g=$gl") }
    }
    $s = $out -join ';'
    if ($s.Length -gt 400) { throw 'too many group levels: the setting holds at most 400 characters' }
    $s
}
function Get-SitAlertLevelFor {
    <# The level that applies to an alert: its job group's own level when the setting has one, else the install's. Pure. #>
    param($Setting, [AllowEmptyString()][string]$Group = '')
    if (-not $Setting) { return 'standard' }
    if ($Group -and $Setting.Groups) { foreach ($k in $Setting.Groups.Keys) { if ("$k" -ieq $Group) { return $Setting.Groups[$k] } } }
    if ($Setting.Level) { $Setting.Level } else { 'standard' }
}
function Test-SitAlertMailable {
    <# Does this alert go out as a mail at this level? Critical alerts always (every level); standard ones at Standard and
       Everything; the rest only at Everything. A lower level filters the MAIL only - the alert is still recorded. Pure. #>
    param([Parameter(Mandatory)][string]$Kind, [AllowEmptyString()][string]$Level = 'standard')
    $c = Get-SitAlertClass $Kind
    $lv = if ("$Level".ToLowerInvariant() -in $script:SitAlertLevels) { "$Level".ToLowerInvariant() } else { 'standard' }
    switch ($c) { 'critical' { $true } 'standard' { $lv -ne 'critical' } default { $lv -eq 'everything' } }
}

# ---- one problem, one open alert --------------------------------------------------------------------------------------
function ConvertTo-SitProblemKey {
    <# The ONE key of a problem: <type>|<object>. A time in the key would make a new alert (and a new mail) every hour or
       day for the SAME problem (2026-12-05: "has not run" every hour all night), so a trailing date / hour / minute part
       (yyyyMMdd, yyyyMMddHH, yyyyMMddHHmm) is dropped. Characters a table key may not hold become '_'. Pure. #>
    param([Parameter(Mandatory)][string]$Key)
    $k = $Key -replace '[\\/#?\x00-\x1f]', '_'
    while ($k -match '\|\d{8}(\d{2}){0,2}$') { $k = $k -replace '\|\d{8}(\d{2}){0,2}$', '' }
    if ($k.Length -gt 300) { $k = $k.Substring(0, 300) }
    $k
}
function Step-SitOpenAlerts {
    <# One watcher cycle against the open alerts. -Open = the rows of alerts/open (PartitionKey 'open'); -Current = the
       problems seen NOW, each @{ Key; Kind; Subject; JobId; Group; Count (optional: how many times); Variant (optional: a
       changed variant mails again, e.g. a different set of findings); Event (a one-off, e.g. a slow run) }. -Keep = keys
       of open problems that are not seen now but cannot be judged yet (no evidence that they cleared, e.g. a failed job
       that has not run again): they stay open. -Quiet = keys to close WITHOUT a resolved mail (the job was deactivated
       or removed, its server paused). Returns one decision per problem: { Key; Action; Problem; Row }:
         new       first seen (or seen again after it cleared), or seen again while its mail is still due
         changed   seen again with a different Variant: mailed again at once
         remind    still open, its last mail is >= RemindHours old: ONE "still happening (N times)" mail
         seen      still open, nothing to send
         kept      not seen now, kept open (-Keep, or an event inside its EventHoldHours)
         resolved  not seen now: it cleared - a "resolved" mail when its alert mail went out
         closed    closed without a mail (-Quiet, or an event past its EventHoldHours)
       Row = the open row to write (State, Count, FirstUtc, LastSeenUtc, LastMailUtc kept). No table write here. Pure. #>
    param([object[]]$Open = @(), [object[]]$Current = @(), [string[]]$Keep = @(), [string[]]$Quiet = @(), [datetime]$NowUtc = [datetime]::UtcNow,
          [int]$RemindHours = 24, [int]$EventHoldHours = 24)
    $get = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $rows = @{}
    foreach ($o in @($Open | Where-Object { $_ })) { $k = "$(& $get $o 'RowKey')"; if ($k) { $rows[$k] = $o } }
    $out = [System.Collections.Generic.List[object]]::new()
    $seenNow = @{}
    foreach ($p in @($Current | Where-Object { $_ })) {
        $key = ConvertTo-SitProblemKey "$($p.Key)"
        if ($seenNow.ContainsKey($key)) { continue }   # the same problem twice in one cycle: the first one counts
        $seenNow[$key] = $true
        $old = $rows[$key]
        $state = "$(& $get $old 'State')"
        # the problem's own count, read as a KEY: a hashtable's .Count is its number of entries (it made every count 4)
        $pc = & $get $p 'Count'; $cnt = if ($null -ne $pc -and "$pc" -ne '' -and $pc -isnot [System.Collections.IDictionary]) { [int]$pc } else { $null }
        if (-not $old -or $state -in 'resolved', 'closed') {
            $row = [ordered]@{ PartitionKey = 'open'; RowKey = $key; Kind = "$($p.Kind)"; Subject = "$($p.Subject)"; JobId = "$($p.JobId)"; Group = "$($p.Group)"
                Variant = "$($p.Variant)"; Event = [bool]$p.Event; Class = (Get-SitAlertClass "$($p.Kind)"); State = ''
                FirstUtc = $NowUtc; LastSeenUtc = $NowUtc; Count = $(if ($cnt) { $cnt } else { 1 }); Mails = 0; LastMailUtc = $null }
            $out.Add([pscustomobject]@{ Key = $key; Action = 'new'; Problem = $p; Row = $row }); continue
        }
        $row = [ordered]@{}; foreach ($n in 'PartitionKey', 'RowKey', 'Kind', 'Subject', 'JobId', 'Group', 'Variant', 'Event', 'Class', 'State', 'FirstUtc', 'LastSeenUtc', 'Count', 'Mails', 'LastMailUtc', 'Incident') { $row[$n] = & $get $old $n }
        $row.PartitionKey = 'open'; $row.RowKey = $key
        $row.Subject = "$($p.Subject)"; $row.Kind = "$($p.Kind)"; $row.Class = Get-SitAlertClass "$($p.Kind)"; $row.LastSeenUtc = $NowUtc
        $row.Count = if ($cnt) { $cnt } else { [int](& $get $old 'Count') + 1 }
        $row.Mails = [int](& $get $old 'Mails')
        $last = & $get $old 'LastMailUtc'
        $act = if ("$($p.Variant)" -and "$($p.Variant)" -ne "$(& $get $old 'Variant')") { $row.Variant = "$($p.Variant)"; 'changed' }
            elseif ($state -in 'pending', 'filtered', '') { 'new' }
            elseif ($state -eq 'mailed' -and (-not $last -or ($NowUtc - (ConvertTo-SitUtc $last)).TotalHours -ge $RemindHours)) { 'remind' }
            else { 'seen' }
        $out.Add([pscustomobject]@{ Key = $key; Action = $act; Problem = $p; Row = $row })
    }
    foreach ($key in @($rows.Keys | Sort-Object)) {
        if ($seenNow.ContainsKey($key)) { continue }
        $old = $rows[$key]; $state = "$(& $get $old 'State')"
        if ($state -in 'resolved', 'closed') { continue }
        $row = [ordered]@{}; foreach ($n in 'PartitionKey', 'RowKey', 'Kind', 'Subject', 'JobId', 'Group', 'Variant', 'Event', 'Class', 'State', 'FirstUtc', 'LastSeenUtc', 'Count', 'Mails', 'LastMailUtc', 'Incident') { $row[$n] = & $get $old $n }
        $isEvent = [bool](& $get $old 'Event') -and "$(& $get $old 'Event')" -ne 'False'
        $first = ConvertTo-SitUtc (& $get $old 'FirstUtc')
        $act = if ($key -in $Quiet) { 'closed' }
            elseif ($isEvent) { if ($first -and ($NowUtc - $first).TotalHours -lt $EventHoldHours) { 'kept' } else { 'closed' } }
            elseif ($key -in $Keep) { 'kept' }
            else { 'resolved' }
        if ($act -in 'resolved', 'closed') { $row.State = $act; $row.ResolvedUtc = $NowUtc }
        $out.Add([pscustomobject]@{ Key = $key; Action = $act; Problem = $null; Row = $row })
    }
    $out.ToArray()   # emitted as items: callers use @()
}
function Resolve-SitAlertSend {
    <# What the watcher does with one decision of Step-SitOpenAlerts (ALERT-MAIL-1 points 2-4). -Level = the level for this
       alert (Get-SitAlertLevelFor); -Allowed = the edition allows this kind (Test-SitAlertAllowed); -Hold = '' | 'digest'
       (the job's digest-only: no own mail) | 'quiet' (the job's quiet hours: held, mailed when they end); -MailOn = a
       sender and recipients; -Below = the ALERT-QUIET-1 reason it is still below its threshold (Get-SitAlertQuietHold:
       recorded with that reason, not mailed; never for SECURITY / GUARD). Returns { Send; MailAction (new | remind | resolved); State (the row's new state); Record
       (write a record row for the alert view); Why (plain words when not sent) }. A lower level never drops the RECORD. #>
    param([Parameter(Mandatory)]$Decision, [AllowEmptyString()][string]$Level = 'standard', [bool]$Allowed = $true,
          [AllowEmptyString()][string]$Hold = '', [bool]$MailOn = $true, [AllowEmptyString()][string]$Below = '')
    $row = $Decision.Row; $kind = "$($row.Kind)"; $was = "$($row.State)"
    $r = [ordered]@{ Send = $false; MailAction = ''; State = $was; Record = $false; Why = '' }
    switch ($Decision.Action) {
        { $_ -in 'new', 'changed', 'remind' } {
            $first = $Decision.Action -ne 'remind'
            # recorded ONCE when it appears (or changes), never on every 5-minute cycle it is still held back
            $fresh = -not $was -or $Decision.Action -eq 'changed'
            $r.MailAction = if ($first) { 'new' } else { 'remind' }
            # ALERT-QUIET-1 (owner 2026-12-06, SUP-2026-00948): below its threshold (Get-SitAlertQuietHold) a problem is recorded,
            # not mailed; a framework-critical alert (ALERT-MAIL-1 point 3: security, a guard that held data) always mails
            $why = if (-not $Allowed) { 'a ScheduleIT Pro alert (this install runs Community)' }
                elseif ("$Below".Trim() -and "$kind".ToUpperInvariant() -notin $script:SitAlertAlwaysMail) { "$Below".Trim() }
                elseif (-not (Test-SitAlertMailable -Kind $kind -Level $Level)) { "the alert level is $Level - this alert is recorded, not mailed" }
                elseif ($Hold -eq 'digest') { 'the job sends its alerts in the daily digest only' }
                else { '' }
            if ($why) { $r.State = 'filtered'; $r.Why = $why; $r.Record = $fresh; return [pscustomobject]$r }
            if ($Hold -eq 'quiet' -or -not $MailOn) {
                # held: mailed on a later cycle (quiet hours end, or a sender is set up); a reminder that is held keeps its state
                $r.State = if ($first) { 'pending' } else { $was }
                $r.Why = if ($Hold -eq 'quiet') { 'the job''s quiet hours: mailed when they end' } else { 'alert mail is not set up (no sender or no recipients)' }
                $r.Record = $fresh
                return [pscustomobject]$r
            }
            $r.Send = $true; $r.State = 'mailed'; $r.Record = $true
        }
        'resolved' {
            $r.MailAction = 'resolved'; $r.State = 'resolved'; $r.Record = $true
            # the person who got the alert gets its resolution (framework rule 2), whatever the level is now
            if ([int]$row.Mails -gt 0 -and $MailOn) { $r.Send = $true } else { $r.Why = $(if ([int]$row.Mails -gt 0) { 'alert mail is not set up' } else { 'no alert mail went out for it' }) }
        }
        'closed' { $r.State = 'closed'; $r.Record = $true; $r.Why = 'closed without a mail (the job or its server is no longer active, or a one-off that has passed)' }
        default { }
    }
    [pscustomobject]$r
}

# ---- ALERT-QUIET-1: a mail only for a problem that recurs (owner 2026-12-06, SUP-2026-00948: "I only want to have mail with
# 3-5 recurring failed events. SIT decides.") ------------------------------------------------------------------------------
function Test-SitDailyOrRarer {
    <# Does a job start once a day or less often? From its schedule (pure): daily, weekly, monthDays, firstWorkday and
       lastWorkday start once on a planned day; manual starts only by hand; an interval job of every >= 1440 minutes, or
       whose from-to window holds one start, too. Every other interval job starts more often. No schedule = by hand. #>
    param($Schedule)
    if (-not $Schedule) { return $true }
    $g = { param($n) if ($Schedule -is [System.Collections.IDictionary]) { $Schedule[$n] } elseif ($Schedule.PSObject.Properties[$n]) { $Schedule.$n } else { $null } }
    if ("$(& $g 'type')" -ne 'interval') { return $true }
    $every = 0; [void][int]::TryParse("$(& $g 'everyMinutes')", [ref]$every)
    if ($every -le 0 -or $every -ge 1440) { return $true }
    $from = if ("$(& $g 'from')") { ConvertTo-SitMinutes "$(& $g 'from')" } else { 0 }
    $to = if ("$(& $g 'to')") { ConvertTo-SitMinutes "$(& $g 'to')" } else { 1439 }
    ($to - $from) -lt $every
}
function Get-SitAlertMailAfter {
    <# How many bad runs (or missed starts) IN A ROW a job's FAILED / MISSED alert waits for before it mails (pure;
       ALERT-QUIET-1 point 1): the job's own policy.alerts.failAfter (a whole number 1-5) wins; else 1 for a job that runs once
       a day or less often (3 would take days - Test-SitDailyOrRarer), else 3. The threshold is not a Pro setting: it
       only ever sends fewer mails. A run of a job that is not in the job list (-JobId): ScheduleIT's own jobs that run
       every few minutes or on every event (updater, watcher, commands, events, support) wait for 3; any other (a package
       test run, the weekly API watch) mails on the first. #>
    param($Job, [AllowEmptyString()][string]$JobId = '')
    $get = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if ($null -eq $Job) { return $(if ($JobId -in 'sit-updater', 'sit-watcher', 'sit-commands', 'sit-events', 'sit-support') { 3 } else { 1 }) }
    $al = & $get (& $get $Job 'policy') 'alerts'
    $fa = & $get $al 'failAfter'
    $sch = & $get $Job 'schedule'
    # never more than the starts ONE day holds (correctness review of 1.2.29, M1): the watcher sees the runs of about one
    # day, so a daily job with failAfter 3 could never reach 3 and would never mail - a daily-or-rarer job is always 1
    if (Test-SitDailyOrRarer $sch) { return 1 }
    $every = 0; [void][int]::TryParse("$(& $get $sch 'everyMinutes')", [ref]$every)
    $from = if ("$(& $get $sch 'from')") { ConvertTo-SitMinutes "$(& $get $sch 'from')" } else { 0 }
    $to = if ("$(& $get $sch 'to')") { ConvertTo-SitMinutes "$(& $get $sch 'to')" } else { 1439 }
    $perDay = [Math]::Max(1, [Math]::Floor(($to - $from) / [Math]::Max(1, $every)) + 1)
    $n = 0
    $want = if ($null -ne $fa -and "$fa" -match '^\s*[1-5]\s*$' -and [int]::TryParse("$fa".Trim(), [ref]$n)) { $n } else { 3 }
    [int][Math]::Min($want, $perDay)
}
function Get-SitAlertQuietHold {
    <# ALERT-QUIET-1 (pure): '' = the alert mails as before; else the plain reason it is RECORDED, not mailed yet (open in the
       alerts view, in the heartbeat's Alerts, on the Today board and in the digest - ALERT-MAIL-1 point 4). Only FAILED and
       MISSED (-Count bad runs / missed starts in a row against -MailAfter, Get-SitAlertMailAfter) and SILENT (-SilentMinutes
       without a heartbeat against 60) wait; every other kind returns ''. #>
    param([AllowEmptyString()][string]$Kind = '', [int]$Count = 1, [int]$MailAfter = 3, $SilentMinutes = $null, [int]$SilentMailAfterMin = $script:SitSilentMailAfterMin)
    switch ("$Kind".ToUpperInvariant()) {
        'FAILED' { if ($Count -lt $MailAfter) { return "mail after $MailAfter in a row ($Count failed run$(if ($Count -ne 1) { 's' }) so far)" } }
        'MISSED' { if ($Count -lt $MailAfter) { return "mail after $MailAfter in a row ($Count missed start$(if ($Count -ne 1) { 's' }) so far)" } }
        'SILENT' { if ($null -ne $SilentMinutes -and [int]$SilentMinutes -lt $SilentMailAfterMin) { return "mail after $SilentMailAfterMin min without a heartbeat ($([int]$SilentMinutes) min so far)" } }
    }
    ''
}
function Get-SitMissedStarts {
    <# How many planned starts of a job were missed IN A ROW (pure; ALERT-QUIET-1): -Planned = the planned start times
       (Copenhagen wall clock) the watcher looks at, -Starts = the times its runs started (same clock). A planned start is
       missed when no run started at or after it (2 minutes early counts); the count is the missed ones after the job's last
       start. Returns { Count; First (the earliest missed planned time) }. #>
    param([datetime[]]$Planned = @(), [datetime[]]$Starts = @())
    $last = @($Starts | Sort-Object)[-1]
    $missed = @($Planned | Sort-Object | Where-Object { -not $last -or $_ -gt $last.AddMinutes(2) })
    [pscustomobject]@{ Count = $missed.Count; First = $(if ($missed) { $missed[0] } else { $null }) }
}
function New-SitUserRuns24h {
    <# Pure. RELEASE-KPI-GATE-1 (1.2.31 (o), owner 2026-12-07): the last 24 h of USER jobs (the system jobs $script:SitSystemJobs
       left out) -> [ordered]@{ started; succeeded; failed; missed; lateStarts; version }.
         started    runs that STARTED in the window (running ones included)
         succeeded  of those, ended Succeeded or Warning
         failed     of those, ended Failed / Refused / TimedOut / Blocked (a run a machine restart interrupted is not a failure)
         missed     planned starts in the window (older than 15 min) with no run started from 2 min before them until the
                    next planned start - an interval job: until everyMinutes x 3 + 5 min, as Test-SitIntervalMissed - that
                    another planned start has not already used (1.2.31 review R6: one start, one planned start); the same
                    jobs and planned times as the watcher's MISSED check (enabled, scheduled, not on a paused server, after
                    enabledSinceUtc, not inside a maintenance window)
         lateStarts planned starts whose run started more than 5 min after the planned time (and before the next planned one)
                    (a start counts for at most ONE planned time - 1.2.31 review R6)
         version    -Version (the version the install runs now)
       Times on the Copenhagen wall clock, as the schedules. -QuietHosts = the servers that are not Active. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$List, [object[]]$Runs = @(), [datetime]$NowUtc = [datetime]::UtcNow,
        [string[]]$QuietHosts = @(), [string]$Version = '')
    $now = $NowUtc.ToUniversalTime(); $from = $now.AddHours(-24)
    $get = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $user = @($Runs | Where-Object { $_ -and "$(& $get $_ 'JobId')" -notin $script:SitSystemJobs })
    $inWin = @($user | Where-Object { $s = ConvertTo-SitUtc (& $get $_ 'StartUtc'); $s -and $s -gt $from -and $s -le $now })
    $out = [ordered]@{ started = $inWin.Count
        succeeded = @($inWin | Where-Object { "$(& $get $_ 'Status')" -in 'Succeeded', 'Warning' }).Count
        failed = @($inWin | Where-Object { "$(& $get $_ 'Status')" -in 'Failed', 'Refused', 'TimedOut', 'Blocked' -and "$(& $get $_ 'Interrupted')" -notin 'True', 'true', '1' }).Count
        missed = 0; lateStarts = 0; version = $Version }
    $nowL = ConvertTo-SitCphWall $now; $fromL = ConvertTo-SitCphWall $from; $judgeTo = $nowL.AddMinutes(-15)
    $quiet = @($QuietHosts | ForEach-Object { "$_".ToLowerInvariant() })
    foreach ($j in @($List['jobs'])) {
        if (-not $j -or -not (& $get $j 'enabled')) { continue }
        $sch = & $get $j 'schedule'
        if (-not $sch -or "$(& $get $sch 'type')" -eq 'manual' -or "$(& $get $j 'id')" -in $script:SitSystemJobs) { continue }
        if ("$(& $get $j 'runner')" -ne 'cloud' -and "$(& $get $j 'host')".ToLowerInvariant() -in $quiet) { continue }
        # only planned times after the job was activated in ScheduleIT count (the watcher's rule; none recorded = none)
        $es = & $get $j 'enabledSinceUtc'
        if (-not $es) { continue }
        $since = ConvertTo-SitCphWall (ConvertTo-SitUtc $es)
        $cal = Get-SitJobCalendar $j $List
        $days = @($fromL.Date.AddDays(-1), $fromL.Date, $nowL.Date, $nowL.Date.AddDays(1) | Sort-Object -Unique)
        $all = @(@(foreach ($d in $days) { Get-SitRunTimesOnDate $sch $d $cal }) | Sort-Object -Unique)
        $starts = @($user | Where-Object { "$(& $get $_ 'JobId')" -eq "$(& $get $j 'id')" } | ForEach-Object { $s = ConvertTo-SitUtc (& $get $_ 'StartUtc'); if ($s) { ConvertTo-SitCphWall $s } } | Sort-Object)
        $isInt = "$(& $get $sch 'type')" -eq 'interval'
        $every = [math]::Max(1, [int]"$(& $get $sch 'everyMinutes')")
        $k = 0
        for ($i = 0; $i -lt $all.Count; $i++) {
            $pt = $all[$i]
            if ($pt -lt $fromL -or $pt -gt $judgeTo -or $pt -lt $since) { continue }
            if (Test-SitInMaintenance $List $j (ConvertFrom-SitCphWall $pt)) { continue }
            $next = if ($i + 1 -lt $all.Count) { $all[$i + 1] } else { [datetime]::MaxValue }
            $missEnd = if ($isInt) { $pt.AddMinutes(3 * $every + 5) } else { $next }
            while ($k -lt $starts.Count -and $starts[$k] -lt $pt.AddMinutes(-2)) { $k++ }
            $s = if ($k -lt $starts.Count -and $starts[$k] -lt $missEnd) { $starts[$k] } else { $null }
            if (-not $s) { if (-not ($isInt -and $missEnd -ge $nowL)) { $out.missed++ }; continue }   # an interval slot still inside its limit is not judged yet
            if ($s -gt $pt.AddMinutes(5) -and $s -lt $next) { $out.lateStarts++ }
            # 1.2.31 review R6: a start satisfies at most ONE planned time - it is used up, so one start never counts for two
            # slots (an interval job's run 1 min before its next slot was that slot's late start AND the next one's on-time
            # start). Per planned time otherwise; the watcher's MISSED alert keeps its own rule (Test-SitIntervalMissed).
            $k++
        }
    }
    $out
}
function ConvertTo-SitUserRunsCounts {
    <# Pure. New-SitUserRuns24h -> the heartbeat's Counts keys. Invardia's uplink takes Counts as a FLAT map of whole numbers
       (uplink.ts: keys ^[a-z][A-Za-z0-9]{0,30}$, values numbers; a nested object refuses the whole heartbeat), so the block is
       sent as userRuns24hStarted / Succeeded / Failed / Missed / LateStarts; its version is the heartbeat's own Version. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$UserRuns)
    [ordered]@{ userRuns24hStarted = [int]$UserRuns.started; userRuns24hSucceeded = [int]$UserRuns.succeeded; userRuns24hFailed = [int]$UserRuns.failed
        userRuns24hMissed = [int]$UserRuns.missed; userRuns24hLateStarts = [int]$UserRuns.lateStarts }
}
function New-SitHeartbeatAlerts {
    <# The heartbeat's Alerts block (framework HEARTBEAT-FIELDS, ALERT-MAIL-1 point 4; pure): { open [<= 20] { type, object,
       severity critical | warning | info, firstUtc, lastUtc, count, mailed }, resolved24h, level } from the alerts table's open
       rows (-Open). A problem below its ALERT-QUIET-1 threshold is in it too (mailed false): a threshold filters the mail,
       never the record. type = the key's first part, object = the rest in the allowed characters; the 20 most severe,
       newest first; a block over 8000 bytes keeps fewer items. #>
    param([object[]]$Open = @(), [AllowEmptyString()][string]$Level = 'standard', [datetime]$NowUtc = [datetime]::UtcNow)
    $get = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $iso = { param($v) $d = ConvertTo-SitUtc $v; if ($d) { $d.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } else { $null } }
    $sevOf = @{ critical = 'critical'; standard = 'warning'; everything = 'info' }
    $rank = @{ critical = 0; warning = 1; info = 2 }
    $items = [System.Collections.Generic.List[object]]::new(); $seen = @{}; $resolved = 0
    foreach ($o in @($Open | Where-Object { $_ })) {
        $st = "$(& $get $o 'State')"; $key = "$(& $get $o 'RowKey')"
        if ($st -eq 'resolved') { $ru = ConvertTo-SitUtc (& $get $o 'ResolvedUtc'); if ($ru -and ($NowUtc - $ru).TotalHours -le 24) { $resolved++ }; continue }
        if ($st -eq 'closed' -or -not $key) { continue }
        $parts = $key -split '\|', 2
        $type = ("$($parts[0])".ToLowerInvariant() -replace '[^a-z0-9._-]', '-'); if (-not $type) { continue }
        if ($type.Length -gt 48) { $type = $type.Substring(0, 48) }
        $obj = if ($parts.Count -gt 1 -and $parts[1]) { $parts[1] } else { 'install' }
        $obj = (($obj -replace '\|', '/') -replace "[^\p{L}\p{Nd} .,:;\-_/()\[\]'#@+=%]", '-').Trim(); if (-not $obj) { $obj = 'install' }
        if ($obj.Length -gt 120) { $obj = $obj.Substring(0, 120) }
        if ($seen.ContainsKey("$type|$obj")) { continue }; $seen["$type|$obj"] = $true
        $first = & $iso (& $get $o 'FirstUtc'); $lastSeen = & $iso (& $get $o 'LastSeenUtc'); if (-not $first) { continue }
        if (-not $lastSeen -or $lastSeen -lt $first) { $lastSeen = $first }
        $cnt = 1; [void][int]::TryParse("$(& $get $o 'Count')", [ref]$cnt); $cnt = [math]::Max(1, [math]::Min(1000000, $cnt))
        $mails = 0; [void][int]::TryParse("$(& $get $o 'Mails')", [ref]$mails)
        $items.Add([ordered]@{ type = $type; object = $obj; severity = $sevOf[(Get-SitAlertClass "$(& $get $o 'Kind')")]; firstUtc = $first; lastUtc = $lastSeen; count = $cnt; mailed = ($mails -gt 0) })
    }
    $lv = if ("$Level".ToLowerInvariant() -in $script:SitAlertLevels) { "$Level".ToLowerInvariant() } else { 'standard' }
    $top = @($items | Sort-Object @{ Expression = { $rank[$_.severity] } }, @{ Expression = { $_.lastUtc }; Descending = $true } | Select-Object -First 20)
    $b = [ordered]@{ open = $top; resolved24h = [math]::Min(100000, $resolved); level = $lv }
    while ((ConvertTo-Json -InputObject $b -Depth 5 -Compress).Length -gt 8000 -and @($b.open).Count) { $b.open = @($b.open | Select-Object -First (@($b.open).Count - 1)) }
    $b
}

# ---- a run a machine restart killed (1.2.29; the vendor's own server 2026-12-05 19:40, Invardia fix request 9c45b1eb) ----
function Get-SitBootUtc {
    <# When this machine started (pure): now minus the milliseconds since boot ([Environment]::TickCount64). #>
    param([long]$UptimeMs = [Environment]::TickCount64, [datetime]$NowUtc = [datetime]::UtcNow)
    $NowUtc.ToUniversalTime().AddMilliseconds(-[math]::Max(0, $UptimeMs))
}
function Get-SitInterruptedRuns {
    <# The runs of this server (-HostName) whose record still says Running but that started BEFORE the machine started
       (-BootUtc): their process cannot have survived the restart (pure). A cloud run, another server's run and a run that
       started after the boot are never touched. -Runs: the local run records and the run store's rows (one per RowKey). #>
    param([object[]]$Runs = @(), [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][datetime]$BootUtc)
    $get = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $seen = @{}
    foreach ($r in @($Runs | Where-Object { $_ })) {
        $k = "$(& $get $r 'RowKey')"
        if (-not $k -or $seen.ContainsKey($k)) { continue }
        if ("$(& $get $r 'Status')" -ne 'Running' -or "$(& $get $r 'Runner')" -eq 'cloud' -or "$(& $get $r 'Host')" -ine $HostName) { continue }
        $s = ConvertTo-SitUtc (& $get $r 'StartUtc')
        if (-not $s -or $s -ge $BootUtc.ToUniversalTime()) { continue }
        $seen[$k] = $true
        $r
    }
}
function New-SitInterruptedRun {
    <# The closed record of a run a restart killed (pure): Status Failed (no new status: every reader understands Failed),
       Interrupted = true, ExitCode 6, the message "Interrupted: the server restarted during the run", EndUtc = its last
       heartbeat (else the boot), DurationSec, RetryPending false. Everything else of the record is kept (a table row's
       Timestamp / etag fields are left out). A hashtable. #>
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][datetime]$BootUtc)
    $h = @{}
    if ($Run -is [System.Collections.IDictionary]) { foreach ($k in $Run.Keys) { $h["$k"] = $Run[$k] } } else { foreach ($p in $Run.PSObject.Properties) { $h[$p.Name] = $p.Value } }
    foreach ($k in @($h.Keys)) { if ("$k" -match '^(odata\.|Timestamp$|etag$)') { $h.Remove($k) } }
    $start = ConvertTo-SitUtc $h['StartUtc']; $hb = ConvertTo-SitUtc $h['HeartbeatUtc']
    $end = if ($hb -and $hb -lt $BootUtc.ToUniversalTime() -and (-not $start -or $hb -ge $start)) { $hb } else { $BootUtc.ToUniversalTime() }
    if ($start) { $h['StartUtc'] = $start }
    $h['Status'] = 'Failed'; $h['Interrupted'] = $true; $h['ExitCode'] = 6; $h['EndUtc'] = $end; $h['HeartbeatUtc'] = $end
    $h['DurationSec'] = $(if ($start) { [int][math]::Max(0, ($end - $start).TotalSeconds) } else { 0 })
    $h['CurrentTask'] = ''; $h['RetryPending'] = $false
    $h['Message'] = "Interrupted: the server restarted during the run (it started again at $($BootUtc.ToUniversalTime().ToString('yyyy-MM-dd HH:mm'))Z) - closed by the agent"
    $h
}

# ---- the SECURITY alerts of the two mail-scope checks (release review of 1.2.22, M1 + M2) -----------------------------
function Test-SitScopeAlertCleared {
    <# May an open SECURITY alert of a mail-scope check resolve? ONLY on evidence: a check that VERIFIED the sender - the
       watcher's own (key scope: -WatcherState verified for the sender that is wanted, -WatcherFrom = -Want) or the mail-send
       runner's (key mailsend-scope: -MailSendState verified). Unknown, unread, not-checked, not-verified or not-allowed
       keep it open: a record that could not be read is no proof that the right is limited. Pure. #>
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$WatcherState = '', [AllowEmptyString()][string]$WatcherFrom = '',
          [AllowEmptyString()][string]$Want = '', [AllowEmptyString()][string]$MailSendState = '')
    $k = ConvertTo-SitProblemKey $Key
    if ($k -eq 'scope') { return $WatcherState -eq 'verified' -and "$WatcherFrom".Trim() -and "$WatcherFrom".Trim() -ieq "$Want".Trim() }
    if ($k -eq 'mailsend-scope') { return $MailSendState -eq 'verified' }
    $false
}
function Get-SitScopeAlertFate {
    <# What happens to an OPEN mail-scope SECURITY alert that is not raised this cycle (pure; 1.2.22 review LOWs, fixed in
       1.2.24): 'resolve' on evidence (Test-SitScopeAlertCleared); 'close' (no resolved mail) when the mail-send runner is
       gone - its view says none: no runner was asked, so there is nothing left to check and the alert would stay open
       forever; else 'keep' (open, and the watcher's own alert is raised again for its daily reminder - Get-SitScopeReminderAlert). #>
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$WatcherState = '', [AllowEmptyString()][string]$WatcherFrom = '',
          [AllowEmptyString()][string]$Want = '', [AllowEmptyString()][string]$MailSendState = '')
    if (Test-SitScopeAlertCleared -Key $Key -WatcherState $WatcherState -WatcherFrom $WatcherFrom -Want $Want -MailSendState $MailSendState) { return 'resolve' }
    if ((ConvertTo-SitProblemKey $Key) -eq 'mailsend-scope' -and $MailSendState -eq 'none') { return 'close' }
    'keep'
}
function Get-SitScopeReminderAlert {
    <# The watcher's own scope alert, raised AGAIN while it is open and no check has verified the wanted sender (pure; 1.2.22
       review LOW, fixed in 1.2.24): a sender change to one whose check is not-verified (or not checked yet) is no evidence,
       so the alert stays a current problem and its daily reminder goes on - it never goes quiet. $null when it is not open,
       when it is cleared, or when the failed check raises it already (-Raised). The open row's subject is kept (no new
       variant, so no extra mail). #>
    param([object[]]$OpenRows = @(), [AllowEmptyString()][string]$State = '', [AllowEmptyString()][string]$CheckedFrom = '',
          [AllowEmptyString()][string]$Want = '', [datetime]$Day, [bool]$Raised = $false)
    if ($Raised) { return $null }
    $o = @($OpenRows | Where-Object { $_ -and "$($_.State)" -notin 'resolved', 'closed' -and (ConvertTo-SitProblemKey ([string]$_.RowKey)) -eq 'scope' }) | Select-Object -First 1
    if (-not $o) { return $null }
    if ((Get-SitScopeAlertFate -Key 'scope' -WatcherState $State -WatcherFrom $CheckedFrom -Want $Want) -ne 'keep') { return $null }
    $st = if ($State) { $State } else { 'not checked' }
    [pscustomobject]@{
        Key = "scope|$($Day.ToString('yyyyMMdd'))"; Subject = "$($o.Subject)"
        Body = "The watcher's Mail.Send right was found NOT limited to one mailbox, and no check has verified it since: the last check of $(if ("$Want".Trim()) { "$Want".Trim() } else { 'the sender' }) says $st. Scope it with an Exchange RBAC for Applications management scope; this alert resolves when a check verifies the sender."
    }
}
function Get-SitScopeAlertInfo {
    <# The explanation of a mail-scope SECURITY alert (ALERT-MAIL-1 point 1): the watcher's own sender (key scope) or the
       mail-send package runner (key mailsend-scope, id-sit-pkg-mail-send and its package mailbox -Mailbox). Returns
       { Cause; Done; Next }. Pure. #>
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$Mailbox = '')
    $mb = if ("$Mailbox".Trim()) { "$Mailbox".Trim() } else { 'the package mailbox chosen at install' }
    if ((ConvertTo-SitProblemKey $Key) -eq 'mailsend-scope') {
        return [pscustomobject]@{
            Cause = "The mail-send package runner's identity (id-sit-pkg-mail-send) holds Graph Mail.Send, and no Exchange RBAC for Applications management scope limits it to $mb - so a package could send mail as any mailbox of the tenant."
            Done = "Nothing was sent as another mailbox: the daily test send had no recipient. Packages keep sending from $mb only through ScheduleIT, and the runner checks again every day."
            Next = "Ask an Exchange admin to limit id-sit-pkg-mail-send to $mb with an Exchange RBAC for Applications management scope (New-ManagementScope for that one mailbox + New-ManagementRoleAssignment of 'Application Mail.Send'); the next daily check then verifies it and this alert resolves." }
    }
    [pscustomobject]@{
        Cause = 'The Exchange RBAC for Applications management scope that limits the watcher (id-sit-watcher) to its own alert mailbox is missing or does not cover its Mail.Send right.'
        Done = 'Nothing was sent as another mailbox: the test send had no recipient. ScheduleIT checks again every 24 hours and when the sender changes.'
        Next = 'Ask an Exchange admin to scope the watcher''s Mail.Send to the alert mailbox (an Exchange RBAC for Applications management scope); the next check then verifies it and this alert resolves.' }
}
function Get-SitDigestGroups {
    <# The daily digest obeys the alert level (release review of 1.2.22, M3): the job groups whose level mails a DIGEST
       (Standard or Everything; a group's own level wins over the install's). An empty answer = no digest mail - it is
       still recorded. Pure. #>
    param($Setting, [string[]]$Groups = @())
    @($Groups | Where-Object { $_ -ne $null } | Sort-Object -Unique | Where-Object { Test-SitAlertMailable -Kind DIGEST -Level (Get-SitAlertLevelFor -Setting $Setting -Group "$_") })
}
# ---- the analysis: what happened, the likely cause, what ScheduleIT did, the next step --------------------------------
function Get-SitLogTimeGap {
    <# Minutes between the last log line with a time stamp ("[yyyy-MM-dd HH:mm:ss]", ScheduleIT's own lines excluded) and
       -EndLocal; $null when no line has a time. Pure. #>
    param([string[]]$Lines = @(), [datetime]$EndLocal)
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) {
        $l = $Lines[$i]
        if ($l -match '\[scheduleit\]') { continue }
        if ($l -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]') { return [int][math]::Floor(($EndLocal - [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)).TotalMinutes) }
    }
    $null
}
function Get-SitRunAnalysis {
    <# The likely cause of a bad run (FAILED / TimedOut / Refused / Blocked, or SILENT: still Running, no heartbeat), read
       from the run record and its log, with what ScheduleIT already did and the ONE next step. -AgentAgeMin = minutes since
       the run's server last reported ($null for an Azure job). Returns { Cause; Done; Next }. Pure. #>
    param([Parameter(Mandatory)]$Run, [string[]]$Lines = @(), $AgentAgeMin = $null, [switch]$Silent, [string]$TimeZone = 'Europe/Copenhagen')
    $st = "$($Run.Status)"; $msg = "$($Run.Message)".Trim()
    $clip = { param($s) $t = ("$s" -replace '\s+', ' ').Trim(); if ($t.Length -gt 220) { $t.Substring(0, 217) + '...' } else { $t } }
    $err = @($Lines | Where-Object { $_ -match '\[ERROR\]|^\[stderr\]|FAILED|Exception|error' -and $_ -notmatch '\[scheduleit\] run .* finished' })
    $pick = { param($rx) @($err | Where-Object { $_ -match $rx }) | Select-Object -First 1 }
    $where = if ($Run.Runner -eq 'cloud' -or "$($Run.Host)" -match '^caj-|^azure') { 'in Azure' } else { "on $($Run.Host)" }
    if ($Silent) {
        if ($null -ne $AgentAgeMin -and $AgentAgeMin -gt 10) {
            return [pscustomobject]@{ Cause = "The ScheduleIT agent $where has not reported for $AgentAgeMin minutes either: the server is most likely down, restarting or off the network."
                Done = 'ScheduleIT keeps the run as Running until it reports again; the agent sends the run''s result as soon as it can reach Azure again.'
                Next = "Check that the server is on and can reach Azure. When it reports again, look at the run: if it did not finish, press Run again." }
        }
        return [pscustomobject]@{ Cause = "The run stopped reporting while the agent $where still reports: the runner process was most likely ended (a restart, an update, or someone stopped the process)."
            Done = 'ScheduleIT keeps the run as Running until it reports again, and mails no more about this run.'
            Next = 'Open the run and look at its last lines; if the job is not running on the server any more, press Run again.' }
    }
    $timeLimit = if ($Run.PSObject.Properties['TimeoutMinutes'] -and $Run.TimeoutMinutes) { " of $($Run.TimeoutMinutes) minutes" } else { '' }
    switch ($st) {
        'TimedOut' {
            $endL = if ($Run.EndUtc) { [TimeZoneInfo]::ConvertTimeFromUtc((ConvertTo-SitUtc $Run.EndUtc), [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)) } else { $null }
            $gap = if ($endL) { Get-SitLogTimeGap -Lines $Lines -EndLocal $endL } else { $null }
            $cause = if ($null -ne $gap -and $gap -ge 10) { "The script wrote nothing for the last $gap minutes before its time limit: it most likely hung, waiting on a network call, a locked file or a prompt nobody can answer." }
                else { "The script was still working when its time limit$timeLimit ended: the work took longer than the limit allows." }
            return [pscustomobject]@{ Cause = $cause; Done = 'ScheduleIT stopped the script and everything it started at the time limit, and kept its log.'
                Next = 'Open the run and read its last lines; fix what it waited for, or raise the job''s time limit (the job, Schedule), then press Run again.' }
        }
        'Refused' {
            return [pscustomobject]@{ Cause = "ScheduleIT refused to start it$(if ($msg) { ': ' + (& $clip $msg) } else { ' (a script that changed since it was approved, a folder the server does not allow, or a run-as account that is not verified)' })."
                Done = 'Nothing ran: ScheduleIT did not start the job.'
                Next = 'Open the job and fix what was refused (approve the changed script again, or the server''s script folders or run-as account), then press Run again.' }
        }
        'Blocked' {
            return [pscustomobject]@{ Cause = "It waits for another job that did not finish in time$(if ($msg) { ': ' + (& $clip $msg) })."
                Done = 'ScheduleIT did not start it, so it never ran on the data of an unfinished job.'
                Next = 'Open the job it waits for and see why that one did not finish; then press Run again on this one.' }
        }
    }
    # Failed: the first error line that names a cause
    $auth = $null; foreach ($l in $err) { $d = Get-SitAuthDenial $l; if ($d) { $auth = $d; break } }
    $net = & $pick 'No such host|could not be resolved|actively refused|Unable to connect|SocketException|The operation has timed out|A connection attempt failed|network path was not found|HttpRequestException'
    $mis = & $pick 'is not recognized as|CommandNotFoundException|was not loaded because no valid module|module .{0,60} (was )?not (found|loaded)|Could not load file or assembly'
    $fil = & $pick 'Cannot find path|does not exist|FileNotFound|Could not find (a part of )?the (file|path)'
    $cause = if ($auth) { "A sign-in or a right was refused: $(& $clip $auth)" }
        elseif ($net) { "A network call failed: $(& $clip ($net -replace '^\[stderr\]\s*', ''))" }
        elseif ($mis) { "A command or module the script needs is missing where it runs: $(& $clip ($mis -replace '^\[stderr\]\s*', ''))" }
        elseif ($fil) { "A file or folder the script needs is missing: $(& $clip ($fil -replace '^\[stderr\]\s*', ''))" }
        elseif ($err) { "The script reported: $(& $clip (($err | Select-Object -First 1) -replace '^\[stderr\]\s*', ''))" }
        elseif ($msg) { "The script ended with: $(& $clip $msg)" }
        else { "The script ended with exit code $($Run.ExitCode) and wrote no error line." }
    $retried = if ($Run.PSObject.Properties['Attempt'] -and [int]$Run.Attempt -gt 1) { " It was tried $([int]$Run.Attempt) times." } else { '' }
    [pscustomobject]@{ Cause = $cause
        Done = "ScheduleIT kept the full log.$retried No more mails about this job until it has succeeded again; then you get one 'resolved' mail."
        Next = 'Open the run, read the lines under Needs attention, fix the cause, then press Run again.' }
}
function Get-SitMissedAnalysis {
    <# Why a planned run did not start, from what the watcher knows: the job's server (its agent row), its job list version
       and an error the agent reported. Returns { Cause; Done; Next }. Pure. #>
    param([Parameter(Mandatory)]$Job, $Agent = $null, [AllowEmptyString()][string]$ListVersion = '', [datetime]$NowUtc = [datetime]::UtcNow)
    $h = "$($Job.host)"
    $cause = if ($Job.runner -eq 'cloud') { 'The Azure job did not start: its schedule in Azure may be off or not set yet (ScheduleIT''s update job sets it within about 15 minutes of a change).' }
        elseif (-not $Agent) { "No ScheduleIT agent has ever reported from $h, so nothing there can start it." }
        elseif ($Agent.HeartbeatUtc -and ($NowUtc - (ConvertTo-SitUtc $Agent.HeartbeatUtc)).TotalMinutes -gt 10) { "The ScheduleIT agent on $h has not reported for $([int]($NowUtc - (ConvertTo-SitUtc $Agent.HeartbeatUtc)).TotalMinutes) minutes: the server is most likely off, restarting or off the network." }
        elseif ("$($Agent.LastError)".Trim()) { "The agent on $h refused the newest job list, so it still runs an older one: $("$($Agent.LastError)".Trim())" }
        elseif ($ListVersion -and "$($Agent.JobListVersion)" -and "$($Agent.JobListVersion)" -ne $ListVersion) { "$h has not taken the newest job list yet (it runs version $($Agent.JobListVersion), the list is $ListVersion)." }
        else { "The agent on $h is up and has the newest job list, so Windows Task Scheduler did not start the job's task (\ScheduleIT\$($Job.id)): it may be disabled, or the server was busy or restarting at that time." }
    [pscustomobject]@{ Cause = $cause
        Done = 'ScheduleIT did not start it by itself (a run at the wrong time can do harm). It mails no more about this until the job runs again; then you get one ''resolved'' mail.'
        Next = 'Open the job and press Run now if the run is still needed; then check the cause above.' }
}

# ---- portal links -----------------------------------------------------------------------------------------------------
function Get-SitJobLink {
    <# The portal address of one job: <portal>/?job=<id>#jobs (the query survives the sign-in, the portal opens the job).
       $null when the portal address or the id is not known. Pure. #>
    param([AllowEmptyString()][string]$PortalUrl, [AllowEmptyString()][string]$JobId)
    if (-not $PortalUrl -or $JobId -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { return $null }
    "$($PortalUrl.TrimEnd('/'))/?job=$JobId#jobs"
}
function Get-SitViewLink {
    <# The portal address of one page: <portal>/?view=<view>#<view>. $null when the portal address is not known. Pure. #>
    param([AllowEmptyString()][string]$PortalUrl, [Parameter(Mandatory)][ValidatePattern('^[a-z]+$')][string]$View)
    if (-not $PortalUrl) { return $null }
    "$($PortalUrl.TrimEnd('/'))/?view=$View#$View"
}

function New-SitDocsMail {
    <# The daily docs-check mail (framework DOCS-1.7; 1.2.33: it carries the Health link like every other alert mail): the
       gaps, the next step and the button to the portal's Health page (Get-SitViewLink -View health; no button when the
       portal address is not known). The gaps go in as encoded text. -> New-SitAlertMail's { Kind; What; Body; Type }. Pure. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Gaps, [AllowEmptyString()][string]$PortalUrl = '')
    $n = @($Gaps).Count
    $items = (@($Gaps | ForEach-Object { "<li>$([Net.WebUtility]::HtmlEncode("$_"))</li>" }) -join '')
    New-SitAlertMail -Problem @{ Kind = 'DOCS'; Subject = "$n gap(s) between the docs and the code"
        What = "The released ScheduleIT docs do not match the released code ($n gap(s), listed below)."
        Next = 'Fix the docs (or the code) and release; the test gate (tests/ScheduleIT.Docs.Tests.ps1) runs the same check.'
        Link = (Get-SitViewLink -PortalUrl $PortalUrl -View health); LinkText = 'Open Health in ScheduleIT'
        Extra = "<ul style=""margin:8px 0 0 0"">$items</ul>" } -MailAction new
}

# ---- the mail ---------------------------------------------------------------------------------------------------------
function New-SitAlertMail {
    <# The mail of one alert (ALERT-MAIL-1 point 1): what happened, the likely cause, what ScheduleIT already did, the ONE
       next step with its button. -Problem: { Kind; Subject (the short what); What; Cause; Done; Next; Link; LinkText; Extra
       (HTML that is already safe, e.g. the run's log) }. -MailAction new | remind | resolved; -Row = the open row (Count,
       FirstUtc) for a reminder or a resolution. Returns { Kind (for Format-SitMail); What (the subject's what); Body (HTML);
       Type }. The HTML declares UTF-8 (MAIL-UTF8-1). Pure.
       -InvardiaLink (UPLINK-CAUSES, 1.2.48): the customer's environment page in Invardia's portal (Get-SitInvardiaEnvironmentLink)
       - ONE line under the ScheduleIT button (New-SitInvardiaLinkLine); '' = no line. The ScheduleIT button stays. #>
    param([Parameter(Mandatory)]$Problem, [ValidateSet('new', 'remind', 'resolved')][string]$MailAction = 'new', $Row = $null,
          [datetime]$NowUtc = [datetime]::UtcNow, [string]$TimeZone = 'Europe/Copenhagen', [AllowEmptyString()][string]$InvardiaLink = '')
    $e = { param($s) [Net.WebUtility]::HtmlEncode("$s") }
    $tz = try { [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone) } catch { [TimeZoneInfo]::Utc }
    $loc = { param($u) if ($u) { [TimeZoneInfo]::ConvertTimeFromUtc((ConvertTo-SitUtc $u), $tz).ToString('yyyy-MM-dd HH:mm') } else { '' } }
    $subj = "$($Problem.Subject)"
    $n = if ($Row -and $Row.Count) { [int]$Row.Count } else { 1 }
    $first = if ($Row) { & $loc $Row.FirstUtc } else { '' }
    $color = '#b00020'
    switch ($MailAction) {
        'remind' {
            $what = "still happening ($n times): $subj"; $head = "Still happening: $subj"
            $lead = "This problem is still open: seen $n times since $first (Copenhagen). This is the one reminder a day; the first mail had the details, repeated below."
        }
        'resolved' {
            $what = $subj; $head = "Resolved: $subj"; $color = '#1a7f37'   # the subject's severity word says Resolved (Format-SitMail)
            $lead = "This problem has cleared: first seen $first, seen $n times, cleared $(& $loc $NowUtc) (Copenhagen)."
        }
        default { $what = $subj; $head = "$(if ("$($Problem.What)") { $Problem.What } else { $subj })"; $lead = '' }
    }
    $sec = { param($t, $v) if ("$v".Trim()) { "<h4 style=""margin:12px 0 4px 0"">$(& $e $t)</h4><p style=""margin:0"">$(& $e $v)</p>" } else { '' } }
    $button = New-SitMailButton -Url "$($Problem.Link)" -Text $(if ("$($Problem.LinkText)") { "$($Problem.LinkText)" } else { 'Open in ScheduleIT' })
    $button += New-SitInvardiaLinkLine -Url $InvardiaLink   # UPLINK-CAUSES: + the Invardia environment page, under our own button
    $body = if ($MailAction -eq 'resolved') {
        (& $sec 'What happened' $lead) + (& $sec 'What ScheduleIT did' 'It closed the alert. If the problem comes back, you get a new mail.') + (& $sec 'Next step' 'Nothing to do.') + $button
    } else {
        $(if ($lead) { "<p style=""margin:0 0 6px 0"">$(& $e $lead)</p>" }) +
        (& $sec 'What happened' "$($Problem.What)") + (& $sec 'Likely cause' "$($Problem.Cause)") + (& $sec 'What ScheduleIT already did' "$($Problem.Done)") +
        (& $sec 'Next step' "$($Problem.Next)") + $button + "$($Problem.Extra)"
    }
    $html = "<meta http-equiv=""Content-Type"" content=""text/html; charset=utf-8""><div style=""font-family:Segoe UI,Arial,sans-serif;font-size:14px""><h3 style=""margin:0 0 8px 0;color:$color"">$(& $e $head)</h3>$body</div>"
    [pscustomobject]@{ Kind = $(if ($MailAction -eq 'resolved') { 'RESOLVED' } else { "$($Problem.Kind)" }); What = $what; Body = $html; Type = 'HTML' }
}

# ---- MISSED for an interval job: only inside its from-to window (defect found 2026-12-05) -------------------------------
function Test-SitIntervalMissed {
    <# Is an interval job MISSED now? It has not started for more than everyMinutes x 3 + 5 minutes - counted only INSIDE its
       planned window on its planned days (Get-SitRunTimesOnDate: the from-to window and the job's calendar). Outside the
       window it is not missed, and the count starts at the window's first planned time (a run last evening does not make
       the morning's first minutes "missed"). A job without from / to runs all day: the count runs across midnight. Times
       are Copenhagen wall clock. Returns $null, or { LimitMin; CountFrom; WindowFrom; WindowTo }. Pure. #>
    param([Parameter(Mandatory)][hashtable]$Schedule, [datetime]$NowLocal, [datetime]$SinceLocal = [datetime]::MinValue, $LastStartLocal = $null, [hashtable]$Calendar)
    if ($Schedule.type -ne 'interval' -or -not [int]$Schedule.everyMinutes) { return $null }
    $every = [int]$Schedule.everyMinutes; $limit = $every * 3 + 5
    $windowed = ($Schedule.Contains('from') -and $Schedule.from) -or ($Schedule.Contains('to') -and $Schedule.to)
    $times = @(Get-SitRunTimesOnDate $Schedule $NowLocal.Date $Calendar)
    if (-not $times.Count) { return $null }                                  # not a planned day (calendar)
    $wFrom = $times[0]; $wTo = $times[-1].AddMinutes($every)
    if ($windowed -and ($NowLocal -lt $wFrom -or $NowLocal -gt $wTo)) { return $null }   # outside the window: not missed
    $from = $SinceLocal
    if ($windowed -and $wFrom -gt $from) { $from = $wFrom }
    if ($LastStartLocal -and [datetime]$LastStartLocal -gt $from) { $from = [datetime]$LastStartLocal }
    if ($from -eq [datetime]::MinValue) { return $null }
    if (($NowLocal - $from).TotalMinutes -le $limit) { return $null }
    [pscustomobject]@{ LimitMin = $limit; CountFrom = $from; WindowFrom = $(if ($windowed) { $wFrom }); WindowTo = $(if ($windowed) { $wTo }) }
}

# ---- the agent's result delivery (defect found 2026-12-05) ------------------------------------------------------------
# A run whose record or log did not reach Azure live leaves pending\<run>.json; the agent re-sends it. Its log is the
# runner's LIVE append blob, so a block-blob PUT over it fails with 409 InvalidBlobType for ever (blob versioning keeps
# that type even after a delete). The re-send appends only the missing tail; when the remote log is not a prefix of the
# local one it writes the whole log under its own name (<run>.agent.log) and the run row points there.
function Get-SitLogUploadPlan {
    <# How to bring the remote log up to the local one: create | append | none | replace | rename. -RemoteType = the blob's
       x-ms-blob-type ('' = it does not exist); -TailMatches = the remote's last bytes equal the local file's bytes at the
       same place (the remote is a prefix of the local log). Returns { Action; Offset }. Pure. #>
    param([AllowEmptyString()][string]$RemoteType = '', [long]$RemoteLength = 0, [long]$LocalLength = 0, [bool]$TailMatches = $true)
    if (-not $RemoteType) { return [pscustomobject]@{ Action = 'create'; Offset = 0 } }
    if ($RemoteType -eq 'BlockBlob') { return [pscustomobject]@{ Action = 'replace'; Offset = 0 } }
    if ($RemoteType -eq 'AppendBlob' -and $RemoteLength -le $LocalLength -and $TailMatches) {
        return [pscustomobject]@{ Action = $(if ($RemoteLength -eq $LocalLength) { 'none' } else { 'append' }); Offset = $RemoteLength }
    }
    [pscustomobject]@{ Action = 'rename'; Offset = 0 }
}
function Get-SitAgentLogName {
    <# The name the agent writes a whole log under when the live one cannot be completed: <job>/<run>.agent.log. Pure. #>
    param([Parameter(Mandatory)][string]$Name)
    if ($Name -match '\.agent\.log$') { return $Name }
    ($Name -replace '\.log$', '') + '.agent.log'
}
function Send-SitRunLog {
    <# Brings the run's log in Azure up to the local file (NOT pure: storage calls). HEAD the blob; none -> a new append blob
       with the whole log; an append blob that is a prefix of the local log -> only the missing tail, appended at its exact
       position (x-ms-blob-condition-appendpos: never twice); a block blob -> replaced; anything else -> the whole log under
       <run>.agent.log. Returns { Blob (the name the log is under now); Action; Bytes }. Throws when a call fails. #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$LocalPath,
          [string]$Container = 'logs', [hashtable]$Auth = @{ Kind = 'Auto' })
    $bytes = [IO.File]::ReadAllBytes($LocalPath)
    $base = "https://$Account.blob.core.windows.net/$Container"
    $append = {
        param($n, [long]$from, [long]$pos)
        $max = 4MB
        for ($o = $from; $o -lt $bytes.Length; $o += $max) {
            $len = [int][math]::Min($max, $bytes.Length - $o)
            $chunk = New-Object byte[] $len; [Array]::Copy($bytes, $o, $chunk, 0, $len)
            Invoke-SitStorage -Uri "$base/$n`?comp=appendblock" -Method PUT -Headers @{ 'x-ms-blob-condition-appendpos' = "$($pos + ($o - $from))" } -Body $chunk -ContentType 'application/octet-stream' -Auth $Auth | Out-Null
        }
    }
    $h = Invoke-SitStorage -Uri "$base/$Name" -Method HEAD -AllowStatus 404 -Auth $Auth
    $type = ''; $rlen = 0L
    if ($h.Status -ne 404) { $type = "$(@($h.Headers['x-ms-blob-type'])[0])"; $rlen = [long]"$(@($h.Headers['Content-Length'])[0])" }
    $match = $true
    if ($type -eq 'AppendBlob' -and $rlen -gt 0 -and $rlen -le $bytes.Length) {
        $k = [long][math]::Min(256, $rlen)
        $g = Invoke-SitStorage -Uri "$base/$Name" -Headers @{ 'x-ms-range' = "bytes=$($rlen - $k)-$($rlen - 1)" } -Auth $Auth
        $match = "$($g.Content)" -ceq [Text.Encoding]::UTF8.GetString($bytes, [int]($rlen - $k), [int]$k)
    }
    $plan = Get-SitLogUploadPlan -RemoteType $type -RemoteLength $rlen -LocalLength $bytes.Length -TailMatches $match
    switch ($plan.Action) {
        'none' { return [pscustomobject]@{ Blob = $Name; Action = 'none'; Bytes = 0 } }
        'append' { & $append $Name $plan.Offset $plan.Offset; return [pscustomobject]@{ Blob = $Name; Action = 'append'; Bytes = $bytes.Length - $plan.Offset } }
        'create' {
            Invoke-SitStorage -Uri "$base/$Name" -Method PUT -Headers @{ 'x-ms-blob-type' = 'AppendBlob'; 'x-ms-blob-content-type' = 'text/plain; charset=utf-8'; 'If-None-Match' = '*' } -Body ([byte[]]@()) -Auth $Auth | Out-Null
            & $append $Name 0 0; return [pscustomobject]@{ Blob = $Name; Action = 'create'; Bytes = $bytes.Length }
        }
        'replace' {
            Invoke-SitStorage -Uri "$base/$Name" -Method PUT -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } -Body $bytes -ContentType 'text/plain; charset=utf-8' -Auth $Auth | Out-Null
            return [pscustomobject]@{ Blob = $Name; Action = 'replace'; Bytes = $bytes.Length }
        }
        default {
            $alt = Get-SitAgentLogName $Name
            Invoke-SitStorage -Uri "$base/$alt" -Method PUT -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } -Body $bytes -ContentType 'text/plain; charset=utf-8' -Auth $Auth | Out-Null
            return [pscustomobject]@{ Blob = $alt; Action = 'rename'; Bytes = $bytes.Length }
        }
    }
}
$script:SitPendingBackoffMin = @(1, 2, 4, 8, 15, 30, 30, 30)
function Step-SitPendingTry {
    <# One failed re-send of a pending run: counts the try and sets when the next one is due (1, 2, 4, 8, 15, 30, 30, 30
       minutes - never every 10-second cycle). After -MaxTries (8, about 90 minutes) it GIVES UP: GaveUp, one try a day after
       that, and the agent reports it in its heartbeat (Undelivered) so the watcher raises ONE alert. -State = the state
       so far (or $null). Returns the new state { Tries; NextUtc; GaveUp; GaveUpUtc; FirstUtc; LastError; RowDone; LogDone;
       LogBlob }. Pure. #>
    param($State = $null, [datetime]$NowUtc = [datetime]::UtcNow, [AllowEmptyString()][string]$Message = '', [int]$MaxTries = 8)
    $s = [ordered]@{ Tries = 0; NextUtc = $null; GaveUp = $false; GaveUpUtc = $null; FirstUtc = $NowUtc; LastError = ''; RowDone = $false; LogDone = $false; LogBlob = '' }
    if ($State) { foreach ($k in @($s.Keys)) { $v = if ($State -is [System.Collections.IDictionary]) { $State[$k] } elseif ($State.PSObject.Properties[$k]) { $State.$k } else { $null }; if ($null -ne $v) { $s[$k] = $v } } }
    $s.Tries = [int]$s.Tries + 1
    $s.LastError = $(if ($Message.Length -gt 300) { $Message.Substring(0, 300) } else { $Message })
    if ($s.Tries -ge $MaxTries) {
        if (-not $s.GaveUp) { $s.GaveUpUtc = $NowUtc }
        $s.GaveUp = $true; $s.NextUtc = $NowUtc.AddHours(24)
    } else {
        $m = $script:SitPendingBackoffMin[[math]::Min($s.Tries, $script:SitPendingBackoffMin.Count) - 1]
        $s.NextUtc = $NowUtc.AddMinutes($m)
    }
    [pscustomobject]$s
}
function Test-SitPendingDue {
    <# Is a pending run's next re-send due? No state, or its NextUtc has passed. Pure. #>
    param($State = $null, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $State -or -not $State.NextUtc) { return $true }
    (ConvertTo-SitUtc $State.NextUtc) -le $NowUtc
}

# ---- ALERT-INCIDENT-GROUP (1.2.48; Invardia 2026-12-10 after the 31-mail flood of the 1.2.47 ring 0 deploy) ---------------
# An incident that breaks many jobs at once (a deploy, one shared cause) sends ONE alert mail naming the jobs and their count,
# not one per job; every job's own alert row and record stay (ALERT-MAIL-1 point 4: never silent). New FAILED alerts of one
# watcher cycle are grouped by their CAUSE (Get-SitIncidentCause: the error code + the error text with what differs per job
# taken out) when at least $SitIncidentMinJobs share it; a cause already mailed as an incident in the last
# $SitIncidentWindowMinutes takes later jobs in without another mail (the alerts row uplink / incident|<id>); the jobs of one
# incident that recover in a cycle get ONE resolved mail. Different recipients never share a mail (Group-SitIncidentSends).
$script:SitIncidentMinJobs = 3
$script:SitIncidentWindowMinutes = 60
function Get-SitIncidentCause {
    <# Pure. The shared-cause signature of a failed run (-Run, its row): { Id (16 hex of SHA-256); Code (Get-SitRunCodeClass,
       '' none); Text (the deciding error line - ErrorDetail, else Message - redacted, with the job's id / name, GUIDs, times
       and long numbers / hex ids taken out, lower case, at most 160 characters); Shown (the redacted line as a person reads
       it, at most 300) }. $null when the run has neither a code nor a text. #>
    param([Parameter(Mandatory)]$Run)
    $g = { param($k) if ($Run -is [System.Collections.IDictionary]) { $Run[$k] } elseif ($Run.PSObject.Properties[$k]) { $Run.$k } }
    $cc = try { Get-SitRunCodeClass -Run ([pscustomobject]@{ Status = "$(& $g 'Status')"; FailKind = "$(& $g 'FailKind')"; StopKind = "$(& $g 'StopKind')" }) } catch { $null }
    $raw = "$(& $g 'ErrorDetail')"; if (-not $raw.Trim()) { $raw = "$(& $g 'Message')" }
    $raw = ConvertTo-SitRedactedText (($raw -split "`n")[0])
    $shown = ($raw -replace '\s+', ' ').Trim(); if ($shown.Length -gt 300) { $shown = $shown.Substring(0, 300) }
    $t = $shown
    foreach ($w in @("$(& $g 'JobId')", "$(& $g 'JobName')") | Where-Object { $_.Trim().Length -ge 3 } | Sort-Object Length -Descending) { $t = $t -ireplace [regex]::Escape($w.Trim()), '<job>' }
    $t = $t -replace '(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', '<id>'
    $t = $t -replace '\b\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?Z?)?\b', '<time>'
    $t = $t -replace '\b\d{1,2}:\d{2}(:\d{2})?\b', '<time>'
    $t = $t -replace '(?i)\b(?=[0-9a-f]*\d)[0-9a-f]{12,}\b', '<hex>'
    $t = $t -replace '\d{5,}', '#'
    $t = ($t -replace '\s+', ' ').Trim().ToLowerInvariant()
    if ($t.Length -gt 160) { $t = $t.Substring(0, 160) }
    $code = if ($cc) { "$($cc.Code)" } else { '' }
    if (-not $code -and -not $t) { return $null }
    $id = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$code|$t"))).Substring(0, 16).ToLowerInvariant()
    [pscustomobject]@{ Id = $id; Code = $code; Text = $t; Shown = $shown }
}
function Get-SitIncidentPlan {
    <# Pure. Which alert decisions of this watcher cycle are part of an incident. -Items: one per decision { Key; Kind; Action
       (the decision's); CauseId (Get-SitIncidentCause's Id of a FAILED alert, '' none); Incident (the open row's incident id,
       '' none) }; -Incidents: the incident rows (RowKey incident|<id>, MailedUtc). Returns a hashtable Key -> { Id; Mode }:
         mail      a NEW FAILED alert whose cause >= -MinJobs new FAILED alerts of this cycle share: ONE mail for them all
         joined    a NEW FAILED alert whose cause was mailed as an incident in the last -WindowMinutes: recorded, no new mail
         resolved  a resolved alert whose open row names an incident: ONE resolved mail per incident
         remind    a reminder of an alert whose open row names an incident: ONE reminder per incident
       An alert not in the plan is mailed on its own, as before. #>
    param([object[]]$Items = @(), [object[]]$Incidents = @(), [datetime]$NowUtc = [datetime]::UtcNow,
        [int]$MinJobs = $script:SitIncidentMinJobs, [int]$WindowMinutes = $script:SitIncidentWindowMinutes)
    $get = { param($o, $k) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$k] } elseif ($o.PSObject.Properties[$k]) { $o.$k } }
    $recent = @{}
    foreach ($i in @($Incidents | Where-Object { $_ })) {
        $rk = "$(& $get $i 'RowKey')"; if ($rk -notmatch '^incident\|([0-9a-f]{16})$') { continue }
        $iid = $Matches[1]
        $m = & $get $i 'MailedUtc'; if (-not $m) { continue }
        $mu = ConvertTo-SitUtc $m
        if ($mu -and ($NowUtc - $mu).TotalMinutes -le $WindowMinutes -and ($NowUtc - $mu).TotalMinutes -ge -5) { $recent[$iid] = $true }
    }
    $plan = @{}
    $new = @($Items | Where-Object { $_ -and "$(& $get $_ 'Kind')" -eq 'FAILED' -and "$(& $get $_ 'Action')" -eq 'new' -and "$(& $get $_ 'CauseId')" })
    foreach ($grp in ($new | Group-Object { "$(& $get $_ 'CauseId')" })) {
        $mode = if ($recent.ContainsKey($grp.Name)) { 'joined' } elseif ($grp.Count -ge $MinJobs) { 'mail' } else { $null }
        if ($mode) { foreach ($x in $grp.Group) { $plan["$(& $get $x 'Key')"] = [pscustomobject]@{ Id = $grp.Name; Mode = $mode } } }
    }
    # an incident's jobs: their recovery = ONE resolved mail, their daily reminder = ONE reminder (never one per job)
    foreach ($x in @($Items | Where-Object { $_ -and "$(& $get $_ 'Action')" -in 'resolved', 'remind' -and "$(& $get $_ 'Incident')" -match '^[0-9a-f]{16}$' })) {
        $plan["$(& $get $x 'Key')"] = [pscustomobject]@{ Id = "$(& $get $x 'Incident')"; Mode = "$(& $get $x 'Action')" }
    }
    $plan
}
function Group-SitIncidentSends {
    <# Pure. The mails of this cycle's incidents: the deferred alerts (-Members, each { Key; Id; Mode; Rcpt (its recipients) })
       grouped by incident, mode and the SAME recipient list (a job's own recipients never see another's) - one group = ONE
       mail. Returns @({ Id; Mode; Rcpt; Members }). #>
    param([object[]]$Members = @())
    @(foreach ($grp in (@($Members | Where-Object { $_ }) | Group-Object { "$($_.Id)|$($_.Mode)|$((@($_.Rcpt) | ForEach-Object { "$_".ToLowerInvariant() } | Sort-Object -Unique) -join ',')" })) {
        $f = $grp.Group[0]
        [pscustomobject]@{ Id = "$($f.Id)"; Mode = "$($f.Mode)"; Rcpt = @($f.Rcpt); Members = @($grp.Group) }
    })
}
function New-SitIncidentMail {
    <# Pure. The ONE mail of an incident (ALERT-MAIL-1 point 1 shape, through New-SitAlertMail): -Jobs = the job ids, -Cause =
       the shared error line as a person reads it (Get-SitIncidentCause's Shown), -Code = its error code, -MailAction new |
       resolved, -FirstUtc = when the incident began. Returns New-SitAlertMail's { Kind; What; Body; Type }. #>
    param([Parameter(Mandatory)][string[]]$Jobs, [AllowEmptyString()][string]$Cause = '', [AllowEmptyString()][string]$Code = '',
        [ValidateSet('new', 'remind', 'resolved')][string]$MailAction = 'new', [AllowEmptyString()][string]$PortalUrl = '', $FirstUtc = $null, [datetime]$NowUtc = [datetime]::UtcNow,
        [AllowEmptyString()][string]$InvardiaLink = '')   # UPLINK-CAUSES (1.2.48): the Invardia environment page line, as New-SitAlertMail
    $e = { param($s) [Net.WebUtility]::HtmlEncode("$s") }
    $j = @($Jobs | Where-Object { "$_".Trim() } | Sort-Object -Unique)
    $n = $j.Count
    $names = if ($n -le 8) { $j -join ', ' } else { "$(($j | Select-Object -First 8) -join ', ') and $($n - 8) more" }
    $list = "<h4 style=""margin:12px 0 4px 0"">The jobs ($n)</h4><ul style=""margin:0"">" + (($j | ForEach-Object { "<li>$(& $e $_)</li>" }) -join '') + '</ul>'
    $prob = if ($MailAction -eq 'resolved') {
        @{ Kind = 'FAILED'; Subject = "$n jobs of one incident recovered: $names"; Link = (Get-SitViewLink -PortalUrl $PortalUrl -View health); LinkText = 'Open Health in ScheduleIT' }
    } else {
        @{ Kind = 'FAILED'; Subject = "$n jobs failed with the same cause$(if ($Code) { " ($Code)" }): $names"
           What = "$n jobs failed at once with the same error - one incident, not $n separate problems: $names."
           Cause = $(if ("$Cause".Trim()) { "The same error in every one of them: $Cause" } else { 'The same error code in every one of them.' })
           Done = 'ScheduleIT sends this ONE mail for the incident instead of one per job; each job''s failure is still recorded on its own (Health > Alerts). Jobs that fail with the same cause within the next hour join this incident without another mail, and you get one mail when they recover.'
           Next = 'Fix the shared cause first - often a change made just before (a deploy, a right, a network or platform change) - then run one of the jobs again; the others recover on their next run.'
           Link = (Get-SitViewLink -PortalUrl $PortalUrl -View health); LinkText = 'Open Health in ScheduleIT'; Extra = $list }
    }
    New-SitAlertMail -Problem $prob -MailAction $MailAction -Row @{ Count = $n; FirstUtc = $FirstUtc } -NowUtc $NowUtc -InvardiaLink $InvardiaLink
}
