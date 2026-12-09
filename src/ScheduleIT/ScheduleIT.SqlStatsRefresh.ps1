# ScheduleIT: the database's statistics kept fresh (framework §12.27 SQL-STATS; REQUIREMENTS SQL-STATS-1238, lanes l38e +
# l39e, Invardia task 024f16ba; built as SI did in 3.1.88, #1640). Dot-sourced by ScheduleIT.psm1.
#
#   1. AUTO_UPDATE_STATISTICS_ASYNC ON - set by the SQL admin's deploy (deploy/Deploy-SitSql.ps1, every install, every
#      redeploy) and read back (Get-SitStatsAsyncStatement, in ScheduleIT.Common: the deploy loads only that module). An ALTER DATABASE: never in 001-schema.sql, which the updater
#      applies without a database-level right. A page read never waits on a statistics rebuild.
#   2. The stale statistics are refreshed through ONE procedure, sitstats.usp_RefreshStatistics (owner decision
#      7469e135-c9f3-f111-b1a0-00224884baf1, 2026-12-09: "Approve the procedure (recommended)"; deploy/sql/006-refresh-statistics.sql,
#      created by the SQL admin's deploy by the same route as sitstats.usp_DatabaseStats, owner decision d7f82991).
#      It runs WITH EXECUTE AS OWNER (dbo), reads the staleness of EVERY sit table (sys.dm_db_stats_properties
#      modification_counter / rows > 10 %) and refreshes only the stale statistics, SAMPLED (never FULLSCAN), at most
#      $SitStatsMaxTables tables and $SitStatsBudgetSeconds seconds a pass (checked between tables), a 10 s lock limit per
#      table. It changes no row and NEVER fails the caller's step: every problem is one WARN line and the step goes on.
#      Callers: caj-sit-updater after the audit retention purge (-Tables audit) and at run start when the last whole pass is
#      more than a day old (Test-SitStatsRefreshDue; releases/stats-refresh.json, ConvertTo-SitStatsRefreshRecord), and
#      caj-sit-commands after the directory collect (-Tables directory_principals, directory_lookups).
#   3. Reported where the framework asks: the heartbeat's Database.statsAsync / statsStalePct / statsRefreshedUtc
#      (sitstats.usp_DatabaseStats: every user table - so every sit table, which this refresh now reaches); the run log
#      says each pass.
#
# RIGHTS: EXECUTE on sitstats.usp_RefreshStatistics for sit_updater and sit_commands, nothing else (the owner's decision).
# No caller runs UPDATE STATISTICS itself any more (SQL-STATS: "through one procedure, never with ALTER on the tables") -
# the updater's ALTER ON SCHEMA::sit stays its DDL right only. An install whose SQL admin step has not run since 1.2.39 has
# no procedure: the call is a no-op with ONE WARN line (OBJECT_ID is NULL - missing, or no right to it).
$script:SitStatsMaxTables = 20            # the procedure's own upper bounds (it clamps @maxTables to 1..20, @maxSeconds to 1..60)
$script:SitStatsBudgetSeconds = 60
$script:SitStatsLockTimeoutMs = 10000     # in the procedure's text: SET LOCK_TIMEOUT 10000
$script:SitStatsDailyHours = 24
$script:SitStatsRecordBlob = 'stats-refresh.json'
$script:SitStatsProcedure = 'sitstats.usp_RefreshStatistics'

function Get-SitStatsRefreshCall {
    <# Pure. The ONE statement a caller sends: sitstats.usp_RefreshStatistics with PARAMETERS only (@tables, @maxTables,
       @maxSeconds, @planOnly) - nothing a caller passes is ever part of the text. When the procedure is not there, or
       the caller holds no right on it (OBJECT_ID is NULL either way), ONE row kind = 'missing'. #>
    @'
IF OBJECT_ID(N'sitstats.usp_RefreshStatistics', N'P') IS NOT NULL
    EXEC sitstats.usp_RefreshStatistics @tables = @tables, @maxTables = @maxTables, @maxSeconds = @maxSeconds, @planOnly = @planOnly;
ELSE
    SELECT N'missing' AS kind;
'@
}

