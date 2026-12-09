-- ScheduleIT: sitstats.usp_RefreshStatistics, the stale-only statistics refresh of EVERY sit table (owner decision
-- 7469e135-c9f3-f111-b1a0-00224884baf1, 2026-12-09: "Approve the procedure (recommended)"; framework SQL-STATS §12.27,
-- REQUIREMENTS SQL-STATS-1238, lane l39e). The SAME route as sitstats.usp_DatabaseStats (005, owner decision d7f82991):
-- run by the SQL admin (deploy/Deploy-SitSql.ps1, every install - internal too - and every redeploy, after 005). Idempotent.
--   * In the OWN schema sitstats, owned by dbo (005 creates it; repeated here so this file stands alone). No sit_* role
--     holds ALTER, CONTROL or TAKE OWNERSHIP on sitstats or on this procedure (denied below), so no ScheduleIT identity
--     can create, alter or drop anything in it. Never in schema sit, where the updater holds ALTER.
--   * The procedure is created, its denies set and its TWO grants given in ONE batch inside ONE transaction.
--   * WITH EXECUTE AS OWNER, owned by dbo (the schema owner): UPDATE STATISTICS needs ALTER on the table and
--     sys.dm_db_stats_properties answers only for a table the caller may SELECT from - so the callers (sit_updater,
--     sit_commands) get EXECUTE on THIS procedure and nothing more: never ALTER or SELECT on the tables it refreshes.
--   * What it does: reads the staleness of EVERY table of schema sit (sys.dm_db_stats_properties: modification_counter >
--     0 and more than 10 % of the rows, or rows unknown / 0 with changes) and refreshes ONLY the stale statistics of those
--     tables, the most changed first - SAMPLED (the database's default sampling, never FULLSCAN), BOUNDED: at most
--     @maxTables tables (1..20, default 20) and @maxSeconds seconds (1..60, default 60, checked between tables), a 10 s
--     lock limit per statement (a lock not given = that table failed, the next is tried). Outside a transaction only.
--   * Names: @tables (optional, a comma list) is ONLY compared with sys.tables names in a WHERE clause - it is never part
--     of a statement. The one dynamic statement is built from CATALOG names only (sys.tables / sys.stats), each through
--     QUOTENAME. @maxTables / @maxSeconds are clamped integers that never enter a statement. @planOnly = 1 (a dry run)
--     refreshes nothing and returns what it would refresh.
--   * Returns ONE result set: one row per table it refreshed (kind 'refreshed'), failed ('failed') or would refresh
--     ('planned'), then ONE summary row (kind 'summary': checkedTables, staleTables, refreshedTables, refreshedStats,
--     failedTables, skippedTables, milliseconds; error when the read itself failed). It changes no row of data.
--   * Read back by Deploy-SitSql.ps1: the SHA-256 of OBJECT_DEFINITION equals the shipped text (the EXEC string below,
--     Get-SitDatabaseStatsDefinition -Name usp_RefreshStatistics), owner dbo, EXACTLY the two grants, the denies, and no
--     object in schema sitstats but the two procedures.
IF SCHEMA_ID(N'sitstats') IS NULL EXEC (N'CREATE SCHEMA sitstats AUTHORIZATION dbo');
GO
IF (SELECT principal_id FROM sys.schemas WHERE name = N'sitstats') <> DATABASE_PRINCIPAL_ID(N'dbo') ALTER AUTHORIZATION ON SCHEMA::sitstats TO dbo;
GO
-- the schema: no ScheduleIT role may change it, take it over or control it - the SAME loop as 005. A role that EXECUTEs a
-- procedure here (sit_watcher, sit_updater, sit_commands) is denied ALTER / TAKE OWNERSHIP but not CONTROL: a DENY CONTROL
-- on the schema would also deny its EXECUTE (an earlier CONTROL deny of 005 is taken back for exactly those three).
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
-- the procedure: ONE batch, ONE transaction - create, owner, denies, the two grants
SET XACT_ABORT ON;
BEGIN TRANSACTION;
EXEC (N'CREATE OR ALTER PROCEDURE sitstats.usp_RefreshStatistics
    @tables nvarchar(4000) = NULL,
    @maxTables int = 20,
    @maxSeconds int = 60,
    @planOnly bit = 0
WITH EXECUTE AS OWNER
AS
BEGIN
    -- sit-statsrefresh v1 (owner decision 7469e135): the stale statistics of schema sit, sampled, bounded
    SET NOCOUNT ON;
    IF @@TRANCOUNT > 0 THROW 50020, N''sitstats.usp_RefreshStatistics runs outside a transaction only'', 1;
    SET LOCK_TIMEOUT 10000;
    DECLARE @start datetime2(7) = SYSUTCDATETIME();
    IF @maxTables IS NULL OR @maxTables < 1 OR @maxTables > 20 SET @maxTables = 20;
    IF @maxSeconds IS NULL OR @maxSeconds < 1 OR @maxSeconds > 60 SET @maxSeconds = 60;
    SET @planOnly = ISNULL(@planOnly, 0);
    DECLARE @all bit = CASE WHEN @tables IS NULL OR LTRIM(RTRIM(@tables)) = N'''' THEN 1 ELSE 0 END;
    DECLARE @c TABLE (n int IDENTITY(1, 1) PRIMARY KEY, objectId int NOT NULL, statsList nvarchar(max) NOT NULL, staleStats int NOT NULL, stalePct bigint NULL);
    DECLARE @out TABLE (n int IDENTITY(1, 1) PRIMARY KEY, kind nvarchar(10) NOT NULL, tableName sysname NULL, statsCount int NULL, stalePct bigint NULL, error nvarchar(400) NULL);
    DECLARE @checked int = 0, @stale int = 0, @done int = 0, @statsDone int = 0, @failed int = 0, @skipped int = 0, @readError nvarchar(400) = NULL;
    BEGIN TRY
        SELECT @checked = COUNT(*)
        FROM sys.tables t
        WHERE t.schema_id = SCHEMA_ID(N''sit'') AND t.is_ms_shipped = 0
          AND (@all = 1 OR t.name IN (SELECT LTRIM(RTRIM(value)) FROM STRING_SPLIT(@tables, N'','')));
        INSERT @c (objectId, statsList, staleStats, stalePct)
        SELECT t.object_id,
               STRING_AGG(CAST(QUOTENAME(s.name) AS nvarchar(max)), N'', '') WITHIN GROUP (ORDER BY s.stats_id),
               COUNT(*),
               MAX(CASE WHEN sp.[rows] > 0 THEN sp.modification_counter * 100 / sp.[rows] END)
        FROM sys.tables t
        JOIN sys.stats s ON s.object_id = t.object_id
        LEFT JOIN sys.indexes i ON i.object_id = s.object_id AND i.index_id = s.stats_id
        CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
        WHERE t.schema_id = SCHEMA_ID(N''sit'') AND t.is_ms_shipped = 0 AND ISNULL(i.is_hypothetical, 0) = 0
          AND sp.modification_counter > 0 AND (ISNULL(sp.[rows], 0) = 0 OR sp.modification_counter * 10 > sp.[rows])
          AND (@all = 1 OR t.name IN (SELECT LTRIM(RTRIM(value)) FROM STRING_SPLIT(@tables, N'','')))
        GROUP BY t.object_id, t.name
        ORDER BY MAX(CASE WHEN sp.[rows] > 0 THEN sp.modification_counter * 100 / sp.[rows] END) DESC, t.name;
        SET @stale = @@ROWCOUNT;
    END TRY
    BEGIN CATCH
        SET @readError = LEFT(ERROR_MESSAGE(), 400);
    END CATCH
    DECLARE @i int = 1, @last int = (SELECT ISNULL(MAX(n), 0) FROM @c);
    DECLARE @obj int, @name sysname, @list nvarchar(max), @cnt int, @pct bigint, @sql nvarchar(max);
    WHILE @readError IS NULL AND @i <= @last
    BEGIN
        SELECT @obj = objectId, @list = statsList, @cnt = staleStats, @pct = stalePct FROM @c WHERE n = @i;
        SET @name = OBJECT_NAME(@obj);
        IF @name IS NULL OR ISNULL(OBJECT_SCHEMA_NAME(@obj), N'''') <> N''sit''
            SET @skipped += 1;   -- dropped or moved since the read: never refreshed
        ELSE IF @done + @failed >= @maxTables OR DATEDIFF(millisecond, @start, SYSUTCDATETIME()) >= @maxSeconds * 1000
            SET @skipped += 1;
        ELSE IF @planOnly = 1
        BEGIN
            SET @done += 1; SET @statsDone += @cnt;
            INSERT @out (kind, tableName, statsCount, stalePct) VALUES (N''planned'', @name, @cnt, @pct);
        END
        ELSE
        BEGIN
            -- catalog names only, each through QUOTENAME: nothing a caller passed is in this text
            SET @sql = N''UPDATE STATISTICS '' + QUOTENAME(N''sit'') + N''.'' + QUOTENAME(@name) + N'' ('' + @list + N'');'';
            BEGIN TRY
                EXEC sys.sp_executesql @sql;
                SET @done += 1; SET @statsDone += @cnt;
                INSERT @out (kind, tableName, statsCount, stalePct) VALUES (N''refreshed'', @name, @cnt, @pct);
            END TRY
            BEGIN CATCH
                SET @failed += 1;
                INSERT @out (kind, tableName, statsCount, stalePct, error) VALUES (N''failed'', @name, @cnt, @pct, LEFT(ERROR_MESSAGE(), 400));
            END CATCH
        END
        SET @i += 1;
    END
    SELECT kind, tableName, statsCount, stalePct, error,
           CAST(NULL AS int) AS checkedTables, CAST(NULL AS int) AS staleTables, CAST(NULL AS int) AS refreshedTables, CAST(NULL AS int) AS refreshedStats,
           CAST(NULL AS int) AS failedTables, CAST(NULL AS int) AS skippedTables, CAST(NULL AS int) AS milliseconds, n AS seq
    FROM @out
    UNION ALL
    SELECT N''summary'', NULL, NULL, NULL, @readError, @checked, @stale, @done, @statsDone, @failed, @skipped,
           DATEDIFF(millisecond, @start, SYSUTCDATETIME()), 2147483647
    ORDER BY seq;
END');
-- owned by the schema owner (dbo), never by a named principal
IF (SELECT principal_id FROM sys.objects WHERE object_id = OBJECT_ID(N'sitstats.usp_RefreshStatistics')) IS NOT NULL
    EXEC (N'ALTER AUTHORIZATION ON OBJECT::sitstats.usp_RefreshStatistics TO SCHEMA OWNER');
DECLARE @r sysname, @d nvarchar(400);
DECLARE r CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.database_principals WHERE type = 'R' AND name LIKE N'sit[_]%';
OPEN r; FETCH NEXT FROM r INTO @r;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @d = N'DENY ALTER, TAKE OWNERSHIP ON sitstats.usp_RefreshStatistics TO ' + QUOTENAME(@r);
    EXEC (@d);
    FETCH NEXT FROM r INTO @r;
END
CLOSE r; DEALLOCATE r;
-- the TWO grants (owner decision 7469e135): the updater's daily / after-purge pass and the commands job's directory collect
EXEC (N'GRANT EXECUTE ON sitstats.usp_RefreshStatistics TO sit_updater');
EXEC (N'GRANT EXECUTE ON sitstats.usp_RefreshStatistics TO sit_commands');
COMMIT TRANSACTION;
GO
