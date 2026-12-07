-- ScheduleIT: the Invardia Support app's access to a CUSTOMER database (framework SECAUDIT-1a 1 / 4a / 4b / 4c,
-- SUPPORT-ACCESS-1). Run by the SQL admin at install (deploy/Deploy-SitSql.ps1), customer installs only. Idempotent.
-- Everything here lives in its OWN schema sitsupport, owned by dbo (security review M2, 2026-12-04): never in schema sit,
-- whose owner the updater can reach (ALTER ON SCHEMA::sit + CREATE PROCEDURE), so no procedure the
-- updater makes can chain into these tables, and no sit_* role holds ALTER / DML on this schema (denied below).
--   * sitsupport.support_consent   the level the customer set in the Invardia portal (none / read / troubleshoot / setup)
--                                  and the Support app's id. Written ONLY by sitsupport.usp_SupportConsent (the updater).
--   * sitsupport.support_grants    one marker per role a support session added: role, whether it was held before, until
--                                  when, and the session it belongs to (its key and first start: at most 8 h in total).
--   * sitsupport.usp_SupportLevel  the level, read by the support job BEFORE it acts (none refuses every request).
--   * sitsupport.usp_SupportOpen   the Support app's just-in-time admin (db_owner), troubleshoot / setup only. Takes NO
--                                  principal: the app comes from support_consent, never from the request.
--   * sitsupport.usp_SupportClose  removes ONLY what a marker says a session added, ends the app's sessions in this
--                                  database and counts what survives, and reads back ALWAYS: with no open marker the app
--                                  is no db_owner (an unrecorded one is removed and audited).
-- The standing access is the read-only user [Invardia Support] in role sit_support_read (SELECT on schema sit); a close
-- never touches it, the other ScheduleIT users or the server's admin group (4a: never lose SQL access).
-- Open / Close / Consent are signed by a certificate whose user is a db_owner member; its private key is removed after
-- signing (an altered procedure loses its signature).
IF SCHEMA_ID(N'sitsupport') IS NULL EXEC (N'CREATE SCHEMA sitsupport AUTHORIZATION dbo');
GO
IF (SELECT principal_id FROM sys.schemas WHERE name = N'sitsupport') <> DATABASE_PRINCIPAL_ID(N'dbo') ALTER AUTHORIZATION ON SCHEMA::sitsupport TO dbo;
GO
IF OBJECT_ID(N'sitsupport.support_consent') IS NULL
    CREATE TABLE sitsupport.support_consent (
        id          tinyint       NOT NULL CONSTRAINT PK_support_consent PRIMARY KEY CONSTRAINT CK_support_consent_one CHECK (id = 1),
        level       nvarchar(16)  NOT NULL CONSTRAINT CK_support_consent_level CHECK (level IN (N'none', N'read', N'troubleshoot', N'setup')),
        app_id      uniqueidentifier NULL,
        updated_utc datetime2(3)  NOT NULL,
        source      nvarchar(20)  NOT NULL);
GO
IF OBJECT_ID(N'sitsupport.support_grants') IS NULL
    CREATE TABLE sitsupport.support_grants (
        grant_id     uniqueidentifier NOT NULL CONSTRAINT PK_support_grants PRIMARY KEY,
        role_name    sysname       NOT NULL CONSTRAINT CK_support_grants_role CHECK (role_name = N'db_owner'),
        pre_existing bit           NOT NULL,
        level        nvarchar(16)  NOT NULL,
        session_key  nvarchar(100) NULL,
        added_utc    datetime2(3)  NOT NULL,
        expires_utc  datetime2(3)  NOT NULL,
        closed_utc   datetime2(3)  NULL,
        closed_how   nvarchar(12)  NULL,
        reason       nvarchar(200) NOT NULL,
        ticket       nvarchar(40)  NULL,
        opened_by    nvarchar(200) NOT NULL,
        CONSTRAINT CK_support_grants_8h CHECK (expires_utc <= DATEADD(MINUTE, 481, added_utc)));
GO
IF DATABASE_PRINCIPAL_ID(N'sit_support') IS NULL CREATE ROLE sit_support;
IF DATABASE_PRINCIPAL_ID(N'sit_support_read') IS NULL CREATE ROLE sit_support_read;
GO
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportLevel
AS
BEGIN
    SET NOCOUNT ON;
    SELECT ISNULL((SELECT level FROM sitsupport.support_consent WHERE id = 1), N'none') AS level;