function ConvertFrom-SitStatsRefreshRows {
    <# Pure. The procedure's rows -> @{ Missing; Checked; Stale; Refreshed (statistics); Tables (refreshed / planned);
       FailedTables; Failed; FailedError; Skipped; Error (the read itself failed); Seconds; Summary (a summary row came) }.
       Rows as maps or objects; DBNull = none. #>
    param([object[]]$Rows = @())
    $v = { param($r, $n) $x = if ($r -is [System.Collections.IDictionary]) { $r[$n] } else { $p = $r.PSObject.Properties[$n]; if ($p) { $p.Value } }; if ($x -is [DBNull]) { $null } else { $x } }
    $o = [ordered]@{ Missing = $false; Checked = 0; Stale = 0; Refreshed = 0; Tables = @(); FailedTables = @(); Failed = 0; FailedError = ''; Skipped = 0; Error = ''; Seconds = 0.0; Summary = $false }
    foreach ($r in @($Rows | Where-Object { $null -ne $_ })) {
        switch ("$(& $v $r 'kind')") {
            'missing' { $o.Missing = $true }
            { $_ -in 'refreshed', 'planned' } { $o.Tables += "$(& $v $r 'tableName')" }
            'failed' {
                $o.FailedTables += "$(& $v $r 'tableName')"
                if (-not $o.FailedError) { $o.FailedError = "$(& $v $r 'tableName'): $((("$(& $v $r 'error')") -split "`n")[0])" }
            }
            'summary' {
                $o.Summary = $true
                $o.Checked = [int](& $v $r 'checkedTables'); $o.Stale = [int](& $v $r 'staleTables'); $o.Refreshed = [int](& $v $r 'refreshedStats')
                $o.Failed = [int](& $v $r 'failedTables'); $o.Skipped = [int](& $v $r 'skippedTables')
                $o.Seconds = [Math]::Round([double](& $v $r 'milliseconds') / 1000, 1)
                $e = & $v $r 'error'; if ($e) { $o.Error = (("$e") -split "`n")[0] }
            }
        }
    }
    $o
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
       refreshed; failed; skipped; notReadable; seconds; stopped; missing } - lastFullUtc is the time Test-SitStatsRefreshDue
       reads. notReadable is 0 since the procedure (it reads every sit table); kept for the readers of 1.2.38. #>
    param([Parameter(Mandatory)]$Result, [datetime]$NowUtc = [datetime]::UtcNow)
    [ordered]@{
        lastFullUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
        checked = [int]$Result.Checked; stale = [int]$Result.Stale; refreshed = [int]$Result.Refreshed; failed = [int]$Result.Failed
        skipped = [int]$Result.Skipped; notReadable = @($Result.NotReadable | Where-Object { $_ }).Count; seconds = [double]$Result.Seconds; stopped = [bool]$Result.Stopped
        missing = [bool]$Result.Missing
    }
}

