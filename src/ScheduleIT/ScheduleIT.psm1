#Requires -Version 7.2
<#
  ScheduleIT core: the job-list model (jobs.json), validation, the schedule engine and shared paths.
  Used by the runner, the agent, the reconciler, the CLI and (later) the portal + watcher.

  jobs.json (schemaVersion 1):
  {
    "schemaVersion": 1,
    "rules": { "timeZone": "Europe/Copenhagen", "slotMinutes": 15, "slotGroups": [...],
               "blackout": [ { "from": "02:45", "to": "05:00", "groups": [...] } ],
               "laterOnlyGroups": [ "BILLING" ] },
    "jobs": [ {
        "id": "backup-invardia",                       ^[a-z0-9][a-z0-9-]{1,62}$, never reused
        "name": "...", "group": "BACKUP", "enabled": true, "description": "...",
        "runner": "local" | "cloud",
        "host": "server01",                            local only
        "runAs": "SYSTEM" | "DOMAIN\\gMSA-xxx$",        local only
        "containerJob": "caj-...",                     cloud only
        "schedule": { "type": "daily", "at": "05:15" }  | weekly{days,at} | interval{everyMinutes,from?,to?}
                    | monthDays{days,at} | firstWorkday{at} | manual
        "timeoutMinutes": 120,
        "tasks": [ { "name": "...", "type": "pwsh" | "powershell" | "python" | "azcli" | "cmd" | "exe", "path": "C:\\...", "arguments": "", "sha256": "<hex>",
                     "workingDirectory": "", "continueOnError": false } ],
        "source": { "visualCronId": "..." }
    } ]
  }
  Times are LOCAL wall-clock in rules.timeZone (Task Scheduler runs in local time; DST is handled by Windows).
#>
# NOT strict mode: the job list is a data model of OPTIONAL fields (runAs, policy.*, calendar.extraDays, alerts.quietFrom ...)
# read with $x.key. Under strict mode a missing hashtable key THROWS, which rejected real portal edits (2026-11-19).
Set-StrictMode -Off

# Local host paths (a Windows server). In a Linux container there is no ProgramData: the cloud jobs never use these paths, so a
# harmless fallback keeps the module importable there (the watcher imports it for the schedule engine).
$script:Paths = [ordered]@{
    Root    = Join-Path ($env:ProgramData ? $env:ProgramData : '/var/lib') 'ScheduleIT'
}
$script:Paths.Config  = Join-Path $script:Paths.Root 'config'
$script:Paths.Runs    = Join-Path $script:Paths.Root 'runs'
$script:Paths.Logs    = Join-Path $script:Paths.Root 'logs'
$script:Paths.Queue   = Join-Path $script:Paths.Root 'queue'
$script:Paths.Pending = Join-Path $script:Paths.Root 'pending'
$script:Paths.State   = Join-Path $script:Paths.Root 'state'

# task types: file pattern each type must match (the runner starts the matching interpreter)
$script:TaskTypes = [ordered]@{ pwsh = '(?i)\.ps1$'; powershell = '(?i)\.ps1$'; python = '(?i)\.pyw?$'; azcli = '(?i)\.(azcli|txt)$'; cmd = '(?i)\.(cmd|bat)$'; exe = '(?i)\.exe$' }
function Get-SitTaskTypes { $script:TaskTypes }

function Get-SitPaths { [pscustomobject]$script:Paths }

function Get-SitAgentConfig {
    # C:\ProgramData\ScheduleIT\config\agent.json -- admin-writable only. Holds the storage account, host name and the
    # ALLOWED SCRIPT ROOTS: a job list (editable remotely) can only point at scripts under these local roots.
    $f = Join-Path $script:Paths.Config 'agent.json'
    if (-not (Test-Path -LiteralPath $f)) { throw "ScheduleIT agent config not found: $f (run deploy\Install-SitAgent.ps1)" }
    Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
}

function Read-SitJobList([string]$Path) {
    if (-not $Path) { $Path = Join-Path $script:Paths.Config 'jobs.json' }
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
}

function ConvertTo-SitJson($Object) { $Object | ConvertTo-Json -Depth 20 }

# ---- time helpers ---------------------------------------------------------------------------------------------
function ConvertTo-SitMinutes([string]$HHmm) {
    if ($HHmm -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') { throw "time '$HHmm' is not HH:mm" }
    [int]$Matches[1] * 60 + [int]$Matches[2]
}
$script:DayNames = @('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')

# ---- Danish public holidays (helligdage). Store Bededag is abolished from 2024. -------------------------------------
$script:HolidayCache = @{}
function Get-SitEaster([int]$y) {   # Anonymous Gregorian algorithm
    $a = $y % 19; $b = [math]::Floor($y / 100); $c = $y % 100; $d = [math]::Floor($b / 4); $e = $b % 4
    $f = [math]::Floor(($b + 8) / 25); $g = [math]::Floor(($b - $f + 1) / 3); $h = (19 * $a + $b - $d - $g + 15) % 30
    $i = [math]::Floor($c / 4); $k = $c % 4; $l = (32 + 2 * $e + 2 * $i - $h - $k) % 7; $m = [math]::Floor(($a + 11 * $h + 22 * $l) / 451)
    $month = [math]::Floor(($h + $l - 7 * $m + 114) / 31); $day = (($h + $l - 7 * $m + 114) % 31) + 1
    [datetime]::new($y, $month, $day)
}
function Get-SitHolidays([int]$Year) {
    if (-not $script:HolidayCache.Contains($Year)) {
        $e = Get-SitEaster $Year
        $script:HolidayCache[$Year] = [ordered]@{
            "$Year-01-01" = 'Nytårsdag'; ($e.AddDays(-3).ToString('yyyy-MM-dd')) = 'Skærtorsdag'; ($e.AddDays(-2).ToString('yyyy-MM-dd')) = 'Langfredag'
            ($e.ToString('yyyy-MM-dd')) = 'Påskedag'; ($e.AddDays(1).ToString('yyyy-MM-dd')) = '2. påskedag'; ($e.AddDays(39).ToString('yyyy-MM-dd')) = 'Kristi himmelfartsdag'
            ($e.AddDays(49).ToString('yyyy-MM-dd')) = 'Pinsedag'; ($e.AddDays(50).ToString('yyyy-MM-dd')) = '2. pinsedag'
            "$Year-12-25" = 'Juledag'; "$Year-12-26" = '2. juledag'
        }
    }
    $script:HolidayCache[$Year]
}
function Test-SitHoliday([datetime]$Date, [string[]]$ExtraDays = @()) {
    # ExtraDays: 'MM-dd' days the job also treats as off (e.g. 12-24, 12-31, 06-05 Grundlovsdag)
    (Get-SitHolidays $Date.Year).Contains($Date.ToString('yyyy-MM-dd')) -or $Date.ToString('MM-dd') -in $ExtraDays
}
function Test-SitWorkday([datetime]$Date, [hashtable]$Calendar) {
    if ($Date.DayOfWeek -in 'Saturday', 'Sunday') { return $false }
    if (Test-SitCalendarOff $Date $Calendar) { return $false }   # ScheduleIT.Schedule.ps1 (named calendars, phase 5)
    return $true
}

function Test-SitFirstWorkday([datetime]$Date, [hashtable]$Calendar) {
    # First workday of the month: Monday-Friday, and not a Danish public holiday when the job's calendar says 'dk'.
    if (-not (Test-SitWorkday $Date $Calendar)) { return $false }
    for ($d = 1; $d -lt $Date.Day; $d++) { if (Test-SitWorkday ([datetime]::new($Date.Year, $Date.Month, $d)) $Calendar) { return $false } }
    return $true
}
function Test-SitLastWorkday([datetime]$Date, [hashtable]$Calendar) {
    if (-not (Test-SitWorkday $Date $Calendar)) { return $false }
    $last = [datetime]::DaysInMonth($Date.Year, $Date.Month)
    for ($d = $Date.Day + 1; $d -le $last; $d++) { if (Test-SitWorkday ([datetime]::new($Date.Year, $Date.Month, $d)) $Calendar) { return $false } }
    return $true
}

function Test-SitDateMatch([hashtable]$Schedule, [datetime]$Date, [hashtable]$Calendar) {
    # $Calendar (the job's policy.calendar): holidays = 'dk' -> a Danish public holiday (or an extra day) never runs
    if ($Schedule.type -notin 'firstWorkday', 'lastWorkday' -and (Test-SitCalendarOff $Date $Calendar)) { return $false }
    switch ($Schedule.type) {
        'daily'        { return $true }
        'interval'     { return $true }
        'weekly'       { return $script:DayNames[[int]$Date.DayOfWeek] -in $Schedule.days }
        'monthDays'    { return $Date.Day -in @($Schedule.days | ForEach-Object { [int]$_ }) }
        'firstWorkday' { return (Test-SitFirstWorkday $Date $Calendar) }
        'lastWorkday'  { return (Test-SitLastWorkday $Date $Calendar) }
        default        { return $false }
    }
}
# -JobList resolves a named calendar (policy.calendar.name -> rules.calendars; Resolve-SitCalendar, phase 5)
function Get-SitJobCalendar($Job, $JobList) { if ($Job.Contains('policy') -and $Job.policy -and $Job.policy.Contains('calendar')) { Resolve-SitCalendar $Job.policy.calendar $JobList } else { $null } }

function ConvertTo-SitUtc($Value) {
    # ONE way to read a stored time: pwsh's ConvertFrom-Json already turns ISO strings into LOCAL DateTimes, and
    # [datetime]::Parse() of such a value goes through the culture's text and loses the zone (a retry fired an hour
    # early, 2026-11-19). Strings are parsed round-trip; DateTimes are converted by their Kind.
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    return [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Test-SitInMaintenance([hashtable]$JobList, $Job, [datetime]$AtUtc = [datetime]::UtcNow) {
    # rules.maintenance: [{ scope: 'group'|'host'|'all', name, fromUtc, toUtc, reason, by }] -> the window that applies, or $null
    # Repeating windows (weekly / Patch Tuesday) and mode skip|catchup: Get-SitMaintenanceAt (ScheduleIT.Schedule.ps1)
    Get-SitMaintenanceAt -JobList $JobList -Job $Job -AtUtc $AtUtc
}

function Get-SitRunTimesOnDate([hashtable]$Schedule, [datetime]$Date, [hashtable]$Calendar) {
    # All local start times of the schedule on one date (date part only).
    $d = $Date.Date
    if (-not (Test-SitDateMatch $Schedule $d $Calendar)) { return @() }
    if ($Schedule.type -eq 'interval') {
        $from = if ($Schedule.Contains('from') -and $Schedule.from) { ConvertTo-SitMinutes $Schedule.from } else { 0 }
        $to   = if ($Schedule.Contains('to') -and $Schedule.to) { ConvertTo-SitMinutes $Schedule.to } else { 1439 }
        $out = @(); for ($m = $from; $m -le $to; $m += [int]$Schedule.everyMinutes) { $out += $d.AddMinutes($m) }
        return $out
    }
    return @($d.AddMinutes((ConvertTo-SitMinutes $Schedule.at)))
}

function Get-SitNextRuns {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Schedule, [datetime]$From = (Get-Date), [int]$Count = 5, [hashtable]$Calendar)
    if ($Schedule.type -eq 'manual') { return @() }
    $out = New-Object System.Collections.Generic.List[datetime]
    for ($i = 0; $i -lt 800 -and $out.Count -lt $Count; $i++) {
        foreach ($t in (Get-SitRunTimesOnDate $Schedule $From.Date.AddDays($i) $Calendar)) {
            if ($t -gt $From -and $out.Count -lt $Count) { $out.Add($t) }
        }
    }
    return , $out.ToArray()
}

function Format-SitSchedule([hashtable]$S) {
    switch ($S.type) {
        'daily'        { "daily $($S.at)" }
        'weekly'       { "weekly $($S.days -join ',') $($S.at)" }
        'interval'     { "every $($S.everyMinutes) min" + $(if ($S.Contains('from') -and $S.from) { " $($S.from)-$($S.to)" } else { '' }) }
        'monthDays'    { "days $(Format-SitDayList $S.days) $($S.at)" }
        'firstWorkday' { "1st workday $($S.at)" }
        'lastWorkday'  { "last workday $($S.at)" }
        'manual'       { 'manual' }
        default        { "?$($S.type)" }
    }
}
function ConvertTo-SitUtcCron {
    <# A job schedule (Copenhagen wall clock) -> the UTC cron for a Container Apps job, for the UTC offset in force at
       -AtUtc (default now). caj-sit-updater re-applies it every minute, so a summer/winter time switch corrects itself.
       daily / weekly (a weekday moves with the time when the shift crosses midnight) / interval. #>
    param([Parameter(Mandatory)]$Schedule, [datetime]$AtUtc = [datetime]::UtcNow, [string]$TimeZone = 'Europe/Copenhagen')
    $tz = try { [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone) } catch { [TimeZoneInfo]::FindSystemTimeZoneById('Romance Standard Time') }
    $off = [int]$tz.GetUtcOffset([datetime]::SpecifyKind($AtUtc, 'Utc')).TotalMinutes
    switch ($Schedule.type) {
        'interval' { return "*/$([int]$Schedule.everyMinutes) * * * *" }
        { $_ -in 'daily', 'weekly', 'monthDays', 'firstWorkday', 'lastWorkday' } {
            # monthDays / firstWorkday / lastWorkday: a DAILY cron at the local time; the cloud runner's date gate
            # (Test-SitDateMatch, holidays included) decides on the Copenhagen date - a day shift across midnight or a
            # month end cannot be written in UTC cron (the same model as a server's firstWorkday task)
            $m = (ConvertTo-SitMinutes $Schedule.at) - $off; $shift = 0
            if ($m -lt 0) { $m += 1440; $shift = -1 } elseif ($m -ge 1440) { $m -= 1440; $shift = 1 }
            $dow = '*'
            if ($Schedule.type -eq 'weekly') {
                $dow = (@($Schedule.days | ForEach-Object { ([array]::IndexOf($script:DayNames, [string]$_) + $shift + 7) % 7 }) | Sort-Object -Unique) -join ','
            }
            return "$($m % 60) $([math]::Floor($m / 60)) * * $dow"
        }
        default { throw "cloud schedule type '$($Schedule.type)' is not supported (daily, weekly, interval, monthDays, firstWorkday, lastWorkday)" }
    }
}

function Format-SitDayList($Days) {
    $d = @($Days | ForEach-Object { [int]$_ } | Sort-Object -Unique); $parts = @(); $i = 0
    while ($i -lt $d.Count) { $j = $i; while ($j + 1 -lt $d.Count -and $d[$j + 1] -eq $d[$j] + 1) { $j++ }
        $parts += $(if ($j -gt $i + 1) { "$($d[$i])-$($d[$j])" } elseif ($j -eq $i + 1) { "$($d[$i]),$($d[$j])" } else { "$($d[$i])" }); $i = $j + 1 }
    $parts -join ','
}

# ---- validation -----------------------------------------------------------------------------------------------
function Get-SitDatesOfSchedule([hashtable]$S, [datetime]$Start, [int]$Days) {
    $set = [System.Collections.Generic.HashSet[datetime]]::new()
    for ($i = 0; $i -lt $Days; $i++) { $d = $Start.AddDays($i); if (Test-SitDateMatch $S $d) { [void]$set.Add($d) } }
    return , $set
}

function Test-SitJobList {
    <# Returns a list of problems (strings). Empty = valid. Checks structure, the blackout window and one-job-per-slot. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$JobList)
    $p = New-Object System.Collections.Generic.List[string]
    if ($JobList.schemaVersion -ne 1) { $p.Add("schemaVersion must be 1") }
    $rules = $JobList.rules
    $ids = @{}
    foreach ($j in $JobList.jobs) {
        $id = $j.id
        if ($id -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { $p.Add("job id '$id' must match ^[a-z0-9][a-z0-9-]{1,62}$"); continue }
        if ($ids.Contains($id)) { $p.Add("duplicate job id '$id'") }; $ids[$id] = $true
        foreach ($f in 'name', 'group', 'runner', 'schedule', 'tasks') { if (-not $j.Contains($f) -or $null -eq $j[$f]) { $p.Add("$($id): missing '$f'") } }
        if ($p.Count -and $p[-1] -like "$($id): missing*") { continue }
        if ($j.runner -notin 'local', 'cloud') { $p.Add("$($id): runner must be local|cloud") }
        if ($j.runner -eq 'local') {
            # the server it runs on (a move sets it; every agent reconciles only its own jobs)
            if ("$($j['host'])" -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}$') { $p.Add("$($id): local job needs host (the server's computer name)") }
            if (-not $j.runAs) { $p.Add("$($id): local job needs runAs") }
            elseif ($j.runAs -ne 'SYSTEM' -and $j.runAs -notmatch '^[A-Za-z0-9.-]+\\[A-Za-z0-9._-]+\$$') { $p.Add("$($id): runAs must be SYSTEM or DOMAIN\gMSA$") }
            if (-not $j.tasks -or @($j.tasks).Count -eq 0) { $p.Add("$($id): no tasks") }
            foreach ($t in @($j.tasks)) {
                if ($t.type -eq 'package') {   # an approved script package (part 2e): no path, no pin - the approval and its hash are the pin
                    if ([string]$t.package -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$') { $p.Add("$($id)/$($t.name): a package task names its package id") }
                    if ($t.version -and [string]$t.version -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { $p.Add("$($id)/$($t.name): package version must be major.minor.patch (or empty = the newest approved)") }
                    continue
                }
                if ($t.type -notin $script:TaskTypes.Keys) { $p.Add("$($id)/$($t.name): task type must be one of $($script:TaskTypes.Keys -join '|')") }
                elseif ([string]$t.path -notmatch $script:TaskTypes[$t.type]) { $p.Add("$($id)/$($t.name): a $($t.type) task needs a file matching $($script:TaskTypes[$t.type])") }
                if (-not [IO.Path]::IsPathRooted([string]$t.path)) { $p.Add("$($id)/$($t.name): path must be absolute") }
                if ([string]$t.sha256 -notmatch '^[0-9A-Fa-f]{64}$') { $p.Add("$($id)/$($t.name): sha256 missing/invalid") }
            }
        }
        # ---- ADMIN-UX-1 phase 3: a job on the SHARED Azure runner has cloud.profile and no containerJob (ScheduleIT.Cloud.ps1)
        if (Test-SitSharedRunnerJob $j) { foreach ($x in (Test-SitSharedRunnerShape $j)) { $p.Add($x) } }
        elseif ($j.runner -eq 'cloud' -and -not $j.containerJob) { $p.Add("$($id): cloud job needs containerJob") }
        $s = $j.schedule
        try {
            switch ($s.type) {
                'daily'        { $null = ConvertTo-SitMinutes $s.at }
                'weekly'       { $null = ConvertTo-SitMinutes $s.at; foreach ($d in $s.days) { if ($d -notin $script:DayNames) { throw "bad weekday '$d'" } } }
                'interval'     { if ([int]$s.everyMinutes -lt 1 -or [int]$s.everyMinutes -gt 1440) { throw 'everyMinutes 1..1440' }
                                 if (($s.Contains('from') -and $s.from) -or ($s.Contains('to') -and $s.to)) { if (-not ($s.from -and $s.to)) { throw 'an interval window needs both from and to (HH:mm)' }; if ((ConvertTo-SitMinutes $s.from) -ge (ConvertTo-SitMinutes $s.to)) { throw "the interval window $($s.from)-$($s.to) must start before it ends on the same day: a window across midnight is not supported - use two jobs (for example $($s.from)-23:59 and 00:00-$($s.to)) or no window" } } }
                'monthDays'    { $null = ConvertTo-SitMinutes $s.at; foreach ($d in $s.days) { if ([int]$d -lt 1 -or [int]$d -gt 31) { throw "bad day '$d'" } } }
                'firstWorkday' { $null = ConvertTo-SitMinutes $s.at }
                'lastWorkday'  { $null = ConvertTo-SitMinutes $s.at }
                'manual'       { }
                default        { throw "unknown schedule type '$($s.type)'" }
            }
        } catch { $p.Add("$($id): schedule: $($_.Exception.Message)") }
        if ([int]($j.timeoutMinutes ?? 0) -lt 1) { $p.Add("$($id): timeoutMinutes must be >= 1") }
        foreach ($x in (Test-SitJobPolicy $j @($JobList.jobs | ForEach-Object { $_.id }))) { $p.Add($x) }
    }
    # phase 5 (ScheduleIT.Schedule.ps1): named calendars, repeating windows, recipients per group, wait-for cycles
    foreach ($x in (Test-SitScheduleRules $JobList)) { $p.Add($x) }
    if ($p.Count) { return , $p.ToArray() }

    # Blackout window and one-job-per-slot, only for enabled point-in-time jobs in the governed groups.
    $slot = [int]($rules.slotMinutes ?? 15)
    $gov = @($JobList.jobs | Where-Object { $_.enabled -and $_.schedule.type -notin 'manual', 'interval' -and $_.group -in @($rules.slotGroups) })
    foreach ($j in $gov) {
        $m = ConvertTo-SitMinutes $j.schedule.at
        foreach ($b in @($rules.blackout)) {
            if ($j.group -notin @($b.groups)) { continue }
            if ($m -ge (ConvertTo-SitMinutes $b.from) -and $m -lt (ConvertTo-SitMinutes $b.to)) { $p.Add("$($j.id): $($j.schedule.at) is inside the blackout window $($b.from)-$($b.to)") }
        }
    }
    $start = (Get-Date).Date; $horizon = 400
    for ($a = 0; $a -lt $gov.Count; $a++) {
        for ($b = $a + 1; $b -lt $gov.Count; $b++) {
            $ja = $gov[$a]; $jb = $gov[$b]
            $pair = @($ja.id, $jb.id) | Sort-Object
            if (@($rules.slotExceptions) | Where-Object { $_ -and ((@($_.jobs) | Sort-Object) -join '|') -eq ($pair -join '|') }) { continue }
            if ([math]::Floor((ConvertTo-SitMinutes $ja.schedule.at) / $slot) -ne [math]::Floor((ConvertTo-SitMinutes $jb.schedule.at) / $slot)) { continue }
            $da = Get-SitDatesOfSchedule $ja.schedule $start $horizon; $db = Get-SitDatesOfSchedule $jb.schedule $start $horizon
            $da.IntersectWith($db)
            if ($da.Count) { $p.Add("$($ja.id) and $($jb.id) share the $slot-minute slot of $($ja.schedule.at)/$($jb.schedule.at) on the same date (e.g. $(@($da)[0].ToString('yyyy-MM-dd')))") }
        }
    }
    return , $p.ToArray()
}

function Test-SitScheduleChange {
    <# Owner rule (2026-11-16): a job in a 'laterOnlyGroups' group may only move LATER on the SAME date(s). #>
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][hashtable]$NewSchedule, [Parameter(Mandatory)][hashtable]$Rules)
    if ($Job.group -notin @($Rules.laterOnlyGroups)) { return $null }
    $old = $Job.schedule
    if ($old.type -ne $NewSchedule.type) { return "group '$($Job.group)' may only move later on the same date: the schedule type cannot change ($($old.type) -> $($NewSchedule.type))" }
    if ($old.type -in 'monthDays', 'weekly') {
        if ((@($old.days) -join ',') -ne (@($NewSchedule.days) -join ',')) { return "group '$($Job.group)' may only move later on the same date: the days cannot change" }
    }
    if ($old.Contains('at') -and (ConvertTo-SitMinutes $NewSchedule.at) -lt (ConvertTo-SitMinutes $old.at)) {
        return "group '$($Job.group)' may only move LATER on the same date ($($old.at) -> $($NewSchedule.at) is earlier)"
    }
    return $null
}

# ---- files / hashing ------------------------------------------------------------------------------------------
function Get-SitFileHash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant() }

function Get-SitScriptDependency {
    <# The local PowerShell files a script loads (dot-source, Import-Module, & of a file), found by parsing it, and
       recursively what THOSE load. A path counts when it is a .ps1/.psm1/.psd1 string in the script that resolves (after
       replacing $PSScriptRoot, or relative to the script's folder) to an existing file. Pinning these closes the gap
       "only the wrapper is pinned, the shared helper it dot-sources is not" (owner 2026-11-19: "fix all"). #>
    param([Parameter(Mandatory)][string]$Path)
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $root = [IO.Path]::GetFullPath($Path); $null = $seen.Add($root)
    $queue = [System.Collections.Generic.Queue[string]]::new(); $queue.Enqueue($root)
    $out = [System.Collections.Generic.List[string]]::new()
    while ($queue.Count) {
        $f = $queue.Dequeue(); $dir = Split-Path -Parent $f
        if ($f -notmatch '\.ps(m|d)?1$') { continue }
        $tok = $null; $err = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tok, [ref]$err)
        $strs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true)
        foreach ($s in $strs) {
            $v = if ($s -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { $s.Value } else { $s.Value }
            if ($v -notmatch '\.ps(m|d)?1$' -or $v -match '[\r\n*?]') { continue }
            $v = $v -replace '(?i)\$\{?PSScriptRoot\}?', $dir
            if ($v -match '\$') { continue }   # other variables: not resolvable statically
            $cand = if ([IO.Path]::IsPathRooted($v)) { $v } else { Join-Path $dir $v }
            try { $cand = [IO.Path]::GetFullPath($cand) } catch { continue }
            if (-not (Test-Path -LiteralPath $cand -PathType Leaf)) { continue }
            # a DATA .psd1 (settings, read with Import-PowerShellDataFile) cannot run code and is edited often - not pinned;
            # a MODULE manifest can load code (RootModule / NestedModules / ScriptsToProcess ...) - pinned, and what it names
            if ($cand -match '\.psd1$' -and -not (Select-String -LiteralPath $cand -Pattern '(^|[{;])\s*(RootModule|ModuleToProcess|NestedModules|ScriptsToProcess|RequiredAssemblies|TypesToProcess|FormatsToProcess)\s*=' -Quiet)) { continue }
            if ($seen.Add($cand)) { $out.Add($cand); $queue.Enqueue($cand) }
        }
        # a FOLDER of scripts loaded through Get-ChildItem (e.g. a module dot-sourcing Public\*.ps1; found 2026-11-30 when
        # Billing's Public\*.ps1 changed without a rehash): pinned as ONE entry '<dir>\*.ps1' whose hash covers every file's
        # name + hash, so an added, removed or changed file refuses the job; each file found is also scanned for its own loads
        foreach ($fp in (Get-SitFolderLoad -Ast $ast -Dir $dir)) {
            if ($seen.Add($fp)) {
                $out.Add($fp)
                foreach ($ff in (Get-SitFolderPinFile $fp)) { if ($seen.Add($ff.FullName)) { $queue.Enqueue($ff.FullName) } }
            }
        }
    }
    , ($out | Sort-Object)
}

function Get-SitFolderLoad {
    # Get-ChildItem calls whose folder resolves statically (a string, or Join-Path $PSScriptRoot '<name>') and whose filter
    # is PowerShell code (*.ps1 / *.psm1) -> '<full dir>\*.ps1' (or '<dir>\**\*.ps1' with -Recurse)
    param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$Dir)
    $lang = [System.Management.Automation.Language.StaticParameterBinder]
    $cmds = $Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and "$($n.GetCommandName())" -in 'Get-ChildItem', 'gci', 'dir', 'ls' }, $true)
    foreach ($c in $cmds) {
        $b = $lang::BindCommand($c, $true).BoundParameters
        $pa = if ($b['Path']) { $b['Path'].Value } elseif ($b['LiteralPath']) { $b['LiteralPath'].Value } else { $null }
        if (-not $pa) { continue }
        $p = Resolve-SitPathAst -Node $pa -Dir $Dir
        if (-not $p) { continue }
        $filter = if ($b['Filter']) { Resolve-SitPathAst -Node $b['Filter'].Value -Dir $Dir -Raw } elseif ($b['Include']) { Resolve-SitPathAst -Node $b['Include'].Value -Dir $Dir -Raw } else { $null }
        if ((Split-Path -Leaf $p) -eq '*') { $p = Split-Path -Parent $p }   # 'X\*' -Include *.ps1
        elseif (-not $filter -and (Split-Path -Leaf $p) -match '\*') { $filter = Split-Path -Leaf $p; $p = Split-Path -Parent $p }
        if ("$filter" -notmatch '^\*\.ps(m)?1$') { continue }
        try { $p = [IO.Path]::GetFullPath($p) } catch { continue }
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { continue }
        $rec = $b['Recurse'] -and "$($b['Recurse'].Value)" -notmatch '^\$?false$'   # -Recurse:$false is not recursive
        if ($rec) { [IO.Path]::Combine($p, '**', $filter) } else { [IO.Path]::Combine($p, $filter) }
    }
}

