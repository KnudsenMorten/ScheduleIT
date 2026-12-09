# ScheduleIT: the database's statistics kept fresh (framework §12.27 SQL-STATS; REQUIREMENTS SQL-STATS-1238, lane l38e,
# Invardia task 024f16ba; built as SI did in 3.1.88, #1640). Dot-sourced by ScheduleIT.psm1.
#
#   1. AUTO_UPDATE_STATISTICS_ASYNC ON - set by the SQL admin's deploy (deploy/Deploy-SitSql.ps1, every install, every
#      redeploy) and read back (Get-SitStatsAsyncStatement, in ScheduleIT.Common: the deploy loads only that module). An ALTER DATABASE: never in 001-schema.sql, which the updater
#      applies without a database-level right. A page read never waits on a statistics rebuild.
#   2. After a bulk-writing step, the STALE statistics of the tables that step changed are refreshed (Invoke-SitStatsRefresh
#      -Tables ...): stale = sys.dm_db_stats_properties modification_counter / rows > 10 % (the task's rule; stricter than
#      the share the heartbeat reports, 20 % + 500, so statsStalePct stays under PERF-01's 10 %). SAMPLED (the database's
#      default sampling, never FULLSCAN), only the stale statistics of each table, at most $SitStatsMaxTables tables and
#      $SitStatsBudgetSeconds seconds per pass (checked between tables), a lock not given within 10 s = that table is
#      skipped. It changes no row and NEVER fails the step: every problem is one WARN line and the step goes on.
#   3. At run start, the whole pass over schema sit when the last one is more than a day old (Test-SitStatsRefreshDue;
#      the updater keeps the time in releases/stats-refresh.json, ConvertTo-SitStatsRefreshRecord).
#   4. Reported where the framework asks: the heartbeat's Database.statsAsync / statsStalePct / statsRefreshedUtc (the
#      newest last_updated, which this refresh moves) - unchanged, sitstats.usp_DatabaseStats; the run log says each pass.
#
# RIGHTS (no new right is taken). UPDATE STATISTICS needs ALTER on the table; sys.dm_db_stats_properties answers only for
# a table the caller may SELECT from. The ONE identity that holds ALTER is id-sit-updater (role sit_updater: ALTER ON
# SCHEMA::sit, its DDL right, deploy/sql/003-updater-ddl.sql) - so the updater refreshes every sit table it may SELECT
# from. Any other caller (caj-sit-commands after the directory store's writes) is checked first with HAS_PERMS_BY_NAME:
# without ALTER the pass is a no-op with ONE WARN line naming the right it lacks - a new right is the owner's decision.
$script:SitStatsStaleTenth = 10          # stale: modification_counter * 10 > rows (more than 10 % of the rows changed)
$script:SitStatsMaxTables = 20
$script:SitStatsBudgetSeconds = 60
$script:SitStatsLockTimeoutMs = 10000
$script:SitStatsDailyHours = 24
$script:SitStatsRecordBlob = 'stats-refresh.json'

function Get-SitStatsRefreshQuery {
    <# Pure. The ONE read-only statement of a pass: per table of schema sit (only the names in @only, a comma list; '' = all)
       one row - tbl ([sit].[name], QUOTENAME), name, canRead / canAlter (HAS_PERMS_BY_NAME of THIS caller: SELECT for the
       staleness read, ALTER for UPDATE STATISTICS), statsTotal, statsStale (modification_counter > 0 and more than 10 % of
       the rows changed, or rows unknown / 0 with changes), stalePctMax, staleStats (the stale statistics' QUOTENAMEd names,
       comma list). Hypothetical statistics are left out. #>
    @'
SET NOCOUNT ON;
SELECT QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name) AS tbl, t.name AS name,
       ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name), N'OBJECT', N'SELECT'), 0) AS canRead,
       ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(SCHEMA_NAME(t.schema_id)) + N'.' + QUOTENAME(t.name), N'OBJECT', N'ALTER'), 0) AS canAlter,
       COUNT_BIG(*) AS statsTotal,
       SUM(st.stale) AS statsStale,
       MAX(CASE WHEN st.stale = 1 AND sp.[rows] > 0 THEN sp.modification_counter * 100 / sp.[rows] END) AS stalePctMax,
       STRING_AGG(CASE WHEN st.stale = 1 THEN CAST(QUOTENAME(s.name) AS nvarchar(max)) END, N',') WITHIN GROUP (ORDER BY s.stats_id) AS staleStats