function Invoke-SitStatsRefresh {
    <# The stale statistics refreshed through sitstats.usp_RefreshStatistics. NEVER throws: every failure is a WARN line in
       Lines (and through -Log) and the caller's step goes on - a stale statistic makes a page slower, never wrong.
       -Query { param($sql, $params) rows }  runs Get-SitStatsRefreshCall with its parameters (the caller's connection).
       -Tables  the tables the step changed (names in schema sit, [A-Za-z0-9_] only; passed as a PARAMETER, compared with
                catalog names in the procedure); none = every sit table (the run-start pass).
       -When    the words for when it ran ('after the audit retention purge'). -Identity the caller, for the WARN lines.
       -MaxTables / -BudgetSeconds  the bounds (the procedure clamps them to 1..20 / 1..60). -DryRun: @planOnly = 1, the
                procedure refreshes nothing and says what it would.
       Returns @{ Missing; Checked; Stale; Refreshed (statistics); Tables (names refreshed); Failed; FailedError; Skipped;
       NotReadable (always empty: the procedure reads every sit table); Stopped; Error; Seconds; Lines (@{ Level; Text }) }. #>
    param([Parameter(Mandatory)][scriptblock]$Query, [string[]]$Tables = @(), [string]$When = '', [string]$Identity = 'this identity',
        [scriptblock]$Log = { param($l, $m) }, [int]$BudgetSeconds = $script:SitStatsBudgetSeconds, [int]$MaxTables = $script:SitStatsMaxTables, [switch]$DryRun)
    $res = [pscustomobject]@{ Missing = $false; Checked = 0; Stale = 0; Refreshed = 0; Tables = @(); Failed = 0; FailedError = ''; Skipped = 0; NotReadable = @(); Stopped = $false; Error = ''; Seconds = 0.0; Lines = @() }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $at = if ($When) { " $When" } else { '' }
    $lines = [System.Collections.Generic.List[object]]::new()
    $add = { param($l, $t) $lines.Add([pscustomobject]@{ Level = $l; Text = $t }) }
    $only = (@($Tables | Where-Object { "$_" -match '^[A-Za-z0-9_]{1,128}$' }) -join ',')
    $maxT = [int][Math]::Max(1, [Math]::Min($MaxTables, $script:SitStatsMaxTables)); $maxS = [int][Math]::Max(1, [Math]::Min($BudgetSeconds, $script:SitStatsBudgetSeconds))
    if (@($Tables).Count -and -not $only) {
        & $add 'WARN' "database statistics not refreshed${at}: no valid table name - nothing done"
    } else {
        try {
            $p = @{ tables = $only; maxTables = $maxT; maxSeconds = $maxS; planOnly = [int][bool]$DryRun }
            $o = ConvertFrom-SitStatsRefreshRows -Rows @(& $Query (Get-SitStatsRefreshCall) $p)
            $res.Missing = $o.Missing; $res.Checked = $o.Checked; $res.Stale = $o.Stale; $res.Refreshed = $o.Refreshed; $res.Tables = @($o.Tables)
            $res.Failed = $o.Failed; $res.FailedError = $o.FailedError; $res.Skipped = $o.Skipped; $res.Seconds = $o.Seconds
            if ($o.Error) { $res.Stopped = $true; $res.Error = $o.Error }
            elseif (-not $o.Missing -and -not $o.Summary) { $res.Stopped = $true; $res.Error = 'the procedure returned no summary' }
        } catch {
            $res.Stopped = $true; $res.Error = (("$($_.Exception.Message)") -split "`n")[0]
        }
    }
    $sw.Stop(); if (-not $res.Seconds) { $res.Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1) }
    $inv = [cultureinfo]::InvariantCulture
    if ($lines.Count) { }   # the refused name above said it already
    elseif ($res.Stopped) { & $add 'WARN' "database statistics not refreshed${at} ($($res.Error)) - pages may be slower until the next pass; no data is affected" }
    elseif ($res.Missing) { & $add 'WARN' "database statistics not refreshed${at}: $script:SitStatsProcedure is not there or $Identity may not run it (the installer's SQL step adds it; owner decision 7469e135) - nothing done; no data is affected" }
    else {
        if ($DryRun -and @($res.Tables).Count) { & $add 'INFO' "dry run: database statistics${at} would be refreshed on $(@($res.Tables) -join ', ')" }
        elseif (@($res.Tables).Count) { & $add 'OK' ([string]::Format($inv, 'database statistics refreshed{0}: {1} statistic(s) of {2} table(s) ({3}) in {4:0.0} s', $at, $res.Refreshed, @($res.Tables).Count, (@($res.Tables) -join ', '), $res.Seconds)) }
        elseif (-not @($Tables).Count) { & $add 'OK' "database statistics checked${at}: $($res.Checked) table(s), none more than 10 % changed" }
        if ($res.Failed) { & $add 'WARN' "$($res.Failed) table(s)' statistics not refreshed${at} ($($res.FailedError)) - the next pass tries again; no data is affected" }
        if ($res.Skipped) { & $add 'WARN' "$($res.Skipped) stale table(s) left for the next pass${at} (the pass is bounded: $maxS s, $maxT tables, a 10 s lock limit)" }
    }
    $res.Lines = $lines.ToArray()
    foreach ($l in $res.Lines) { try { & $Log $l.Level $l.Text } catch { } }
    $res
}