function Resolve-SitPathAst {
    # a path argument -> its text when it is static: 'x', "$PSScriptRoot\x", (Join-Path $PSScriptRoot 'x'); else $null
    param([Parameter(Mandatory)]$Node, [Parameter(Mandatory)][string]$Dir, [switch]$Raw)
    $n = $Node
    while ($n -is [System.Management.Automation.Language.ParenExpressionAst]) { $n = $n.Pipeline.PipelineElements[0] }
    if ($n -is [System.Management.Automation.Language.CommandExpressionAst]) { $n = $n.Expression }
    $txt = $null
    if ($n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { $txt = $n.Value }
    elseif ($n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq 'PSScriptRoot') { $txt = '$PSScriptRoot' }
    elseif ($n -is [System.Management.Automation.Language.CommandAst] -and "$($n.GetCommandName())" -eq 'Join-Path') {
        $jb = [System.Management.Automation.Language.StaticParameterBinder]::BindCommand($n, $true).BoundParameters
        if (-not $jb['Path'] -or -not $jb['ChildPath']) { return $null }
        $a = Resolve-SitPathAst -Node $jb['Path'].Value -Dir $Dir; $c = Resolve-SitPathAst -Node $jb['ChildPath'].Value -Dir $Dir -Raw
        if (-not $a -or -not $c) { return $null }
        return (Join-Path $a $c)
    }
    if ($null -eq $txt) { return $null }
    if ($Raw) { return $(if ($txt -match '\$') { $null } else { $txt }) }
    $txt = $txt -replace '(?i)\$\{?PSScriptRoot\}?', $Dir
    if ($txt -match '\$') { return $null }
    if ([IO.Path]::IsPathRooted($txt)) { $txt } else { Join-Path $Dir $txt }
}

function Get-SitFolderPinFile([Parameter(Mandatory)][string]$Pin) {
    # the files a folder pin '<dir>\*.ps1' / '<dir>\**\*.ps1' covers, in a stable order
    $rec = $Pin -match '[\\/]\*\*[\\/]'
    $dir = ($Pin -split '[\\/]\*\*[\\/]|[\\/]\*\.')[0]
    $filter = Split-Path -Leaf $Pin
    # ORDINAL order: the CLI (a person's culture) and the agent (a service account) must hash the same order (review low)
    $all = @(Get-ChildItem -LiteralPath $dir -Filter $filter -File -Recurse:$rec -ErrorAction SilentlyContinue)
    $keys = [string[]]@($all | ForEach-Object FullName); $arr = [object[]]$all
    if ($all.Count -gt 1) { [Array]::Sort($keys, $arr, [StringComparer]::Ordinal) }
    @($arr)
}

function Get-SitPinHash([Parameter(Mandatory)][string]$Path) {
    # a file's SHA-256; for a folder pin the SHA-256 of "<relative name>|<file SHA-256>" over every file it covers
    if ($Path -notmatch '\*') { return (Get-SitFileHash $Path) }
    $dir = ($Path -split '[\\/]\*\*[\\/]|[\\/]\*\.')[0]
    $lines = foreach ($f in (Get-SitFolderPinFile $Path)) { "$([IO.Path]::GetRelativePath($dir, $f.FullName).ToLowerInvariant())|$(Get-SitFileHash $f.FullName)" }
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((@($lines) -join "`n")))).ToUpperInvariant()
}

function Test-SitKeyVaultRefusal([AllowEmptyString()][string]$Message) {
    # $true only when KEY VAULT itself refused the secret (HTTP 401 / 403 / 404 from <vault>.vault.azure.net): that is the
    # customer's configuration (sit-run-0007). A token failure of the server's own identity (an Arc endpoint 404, IMDS 403),
    # a network error or a 5xx stays a plain failure, sit-run-0001 (reviews 2026-11-30, low).
    if ($Message -match '^Get-SitAccessToken:') { return $false }
    $Message -match '\.vault\.azure\.net/\S*\s+->\s+HTTP (401|403|404)\b'
}

function Set-SitTaskPin {
    # (re)pins a task: the script's SHA-256 plus every file it loads (dependencies). Returns what changed ('' = nothing).
    param([Parameter(Mandatory)]$Task)
    if ($Task.type -eq 'package') { return '' }   # a package's pin is its approval + hash (sit.vPackagesApproved)
    $d = @()
    $h = Get-SitFileHash $Task.path
    if ($h -ne [string]$Task.sha256) { $d += 'script'; $Task.sha256 = $h }
    $new = @(if ($Task.type -in 'pwsh', 'powershell') { foreach ($p in (Get-SitScriptDependency $Task.path)) { [ordered]@{ path = $p; sha256 = (Get-SitPinHash $p) } } })
    $old = @(if ($Task.Contains('dependencies')) { $Task.dependencies })
    $sig = { param($a) (@($a | ForEach-Object { "$($_.path)|$($_.sha256)" }) | Sort-Object) -join ';' }
    if ((& $sig $new) -ne (& $sig $old)) {
        $d += "dependencies ($(@($new | ForEach-Object { Split-Path -Leaf $_.path }) -join ', '))"
        if ($new.Count) { $Task.dependencies = $new } elseif ($Task.Contains('dependencies')) { $Task.Remove('dependencies') }
    }
    $d -join ' + '
}

function Test-SitTaskPin {
    # the runner's gate: $null when the script AND every pinned dependency match, else the reason to refuse
    param([Parameter(Mandatory)]$Task, [string[]]$AllowedRoots, [string]$JobId)
    $fix = "re-approve with: scheduleit job rehash -Name $JobId"
    $a = Get-SitFileHash $Task.path
    if ($a -ne ([string]$Task.sha256).ToUpperInvariant()) { return "SHA-256 mismatch for $($Task.path): expected $($Task.sha256), found $a ($fix)" }
    $deps = @(if ($Task -is [System.Collections.IDictionary]) { if ($Task.Contains('dependencies')) { $Task['dependencies'] } } elseif ($Task.PSObject.Properties['dependencies']) { $Task.dependencies })
    foreach ($dp in $deps) {
        # ScheduleIT's own install folder (admin-only, e.g. ScheduleIT.Common) is trusted next to the allowed roots. Its files
        # come from the SHA-256-checked agent package, so their per-job hash is NOT checked: an agent release must never
        # refuse the jobs that import it (2026-11-19: AD delta sync refused after each release that touched the module).
        $own = Split-Path $PSScriptRoot -Parent
        if (Test-SitAllowedPath $dp.path @($own)) {
            $okOwn = if ("$($dp.path)" -match '\*') { Test-Path -LiteralPath (("$($dp.path)" -split '[\\/]\*\*[\\/]|[\\/]\*\.')[0]) -PathType Container } else { Test-Path -LiteralPath $dp.path -PathType Leaf }
            if (-not $okOwn) { return "dependency not found: $($dp.path)" }; continue
        }
        if ($AllowedRoots -and -not (Test-SitAllowedPath $dp.path @($AllowedRoots))) { return "dependency '$($dp.path)' is outside the allowed roots" }
        $folder = "$($dp.path)" -match '\*'
        if ($folder) {
            if (-not (Test-Path -LiteralPath (("$($dp.path)" -split '[\\/]\*\*[\\/]|[\\/]\*\.')[0]) -PathType Container)) { return "dependency folder not found: $($dp.path) ($fix)" }
        } elseif (-not (Test-Path -LiteralPath $dp.path -PathType Leaf)) { return "dependency not found: $($dp.path) ($fix)" }
        $x = Get-SitPinHash $dp.path
        if ($x -ne ([string]$dp.sha256).ToUpperInvariant()) {
            if ($folder) { return "SHA-256 mismatch for dependency folder $($dp.path): a file in it was added, removed or changed ($fix)" }
            return "SHA-256 mismatch for dependency $($dp.path): expected $($dp.sha256), found $x ($fix)"
        }
    }
    $null
}

function Test-SitAllowedPath([string]$Path, [string[]]$AllowedRoots) {
    $full = [IO.Path]::GetFullPath($Path)
    foreach ($r in $AllowedRoots) {
        $root = [IO.Path]::GetFullPath($r).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar   # OS-neutral (tests run on Linux)
        if ($full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function New-SitRunId([string]$JobId) {
    '{0}-{1}-{2}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'), $JobId, ([guid]::NewGuid().ToString('N').Substring(0, 4))
}

function Test-SitJobPolicy {
    <# Problems (strings) in a job's optional policy / triggers. Limits are deliberate: a job list edited from the
       internet-facing portal can never smuggle a command line, an unbounded retry storm or a secret value. #>
    param([Parameter(Mandatory)]$Job, [string[]]$AllIds = @())
    $p = [System.Collections.Generic.List[string]]::new(); $id = $Job.id
    if ($Job.Contains('triggers') -and $Job.triggers) {
        foreach ($t in @($Job.triggers)) { if ("$($t.principalId)" -notmatch '^[0-9a-fA-F-]{36}$') { $p.Add("$($id): trigger principalId must be an object id (GUID)") } }
    }
    if (-not ($Job.Contains('policy') -and $Job.policy)) { return , $p.ToArray() }
    $pol = $Job.policy
    foreach ($k in $pol.Keys) { if ($k -notin 'retry', 'chain', 'calendar', 'params', 'alerts', 'secrets', 'after', 'sla') { $p.Add("$($id): unknown policy '$k'") } }
    foreach ($x in (Test-SitSchedulePolicy $Job $AllIds)) { $p.Add($x) }   # after / sla / calendar.name (phase 5)
    if ($pol.Contains('retry') -and $pol.retry) {
        if ([int]$pol.retry['count'] -lt 0 -or [int]$pol.retry['count'] -gt 10) { $p.Add("$($id): retry count 0..10") }
        if ([int]$pol.retry.delayMinutes -lt 1 -or [int]$pol.retry.delayMinutes -gt 240) { $p.Add("$($id): retry delay 1..240 minutes") }
    }
    if ($pol.Contains('chain') -and $pol.chain) {
        foreach ($k in $pol.chain.Keys) {
            if ($k -notin 'onSuccess', 'onFailure', 'onFinish') { $p.Add("$($id): chain '$k' must be onSuccess|onFailure|onFinish"); continue }
            foreach ($n in @($pol.chain[$k])) { if ($n -eq $id) { $p.Add("$($id): a job cannot chain to itself") } elseif ($AllIds -and $n -notin $AllIds) { $p.Add("$($id): chain to unknown job '$n'") } }
        }
    }
    if ($pol.Contains('calendar') -and $pol.calendar) {
        if ((-not $pol.calendar['name'] -or $pol.calendar['holidays']) -and $pol.calendar.holidays -notin 'dk', 'none') { $p.Add("$($id): calendar holidays must be dk|none") }   # a named calendar brings its own
        foreach ($d in @($pol.calendar.extraDays)) { if ($d -and "$d" -notmatch '^(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$') { $p.Add("$($id): extra day '$d' must be MM-dd") } }
    }
    if ($pol.Contains('params') -and $pol.params) {
        foreach ($pp in @($pol.params)) {
            if ("$($pp.name)" -notmatch '^[A-Za-z][A-Za-z0-9_]{0,31}$') { $p.Add("$($id): parameter name '$($pp.name)' (letters, digits, _)") }
            if (-not $pp['values'] -and -not $pp['pattern']) {   # ['values']: $h.values is the Values PROPERTY when the key is missing
                $p.Add("$($id): parameter '$($pp.name)' needs allowed values or a pattern") }
            if ($pp.pattern) { try { $null = [regex]::new("^(?:$($pp.pattern))$") } catch { $p.Add("$($id): parameter '$($pp.name)' pattern is not a valid regex") } }
            foreach ($v in @($pp['values'])) { if ("$v" -match '[\r\n\x00`"]') { $p.Add("$($id): parameter '$($pp.name)' value has control characters / quotes") } }
        }
    }
    if ($pol.Contains('alerts') -and $pol.alerts) {
        foreach ($m in @($pol.alerts.to)) { if ($m -and "$m" -notmatch '^[^@\s]+@[^@\s]+\.[a-z]{2,}$') { $p.Add("$($id): alert recipient '$m' is not a mail address") } }
        foreach ($k in 'quietFrom', 'quietTo') { if ($pol.alerts.Contains($k) -and $pol.alerts[$k]) { try { $null = ConvertTo-SitMinutes $pol.alerts[$k] } catch { $p.Add("$($id): $k must be HH:mm") } } }
        if ($pol.alerts.Contains('durationFactor') -and $pol.alerts.durationFactor -and [double]$pol.alerts.durationFactor -lt 1.5) { $p.Add("$($id): durationFactor >= 1.5") }
        # ALERT-QUIET-1 (1.2.29): how many failed runs / missed starts in a row before the alert mails, a whole number 1-5
        if ($pol.alerts.Contains('failAfter') -and $null -ne $pol.alerts.failAfter -and "$($pol.alerts.failAfter)" -ne '' -and "$($pol.alerts.failAfter)" -notmatch '^[1-5]$') { $p.Add("$($id): failAfter must be a whole number 1-5") }
    }
    if ($pol.Contains('secrets') -and $pol.secrets) {
        foreach ($s in @($pol.secrets)) {
            if ("$($s.vault)" -notmatch '^[a-zA-Z][a-zA-Z0-9-]{2,23}$') { $p.Add("$($id): secret vault '$($s.vault)' is not a Key Vault name") }
            if ("$($s.name)" -notmatch '^[a-zA-Z0-9-]{1,127}$') { $p.Add("$($id): secret name '$($s.name)' is not a Key Vault secret name") }
            if ("$($s.env)" -cnotmatch '^[A-Z_][A-Z0-9_]{0,63}$') {   # -c: case matters
                $p.Add("$($id): secret env '$($s.env)' must be an UPPER_CASE variable name") }
            if ($s.Contains('value')) { $p.Add("$($id): a secret VALUE never goes in the job list - name the Key Vault secret instead") }
        }
    }
    return , $p.ToArray()
}

function Invoke-SitListEdit {
    <#
      Applies ONE structured edit (from the web / the admin script, via the agent) to the job list IN PLACE.
      Returns a one-line description; THROWS with a reason a person can read when the edit is not allowed.
      Script paths must be under -AllowedRoots and exist on this host; their SHA-256 is pinned here (only the host can).
      The caller validates the whole list afterwards (Test-SitJobList) and saves + audits.
      -HostRunAs = THIS server's run-as list (state\runas.json, ScheduleIT.Hosts.ps1): 'add' and 'move' accept a gMSA only
      when it is Verified there (SYSTEM always); the runas-* ops change that list (never the job list). -AgentConfig = this
      server's agent.json (a moved package job needs the server's package opt-in).
    #>
    param([Parameter(Mandatory)][hashtable]$List, [Parameter(Mandatory)][hashtable]$Edit, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$JobIds,
          [Parameter(Mandatory)][string[]]$AllowedRoots, [string]$HostName = $env:COMPUTERNAME, [AllowNull()][hashtable]$HostRunAs, $AgentConfig,
          [AllowNull()][hashtable]$AgentVersions)   # review 1.2.16 H1: host -> agent version (tests); left out = from the store
    $byId = @{}; foreach ($j in $List.jobs) { $byId[$j.id] = $j }
    function Need([string]$id) { if (-not $byId.Contains($id)) { throw "job '$id' does not exist" }; $byId[$id] }
    function Resolve-EditScript([string]$p, [string]$type = 'pwsh') {
        if (-not $p) { throw 'script path missing' }
        if (-not (Test-SitAllowedPath $p $AllowedRoots)) { throw "script '$p' is outside the allowed roots ($($AllowedRoots -join '; '))" }
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "script '$p' does not exist on $HostName" }
        if (-not $script:TaskTypes.Contains($type)) { throw "task type '$type' is not one of $($script:TaskTypes.Keys -join ', ')" }
        if ($p -notmatch $script:TaskTypes[$type]) { throw "a $type task needs a file matching $($script:TaskTypes[$type])" }
        return @{ path = (Get-Item -LiteralPath $p).FullName; sha256 = (Get-SitFileHash $p) }
    }
    # a gMSA only when THIS server verified it (ADMIN-UX-1 phase 2; replaces "any runAs another job already uses")
    function Assert-RunAs([string]$ra) { $why = Test-SitRunAsVerified -Registry $HostRunAs -Account $ra -HostName $HostName; if ($why) { throw $why } }
    function Find-EditTask($j, [string]$tn) {
        $hit = @(@($j.tasks) | Where-Object { $_.name -eq $tn })
        if (-not $hit) { throw "$($j.id) has no task '$tn'" }
        if ($hit.Count -gt 1) { throw "$($j.id) has $($hit.Count) tasks named '$tn' - rename one first (scheduleit task set)" }
        $hit[0]
    }
    # review 1.2.16 H1, the second line of defence after the portal: wait-for, finish by, a named calendar, a repeating
    # window, catch-up and set-rules only while every server seen in the last 7 days runs an agent that knows them
    # (-AgentVersions given = those; left out = read from the store, none without the SQL store)
    if (Test-SitScheduleDepthEdit -Edit $Edit) {
        $av = if ($PSBoundParameters.ContainsKey('AgentVersions')) { $AgentVersions } else { Get-SitRecentAgentVersions }
        Assert-SitAgentsForEdit -Edit $Edit -AgentVersions $av
    }
    switch ($Edit.op) {
        { $_ -in 'enable', 'disable' } {
            $on = $Edit.op -eq 'enable'
            foreach ($id in $JobIds) { $j = Need $id; if ($on -and -not $j.enabled) { $j.enabledSinceUtc = [datetime]::UtcNow.ToString('o') }; $j.enabled = $on }
            return "$($Edit.op) $($JobIds -join ',')"
        }
        'set-schedule' {
            $s = $Edit.schedule; if (-not $s -or -not $s.type) { throw 'schedule missing' }
            foreach ($id in $JobIds) {
                $j = Need $id
                $why = Test-SitScheduleChange -Job $j -NewSchedule $s -Rules $List.rules
                if ($why) { throw "$($id): $why (only the owner can override this, with the CLI -OwnerApproved)" }
                $j.schedule = $s
            }
            return "set-schedule $($JobIds -join ',') -> $(Format-SitSchedule $s)"
        }
        'clone' {
            $src = Need $JobIds[0]; $new = [string]$Edit.newId
            if ($new -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw "new id '$new' is not valid (a-z, 0-9, -)" }
            if ($byId.Contains($new)) { throw "job '$new' already exists" }
            $c = $src | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
            $c.id = $new; $c.name = if ($Edit.newName) { [string]$Edit.newName } else { "$($src.name) (copy)" }; $c.enabled = $false
            $c.Remove('enabledSinceUtc'); $c.source = @{ clonedFrom = $src.id }
            $c.Remove('triggers')   # the remote trigger is gone (1.2.31): a list saved before is never copied to a new job
            $List.jobs = @($List.jobs) + $c
            return "clone $($src.id) -> $new (deactivated)"
        }
        'remove' {
            foreach ($id in $JobIds) { $null = Need $id }
            $List.jobs = @($List.jobs | Where-Object { $_.id -notin $JobIds })
            return "remove $($JobIds -join ',') (history kept)"
        }
        'rehash' {
            $d = @()
            foreach ($id in $JobIds) { $j = Need $id; foreach ($t in @($j.tasks)) { $c = Set-SitTaskPin $t; if ($c) { $d += "$id/$($t.name): $c" } } }
            if (-not $d) { throw 'nothing to re-approve: every script still matches its pinned hash' }
            return "rehash $($d -join ', ')"
        }
        'task-set' {
            $j = Need $JobIds[0]; $tn = if ($Edit.taskName) { [string]$Edit.taskName } else { 'main' }
            $t = @($j.tasks) | Where-Object { $_.name -eq $tn } | Select-Object -First 1
            if (-not $t) { throw "$($j.id) has no task '$tn'" }
            $d = @()
            if ($Edit.Contains('arguments')) { $d += "arguments -> '$($Edit.arguments)'"; $t.arguments = [string]$Edit.arguments }
            if ($Edit.Contains('type') -and $Edit.type) { $t.type = [string]$Edit.type; $d += "type -> $($t.type)" }
            if ($Edit.script) { $s = Resolve-EditScript $Edit.script $t.type; $t.path = $s.path; $t.sha256 = $s.sha256; $null = Set-SitTaskPin $t; $d += "script -> $($s.path)" }
            if ($Edit.Contains('continueOnError')) { $t.continueOnError = [bool]$Edit.continueOnError; $d += "continueOnError -> $($t.continueOnError)" }
            if (-not $d) { throw 'nothing to change' }
            return "task-set $($j.id)/$tn : $($d -join '; ')"
        }
        'task-add' {
            $j = Need $JobIds[0]; $ty = if ($Edit.type) { [string]$Edit.type } else { 'pwsh' }
            $tn = if ($Edit.taskName) { [string]$Edit.taskName } else { "task$(@($j.tasks).Count + 1)" }
            if (@($j.tasks) | Where-Object { $_.name -eq $tn }) { throw "$($j.id) already has a task '$tn'" }
            if ($ty -eq 'package') { $nt = New-SitPackageTask $tn $Edit; $j.tasks = @($j.tasks) + @($nt); return "task-add $($j.id) += $tn (package $($nt.package))" }
            $s = Resolve-EditScript $Edit.script $ty
            $nt = @{ name = $tn; type = $ty; path = $s.path; arguments = [string]$Edit.arguments; sha256 = $s.sha256; continueOnError = [bool]$Edit.continueOnError }; $null = Set-SitTaskPin $nt
            $j.tasks = @($j.tasks) + @($nt)
            return "task-add $($j.id) += $tn ($($s.path))"
        }
        'set-props' {
            $j = Need $JobIds[0]; $d = @()
            foreach ($k in 'name', 'group', 'description') { if ($Edit.Contains($k) -and "$($Edit[$k])".Trim()) { $j[$k] = "$($Edit[$k])".Trim(); $d += "$k -> '$($j[$k])'" } }
            if ($Edit.Contains('timeoutMinutes')) { $tm = [int]$Edit.timeoutMinutes; if ($tm -lt 1 -or $tm -gt 1440) { throw 'timeout must be 1..1440 minutes' }; $j.timeoutMinutes = $tm; $d += "timeout -> $tm min" }
            if (-not $d) { throw 'nothing to change' }
            return "set-props $($j.id): $($d -join '; ')"
        }
        'add' {
            $new = $JobIds[0]
            if ($new -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw "job id '$new' is not valid (a-z, 0-9, -)" }
            if ($byId.Contains($new)) { throw "job '$new' already exists" }
            if (-not "$($Edit.name)".Trim() -or -not "$($Edit.group)".Trim()) { throw 'name and group are required' }
            $runAs = if ($Edit.runAs) { ([string]$Edit.runAs).Trim() } else { 'SYSTEM' }
            Assert-RunAs $runAs
            $ty = if ($Edit.type) { [string]$Edit.type } else { 'pwsh' }
            $s = if ($ty -eq 'package') { $null } else { Resolve-EditScript $Edit.script $ty }
            $sched = if ($Edit.schedule) { $Edit.schedule } else { @{ type = 'manual' } }
            $tm = if ($Edit.timeoutMinutes) { [int]$Edit.timeoutMinutes } else { 120 }
            $nt = if ($ty -eq 'package') { New-SitPackageTask 'main' $Edit } else { @{ name = 'main'; type = $ty; path = $s.path; arguments = [string]$Edit.arguments; sha256 = $s.sha256; continueOnError = $false } }; $null = Set-SitTaskPin $nt
            $List.jobs = @($List.jobs) + @([ordered]@{ id = $new; name = "$($Edit.name)".Trim(); group = "$($Edit.group)".Trim(); enabled = $false
                description = [string]$Edit.description; runner = 'local'; host = $HostName.ToLowerInvariant(); runAs = $runAs; schedule = $sched; timeoutMinutes = $tm
                tasks = @($nt)
                source = @{ addedVia = 'web/api' } })
            return "add $new ($(if ($s) { $s.path } else { "package $($nt.package)" }), $(Format-SitSchedule $sched), deactivated)"
        }
        'set-policy' {
            # merge: every key given replaces that part of the policy; a key given as $null removes it
            foreach ($id in $JobIds) {
                $j = Need $id
                if (-not ($j.Contains('policy') -and $j.policy)) { $j.policy = @{} }
                foreach ($k in $Edit.policy.Keys) { if ($null -eq $Edit.policy[$k]) { $j.policy.Remove($k) } else { $j.policy[$k] = $Edit.policy[$k] } }
                if ($j.policy.Count -eq 0) { $j.Remove('policy') }
            }
            return "set-policy $($JobIds -join ',') : $(@($Edit.policy.Keys) -join ', ')"
        }
        'set-maintenance' {
            if (-not $List.rules.Contains('maintenance')) { $List.rules.maintenance = @() }
            if ($Edit.removeId) {
                $List.rules.maintenance = @(@($List.rules.maintenance) | Where-Object { $_ -and $_.id -ne $Edit.removeId })
                return "maintenance window $($Edit.removeId) removed"
            }
            $w = $Edit.window
            if ($w.scope -notin 'all', 'group', 'host') { throw 'scope must be all|group|host' }
            if ($w['repeat']) { $nw = New-SitRepeatingWindow $w; $what = "maintenance window $($nw.id): $(Format-SitWindow $nw)" }   # phase 5
            else {
                $from = ConvertTo-SitUtc $w.fromUtc; $to = ConvertTo-SitUtc $w.toUtc
                if ($to -le $from) { throw 'the window must end after it starts' }
                if (($to - $from).TotalDays -gt 14) { throw 'a maintenance window is at most 14 days' }
                if ($w['mode'] -and $w['mode'] -notin 'skip', 'catchup') { throw 'mode must be skip|catchup' }
                $nw = @{ id = [guid]::NewGuid().ToString('N').Substring(0, 8); scope = $w.scope; name = "$($w.name)"; fromUtc = $from.ToString('o'); toUtc = $to.ToString('o'); reason = "$($w.reason)" }
                if ($w['mode'] -eq 'catchup') { $nw.mode = 'catchup' }
                $what = "maintenance window $($nw.id): $($w.scope) $($w.name) $($from.ToString('yyyy-MM-dd HH:mm'))Z - $($to.ToString('yyyy-MM-dd HH:mm'))Z$(if ($nw['mode']) { ' (catch up)' })"
            }
            # expired one-off windows are dropped on every change; a repeating window stays until it is removed
            $List.rules.maintenance = @(@($List.rules.maintenance) | Where-Object { $_ -and ($_['repeat'] -or (ConvertTo-SitUtc $_.toUtc) -gt [datetime]::UtcNow) }) + $nw
            return $what
        }
        # ---- ADMIN-UX-1 phase 2: move a job, remove / reorder tasks, the server's run-as accounts ---------------------
        'move' {
            # applied by the TARGET server's agent (the portal queues it there): every script must exist under ITS allowed
            # roots and is pinned again HERE; the old server's reconciler drops its task when it sees the new list
            $to = "$($Edit.host)".Trim().ToLowerInvariant()
            if (-not $to) { throw 'move: the target server is missing' }
            if ($to -ne $HostName.ToLowerInvariant()) { throw "a move to $to is applied by $to itself, not by $($HostName.ToLowerInvariant())" }
            $ra = if ($Edit.runAs) { ([string]$Edit.runAs).Trim() } else { 'SYSTEM' }
            Assert-RunAs $ra
            if (-not $JobIds) { throw 'move: no job named' }
            $d = @()
            foreach ($id in $JobIds) {
                $j = Need $id
                if ($j.runner -ne 'local') { throw "$($id): only a job on a server can move to a server" }
                $from = "$(([string]$j['host']).ToLowerInvariant()) as $($j['runAs'])"
                if (([string]$j['host']).ToLowerInvariant() -eq $to -and "$($j['runAs'])" -ieq $ra) { throw "$($id) already runs on $to as $ra - nothing to change" }
                if ($AgentConfig -and @(@($j.tasks) | Where-Object { $_.type -eq 'package' }).Count) {
                    $why = Test-SitPackageOptIn -Config $AgentConfig -RunAs $ra; if ($why) { throw "$($id): $why" }
                }
                $n = 0
                foreach ($t in @($j.tasks)) {
                    if ($t.type -eq 'package') { continue }   # an approved package: its approval is the pin, on every server
                    $s = Resolve-EditScript $t.path $t.type
                    $t.path = $s.path; $t.sha256 = $s.sha256; $null = Set-SitTaskPin $t; $n++
                }
                $j['host'] = $to; $j['runAs'] = $ra
                $d += "$id ($from -> $to as $ra, $n script(s) pinned on $to)"
            }
            return "move $($d -join ', ')"
        }
        'task-remove' {
            $j = Need $JobIds[0]; $tn = [string]$Edit.taskName
            $t = Find-EditTask $j $tn
            if (@($j.tasks).Count -le 1) { throw "$($j.id): a job keeps at least one task - remove the job instead" }
            $j.tasks = @(@($j.tasks) | Where-Object { -not [object]::ReferenceEquals($_, $t) })
            return "task-remove $($j.id) -= $tn ($(@($j.tasks).Count) task(s) left)"
        }
        'task-move' {
            $j = Need $JobIds[0]; $tn = [string]$Edit.taskName
            $t = Find-EditTask $j $tn
            $ts = [System.Collections.Generic.List[object]]::new(); foreach ($x in @($j.tasks)) { $ts.Add($x) }
            $n = $ts.Count; $i = -1; for ($q = 0; $q -lt $n; $q++) { if ([object]::ReferenceEquals($ts[$q], $t)) { $i = $q } }
            $want = "$($Edit.to)".Trim().ToLowerInvariant()
            if ($want -notmatch '^(up|down|first|last|\d{1,3})$') { throw "task-move: 'to' is up, down, first, last or a position 1..$n" }
            $k = switch ($want) { 'up' { $i - 1 } 'down' { $i + 1 } 'first' { 0 } 'last' { $n - 1 } default { [int]$want - 1 } }
            if ($k -lt 0 -or $k -ge $n) { throw "$($j.id)/$($tn) cannot move to position $($k + 1) of $n" }
            if ($k -eq $i) { throw 'nothing to change' }
            $ts.RemoveAt($i); $ts.Insert($k, $t)
            $j.tasks = @($ts.ToArray())
            return "task-move $($j.id)/$tn -> position $($k + 1) of $n"
        }
        { $_ -in 'runas-add', 'runas-verify', 'runas-remove' } {
            # THIS server's run-as list (never the job list): the agent saves it and, for runas-verify, runs the checks
            if ($null -eq $HostRunAs) { throw "$($Edit.op) needs this server's run-as list (an agent with run-as accounts)" }
            if (-not $HostRunAs.Contains('accounts') -or $null -eq $HostRunAs.accounts) { $HostRunAs.accounts = @() }
            $acct = "$($Edit.account)".Trim()
            $bad = Test-SitRunAsName $acct; if ($bad) { throw $bad }
            $e = Get-SitRunAsEntry $HostRunAs $acct
            $me = $HostName.ToLowerInvariant()
            switch ($Edit.op) {
                'runas-add' {
                    if ($e) { throw "$acct is already a run-as account of $me ($($e.state)) - use Verify again" }
                    $HostRunAs.accounts = @($HostRunAs.accounts) + @([ordered]@{ account = $acct; state = 'Pending'; addedUtc = [datetime]::UtcNow.ToString('o'); checkedUtc = $null; seeded = $false; checks = @() })
                    return "runas-add $acct on $me (pending: the server verifies it)"
                }
                'runas-verify' {
                    if (-not $e) { throw "$acct is not a run-as account of $me - add it first" }
                    $e.state = 'Pending'; $e.seeded = $false
                    return "runas-verify $acct on $me"
                }
                'runas-remove' {
                    if (-not $e) { throw "$acct is not a run-as account of $me" }
                    $users = @($List.jobs | Where-Object { $_ -and $_.runner -eq 'local' -and ([string]$_['host']).ToLowerInvariant() -eq $me -and "$($_['runAs'])" -ieq $acct } | ForEach-Object { $_.id })
                    if ($users) { throw "$acct is still used by $($users.Count) job(s) on $($me): $($users[0..([math]::Min(7, $users.Count - 1))] -join ', ') - move them to another account first" }
                    $HostRunAs.accounts = @($HostRunAs.accounts | Where-Object { -not [object]::ReferenceEquals($_, $e) })
                    return "runas-remove $acct from $me"
                }
            }
        }
        'set-rules' { return (Invoke-SitScheduleRulesEdit -List $List -Edit $Edit) }   # named calendars + recipients per group (phase 5)
        # ---- ADMIN-UX-1 phase 3: a new job on the SHARED Azure runner (ScheduleIT.Cloud.ps1). Any agent applies it: no
        # script to pin, the package is approved; the approved view and the servers' agent versions are read from the store
        'cloud-add' {
            $cx = Get-SitCloudAddContext -Edit $Edit
            return Invoke-SitCloudAdd -List $List -Edit $Edit -JobIds $JobIds -Approved $cx.Approved -AgentVersions $cx.AgentVersions
        }
        default { throw "unknown edit '$($Edit.op)'" }
    }
}