END
GO
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportClose @how nvarchar(10) = N'close', @quiet bit = 0
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    IF @how IS NULL OR @how NOT IN (N'close', N'expiry', N'consent') THROW 50111, N'close how: close, expiry or consent', 1;
    DECLARE @n int = 0, @id uniqueidentifier, @role sysname, @was bit, @now datetime2(3) = SYSUTCDATETIME();
    DECLARE c CURSOR LOCAL STATIC FOR
        SELECT grant_id, role_name, pre_existing FROM sitsupport.support_grants
        WHERE closed_utc IS NULL AND (@how <> N'expiry' OR expires_utc <= @now);
    OPEN c; FETCH NEXT FROM c INTO @id, @role, @was;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @role <> N'db_owner' THROW 50112, N'a marker names a role a support session never adds', 1;
        BEGIN TRAN;
        -- only what the session added: a role the app held before the session is left as it was (4c)
        IF @was = 0 AND DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NOT NULL AND IS_ROLEMEMBER(N'db_owner', N'Invardia Support') = 1
            ALTER ROLE db_owner DROP MEMBER [Invardia Support];
        UPDATE sitsupport.support_grants SET closed_utc = SYSUTCDATETIME(), closed_how = @how WHERE grant_id = @id;
        INSERT sit.audit (PartitionKey, RowKey, Doc)
        VALUES (FORMAT(SYSUTCDATETIME(), 'yyyyMM'), FORMAT(SYSUTCDATETIME(), 'yyyyMMddHHmmssfff') + N'-' + CONVERT(nvarchar(36), NEWID()),
                (SELECT N'support.close' AS Action, ISNULL(NULLIF(ORIGINAL_LOGIN(), N''), N'sitsupport') AS Actor, N'job' AS ActorSource, N'support|grant ' + CONVERT(nvarchar(36), @id) AS Target,
                        N'support session closed (' + @how + N'): ' + @role + N' removed' AS Details, N'ok' AS Outcome, CAST(0 AS bit) AS WhatIf, CONVERT(nvarchar(30), SYSUTCDATETIME(), 127) + N'Z' AS AtUtc FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
        COMMIT;
        SET @n += 1;
        FETCH NEXT FROM c INTO @id, @role, @was;
    END
    CLOSE c; DEALLOCATE c;
    -- the read-back runs ALWAYS (security review M2): with no open marker the app is no db_owner, unless the LATEST marker
    -- records that it held db_owner before (never an older one: re-check LOW 1); an unrecorded db_owner is removed, audited
    IF NOT EXISTS (SELECT 1 FROM sitsupport.support_grants WHERE closed_utc IS NULL)
       AND ISNULL((SELECT TOP (1) pre_existing FROM sitsupport.support_grants ORDER BY added_utc DESC), 0) = 0
       AND DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NOT NULL AND IS_ROLEMEMBER(N'db_owner', N'Invardia Support') = 1
    BEGIN
        ALTER ROLE db_owner DROP MEMBER [Invardia Support];
        INSERT sit.audit (PartitionKey, RowKey, Doc)
        VALUES (FORMAT(SYSUTCDATETIME(), 'yyyyMM'), FORMAT(SYSUTCDATETIME(), 'yyyyMMddHHmmssfff') + N'-' + CONVERT(nvarchar(36), NEWID()),
                (SELECT N'support.close.unrecorded' AS Action, ISNULL(NULLIF(ORIGINAL_LOGIN(), N''), N'sitsupport') AS Actor, N'job' AS ActorSource, N'support|db_owner' AS Target,
                        N'closed an unrecorded db_owner' + N' (' + @how + N')' AS Details, N'ok' AS Outcome, CAST(0 AS bit) AS WhatIf, CONVERT(nvarchar(30), SYSUTCDATETIME(), 127) + N'Z' AS AtUtc FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
        SET @n += 1;
    END
    IF @n > 0 AND NOT EXISTS (SELECT 1 FROM sitsupport.support_grants WHERE closed_utc IS NULL)
    BEGIN
        -- a session opened before the close never keeps the right: the app's sessions in this database end, and what
        -- survives is counted (security review L1: a failed KILL is never silent)
        DECLARE @sid varbinary(85) = (SELECT sid FROM sys.database_principals WHERE name = N'Invardia Support'), @spid int, @k nvarchar(40), @left int;
        DECLARE s CURSOR LOCAL STATIC FOR SELECT session_id FROM sys.dm_exec_sessions WHERE security_id = @sid AND session_id <> @@SPID;
        OPEN s; FETCH NEXT FROM s INTO @spid;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY SET @k = N'KILL ' + CONVERT(nvarchar(10), @spid); EXEC (@k); END TRY BEGIN CATCH SET @k = NULL; END CATCH
            FETCH NEXT FROM s INTO @spid;
        END
        CLOSE s; DEALLOCATE s;
        SET @left = (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE security_id = @sid AND session_id <> @@SPID);
        IF @left > 0
        BEGIN
            INSERT sit.audit (PartitionKey, RowKey, Doc)
            VALUES (FORMAT(SYSUTCDATETIME(), 'yyyyMM'), FORMAT(SYSUTCDATETIME(), 'yyyyMMddHHmmssfff') + N'-' + CONVERT(nvarchar(36), NEWID()),
                    (SELECT N'support.close.sessions' AS Action, ISNULL(NULLIF(ORIGINAL_LOGIN(), N''), N'sitsupport') AS Actor, N'job' AS ActorSource, N'support|sessions' AS Target,
                            CONCAT(@left, N' Support app session(s) survived the close') AS Details, N'error' AS Outcome, CAST(0 AS bit) AS WhatIf, CONVERT(nvarchar(30), SYSUTCDATETIME(), 127) + N'Z' AS AtUtc FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
            THROW 50114, N'the Support app still has open sessions in this database after the close', 1;
        END
    END
    -- the final read-back
    IF NOT EXISTS (SELECT 1 FROM sitsupport.support_grants WHERE closed_utc IS NULL)
       AND ISNULL((SELECT TOP (1) pre_existing FROM sitsupport.support_grants ORDER BY added_utc DESC), 0) = 0
       AND DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NOT NULL AND IS_ROLEMEMBER(N'db_owner', N'Invardia Support') = 1
        THROW 50113, N'the Support app is still db_owner after the close', 1;
    IF @quiet = 0 SELECT @n AS closed;
END
GO
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportOpen @reason nvarchar(200), @ticket nvarchar(40) = NULL, @openedBy nvarchar(200), @minutes int = 480,
    @sessionKey nvarchar(100) = NULL, @sessionStartUtc datetime2(3) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    EXEC sitsupport.usp_SupportClose @how = N'expiry', @quiet = 1;   -- a session past its time is closed first, never extended
    DECLARE @level nvarchar(16), @app uniqueidentifier;
    SELECT @level = level, @app = app_id FROM sitsupport.support_consent WHERE id = 1;
    -- consent first (SUPPORT-ACCESS-1): only troubleshoot / setup ever open admin; read and none never do
    IF ISNULL(@level, N'none') NOT IN (N'troubleshoot', N'setup') THROW 50101, N'the customer''s support level does not allow an admin session', 1;
    IF @reason IS NULL OR LEN(LTRIM(@reason)) < 3 THROW 50102, N'a support session needs a reason', 1;
    IF @openedBy IS NULL OR LEN(LTRIM(@openedBy)) < 3 THROW 50102, N'a support session needs who opened it', 1;
    IF @app IS NULL OR DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NULL
       OR (SELECT sid FROM sys.database_principals WHERE name = N'Invardia Support') <> CONVERT(varbinary(16), @app)
        THROW 50103, N'the Support app''s read-only user is missing or is not the app on record', 1;
    IF @minutes IS NULL OR @minutes < 1 SET @minutes = 1;
    IF @minutes > 480 SET @minutes = 480;   -- at most 8 hours (owner 2026-11-29)
    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    DECLARE @until datetime2(3) = DATEADD(MINUTE, @minutes, @now);
    -- ONE session, at most 8 hours in total from its own start (security review L2): a session key that ran out is never
    -- opened again, and every open of it ends by its first start + 8 hours
    -- a session or a ticket, or no admin (Invardia 2026-12-04)
    IF @sessionKey IS NULL OR LEN(@sessionKey) < 3 THROW 50106, N'support access is open without a session or ticket - admin not granted', 1;
    BEGIN
        DECLARE @first datetime2(3) = (SELECT MIN(added_utc) FROM sitsupport.support_grants WHERE session_key = @sessionKey);
        IF @sessionStartUtc IS NOT NULL AND (@first IS NULL OR @sessionStartUtc < @first) SET @first = @sessionStartUtc;
        IF EXISTS (SELECT 1 FROM sitsupport.support_grants WHERE session_key = @sessionKey AND closed_how = N'expiry')
            THROW 50105, N'this support session has run out - a new session is needed', 1;
        IF @first IS NOT NULL AND DATEADD(MINUTE, 480, @first) <= @now THROW 50105, N'this support session has run out - a new session is needed', 1;
        IF @first IS NOT NULL AND DATEADD(MINUTE, 480, @first) < @until SET @until = DATEADD(MINUTE, 480, @first);
    END
    BEGIN TRAN;
    IF EXISTS (SELECT 1 FROM sitsupport.support_grants WITH (UPDLOCK, HOLDLOCK) WHERE closed_utc IS NULL)
        -- a new open extends the open session, never past 8 hours from its own start
        UPDATE sitsupport.support_grants
        SET expires_utc = CASE WHEN @until > DATEADD(MINUTE, 480, added_utc) THEN DATEADD(MINUTE, 480, added_utc) WHEN @until > expires_utc THEN @until ELSE expires_utc END,
            reason = @reason, ticket = @ticket, session_key = ISNULL(session_key, @sessionKey)
        WHERE closed_utc IS NULL;
    ELSE
    BEGIN
        DECLARE @pre bit = CASE WHEN IS_ROLEMEMBER(N'db_owner', N'Invardia Support') = 1 THEN 1 ELSE 0 END;
        IF @pre = 0 ALTER ROLE db_owner ADD MEMBER [Invardia Support];
        -- the marker in the SAME transaction as the role add: never a role without its marker (4c)
        INSERT sitsupport.support_grants (grant_id, role_name, pre_existing, level, session_key, added_utc, expires_utc, reason, ticket, opened_by)
        VALUES (NEWID(), N'db_owner', @pre, @level, @sessionKey, @now, @until, @reason, @ticket, @openedBy);
    END
    INSERT sit.audit (PartitionKey, RowKey, Doc)
    VALUES (FORMAT(SYSUTCDATETIME(), 'yyyyMM'), FORMAT(SYSUTCDATETIME(), 'yyyyMMddHHmmssfff') + N'-' + CONVERT(nvarchar(36), NEWID()),
            (SELECT N'support.open' AS Action, LEFT(@openedBy, 200) AS Actor, N'job' AS ActorSource, N'support|' + ISNULL(@sessionKey, N'session') AS Target, @reason AS Reason,
                    CONCAT(N'support admin session open until ', CONVERT(nvarchar(30), @until, 127), N'Z (level ', @level, CASE WHEN @ticket IS NOT NULL THEN N', ticket ' + @ticket ELSE N'' END, N')') AS Details,
                    N'ok' AS Outcome, CAST(0 AS bit) AS WhatIf, @sessionKey AS CorrelationId, CONVERT(nvarchar(30), SYSUTCDATETIME(), 127) + N'Z' AS AtUtc FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
    COMMIT;
    IF IS_ROLEMEMBER(N'db_owner', N'Invardia Support') <> 1 THROW 50104, N'the Support app''s admin did not read back after the open', 1;
    SELECT grant_id AS grantId, role_name AS role, pre_existing AS preExisting, expires_utc AS untilUtc FROM sitsupport.support_grants WHERE closed_utc IS NULL;
END
GO
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportConsent @level nvarchar(16), @appId uniqueidentifier = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    -- an unknown level is 'none' (SUPPORT-ACCESS-1); the app id only when Invardia sends one, else the one on record
    IF @level IS NULL OR @level NOT IN (N'none', N'read', N'troubleshoot', N'setup') SET @level = N'none';
    DECLARE @app uniqueidentifier = ISNULL(@appId, (SELECT app_id FROM sitsupport.support_consent WHERE id = 1));
    IF @level <> N'none' AND @app IS NULL THROW 50121, N'no Support app on record for this support level', 1;
    -- read and none never keep an admin session
    IF @level IN (N'none', N'read') EXEC sitsupport.usp_SupportClose @how = N'consent', @quiet = 1;
    IF @level = N'none'
    BEGIN
        IF DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NOT NULL AND IS_ROLEMEMBER(N'sit_support_read', N'Invardia Support') = 1
            ALTER ROLE sit_support_read DROP MEMBER [Invardia Support];
    END
    ELSE
    BEGIN
        DECLARE @sid varbinary(16) = CONVERT(varbinary(16), @app), @c nvarchar(200);
        IF DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NULL
        BEGIN
            SET @c = N'CREATE USER [Invardia Support] WITH SID = ' + CONVERT(nvarchar(40), @sid, 1) + N', TYPE = E';
            EXEC (@c);
        END
        ELSE IF (SELECT sid FROM sys.database_principals WHERE name = N'Invardia Support') <> @sid
            THROW 50122, N'the database user Invardia Support belongs to another app - not changed', 1;
        IF IS_ROLEMEMBER(N'sit_support_read', N'Invardia Support') = 0 ALTER ROLE sit_support_read ADD MEMBER [Invardia Support];
    END
    IF EXISTS (SELECT 1 FROM sitsupport.support_consent WHERE id = 1)
        UPDATE sitsupport.support_consent SET level = @level, app_id = @app, updated_utc = SYSUTCDATETIME(), source = N'invardia' WHERE id = 1;
    ELSE
        INSERT sitsupport.support_consent (id, level, app_id, updated_utc, source) VALUES (1, @level, @app, SYSUTCDATETIME(), N'invardia');
    SELECT level, app_id AS appId FROM sitsupport.support_consent WHERE id = 1;
END
GO
IF DATABASE_PRINCIPAL_ID(N'sit_support_signer') IS NOT NULL DROP USER sit_support_signer;
IF CERT_ID(N'sit_support_signer') IS NOT NULL DROP CERTIFICATE sit_support_signer;
DECLARE @pw nvarchar(200) = CONVERT(nvarchar(36), NEWID()) + N'Aa1!' + CONVERT(nvarchar(36), NEWID());
EXEC (N'CREATE CERTIFICATE sit_support_signer ENCRYPTION BY PASSWORD = ''' + @pw + N''' WITH SUBJECT = ''ScheduleIT support access (sitsupport.usp_Support*)'', EXPIRY_DATE = ''20991231''');
CREATE USER sit_support_signer FROM CERTIFICATE sit_support_signer;
ALTER ROLE db_owner ADD MEMBER sit_support_signer;   -- adds / removes the Support app's db_owner, creates its read-only user
EXEC (N'ADD SIGNATURE TO sitsupport.usp_SupportOpen BY CERTIFICATE sit_support_signer WITH PASSWORD = ''' + @pw + N'''');
EXEC (N'ADD SIGNATURE TO sitsupport.usp_SupportClose BY CERTIFICATE sit_support_signer WITH PASSWORD = ''' + @pw + N'''');
EXEC (N'ADD SIGNATURE TO sitsupport.usp_SupportConsent BY CERTIFICATE sit_support_signer WITH PASSWORD = ''' + @pw + N'''');
ALTER CERTIFICATE sit_support_signer REMOVE PRIVATE KEY;
GO
-- who runs what (EXECUTE only, never a right on the tables): the support grant job reads the level and opens / closes;
-- the updater applies the consent and opens / closes the session Invardia reports; the watcher sweeps
GRANT EXECUTE ON sitsupport.usp_SupportLevel TO sit_support;
GRANT EXECUTE ON sitsupport.usp_SupportOpen TO sit_support;
GRANT EXECUTE ON sitsupport.usp_SupportClose TO sit_support;
GRANT EXECUTE ON sitsupport.usp_SupportConsent TO sit_updater;
GRANT EXECUTE ON sitsupport.usp_SupportOpen TO sit_updater;
GRANT EXECUTE ON sitsupport.usp_SupportClose TO sit_updater;
GRANT EXECUTE ON sitsupport.usp_SupportClose TO sit_watcher;
GRANT INSERT ON sit.audit TO sit_support;
GRANT SELECT, INSERT, UPDATE ON sit.runs TO sit_support;   -- its own run record (the cloud runner), as every job
GRANT SELECT ON sit.config TO sit_support;
GO
-- no ScheduleIT role may change or touch the support schema directly (security review M2); never DENY CONTROL, which
-- would also take the EXECUTE above away
DECLARE @r sysname, @d nvarchar(400);
DECLARE r CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.database_principals WHERE type = 'R' AND name LIKE N'sit[_]%';
OPEN r; FETCH NEXT FROM r INTO @r;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @d = N'DENY ALTER, TAKE OWNERSHIP, SELECT, INSERT, UPDATE, DELETE, REFERENCES ON SCHEMA::sitsupport TO ' + QUOTENAME(@r);
    EXEC (@d);
    FETCH NEXT FROM r INTO @r;
END
CLOSE r; DEALLOCATE r;
GO
