-- ScheduleIT: sitstats.usp_DatabaseStats, the heartbeat's statistics read (owner decision d7f82991, 2026-12-08: "1) Narrow:
-- one read-only procedure"; framework HEARTBEAT-FIELDS Database row / §12.27, SQL-STATS-PROOF). Run by the SQL admin
-- (deploy/Deploy-SitSql.ps1, every install - internal too - and every redeploy, after 003 / 004). Idempotent.
--   * In its OWN schema sitstats, owned by dbo (1.2.33 release review round 1, M1; security review M2, the 004-support.sql
--     header: dbo-owned code never goes in schema sit, where the updater holds ALTER). No sit_* role holds ALTER, CONTROL
--     or TAKE OWNERSHIP on sitstats (denied below; sit_watcher, sit_updater and sit_commands - the roles that EXECUTE a
--     procedure here - are denied ALTER / TAKE OWNERSHIP but not CONTROL, which would also take their EXECUTE away), so
--     no ScheduleIT identity can create, alter or drop anything in it. 006-refresh-statistics.sql adds the second
--     procedure, sitstats.usp_RefreshStatistics (owner decision 7469e135), by the same route.
--   * The procedure is created, its denies set and its ONE grant given in ONE batch inside ONE transaction (no gap in
--     which anything else could stand in its place). The earlier sit.usp_DatabaseStats is dropped in the same transaction.
--   * WITH EXECUTE AS OWNER, owned by dbo (the schema owner): sys.dm_db_stats_properties answers only for a table the
--     caller owns or may SELECT from, so the share of ALL user-table statistics needs a database-wide reader. The watcher
--     (role sit_watcher) gets EXECUTE on THIS procedure and nothing more - never SELECT on the database.
--   * READ-ONLY, no parameter, no dynamic text, no user table read: system views only. ONE row, exactly two columns:
--       statsStalePct      the share of ALL user-table statistics (no exclusions) whose modification_counter >
--                          rows * 20 / 100 + 500 (SQL integer division, framework §12.27 point 2), a WHOLE number with a
--                          half rounded UP, in integer arithmetic: (200 * stale + total) / (2 * total). NULL when there is
--                          no statistic (left out, never 0). The same rule as Get-SitSqlStatsQuery / ConvertTo-SitStatsStalePct.
--       statsRefreshedUtc  the newest last_updated of those statistics, yyyy-MM-ddTHH:mm:ssZ (UTC on Azure SQL); NULL when
--                          none was ever built.
--   * Read back by Deploy-SitSql.ps1: the SHA-256 of OBJECT_DEFINITION equals the shipped text (the EXEC string below,
--     Get-SitDatabaseStatsDefinition), owner dbo, the one grant, the denies, and no object in schema sitstats but this
--     procedure and sitstats.usp_RefreshStatistics (006).
IF SCHEMA_ID(N'sitstats') IS NULL EXEC (N'CREATE SCHEMA sitstats AUTHORIZATION dbo');
GO
IF (SELECT principal_id FROM sys.schemas WHERE name = N'sitstats') <> DATABASE_PRINCIPAL_ID(N'dbo') ALTER AUTHORIZATION ON SCHEMA::sitstats TO dbo;
GO
-- the schema: no ScheduleIT role may change it, take it over or control it. A role that EXECUTEs a procedure here
-- (sit_watcher: this one; sit_updater / sit_commands: sitstats.usp_RefreshStatistics, 006, owner decision 7469e135) is
-- denied ALTER / TAKE OWNERSHIP but not CONTROL - a DENY CONTROL on the schema would also deny its EXECUTE; the CONTROL
-- deny an earlier 005 gave those roles is taken back (lane l39e). The SAME loop as 006.
DECLARE @r sysname, @d nvarchar(400);
DECLARE r CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.database_principals WHERE type = 'R' AND name LIKE N'sit[_]%';
OPEN r; FETCH NEXT FROM r INTO @r;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @d = N'DENY ALTER, TAKE OWNERSHIP' + CASE WHEN @r IN (N'sit_watcher', N'sit_updater', N'sit_commands') THEN N'' ELSE N', CONTROL' END + N' ON SCHEMA::sitstats TO ' + QUOTENAME(@r);
    EXEC (@d);
    IF @r IN (N'sit_watcher', N'sit_updater', N'sit_commands') AND EXISTS (SELECT 1 FROM sys.database_permissions WHERE class = 3 AND major_id = SCHEMA_ID(N'sitstats') AND state = 'D' AND permission_name = N'CONTROL' AND grantee_principal_id = DATABASE_PRINCIPAL_ID(@r))
    BEGIN
        SET @d = N'REVOKE CONTROL ON SCHEMA::sitstats FROM ' + QUOTENAME(@r);
        EXEC (@d);
    END
    FETCH NEXT FROM r INTO @r;
END
CLOSE r; DEALLOCATE r;
GO
-- the procedure: ONE batch, ONE transaction - create, owner, denies, the one grant
SET XACT_ABORT ON;
BEGIN TRANSACTION;
DROP PROCEDURE IF EXISTS sit.usp_DatabaseStats;   -- its place before 1.2.33 review round 1
EXEC (N'CREATE OR ALTER PROCEDURE sitstats.usp_DatabaseStats
WITH EXECUTE AS OWNER
AS
BEGIN
    -- sit-dbstats v2 (owner decision d7f82991): read-only, no parameter
    SET NOCOUNT ON;
    DECLARE @total bigint, @stale bigint, @refreshed datetime2(7);
    SELECT @total = COUNT_BIG(*),
           @stale = SUM(CASE WHEN sp.[rows] IS NOT NULL AND sp.modification_counter > (sp.[rows] * 20 / 100) + 500 THEN 1 ELSE 0 END),
           @refreshed = MAX(sp.last_updated)
    FROM sys.stats s
    JOIN sys.tables t ON t.object_id = s.object_id
    OUTER APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
    WHERE t.is_ms_shipped = 0;
    SELECT CASE WHEN @total > 0 THEN CAST((200 * ISNULL(@stale, 0) + @total) / (2 * @total) AS int) END AS statsStalePct,
           CASE WHEN @refreshed IS NOT NULL THEN CONVERT(nvarchar(19), @refreshed, 126) + N''Z'' END AS statsRefreshedUtc;
END');
-- owned by the schema owner (dbo), never by a named principal
IF (SELECT principal_id FROM sys.objects WHERE object_id = OBJECT_ID(N'sitstats.usp_DatabaseStats')) IS NOT NULL
    EXEC (N'ALTER AUTHORIZATION ON OBJECT::sitstats.usp_DatabaseStats TO SCHEMA OWNER');
DECLARE @r sysname, @d nvarchar(400);
DECLARE r CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.database_principals WHERE type = 'R' AND name LIKE N'sit[_]%';
OPEN r; FETCH NEXT FROM r INTO @r;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @d = N'DENY ALTER, TAKE OWNERSHIP ON sitstats.usp_DatabaseStats TO ' + QUOTENAME(@r);
    EXEC (@d);
    FETCH NEXT FROM r INTO @r;
END
CLOSE r; DEALLOCATE r;
-- the ONE grant: the watcher runs it (the heartbeat's Database read)
EXEC (N'GRANT EXECUTE ON sitstats.usp_DatabaseStats TO sit_watcher');
COMMIT TRANSACTION;
GO