# ---- NO-SILENT-ACTION-1 point 1 (1.2.20, lane l4): the CLI's twin of the portal's RunGuard (web/src/RunGuard.cs) ---------
# A run or stop the agent would refuse is refused BEFORE it is queued, with the reason and where to change it; the same
# texts as the portal. $null = it may be queued. HostState: the hosts row's State ('' = an Azure job or a server from
# before the hosts table). Running: for a start, a Running run with a heartbeat under 10 minutes; for a stop, any
# Running run (a stop is never refused while a run row says Running).
$script:SitRunFreshMinutes = 10
function Get-SitRunRefusal {
    param([Parameter(Mandatory)][string]$Action, [Parameter(Mandatory)][string]$JobId, [string]$HostName = '', [string]$HostState = '', [bool]$Running = $false)
    $where = if (-not $HostName -or $HostName -eq 'cloud') { '' } else { " on $HostName" }
    if ($Action -in 'run', 'rerun', 'dryrun') {
        if ($HostState -eq 'Paused') { return "$JobId cannot start: its server $HostName is paused - resume it under Servers first" }
        if ($HostState -in 'Removing', 'Revoke', 'Uninstalled', 'Removed', 'Pending', 'Enrolling') { return "$JobId cannot start: its server $HostName is $($HostState.ToLowerInvariant()) - see Servers, or move the job to an active server" }
        if ($Running) { return "$JobId is already running$where - wait for it to finish, or stop it first" }
    }
    if ($Action -eq 'stop' -and -not $Running) { return "$JobId is not running - there is nothing to stop" }
    return $null
}
# the facts for Get-SitRunRefusal from the runs of today and yesterday: Fresh = the jobs with a Running run whose heartbeat
# is under 10 minutes old; Any = the jobs with any Running run
function Get-SitRunningJobs {
    param([object[]]$Runs, [datetime]$NowUtc = [datetime]::UtcNow)
    $fresh = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal); $any = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($r in @($Runs | Where-Object { $_ -and "$($_.Status)" -eq 'Running' })) {
        [void]$any.Add("$($r.JobId)")
        if ($r.HeartbeatUtc -and ((ConvertTo-SitUtc $NowUtc) - (ConvertTo-SitUtc $r.HeartbeatUtc)).TotalMinutes -lt $script:SitRunFreshMinutes) { [void]$fresh.Add("$($r.JobId)") }
    }
    @{ Fresh = $fresh; Any = $any }
}

# ---- cloud run / stop (commands partition 'cloud') -------------------------------------------------------------------
# ONE implementation for the two workers that carry these out: caj-sit-commands (event-triggered by a wake-up message on
# the storage queue 'sit-commands', which the portal may only enqueue to) and caj-sit-updater (every 15 min, the fallback).
# A command only NAMES a cloud job in the job list; the job's own container is started unchanged with only the trigger
# variables set - never a command, image or identity override. Each command is CLAIMED first, so two workers can never
# act on the same command twice.
function New-SitStartRefusedRun {
    <# Pure (UPLINK-CAUSES-1238, lane l38f). The run record of a cloud run-now / rerun / chain whose execution Azure refused
       to start (ARM answered 5xx after the retries): Failed at once, FailKind platform-5xx, the answer as ErrorDetail - the
       same keys as the cloud runner's record (day partition = the Copenhagen date, run id <yyyyMMdd-HHmmss>-<job>-<4 hex>). #>
    param([Parameter(Mandatory)]$Job, [Parameter(Mandatory)]$Command, [Parameter(Mandatory)][string]$ErrorText, [datetime]$NowUtc = [datetime]::UtcNow)
    $local = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId($NowUtc, 'Europe/Copenhagen')
    $trig = if ("$($Command.Action)" -eq 'run') { 'manual' } else { "$($Command.Action)" }
    $why = $ErrorText.Substring(0, [math]::Min(1000, $ErrorText.Length))
    @{ PartitionKey = $local.ToString('yyyyMMdd'); RowKey = '{0}-{1}-{2}' -f $local.ToString('yyyyMMdd-HHmmss'), "$($Job.id)", ([guid]::NewGuid().ToString('N').Substring(0, 4))
        JobId = "$($Job.id)"; JobName = "$($Job.name)"; Group = "$($Job.group)"; Host = ''; Runner = 'cloud'; Trigger = $trig; TriggeredBy = "$($Command.RequestedBy)"
        Status = 'Failed'; ExitCode = 1; StartUtc = $NowUtc; EndUtc = $NowUtc; HeartbeatUtc = $NowUtc; DurationSec = 0; CurrentTask = ''; LogLines = 0
        FailKind = 'platform-5xx'; Message = "Azure did not start the execution: $why"; ErrorDetail = $why }
}
function Invoke-SitCloudCommand {
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][hashtable]$JobList,
          [Parameter(Mandatory)][string]$Worker, [hashtable]$Auth = @{ Kind = 'Auto' },
          # 1.2.22 (Invardia ruling 2026-12-05): the container jobs this worker holds a right on; a run / stop of any other
          # per-job container job is left Queued for the worker that may (caj-sit-commands) - never claimed, never failed.
          # $null = every job (caj-sit-commands).
          [AllowNull()][AllowEmptyCollection()][string[]]$OnlyJobs = $null,
          # QUEUE-START-1 (owner decision d9d532f5; 1.2.48): the container jobs started through their OWN queue (the deploy's
          # SIT_QUEUE_START, ConvertFrom-SitQueueStartList). The ENGINE ($OnlyJobs $null = caj-sit-commands) sends one start
          # message there and never an ARM start; a stop of one is left to the updater when it is the updater's own job (its
          # kept fallback right), else refused. The updater's own starts are not part of it (Invardia 2026-12-11).
          [AllowEmptyCollection()][string[]]$QueueStartJobs = @())
    $arm = 'https://management.azure.com'
    $done = 0
    $left = [ordered]@{}   # job -> how many of its queued commands this worker leaves to caj-sit-commands (one log line each)
    $leftUpd = [ordered]@{}   # QUEUE-START-1: job -> the stops the engine leaves to caj-sit-updater
    $qsJobs = @(ConvertFrom-SitQueueStartList (@($QueueStartJobs) -join ','))
    foreach ($c in @(Get-SitTableEntity -Account $Account -Table commands -Filter "PartitionKey eq 'cloud' and Status eq 'Queued'" -Auth $Auth | Sort-Object RowKey)) {
        if ($null -ne $OnlyJobs -and $c.Action -ne 'test-run') {
            $oj = $JobList.jobs | Where-Object { $_.id -eq $c.JobId -and $_.runner -eq 'cloud' } | Select-Object -First 1
            if ($oj -and -not (Test-SitSharedRunnerJob $oj) -and "$($oj.containerJob)" -notin @($OnlyJobs)) { $left["$($c.JobId)"] = 1 + [int]$left["$($c.JobId)"]; continue }
        }
        if ($null -eq $OnlyJobs -and $qsJobs.Count -and $c.Action -eq 'stop') {
            $oj = $JobList.jobs | Where-Object { $_.id -eq $c.JobId -and $_.runner -eq 'cloud' } | Select-Object -First 1
            if ($oj -and "$($oj.containerJob)" -in $qsJobs -and (Get-SitQueueStartCommandRefusal -Action stop -UpdaterOwns ("$($oj.containerJob)" -in $script:SitUpdaterOwnJobs)) -eq 'leave') { $leftUpd["$($c.JobId)"] = 1 + [int]$leftUpd["$($c.JobId)"]; continue }
        }
        if (-not (Request-SitCommandClaim -Account $Account -PartitionKey 'cloud' -RowKey ([string]$c.RowKey) -By $Worker -Auth $Auth)) { continue }   # another worker has it
        $claimedUtc = [datetime]::UtcNow
        $status = 'Done'; $result = ''; $qsJob = $false
        try {
            # ADMIN-UX-1 phase 4: an author-only test run names no job - one message for the runner without rights
            $isTest = $c.Action -eq 'test-run'
            $job = if (-not $isTest) { $JobList.jobs | Where-Object { $_.id -eq $c.JobId -and $_.runner -eq 'cloud' } | Select-Object -First 1 }
            if (-not $isTest -and -not $job) { throw "'$($c.JobId)' is not a cloud job" }
            # EDITIONS-1: a test run, a dry run and run with options need Pro (a run now of an existing Azure job does not:
            # it keeps running after a lapse). The edition is read only for such a run type (the scriptblock), never for stop or
            # a plain run; a failed read uses the last summary read (review 1.2.17 M1).
            if ($c.Action -ne 'stop') {
                $rpe = if ("$($c.Params)") { "$($c.Params)" | ConvertFrom-Json -AsHashtable } else { $null }
                $why = Test-SitEditionRun -Action "$($c.Action)" -Params $rpe -RequestedBy "$($c.RequestedBy)" -State { Get-SitEditionNow -Account $Account -Auth $Auth }
                if ($why) { throw $why }
            }
            $jobPath = "$ResourceGroupId/providers/Microsoft.App/jobs/$($job.containerJob)"
            if ($isTest) { $result = Invoke-SitTestRunCommand -Account $Account -Command $c -Auth $Auth }
            # ADMIN-UX-1 phase 3: a job on the SHARED Azure runner is enqueued on its profile's queue, never started itself
            # (run / rerun / chain, and a dryrun of phase 4); a per-job container job refuses dryrun as an unknown action
            elseif (Test-SitSharedRunnerJob $job) { $result = Invoke-SitSharedRunCommand -Account $Account -Job $job -Command $c -Auth $Auth }
            # QUEUE-START-1: the engine starts a job of another identity ONLY through that job's queue - one message, no override.
            # The updater's fallback (-OnlyJobs) does the same for a run / rerun / chain (1.2.48 review B M1: an ARM start would
            # copy SIT_START_QUEUE and the runner would find no message - nothing run, the command still Done); its stop stays on
            # its own ARM path below (the right it keeps on its own jobs)
            elseif ("$($job.containerJob)" -in $qsJobs -and -not ($null -ne $OnlyJobs -and $c.Action -eq 'stop')) {
                $qsJob = $true
                $rp = if ("$($c.Params)") { "$($c.Params)" | ConvertFrom-Json -AsHashtable } else { $null }
                $why = Get-SitQueueStartCommandRefusal -Action "$($c.Action)" -Params $rp -UpdaterOwns ("$($job.containerJob)" -in $script:SitUpdaterOwnJobs) -JobId "$($job.id)"
                if ($why) { throw $why }
                $rid = Send-SitQueueStart -Account $Account -ContainerJob "$($job.containerJob)" -JobId "$($job.id)" -Trigger $(if ($c.Action -eq 'run') { 'manual' } else { "$($c.Action)" }) -TriggeredBy "$($c.RequestedBy)" -Auth $Auth
                $result = "queued run $rid on its start queue $(Get-SitQueueStartQueue "$($job.containerJob)")"
            }
            elseif ($c.Action -in 'run', 'rerun', 'chain') {
                $def = Invoke-SitRest -Uri "$arm$jobPath`?api-version=2025-01-01" -Auth $Auth
                $ct = $def.properties.template.containers[0]
                # run parameters (Run with options) reach the job as SIT_RUN_PARAMS, allow-listed by the job like on a server
                $rp = if ("$($c.Params)") { "$($c.Params)" | ConvertFrom-Json -AsHashtable } else { $null }
                $why = Test-SitRunParams -Job $job -Params $rp; if ($why) { throw $why }
                $env = @(@($ct.env) | Where-Object { $_.name -notin 'SIT_TRIGGER', 'SIT_TRIGGERED_BY', 'SIT_RUN_PARAMS' }) + @(@{ name = 'SIT_TRIGGER'; value = 'manual' }, @{ name = 'SIT_TRIGGERED_BY'; value = "$($c.RequestedBy)" }) +
                    @(if ($rp -and $rp.Count) { @{ name = 'SIT_RUN_PARAMS'; value = (ConvertTo-Json -Compress -InputObject $rp) } })
                $r = Invoke-SitRest -Method POST -Uri "$arm$jobPath/start?api-version=2024-03-01" -Auth $Auth -Body @{ containers = @(@{ name = $ct.name; image = $ct.image; env = $env; resources = $ct.resources }) }
                $result = "started $($r.name)"
            } elseif ($c.Action -eq 'stop') {
                $ex = @((Invoke-SitRest -Uri "$arm$jobPath/executions?api-version=2024-03-01" -Auth $Auth).value | Where-Object { $_.properties.status -eq 'Running' })
                if (-not $ex) { throw 'not running' }
                # the stop call needs a JSON body: a bare POST is refused with 415 (framework ACA-STUCK-RUN-1 point 2)
                foreach ($e in $ex) { Invoke-SitRest -Method POST -Uri "$arm$jobPath/executions/$($e.name)/stop?api-version=2024-03-01" -Auth $Auth -Body @{} | Out-Null }
                $result = "stop requested ($($ex.Count) execution(s))"
            } else { throw "unknown action '$($c.Action)'" }
        } catch {
            $status = 'Rejected'; $result = $_.Exception.Message
            # UPLINK-CAUSES-1238: Azure itself REFUSED to start the execution - ARM answered 5xx after Invoke-SitRest's retries
            # (Test-SitPlatform5xx, from that answer) - so the run exists only as this record: Failed, FailKind platform-5xx
            # (sit-run-0008, never a fix request), not a silent rejected command and not our own start code (sit-run-0006)
            if (-not $isTest -and $job -and -not $qsJob -and $c.Action -in 'run', 'rerun', 'chain' -and -not (Test-SitSharedRunnerJob $job) -and (Test-SitPlatform5xx $result)) {
                try {
                    $rr = New-SitStartRefusedRun -Job $job -Command $c -ErrorText $result
                    Set-SitTableEntity -Account $Account -Table runs -Entity $rr -Auth $Auth
                    $result = "$result - recorded as run $($rr.RowKey) (Azure refused the start: platform-5xx)"
                } catch { Write-SitLog "cloud $($c.Action) $($c.JobId): the refused start could not be recorded as a run: $($_.Exception.Message)" WARN }
            }
        }
        $e2 = @{}; foreach ($p in $c.PSObject.Properties) { $e2[$p.Name] = $p.Value }
        $e2.Status = $status; $e2.Result = $result; $e2.HandledUtc = [datetime]::UtcNow; $e2.HandledBy = $Worker
        if (-not $e2.ClaimedBy) { $e2.ClaimedBy = $Worker; $e2.ClaimedUtc = $claimedUtc }   # $c was read before the claim
        Set-SitTableEntity -Account $Account -Table commands -Entity $e2 -Auth $Auth
        Write-SitLog "cloud $($c.Action) $($c.JobId) by $($c.RequestedBy) -> $status $result ($Worker)" $(if ($status -eq 'Done') { 'OK' } else { 'WARN' })
        $done++
    }
    # never silent (1.2.22 review round 2 LOW, fixed in 1.2.24): ONE line per job whose queued commands this worker left
    foreach ($k in $left.Keys) { Write-SitLog "cloud $k`: $($left[$k]) queued command(s) left for caj-sit-commands - $Worker holds no right on that job" INFO }
    foreach ($k in $leftUpd.Keys) { Write-SitLog "cloud $k`: $($leftUpd[$k]) stop(s) left for caj-sit-updater - the job is started through its queue and $Worker holds no right on it (QUEUE-START-1)" INFO }
    $done
}

