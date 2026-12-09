-- ScheduleIT: schema + grant changes WITHOUT an admin (framework §12.23 P4 / P9 "five years without contact").
-- Run ONCE by the SQL admin (the Invardia Support app); afterwards every release is applied by the updater alone:
--   * DDL on schema sit only (tables, views, procedures) - deploy/sql/001-schema.sql is idempotent
--   * grants ONLY through sit.usp_ApplyGrant, signed by a certificate whose private key is removed after signing. Hard
--     rules: grantee = a sit_* role, permission in SELECT / INSERT / UPDATE / DELETE / EXECUTE, object = an existing object
--     of schema sit. Never a fixed db_* role, never a security or database-level right (those stay admin-only).
-- Schema sit is owned by a DEDICATED principal with NO right of its own (Invardia review 2026-11-20): a procedure the
-- updater creates in sit - WITH EXECUTE AS OWNER or through an ownership chain - then runs as / chains to sit_schema_owner,
-- never to dbo, so "DDL on sit" can never become db_owner. Transferring the schema DROPS EVERY GRANT on the schema AND on
-- every object in it (Azure SQL, found 2026-11-20 02:08Z: 68 grants lost, restored by Invardia in ~2 min). So the transfer
-- runs in ONE transaction that snapshots every object grant in sit first and restores exactly that list after it.
IF DATABASE_PRINCIPAL_ID(N'sit_schema_owner') IS NULL CREATE USER sit_schema_owner WITHOUT LOGIN;
IF (SELECT principal_id FROM sys.schemas WHERE name = N'sit') <> DATABASE_PRINCIPAL_ID(N'sit_schema_owner')
BEGIN
    SET XACT_ABORT ON;
    BEGIN TRAN;
    DECLARE @g TABLE (stmt nvarchar(800));
    INSERT @g (stmt)
    SELECT N'GRANT ' + p.permission_name + N' ON ' + QUOTENAME(s.name) + N'.' + QUOTENAME(o.name)
           + N' TO ' + QUOTENAME(USER_NAME(p.grantee_principal_id)) + CASE p.state WHEN 'W' THEN N' WITH GRANT OPTION' ELSE N'' END
    FROM sys.database_permissions p JOIN sys.objects o ON o.object_id = p.major_id JOIN sys.schemas s ON s.schema_id = o.schema_id
    WHERE p.class = 1 AND p.minor_id = 0 AND s.name = N'sit' AND p.state IN ('G', 'W');
    INSERT @g (stmt)   -- DENYs too, so nothing gets looser
    SELECT N'DENY ' + p.permission_name + N' ON ' + QUOTENAME(s.name) + N'.' + QUOTENAME(o.name) + N' TO ' + QUOTENAME(USER_NAME(p.grantee_principal_id))
    FROM sys.database_permissions p JOIN sys.objects o ON o.object_id = p.major_id JOIN sys.schemas s ON s.schema_id = o.schema_id
    WHERE p.class = 1 AND p.minor_id = 0 AND s.name = N'sit' AND p.state = 'D';
    ALTER AUTHORIZATION ON SCHEMA::sit TO sit_schema_owner;
    DECLARE @s nvarchar(800);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT stmt FROM @g;
    OPEN c; FETCH NEXT FROM c INTO @s;
    WHILE @@FETCH_STATUS = 0 BEGIN EXEC (@s); FETCH NEXT FROM c INTO @s; END
    CLOSE c; DEALLOCATE c;
    COMMIT;