FROM sys.tables t
JOIN sys.stats s ON s.object_id = t.object_id
LEFT JOIN sys.indexes i ON i.object_id = s.object_id AND i.index_id = s.stats_id
OUTER APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
CROSS APPLY (SELECT CASE WHEN sp.modification_counter > 0 AND (ISNULL(sp.[rows], 0) = 0 OR sp.modification_counter * 10 > sp.[rows]) THEN 1 ELSE 0 END AS stale) st
WHERE t.schema_id = SCHEMA_ID(N'sit') AND t.is_ms_shipped = 0 AND ISNULL(i.is_hypothetical, 0) = 0
  AND (@only = N'' OR t.name IN (SELECT LTRIM(RTRIM(value)) FROM STRING_SPLIT(@only, N',')))
GROUP BY t.schema_id, t.name;
'@
}

function Get-SitStatsRefreshStatement {
    <# Pure. The statement that refreshes the stale statistics of ONE table: a 10 s lock limit, then UPDATE STATISTICS of
       exactly the named statistics with the database's default sampling (never FULLSCAN). -Table and -Stats are the
       QUOTENAMEd names Get-SitStatsRefreshQuery returned; anything else (another schema, a name outside [A-Za-z0-9_])
       is refused (throws) - nothing a caller passes is ever run. #>
    param([Parameter(Mandatory)][string]$Table, [Parameter(Mandatory)][string]$Stats)
    if ($Table -notmatch '^\[sit\]\.\[[A-Za-z0-9_]{1,128}\]$') { throw "not a table of schema sit: $Table" }
    if ($Stats -notmatch '^\[[A-Za-z0-9_]{1,128}\](,\[[A-Za-z0-9_]{1,128}\])*$') { throw "not a list of statistics names: $Stats" }
    "SET LOCK_TIMEOUT $script:SitStatsLockTimeoutMs; UPDATE STATISTICS $Table ($($Stats -replace ',', ', '));"
}

function ConvertTo-SitStatsRefreshPlan {
    <# Pure. The rows of Get-SitStatsRefreshQuery -> @{ Targets (stale, readable, ALTER held: the most changed first, at
       most -MaxTables); NoRight (stale or unmeasured tables this caller may not ALTER); NotReadable (tables whose
       staleness this caller cannot read: no SELECT); Checked (readable tables); Stale (stale tables); Bad (a name the
       statement would refuse) }. #>
    param([object[]]$Rows = @(), [int]$MaxTables = $script:SitStatsMaxTables)
    $v = { param($r, $n) $x = if ($r -is [System.Collections.IDictionary]) { $r[$n] } else { $p = $r.PSObject.Properties[$n]; if ($p) { $p.Value } }; if ($x -is [DBNull]) { $null } else { $x } }
    $plan = [ordered]@{ Targets = @(); NoRight = @(); NotReadable = @(); Checked = 0; Stale = 0; Bad = @(); Over = 0 }
    $cand = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($Rows | Where-Object { $null -ne $_ })) {
        $name = "$(& $v $r 'name')"
        $read = [int](& $v $r 'canRead') -eq 1
        $alter = [int](& $v $r 'canAlter') -eq 1
        if (-not $read) { $plan.NotReadable += $name; if (-not $alter) { $plan.NoRight += $name }; continue }
        $plan.Checked++
        if ([int](& $v $r 'statsStale') -le 0) { continue }
        $plan.Stale++
        if (-not $alter) { $plan.NoRight += $name; continue }
        $t = [pscustomobject]@{ Table = "$(& $v $r 'tbl')"; Name = $name; Stats = "$(& $v $r 'staleStats')"; StaleStats = [int](& $v $r 'statsStale'); Pct = [long](& $v $r 'stalePctMax') }
        try { $null = Get-SitStatsRefreshStatement -Table $t.Table -Stats $t.Stats; $cand.Add($t) } catch { $plan.Bad += $name }
    }
    $plan.Targets = @($cand | Sort-Object -Property @{ Expression = 'Pct'; Descending = $true }, @{ Expression = 'Name'; Descending = $false } | Select-Object -First ([Math]::Max(0, $MaxTables)))
    $plan.Over = [Math]::Max(0, $cand.Count - @($plan.Targets).Count)
    $plan
}

