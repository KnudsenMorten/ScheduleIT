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
-- SUPPORT-CHANGE-SIGNED-1 v1 point 5 / 6 (d) (1.2.48): the nonce + requestId of every signed support-session open, recorded
-- ONCE by sitsupport.usp_SupportOpen in the SAME transaction as the open (a second use of either = 'replay', nothing opened).
-- Append-only: rows are only inserted (an UPDATE is refused by its trigger), and removed only by the open's own purge once
-- they are more than 24 h past their expiry (the support job never acts on a message that old). No role holds a right on it.
IF OBJECT_ID(N'sitsupport.support_change_nonces') IS NULL
    CREATE TABLE sitsupport.support_change_nonces (
        nonce        char(32)         COLLATE Latin1_General_BIN2 NOT NULL CONSTRAINT PK_support_change_nonces PRIMARY KEY,
        request_id   uniqueidentifier NOT NULL CONSTRAINT UQ_support_change_nonces_request UNIQUE,
        expires_utc  datetime2(3)     NOT NULL,
        recorded_utc datetime2(3)     NOT NULL CONSTRAINT DF_support_change_nonces_recorded DEFAULT SYSUTCDATETIME(),
        requested_by nvarchar(200)    NOT NULL,
        ticket       nvarchar(40)     NULL,
        CONSTRAINT CK_support_change_nonces_hex CHECK (nonce NOT LIKE '%[^0-9a-f]%'));