END
GO
GRANT CREATE TABLE, CREATE VIEW, CREATE PROCEDURE TO sit_updater;
GRANT ALTER ON SCHEMA::sit TO sit_updater;
GO
CREATE OR ALTER PROCEDURE sit.usp_ApplyGrant @role sysname, @permission nvarchar(20), @object sysname
AS
BEGIN
    SET NOCOUNT ON;
    IF @role NOT IN (N'sit_host', N'sit_web', N'sit_watcher', N'sit_updater', N'sit_job', N'sit_commands', N'sit_pkgrun', N'sit_imagepatch') OR DATABASE_PRINCIPAL_ID(@role) IS NULL
        THROW 50011, N'grantee must be one of ScheduleIT''s own roles', 1;
    IF @permission NOT IN (N'SELECT', N'INSERT', N'UPDATE', N'DELETE', N'EXECUTE') THROW 50012, N'only SELECT / INSERT / UPDATE / DELETE / EXECUTE', 1;
    -- the image-patch role holds ONE right, whatever grants.json says (owner decision c0921405: "may only ADD rows to one
    -- new ScheduleIT table; no read, no other table") - enforced here, in the signed procedure, not only by the list
    IF @role = N'sit_imagepatch' AND NOT (@permission = N'INSERT' AND @object = N'security_releases')
        THROW 50014, N'sit_imagepatch may only be granted INSERT on sit.security_releases', 1;
    -- the audit trail is append-only (framework AUDIT-1.3, 1.2.21 review J5): no role is ever granted UPDATE or DELETE on
    -- sit.audit, whatever grants.json says - enforced here, in the signed procedure, as the image-patch pin above. (This
    -- file is applied by the SQL admin only - the installer's Deploy-SitSql.ps1 or Set-SitUpdaterDdl.ps1 - which signs the
    -- procedure again with a new certificate; the updater never alters it, so a live install keeps its signed procedure
    -- until the installer runs again.)
    IF @object = N'audit' COLLATE Latin1_General_CI_AS AND @permission IN (N'UPDATE', N'DELETE')
        THROW 50015, N'the audit trail is append-only: UPDATE or DELETE on sit.audit is never granted', 1;
    -- the statistics procedures (owner decisions d7f82991 / 7469e135) hold only the grants the admin run gives (005 / 006):
    -- never through the release path, whatever their schema (1.2.33 release review round 1, m1; lane l39e)
    IF @object LIKE N'%usp[_]DatabaseStats%' COLLATE Latin1_General_CI_AS OR @object LIKE N'%usp[_]RefreshStatistics%' COLLATE Latin1_General_CI_AS
        THROW 50016, N'the statistics procedure is never granted through the release path (deploy/sql/005-database-stats.sql / 006-refresh-statistics.sql give its grants)', 1;
    -- only an object of schema sit: a name with a schema, brackets or any other character is refused before the lookup
    IF @object IS NULL OR @object LIKE N'%[^A-Za-z0-9_]%' COLLATE Latin1_General_BIN2 OR OBJECT_ID(N'sit.' + QUOTENAME(@object)) IS NULL
        THROW 50013, N'object must be an existing object of schema sit', 1;
    DECLARE @sql nvarchar(400) = N'GRANT ' + @permission + N' ON sit.' + QUOTENAME(@object) + N' TO ' + QUOTENAME(@role);
    EXEC (@sql);
END
GO
-- read-only: EVERY object grant / deny in schema sit (the updater alone sees only its own), for the before / after diff
-- of each schema update (Invardia 2026-11-27, option b). Signed by the same certificate below; returns rows, changes nothing.
CREATE OR ALTER PROCEDURE sit.usp_ListGrants
AS
BEGIN
    SET NOCOUNT ON;
    SELECT CAST(p.state AS nvarchar(2)) COLLATE DATABASE_DEFAULT + N'|' + CAST(p.permission_name AS nvarchar(128)) COLLATE DATABASE_DEFAULT + N'|'
           + CAST(o.name AS nvarchar(128)) COLLATE DATABASE_DEFAULT + N'|' + CAST(USER_NAME(p.grantee_principal_id) AS nvarchar(128)) COLLATE DATABASE_DEFAULT AS g
    FROM sys.database_permissions p JOIN sys.objects o ON o.object_id = p.major_id
    WHERE p.class = 1 AND p.minor_id = 0 AND o.schema_id = SCHEMA_ID(N'sit');
END
GO
IF DATABASE_PRINCIPAL_ID(N'sit_grant_signer') IS NOT NULL DROP USER sit_grant_signer;
IF CERT_ID(N'sit_grant_signer') IS NOT NULL DROP CERTIFICATE sit_grant_signer;
DECLARE @pw nvarchar(200) = CONVERT(nvarchar(36), NEWID()) + N'Aa1!' + CONVERT(nvarchar(36), NEWID());
EXEC (N'CREATE CERTIFICATE sit_grant_signer ENCRYPTION BY PASSWORD = ''' + @pw + N''' WITH SUBJECT = ''ScheduleIT release grants (sit.usp_ApplyGrant)'', EXPIRY_DATE = ''20991231''');
CREATE USER sit_grant_signer FROM CERTIFICATE sit_grant_signer;
GRANT CONTROL ON SCHEMA::sit TO sit_grant_signer;   -- grants object permissions in schema sit, nothing outside it
EXEC (N'ADD SIGNATURE TO sit.usp_ApplyGrant BY CERTIFICATE sit_grant_signer WITH PASSWORD = ''' + @pw + N'''');
EXEC (N'ADD SIGNATURE TO sit.usp_ListGrants BY CERTIFICATE sit_grant_signer WITH PASSWORD = ''' + @pw + N'''');
ALTER CERTIFICATE sit_grant_signer REMOVE PRIVATE KEY;
GO
GRANT EXECUTE ON sit.usp_ApplyGrant TO sit_updater;
GRANT EXECUTE ON sit.usp_ListGrants TO sit_updater;
GO
