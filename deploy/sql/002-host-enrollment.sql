-- ScheduleIT: a NEW server's database user at enrollment, without any standing user-admin right (framework §12.23 P4).
-- ONE certificate-signed procedure; the updater may only EXECUTE it. It can do exactly one thing: add (or remove) the
-- contained user 'host-<name>' for a server's managed identity, in role sit_host. Run by the SQL admin (the Invardia
-- Support app) - idempotent: re-applying re-creates the certificate (a changed procedure loses its signature).
-- The private key is removed after signing: nothing else can ever be signed with it; nothing is stored or rotated.
CREATE OR ALTER PROCEDURE sit.usp_SetHostUser @name nvarchar(40), @appId uniqueidentifier = NULL, @remove bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF @name IS NULL OR LEN(@name) < 1 OR @name LIKE N'%[^a-z0-9-]%' COLLATE Latin1_General_BIN2 THROW 50001, N'host name: lower-case letters, digits and - only', 1;
    DECLARE @user sysname = N'host-' + @name, @sql nvarchar(max);
    IF @remove = 1
    BEGIN
        IF DATABASE_PRINCIPAL_ID(@user) IS NOT NULL
        BEGIN
            IF IS_ROLEMEMBER(N'sit_host', @user) = 1 BEGIN SET @sql = N'ALTER ROLE [sit_host] DROP MEMBER ' + QUOTENAME(@user); EXEC (@sql); END
            SET @sql = N'DROP USER ' + QUOTENAME(@user); EXEC (@sql);
        END
        -- the record of host users this procedure made (1.2.22, security review B2): only here is it written
        IF OBJECT_ID(N'sit.host_users') IS NOT NULL DELETE FROM sit.host_users WHERE Name = @user;
        RETURN;
    END
    IF @appId IS NULL THROW 50002, N'the server identity''s app id is required', 1;
    IF DATABASE_PRINCIPAL_ID(@user) IS NULL
    BEGIN
        -- Azure SQL Database: the Entra identity by its app id (no Graph lookup). Anything else = the test runner's SQL Server.
        IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
            SET @sql = N'CREATE USER ' + QUOTENAME(@user) + N' WITH SID = ' + CONVERT(nvarchar(64), CAST(@appId AS varbinary(16)), 1) + N', TYPE = E';
        ELSE
            SET @sql = N'CREATE USER ' + QUOTENAME(@user) + N' WITHOUT LOGIN';
        EXEC (@sql);
    END
    IF IS_ROLEMEMBER(N'sit_host', @user) = 0 BEGIN SET @sql = N'ALTER ROLE [sit_host] ADD MEMBER ' + QUOTENAME(@user); EXEC (@sql); END
    -- the record of host users this procedure made (1.2.22, security review B2): the updater leaves ONLY these servers out of
    -- the SQL audit, never a hosts row any server can write
    -- The app id recorded is the one the USER's SID says (1.2.22 review round 2 LOW, fixed in 1.2.24), never the caller's
    -- @appId: an existing host user keeps its own SID, so recording @appId could leave a different identity out of the
    -- audit. Azure SQL: an Entra user's SID is its app id (16 bytes). The test runner's SQL Server (WITHOUT LOGIN, no
    -- Entra SID) records @appId.
    DECLARE @recordId uniqueidentifier = @appId;
    IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    BEGIN
        SET @recordId = NULL;
        SELECT @recordId = CASE WHEN DATALENGTH(sid) = 16 THEN CAST(sid AS uniqueidentifier) END FROM sys.database_principals WHERE name = @user;
        IF @recordId IS NULL THROW 50003, N'the host user''s SID is not an Entra app id - it is not recorded', 1;
    END
    IF OBJECT_ID(N'sit.host_users') IS NOT NULL
    BEGIN
        UPDATE sit.host_users SET AppId = @recordId, EnrolledUtc = SYSUTCDATETIME() WHERE Name = @user;
        IF @@ROWCOUNT = 0 INSERT sit.host_users (Name, AppId) VALUES (@user, @recordId);
    END
END
GO
IF DATABASE_PRINCIPAL_ID(N'sit_host_enroll_signer') IS NOT NULL DROP USER sit_host_enroll_signer;
IF CERT_ID(N'sit_host_enroll_signer') IS NOT NULL DROP CERTIFICATE sit_host_enroll_signer;
DECLARE @pw nvarchar(200) = CONVERT(nvarchar(36), NEWID()) + N'Aa1!' + CONVERT(nvarchar(36), NEWID());
EXEC (N'CREATE CERTIFICATE sit_host_enroll_signer ENCRYPTION BY PASSWORD = ''' + @pw + N''' WITH SUBJECT = ''ScheduleIT host enrollment (sit.usp_SetHostUser)'', EXPIRY_DATE = ''20991231''');
CREATE USER sit_host_enroll_signer FROM CERTIFICATE sit_host_enroll_signer;
GRANT ALTER ANY USER TO sit_host_enroll_signer;
GRANT ALTER ON ROLE::sit_host TO sit_host_enroll_signer;
IF OBJECT_ID(N'sit.host_users') IS NOT NULL EXEC (N'GRANT SELECT, INSERT, UPDATE, DELETE ON sit.host_users TO sit_host_enroll_signer');   -- the procedure's own record (1.2.22)
EXEC (N'ADD SIGNATURE TO sit.usp_SetHostUser BY CERTIFICATE sit_host_enroll_signer WITH PASSWORD = ''' + @pw + N'''');
ALTER CERTIFICATE sit_host_enroll_signer REMOVE PRIVATE KEY;
GO
GRANT EXECUTE ON sit.usp_SetHostUser TO sit_updater;
GO
-- the record of host users (1.2.22, security review B2), backfilled by the ADMIN from the role itself: every Entra member of
-- sit_host (its SID is the identity's app id) that the record does not have yet - so servers enrolled before 1.2.22 are
-- known too. A member that is no longer in sit_host is dropped from the record.
IF OBJECT_ID(N'sit.host_users') IS NOT NULL
BEGIN
    INSERT sit.host_users (Name, AppId)
    SELECT m.name, CAST(m.sid AS uniqueidentifier)
    FROM sys.database_role_members x
    JOIN sys.database_principals r ON r.principal_id = x.role_principal_id
    JOIN sys.database_principals m ON m.principal_id = x.member_principal_id
    WHERE r.name = N'sit_host' AND m.type = 'E' AND DATALENGTH(m.sid) = 16
      AND NOT EXISTS (SELECT 1 FROM sit.host_users h WHERE h.Name = m.name);
    DELETE h FROM sit.host_users h
    WHERE NOT EXISTS (SELECT 1 FROM sys.database_role_members x
                      JOIN sys.database_principals r ON r.principal_id = x.role_principal_id
                      JOIN sys.database_principals m ON m.principal_id = x.member_principal_id
                      WHERE r.name = N'sit_host' AND m.name = h.Name);
END
GO