function Test-SitStatsRefreshDue {
    <# Pure. Is the run-start pass due? The last whole pass (-LastUtc: a datetime or an ISO text; none / unreadable = due)
       more than -Hours (24) before -NowUtc. #>
    param($LastUtc, [datetime]$NowUtc = [datetime]::UtcNow, [int]$Hours = $script:SitStatsDailyHours)
    $t = [datetime]::MinValue
    if ($LastUtc -is [datetime]) { $t = $LastUtc.ToUniversalTime() }
    elseif (-not ("$LastUtc" -and [datetime]::TryParse("$LastUtc", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t))) { return $true }
    ($NowUtc.ToUniversalTime() - $t).TotalHours -gt $Hours
}

function ConvertTo-SitStatsRefreshRecord {
    <# Pure. releases/stats-refresh.json, written by the updater after its run-start pass: { lastFullUtc; checked; stale;
       refreshed; failed; skipped; notReadable; seconds; stopped } - lastFullUtc is the time Test-SitStatsRefreshDue reads. #>
    param([Parameter(Mandatory)]$Result, [datetime]$NowUtc = [datetime]::UtcNow)
    [ordered]@{
        lastFullUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
        checked = [int]$Result.Checked; stale = [int]$Result.Stale; refreshed = [int]$Result.Refreshed; failed = [int]$Result.Failed
        skipped = [int]$Result.Skipped; notReadable = @($Result.NotReadable).Count; seconds = [double]$Result.Seconds; stopped = [bool]$Result.Stopped
    }
}