GO
CREATE OR ALTER TRIGGER sitsupport.tr_support_change_nonces_append_only ON sitsupport.support_change_nonces INSTEAD OF UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    THROW 50109, N'sitsupport.support_change_nonces is append-only', 1;
END
GO
-- SUPPORT-CHANGE-SIGNED-1 for a SETTING change (1.2.48; Invardia 2026-12-11, option B - no new right, a strict consume): the
-- support job caj-sit-support writes ONE row here ONLY after it verified a signed setting request in full (point 5:
-- signature, schema, install, expiry, action setting + target { name }, bodySha256, ticket, level) - the setting name, the
-- SHA-256 of the EXACT value text (UTF-16LE, = HASHBYTES('SHA2_256', @value)), requestId and nonce, in the same transaction as
-- the nonce ledger (sitsupport.usp_SupportApproveSetting). sitsupport.usp_SupportSetSetting proceeds only when, IN ITS OWN
-- TRANSACTION, it marks an unconsumed row for exactly this setting + value hash + requestId, verified less than 15 minutes ago,
-- consumed. verified_utc is written by the DATABASE. Rows leave only by the approval's 24 h purge.
IF OBJECT_ID(N'sitsupport.support_setting_approvals') IS NULL
    CREATE TABLE sitsupport.support_setting_approvals (
        request_id   uniqueidentifier NOT NULL CONSTRAINT PK_support_setting_approvals PRIMARY KEY,
        nonce        char(32)         COLLATE Latin1_General_BIN2 NOT NULL CONSTRAINT UQ_support_setting_approvals_nonce UNIQUE,
        setting      nvarchar(40)     COLLATE Latin1_General_BIN2 NOT NULL,
        value_sha256 char(64)         COLLATE Latin1_General_BIN2 NOT NULL CONSTRAINT CK_support_setting_approvals_hex CHECK (value_sha256 NOT LIKE '%[^0-9a-f]%' AND LEN(value_sha256) = 64),
        verified_utc datetime2(3)     NOT NULL CONSTRAINT DF_support_setting_approvals_verified DEFAULT SYSUTCDATETIME(),
        expires_utc  datetime2(3)     NOT NULL,
        requested_by nvarchar(200)    NOT NULL,
        ticket       nvarchar(40)     NULL,
        consumed_utc datetime2(3)     NULL);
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
-- @requestId / @nonce / @expiresUtc / @requestedBy (1.2.48, SUPPORT-CHANGE-SIGNED-1): a signed open the support job VERIFIED
-- (its signature, install binding, expiry, target, body hash, ticket and level); its nonce and requestId are recorded in
-- sitsupport.support_change_nonces in the same transaction as the role and its marker - a nonce or requestId seen before is
-- 'replay' (THROW 50107) and nothing is opened. The updater's open of the session Invardia's record reports (the install's own
-- pull, outside the rule) passes none of them.
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportOpen @reason nvarchar(200), @ticket nvarchar(40) = NULL, @openedBy nvarchar(200), @minutes int = 480,
    @sessionKey nvarchar(100) = NULL, @sessionStartUtc datetime2(3) = NULL,
    @requestId uniqueidentifier = NULL, @nonce char(32) = NULL, @expiresUtc datetime2(3) = NULL, @requestedBy nvarchar(200) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    -- the signed request's ledger fields come all together, in their shape, or not at all
    IF (@requestId IS NOT NULL OR @nonce IS NOT NULL OR @expiresUtc IS NOT NULL OR @requestedBy IS NOT NULL)
       AND (@requestId IS NULL OR @nonce IS NULL OR @expiresUtc IS NULL OR @requestedBy IS NULL OR LEN(@nonce) <> 32
            OR @nonce COLLATE Latin1_General_BIN2 LIKE '%[^0-9a-f]%')
        THROW 50108, N'schema: a signed open names its requestId, nonce (32 lower-case hex), expiresUtc and requestedBy together', 1;
    EXEC sitsupport.usp_SupportClose @how = N'expiry', @quiet = 1;   -- a session past its time is closed first, never extended
    -- the ledger keeps a nonce at least 24 h past its expiry (the job refuses any message older than that)
    DELETE sitsupport.support_change_nonces WHERE expires_utc < DATEADD(HOUR, -24, SYSUTCDATETIME());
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
    IF @nonce IS NOT NULL
    BEGIN
        -- SUPPORT-CHANGE-SIGNED-1 point 6 (d): recorded ONCE, in THIS transaction - a copied message, a re-sent one or an
        -- old envelope in a fresh message is a replay; the primary key / unique key stop a race the check below misses
        IF EXISTS (SELECT 1 FROM sitsupport.support_change_nonces WITH (UPDLOCK, HOLDLOCK) WHERE nonce = @nonce OR request_id = @requestId)
            THROW 50107, N'replay: this signed request (its nonce or requestId) was used before - nothing opened', 1;
        INSERT sitsupport.support_change_nonces (nonce, request_id, expires_utc, requested_by, ticket) VALUES (@nonce, @requestId, @expiresUtc, LEFT(@requestedBy, 200), @ticket);
    END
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
                    CONCAT(N'support admin session open until ', CONVERT(nvarchar(30), @until, 127), N'Z (level ', @level, CASE WHEN @ticket IS NOT NULL THEN N', ticket ' + @ticket ELSE N'' END,
                           CASE WHEN @nonce IS NOT NULL THEN CONCAT(N', signed request ', CONVERT(nvarchar(36), @requestId), N' for ', LEFT(@requestedBy, 200), N', Support app ', CONVERT(nvarchar(36), @app)) ELSE N'' END, N')') AS Details,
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
-- SUPPORT-SETTABLE-1 (framework 2026-12-08; owner decision 371072cf, 2026-12-08: "A) Approve the lists, WITHOUT items 1-3"):
-- the ONE path by which the Invardia Support app changes a customer setting. The CLOSED, code-literal list is the VALUES
-- row below (its PowerShell twin: $script:SitSupportSettable in src/ScheduleIT/ScheduleIT.Support.ps1; a test keeps them
-- equal). "Hold alerts for one job for a while" is NOT on it: ScheduleIT has no time-bounded hold of a job's alerts (only
-- recurring quiet hours), and a new feature is not built for this list.
-- Every condition, checked here, in this order, before anything is written:
--   * the caller is the Support app's own database user [Invardia Support] (a person uses the portal);
--   * the customer's support level allows support changes: troubleshoot or setup (the levels that open a support session);
--   * a support session is open (an open, unexpired marker in support_grants - so the app is db_owner only now: the
--     procedure takes NO new right, and no role is granted EXECUTE on it);
--   * a ticket (letters, digits, -; the session's own ticket when the session has one) and a reason (3-200);
--   * the setting is on the list, and its value passes the same checks the portal's save applies;
--   * (1.2.47) Invardia's signature on the request (SUPPORT-CHANGE-SIGNED-1) - a direct SQL call has no engine to verify it,
--     so every such call is refused 'unsignedChange' and nothing is written or queued (below, before the write).
-- Through the normal save path: the two portal settings are written to sit.settings exactly as the portal writes them
-- (the same row, the same canonical text: web/src/AlertLevel.cs Format, web/src/NumberFormat.cs Choices); maintenance
-- windows and holiday calendars are queued as the SAME command the portal queues (sit.commands, edit set-maintenance /
-- set-rules), applied by the server agent with its normal rules, edition check and audit (job.edit).
-- Every call is audited (support.setting): the ticket, the reason, the setting, old -> new; a refusal as outcome refused
-- with its reason. Called outside a transaction only, so a refusal's audit row always stays.
-- SUPPORT-ACCESS-1 point 3 telemetry (1.2.48; Invardia ruling 2026-12-11: in-product, one narrow read procedure, the sitsupport
-- schema DENY kept): the watcher's heartbeat field SupportSessions. EXACTLY six fields of at most 20 markers, newest first -
-- openedUtc, untilUtc, closedUtc (NULL = still open or ended by itself: a marker closed by the expiry sweep), level, ticket,
-- sessionId. No reason, no openedBy, no person. sessionId ONLY from a session_key that is exactly
-- 'invardia:session:<lowercase guid>' (the session Invardia's record reported, opened by the updater); anything else - a
-- queue ticket key, an upper-case guid, any other text - is NULL, never the raw key. EXECUTE for sit_watcher only.
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportSessions
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (20) added_utc AS openedUtc, expires_utc AS untilUtc,
           CASE WHEN closed_how = N'expiry' THEN NULL ELSE closed_utc END AS closedUtc,
           level, ticket,
           CASE WHEN LEN(session_key) = 53 AND session_key COLLATE Latin1_General_BIN2 LIKE N'invardia:session:[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]' COLLATE Latin1_General_BIN2
                THEN SUBSTRING(session_key, 18, 36) ELSE NULL END AS sessionId
    FROM sitsupport.support_grants
    ORDER BY added_utc DESC, grant_id;
END
GO
-- the support job's ONE write for a signed setting change (1.2.48, option B): called only after caj-sit-support verified the
-- request in full (Test-SitSupportChangeSigned). Records the nonce + requestId in the ledger (a second use = 'replay') and the
-- approval, in ONE transaction. It changes no setting itself; usp_SupportSetSetting consumes the approval.
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportApproveSetting @setting nvarchar(40), @valueSha256 char(64), @requestId uniqueidentifier, @nonce char(32),
    @expiresUtc datetime2(3), @requestedBy nvarchar(200), @ticket nvarchar(40) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    IF @setting IS NULL OR @setting COLLATE Latin1_General_BIN2 NOT IN (N'alert-level-group', N'maintenance-window', N'holiday-calendar', N'number-format')
       OR @valueSha256 IS NULL OR LEN(@valueSha256) <> 64 OR @valueSha256 COLLATE Latin1_General_BIN2 LIKE '%[^0-9a-f]%'
       OR @requestId IS NULL OR @nonce IS NULL OR LEN(@nonce) <> 32 OR @nonce COLLATE Latin1_General_BIN2 LIKE '%[^0-9a-f]%'
       OR @expiresUtc IS NULL OR @requestedBy IS NULL OR LEN(@requestedBy) < 3
        THROW 50108, N'schema: a setting approval names a listed setting, the value''s SHA-256, requestId, nonce, expiresUtc and requestedBy', 1;
    -- the ledger keeps a nonce at least 24 h past its expiry; an approval is useful for 15 minutes, kept 24 h
    DELETE sitsupport.support_change_nonces WHERE expires_utc < DATEADD(HOUR, -24, SYSUTCDATETIME());
    DELETE sitsupport.support_setting_approvals WHERE verified_utc < DATEADD(HOUR, -24, SYSUTCDATETIME());
    BEGIN TRAN;
    IF EXISTS (SELECT 1 FROM sitsupport.support_change_nonces WITH (UPDLOCK, HOLDLOCK) WHERE nonce = @nonce OR request_id = @requestId)
        THROW 50107, N'replay: this signed request (its nonce or requestId) was used before - nothing approved', 1;
    INSERT sitsupport.support_change_nonces (nonce, request_id, expires_utc, requested_by, ticket) VALUES (@nonce, @requestId, @expiresUtc, LEFT(@requestedBy, 200), @ticket);
    INSERT sitsupport.support_setting_approvals (request_id, nonce, setting, value_sha256, expires_utc, requested_by, ticket) VALUES (@requestId, @nonce, @setting, @valueSha256, @expiresUtc, LEFT(@requestedBy, 200), @ticket);
    COMMIT;
    SELECT request_id AS requestId, setting, verified_utc AS verifiedUtc FROM sitsupport.support_setting_approvals WHERE request_id = @requestId;
END
GO
CREATE OR ALTER PROCEDURE sitsupport.usp_SupportSetSetting @setting nvarchar(100), @value nvarchar(2000), @ticket nvarchar(100) = NULL, @reason nvarchar(400) = NULL, @by nvarchar(400) = NULL,
    @requestId uniqueidentifier = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    IF @@TRANCOUNT > 0 THROW 50130, N'call sitsupport.usp_SupportSetSetting outside a transaction: its audit row must stay, also for a refusal', 1;
    -- THE CLOSED LIST (owner decision 371072cf)
    DECLARE @settable TABLE (k nvarchar(40) COLLATE Latin1_General_BIN2 NOT NULL PRIMARY KEY);
    INSERT @settable (k) VALUES (N'alert-level-group'), (N'maintenance-window'), (N'holiday-calendar'), (N'number-format');
    DECLARE @now datetime2(3) = SYSUTCDATETIME(), @why nvarchar(400) = NULL, @level nvarchar(16), @open bit = 0, @gTicket nvarchar(40), @gBy nvarchar(200),
            @rid nvarchar(32) = LOWER(REPLACE(CONVERT(nvarchar(36), NEWID()), N'-', N'')), @target nvarchar(400) = N'support|setting', @details nvarchar(2000),
            @before nvarchar(max), @after nvarchar(max), @name nvarchar(64), @new nvarchar(400), @host nvarchar(200), @payload nvarchar(2000);
    SET @setting = LTRIM(RTRIM(ISNULL(@setting, N''))); SET @ticket = NULLIF(LTRIM(RTRIM(@ticket)), N''); SET @reason = NULLIF(LTRIM(RTRIM(@reason)), N''); SET @by = NULLIF(LTRIM(RTRIM(@by)), N'');
    SELECT @level = level FROM sitsupport.support_consent WHERE id = 1;
    SELECT TOP (1) @open = 1, @gTicket = ticket, @gBy = opened_by FROM sitsupport.support_grants WHERE closed_utc IS NULL AND expires_utc > @now ORDER BY added_utc DESC;
    IF @by IS NULL SET @by = @gBy;
    -- the conditions, the first one that fails is the reason
    IF DATABASE_PRINCIPAL_ID(N'Invardia Support') IS NULL OR ISNULL(DATABASE_PRINCIPAL_ID(), -1) <> DATABASE_PRINCIPAL_ID(N'Invardia Support')
        SET @why = N'only the Invardia Support app saves through this path - a person changes settings in the portal';
    ELSE IF ISNULL(@level, N'none') NOT IN (N'troubleshoot', N'setup')
        SET @why = CONCAT(N'the customer''s support level is ', ISNULL(@level, N'none'), N' - support changes need troubleshoot or setup');
    ELSE IF @open = 0
        SET @why = N'no support session is open - a support change is made only inside an open support session';
    ELSE IF @ticket IS NULL OR LEN(@ticket) > 40 OR @ticket COLLATE Latin1_General_BIN2 LIKE N'%[^A-Za-z0-9-]%'
        SET @why = N'a support change names its ticket (letters, digits and -, up to 40 characters)';
    ELSE IF @gTicket IS NOT NULL AND @ticket COLLATE Latin1_General_BIN2 <> @gTicket COLLATE Latin1_General_BIN2
        SET @why = CONCAT(N'the ticket ', @ticket, N' is not the ticket of the open support session (', @gTicket, N')');
    ELSE IF @reason IS NULL OR LEN(@reason) < 3 OR LEN(@reason) > 200
        SET @why = N'a support change needs a reason (3-200 characters)';
    ELSE IF @by IS NULL OR LEN(@by) < 3 OR LEN(@by) > 200
        SET @why = N'a support change names who at Invardia makes it (3-200 characters)';
    ELSE IF NOT EXISTS (SELECT 1 FROM @settable WHERE k = @setting)
        SET @why = CONCAT(N'''', LEFT(@setting, 40), N''' is not on ScheduleIT''s support-settable list (', (SELECT STRING_AGG(CONVERT(nvarchar(40), k) COLLATE DATABASE_DEFAULT, N', ') WITHIN GROUP (ORDER BY k) FROM @settable), N')');
    ELSE IF @value IS NULL OR ISJSON(@value) = 0 OR LEFT(LTRIM(@value), 1) <> N'{'
        SET @why = N'the value is one JSON object';

    -- (5) the number format: the install's default, one of the portal's choices (web/src/NumberFormat.cs)
    IF @why IS NULL AND @setting = N'number-format'
    BEGIN
        SET @name = N'NumberFormatDefault';
        IF EXISTS (SELECT 1 FROM OPENJSON(@value) WHERE [key] COLLATE Latin1_General_BIN2 <> N'value') SET @why = N'number-format takes { "value": "<choice>" } only';
        ELSE
        BEGIN
            SELECT @new = c FROM (VALUES (N'auto'), (N'da-DK'), (N'en-US'), (N'en-GB'), (N'de-DE'), (N'sv-SE'), (N'nb-NO')) x(c)
            WHERE UPPER(c) COLLATE Latin1_General_BIN2 = UPPER(LTRIM(RTRIM(ISNULL(JSON_VALUE(@value, '$.value'), N'')))) COLLATE Latin1_General_BIN2;
            IF @new IS NULL SET @why = N'the number format: one of auto, da-DK, en-US, en-GB, de-DE, sv-SE, nb-NO';
        END
    END
    -- (1) the alert level of ONE job group (web/src/AlertLevel.cs Parse / Format). The install's own level is never changed
    -- here. There is no "off" level: critical alerts mail at every level, and every alert is recorded at every level.
    IF @why IS NULL AND @setting = N'alert-level-group'
    BEGIN
        SET @name = N'AlertLevel';
        DECLARE @g nvarchar(100) = LTRIM(RTRIM(JSON_VALUE(@value, '$.group'))), @gl nvarchar(40) = LOWER(LTRIM(RTRIM(JSON_VALUE(@value, '$.level')))),
                @cur nvarchar(400) = (SELECT Value FROM sit.settings WHERE Name = N'AlertLevel'), @rest nvarchar(400), @first nvarchar(400), @base nvarchar(20) = N'standard', @oldG nvarchar(20);
        DECLARE @groups TABLE (g nvarchar(40) COLLATE Latin1_General_BIN2 NOT NULL, l nvarchar(20) NOT NULL);
        IF EXISTS (SELECT 1 FROM OPENJSON(@value) WHERE [key] COLLATE Latin1_General_BIN2 NOT IN (N'group', N'level'))
            SET @why = N'alert-level-group takes { "group": "<job group>", "level": "critical | standard | everything" } only';
        ELSE IF @g IS NULL OR LEN(@g) > 40 OR @g COLLATE Latin1_General_BIN2 NOT LIKE N'[A-Za-z0-9]%' OR @g COLLATE Latin1_General_BIN2 LIKE N'%[^A-Za-z0-9 _.-]%'
            SET @why = CONCAT(N'the group name ''', LEFT(ISNULL(@g, N''), 40), N''': 1-40 letters, digits, space . _ -');
        ELSE IF ISNULL(@gl, N'') NOT IN (N'critical', N'standard', N'everything')
            SET @why = N'the alert level of a group: one of critical, standard, everything (there is no off: critical alerts mail at every level)';
        ELSE
        BEGIN
            -- the stored text "<level>[;<group>=<level>...]" read as the portal reads it (a part that cannot be read is left out)
            SET @rest = LTRIM(ISNULL(@cur, N''));
            WHILE LEFT(@rest, 1) = N';' SET @rest = LTRIM(SUBSTRING(@rest, 2, 400));
            SET @first = RTRIM(CASE WHEN CHARINDEX(N';', @rest) > 0 THEN LEFT(@rest, CHARINDEX(N';', @rest) - 1) ELSE @rest END);
            IF CHARINDEX(N'=', @first) = 0 AND LOWER(@first) IN (N'critical', N'standard', N'everything') SET @base = LOWER(@first);
            INSERT @groups (g, l)
            SELECT g, MAX(l) FROM (
                SELECT LTRIM(RTRIM(LEFT(p, CASE WHEN CHARINDEX(N'=', p) > 1 THEN CHARINDEX(N'=', p) - 1 ELSE 0 END))) AS g, LOWER(LTRIM(RTRIM(SUBSTRING(p, CHARINDEX(N'=', p) + 1, 400)))) AS l
                FROM (SELECT LTRIM(RTRIM([value])) AS p FROM STRING_SPLIT(ISNULL(@cur, N''), N';')) s WHERE CHARINDEX(N'=', p) > 1) x
            WHERE LEN(g) BETWEEN 1 AND 40 AND g COLLATE Latin1_General_BIN2 LIKE N'[A-Za-z0-9]%' AND g COLLATE Latin1_General_BIN2 NOT LIKE N'%[^A-Za-z0-9 _.-]%'
              AND l IN (N'critical', N'standard', N'everything')
            GROUP BY g;
            SET @oldG = ISNULL((SELECT TOP (1) l FROM @groups WHERE UPPER(g) = UPPER(@g) COLLATE Latin1_General_BIN2), @base);
            DELETE @groups WHERE UPPER(g) = UPPER(@g) COLLATE Latin1_General_BIN2;   -- the watcher matches a group in any case
            INSERT @groups (g, l) VALUES (@g, @gl);
            DELETE @groups WHERE l = @base;   -- a group at the install's own level adds nothing (as Format)
            SET @new = @base + ISNULL(N';' + (SELECT STRING_AGG(CONVERT(nvarchar(4000), (g COLLATE DATABASE_DEFAULT) + N'=' + l) COLLATE DATABASE_DEFAULT, N';') WITHIN GROUP (ORDER BY g) FROM @groups), N'');
            IF LEN(@new) > 400 SET @why = N'too many group levels: the setting holds at most 400 characters';
            ELSE
            BEGIN
                SET @before = (SELECT @g AS [group], @oldG AS level, @cur AS AlertLevel FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
                SET @after = (SELECT @g AS [group], @gl AS level, @new AS AlertLevel FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
                SET @details = CONCAT(N'alert level of group ', @g, N': ', @oldG, N' -> ', @gl, N' - the watcher applies it on its next run (within 5 minutes)');
            END
        END
    END
    IF @why IS NULL AND @setting = N'number-format'
    BEGIN
        DECLARE @nfOld nvarchar(400) = (SELECT Value FROM sit.settings WHERE Name = N'NumberFormatDefault');
        SET @before = CASE WHEN @nfOld IS NULL THEN NULL ELSE (SELECT @nfOld AS NumberFormatDefault FOR JSON PATH, WITHOUT_ARRAY_WRAPPER) END;
        SET @after = (SELECT @new AS NumberFormatDefault FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        SET @details = CONCAT(N'number format: ', ISNULL(@nfOld, N'(not set)'), N' -> ', @new);
    END
    -- (3) maintenance windows: add ONE one-off window (at most 14 days, as the agent checks) or remove one by its id
    IF @why IS NULL AND @setting = N'maintenance-window'
    BEGIN
        DECLARE @jl nvarchar(max) = (SELECT Content FROM sit.config WHERE Name = N'jobs.json'), @add nvarchar(2000) = JSON_QUERY(@value, '$.add'), @rem nvarchar(100) = JSON_VALUE(@value, '$.remove'),
                @scope nvarchar(20), @wname nvarchar(200), @wfrom datetime2(3), @wto datetime2(3), @wreason nvarchar(400);
        SET @target = N'joblist|jobs.json';
        IF EXISTS (SELECT 1 FROM OPENJSON(@value) WHERE [key] COLLATE Latin1_General_BIN2 NOT IN (N'add', N'remove')) OR (@add IS NULL AND @rem IS NULL) OR (@add IS NOT NULL AND @rem IS NOT NULL)
            SET @why = N'maintenance-window takes { "add": { scope, name, fromUtc, toUtc, reason } } or { "remove": "<window id>" }';
        ELSE IF @rem IS NOT NULL
        BEGIN
            IF @rem COLLATE Latin1_General_BIN2 LIKE N'%[^A-Za-z0-9-]%' OR LEN(@rem) NOT BETWEEN 1 AND 40 SET @why = N'the window id: letters, digits and -';
            ELSE IF ISJSON(@jl) = 1 SET @before = (SELECT TOP (1) [value] FROM OPENJSON(@jl, '$.rules.maintenance') WHERE JSON_VALUE([value], '$.id') = @rem);
            IF @why IS NULL AND @before IS NULL SET @why = CONCAT(N'there is no maintenance window ', @rem);
            IF @why IS NULL
            BEGIN
                SET @payload = (SELECT N'set-maintenance' AS op, @rem AS removeId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
                SET @details = CONCAT(N'maintenance window ', @rem, N' removed');
            END
        END
        ELSE
        BEGIN
            SET @scope = JSON_VALUE(@add, '$.scope'); SET @wname = LTRIM(RTRIM(ISNULL(JSON_VALUE(@add, '$.name'), N''))); SET @wreason = LTRIM(RTRIM(ISNULL(JSON_VALUE(@add, '$.reason'), @reason)));
            SET @wfrom = CASE WHEN JSON_VALUE(@add, '$.fromUtc') LIKE N'%Z' THEN TRY_CONVERT(datetime2(3), JSON_VALUE(@add, '$.fromUtc'), 127) END;
            SET @wto = CASE WHEN JSON_VALUE(@add, '$.toUtc') LIKE N'%Z' THEN TRY_CONVERT(datetime2(3), JSON_VALUE(@add, '$.toUtc'), 127) END;
            IF EXISTS (SELECT 1 FROM OPENJSON(@add) WHERE [key] COLLATE Latin1_General_BIN2 NOT IN (N'scope', N'name', N'fromUtc', N'toUtc', N'reason'))
                SET @why = N'a support maintenance window is one-off: scope, name, fromUtc, toUtc, reason only (no repeat, no catch-up)';
            ELSE IF ISNULL(@scope, N'') COLLATE Latin1_General_BIN2 NOT IN (N'all', N'group', N'host') SET @why = N'scope must be all|group|host';
            ELSE IF @scope <> N'all' AND (LEN(@wname) = 0 OR LEN(@wname) > 100) SET @why = N'a group or server window names its group or server (up to 100 characters)';
            ELSE IF LEN(@wname) > 100 OR LEN(@wreason) > 200 SET @why = N'the name is at most 100 and the reason at most 200 characters';
            ELSE IF @wfrom IS NULL OR @wto IS NULL SET @why = N'fromUtc and toUtc are ISO-8601 UTC times (ending in Z)';
            ELSE IF @wto <= @wfrom SET @why = N'the window must end after it starts';
            ELSE IF DATEDIFF(MINUTE, @wfrom, @wto) > 14 * 24 * 60 SET @why = N'a maintenance window is at most 14 days';
            ELSE IF @wto <= @now SET @why = N'the window has already ended';
            ELSE
            BEGIN
                SET @after = (SELECT @scope AS scope, @wname AS name, CONVERT(nvarchar(30), @wfrom, 127) + N'Z' AS fromUtc, CONVERT(nvarchar(30), @wto, 127) + N'Z' AS toUtc, @wreason AS reason FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
                SET @payload = (SELECT N'set-maintenance' AS op, JSON_QUERY(@after) AS [window] FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
                SET @details = CONCAT(N'maintenance window ', @scope, CASE WHEN @wname <> N'' THEN N' ' + @wname ELSE N'' END, N' ', CONVERT(nvarchar(16), @wfrom, 120), N'Z - ', CONVERT(nvarchar(16), @wto, 120), N'Z added');
            END
        END
    END
    -- (4) holiday calendars: set one named calendar (holidays dk | none, extra days MM-dd) or remove it
    IF @why IS NULL AND @setting = N'holiday-calendar'
    BEGIN
        DECLARE @jl2 nvarchar(max) = (SELECT Content FROM sit.config WHERE Name = N'jobs.json'), @cn nvarchar(100) = LTRIM(RTRIM(JSON_VALUE(@value, '$.name'))),
                @hol nvarchar(20) = JSON_VALUE(@value, '$.holidays'), @extra nvarchar(2000) = JSON_QUERY(@value, '$.extraDays'), @remove nvarchar(10) = JSON_VALUE(@value, '$.remove'), @cal nvarchar(2000);
        SET @target = N'joblist|jobs.json';
        IF EXISTS (SELECT 1 FROM OPENJSON(@value) WHERE [key] COLLATE Latin1_General_BIN2 NOT IN (N'name', N'holidays', N'extraDays', N'remove'))
            SET @why = N'holiday-calendar takes { "name", "holidays": "dk | none", "extraDays": ["MM-dd"] } or { "name", "remove": true }';
        ELSE IF @cn IS NULL OR LEN(@cn) > 40 OR @cn COLLATE Latin1_General_BIN2 NOT LIKE N'[A-Za-z0-9]%' OR @cn COLLATE Latin1_General_BIN2 LIKE N'%[^A-Za-z0-9 _-]%'
            SET @why = N'the calendar name: 1-40 letters, digits, space, _ and -';
        ELSE IF @remove IS NOT NULL AND (@remove <> N'true' OR @hol IS NOT NULL OR @extra IS NOT NULL)
            SET @why = N'remove a calendar with { "name", "remove": true } alone';
        ELSE IF @remove IS NULL AND ISNULL(@hol, N'') COLLATE Latin1_General_BIN2 NOT IN (N'dk', N'none')
            SET @why = N'holidays must be dk|none';
        ELSE IF @remove IS NULL AND JSON_VALUE(@value, '$.extraDays') IS NOT NULL
            SET @why = N'extraDays is a list of MM-dd';
        ELSE IF @remove IS NULL AND @extra IS NOT NULL AND (LEFT(LTRIM(@extra), 1) <> N'[' OR (SELECT COUNT(*) FROM OPENJSON(@extra)) > 60
                 OR EXISTS (SELECT 1 FROM OPENJSON(@extra) WHERE [type] <> 1 OR [value] COLLATE Latin1_General_BIN2 NOT LIKE N'[01][0-9]-[0-3][0-9]' OR LEFT([value], 2) NOT BETWEEN N'01' AND N'12' OR RIGHT([value], 2) NOT BETWEEN N'01' AND N'31'))
            SET @why = N'extraDays is a list of at most 60 days, each MM-dd';
        ELSE
        BEGIN
            IF ISJSON(@jl2) = 1 SET @before = JSON_QUERY(@jl2, N'$.rules.calendars."' + @cn + N'"');
            IF @remove = N'true' AND @before IS NULL SET @why = CONCAT(N'there is no calendar ', @cn);
            ELSE
            BEGIN
                SET @cal = CASE WHEN @remove = N'true' THEN N'null'
                    ELSE (SELECT @hol AS holidays, JSON_QUERY(ISNULL((SELECT N'[' + STRING_AGG((N'"' + d.v + N'"') COLLATE DATABASE_DEFAULT, N',') WITHIN GROUP (ORDER BY d.v) + N']'
                        FROM (SELECT DISTINCT CONVERT(nvarchar(10), [value]) AS v FROM OPENJSON(ISNULL(@extra, N'[]'))) d), N'[]')) AS extraDays FOR JSON PATH, WITHOUT_ARRAY_WRAPPER) END;
                -- the name is letters, digits, space, _ and - only (checked above): safe as a JSON key
                SET @payload = N'{"op":"set-rules","calendars":{"' + @cn + N'":' + @cal + N'}}';
                SET @after = CASE WHEN @remove = N'true' THEN NULL ELSE @cal END;
                SET @details = CASE WHEN @remove = N'true' THEN CONCAT(N'holiday calendar ', @cn, N' removed') ELSE CONCAT(N'holiday calendar ', @cn, N': ', @hol) END;
            END
        END
    END
    -- the job-list settings go to the freshest active server's agent, as the portal routes them (ADMIN-UX-1 phase 2)
    IF @why IS NULL AND @payload IS NOT NULL
    BEGIN
        ;WITH h AS (SELECT LOWER(RowKey) AS n, JSON_VALUE(Doc, '$.State') AS st FROM sit.hosts WHERE PartitionKey = N'host'),
              a AS (SELECT LOWER(RowKey) AS n, TRY_CONVERT(datetime2, JSON_VALUE(Doc, '$.HeartbeatUtc'), 127) AS hb FROM sit.agents WHERE PartitionKey = N'agent')
        SELECT TOP (1) @host = x.n FROM (SELECT n FROM h WHERE st = N'Active' UNION SELECT a.n FROM a WHERE NOT EXISTS (SELECT 1 FROM h WHERE h.n = a.n)) x
        WHERE x.n <> N'' ORDER BY (SELECT MAX(hb) FROM a WHERE a.n = x.n) DESC, x.n;
        IF @host IS NULL SET @why = N'no active ScheduleIT server to apply the change - add or resume a server first';
    END
    -- SUPPORT-CHANGE-SIGNED-1 v1 (framework; owner decision 500b88c4, 2026-12-10, option A; SECURITY-BASELINE-1 v3 point 2,
    -- 1.2.47): this call is an APPLICATION change request - the Support app has no ID token, so its own token proves only
    -- "the Support app called". It may change a setting only on Invardia's signature, verified by ScheduleIT's ENGINE itself -
    -- and this path is a direct SQL call with no engine in front of it (a procedure cannot verify an RSA signature): so EVERY
    -- call that passed the checks above is refused here with the fixed reason code, audited, and nothing is written or queued.
    -- (A request with a defect is refused by that defect first - nothing is written either way.) The support-session OPEN is
    -- verified since 1.2.48 (caj-sit-support); how a signed SETTING reaches an engine is open with Invardia. The write path
    -- below stays for it. The PowerShell twin of the text: Get-SitSupportUnsignedReason.
    -- 1.2.48 (Invardia 2026-12-11, option B, a STRICT consume): the call names the requestId of a signed setting request that
    -- caj-sit-support VERIFIED in full and recorded in sitsupport.support_setting_approvals. Here, IN THIS CALL'S OWN
    -- TRANSACTION (the one the write below commits in), exactly one unconsumed approval for this setting + the SHA-256 of
    -- this exact @value (UTF-16LE, HASHBYTES) + requestId, verified less than 15 minutes ago, is marked consumed - else the
    -- call is refused with the fixed reason code (the full reason in the audit row's Details), nothing written.
    DECLARE @sigWhy nvarchar(200) = NULL, @vh char(64) = LOWER(CONVERT(char(64), HASHBYTES('SHA2_256', @value), 2)), @sigBy nvarchar(200) = NULL;
    IF @why IS NULL
    BEGIN
        IF @requestId IS NULL SET @sigWhy = N'no signed request is named (@requestId)';
        ELSE
        BEGIN
            BEGIN TRAN;
            UPDATE sitsupport.support_setting_approvals SET consumed_utc = SYSUTCDATETIME(), @sigBy = requested_by
            WHERE request_id = @requestId AND setting = @setting COLLATE Latin1_General_BIN2 AND value_sha256 = @vh
              AND consumed_utc IS NULL AND verified_utc > DATEADD(MINUTE, -15, SYSUTCDATETIME());
            IF @@ROWCOUNT <> 1
            BEGIN
                ROLLBACK;
                SET @sigWhy = CASE
                    WHEN NOT EXISTS (SELECT 1 FROM sitsupport.support_setting_approvals WHERE request_id = @requestId) THEN N'no verified signed request with this requestId'
                    WHEN EXISTS (SELECT 1 FROM sitsupport.support_setting_approvals WHERE request_id = @requestId AND consumed_utc IS NOT NULL) THEN N'replay: its verified request was used before'
                    WHEN EXISTS (SELECT 1 FROM sitsupport.support_setting_approvals WHERE request_id = @requestId AND (setting <> @setting COLLATE Latin1_General_BIN2 OR value_sha256 <> @vh)) THEN N'the verified request is for another setting or value'
                    ELSE N'the verified request is older than 15 minutes' END;
            END
        END
        IF @sigWhy IS NOT NULL SET @why = N'unsignedChange: an application change request needs Invardia''s signature (SUPPORT-CHANGE-SIGNED-1)';
    END

    DECLARE @actor nvarchar(200) = LEFT(COALESCE(@by, @gBy, USER_NAME(), N'Invardia support'), 200);
    IF @why IS NOT NULL
    BEGIN
        -- the refusal, audited (autocommitted: no transaction is open), then raised. AfterJson = what was asked (JSON text,
        -- held in a variable so it stays a string in the row)
        DECLARE @asked nvarchar(max) = (SELECT LEFT(@setting, 40) AS setting, JSON_QUERY(CASE WHEN ISJSON(@value) = 1 AND LEFT(LTRIM(@value), 1) = N'{' AND LEN(@value) <= 1000 THEN @value END) AS requested FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        DECLARE @refusal nvarchar(max) = (SELECT N'support.setting' AS Action, @actor AS Actor, N'api' AS ActorSource, CASE WHEN @name IS NULL THEN @target ELSE N'setting|' + @name END AS Target,
            CONCAT(N'support change refused: ', LEFT(@setting, 40), CASE WHEN @ticket IS NOT NULL THEN N' (ticket ' + LEFT(@ticket, 40) + N')' ELSE N'' END, CASE WHEN @sigWhy IS NOT NULL THEN N' - ' + @sigWhy ELSE N'' END) AS Details,
            LEFT(@reason, 400) AS Reason, N'refused' AS Outcome, @why AS Error, CAST(0 AS bit) AS WhatIf, @asked AS AfterJson, @rid AS CorrelationId,
            CONVERT(nvarchar(30), @now, 127) + N'Z' AS AtUtc FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        INSERT sit.audit (PartitionKey, RowKey, Doc) VALUES (FORMAT(@now, 'yyyyMM'), FORMAT(@now, 'yyyyMMddHHmmssfff') + N'-' + @rid, @refusal);
        THROW 50131, @why, 1;
    END
    -- the change and its audit row in ONE transaction
    DECLARE @ok nvarchar(max) = (SELECT N'support.setting' AS Action, @actor AS Actor, N'api' AS ActorSource, CASE WHEN @name IS NULL THEN @target ELSE N'setting|' + @name END AS Target,
        CONCAT(N'support change (ticket ', @ticket, N'): ', @details, CASE WHEN @host IS NOT NULL THEN N' - queued for the agent of ' + @host ELSE N'' END,
               N' - signed request ', CONVERT(nvarchar(36), @requestId), N' for ', @sigBy) AS Details,
        @reason AS Reason, N'ok' AS Outcome, CAST(0 AS bit) AS WhatIf, @before AS BeforeJson, @after AS AfterJson, @rid AS CorrelationId,
        CONVERT(nvarchar(30), @now, 127) + N'Z' AS AtUtc FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
    DECLARE @setBy nvarchar(200) = LEFT(CONCAT(@actor, N' (Invardia support, ticket ', @ticket, N')'), 200);
    -- the transaction is the one the approval was consumed in (opened above): consume + write + audit commit together
    IF @@TRANCOUNT <> 1 THROW 50132, N'the setting write runs only in the transaction that consumed its verified request', 1;
    IF @name IS NOT NULL
    BEGIN
        -- the row the portal's save writes (web/src/Store.cs SetSetting)
        UPDATE sit.settings SET Value = @new, SetBy = @setBy, SetUtc = SYSUTCDATETIME() WHERE Name = @name;
        IF @@ROWCOUNT = 0 INSERT sit.settings (Name, Value, SetBy) VALUES (@name, @new, @setBy);
    END
    ELSE
    BEGIN
        -- the command the portal queues (POST /api/commands, edit set-maintenance / set-rules); the agent's job.edit row
        -- carries the same request id
        DECLARE @cmd nvarchar(max) = (SELECT N'edit' AS Action, N'' AS JobId, @payload AS Payload, @setBy AS RequestedBy, LEFT(@reason, 300) AS Reason, N'Queued' AS Status,
            CONVERT(nvarchar(30), @now, 127) + N'Z' AS QueuedUtc, @rid AS RequestId FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
        INSERT sit.commands (PartitionKey, RowKey, Doc) VALUES (@host, FORMAT(@now, 'yyyyMMddHHmmssfff') + N'-' + LEFT(@rid, 6), @cmd);
    END
    INSERT sit.audit (PartitionKey, RowKey, Doc) VALUES (FORMAT(@now, 'yyyyMM'), FORMAT(@now, 'yyyyMMddHHmmssfff') + N'-' + @rid, @ok);
    COMMIT;
    SELECT @setting AS setting, N'ok' AS outcome, CASE WHEN @name IS NULL THEN N'queued' ELSE N'saved' END AS how, @name AS name, @new AS value,
           CASE WHEN @host IS NULL THEN NULL ELSE @host + N'|' + FORMAT(@now, 'yyyyMMddHHmmssfff') + N'-' + LEFT(@rid, 6) END AS command, @rid AS requestId;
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
GRANT EXECUTE ON sitsupport.usp_SupportApproveSetting TO sit_support;   -- 1.2.48 option B: the job's approval of a VERIFIED signed setting change
GRANT EXECUTE ON sitsupport.usp_SupportConsent TO sit_updater;
GRANT EXECUTE ON sitsupport.usp_SupportOpen TO sit_updater;
GRANT EXECUTE ON sitsupport.usp_SupportClose TO sit_updater;
GRANT EXECUTE ON sitsupport.usp_SupportClose TO sit_watcher;
GRANT EXECUTE ON sitsupport.usp_SupportSessions TO sit_watcher;   -- 1.2.48: SUPPORT-ACCESS-1 point 3 telemetry (SupportSessions + sessionId); Invardia ruling 2026-12-11: in-product, one narrow read procedure, the sitsupport schema DENY kept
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