# ---- Invardia uplink (framework §8.4 / §8.17, SIT_HEARTBEAT_CONTRACT; SCHEDULEIT-BACKEND-1) -------------------------------
# Pure builders (tested); caj-sit-watcher sends them. Closed lists exactly as agreed; times ISO-8601 UTC or $null.
$script:SitSystemJobs = @('sit-updater', 'sit-watcher', 'sit-commands', 'sit-events', 'sit-support', 'sit-watch-apis')
# event-triggered system jobs run only when used: no run in 24 h is not a missing right (identity-permissions counts them
# only when they ran)
$script:SitEventJobs = @('sit-commands', 'sit-events', 'sit-support', 'sit-watch-apis')   # counted only when they ran (event-triggered, or weekly)
function Format-SitUplinkTime($v) { if ($null -eq $v -or "$v" -eq '') { return $null }; (ConvertTo-SitUtc $v).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
function Get-SitUplinkSlug([string]$JobId) { $s = ($JobId.ToLowerInvariant() -replace '[^a-z0-9-]+', '-').Trim('-'); if ($s -like 'sit-*') { $s } else { "sit-$s" } }
function Get-SitUplinkOutcome([string]$Status) { switch ($Status) { 'Succeeded' { 'ok' } 'Stopped' { 'warning' } default { 'failed' } } }
function Get-SitUplinkRunCode([string]$Status) {
    # the published catalogue (support/error-catalog.json): sit-run-0001 failed, -0002 refused, -0003 timed out, -0004 stopped
    # (-0005 findings, -0006 could not start, -0007 secret not readable, -0008 platform 5xx, -0009 force-cancelled: set in
    # Get-SitRunCodeClass / ConvertTo-SitUplinkRun)
    switch ($Status) { 'Failed' { 'sit-run-0001' } 'Refused' { 'sit-run-0002' } 'TimedOut' { 'sit-run-0003' } 'Stopped' { 'sit-run-0004' } default { $null } }
}
function Get-SitRunCodeClass {
    <# Pure (1.2.37, HEARTBEAT-FIELDS LASTRUN-STEP-CODE-1). The ONE place a finished run that did not succeed gets its error
       code and cause class - the run record's Reports[0] (ConvertTo-SitUplinkRun) and the heartbeat's failed LastRun step
       (New-SitUplinkHeartbeat) both take it, so the two never disagree. -> { Code; Class } or $null (Succeeded / Running /
       anything without a code). The runner's FailKind (1.2.12) refines a Failed run: platform = sit-run-0006 (ScheduleIT
       could not start it), secret = sit-run-0007 (a job secret the identity cannot read - the customer's configuration).
       Classes match Invardia's cause-class pattern ^[a-z0-9-]{1,40}$. #>
    # UPLINK-CAUSES-1238 (lane l38f; framework §8.16 + UPDATE-NOW point 7): FailKind platform-5xx = Azure / Graph / ARM / Key
    # Vault / Storage itself answered 5xx after the retries (Test-SitPlatform5xx decided it from the error text) =
    # sit-run-0008 platform-5xx (never a fix request at Invardia); a Stopped run with StopKind force-update = the owner's
    # forced update stopped it = sit-run-0009 force-cancelled (never an alert, ticket or fix request).
    param([Parameter(Mandatory)]$Run)
    $status = "$($Run.Status)"
    $code = Get-SitUplinkRunCode $status
    $failKind = if ($Run.PSObject.Properties['FailKind']) { "$($Run.FailKind)" } else { '' }
    $stopKind = if ($Run.PSObject.Properties['StopKind']) { "$($Run.StopKind)" } else { '' }
    if ($status -eq 'Failed' -and $failKind -eq 'platform') { $code = 'sit-run-0006' }
    elseif ($status -eq 'Failed' -and $failKind -eq 'secret') { $code = 'sit-run-0007' }
    elseif ($status -eq 'Failed' -and $failKind -eq 'platform-5xx') { $code = 'sit-run-0008' }
    elseif ($status -eq 'Stopped' -and $stopKind -eq 'force-update') { $code = 'sit-run-0009' }
    if (-not $code) { return $null }
    $cls = switch ($code) { 'sit-run-0002' { 'job-refused' } 'sit-run-0003' { 'platform-timeout' } 'sit-run-0004' { 'job-stopped' } 'sit-run-0006' { 'platform-start' } 'sit-run-0007' { 'customer-config' }
        'sit-run-0008' { 'platform-5xx' } 'sit-run-0009' { 'force-cancelled' } default { 'job-failed' } }
    [pscustomobject]@{ Code = $code; Class = $cls }
}
function Get-SitRunDetail {
    <# Pure (UPLINK-CAUSES-1238, framework §8.16 owner decision 2: "more context in free text is needed"). The bounded internal
       Detail of a run's Reports item: the run's deciding error line (ErrorDetail, the runner's last error line) else its
       Message, redacted by ConvertTo-SitRedactedText BEFORE the cut (a cut never leaves half a secret), mail addresses
       masked, white space folded, at most 500 characters. $null when there is no text. INTERNAL at Invardia (never in a
       customer mail or page). #>
    param([Parameter(Mandatory)]$Run, [int]$Max = 500)
    $t = if ($Run.PSObject.Properties['ErrorDetail'] -and "$($Run.ErrorDetail)".Trim()) { "$($Run.ErrorDetail)" } elseif ($Run.PSObject.Properties['Message']) { "$($Run.Message)" } else { '' }
    $t = (((ConvertTo-SitRedactedText $t) -replace '[\w.+-]+@[\w-]+\.[\w.-]+', '<mail>') -replace '\s+', ' ').Trim()
    if (-not $t) { return $null }
    $t.Substring(0, [math]::Min($Max, $t.Length))
}
$script:SitRedactKeyWords = 'client[_-]?secret|secret|password|passwd|pwd|api[_-]?key|access[_-]?key|account[_-]?key|shared[_-]?access[_-]?key|sharedaccesssignature|subscription[_-]?key|install[_-]?key|uplink[_-]?code|connection[_-]?string|token|key'
function Invoke-SitRedactRules([string]$t) {
    # the rules of ConvertTo-SitRedactedText, once over a text (pure)
    $t = [regex]::Replace($t, '-----BEGIN [A-Z0-9 ]{1,40}-----[\s\S]*?(-----END [A-Z0-9 ]{1,40}-----|$)', '<redacted-pem>')
    $t = [regex]::Replace($t, 'eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*', '<redacted-jwt>')
    $t = [regex]::Replace($t, '(?i)\bBearer\s+(?!<redacted)[A-Za-z0-9._~+/=-]+', 'Bearer <redacted>')
    $t = [regex]::Replace($t, '(?i)(\bAuthorization["'']?\s*[:=]\s*["'']?Basic\s+)(?!<redacted)[A-Za-z0-9+/]{4,}={0,2}', '$1<redacted>')   # only as a credential, never the word Basic
    $t = [regex]::Replace($t, '(?i)(?<=[?&\s;,"''(]|^)sig=[^&\s;,"''<)]+', 'sig=<redacted>')
    $t = [regex]::Replace($t, '(?i)(?<=[?&])code=[^&\s;,"''<)]+', 'code=<redacted>')
    # a secret's NAME, also with a prefix (DB_PASSWORD, AZURE_CLIENT_SECRET, adminPassword, StorageAccountKey, refreshToken,
    # Ocp-Apim-Subscription-Key), bound to what follows it: = or : (after an optional closing quote) - a plain word ("monkey",
    # "tokens were refused") is never touched. The prefix is at most 64 characters (1.2.35 review N1, 1.2.36): an unbounded
    # lazy prefix tried every start in one long token - quadratic on a long run of letters
    $t = [regex]::Replace($t, "(?i)(?<![A-Za-z0-9])([A-Za-z0-9_-]{0,64}?(?:$($script:SitRedactKeyWords)))([""']?\s*[=:]\s*)(?!<redacted)(""[^""]*""|'[^']*'|[^\s;&,""'}<)]+)", '$1$2<redacted>')
    # Invardia install / enrollment keys and licence pull tokens (inv-, ek-, lr-), never inside a longer name (caj-inv-...)
    $t = [regex]::Replace($t, '(?<![A-Za-z0-9_-])(?:inv|ek|lr)-[^\s"'',;<>)]{4,}', '<redacted-key>')
    $t
}
function ConvertTo-SitRedactedText {
    <# Pure. HEARTBEAT-SCHEMA-1 (framework §8.4, identified mode): the ONE redaction every error text passes before it goes
       into a heartbeat or a run record (ErrorText, setup step details, the forced update's reason). Replaces common forms
       of tokens, keys and passwords: PEM blocks (also one cut off at its end), JWTs, Bearer and Basic credentials, SAS
       signatures (sig=) and function keys (code=), values whose NAME says secret / password / key / token / connection
       string - also with a prefix (DB_PASSWORD=, "refreshToken":) - and Invardia install / enrollment keys and pull tokens
       (inv- / ek- / lr-). 1.2.35 review round 1 (A m1-m3): the rules run a second time over the URL-decoded text
       (Bearer%20eyJ..., %26sig%3D...), whose redacted form is kept when it found more. Each value becomes <redacted>; the
       words around it stay, so the text still says what failed. $null / '' stay as they are. #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if (-not $Text) { return $Text }
    # 1.2.35 review N1 (1.2.36): at most 4096 characters are redacted (the callers keep far less: a run's ErrorText and a step's detail 200) - a long text never
    # costs the rules more than that; a PEM block cut here is still redacted to its end (the PEM rule's `|$`)
    if ($Text.Length -gt 4096) { $Text = $Text.Substring(0, 4096) }
    $t = Invoke-SitRedactRules $Text
    $d = $null; try { $d = [uri]::UnescapeDataString($t) } catch { $d = $null }
    if ($d -and $d -cne $t) { $rd = Invoke-SitRedactRules $d; if ($rd -cne $d) { return $rd } }
    $t
}
function Get-SitUplinkEnvelope([string]$Kind, [hashtable]$Install) {
    [ordered]@{ Schema = 2; Kind = $Kind; Product = 'scheduleit'; Version = $Install.Version; Ring = [int]$Install.Ring; InstallId = $Install.InstallId
        ClaimedTenantId = $Install.TenantId; EnvironmentName = $Install.Environment }
}
function ConvertTo-SitUplinkRun {
    # one finished run -> a Kind 'run' record; $null for system jobs and runs still going
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][hashtable]$Install)
    if ($Run.JobId -in $script:SitSystemJobs -or $Run.Status -eq 'Running') { return $null }
    $r = Get-SitUplinkEnvelope 'run' $Install
    # RUN-RECORD-VERSION (Invardia 2026-12-08: no new field, the envelope Version is "the version that ran"): the run's own
    # SitVersion (the runner records it, 1.2.25); the installed version only when the run recorded none. A run that ran on
    # 1.2.32 and is sent by a watcher on 1.2.33 says 1.2.32 (the 1.2.32 KPI gate read a mislabelled run record).
    $ranOn = if ($Run.PSObject.Properties['SitVersion']) { "$($Run.SitVersion)".Trim() } else { '' }
    if ($ranOn -match '^[0-9]{1,5}(\.[0-9]{1,6}){1,3}$') { $r.Version = $ranOn }   # ASCII digits only, bounded (1.2.35 review round 1, A m5)
    $r.Job =Get-SitUplinkSlug $Run.JobId; $r.Outcome = Get-SitUplinkOutcome $Run.Status
    $finding = $Run.PSObject.Properties['Findings'] -and [int]$Run.Findings -gt 0
    if ($r.Outcome -eq 'ok' -and $finding) { $r.Outcome = 'warning' }   # ran, but a person must act
    $r.DurationMs = [long]([double]$Run.DurationSec * 1000); $r.RunId = [string]$Run.RowKey
    # RUN-MONITOR-STALE-1: the run's OWN end (also on a replayed record), so Invardia never tickets an old run drained late
    if ($Run.PSObject.Properties['EndUtc'] -and $Run.EndUtc) { $r.EndedUtc = Format-SitUplinkTime $Run.EndUtc }
    # Reports: Code + CauseClass (an open id; Invardia 2026-11-20): failed -> job-failed, refused -> job-refused,
    # timed out -> platform-timeout, stopped -> job-stopped
    # code + class from the ONE helper the heartbeat's failed LastRun step uses too (Get-SitRunCodeClass, 1.2.37): a run that
    # ScheduleIT itself could not start (the runner's FailKind, 1.2.12): platform = the released job code or the date gate
    # (OURS: stays a fix request), secret = a job secret the identity cannot read (the customer's configuration)
    $cc = Get-SitRunCodeClass -Run $Run
    $code = if ($cc) { $cc.Code } else { $null }
    # Action 'customer' = the job's own result, never a fix request for ScheduleIT (Invardia isFixRequestItem; error catalogue
    # 2026-11-30). A failure (0001), a refusal (0002) and a start failure (0006) carry none: each can be ScheduleIT's own
    # defect (a cloud package job, a job script ScheduleIT ships, its package bootstrap - review 2026-11-30).
    if (-not $code -and $r.Outcome -eq 'warning') { $r.Reports = @([ordered]@{ Code = 'sit-run-0005'; CauseClass = 'job-finding'; Action = 'customer' }) }   # the job ran and reported findings
    # steps = the job's tasks as slugs ('main' = the job itself, named after it); Invardia ties a ticket to its failed step
    # and closes it on a later green run of that step (StepsOk) - task 1739A061, 2026-11-20
    $jobSlug = (Get-SitUplinkSlug $Run.JobId) -replace '^sit-', ''
    $slug = { param($n) $s = (("$n").ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'); if (-not $s -or $s -eq 'main') { $jobSlug } else { $s.Substring(0, [math]::Min(60, $s.Length)) } }
    $tasks = @(try { if ($Run.PSObject.Properties['TaskResults'] -and $Run.TaskResults) { "$($Run.TaskResults)" | ConvertFrom-Json } } catch { })
    if ($r.Outcome -eq 'ok') {
        $ok = @($tasks | Where-Object { $_.status -eq 'Succeeded' } | ForEach-Object { & $slug $_.name } | Select-Object -Unique)
        $r.StepsOk = @(if ($ok) { $ok } else { $jobSlug })
    } else {
        $bad = @($tasks | Where-Object { $_.status -ne 'Succeeded' } | Select-Object -First 1)
        $r.FailedStep = if ($bad) { & $slug $bad[0].name } else { $jobSlug }
        # HEARTBEAT-SCHEMA-1: redacted (ConvertTo-SitRedactedText) BEFORE it is cut, so a cut can never leave half a secret
        $msg = (((ConvertTo-SitRedactedText "$($Run.Message)") -replace '[\w.+-]+@[\w-]+\.[\w.-]+', '<mail>') -replace '\s+', ' ').Trim()
        if ($msg) { $r.ErrorText = $msg.Substring(0, [math]::Min(200, $msg.Length)) }
    }
    if ($code) {
        $item = [ordered]@{ Code = $code; CauseClass = $cc.Class }
        if ($code -in 'sit-run-0003', 'sit-run-0004', 'sit-run-0007') { $item.Action = 'customer' }
        # force-cancelled (UPDATE-NOW point 7): nobody acts - Invardia decides by the class alone (never-alert, not-a-defect)
        # and believes it only with a live force order; platform-5xx (0008) carries no Action, as 0006: the class decides
        if ($code -eq 'sit-run-0009') { $item.Action = 'none' }
        $r.Reports = @($item)
    }
    # UPLINK-CAUSES-1238: every Reports item carries the bounded, redacted internal Detail (max 500), when the run has text
    if ($r.Contains('Reports')) { $dt = Get-SitRunDetail -Run $Run; if ($dt) { $r.Reports[0].Detail = $dt } }
    if ($r.Contains('Reports')) { $r.ErrorClass = $r.Reports[0].CauseClass }   # top-level, the same value (Invardia 1739A061)
    # CLOSE-LOOP: a FAILED run says whose fix it is - customer-config (the customer's own job, data or configuration: the
    # codes with Action customer) opens no fix request; everything else is product-defect
    if ($r.Outcome -eq 'failed') { $r.FixKind = if ($r.Contains('Reports') -and $r.Reports[0].Contains('Action') -and $r.Reports[0].Action -eq 'customer') { 'customer-config' } else { 'product-defect' } }
    $r
}
function Get-SitSetupSteps {
    # the one-time setup steps of this install (heartbeat setupSteps; Invardia task 53BC31B0). Pure: the watcher passes
    # what it read. state ok | missing | n/a | unknown; key ^[a-z0-9]+(-[a-z0-9]+)*$; detail <= 200.
    # -LiveRights: the updater's rights check, every run since 1.2.38 (releases/live-rights-state.json, 1.2.33; $null = not read yet / not
    # passed): its steps (Get-SitLiveRightsSteps) are added only when the watcher passes -WithLiveRights.
    param([hashtable]$List, [object[]]$Runs = @(), [object[]]$Agents = @(), [object[]]$Alerts = @(), $PortalOk, [string]$AlertFrom,
        $LastMailFailedUtc, [datetime]$NowUtc = [datetime]::UtcNow, $ImagePatchSelf, $LiveRights, [switch]$WithLiveRights, $ImagesFollow)
    $at = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $step = { param($k, $t, $s, $how, $d) $d = ConvertTo-SitRedactedText "$d"; [ordered]@{ key = $k; title = $t; state = $s; how = $how; since = '1.1.0'; checkedAt = $at; detail = $(if ($d.Length -gt 200) { $d.Substring(0, 200) } else { $d }) } }   # HEARTBEAT-SCHEMA-1: redacted, then cut
    $jobs = @(if ($List) { $List.jobs })
    $recent = { param($id, $min) @($Runs | Where-Object { $_.JobId -eq $id -and ($NowUtc - (ConvertTo-SitUtc $_.StartUtc)).TotalMinutes -le $min }).Count -gt 0 }
    $okAgents = @($Agents | Where-Object { $_.HeartbeatUtc -and ($NowUtc - (ConvertTo-SitUtc $_.HeartbeatUtc)).TotalHours -le 24 })
    $sent = @($Alerts | Where-Object SentUtc | ForEach-Object { ConvertTo-SitUtc $_.SentUtc } | Sort-Object)
    $mail = if (-not $AlertFrom) { 'missing', 'alert mail not configured: run the cloud-jobs deploy again with -AlertFrom <shared mailbox>' }
        elseif ($LastMailFailedUtc -and (-not $sent -or (ConvertTo-SitUtc $LastMailFailedUtc) -gt $sent[-1])) { 'missing', 'the last alert mail failed to send' }
        elseif ($sent) { 'ok', "last alert mail sent $($sent[-1].ToString('yyyy-MM-dd HH:mm'))Z" } else { 'unknown', 'no alert mail sent yet' }
    $cloud = @($jobs | Where-Object { $_.runner -eq 'cloud' -and $_.enabled })
    $cloudRan = @($cloud | Where-Object { & $recent $_.id 1500 })
    @(
        & $step 'portal-deployed' 'Portal deployed' $(if ($null -eq $PortalOk) { 'unknown' } elseif ($PortalOk) { 'ok' } else { 'missing' }) 'customer' $(if ($null -eq $PortalOk) { 'portal address not known to the watcher' } elseif ($PortalOk) { 'the portal answers with its Entra sign-in' } else { 'the portal does not answer' })
        & $step 'job-list' 'Job list in storage' $(if ($jobs.Count) { 'ok' } else { 'missing' }) 'customer' "$($jobs.Count) job(s) in the list"
        & $step 'updater-deployed' 'Updater cloud job' $(if (& $recent 'sit-updater' 35) { 'ok' } else { 'missing' }) 'updater' 'the updater ran in the last 35 min (it runs every 15 min)'
        & $step 'watcher-deployed' 'Watcher cloud job' 'ok' 'customer' 'this report comes from the watcher'
        & $step 'mail-sender' 'Alert mail sender' $mail[0] 'customer' $mail[1]
        & $step 'agent-enrolled' 'At least one server enrolled' $(if ($okAgents) { 'ok' } else { 'missing' }) 'customer' "$($okAgents.Count) server agent(s) reported in the last 24 h"
        & $step 'first-job' 'At least one active job' $(if (@($jobs | Where-Object enabled).Count) { 'ok' } else { 'missing' }) 'customer' "$(@($jobs | Where-Object enabled).Count) active job(s)"
        # SUPPORT-LINK-1 (owner 2026-11-10): the customer sees it as the "Invardia support link", never an "uplink" (an MSP link)
        & $step 'uplink-key' 'Invardia support link' 'ok' 'support-app' "Sends ScheduleIT's health and run results to Invardia support, so support can see problems and updates can roll out"
        & $step 'cloud-jobs' 'Cloud jobs' $(if (-not $cloud) { 'n/a' } elseif ($cloudRan.Count -eq $cloud.Count) { 'ok' } else { 'missing' }) 'customer' $(if (-not $cloud) { 'no cloud jobs used' } else { "$($cloudRan.Count) of $($cloud.Count) active cloud job(s) ran in the last 25 h" })
        # 1.2.31 (f): the image patch job's self-update from a signed release (releases/imagepatch-self.json, written by the
        # updater from the job's record) - only once an install has one. ok = updated and read back; a failed or rolled-back one
        # is 'missing' (the framework's states have no 'failed'), the reason in the detail; still running = unknown
        if ($ImagePatchSelf -and "$($ImagePatchSelf.state)") { Get-SitImagePatchSelfStep -Self $ImagePatchSelf -At $at }
        # RING0-REAL-IMAGES-1 (c) (1.2.48, Invardia 2026-12-12): images-follow - on, or "waiting - image job <version>" (pointer-first
        # meanwhile); only at a customer install whose updater wrote releases/images-follow.json
        if ($ImagesFollow -and "$($ImagesFollow.line)") { Get-SitImagesFollowStep -State $ImagesFollow -At $at }
        # 1.2.33 (RIGHTS-1.8, SEC-10, SQL-ADMIN-GROUP G5a): live-rights-<role> per identity, keyvault-purge-protection,
        # keyvault-secrets-only, sql-admin-group - one live-rights (unknown) until the updater's first daily read
        if ($WithLiveRights) { Get-SitLiveRightsSteps -State $LiveRights -NowUtc $NowUtc }
    )
}
# the setup catalogue's steps (support/setup-catalog.json 'steps', which Invardia stores): the setup report's getStarted may
# name ONLY these - an unknown step refuses the whole report (Invardia setup.ts). A test keeps the list equal to the file.
$script:SitSetupCatalogSteps = @('portal-deployed', 'job-list', 'updater-deployed', 'watcher-deployed', 'mail-sender', 'agent-enrolled', 'first-job', 'uplink-key', 'cloud-jobs')
function Get-SitSetupCatalogSteps { @($script:SitSetupCatalogSteps) }
function Get-SitImagePatchSelfStep {
    # the setupStep image-patch-self (pure; heartbeat setupSteps shape, since 1.2.31) from releases/imagepatch-self.json
    param([Parameter(Mandatory)]$Self, [Parameter(Mandatory)][string]$At)
    $st = "$($Self.state)"; $why = $(if ("$($Self.why)" -and "$($Self.why)" -ne '-') { " - $($Self.why)" } else { '' })
    $d = switch ($st) { 'ok' { "self-update to $($Self.commit) (release sequence $($Self.sequence)) read back$why" } 'started' { "self-update to $($Self.commit) (release sequence $($Self.sequence)) started $($Self.atUtc)" } default { "self-update to $($Self.commit) (release sequence $($Self.sequence)) $(if ($st -eq 'rolledback') { 'rolled back' } else { 'failed' })$why" } }
    $d = ConvertTo-SitRedactedText $d   # HEARTBEAT-SCHEMA-1: the why is error text
    [ordered]@{ key = 'image-patch-self'; title = 'Image patch job updates itself'; state = $(switch ($st) { 'ok' { 'ok' } 'started' { 'unknown' } default { 'missing' } }); how = 'updater'; since = '1.2.31'; checkedAt = $At
        detail = $(if ($d.Length -gt 200) { $d.Substring(0, 200) } else { $d }) }
}
function Get-SitAuthDenial([string]$Text) {
    # the first line of a log that says an identity was REFUSED a right (Azure RBAC, Graph, Storage, Key Vault, SQL, AD);
    # $null when none. Used on FAILED runs only (a job may log an expected 403, e.g. the watcher's mail-scope self-check).
    foreach ($l in ($Text -split "`r?`n")) {
        if ($l -match 'AuthorizationFailed|AuthorizationPermissionMismatch|Authorization_RequestDenied|Insufficient privileges|InsufficientAccountPermissions|does not have authorization|\b(401|403)\b[^\r\n]{0,40}(Unauthorized|Forbidden)|\bForbidden\b|Access is denied|permission was denied') {
            $t = ($l -replace '\s+', ' ').Trim(); return $t.Substring(0, [math]::Min(160, $t.Length))
        }
    }
    $null
}
# identity-permissions window (framework UPLINK-SETUP, Invardia 2026-12-08, asked by ScheduleIT): a job is judged by its last
# good run within 2x ITS OWN schedule interval, never more than 8 days; never less than the 24 h of the 2026-11-20 ruling (a
# job every 10 min is not judged on its last 20 min). A job without planned runs (manual, queue) keeps the 24 h.
$script:SitRightsWindowMinHours = 24
$script:SitRightsWindowMaxHours = 192   # 8 days
function Get-SitRightsWindowHours {
    <# Pure. The hours within which -Job's last good run proves its identity's rights: 2x the LONGEST gap between its next 8
       planned runs (so a weekday job covers its weekend, a weekly job its week), at least 24, at most 192 (8 days).
       No schedule / manual / no planned run = 24. -NowUtc is turned into the schedule's wall clock (-TimeZone). #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Job, [System.Collections.IDictionary]$List, [datetime]$NowUtc = [datetime]::UtcNow, [string]$TimeZone = 'Europe/Copenhagen')
    $min = $script:SitRightsWindowMinHours; $max = $script:SitRightsWindowMaxHours
    if (-not ($Job.Contains('schedule') -and $Job.schedule -is [hashtable]) -or "$($Job.schedule.type)" -in '', 'manual') { return $min }
    $tz = try { [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone) } catch { [TimeZoneInfo]::FindSystemTimeZoneById('Romance Standard Time') }
    $from = [TimeZoneInfo]::ConvertTimeFromUtc($NowUtc.ToUniversalTime(), $tz)
    $cal = if ($List -is [hashtable]) { Get-SitJobCalendar $Job $List } else { $null }
    $next = @(Get-SitNextRuns -Schedule $Job.schedule -From $from -Count 8 -Calendar $cal | ForEach-Object { $_ })
    if ($next.Count -lt 2) { return $(if ($next.Count -eq 1) { $max } else { $min }) }   # one planned run in 800 days: rarer than 8 days
    $gap = 0; for ($i = 1; $i -lt $next.Count; $i++) { $gap = [math]::Max($gap, ($next[$i] - $next[$i - 1]).TotalHours) }
    [math]::Min($max, [math]::Max($min, 2 * $gap))
}
function Get-SitRightsJobWindows {
    # the identity check's active jobs (internal): { Jobs = id -> job; List; NowUtc; Cache } for Get-SitRightsJobWindow
    param([System.Collections.IDictionary]$List, [datetime]$NowUtc)
    $byId = @{}; foreach ($j in @($List.jobs | Where-Object { $_ -and $_.enabled })) { $byId[[string]$j.id] = $j }
    @{ Jobs = $byId; List = $List; NowUtc = $NowUtc; Cache = @{} }
}
function Get-SitRightsJobWindow($W, [string]$Id) {
    # one job's window from Get-SitRightsJobWindows, computed once (asked only for a run older than 24 h)
    if (-not $W.Cache.ContainsKey($Id)) {
        $W.Cache[$Id] = if ($W.Jobs.ContainsKey($Id) -and $W.Jobs[$Id] -is [System.Collections.IDictionary]) { Get-SitRightsWindowHours -Job $W.Jobs[$Id] -List $W.List -NowUtc $W.NowUtc } else { $script:SitRightsWindowMinHours }
    }
    $W.Cache[$Id]
}
function Get-SitRightsProbeRuns {
    # per active job (plus the system jobs): its LATEST finished run within that job's window (Get-SitRightsWindowHours; 24 h
    # for a system job) when that run FAILED - the runs whose log the watcher reads for an authorization refusal
    # (Get-SitAuthDenial)
    param([hashtable]$List, [object[]]$Runs = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $w = Get-SitRightsJobWindows -List $List -NowUtc $NowUtc
    $ids = @(@($w.Jobs.Keys) + $script:SitSystemJobs | Select-Object -Unique)
    foreach ($g in ($Runs | Where-Object { $_.JobId -in $ids -and $_.Status -ne 'Running' -and $_.EndUtc } | Group-Object JobId)) {
        $last = $g.Group | Sort-Object { ConvertTo-SitUtc $_.StartUtc } | Select-Object -Last 1
        if ($last.Status -ne 'Failed') { continue }
        $age = ($NowUtc - (ConvertTo-SitUtc $last.EndUtc)).TotalHours
        if ($age -le $script:SitRightsWindowMinHours -or ($w.Jobs.ContainsKey([string]$g.Name) -and $age -le (Get-SitRightsJobWindow $w ([string]$g.Name)))) { $last }
    }
}
function Get-SitRightsHistoryJobs {
    <# Pure. The active jobs whose older runs the watcher must read for the identity check: no finished run in -Runs (the
       watcher's last ~2 days) and a window over 24 h (a weekly / monthly job between its runs). At most -Max. #>
    param([hashtable]$List, [object[]]$Runs = @(), [datetime]$NowUtc = [datetime]::UtcNow, [int]$Max = 20)
    $w = Get-SitRightsJobWindows -List $List -NowUtc $NowUtc
    $ran = @{}; foreach ($r in $Runs) { if ($r.Status -ne 'Running' -and $r.EndUtc) { $ran[[string]$r.JobId] = $true } }
    @($w.Jobs.Keys | Sort-Object | Where-Object { -not $ran.ContainsKey($_) -and $_ -notmatch "'" -and (Get-SitRightsJobWindow $w $_) -gt $script:SitRightsWindowMinHours } | Select-Object -First $Max)
}
function Get-SitIdentityRightsState {
    # control identity-permissions (framework §8.7 UPLINK-SETUP; Invardia 2026-11-20 option A, window 2026-12-08): proven FROM
    # USE, no right to read rights. A unit = one identity: each active cloud job + the updater + the watcher (one identity per
    # cloud job), and 'host' (the servers' identities, every local job). wrong = a job's latest failed run within its window
    # was refused a right; ok = EVERY unit had a good run within the window of the job that ran (Get-SitRightsWindowHours: 2x
    # the job's schedule interval, 24 h .. 8 days; 24 h for the system jobs); otherwise unknown - a job that never ran is never
    # ok. Too MANY rights is Invardia's daily RIGHTS-1 audit, not this check.
    param([hashtable]$List, [object[]]$Runs = @(), [hashtable]$AuthDenied = @{}, [datetime]$NowUtc = [datetime]::UtcNow)
    $w = Get-SitRightsJobWindows -List $List -NowUtc $NowUtc
    $unitOf = @{}; foreach ($j in $w.Jobs.Values) { $unitOf[[string]$j.id] = if ($j.runner -eq 'cloud') { [string]$j.id } else { 'host' } }
    foreach ($s in $script:SitSystemJobs) {
        if ($s -in $script:SitEventJobs -and -not @($Runs | Where-Object { $_.JobId -eq $s -and $_.EndUtc -and ($NowUtc - (ConvertTo-SitUtc $_.EndUtc)).TotalHours -le 24 })) { continue }
        $unitOf[$s] = $s
    }
    $units = @($unitOf.Values | Sort-Object -Unique)
    $denied = @(Get-SitRightsProbeRuns -List $List -Runs $Runs -NowUtc $NowUtc | Where-Object { $AuthDenied.ContainsKey([string]$_.RowKey) })
    if ($denied) { return [ordered]@{ state = 'wrong'; detail = (ConvertTo-SitRedactedText "$($denied[0].JobId) was refused a right: $($AuthDenied[[string]$denied[0].RowKey])") } }
    $good = @{}
    foreach ($r in @($Runs | Where-Object { $unitOf.ContainsKey([string]$_.JobId) -and $_.Status -in 'Succeeded', 'Warning' -and $_.EndUtc })) {
        $id = [string]$r.JobId; $u = $unitOf[$id]
        if ($good.ContainsKey($u)) { continue }
        $age = ($NowUtc - (ConvertTo-SitUtc $r.EndUtc)).TotalHours
        if ($age -le $script:SitRightsWindowMinHours -or ($w.Jobs.ContainsKey($id) -and $age -le (Get-SitRightsJobWindow $w $id))) { $good[$u] = $true }
    }
    $none = @($units | Where-Object { -not $good.ContainsKey($_) })
    if (-not $none) { [ordered]@{ state = 'ok'; detail = "all $($units.Count) identities had a good run within their job's window (2x its schedule, 24 h .. 8 days)" } }
    else { [ordered]@{ state = 'unknown'; detail = "no good run within the job's window (2x its schedule, 24 h .. 8 days) for: $($none -join ', ')" } }
}
function Update-SitSchema {
    # The updater on every release (framework §12.23 P4 / P9): when deploy/sql/001-schema.sql or grants.json changed
    # (their hash vs the 'sit_schema' extended property on schema sit), apply the idempotent schema (DDL on schema sit)
    # and every OBJECT grant through the signed sit.usp_ApplyGrant. Database-level grants stay admin-only.
    param([Parameter(Mandatory)][string]$SqlDir, [hashtable]$Auth = @{ Kind = 'Auto' }, [switch]$Force)
    $schema = Get-Content (Join-Path $SqlDir '001-schema.sql') -Raw; $gtext = Get-Content (Join-Path $SqlDir 'grants.json') -Raw
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($schema -replace "`r", '') + '|' + ($gtext -replace "`r", '')))).Substring(0, 16).ToLowerInvariant()
    $have = @(Invoke-SitSql -Auth $Auth -Query "SELECT CAST(value AS nvarchar(64)) AS v FROM sys.extended_properties WHERE class = 3 AND major_id = SCHEMA_ID('sit') AND name = 'sit_schema'")
    if (-not $Force -and $have -and $have[0].v -eq $hash) { return "schema $hash already applied" }
    # snapshot every object grant / deny in sit BEFORE the DDL and diff it after (Invardia 2026-11-27, the 2026-11-20
    # lesson: one DDL statement can drop grants silently) - a lost grant fails the update and names it
    $grantsQuery = "SELECT CAST(p.state AS nvarchar(2)) COLLATE DATABASE_DEFAULT + N'|' + CAST(p.permission_name AS nvarchar(128)) COLLATE DATABASE_DEFAULT + N'|' + CAST(o.name AS nvarchar(128)) COLLATE DATABASE_DEFAULT + N'|' + CAST(USER_NAME(p.grantee_principal_id) AS nvarchar(128)) COLLATE DATABASE_DEFAULT AS g FROM sys.database_permissions p JOIN sys.objects o ON o.object_id = p.major_id WHERE p.class = 1 AND p.minor_id = 0 AND o.schema_id = SCHEMA_ID('sit')"
    # the signed sit.usp_ListGrants (003) sees EVERY grant; without it the updater sees only its own (Invardia option b)
    $full = [bool]@(Invoke-SitSql -Auth $Auth -Query "SELECT OBJECT_ID('sit.usp_ListGrants') AS id")[0].id
    if ($full) { $grantsQuery = 'EXEC sit.usp_ListGrants' }
    $before = @(Invoke-SitSql -Auth $Auth -Query $grantsQuery | ForEach-Object { $_.g })
    foreach ($b in ($schema -split '(?m)^\s*GO\s*$')) { if ($b.Trim()) { Invoke-SitSql -NonQuery -Auth $Auth -Query $b | Out-Null } }
    $n = 0; $g = $gtext | ConvertFrom-Json
    # a role that does not exist yet (a NEW identity: CREATE ROLE / USER is the admin's step, Invardia's Support app) is
    # skipped and reported - and the hash is then NOT recorded, so the grants are applied by itself once the admin has acted
    # the signed procedure decides: its refusal 50011 ('grantee must be one of ScheduleIT's own roles') = the role is not
    # created / allowed yet -> that role is skipped; any other error still fails the update
    $skipped = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $g.objects.PSObject.Properties) {
        foreach ($line in @($r.Value)) {
            if ($line -notmatch '^\s*([A-Z, ]+)\s+ON\s+sit\.([A-Za-z0-9_]+)\s*$') { throw "grants.json: '$line' is not '<PERMS> ON sit.<object>'" }
            $obj = $Matches[2]
            foreach ($perm in ($Matches[1] -split ',' | ForEach-Object Trim | Where-Object { $_ })) {
                if ($r.Name -in $skipped) { continue }
                try { Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ r = $r.Name; p = $perm; o = $obj } -Query 'EXEC sit.usp_ApplyGrant @role = @r, @permission = @p, @object = @o' | Out-Null; $n++ }
                catch { if ("$_" -match 'grantee must be one of') { $skipped.Add($r.Name) } else { throw } }
            }
        }
    }
    $after = @(Invoke-SitSql -Auth $Auth -Query $grantsQuery | ForEach-Object { $_.g })
    $lost = @($before | Where-Object { $_ -notin $after })
    if ($lost) { throw "schema update LOST $($lost.Count) grant(s) (state|permission|object|grantee): $($lost -join ', ')" }
    $added = @($after | Where-Object { $_ -notin $before }).Count
    if ($skipped) { return "schema applied, $n object grant(s); role(s) not created yet (admin step): $($skipped -join ', ') - will retry" }
    $verb = if ($have) { 'sp_updateextendedproperty' } else { 'sp_addextendedproperty' }
    Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ h = $hash } -Query "DECLARE @v sql_variant = CAST(@h AS nvarchar(64)); EXEC sys.$verb @name = N'sit_schema', @value = @v, @level0type = N'SCHEMA', @level0name = N'sit'" | Out-Null
    "schema $hash applied ($n object grant(s); grants before $($before.Count), after $($after.Count), new $added, lost 0 - $(if ($full) { 'full list' } else { 'only the grants the updater can see' }))"
}
function Test-SitSetupReportOn {
    # 1.2.32 (UPLINK-SETUP, framework §8.7 "Customer consent": default ON for Pro identified installs, like the heartbeat):
    # the watcher sends Kind 'setup' unless it is switched OFF. -Setting = SIT_SETUP_REPORT ('off' = off; '' / missing / 'on'
    # / anything else = on, so an install deployed before 1.2.32 starts sending with the 1.2.32 code, no redeploy). It never
    # goes where the heartbeat does not: the SAME identified gate (an install key - a Pro install, Community has none - and
    # SIT_INSTALL_ID).
    param([AllowEmptyString()][AllowNull()][string]$Setting = '', [AllowEmptyString()][AllowNull()][string]$UplinkKey = '', [AllowEmptyString()][AllowNull()][string]$InstallId = '')
    if (-not "$UplinkKey".Trim() -or -not "$InstallId".Trim()) { return $false }
    "$Setting".Trim() -ine 'off'
}
function Test-SitSetupReportDue {
    # Pure. 1.2.32 review round 1 (B3): is the setup report (re)sent this run? Once a UTC day and on every change of state:
    # sent when neither the last SENT report nor the last REFUSED one (a 4xx / 5xx / no answer) has this report's hash on
    # this day - a refused report is not resent every hour, only when its content or the day changes.
    # -Sent / -Refused: the watcher's alerts rows 'setupsent' / 'setuprefused' ({ Hash, Day }) or $null.
    param([Parameter(Mandatory)][string]$Hash, [Parameter(Mandatory)][string]$Day, $Sent, $Refused)
    foreach ($r in $Sent, $Refused) { if ($r -and "$($r.Hash)" -eq $Hash -and "$($r.Day)" -eq $Day) { return $false } }
    $true
}
function Test-SitSetupBaseDue {
    # Pure. 1.2.35 review round 1 (B 2): may a setup report be due? Yes on a new UTC day (nothing sent or refused today) or
    # when the report built from the runs already read (-BaseHash) differs from the one recorded with today's sent / refused
    # report - only then does the watcher read a weekly / monthly job's older runs. -Sent / -Refused: { Hash; BaseHash; Day }.
    param([Parameter(Mandatory)][string]$BaseHash, [Parameter(Mandatory)][string]$Day, $Sent, $Refused)
    foreach ($r in $Sent, $Refused) { if ($r -and "$($r.Day)" -eq $Day -and "$($r.BaseHash)" -eq $BaseHash) { return $false } }
    $true
}
function Get-SitSetupReportSetting {
    # Pure. 1.2.32 review round 1 (A4): the SIT_SETUP_REPORT value the cloud-jobs deploy writes on caj-sit-watcher. Until
    # the portal has its own setting, a deploy carries the install's current choice forward: -NoSetupReport = 'off';
    # -SetupReport = 'on'; otherwise the existing job's value is kept when it is 'off'; a new job or a missing / other value = 'on'.
    param([AllowEmptyString()][AllowNull()][string]$Existing = '', [switch]$SetupReport, [switch]$NoSetupReport)
    if ($NoSetupReport) { return 'off' }
    if ($SetupReport) { return 'on' }
    if ("$Existing".Trim() -ieq 'off') { 'off' } else { 'on' }
}
function Get-SitMailControls {
    <# Pure. The setup report's two mail controls (framework §8.7 UPLINK-SETUP; Invardia task 39809c69, ruling 2026-12-08):
         no alert sender configured   mail-sender unknown + value 'off' (no mail: neutral at Invardia - ONLY mail-sender may
                                      carry 'off'; 'off' on any other control rejects the whole report);
                                      mail-restriction unknown + reasonClass 'not-applicable' (neutral while mail is off)
         a sender, no mail-check mailbox (MailScopeProbe)  mail-restriction missing (the scope can never be proven)
         a sender + a mailbox, no scope check recorded yet (a fresh install)  unknown + 'not-run-yet'
         verified = ok, failed = wrong; a check that ran but could not decide (not-verified / not-allowed) = unknown + 'read-failed'
       mail-sender with a sender: the setup step's state (ok = ok, missing = wrong - the last mail failed or no sender can be
       used yet - otherwise unknown, e.g. no mail sent yet). -ScopeState: the recorded scope check of THIS sender ('' = none).
       value on mail-restriction: the catalogue's enum (verified | not-verified | failed), none while mail is off.
       alert-recipients (REQUIREMENTS ALERT-RECIPIENTS-MAIL-OFF, Invardia setup.ts MAIL_DEPENDENT_CONTROLS 2026-12-08): while
       mail is off unknown + reasonClass 'not-applicable' (neutral: nobody to alert is no gap when no mail goes out);
       with a sender ok when -AlertTo names a recipient, else missing. Never a value. #>
    param([AllowEmptyString()][AllowNull()][string]$AlertFrom = '', [AllowEmptyString()][AllowNull()][string]$MailProbe = '',
        [AllowEmptyString()][AllowNull()][string]$ScopeState = '', [AllowEmptyString()][AllowNull()][string]$SenderStep = '',
        [AllowEmptyCollection()][AllowNull()][string[]]$AlertTo = @())
    $one = { param($s, $v, $rc) [ordered]@{ state = $s; value = $v; reasonClass = $rc } }
    if (-not "$AlertFrom".Trim()) {
        return [ordered]@{ Sender = (& $one 'unknown' 'off' $null); Restriction = (& $one 'unknown' $null 'not-applicable'); Recipients = (& $one 'unknown' $null 'not-applicable') }
    }
    $recipients = & $one $(if (@($AlertTo | Where-Object { "$_".Trim() }).Count) { 'ok' } else { 'missing' }) $null $null
    $sender = & $one $(switch ("$SenderStep") { 'ok' { 'ok' } 'missing' { 'wrong' } default { 'unknown' } }) $null $null
    $st = "$ScopeState".Trim().ToLowerInvariant()
    $restriction = if (-not "$MailProbe".Trim()) { & $one 'missing' 'not-verified' $null }
        elseif ($st -eq 'verified') { & $one 'ok' 'verified' $null }
        elseif ($st -eq 'failed') { & $one 'wrong' 'failed' $null }
        elseif (-not $st) { & $one 'unknown' 'not-verified' 'not-run-yet' }
        else { & $one 'unknown' 'not-verified' 'read-failed' }
    [ordered]@{ Sender = $sender; Restriction = $restriction; Recipients = $recipients }
}
function New-SitSetupReport {
    # Kind 'setup' (framework §8.7): getStarted (from the SAME setup steps the Health page shows) + EVERY control of
    # support/setup-catalog.json, each state ok | missing | wrong | unknown (unknown = could not check, never left out).
    param([Parameter(Mandatory)][hashtable]$Install, [object[]]$Steps = @(), [object[]]$Runs = @(), [object[]]$Agents = @(), [hashtable]$List,
        [string[]]$AlertTo = @(), [AllowEmptyString()][AllowNull()][string]$MailRestriction = '', [string]$LatestAgent,
        # UPLINK-SETUP mail controls (Invardia task 39809c69, ruling 2026-12-08; Get-SitMailControls): the CONFIGURED alert
        # sender (the portal's / install's sender, verified or not; '' = none) and the mail-check mailbox (MailScopeProbe)
        [AllowEmptyString()][AllowNull()][string]$AlertFrom = '', [AllowEmptyString()][AllowNull()][string]$MailProbe = '', [bool]$SqlStore = $true, [hashtable]$AuthDenied = @{}, [datetime]$NowUtc = [datetime]::UtcNow,
        [string[]]$OnDemandHosts = @(),   # on-demand test servers (Get-SitOnDemandHosts): offline is not "silent" for them
        # 1.2.33: the updater's daily rights check (releases/live-rights-state.json): the permissions { expected, missing,
        # extra } + missingIds block from a fresh full read, and - only with -SendFindings (Test-SitSetupFindingsOn: on unless
        # SIT_SETUP_FINDINGS is 'off'; Invardia stored the catalogue's finding ids, back office 1.0.1671) - its findings
        $LiveRights, [switch]$SendFindings,
        # UPLINK-SETUP 2026-12-08: the runs identity-permissions is judged from - -Runs plus the older runs of the weekly /
        # monthly jobs (Get-SitRightsHistoryJobs); not given = -Runs
        [object[]]$RightsRuns = $null,
        # ENDPOINTS (framework §8.9, 1.2.48): ConvertTo-SitHeartbeatEndpoints' { endpoints; resourceGroup } - each key only when known
        [System.Collections.IDictionary]$Endpoints = $null)
    $at = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    if ($null -eq $RightsRuns) { $RightsRuns = $Runs }
    $req = @{ 'cloud-jobs' = $false }
    # getStarted: the catalogue's steps only (an unknown step refuses the whole report - Invardia setup.ts); the heartbeat's
    # other steps (image-patch-self, live-rights-*, keyvault-*, sql-admin-group) go in the heartbeat's setupSteps
    $gs = @($Steps | Where-Object { "$($_.key)" -in $script:SitSetupCatalogSteps } | ForEach-Object { [ordered]@{ step = $_.key; required = $(if ($req.ContainsKey($_.key)) { $req[$_.key] } else { $true }); state = $(switch ($_.state) { 'ok' { 'done' } 'n/a' { 'skipped' } 'missing' { 'open' } default { 'open' } }); sinceUtc = $at } })
    $stepState = @{}; foreach ($s in $Steps) { $stepState[$s.key] = $s.state }
    $recent = { param($id, $min) @($Runs | Where-Object { $_.JobId -eq $id -and ($NowUtc - (ConvertTo-SitUtc $_.StartUtc)).TotalMinutes -le $min }).Count -gt 0 }
    $user = @($Runs | Where-Object { $_.JobId -notin $script:SitSystemJobs })
    # last-run-24h ("the scheduler works end to end"): judged from the customer's OWN jobs. An install with no enabled job of
    # its own (a new customer who has configured none - owner 2026-12-11: "they have not configured any", "so it is by
    # design") is judged from ScheduleIT's own scheduled jobs instead (the updater / watcher run every 15 min through the
    # same scheduler), never a red "missing" for an empty job list.
    $noOwnJobs = $List -and -not @(@($List['jobs']) | Where-Object { $_ -and (Get-SitRowValue $_ 'enabled') -and "$(Get-SitRowValue $_ 'id')" -notin $script:SitSystemJobs }).Count
    $dayRuns = if ($noOwnJobs) { @($Runs | Where-Object { $_.JobId -in $script:SitSystemJobs }) } else { $user }
    $okDay = @($dayRuns | Where-Object { $_.Status -in 'Succeeded', 'Warning' -and $_.EndUtc -and ($NowUtc - (ConvertTo-SitUtc $_.EndUtc)).TotalHours -le 24 }).Count
    $failing = 0
    foreach ($g in ($user | Where-Object Status -ne 'Running' | Group-Object JobId)) { $last = $g.Group | Sort-Object { ConvertTo-SitUtc $_.StartUtc } | Select-Object -Last 1; if ($last.Status -in 'Failed', 'Refused', 'TimedOut', 'Blocked') { $failing++ } }
    $activeAgents = @($Agents | Where-Object { -not ($_.PSObject.Properties['Paused'] -and $_.Paused) })
    # an on-demand test server (flagged on its hosts row by a SuperAdmin) is offline until needed: not stale
    $od = @($OnDemandHosts | ForEach-Object { "$_".ToLowerInvariant() })
    $stale = @($activeAgents | Where-Object { "$($_.RowKey)".ToLowerInvariant() -notin $od } | Where-Object { -not $_.HeartbeatUtc -or ($NowUtc - (ConvertTo-SitUtc $_.HeartbeatUtc)).TotalMinutes -gt 5 }).Count
    $oldAgent = if ($LatestAgent) { @($activeAgents | Where-Object { $_.PSObject.Properties['AgentVersion'] -and "$($_.AgentVersion)".Trim() -and "$($_.AgentVersion)".Trim() -ne $LatestAgent }).Count } else { -1 }
    # reasonClass (framework §8.7 CONTROL-REASON-CLASS, Invardia setup.ts): only with state 'unknown' - any other state with one
    # rejects the WHOLE report, so it is dropped there
    $c = { param($id, $state, $value, $rc) $o = [ordered]@{ id = $id; state = $state; sinceUtc = $at }; if ($null -ne $value) { $o.value = [string]$value }; if ($rc -and $state -eq 'unknown') { $o.reasonClass = [string]$rc }; $o }
    $mc = Get-SitMailControls -AlertFrom $AlertFrom -MailProbe $MailProbe -ScopeState $MailRestriction -SenderStep "$($stepState['mail-sender'])" -AlertTo $AlertTo
    $upd = & $recent 'sit-updater' 35   # it runs every 15 min (owner 2026-11-24); one missed run is not a red control
    $controls = @(
        & $c 'updater-deployed' $(if ($upd) { 'ok' } else { 'missing' }) $null
        & $c 'updater-schedule' $(if ($upd) { 'ok' } else { 'wrong' }) $(if ($upd) { 'enabled' } else { 'disabled' })
        & $c 'update-ring' 'ok' ([string]$Install.Ring)
        & $c 'uplink-key' 'ok' $null
        & $c 'licence-valid' 'ok' 'not-required'
        & $c 'mail-sender' $mc.Sender.state $mc.Sender.value $mc.Sender.reasonClass
        & $c 'mail-restriction' $mc.Restriction.state $mc.Restriction.value $mc.Restriction.reasonClass
        & $c 'alert-recipients' $mc.Recipients.state $null $mc.Recipients.reasonClass   # unknown + not-applicable while mail is off (ALERT-RECIPIENTS-MAIL-OFF)
        & $c 'identity-permissions' (Get-SitIdentityRightsState -List $List -Runs $RightsRuns -AuthDenied $AuthDenied -NowUtc $NowUtc).state $null   # proven from use (option A)
        & $c 'last-run-24h' $(if ($okDay) { 'ok' } else { 'missing' }) $null
        & $c 'agents-reporting' $(if (-not $activeAgents) { 'missing' } elseif ($stale) { 'wrong' } else { 'ok' }) $null
        & $c 'agent-version' $(if ($oldAgent -lt 0) { 'unknown' } elseif ($oldAgent) { 'wrong' } else { 'ok' }) $null
        & $c 'backup-configured' $(if ($SqlStore) { 'ok' } else { 'unknown' }) $(if ($SqlStore) { 'pitr' })
        & $c 'failing-jobs' $(if ($failing) { 'wrong' } else { 'ok' }) $null   # a value only on an enum control (Invardia setup.ts)
    )
    # a setup report carries NO install identity (Invardia SETUP_FIELDS: the key names the install; 2026-11-20 422 on
    # InstallId / ClaimedTenantId / EnvironmentName)
    $r = Get-SitUplinkEnvelope 'setup' $Install
    foreach ($k in 'InstallId', 'ClaimedTenantId', 'EnvironmentName') { $r.Remove($k) }
    $r.getStarted = $gs; $r.controls = $controls
    $r.findings = @(if ($SendFindings) { Get-SitLiveRightsFindings -State $LiveRights -NowUtc $NowUtc })
    $perm = Get-SitLiveRightsPermissions -State $LiveRights -NowUtc $NowUtc
    if ($perm) { $r.permissions = $perm.permissions; $r.missingIds = @($perm.missingIds) }
    if ($Endpoints) { foreach ($k in 'endpoints', 'resourceGroup') { if ($Endpoints.Contains($k) -and $Endpoints[$k]) { $r[$k] = $Endpoints[$k] } } }
    $r
}
function Get-SitSqlHealth {
    # heartbeat Database { tier, dtu, maxSizeMb, usedMb, peakLogWritePct1h, minutesAtLimit1h } (SI's shape, §8.10 / §8.17).
    # A part that cannot be read is LEFT OUT (never 0): the resource stats need VIEW DATABASE STATE.
    param([hashtable]$Auth = @{ Kind = 'Auto' })
    if (-not (Test-SitSqlStore)) { return $null }
    $d = [ordered]@{}
    try {
        $r = @(Invoke-SitSql -Auth $Auth -Query "SELECT CAST(DATABASEPROPERTYEX(DB_NAME(), 'ServiceObjective') AS nvarchar(40)) AS tier, CAST(DATABASEPROPERTYEX(DB_NAME(), 'MaxSizeInBytes') AS bigint) / 1048576 AS maxMb, (SELECT SUM(CAST(FILEPROPERTY(name, 'SpaceUsed') AS bigint)) * 8 / 1024 FROM sys.database_files WHERE type = 0) AS usedMb")[0]
        if ($r.tier) { $d.tier = [string]$r.tier; $dtu = @{ Basic = 5; S0 = 10; S1 = 20; S2 = 50; S3 = 100; S4 = 200; S6 = 400; S7 = 800; S9 = 1600; S12 = 3000 }[[string]$r.tier]; if ($dtu) { $d.dtu = $dtu } }
        if ([long]$r.maxMb -gt 0) { $d.maxSizeMb = [long]$r.maxMb }
        if ($null -ne $r.usedMb -and [long]$r.usedMb -gt 0) { $d.usedMb = [long]$r.usedMb }
    } catch { }
    try {
        # sys.dm_db_resource_stats: one row per 15 s for the last hour
        $s = @(Invoke-SitSql -Auth $Auth -Query "SELECT CAST(ROUND(MAX(avg_log_write_percent), 0) AS int) AS peakLog, SUM(CASE WHEN avg_cpu_percent >= 99 OR avg_data_io_percent >= 99 OR avg_log_write_percent >= 99 THEN 1 ELSE 0 END) AS atLimit15s FROM sys.dm_db_resource_stats WHERE end_time > DATEADD(hour, -1, SYSUTCDATETIME())")[0]
        if ($null -ne $s.peakLog) { $d.peakLogWritePct1h = [int]$s.peakLog; $d.minutesAtLimit1h = [int][math]::Floor([int]$s.atLimit15s / 4) }
    } catch { }
    # SQL-STATS-PROOF (framework HEARTBEAT-FIELDS Database row + §12.27, 1.2.33): statsAsync / statsStalePct /
    # statsRefreshedUtc. Each is LEFT OUT when it cannot be read - never 0, never a share of only the tables the caller sees.
    # The two statistics keys come from sitstats.usp_DatabaseStats when it is there (owner decision d7f82991, Get-SitSqlStatsFields).
    foreach ($k in (Get-SitSqlStatsFields -Query { param($s) Invoke-SitSql -Auth $Auth -Query $s }).GetEnumerator()) { $d[$k.Key] = $k.Value }
    if ($d.Count) { $d } else { $null }
}
function Get-SitDatabaseStatsCall {
    <# Pure. The one statement that runs sitstats.usp_DatabaseStats (deploy/sql/005-database-stats.sql, owner decision d7f82991).
       OBJECT_ID is NULL when the procedure is not there OR the caller holds no right on it: then no row, nothing sent. #>
    "IF OBJECT_ID(N'sitstats.usp_DatabaseStats', N'P') IS NOT NULL EXEC sitstats.usp_DatabaseStats;"
}
function ConvertFrom-SitDatabaseStatsRow {
    <# Pure. statsStalePct (whole 0..100) and statsRefreshedUtc (yyyy-MM-ddTHH:mm:ssZ) from the ONE row of
       sitstats.usp_DatabaseStats, in Invardia's validator shape. A NULL / out-of-range / malformed value is LEFT OUT (never 0). #>
    param($Row)
    $o = [ordered]@{}
    if (-not $Row) { return $o }
    $v = { param($n) if ($Row -is [System.Collections.IDictionary]) { $Row[$n] } else { $p = $Row.PSObject.Properties[$n]; if ($p) { $p.Value } } }
    $p = & $v 'statsStalePct'; $i = 0
    if ($null -ne $p -and $p -isnot [DBNull] -and [int]::TryParse("$p", [ref]$i) -and $i -ge 0 -and $i -le 100) { $o.statsStalePct = $i }
    $r = & $v 'statsRefreshedUtc'
    if ($r -is [datetime]) { $o.statsRefreshedUtc = [datetime]::SpecifyKind($r, 'Utc').ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
    elseif ("$r" -match '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})Z?$') {
        $t = [datetime]::MinValue
        if ([datetime]::TryParseExact($Matches[1], 'yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$t)) { $o.statsRefreshedUtc = "$($Matches[1])Z" }
    }
    $o
}
function Get-SitSqlStatsFields {
    <# The SQL-STATS keys of Database. -Query { param($sql) rows } runs one read-only statement on the caller's connection.
       1. statsAsync (and, for a database-wide reader only, the two statistics keys) from Get-SitSqlStatsQuery, as since l33a.
       2. sitstats.usp_DatabaseStats (owner decision d7f82991): when it runs, statsStalePct / statsRefreshedUtc are ITS values
          (a NULL there = left out). When it is not there or EXECUTE is refused (no row / an error), they stay as step 1 left
          them - for the watcher: left out, exactly as before the procedure. statsAsync is never taken from it. Never throws. #>
    param([Parameter(Mandatory)][scriptblock]$Query)
    $o = [ordered]@{}
    try { foreach ($k in (ConvertTo-SitSqlStatsFields -Facts (@(& $Query (Get-SitSqlStatsQuery))[0])).GetEnumerator()) { $o[$k.Key] = $k.Value } } catch { }
    $row = $null
    try { $row = @(& $Query (Get-SitDatabaseStatsCall)) | Where-Object { $null -ne $_ } | Select-Object -First 1 } catch { $row = $null }
    if ($null -ne $row) {
        foreach ($k in 'statsStalePct', 'statsRefreshedUtc') { $o.Remove($k) }
        foreach ($k in (ConvertFrom-SitDatabaseStatsRow -Row $row).GetEnumerator()) { $o[$k.Key] = $k.Value }
    }
    $o
}
function Get-SitSqlStatsQuery {
    <# Pure. The ONE read of the three SQL-STATS keys (one row), read-only:
         statsAsync    sys.databases.is_auto_update_stats_async_on of DB_ID() (the database you are connected to is always
                       visible in sys.databases - no right needed);
         full          1 when the caller can read the statistics of EVERY user table of the database: SELECT on the
                       database, or db_owner / db_ddladmin. sys.dm_db_stats_properties answers only for a table the caller
                       may SELECT from or owns, and sys.stats lists only the tables it may see - so without a database-wide
                       read the share would be of the caller's own few tables (a guess). The watcher's role sit_watcher
                       holds SELECT on 6 tables and VIEW DATABASE STATE (deploy/sql/grants.json): full = 0 there today;
         statsTotal / statsReadable / statsStale / refreshedUtc   over ALL user-table statistics of the database, no
                       exclusions (Invardia 2026-12-08: until its validator takes Database.statsExcluded)
                       (sys.stats x sys.dm_db_stats_properties): readable = rows known (a statistic never built has none),
                       stale = modification_counter > rows * 20 / 100 + 500 (SQL integer division, framework §12.27 point 2,
                       the same rule PIM and EPS use), refreshedUtc = the newest last_updated (yyyy-MM-ddTHH:mm:ss, UTC on
                       Azure SQL). Read only when full = 1. #>
    @"
DECLARE @full int = CASE WHEN IS_ROLEMEMBER(N'db_owner') = 1 OR IS_ROLEMEMBER(N'db_ddladmin') = 1 OR HAS_PERMS_BY_NAME(NULL, N'DATABASE', N'SELECT') = 1 THEN 1 ELSE 0 END;
DECLARE @total int, @readable int, @stale int, @refreshed nvarchar(30);
IF @full = 1
    SELECT @total = COUNT(*), @readable = COUNT(sp.[rows]),
           @stale = SUM(CASE WHEN sp.[rows] IS NOT NULL AND sp.modification_counter > (sp.[rows] * 20 / 100) + 500 THEN 1 ELSE 0 END),
           @refreshed = CONVERT(nvarchar(30), MAX(sp.last_updated), 126)
    FROM sys.stats s
    JOIN sys.tables t ON t.object_id = s.object_id
    OUTER APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
    WHERE t.is_ms_shipped = 0;
SELECT (SELECT CAST(is_auto_update_stats_async_on AS int) FROM sys.databases WHERE database_id = DB_ID()) AS statsAsync,
       @full AS [full], @total AS statsTotal, @readable AS statsReadable, @stale AS statsStale, @refreshed AS refreshedUtc;
"@
}
# Invardia 2026-12-08: statsStalePct counts ALL user-table statistics until Invardia's validator takes Database.statsExcluded
# (an unknown field may refuse the heartbeat). The one exclusion this build knows - statistics never built (no rows, so they
# cannot be judged stale) left out of the denominator - is OFF: $false = the share is of every statistic. Turn it on only
# together with sending statsExcluded, once Invardia says its validator accepts it.
$script:SitStatsExcludeUnbuilt = $false
# LASTRUN-BY-VERSION (built 1.2.36, switched ON 1.2.37): the heartbeat's LastRunByVersion. Invardia 2026-12-08: live in
# their back office 1.0.1685, read by the KPI gate and the ring 0 proof; items WITHOUT steps (framework HEARTBEAT-FIELDS).
# $false = the field is absent from every heartbeat.
$script:SitHeartbeatLastRunByVersion = $true
function ConvertTo-SitStatsStalePct {
    <# Pure. statsStalePct = stale / counted (-Readable: every statistic, or the built ones when the exclusion is on) * 100 as a WHOLE number 0..100, a half rounded UP (12.5 -> 13), in decimal
       arithmetic - the same contract as PIM and EPS. $null (left out) when nothing is readable or the numbers do not add up:
       an unreadable database is never "0 % stale". #>
    param($Readable, $Stale)
    $r = 0L; $s = 0L
    if ($null -eq $Readable -or $Readable -is [DBNull] -or $null -eq $Stale -or $Stale -is [DBNull]) { return $null }
    if (-not [long]::TryParse("$Readable", [ref]$r) -or -not [long]::TryParse("$Stale", [ref]$s)) { return $null }
    if ($r -le 0 -or $s -lt 0 -or $s -gt $r) { return $null }
    [int][math]::Round((100 * [decimal]$s) / [decimal]$r, 0, [MidpointRounding]::AwayFromZero)
}
function ConvertTo-SitSqlStatsFields {
    <# Pure. The SQL-STATS keys of Database from one row of Get-SitSqlStatsQuery (-Facts): statsAsync (bool), statsStalePct
       (whole 0..100, ConvertTo-SitStatsStalePct) and statsRefreshedUtc (yyyy-MM-ddTHH:mm:ssZ) - in Invardia's validator
       shape (heartbeatstate.ts: soft bool / num 0..100 / iso). statsStalePct and statsRefreshedUtc only when the read covered
       every table (full = 1); each key left out when it was not read. #>
    param($Facts)
    $o = [ordered]@{}
    if (-not $Facts) { return $o }
    $v = { param($n) $p = $Facts.PSObject.Properties[$n]; if ($Facts -is [System.Collections.IDictionary]) { $Facts[$n] } elseif ($p) { $p.Value } }
    $a = & $v 'statsAsync'
    if ($null -ne $a -and $a -isnot [DBNull] -and "$a" -in '0', '1', 'True', 'False') { $o.statsAsync = "$a" -in '1', 'True' }
    if ("$(& $v 'full')" -ne '1') { return $o }
    $pct = ConvertTo-SitStatsStalePct -Readable (& $v $(if ($script:SitStatsExcludeUnbuilt) { 'statsReadable' } else { 'statsTotal' })) -Stale (& $v 'statsStale')
    if ($null -ne $pct) { $o.statsStalePct = $pct }
    $ru = & $v 'refreshedUtc'
    if ($ru -is [datetime]) { $o.statsRefreshedUtc = [datetime]::SpecifyKind($ru, 'Utc').ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
    elseif ("$ru" -match '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})') {
        $t = [datetime]::MinValue
        if ([datetime]::TryParseExact($Matches[1], 'yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$t)) { $o.statsRefreshedUtc = "$($Matches[1])Z" }
    }
    $o
}
function ConvertTo-SitGi([string]$Memory) {
    # "0.5Gi" / "1Gi" / "512Mi" -> GiB as a number; anything else $null (never a guess)
    if ("$Memory" -match '^\s*(\d+(\.\d+)?)\s*Gi\s*$') { return [double]$Matches[1] }
    if ("$Memory" -match '^\s*(\d+(\.\d+)?)\s*Mi\s*$') { return [math]::Round([double]$Matches[1] / 1024, 3) }
    $null
}
function New-SitSizingBlock {
    <# Pure. The heartbeat's Sizing block (framework SIZING-1 point 1 + WEBAPP-ONDEMAND-1 point 4), in exactly the shape
       Invardia's validator takes: countedUtc, webAppAlwaysOn, items[] of { name, kind (app | job | sql), reservedCpu,
       reservedMemGi, minReplicas (the web app) } and the sql item { name, kind, sku }. Only what the deploy set and read is
       sent: no 7-day peaks yet (not measured; left out, never invented), no overridePinned (no pin is read yet). At most 20
       items: the web app, the database, then the jobs by name. -Web @{ name; cpu; memory; minReplicas; alwaysOn },
       -Jobs @(@{ name; cpu; memory }), -Sql @{ name; sku }. #>
    param($Web, [object[]]$Jobs = @(), $Sql, [Parameter(Mandatory)][datetime]$CountedUtc)
    $nameOk = { param($n) "$n" -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$' }
    $items = [System.Collections.Generic.List[object]]::new()
    if ($Web -and (& $nameOk $Web.name)) {
        $i = [ordered]@{ name = "$($Web.name)"; kind = 'app' }
        if ($null -ne $Web.cpu) { $i.reservedCpu = [double]$Web.cpu }
        $g = ConvertTo-SitGi "$($Web.memory)"; if ($null -ne $g) { $i.reservedMemGi = $g }
        if ($null -ne $Web.minReplicas) { $i.minReplicas = [int]$Web.minReplicas }
        $items.Add($i)
    }
    if ($Sql -and (& $nameOk $Sql.name) -and "$($Sql.sku)" -match '^[A-Za-z][A-Za-z0-9_]{0,19}$') { $items.Add([ordered]@{ name = "$($Sql.name)"; kind = 'sql'; sku = "$($Sql.sku)" }) }
    foreach ($j in @($Jobs | Where-Object { $_ -and (& $nameOk $_.name) } | Sort-Object { "$($_.name)" } -Unique)) {
        if ($items.Count -ge 20) { break }
        $i = [ordered]@{ name = "$($j.name)"; kind = 'job' }
        if ($null -ne $j.cpu) { $i.reservedCpu = [double]$j.cpu }
        $g = ConvertTo-SitGi "$($j.memory)"; if ($null -ne $g) { $i.reservedMemGi = $g }
        $items.Add($i)
    }
    $b = [ordered]@{ countedUtc = $CountedUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    if ($Web -and $null -ne $Web.alwaysOn) { $b.webAppAlwaysOn = [bool]$Web.alwaysOn }
    $b.items = @($items)
    $b
}

function Test-SitTrialSpan {
    <# Invardia 2026-12-06: a trial is a PLAIN Pro licence (sku "Pro", no trial flag); only its span differs (validFrom ->
       validTo 59-60 days). A trial = a verified licence spanning 59-60 days - never shorter: a paying order's provisional licence spans 44 days (release review 1.2.29, H1). The same rule as the portal (edition.js
       isTrial). Pure; dates as yyyy-MM-dd (or [datetime]). #>
    param($ValidFrom, $ValidTo)
    $d = { param($v) if ($v -is [datetime]) { return $v.Date }; $x = [datetime]::MinValue
        if ([datetime]::TryParseExact("$v", 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$x)) { $x.Date } else { $null } }
    $f = & $d $ValidFrom; $t = & $d $ValidTo
    if ($null -eq $f -or $null -eq $t) { return $false }
    $days = ($t - $f).TotalDays
    $days -ge 59 -and $days -le 60
}
function Get-SitHeartbeatEdition {
    <# The heartbeat's top-level Edition (1.2.29; framework RUN-WATCHDOG-1: "send Edition on every heartbeat (no edition =
       not watched)", Invardia's closed list community | pro | trial). From the verified licence as the portal shows it
       (Get-SitEditionState over the published edition.json): pro while the licence is Valid / in Grace ('trial' when its
       SKU says trial), community when the summary says so; '' (left out, never guessed) while the edition is not known
       yet. Pure. #>
    param($State)
    if (-not $State -or -not $State.known) { return '' }
    # a Pro / Trial install waiting for its licence, or whose licence cannot be read, is NOT Community: left out (never
    # guessed; correctness review of 1.2.29, M2)
    if ($State.waiting -or $State.unreadable) { return '' }
    if ($State.pro -and (Test-SitTrialSpan -ValidFrom $State.validFrom -ValidTo $State.validTo)) { return 'trial' }
    if ($State.pro) { if ("$($State.sku)" -match '(?i)trial') { return 'trial' }; return 'pro' }
    'community'
}
function Select-SitHeartbeatJobs {
    <# Pure. The jobs the heartbeat's Jobs[] carries (Invardia's contract: at most 60; its release KPI gate judges from them):
       every ENABLED job first (sorted by id), then disabled ones only while room is left - unique by the uplink name, at most
       -Max. -> @{ Jobs; Enabled (the enabled count); Over (more enabled jobs than -Max: the watcher says so) } #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$List, [int]$Max = 60)
    $all = @($List['jobs'] | Where-Object { $_ })
    $on = @($all | Where-Object { $_.enabled } | Sort-Object { "$($_.id)" })
    $off = @($all | Where-Object { -not $_.enabled } | Sort-Object { "$($_.id)" })
    $seen = @{}; $out = [System.Collections.Generic.List[object]]::new()
    foreach ($j in @($on) + @($off)) {
        if ($out.Count -ge $Max) { break }
        $n = Get-SitUplinkSlug $j.id
        if ($seen.ContainsKey($n)) { continue }
        $seen[$n] = $true; $out.Add($j)
    }
    @{ Jobs = @($out); Enabled = $on.Count; Over = ($on.Count -gt $Max) }
}
function New-SitUplinkHeartbeat {
    # $Runs = the runs table rows of the last ~2 days; $Alerts = the alerts rows (mail state); -Edition = the top-level Edition
    # (Get-SitHeartbeatEdition; '' = left out); -AlertBlock = the Alerts block (New-SitHeartbeatAlerts; $null = left out)
    # 1.2.31: -Licence = Get-SitHeartbeatLicence (top-level LicenceState / LicenceStatus / GraceUntil, (k)); -UserRuns =
    # New-SitUserRuns24h (Counts.userRuns24h*, (o)); -RunningImages = New-SitRunningImages (Update.runningImages, (n)).
    # InstallId (SIT_INSTALL_ID) is in the envelope (Get-SitUplinkEnvelope) on every record.
    param([Parameter(Mandatory)][hashtable]$List, [object[]]$Runs = @(), [object[]]$Alerts = @(), [Parameter(Mandatory)][hashtable]$Install,
        [datetime]$NowUtc = [datetime]::UtcNow, [string]$TimeZone = 'Europe/Copenhagen', $LastMailFailedUtc, [ValidateSet('verified', 'not-verified', 'failed')][string]$MailRestriction = 'not-verified',
        [AllowEmptyString()][ValidateSet('', 'community', 'pro', 'trial')][string]$Edition = '', $AlertBlock = $null,
        [System.Collections.IDictionary]$Licence = $null, [System.Collections.IDictionary]$UserRuns = $null, [object[]]$RunningImages = @(),
        # ROLLBACK-OUTCOME-AHEAD (1.2.37): the updater's recorded pull state (Read-SitPullState; $null = none)
        $PullState = $null)
    $tz = try { [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone) } catch { [TimeZoneInfo]::FindSystemTimeZoneById('Romance Standard Time') }
    $nowLocal = [TimeZoneInfo]::ConvertTimeFromUtc($NowUtc, $tz)
    $toUtc = { param($l) [TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($l, 'Unspecified'), $tz) }
    $user = @($Runs | Where-Object { $_.JobId -notin $script:SitSystemJobs })
    $ended = @($user | Where-Object { $_.Status -ne 'Running' -and $_.EndUtc } | Sort-Object { ConvertTo-SitUtc $_.EndUtc })
    $running = @($user | Where-Object Status -eq 'Running' | Sort-Object { ConvertTo-SitUtc $_.StartUtc })
    $nextAll = [System.Collections.Generic.List[datetime]]::new()
    $jobs = foreach ($j in @((Select-SitHeartbeatJobs -List $List).Jobs)) {
        $jr = @($Runs | Where-Object JobId -eq $j.id | Sort-Object { ConvertTo-SitUtc $_.StartUtc })
        $fin = @($jr | Where-Object { $_.Status -ne 'Running' })
        $last = if ($jr) { $jr[-1] } else { $null }
        $streak = 0; for ($i = $fin.Count - 1; $i -ge 0 -and $fin[$i].Status -in 'Failed', 'Refused', 'TimedOut', 'Blocked'; $i--) { $streak++ }
        $next = $null
        if ($j.enabled -and $j.schedule) { $n = @(Get-SitNextRuns $j.schedule -From $nowLocal -Count 1 -Calendar (Get-SitJobCalendar $j $List) | ForEach-Object { $_ }); if ($n) { $next = & $toUtc $n[0]; $nextAll.Add($next) } }
        $state = if (-not $j.enabled) { 'disabled' } elseif ($last -and $last.Status -eq 'Running') { 'running' } elseif ($streak -gt 0) { 'failed' } else { 'ok' }
        [ordered]@{ name = Get-SitUplinkSlug $j.id; state = $state
            lastStartUtc = Format-SitUplinkTime $last.StartUtc; lastEndUtc = Format-SitUplinkTime $(if ($fin) { $fin[-1].EndUtc })
            durationMs = $(if ($fin) { [long]([double]$fin[-1].DurationSec * 1000) } else { $null })
            prevDurationMs = $(if ($fin.Count -ge 2) { [long]([double]$fin[-2].DurationSec * 1000) } else { $null })
            nextRunUtc = $(if ($next) { $next.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }); failStreak = $streak; throttled24h = 0 }
    }
    $pipe = [ordered]@{ state = $(if ($running) { 'running' } else { 'idle' }); lastEndedUtc = Format-SitUplinkTime $(if ($ended) { $ended[-1].EndUtc })
        nextStartUtc = $(if ($nextAll.Count) { ($nextAll | Sort-Object)[0].ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }) }
    if ($running) { $pipe.runId = [string]$running[0].RowKey; $pipe.startedUtc = Format-SitUplinkTime $running[0].StartUtc; $pipe.step = (([string]$running[0].JobId).ToLowerInvariant() -replace '[^a-z0-9-]+', '-').Trim('-') -replace '^(.{60}).*', '$1' }   # Invardia: ^[a-z0-9-]+$, <= 60; the running job
    # TELEMETRY-SAME-1 (owner yes 2026-11-26): progress + expected end. One running step per running job (<= 12): its start,
    # the previous finished run's minutes, and the expected end = start + that time ('known'), 'overdue' once past it (no
    # endUtc then - Invardia drops runningSteps when an endUtc is not 'known'), 'unknown' with no earlier run.
    if ($running) {
        $ends = [System.Collections.Generic.List[datetime]]::new(); $kinds = [System.Collections.Generic.List[string]]::new()
        $pipe.runningSteps = @(foreach ($r in @($running | Select-Object -First 12)) {
            $since = ConvertTo-SitUtc $r.StartUtc
            $prev = @($ended | Where-Object JobId -eq $r.JobId)
            $s = [ordered]@{ step = (Get-SitUplinkSlug $r.JobId); sinceUtc = Format-SitUplinkTime $r.StartUtc }
            if ($prev -and $since) {
                $sec = [double]$prev[-1].DurationSec; $s.prevMin = [int][math]::Ceiling($sec / 60); $end = $since.AddSeconds($sec)
                if ($end -gt $NowUtc) { $s.endUtc = $end.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); $s.estimate = 'known'; $ends.Add($end) } else { $s.estimate = 'overdue' }
            } else { $s.estimate = 'unknown' }
            $kinds.Add($s.estimate); $s
        })
        if ($ends.Count) { $pipe.estimatedEndUtc = ($ends | Sort-Object)[-1].ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
        $pipe.estimateConfidence = if ($kinds -contains 'overdue') { 'overdue' } elseif ($kinds -contains 'unknown') { 'partial' } else { 'known' }
        if (-not $ends.Count -and $pipe.estimateConfidence -eq 'known') { $pipe.Remove('estimateConfidence') }
    }
    $upd = @($Runs | Where-Object { $_.JobId -eq 'sit-updater' -and $_.Status -ne 'Running' } | Sort-Object { ConvertTo-SitUtc $_.StartUtc })
    $mailSent = @($Alerts | Where-Object { $_.SentUtc } | ForEach-Object { ConvertTo-SitUtc $_.SentUtc } | Sort-Object)
    $hb = Get-SitUplinkEnvelope 'heartbeat' $Install
    if ($Edition) { $hb.Edition = $Edition }   # RUN-WATCHDOG-1: Invardia watches only installs whose heartbeat says pro
    # 1.2.31 (k): the licence state + grace date (Get-SitHeartbeatLicence: LicenceState only from Invardia's closed list)
    if ($Licence) { foreach ($k in 'LicenceState', 'LicenceStatus', 'GraceUntil') { if ($Licence.Contains($k) -and "$($Licence[$k])") { $hb[$k] = "$($Licence[$k])" } } }
    $hb.Pipeline = $pipe
    $hb.Jobs = @($jobs)
    $hb.Update = [ordered]@{ installed = $(if ($Install.Version) { [string]$Install.Version }); lastUpdaterRunUtc = Format-SitUplinkTime $(if ($upd) { $upd[-1].StartUtc }); lastUpdaterResult = $(if ($upd) { if ($upd[-1].Status -eq 'Succeeded') { 'succeeded' } else { 'failed' } }) }
    # ROLLBACK-OUTCOME-AHEAD (framework ROLLBACK-MARK-1 (c), 1.2.37): the updater stayed put on a LOWER (unmarked) or an
    # unparseable offer - outcome 'ahead' / 'unparseable' - and its run succeeded. lastUpdaterResult takes only Invardia's
    # closed list (succeeded / failed / nothing-to-do / waiting-for-grant; another value drops the whole Update), so it says
    # nothing-to-do (as PIM reports its 'ahead'), and `available` names the version the ring offers (an 'ahead' install:
    # installed > available). Never over a failed run.
    if ($PullState -and "$($PullState.outcome)" -in 'ahead', 'unparseable' -and $hb.Update.lastUpdaterResult -eq 'succeeded') {
        $hb.Update.lastUpdaterResult = 'nothing-to-do'
        if ("$($PullState.outcome)" -eq 'ahead' -and "$($PullState.version)" -match '^\d+(\.\d+){2,3}$') { $hb.Update.Insert(1, 'available', "$($PullState.version)") }
    }
    # RING-AUTHORITY-1 point 4(d): where the envelope's Ring came from - 'record' (Invardia's) or 'own' (the fallback)
    if ("$($Install.RingSource)" -in 'record', 'own') { $hb.Update.ringSource = "$($Install.RingSource)" }
    # 1.2.31 (n), framework SEC-LANE-1: what each job / app runs on (the release's base image pins; New-SitRunningImages)
    if (@($RunningImages | Where-Object { $_ }).Count) { $hb.Update.runningImages = @($RunningImages | Where-Object { $_ } | Select-Object -First 40) }
    # 1.2.31 (o), RELEASE-KPI-GATE-1: the user jobs' last 24 h as flat Counts keys (Invardia's Counts take whole numbers only)
    if ($UserRuns) { $hb.Counts = ConvertTo-SitUserRunsCounts -UserRuns $UserRuns }
    $hb.Mail = [ordered]@{ mailJob = 'present'; restriction = $MailRestriction   # REQUIRED; the watcher's daily scope self-check (Invoke-SitWatcher)
lastSentUtc = $(if ($mailSent) { $mailSent[-1].ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }); lastFailedUtc = Format-SitUplinkTime $LastMailFailedUtc }
    # LastRun (LAST-RUN-1 / TELEMETRY-SAME-1, owner yes 2026-11-26; Invardia contract live f4b054bc): the last FINISHED user-job
    # run, one step = the job. Closed lists (Invardia 2026-11-26): stopped -> cancelled; failed / refused / timed out ->
    # failed; ran with findings -> complete / ok (the run finished; the finding goes in its run record).
    $toLastRun = {
        param($l)
        $st = [string]$l.Status
        $res, $stepRes = switch ($st) { 'Succeeded' { 'complete', 'ok' } 'Stopped' { 'cancelled', 'cancelled' } default { 'failed', 'failed' } }
        $kind = if ("$($l.Trigger)" -in 'manual', 'rerun', 'remote') { 'manual' } else { 'scheduled' }
        $rid = ([string]$l.RowKey -replace '[^A-Za-z0-9._:-]', '-'); if ($rid.Length -gt 80) { $rid = $rid.Substring(0, 80) }
        $lr = [ordered]@{ kind = $kind; startedUtc = Format-SitUplinkTime $l.StartUtc; endedUtc = Format-SitUplinkTime $l.EndUtc
            totalSec = [long][math]::Round([double]$l.DurationSec); result = $res
            steps = @([ordered]@{ step = (Get-SitUplinkSlug $l.JobId); startedUtc = Format-SitUplinkTime $l.StartUtc; sec = [long][math]::Round([double]$l.DurationSec); result = $stepRes }) }
        # LASTRUN-STEP-CODE-1 (framework HEARTBEAT-FIELDS 2026-12-06, soft): a step that did not end ok carries its own error
        # code (sit-run-*) and cause class - the SAME pair as the run record's Reports[0] (Get-SitRunCodeClass); a stopped
        # (cancelled) step says sit-run-0004 / job-stopped, one the forced update stopped sit-run-0009 / force-cancelled
        # (UPDATE-NOW point 7: LastRun result cancelled). An ok step carries neither.
        if ($stepRes -ne 'ok') { $cc = Get-SitRunCodeClass -Run $l; if ($cc) { $lr.steps[0].code = $cc.Code; $lr.steps[0].class = $cc.Class } }
        if ($rid) { $lr.Insert(0, 'runId', $rid) }
        foreach ($k in @($lr.Keys)) { if ($null -eq $lr[$k]) { $lr.Remove($k) } }
        # PERF-REGRESS-1 point 1: the version that RAN this run (REQUIRED; none recorded = null, never the installed version)
        $lr.version = if ($l.PSObject.Properties['SitVersion'] -and "$($l.SitVersion)".Trim()) { "$($l.SitVersion)".Trim() } else { $null }
        $lr
    }
    if ($ended) {
        # 1.2.25 (RING0-PROOF-1): the newest finished run that names the version that ran it; none has one = the newest
        # (a cloud run recorded before 1.2.25 has no SitVersion, and a null version never counts a release)
        $versioned = @($ended | Where-Object { $_.PSObject.Properties['SitVersion'] -and "$($_.SitVersion)".Trim() })
        $l = if ($versioned) { $versioned[-1] } else { $ended[-1] }
        $hb.LastRun = & $toLastRun $l
    }
    # LASTRUN-BY-VERSION is ON since 1.2.37 ($script:SitHeartbeatLastRunByVersion; Invardia live 1.0.1685): off = the field
    # is absent from every heartbeat.
    if ($ended -and $script:SitHeartbeatLastRunByVersion) {
        # LASTRUN-BY-VERSION (1.2.36; RELEASE-KPI-GATE-1 complete-run / RING0-PROOF-1): the newest finished user run PER
        # version that ran in the last 24 h, the same fields as LastRun WITHOUT steps (Invardia 2026-12-08, HEARTBEAT-FIELDS),
        # the newest version first, at most 5. LastRun alone is
        # the LAST run - on an install whose agent jobs run every few minutes on the previous version, the ring 0 proof run of
        # a new version is rarely the one LastRun carries. A run without a recorded version is not counted (never a release).
        $versioned = @($ended | Where-Object { $_.PSObject.Properties['SitVersion'] -and "$($_.SitVersion)".Trim() })
        $since24 = $NowUtc.ToUniversalTime().AddHours(-24)
        $vNum = { param($v) $y = "$v" -replace '-dirty$', ''; if ($y -match '^\d+(\.\d+){1,3}$') { [version]$y } else { [version]'0.0' } }
        $byVer = @($versioned | Where-Object { $e = ConvertTo-SitUtc $_.EndUtc; $e -and $e -ge $since24 } |
            Group-Object { "$($_.SitVersion)".Trim() } |
            ForEach-Object { @($_.Group | Sort-Object { ConvertTo-SitUtc $_.EndUtc })[-1] } |
            Sort-Object @{ Expression = { & $vNum "$($_.SitVersion)".Trim() }; Descending = $true }, @{ Expression = { ConvertTo-SitUtc $_.EndUtc }; Descending = $true } |
            Select-Object -First 5)
        if ($byVer.Count) { $hb.LastRunByVersion = @(foreach ($r in $byVer) { $bv = & $toLastRun $r; $bv.Remove('steps'); $bv }) }
    }
    # ALERT-MAIL-1 point 4 / HEARTBEAT-FIELDS (soft): the open alerts, mailed or still below their threshold (ALERT-QUIET-1)
    if ($AlertBlock) { $hb.Alerts = $AlertBlock }
    $hb.docsVersion = $Install.Version
    foreach ($o in $hb.Pipeline, $hb.Update, $hb.Mail) { foreach ($k in @($o.Keys)) { if ($null -eq $o[$k]) { $o.Remove($k) } } }   # unknown = left out
    $hb
}

# the optional heartbeat fields the ONE resend after a 4xx leaves out (§8.17). LastRun is NOT one of them (1.2.25): it carries
# the ring 0 proof of a release (RING0-PROOF-1), so a refused heartbeat must never lose it.
# LastRunByVersion (1.2.36, sent since 1.2.37) IS one: LastRun stays the proof the resend keeps; the per-version list is an
# addition, so a refusal of it never costs the heartbeat. optionalComponents (1.2.37, RIGHTS-LIVE-1) is soft and optional too.
# HEARTBEAT-RESEND-KEEP-JOBS (1.2.38): Jobs and Alerts are NOT in it either - Invardia's SIT-2 KPI gate judges "no job got
# worse" from Jobs (on 2026-12-09 a refused optionalComponents froze Jobs and held 1.2.37's gate). This list is only the
# FALLBACK, for a 4xx whose answer names no field; a 4xx that names fields drops only those (Get-SitHeartbeatResend).
$script:SitHeartbeatResendDrop = @('Pipeline', 'Update', 'Mail', 'setupSteps', 'Database', 'Counts', 'SignIn', 'WebApp', 'LastRunByVersion', 'optionalComponents', 'TrustLayer', 'endpoints', 'resourceGroup', 'SupportSessions', 'LicenceId')
# never dropped, also when a 4xx names it: the envelope a heartbeat is not one without, and LastRun (the ring 0 proof)
$script:SitHeartbeatResendKeep = @('Schema', 'Kind', 'Product', 'Version', 'Ring', 'InstallId', 'ClaimedTenantId', 'EnvironmentName', 'LastRun')
$script:SitEdgeQuietMinutes = 15   # HB-EDGE-1 (Invardia 2026-12-08): at most ONE edge heartbeat per 15 min per install
function Get-SitHeartbeatEdge {
    <# Pure. HB-EDGE-1 (framework HEARTBEAT-FIELDS, Invardia 2026-11-22; refined 2026-12-08): besides the hourly heartbeat,
       one when a user-job run starts or ends - EDGES ONLY, and AT MOST ONE edge heartbeat per 15 min per install.
       - An END is an edge at its end time.
       - A START is an edge only while the run is still running 15 min after it started (its edge time = start + 15 min):
         a run that starts and ends within 15 min sends only its END.
       - An edge within 15 min of the last EDGE heartbeat (-LastEdgeUtc) is absorbed (never sent on its own; the hourly
         heartbeat carries it); an edge 15 min or more after it is sent.
       -LastMark = the newest edge time the last SENT heartbeat (edge or hourly) covered; no -LastMark yet = not due (the
       next hourly heartbeat records it). Returns { Due; Mark = the newest edge time up to -NowUtc ($null = none) }. #>
    param([object[]]$Runs = @(), $LastMark, $LastEdgeUtc, [datetime]$NowUtc = [datetime]::UtcNow)
    $now = $NowUtc.ToUniversalTime(); $quiet = $script:SitEdgeQuietMinutes
    $edges = foreach ($r in @($Runs | Where-Object { $_ -and $_.JobId -notin $script:SitSystemJobs })) {
        if ($r.Status -eq 'Running') { $s = ConvertTo-SitUtc $r.StartUtc; if ($s) { $s.AddMinutes($quiet) } }
        else { ConvertTo-SitUtc $r.EndUtc }
    }
    $edges = @($edges | Where-Object { $_ -and $_ -le $now })
    $mark = if ($edges) { ($edges | Sort-Object)[-1] } else { $null }
    $last = ConvertTo-SitUtc $LastMark; $lastEdge = ConvertTo-SitUtc $LastEdgeUtc
    $due = $false
    if ($last) { $due = [bool]@($edges | Where-Object { $_ -gt $last -and (-not $lastEdge -or $_ -ge $lastEdge.AddMinutes($quiet)) }).Count }
    [pscustomobject]@{ Due = $due; Mark = $mark }
}
function Get-SitHeartbeatResend {
    <# Pure. The heartbeat to send again after Invardia refused it with a 4xx (-Code, its answer -Body), and the log line
       that says what happened. HEARTBEAT-RESEND-KEEP-JOBS (1.2.38):
         - the answer NAMES fields (Invardia answers 422 { error, fields: ['optionalComponents', ...] }; a name like
           'Jobs[3].state' counts as its top-level field 'Jobs'): ONLY those are dropped, matched case-insensitively
           against the heartbeat's keys - never the envelope or LastRun ($script:SitHeartbeatResendKeep).
         - it names none (no JSON, no fields, or none of them is a key of this heartbeat it may drop): the optional
           fields ($script:SitHeartbeatResendDrop) - Jobs, Alerts and LastRun are not among them.
       -> { Heartbeat = the copy; Dropped; Named (the answer named the fields); Line = "heartbeat <hour> refused HTTP
       <code>: <body excerpt>; resent without <fields> (<why>) - <kept> kept" }. The original is not changed. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Heartbeat, [int]$Code, [AllowEmptyString()][AllowNull()][string]$Body = '', [AllowEmptyString()][string]$Hour = '')
    $named = @()
    $ans = $null; try { if ("$Body".Trim().StartsWith('{')) { $ans = "$Body" | ConvertFrom-Json -ErrorAction Stop } } catch { $ans = $null }
    if ($ans -and $ans.PSObject.Properties['fields']) {
        $keys = @($Heartbeat.Keys | ForEach-Object { "$_" })
        foreach ($f in @($ans.fields)) {
            if ($f -isnot [string]) { continue }
            $top = ($f.Trim() -split '[.\[]', 2)[0]
            $k = $keys | Where-Object { $_ -ieq $top } | Select-Object -First 1
            if ($k -and $k -notin $script:SitHeartbeatResendKeep -and $k -notin $named) { $named += $k }
        }
    }
    $dropped = if ($named.Count) { $named } else { @($script:SitHeartbeatResendDrop | Where-Object { $Heartbeat.Contains($_) }) }
    $why = if ($named.Count) { 'the fields the answer names' } else { 'the answer names no field of it: the optional fields' }
    $copy = [ordered]@{}
    foreach ($k in @($Heartbeat.Keys)) { if ("$k" -notin $dropped) { $copy[$k] = $Heartbeat[$k] } }
    $ex = ("$Body" -replace '\s+', ' ').Trim(); if ($ex.Length -gt 200) { $ex = $ex.Substring(0, 200).TrimEnd() + '...' }
    $kept = @('Jobs', 'Alerts', 'LastRun' | Where-Object { $copy.Contains($_) })
    $line = "heartbeat $Hour refused HTTP $Code`: $(if ($ex) { $ex } else { '(no answer text)' }); resent without $(if ($dropped.Count) { "$($dropped -join ', ') ($why)" } else { 'any optional field (none was there)' })$(if ($kept.Count) { " - $($kept -join ', ') kept" })"
    [pscustomobject]@{ Heartbeat = $copy; Dropped = @($dropped); Named = [bool]$named.Count; Line = $line }
}

. (Join-Path $PSScriptRoot 'ScheduleIT.Docs.ps1')   # Test-SitDocs (DOCS-1.7)
. (Join-Path $PSScriptRoot 'ScheduleIT.Package.ps1')   # script packages: manifest, hashes, validator
. (Join-Path $PSScriptRoot 'ScheduleIT.Release.ps1')   # releases from Invardia's Pro channel (SIT-PRO-CHANNEL)
. (Join-Path $PSScriptRoot 'ScheduleIT.ImagePatch.ps1')   # a customer install's image-only security release: wake the install's own image patch job (1.2.23)
. (Join-Path $PSScriptRoot 'ScheduleIT.CodeRelease.ps1')   # RING0-REAL-IMAGES-1 (c): a customer's images follow a CODE release (1.2.48)
. (Join-Path $PSScriptRoot 'ScheduleIT.Signal.ps1')    # update now + the forced update (UPDATE-NOW)
. (Join-Path $PSScriptRoot 'ScheduleIT.Hosts.ps1')     # servers: run-as accounts, gMSA verdict, capabilities (ADMIN-UX-1 phase 2)
. (Join-Path $PSScriptRoot 'ScheduleIT.Schedule.ps1')  # scheduling depth (ADMIN-UX-1 phase 5): windows, calendars, wait-for, LATE
. (Join-Path $PSScriptRoot 'ScheduleIT.Cloud.ps1')     # ADMIN-UX-1 phase 3: the shared Azure runner + rights profiles
. (Join-Path $PSScriptRoot 'ScheduleIT.QueueStart.ps1')   # QUEUE-START-1 (owner d9d532f5): a job of another identity starts only through its queue
. (Join-Path $PSScriptRoot 'ScheduleIT.Edition.ps1')   # EDITIONS-1: the licence, edition -> features, the gates, the server count
. (Join-Path $PSScriptRoot 'ScheduleIT.Support.ps1')
. (Join-Path $PSScriptRoot 'ScheduleIT.WebApp.ps1')   # WEBAPP-ALWAYSON-APPLY-1: the updater applies the portal's availability choice
. (Join-Path $PSScriptRoot 'ScheduleIT.SqlAudit.ps1')   # SECURITY-BASELINE-1 P8: the SQL audit setting, kept by the deploy AND the updater (1.2.22)
. (Join-Path $PSScriptRoot 'ScheduleIT.RunLimit.ps1')   # JOB-RUN-LIMIT: the updater keeps every caj-sit-* job at 604800 s (1.2.22)
. (Join-Path $PSScriptRoot 'ScheduleIT.MailSendScope.ps1')   # ONE-SENDER-1 point 5: the mail-send runner's scope, checked daily (1.2.22)
. (Join-Path $PSScriptRoot 'ScheduleIT.Directory.ps1')     # PEOPLE-SEARCH-1: the directory store the engine fills (caj-sit-commands)
. (Join-Path $PSScriptRoot 'ScheduleIT.Alerts.ps1')        # ALERT-MAIL-1: one open alert per problem, the analysis, the alert level; the agent's result delivery
. (Join-Path $PSScriptRoot 'ScheduleIT.Environment.ps1')   # ENV-NAME-MASTER + MAIL-3 / MAIL-ENV: the environment's name, every mail's format   # SECAUDIT-1a 4b / SUPPORT-ACCESS-1: the Support app's level, request, open / close
. (Join-Path $PSScriptRoot 'ScheduleIT.LiveRights.ps1')    # RIGHTS-1.8 / SECURITY-BASELINE-1 / SEC-10 / SQL-ADMIN-GROUP G5a: the updater's daily rights check (1.2.33)
. (Join-Path $PSScriptRoot 'ScheduleIT.Health.ps1')        # HEALTH-ALL-1 + GUARD-1 (1.2.35): the uplink Kinds 'health' and 'guard'
. (Join-Path $PSScriptRoot 'ScheduleIT.SqlStatsRefresh.ps1')   # SQL-STATS-1238 (lanes l38e / l39e): statistics async + the stale-only refresh procedure

Export-ModuleMember -Function Test-SitPackage, Test-SitPackageManifest, Get-SitManifestProfile, Test-SitScriptText, Get-SitPackageHash, Get-SitFileSha256,
    New-SitPackageFromScript, Get-SitModuleFamily, Get-SitModuleFamilies,
    Test-SitManifestRunOptions, Get-SitEntryParameters, Test-SitManifestParameters, Test-SitTestRunRequest,
    Save-SitPackageVersion, Resolve-SitInboxItem, Import-SitPackageInbox, Set-SitPackageValidation, Add-SitPackageApproval, Get-SitPackageVersion, Get-SitApprovedPackage, Set-SitPackageWithdrawn, Expand-SitPackageZip, Invoke-SitPackageValidation, New-SitPackageTask, Test-SitPackageOptIn, Initialize-SitPackageRun, New-SitIsolationCommand, Invoke-SitIsolatedPackage,
    Test-SitValue, Get-SitPackageValues, Set-SitPackageValue, Get-SitPackageNeeds, Get-SitPackageLibraries, Get-SitPinsNow, Update-SitPackageNeeds, New-SitRunValues,
    Test-SitDocs, ConvertTo-SitUtc, Get-SitEaster, Get-SitHolidays, Test-SitHoliday, Test-SitWorkday, Test-SitLastWorkday, Get-SitJobCalendar, Test-SitInMaintenance, Test-SitJobPolicy, Invoke-SitListEdit, Get-SitTaskTypes, Get-SitPaths, Get-SitAgentConfig, Read-SitJobList, ConvertTo-SitJson, ConvertTo-SitMinutes,
    Get-SitRunRefusal, Get-SitRunningJobs,
    Test-SitFirstWorkday, Test-SitDateMatch, ConvertTo-SitUtcCron, Get-SitRunTimesOnDate, Get-SitNextRuns, Format-SitSchedule, Format-SitDayList,
    Test-SitJobList, Test-SitScheduleChange, Get-SitFileHash, Get-SitScriptDependency, Get-SitPinHash, Set-SitTaskPin, Test-SitTaskPin, Test-SitAllowedPath, New-SitRunId, Test-SitKeyVaultRefusal,
    Invoke-SitCloudCommand,
    Test-SitRunAsName, Get-SitRunAsEntry, Test-SitRunAsVerified, Test-SitBatchRight, Get-SitWellKnownSids, Read-SitProbeResult, Get-SitProbeStartFailure,
    Get-SitRunAsVerdict, Set-SitRunAsResult, Add-SitSeededRunAs, New-SitCapabilities, Get-SitRunLink, New-SitMailButton, Get-SitGetStartedLink, Get-SitGetStartedOpenSteps, Resolve-SitAlertMailSettings, Get-SitMailScopeProbe, Test-SitScopeCheckDue, Get-SitSenderVerdict, Test-SitMailSender, Get-SitScopeSecurityAlert, Select-SitAlertSender, New-SitGetStartedMail, Get-SitOnDemandHosts, Test-SitAgentTaskSettings, Get-SitWatchdogDeadline, Test-SitWatchdogOverdue,
    Get-SitCphZone, ConvertTo-SitCphWall, ConvertFrom-SitCphWall, Get-SitPatchTuesday, Get-SitWindowStart, Get-SitWindowEnd, Get-SitMaintenanceMode, Test-SitWindowScope, Get-SitMaintenanceAt,
    Test-SitMaintenanceWindow, New-SitRepeatingWindow, Format-SitWindow, New-SitCatchUpRequest, Test-SitCatchUpMissed, Get-SitMaintenancePreview, Resolve-SitCalendar, Test-SitCalendarOff,
    Get-SitAfterState, Get-SitWaitDecision, Get-SitLateRuns, Get-SitAlertRecipients, Test-SitSchedulePolicy, Test-SitScheduleRules, Invoke-SitScheduleRulesEdit,
    Get-SitUplinkSlug, ConvertTo-SitUplinkRun, Get-SitRunCodeClass, Select-SitHeartbeatJobs, New-SitUplinkHeartbeat, Get-SitHeartbeatResend, New-SitSizingBlock, ConvertTo-SitGi, Get-SitSetupSteps, Get-SitSqlHealth, Get-SitSqlStatsQuery, ConvertTo-SitStatsStalePct, ConvertTo-SitSqlStatsFields, Get-SitDatabaseStatsCall, ConvertFrom-SitDatabaseStatsRow, Get-SitSqlStatsFields, Test-SitSetupReportOn, Test-SitSetupReportDue, Test-SitSetupBaseDue, Get-SitSetupReportSetting, Get-SitMailControls, New-SitSetupReport, Update-SitSchema,
    Get-SitAuthDenial, Get-SitRightsProbeRuns, Get-SitIdentityRightsState, Invoke-SitProPull, Get-SitUpdateSignal, Get-SitLiveRuns, Get-SitSignedInstalled, Invoke-SitForcedUpdate, Get-SitEventAction, Get-SitFixClaims, Get-SitTaskClaimVerdict
# ADMIN-UX-1 phase 3 (ScheduleIT.Cloud.ps1): a second Export-ModuleMember adds to the list above
Export-ModuleMember -Function Get-SitRightsProfileNames, Test-SitSharedRunnerJob, Get-SitRightsProfiles, ConvertTo-SitRightsProfilesSetting, Test-SitSharedRunnerShape,
    Test-SitCloudAddApproved, Invoke-SitCloudAdd, Get-SitCloudAddContext, Get-SitSharedRunId, Get-SitSharedRunDay, New-SitRunMessage, ConvertTo-SitQueueText, ConvertFrom-SitQueueText,
    Test-SitRunParams, Test-SitRunMessage, Get-SitCloudFingerprint, Get-SitSharedRunPlan, Get-SitCloudCostEstimate, Get-SitJwtExpiry, Add-SitTableEntity,
    Send-SitQueueMessage, Receive-SitQueueMessage, Remove-SitQueueMessage, Send-SitSharedRun, Invoke-SitSharedRunCommand, Invoke-SitSharedRunPlanning,
    Get-SitTestRunJobId, New-SitTestRunMessage, Invoke-SitTestRunCommand, Test-SitTestRunMessage, Get-SitPackageTestCandidate,
    Get-SitTestRunId, Get-SitRecentAgentVersions, Get-SitOldAgents, Test-SitScheduleDepthEdit, Assert-SitAgentsForEdit, Test-SitDryRunRuleSet,
    Get-SitMaskValues, Protect-SitLogLine, Resolve-SitReaderScopes, Get-SitMailScopeVerdict
# EDITIONS-1 (ScheduleIT.Edition.ps1): a third Export-ModuleMember adds to the lists above
Export-ModuleMember -Function Get-SitFeatureTable, ConvertTo-SitCanonicalJson, ConvertFrom-SitLicence, Get-SitTokenTenant, New-SitEditionSummary, Get-SitEditionState,
    Test-SitFeature, Get-SitUpgradeMessage, Get-SitProUsage, Test-SitEditionChange, Test-SitEditionRun, Test-SitAlertAllowed, Get-SitServerCount, Test-SitServerEnrol,
    Get-SitServerUse, Read-SitEditionSummary, Get-SitEditionNow, Publish-SitEdition, Get-SitHeartbeatLicenceId, Get-SitHeartbeatLicence, Test-SitEditionRepublish, Get-SitUpdateSource, Select-SitCommunityOffer,
    Test-SitEditionGates, Test-SitAlertPolicyApplies, Get-SitLicenceCheck, New-SitEditionUnreadable, Test-SitWaitingForLicence, Get-SitCommunityChannel
# SIT-CUSTOMER-INSTALL-1 (ScheduleIT.Release.ps1): the Pro install package and the licence knock + install-key claim (UPLINK)
Export-ModuleMember -Function Test-SitFullTree, Test-SitFeaturesVersion,Get-SitInstallPackage, ConvertTo-SitInstallPackageError, Get-SitInstallReleaseVerdict, Hide-SitInstallKey, Read-SitLicenceText, ConvertTo-SitUplinkError, Invoke-SitLicenceKnock, Resolve-SitUplinkKey, Get-SitBackOfficeVersion
# 1.2.31 (p) (ScheduleIT.Release.ps1): the licence's renewal and re-issue once the install key is held
Export-ModuleMember -Function Invoke-SitLicenceRenewal, Get-SitLicenceRenewalDue, ConvertFrom-SitUplinkSupersededBy, Get-SitLicenceFileSha256, ConvertTo-SitKnockEdition, Read-SitSupersededHint, Save-SitSupersededHint
# LICENCE-REQUEST (1.2.48, CONF-GAPS-1211 (e)): a rejection is lifted only by a person's new request, never by time
Export-ModuleMember -Function Test-SitLicenceAskedAgain, ConvertFrom-SitLicenceRequestRow
# RING-AUTHORITY-1 (ScheduleIT.Release.ps1): the ring from Invardia's record, the own ring as the fallback; the heartbeat's ring
Export-ModuleMember -Function Resolve-SitUpdateRing, Save-SitRingState, Read-SitRingState, Read-SitPullState, Save-SitPullOutcome
# UPDATE-RETRY-AFTER-1 (ScheduleIT.Release.ps1): every Invardia call of the updater honours 503 / 429 + Retry-After
Export-ModuleMember -Function Reset-SitInvardiaRetry, Get-SitInvardiaRetryState, Get-SitRetryBudget, ConvertFrom-SitRetryAfter, Get-SitAnswerRetryAfter, Invoke-SitInvardiaCall, Get-SitLicenceBackoffSec, Limit-SitStoredBackoff, Step-SitBusyStreak, Step-SitUplinkBeat
# 1.2.23 (ScheduleIT.ImagePatch.ps1 + Release.ps1): the image-only release step of the updater
Export-ModuleMember -Function Get-SitLastPull, Get-SitImageOnlyMarker, New-SitPatchState, ConvertFrom-SitReleaseRecord, ConvertFrom-SitPruneTag, ConvertTo-SitImagePruneKey, Get-SitHeartbeatImagePrune, Test-SitPruneVersionCurrent, ConvertTo-SitDeployPruneReport, Set-SitImagePruneRecord, Save-SitImagePruneState, New-SitPatchWakeMessage, Get-SitPatchWakeDecision, Invoke-SitImagePatchStep, ConvertFrom-SitSelfUpdateTag, Sync-SitSelfUpdateState
# RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h; ScheduleIT.CodeRelease.ps1): a customer's images follow a CODE release
Export-ModuleMember -Function Get-SitCodeTaskId, Test-SitImagesFollow, ConvertTo-SitFollowVersion, Update-SitKnownReleases, Get-SitImagesFollowState, Get-SitImagesFollowStep, Test-SitExpandOnlySql, New-SitCodeReleaseState, Get-SitCodeReleaseHold, Get-SitCodeWakeDecision, Test-SitCodePointerApply, Test-SitStagedSchemaAhead, Read-SitCodeReleaseState, Invoke-SitCodeReleaseStep, Get-SitInternalPruneUpdate
# SIT-CUSTOMER-INSTALL-1 part D (ScheduleIT.Support.ps1): the support grant path (SECAUDIT-1a 4b, SUPPORT-ACCESS-1)
# SIT-CUSTOMER-INSTALL-1 part F (ScheduleIT.Environment.ps1): the environment's name from Invardia, one mail format
Export-ModuleMember -Function ConvertFrom-SitEnvironmentAnswer, Get-SitInvardiaEnvironment, Update-SitEnvironmentCache, Read-SitEnvironmentCache, Resolve-SitEnvironment, Format-SitMail, Get-SitInvardiaEnvironmentLink, New-SitInvardiaLinkLine
Export-ModuleMember -Function New-SitSupportState, Get-SitLastSupportState, ConvertFrom-SitSupportRequest, Get-SitSupportVerdict, Get-SitSupportSessionKey, Get-SitSupportCall, ConvertFrom-SitSupportConsent, Get-SitSupportConsent, Invoke-SitSupportConsent, Get-SitSupportSettable, Get-SitSupportSettingCall, Get-SitSupportUnsignedReason, Test-SitSupportChangeSigned, Invoke-SitSupportMessage, ConvertFrom-SitSupportQueueText, Get-SitSupportChangeConstant, ConvertFrom-SitQueueTime, Get-SitSupportValueHash, ConvertTo-SitHeartbeatSupportSessions
# WEBAPP-ALWAYSON-APPLY-1 (ScheduleIT.WebApp.ps1): the updater applies the portal's 24x7 / on-demand choice
Export-ModuleMember -Function Get-SitAppTag, Resolve-SitWebAppAlwaysOnApply, New-SitWebAppAlwaysOnPatch, Test-SitWebAppAlwaysOnApplied, Invoke-SitWebAppAlwaysOn,
    Test-SitWebAppNotGranted, Get-SitSettingCorrelation, Resolve-SitLiveSizing, Test-SitPortalPingDue, New-SitWebAppApplyAudit, New-SitWebAppState, Get-SitWebAppLiveFact,
    Get-SitSignInLayer, Read-SitSignInState, ConvertTo-SitHeartbeatSignIn,
    Get-SitWebEndpointUrl, ConvertTo-SitEndpointUrl, ConvertTo-SitHeartbeatEndpoints,
    Get-SitWebAudiencePlan, Get-SitWebAudienceDrift, New-SitWebAudienceAuthBody, Invoke-SitWebAudience   # SECURITY-BASELINE-1 v2 point 2 (1.2.44 l44b)
# PEOPLE-SEARCH-1 (ScheduleIT.Directory.ps1): the directory store - the engine half (caj-sit-commands)
Export-ModuleMember -Function Get-SitDirectoryLookupKinds, Get-SitDirectoryUserSelect, Get-SitDirectoryGroupSelect, Test-SitDirectoryLookupKey, Get-SitDirectoryLookupGraphPath, Test-SitDirectoryNotGranted, Get-SitDirectoryNotGrantedText,
    ConvertTo-SitDirectoryPrincipalRecord, Save-SitDirectoryPrincipals, Invoke-SitDirectoryLookupQueue, Get-SitDirectoryNamedAddresses, Invoke-SitDirectoryCollect
# 1.2.22 (ScheduleIT.SqlAudit.ps1, ScheduleIT.RunLimit.ps1, ScheduleIT.MailSendScope.ps1): the updater keeps the SQL audit and
# every job's run limit; the mail-send runner's one-mailbox scope is checked daily by its own identity
Export-ModuleMember -Function Get-SitSqlAuditPrincipal, Get-SitSqlAuditPredicate, ConvertFrom-SitIdentityNames, Get-SitSqlAuditLeftOut, Get-SitSqlAuditForeignTarget, Get-SitAuditHosts, ConvertFrom-SitKeepAudited, Test-SitKeptAuditedId, New-SitSqlAuditSetting, Test-SitSqlAuditSetting,
    Get-SitSqlAuditSummary, Invoke-SitSqlAuditConverge, Set-SitSqlAuditRetention, New-SitSqlAuditState,
    Get-SitUpdaterJobs, Get-SitRunLimitJobs, Select-SitInstallJobs, Invoke-SitJobRunLimit, New-SitRunLimitState,
    Test-SitMailSendDeployed, Test-SitMailSendProbeDue, New-SitMailSendProbeMessage, Test-SitMailSendProbeMessage, Invoke-SitGraphProbeSend, Invoke-SitMailSendScopeProbe, Get-SitMailSendScopeView, Get-SitMailRestriction, Resolve-SitMailSendViewDeployed, Get-SitHeartbeatOptionalComponents, Get-SitLiveRightsInstallKind
# ALERT-MAIL-1 (ScheduleIT.Alerts.ps1, 1.2.22): alert mails that help, one per problem, at the customer's level; the agent's result delivery
Export-ModuleMember -Function Get-SitAlertLevels, Get-SitAlertClass, ConvertFrom-SitAlertLevelSetting, ConvertTo-SitAlertLevelSetting, Get-SitAlertLevelFor, Test-SitAlertMailable,
    ConvertTo-SitProblemKey, Step-SitOpenAlerts, Resolve-SitAlertSend, Get-SitLogTimeGap, Get-SitRunAnalysis, Get-SitMissedAnalysis, Get-SitJobLink, Get-SitViewLink, New-SitAlertMail, New-SitDocsMail,
    Test-SitIntervalMissed, Test-SitScopeAlertCleared, Get-SitScopeAlertFate, Get-SitScopeReminderAlert, Get-SitScopeAlertInfo, Get-SitDigestGroups, Get-SitLogUploadPlan, Get-SitAgentLogName, Send-SitRunLog, Step-SitPendingTry, Test-SitPendingDue
# 1.2.29 (ScheduleIT.Alerts.ps1): ALERT-QUIET-1, the heartbeat's Alerts, the run a restart killed; the heartbeat's Edition
Export-ModuleMember -Function Test-SitDailyOrRarer, Get-SitAlertMailAfter, Get-SitAlertQuietHold, Get-SitMissedStarts, New-SitUserRuns24h, ConvertTo-SitUserRunsCounts, New-SitHeartbeatAlerts, Get-SitBootUtc, Get-SitInterruptedRuns, New-SitInterruptedRun,
    Test-SitTrialSpan, Get-SitHeartbeatEdition
# 1.2.48 (lane l48e, ScheduleIT.Alerts.ps1): ALERT-INCIDENT-GROUP - one mail for an incident that breaks many jobs at once
Export-ModuleMember -Function Get-SitIncidentCause, Get-SitIncidentPlan, Group-SitIncidentSends, New-SitIncidentMail
# 1.2.33 (ScheduleIT.LiveRights.ps1): the updater's daily rights check (owner decisions ebf4ff4a + eaf4ff4a)
Export-ModuleMember -Function Test-SitNeverRight, Test-SitGraphWrite, ConvertFrom-SitRightRow, Get-SitExpectedRights, Resolve-SitRightScope, Test-SitRoleNameMatch, Format-SitScopeShort, Get-SitRightsFilePath, Test-SitFullRights, Merge-SitReleaseRights, ConvertTo-SitPermissionId,
    Compare-SitIdentityRights, Get-SitReadOutcome, Get-SitPlainSecretCount, Get-SitKeyVaultSteps, Get-SitSqlAdminGroupResult, Get-SitRightsHash, Get-SitLiveRightsCheckedUtc, Get-SitLiveRightsResultHash, Get-SitLiveRightsReport,
    Get-SitLiveRightsSteps, Test-SitLiveRightsFresh, Get-SitLiveRightsFindings, Get-SitLiveRightsPermissions, Test-SitSetupFindingsOn, New-SitLiveRightsState, Invoke-SitLiveRightsRead, Get-SitSetupCatalogSteps
# 1.2.48 (lane l48b): ENGINE-JOB-RIGHT-NARROW (owner 3ef43d9b, ScheduleIT.LiveRights.ps1) + QUEUE-START-1 (owner d9d532f5, ScheduleIT.QueueStart.ps1)
Export-ModuleMember -Function Test-SitJobWriteRole, Test-SitRgWideScope, Get-SitJobRightRowFindings,
    Get-SitQueueStartJobs, Get-SitQueueStartQueue, Get-SitQueueStartState, Get-SitQueueStartOn, ConvertFrom-SitQueueStartList, New-SitQueueStartRunId, New-SitQueueStartMessage,
    Test-SitQueueStartMessage, Get-SitQueueStartCommandRefusal, Send-SitQueueStart
# 1.2.34 (lane l34a): health telemetry - the redaction (HEARTBEAT-SCHEMA-1), the identity-permissions window (UPLINK-SETUP),
# the run-edge heartbeat (HB-EDGE-1) and the web app's restarts (WEBAPP-HEALTH-SIGNAL-1, ScheduleIT.WebApp.ps1)
Export-ModuleMember -Function ConvertTo-SitRedactedText, Get-SitRightsWindowHours, Get-SitRightsHistoryJobs, Get-SitHeartbeatEdge,
    Get-SitRestartReason, Update-SitWebAppHealth, Read-SitWebAppHealth, Select-SitSignInRecord, ConvertTo-SitHeartbeatWebApp
# 1.2.35 (lane l35b, ScheduleIT.Health.ps1): the uplink Kinds 'health' (framework 12.11d, HEALTH-ALL-1) and 'guard' (GUARD-1)
Export-ModuleMember -Function New-SitHealthSource, Get-SitHealthSources, Step-SitHealthState, New-SitUplinkHealth, Get-SitGuardTrips, Get-SitGuardRecords
# lane l38f (UPLINK-CAUSES-1238 / UPDATE-NOW point 7): the Reports item's bounded Detail, a force-stopped run's record (ScheduleIT.Signal.ps1)
Export-ModuleMember -Function Get-SitRunDetail, New-SitForceStoppedRun, New-SitStartRefusedRun
# 1.2.38 (lane l38e) + 1.2.39 (lane l39e, owner decision 7469e135; ScheduleIT.SqlStatsRefresh.ps1): SQL-STATS-1238 - the stale-only
# refresh through sitstats.usp_RefreshStatistics
Export-ModuleMember -Function Get-SitStatsRefreshCall, ConvertFrom-SitStatsRefreshRows, Test-SitStatsRefreshDue, ConvertTo-SitStatsRefreshRecord, Invoke-SitStatsRefresh
# 1.2.48 (lane l48k): PRIVATE-SUPPORT-READ-1 point 13 (PSR-2) - the support-query identity's oid registered with Invardia
# (ScheduleIT.Support.ps1), on the install-key headers of the ring call (ScheduleIT.Release.ps1)
Export-ModuleMember -Function Get-SitInvardiaInstallHeaders, Invoke-SitInvardiaJson, Register-SitSupportQueryIdentity, Get-SitSupportQueryIdentityState, Test-SitSupportQueryRegistrationDue, Invoke-SitSupportQueryRegistration