function Invoke-SitStatsRefresh {
    <# The stale statistics refreshed, table after table. NEVER throws: every failure is a WARN line in Lines (and through
       -Log) and the caller's step goes on - a stale statistic makes a page slower, never wrong.
       -Query { param($sql, $params) rows }  the read (Get-SitStatsRefreshQuery, parameter only).
       -Exec  { param($sql) }                one UPDATE STATISTICS statement (Get-SitStatsRefreshStatement).
       -Tables  the tables the step changed (names in schema sit); none = every sit table (the run-start pass).
       -When    the words for when it ran ('after the audit retention purge').
       -Identity the caller, for the WARN line that names a missing right.
       -Elapsed { seconds so far } (tests); default a stopwatch. -DryRun: nothing is updated, the plan is said.
       Returns @{ Checked; Stale; Refreshed (statistics); Tables (names refreshed); Failed; Skipped (over the budget or
       the table count); NoRight; NotReadable; Bad; Stopped; Error; Seconds; Lines (@{ Level; Text }) }. #>
    param([Parameter(Mandatory)][scriptblock]$Query, [Parameter(Mandatory)][scriptblock]$Exec, [string[]]$Tables = @(), [string]$When = '',
        [string]$Identity = 'this identity', [scriptblock]$Elapsed, [scriptblock]$Log = { param($l, $m) },
        [int]$BudgetSeconds = $script:SitStatsBudgetSeconds, [int]$MaxTables = $script:SitStatsMaxTables, [switch]$DryRun)
    $res = [pscustomobject]@{ Checked = 0; Stale = 0; Refreshed = 0; Tables = @(); Failed = 0; FailedError = ''; Skipped = 0; NoRight = @(); NotReadable = @(); Bad = @(); Stopped = $false; Error = ''; Seconds = 0.0; Lines = @() }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not $Elapsed) { $Elapsed = { $sw.Elapsed.TotalSeconds } }
    $at = if ($When) { " $When" } else { '' }
    $lines = [System.Collections.Generic.List[object]]::new()
    $add = { param($l, $t) $lines.Add([pscustomobject]@{ Level = $l; Text = $t }) }
    $only = (@($Tables | Where-Object { "$_" -match '^[A-Za-z0-9_]{1,128}$' }) -join ',')
    if (@($Tables).Count -and -not $only) { & $add 'WARN' "database statistics not refreshed${at}: no valid table name - nothing done"; $res.Lines = $lines.ToArray(); return $res }
    try {
        $plan = ConvertTo-SitStatsRefreshPlan -Rows @(& $Query (Get-SitStatsRefreshQuery) @{ only = $only }) -MaxTables $MaxTables
        $res.Checked = $plan.Checked; $res.Stale = $plan.Stale; $res.NoRight = @($plan.NoRight); $res.NotReadable = @($plan.NotReadable); $res.Bad = @($plan.Bad)
        foreach ($t in @($plan.Targets)) {
            if ((& $Elapsed) -ge $BudgetSeconds) { $res.Skipped++; continue }
            if ($DryRun) { $res.Tables += $t.Name; continue }
            try { $null = & $Exec (Get-SitStatsRefreshStatement -Table $t.Table -Stats $t.Stats); $res.Refreshed += $t.StaleStats; $res.Tables += $t.Name }
            catch { $res.Failed++; if (-not $res.FailedError) { $res.FailedError = "$($t.Name): $((("$($_.Exception.Message)") -split "`n")[0])" } }
        }
        $res.Skipped += $plan.Over
    } catch {
        $res.Stopped = $true; $res.Error = (("$($_.Exception.Message)") -split "`n")[0]
    }
    $sw.Stop(); $res.Seconds = [Math]::Round([double](& $Elapsed), 1)
    $inv = [cultureinfo]::InvariantCulture
    if ($res.Stopped) { & $add 'WARN' "database statistics not refreshed${at} ($($res.Error)) - pages may be slower until the next pass; no data is affected" }
    else {
        if ($DryRun -and @($res.Tables).Count) { & $add 'INFO' "dry run: database statistics${at} would be refreshed on $(@($res.Tables) -join ', ')" }
        elseif (@($res.Tables).Count) { & $add 'OK' ([string]::Format($inv, 'database statistics refreshed{0}: {1} statistic(s) of {2} table(s) ({3}) in {4:0.0} s', $at, $res.Refreshed, @($res.Tables).Count, (@($res.Tables) -join ', '), $res.Seconds)) }
        elseif (-not @($Tables).Count) { & $add 'OK' "database statistics checked${at}: $($res.Checked) table(s), none more than 10 % changed$(if ($res.NoRight.Count) { ' that this identity may refresh' })" }
        if ($res.Failed) { & $add 'WARN' "$($res.Failed) table(s)' statistics not refreshed${at} ($($res.FailedError)) - the next pass tries again; no data is affected" }
        if ($res.Skipped) { & $add 'WARN' "$($res.Skipped) stale table(s) left for the next pass${at} (the pass is bounded: $BudgetSeconds s, $MaxTables tables)" }
        if (@($res.NoRight).Count) { & $add 'WARN' "database statistics not refreshed${at} on sit.$(@($res.NoRight) -join ', sit.'): $Identity holds no ALTER on $(if (@($res.NoRight).Count -eq 1) { 'that table' } else { 'those tables' }) (UPDATE STATISTICS needs it; a new right is the owner's decision) - nothing done there; no data is affected" }
        if (@($res.Bad).Count) { & $add 'WARN' "database statistics not refreshed${at} on $(@($res.Bad) -join ', '): a statistics name outside [A-Za-z0-9_] is never put in a statement" }
        if (-not @($Tables).Count -and @($res.NotReadable | Where-Object { $_ -notin $res.NoRight }).Count) { & $add 'INFO' "database statistics not measured on $(@($res.NotReadable | Where-Object { $_ -notin $res.NoRight }).Count) table(s) $Identity may not read (sit.$(@($res.NotReadable | Where-Object { $_ -notin $res.NoRight }) -join ', sit.'))" }
    }
    $res.Lines = $lines.ToArray()
    foreach ($l in $res.Lines) { try { & $Log $l.Level $l.Text } catch { } }
    $res
}
