-- ScheduleIT schema (owner 2026-11-19: "sql now"). Idempotent: every statement checks before it creates.
-- One table per former Storage table, same keys (PartitionKey, RowKey) + the entity as JSON (Doc), so every component
-- keeps its contract; hot fields are PERSISTED computed columns with indexes, and typed views serve reports.
IF SCHEMA_ID('sit') IS NULL EXEC('CREATE SCHEMA sit');
GO
DECLARE @t sysname, @sql nvarchar(max);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT v FROM (VALUES ('runs'), ('commands'), ('audit'), ('agents'), ('alerts'), ('roles'), ('hosts')) x(v);
OPEN c; FETCH NEXT FROM c INTO @t;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF OBJECT_ID('sit.' + QUOTENAME(@t)) IS NULL
    BEGIN
        SET @sql = N'CREATE TABLE sit.' + QUOTENAME(@t) + N' (
            PartitionKey nvarchar(200) NOT NULL,
            RowKey       nvarchar(400) NOT NULL,
            Doc          nvarchar(max) NOT NULL CONSTRAINT CK_' + @t + N'_Doc CHECK (ISJSON(Doc) = 1),
            [Timestamp]  datetime2(3)  NOT NULL CONSTRAINT DF_' + @t + N'_Ts DEFAULT SYSUTCDATETIME(),
            CONSTRAINT PK_' + @t + N' PRIMARY KEY CLUSTERED (PartitionKey, RowKey))';
        EXEC (@sql);
    END
    FETCH NEXT FROM c INTO @t;
END
CLOSE c; DEALLOCATE c;
GO
-- runs: the hot query fields (board, history, watcher) as indexed computed columns
IF COL_LENGTH('sit.runs', 'JobId') IS NULL
    ALTER TABLE sit.runs ADD
        JobId  AS CAST(JSON_VALUE(Doc, '$.JobId')  AS nvarchar(100)) PERSISTED,
        Status AS CAST(JSON_VALUE(Doc, '$.Status') AS nvarchar(20))  PERSISTED;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_runs_JobId' AND object_id = OBJECT_ID('sit.runs'))
    CREATE INDEX IX_runs_JobId ON sit.runs (JobId, PartitionKey) INCLUDE (Status);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_runs_Status' AND object_id = OBJECT_ID('sit.runs'))
    CREATE INDEX IX_runs_Status ON sit.runs (Status, PartitionKey);
IF COL_LENGTH('sit.commands', 'Status') IS NULL
    ALTER TABLE sit.commands ADD Status AS CAST(JSON_VALUE(Doc, '$.Status') AS nvarchar(20)) PERSISTED;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_commands_Status' AND object_id = OBJECT_ID('sit.commands'))
    CREATE INDEX IX_commands_Status ON sit.commands (PartitionKey, Status);
GO
-- the job list (was config/jobs.json, versioned): current + EVERY version
IF OBJECT_ID('sit.config') IS NULL
    CREATE TABLE sit.config (
        Name     nvarchar(200) NOT NULL CONSTRAINT PK_config PRIMARY KEY,
        Content  nvarchar(max) NOT NULL,
        Version  bigint        NOT NULL,
        SavedUtc datetime2(3)  NOT NULL CONSTRAINT DF_config_Saved DEFAULT SYSUTCDATETIME());
IF OBJECT_ID('sit.config_history') IS NULL
    CREATE TABLE sit.config_history (
        Name     nvarchar(200) NOT NULL,
        Version  bigint        NOT NULL,
        Content  nvarchar(max) NOT NULL,
        SavedUtc datetime2(3)  NOT NULL CONSTRAINT DF_confighist_Saved DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_config_history PRIMARY KEY (Name, Version));
GO
-- typed view for reports (trend charts, history)
CREATE OR ALTER VIEW sit.vRuns AS
SELECT RowKey AS RunId, PartitionKey AS [Day], JobId, Status,
       TRY_CONVERT(datetime2, JSON_VALUE(Doc, '$.StartUtc'), 127) AS StartUtc,
       TRY_CONVERT(datetime2, JSON_VALUE(Doc, '$.EndUtc'), 127)   AS EndUtc,
       TRY_CONVERT(int, JSON_VALUE(Doc, '$.DurationSec'))          AS DurationSec,
       TRY_CONVERT(int, JSON_VALUE(Doc, '$.ExitCode'))             AS ExitCode,
       TRY_CONVERT(float, JSON_VALUE(Doc, '$.CpuSec'))             AS CpuSec,
       JSON_VALUE(Doc, '$.Host') AS Host, JSON_VALUE(Doc, '$.Trigger') AS [Trigger], JSON_VALUE(Doc, '$.Group') AS [Group],
       TRY_CONVERT(int, JSON_VALUE(Doc, '$.Findings'))             AS Findings
FROM sit.runs;
GO
-- ---- script packages (part 2b, design approved by the owner 2026-11-27) ------------------------------------------------
-- The database itself holds the rules the portal must not be able to break:
--   * a saved version is IMMUTABLE (manifest, hashes, content, saver); only the validation result is written, ONCE
--   * a new version always starts 'Pending' - nobody can save it as already validated
--   * approvals are APPEND-ONLY (no UPDATE, no DELETE, not even for the admin without dropping the trigger)
--   * an approval is bound to the exact PackageHash, needs a passed validation and MFA, and is refused when the approver
--     is the person who saved the version - unless single-admin mode is on (sit.config 'packages-single-admin' = 'true')
--     AND the row says so (SingleAdmin = 1), so it is visible on every such approval
--   * the server agent reads ONLY sit.vPackagesApproved (approved, validated, not withdrawn; the latest decision counts)
--   * a job approval records the library versions it was given with (sit.package_approval_libraries); a run uses no other
IF OBJECT_ID('sit.packages') IS NULL
    CREATE TABLE sit.packages (
        PackageId    nvarchar(100) NOT NULL CONSTRAINT PK_packages PRIMARY KEY
                     CONSTRAINT CK_packages_Id CHECK (LEN(PackageId) >= 1 AND PackageId NOT LIKE N'%[^a-z0-9-]%' COLLATE Latin1_General_BIN2),
        Kind         nvarchar(10)  NOT NULL CONSTRAINT CK_packages_Kind CHECK (Kind IN (N'job', N'library')),
        CreatedBy    nvarchar(200) NOT NULL,
        CreatedUtc   datetime2(3)  NOT NULL CONSTRAINT DF_packages_Created DEFAULT SYSUTCDATETIME(),
        Withdrawn    bit           NOT NULL CONSTRAINT DF_packages_Withdrawn DEFAULT 0,
        WithdrawnBy  nvarchar(200) NULL,
        WithdrawnUtc datetime2(3)  NULL);
IF OBJECT_ID('sit.package_versions') IS NULL
    CREATE TABLE sit.package_versions (
        PackageId          nvarchar(100)  NOT NULL,   -- the package must exist: checked by TR_package_versions_insert (a foreign key needs REFERENCES, which the updater never holds)
        Version            nvarchar(40)   NOT NULL CONSTRAINT CK_pkgver_Version CHECK (Version NOT LIKE N'%[^0-9.]%' COLLATE Latin1_General_BIN2 AND LEN(Version) >= 1),
        Manifest           nvarchar(max)  NOT NULL CONSTRAINT CK_pkgver_Manifest CHECK (ISJSON(Manifest) = 1),
        ManifestSha256     char(64)       NOT NULL CONSTRAINT CK_pkgver_MHash CHECK (ManifestSha256 NOT LIKE '%[^0-9a-f]%' COLLATE Latin1_General_BIN2 AND LEN(ManifestSha256) = 64),
        PackageHash        char(64)       NOT NULL CONSTRAINT CK_pkgver_PHash CHECK (PackageHash NOT LIKE '%[^0-9a-f]%' COLLATE Latin1_General_BIN2 AND LEN(PackageHash) = 64),
        Content            varbinary(max) NOT NULL,
        ContentSha256      AS CAST(LOWER(CONVERT(char(64), HASHBYTES('SHA2_256', Content), 2)) AS char(64)) PERSISTED,
        SavedBy            nvarchar(200)  NOT NULL,
        SavedUtc           datetime2(3)   NOT NULL CONSTRAINT DF_pkgver_Saved DEFAULT SYSUTCDATETIME(),
        ValidationState    nvarchar(10)   NOT NULL CONSTRAINT DF_pkgver_VState DEFAULT N'Pending' CONSTRAINT CK_pkgver_VState CHECK (ValidationState IN (N'Pending', N'Passed', N'Failed')),
        ValidationRuleSet  nvarchar(20)   NULL,
        ValidationFindings nvarchar(max)  NULL CONSTRAINT CK_pkgver_Findings CHECK (ValidationFindings IS NULL OR ISJSON(ValidationFindings) = 1),
        ValidatedBy        nvarchar(200)  NULL,
        ValidatedUtc       datetime2(3)   NULL,
        CONSTRAINT PK_package_versions PRIMARY KEY (PackageId, Version));
IF OBJECT_ID('sit.package_approvals') IS NULL
    CREATE TABLE sit.package_approvals (
        ApprovalId   bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_package_approvals PRIMARY KEY,
        PackageId    nvarchar(100) NOT NULL,
        Version      nvarchar(40)  NOT NULL,
        PackageHash  char(64)      NOT NULL,
        Decision     nvarchar(10)  NOT NULL CONSTRAINT CK_pkgappr_Decision CHECK (Decision IN (N'Approved', N'Rejected', N'Revoked')),
        DecidedBy    nvarchar(200) NOT NULL,
        DecidedUtc   datetime2(3)  NOT NULL CONSTRAINT DF_pkgappr_Decided DEFAULT SYSUTCDATETIME(),
        Mfa          bit           NOT NULL CONSTRAINT DF_pkgappr_Mfa DEFAULT 0,
        SingleAdmin  bit           NOT NULL CONSTRAINT DF_pkgappr_Single DEFAULT 0,
        Reason       nvarchar(400) NULL);   -- the version must exist: checked by TR_package_approvals_insert
GO
-- one SOURCE per package (design review 2026-11-28, lifecycle 1): 'portal' (made in the portal), 'github' (the install's
-- package repo), 'vendor' (ScheduleIT's own managed packages, with the vendor naming Sit). Set by the package's first
-- save and never changed. NULL only on a package saved before the column existed: its next save sets it.
-- WITH NOCHECK: checking the existing rows needs SELECT, which the updater never holds (2026-11-28 live: "The SELECT
-- permission was denied on the object 'packages'"); every existing row is NULL here, and new rows are checked
IF COL_LENGTH('sit.packages', 'Source') IS NULL
    ALTER TABLE sit.packages WITH NOCHECK ADD Source nvarchar(10) NULL CONSTRAINT CK_packages_Source CHECK (Source IN (N'portal', N'github', N'vendor'));
GO
-- the warnings an approver ticked off (the guided approval, design review 2026-11-28 lifecycle 4): a JSON array of
-- { Rule, File, Line }, one per warning of the version. TR_package_approvals_insert refuses an Approved decision that
-- leaves a warning unticked. NULL on decisions made before it existed. (No constraint: none needs NOCHECK.)
IF COL_LENGTH('sit.package_approvals', 'Acknowledged') IS NULL
    ALTER TABLE sit.package_approvals ADD Acknowledged nvarchar(max) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_pkgappr_Version' AND object_id = OBJECT_ID('sit.package_approvals'))
    CREATE INDEX IX_pkgappr_Version ON sit.package_approvals (PackageId, Version, ApprovalId);
GO
-- the libraries a job approval was given WITH (design review 2026-11-28, security 4 + lifecycle 2): every library
-- version approved at that moment for each major the job uses. Written by TR_package_approvals_insert only (never
-- directly, not even by an admin without disabling the trigger), append-only. A run uses a library version only when the job's approval holds it;
-- a library approved later waits until the job is approved again (the portal's Approve on the same version).
IF OBJECT_ID('sit.package_approval_libraries') IS NULL
    CREATE TABLE sit.package_approval_libraries (
        ApprovalId  bigint        NOT NULL,
        Library     nvarchar(100) NOT NULL,
        Version     nvarchar(40)  NOT NULL,
        PackageHash char(64)      NOT NULL,
        CONSTRAINT PK_pkgappr_libs PRIMARY KEY (ApprovalId, Library, Version));
GO
CREATE OR ALTER TRIGGER sit.TR_package_approval_libraries_guard ON sit.package_approval_libraries AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM deleted) THROW 50142, N'the libraries of an approval are append-only', 1;
    IF TRIGGER_NESTLEVEL() < 2 THROW 50143, N'the libraries of an approval are recorded by the approval itself', 1;
END
GO
CREATE OR ALTER TRIGGER sit.TR_packages_guard ON sit.packages AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM inserted) AND EXISTS (SELECT 1 FROM deleted) THROW 50101, N'a package is never deleted: withdraw it', 1;
    -- the source: a new package names it; the portal writes only 'portal', the worker only what the package repo
    -- delivers; once set it never changes (admins excepted only from the role rule, never from "never changes")
    IF NOT EXISTS (SELECT 1 FROM deleted) AND EXISTS (SELECT 1 FROM inserted WHERE Source IS NULL) THROW 50105, N'a new package names its source (portal, github or vendor)', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN deleted d ON d.PackageId = i.PackageId WHERE d.Source IS NOT NULL AND (i.Source IS NULL OR i.Source <> d.Source))
        THROW 50106, N'a package keeps its source: a new version comes only from where the package is managed', 1;
    -- an older package (no source yet) never becomes vendor: its versions were validated as customer code, and a
    -- vendor library loads in FullLanguage (review 2026-11-29)
    IF EXISTS (SELECT 1 FROM inserted i JOIN deleted d ON d.PackageId = i.PackageId WHERE d.Source IS NULL AND i.Source = N'vendor')
        THROW 50109, N'a package saved before sources existed never becomes a ScheduleIT managed package: give the managed package a new id', 1;
    IF IS_ROLEMEMBER(N'db_owner') = 0 AND IS_ROLEMEMBER(N'sit_web') = 1 AND EXISTS (SELECT 1 FROM inserted WHERE Source <> N'portal')
        THROW 50107, N'the portal makes only portal packages', 1;
    IF IS_ROLEMEMBER(N'db_owner') = 0 AND IS_ROLEMEMBER(N'sit_commands') = 1 AND EXISTS (SELECT 1 FROM inserted WHERE Source NOT IN (N'github', N'vendor'))
        THROW 50107, N'the worker makes only packages from the package repo (github or vendor)', 1;
    IF NOT EXISTS (SELECT 1 FROM deleted) RETURN;
    IF UPDATE(PackageId) OR UPDATE(Kind) OR UPDATE(CreatedBy) OR UPDATE(CreatedUtc) THROW 50102, N'only the withdrawal of a package can change', 1;
    -- the worker (UPDATE only to set the missing source of an older package) never withdraws one
    IF IS_ROLEMEMBER(N'db_owner') = 0 AND IS_ROLEMEMBER(N'sit_commands') = 1 AND EXISTS (SELECT 1 FROM deleted d JOIN inserted i ON i.PackageId = d.PackageId
               WHERE i.Withdrawn <> d.Withdrawn OR ISNULL(i.WithdrawnBy, N'') <> ISNULL(d.WithdrawnBy, N'') OR ISNULL(i.WithdrawnUtc, '19000101') <> ISNULL(d.WithdrawnUtc, '19000101'))
        THROW 50108, N'the worker never withdraws a package', 1;
    IF EXISTS (SELECT 1 FROM deleted d JOIN inserted i ON i.PackageId = d.PackageId WHERE d.Withdrawn = 1 AND (i.Withdrawn = 0 OR i.WithdrawnBy <> d.WithdrawnBy OR i.WithdrawnUtc <> d.WithdrawnUtc))
        THROW 50103, N'a withdrawn package stays withdrawn: save it under a new id', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE Withdrawn = 1 AND (WithdrawnBy IS NULL OR WithdrawnUtc IS NULL)) THROW 50104, N'a withdrawal names who and when', 1;
END
GO
CREATE OR ALTER TRIGGER sit.TR_package_versions_insert ON sit.package_versions AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE ValidationState <> N'Pending' OR ValidationFindings IS NOT NULL OR ValidationRuleSet IS NOT NULL OR ValidatedBy IS NOT NULL OR ValidatedUtc IS NOT NULL)
        THROW 50111, N'a new version starts Pending: only the validator writes its result', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE ABS(DATEDIFF(second, SavedUtc, SYSUTCDATETIME())) > 300) THROW 50112, N'SavedUtc is set by the database', 1;
    IF EXISTS (SELECT 1 FROM inserted i WHERE NOT EXISTS (SELECT 1 FROM sit.packages p WHERE p.PackageId = i.PackageId)) THROW 50114, N'no such package', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.packages p ON p.PackageId = i.PackageId WHERE p.Withdrawn = 1) THROW 50113, N'the package is withdrawn', 1;
END
GO
CREATE OR ALTER TRIGGER sit.TR_package_versions_guard ON sit.package_versions AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM deleted) RETURN;
    IF NOT EXISTS (SELECT 1 FROM inserted) THROW 50121, N'a saved version is never deleted', 1;
    IF UPDATE(PackageId) OR UPDATE(Version) OR UPDATE(Manifest) OR UPDATE(ManifestSha256) OR UPDATE(PackageHash) OR UPDATE(Content) OR UPDATE(SavedBy) OR UPDATE(SavedUtc)
        THROW 50122, N'a saved version is immutable: save a new version', 1;
    IF EXISTS (SELECT 1 FROM deleted WHERE ValidationState <> N'Pending') THROW 50123, N'the validation result is written once', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE ValidationState = N'Pending' OR ValidationRuleSet IS NULL OR ValidationFindings IS NULL OR ValidatedBy IS NULL OR ValidatedUtc IS NULL)
        THROW 50124, N'a validation result names its state, rule set, findings, validator and time', 1;
END
GO
CREATE OR ALTER TRIGGER sit.TR_package_approvals_insert ON sit.package_approvals AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE ABS(DATEDIFF(second, DecidedUtc, SYSUTCDATETIME())) > 300) THROW 50131, N'DecidedUtc is set by the database', 1;
    IF EXISTS (SELECT 1 FROM inserted i WHERE NOT EXISTS (SELECT 1 FROM sit.package_versions v WHERE v.PackageId = i.PackageId AND v.Version = i.Version)) THROW 50138, N'no such package version', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.package_versions v ON v.PackageId = i.PackageId AND v.Version = i.Version WHERE i.PackageHash <> v.PackageHash)
        THROW 50132, N'the approval names a different PackageHash than the saved version', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE Decision = N'Approved' AND Mfa = 0) THROW 50133, N'an approval needs MFA', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.package_versions v ON v.PackageId = i.PackageId AND v.Version = i.Version WHERE i.Decision = N'Approved' AND v.ValidationState <> N'Passed')
        THROW 50134, N'only a version that passed validation can be approved', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.packages p ON p.PackageId = i.PackageId WHERE i.Decision = N'Approved' AND p.Withdrawn = 1)
        THROW 50135, N'the package is withdrawn', 1;
    DECLARE @single bit = CASE WHEN EXISTS (SELECT 1 FROM sit.config WHERE Name = N'packages-single-admin' AND LTRIM(RTRIM(Content)) = N'true') THEN 1 ELSE 0 END;
    IF @single = 0 AND EXISTS (SELECT 1 FROM inserted WHERE SingleAdmin = 1) THROW 50136, N'single-admin mode is off', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.package_versions v ON v.PackageId = i.PackageId AND v.Version = i.Version
               WHERE i.Decision = N'Approved' AND i.SingleAdmin = 0 AND UPPER(LTRIM(RTRIM(i.DecidedBy))) = UPPER(LTRIM(RTRIM(v.SavedBy))))
        THROW 50137, N'the person who saved a version cannot approve it (a second admin approves; single-admin mode must be on and visible)', 1;
    -- review 1.2.16 (Invardia): single-admin approval only for a package that asks for NO rights (profile none or no
    -- profile); a package with a rights profile is always approved by a second person
    -- read STRICTLY (security review 1.2.16; the same rule as Get-SitManifestProfile and Packages.ManifestProfile): any
    -- root key 'profile' in another case, or a value that is not the string 'none', refuses - a list, an object or a
    -- 'Profile' key never passes as no profile
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.package_versions v ON v.PackageId = i.PackageId AND v.Version = i.Version
               WHERE i.Decision = N'Approved' AND i.SingleAdmin = 1
                 AND (ISJSON(v.Manifest) = 0 OR LEFT(LTRIM(v.Manifest), 1) <> N'{'
                      OR EXISTS (SELECT 1 FROM OPENJSON(v.Manifest) k
                                 WHERE LOWER(k.[key]) = N'profile'
                                   AND (k.[key] COLLATE Latin1_General_BIN2 <> N'profile' OR k.[type] <> 1 OR k.[value] COLLATE Latin1_General_BIN2 <> N'none'))))
        THROW 50144, N'single-admin approval is only for a package without rights (profile none): a second admin approves a package with a rights profile', 1;
    -- the guided approval: every warning of the version is ticked off by the approver (Rule + File + Line)
    IF EXISTS (SELECT 1 FROM inserted i WHERE i.Decision = N'Approved' AND i.Acknowledged IS NOT NULL AND ISJSON(i.Acknowledged) = 0)
        THROW 50139, N'Acknowledged is a JSON list of the ticked warnings', 1;
    IF EXISTS (SELECT 1 FROM inserted i JOIN sit.package_versions v ON v.PackageId = i.PackageId AND v.Version = i.Version
               CROSS APPLY OPENJSON(ISNULL(v.ValidationFindings, N'[]')) WITH (Level nvarchar(10) N'$.Level', [Rule] nvarchar(20) N'$.Rule', [File] nvarchar(400) N'$.File', Line int N'$.Line') f
               WHERE i.Decision = N'Approved' AND f.Level = N'warn'
                 AND NOT EXISTS (SELECT 1 FROM OPENJSON(ISNULL(i.Acknowledged, N'[]')) WITH ([Rule] nvarchar(20) N'$.Rule', [File] nvarchar(400) N'$.File', Line int N'$.Line') a
                                 WHERE a.[Rule] = f.[Rule] AND ISNULL(a.[File], N'') = ISNULL(f.[File], N'') AND ISNULL(a.Line, 0) = ISNULL(f.Line, 0)))
        THROW 50140, N'an approval ticks off every warning of the version: tick each one in the approve dialog', 1;
    -- a job approval records the library versions it is given with: every approved version of each major it uses
    -- (the view is read inside the trigger, so this never needs a right of its own)
    INSERT sit.package_approval_libraries (ApprovalId, Library, Version, PackageHash)
    SELECT DISTINCT i.ApprovalId, a.PackageId, a.Version, a.PackageHash
    FROM inserted i
    JOIN sit.package_versions v ON v.PackageId = i.PackageId AND v.Version = i.Version
    CROSS APPLY OPENJSON(v.Manifest, N'$.uses') WITH (library nvarchar(100) N'$.library', major int N'$.major') u
    JOIN sit.vPackagesApproved a ON a.PackageId = u.library AND a.Kind = N'library'
         AND TRY_CAST(LEFT(a.Version, CHARINDEX(N'.', a.Version + N'.') - 1) AS int) = u.major
    WHERE i.Decision = N'Approved';
END
GO
CREATE OR ALTER TRIGGER sit.TR_package_approvals_guard ON sit.package_approvals AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM deleted) THROW 50141, N'approvals are append-only: add a Revoked decision instead', 1;
END
GO
-- what a server may run: the latest decision is Approved, validation passed, the package is not withdrawn
CREATE OR ALTER VIEW sit.vPackagesApproved AS
SELECT v.PackageId, v.Version, p.Kind, p.Source, v.Manifest, v.ManifestSha256, v.PackageHash, v.ContentSha256, v.Content,
       v.ValidationRuleSet, a.DecidedBy AS ApprovedBy, a.DecidedUtc AS ApprovedUtc, a.SingleAdmin,
       (SELECT l.Library, l.Version, l.PackageHash FROM sit.package_approval_libraries l WHERE l.ApprovalId = a.ApprovalId FOR JSON PATH) AS Libraries
FROM sit.package_versions v
JOIN sit.packages p ON p.PackageId = v.PackageId
CROSS APPLY (SELECT TOP (1) x.ApprovalId, x.Decision, x.DecidedBy, x.DecidedUtc, x.SingleAdmin, x.PackageHash FROM sit.package_approvals x
             WHERE x.PackageId = v.PackageId AND x.Version = v.Version ORDER BY x.ApprovalId DESC) a
WHERE a.Decision = N'Approved' AND a.PackageHash = v.PackageHash AND v.ValidationState = N'Passed' AND p.Withdrawn = 0;
GO
-- the author-only TEST RUN (ADMIN-UX-1 phase 4, owner-approved 2026-12-01: "test runs before approval: by the author
-- only, in a container with no rights, never scheduled"). The ONE read of a not yet approved version the package runner
-- role (sit_pkgrun) gets: a checked (Passed) job version with NO decision at all, not withdrawn, whose manifest allows
-- runsOn container AND asks for profile none - i.e. only code that can run on the runner without rights. sit_pkgrun gets
-- SELECT on this view only, never on sit.package_versions; the runner checks the request again (Test-SitTestRunRequest).
CREATE OR ALTER VIEW sit.vPackageTestCandidates AS
SELECT v.PackageId, v.Version, p.Kind, p.Source, p.Withdrawn, v.Manifest, v.ManifestSha256, v.PackageHash, v.ContentSha256, v.Content,
       v.SavedBy, v.ValidationState, v.ValidationRuleSet
FROM sit.package_versions v
JOIN sit.packages p ON p.PackageId = v.PackageId
WHERE v.ValidationState = N'Passed' AND p.Withdrawn = 0 AND p.Kind = N'job'
  AND NOT EXISTS (SELECT 1 FROM sit.package_approvals x WHERE x.PackageId = v.PackageId AND x.Version = v.Version)
  AND JSON_VALUE(v.Manifest, N'$.profile') = N'none'
  AND EXISTS (SELECT 1 FROM OPENJSON(JSON_QUERY(v.Manifest, N'$.runsOn')) r WHERE r.[value] = N'container');   -- JSON_QUERY: NULL (no rows) unless runsOn is an array
GO
-- ---- the Security image release overview (framework SEC-RELEASE-TIMELINE-1; owner decision c0921405, 2026-11-29: "image-
-- patch job may only ADD rows to one new ScheduleIT table; no read, no other table"). caj-sit-imagepatch records each step
-- of a security image patch with its time: detected (Invardia opened the image-patch task), started (the job claimed
-- it), built (its images were built), live (released after the green proof), rolledback, nothing (nothing to release).
-- The job holds INSERT only (role sit_imagepatch); the portal reads it. Append-only. A step never recorded is shown
-- as "not recorded", never guessed.
IF OBJECT_ID('sit.security_releases') IS NULL
    CREATE TABLE sit.security_releases (
        Id          bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_security_releases PRIMARY KEY,
        TaskId      nvarchar(64)   NOT NULL CONSTRAINT CK_secrel_Task CHECK (LEN(TaskId) >= 1 AND TaskId NOT LIKE N'%[^A-Za-z0-9-]%' COLLATE Latin1_General_BIN2),
        Step        nvarchar(12)   NOT NULL CONSTRAINT CK_secrel_Step CHECK (Step IN (N'detected', N'started', N'built', N'live', N'rolledback', N'nothing')),
        AtUtc       datetime2(3)   NOT NULL,
        Detail      nvarchar(1000) NULL,
        RecordedUtc datetime2(3)   NOT NULL CONSTRAINT DF_secrel_Recorded DEFAULT SYSUTCDATETIME());
GO
CREATE OR ALTER TRIGGER sit.TR_security_releases_guard ON sit.security_releases AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM deleted) THROW 50161, N'the security release record is append-only', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE AtUtc > DATEADD(minute, 5, SYSUTCDATETIME()) OR ABS(DATEDIFF(second, RecordedUtc, SYSUTCDATETIME())) > 300)
        THROW 50162, N'a step time is never in the future, and RecordedUtc is set by the database', 1;
    -- a patch has a handful of steps: a flood (a stolen token in a loop) is refused, never fills the shared database
    IF EXISTS (SELECT 1 FROM sit.security_releases s WHERE s.TaskId IN (SELECT TaskId FROM inserted) GROUP BY s.TaskId HAVING COUNT(*) > 20)
        THROW 50163, N'at most 20 recorded steps per image-patch task', 1;
    IF (SELECT COUNT(*) FROM sit.security_releases WHERE RecordedUtc > DATEADD(hour, -1, SYSUTCDATETIME())) > 100
        THROW 50164, N'at most 100 recorded steps per hour', 1;
END
GO

-- Every schema update diffs the grants before / after through the signed sit.usp_ListGrants (003): the full list, not only
-- the updater's own (Invardia 2026-11-27). A server runs a package only from sit.vPackagesApproved (part 2e).


-- ---- package variables + the "needs input" gate (part 4; design sections 11-12, owner-approved 2026-11-27) -------------
-- One value per (Scope, Name). Scope '#customer' = the shared Customer.* values (entered once, used by every package
-- that declares them); '#enum' = the shared value lists (Enum.Name, Value = a JSON array); otherwise the id of the
-- package (or library) that declares the variable. Value is JSON: a string / number / true|false / array, a connection
-- object { kind, target, profile }, or a secretRef { vault, name } - a REFERENCE, never a secret; the job's own
-- identity resolves it at run time. Every change is kept in sit.package_values_history (append-only, by trigger).
IF OBJECT_ID('sit.package_values') IS NULL
    CREATE TABLE sit.package_values (
        Scope      nvarchar(100) NOT NULL CONSTRAINT CK_pkgval_Scope CHECK (Scope IN (N'#customer', N'#enum') OR (LEN(Scope) >= 2 AND Scope NOT LIKE N'%[^a-z0-9-]%' COLLATE Latin1_General_BIN2)),
        Name       nvarchar(200) NOT NULL CONSTRAINT CK_pkgval_Name CHECK (LEN(Name) >= 1 AND Name NOT LIKE N'%[^A-Za-z0-9.]%' COLLATE Latin1_General_BIN2),
        Type       nvarchar(20)  NOT NULL CONSTRAINT CK_pkgval_Type CHECK (Type IN (N'string', N'int', N'bool', N'list', N'choice', N'enum', N'connection', N'secretRef', N'enumList')),
        Value      nvarchar(max) NULL,   -- JSON text, written by Set-SitPackageValue / the portal (ISJSON of a scalar needs SQL 2022),
        UpdatedBy  nvarchar(200) NOT NULL,
        UpdatedUtc datetime2(3)  NOT NULL CONSTRAINT DF_pkgval_Updated DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_package_values PRIMARY KEY (Scope, Name));
IF OBJECT_ID('sit.package_values_history') IS NULL
    CREATE TABLE sit.package_values_history (
        Id         bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_package_values_history PRIMARY KEY,
        Scope      nvarchar(100) NOT NULL,
        Name       nvarchar(200) NOT NULL,
        Type       nvarchar(20)  NOT NULL,
        OldValue   nvarchar(max) NULL,
        NewValue   nvarchar(max) NULL,
        ChangedBy  nvarchar(200) NOT NULL,
        ChangedUtc datetime2(3)  NOT NULL CONSTRAINT DF_pkgvalh_Changed DEFAULT SYSUTCDATETIME());
-- the worker's verdict per approved version: what it still needs (Missing = [] -> Ready); the portal shows it
IF OBJECT_ID('sit.package_needs') IS NULL
    CREATE TABLE sit.package_needs (
        PackageId  nvarchar(100) NOT NULL,
        Version    nvarchar(40)  NOT NULL,
        Missing    nvarchar(max) NOT NULL CONSTRAINT CK_pkgneeds_Missing CHECK (ISJSON(Missing) = 1),
        CheckedUtc datetime2(3)  NOT NULL CONSTRAINT DF_pkgneeds_Checked DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_package_needs PRIMARY KEY (PackageId, Version));
GO
CREATE OR ALTER TRIGGER sit.TR_package_values_history ON sit.package_values AFTER INSERT, UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM deleted) AND NOT EXISTS (SELECT 1 FROM inserted) THROW 50161, N'a value is never deleted: clear it (a job that needs it then shows "needs input")', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE Type = N'secretRef' AND Value IS NOT NULL AND (ISJSON(Value) = 0 OR JSON_VALUE(Value, '$.vault') IS NULL OR JSON_VALUE(Value, '$.name') IS NULL))
        THROW 50162, N'a secretRef holds a Key Vault reference { vault, name } - never the secret itself', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE Scope = N'#customer' AND Name NOT LIKE N'Customer.%') THROW 50163, N'a shared customer value is a Customer.* name', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE Scope = N'#enum' AND (Name NOT LIKE N'Enum.%' OR Type <> N'enumList')) THROW 50164, N'a shared list is an Enum.* name of type enumList', 1;
    INSERT sit.package_values_history (Scope, Name, Type, OldValue, NewValue, ChangedBy)
    SELECT i.Scope, i.Name, i.Type, d.Value, i.Value, i.UpdatedBy FROM inserted i LEFT JOIN deleted d ON d.Scope = i.Scope AND d.Name = i.Name;
END
GO
CREATE OR ALTER TRIGGER sit.TR_package_values_history_guard ON sit.package_values_history AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM deleted) THROW 50165, N'the value history is append-only', 1;
END
GO
-- the portal's own settings (security review of bf02d4f, 2026-12-04): a setting a SuperAdmin chooses in the portal, in a
-- row only the portal (sit_web) may write - never an audit row, which other identities can insert too. First: the web
-- app's availability (WebAppAlwaysOn, framework WEBAPP-ONDEMAND-1), applied by the install's deploy.
IF OBJECT_ID('sit.settings') IS NULL
    CREATE TABLE sit.settings (
        Name    nvarchar(64)  NOT NULL CONSTRAINT PK_settings PRIMARY KEY CONSTRAINT CK_settings_Name CHECK (Name IN (N'WebAppAlwaysOn', N'AlertFrom', N'AlertTo', N'GetStartedOpen', N'PeopleSearch', N'MailScopeProbe', N'LicenceRequestAgain', N'NumberFormatDefault', N'AlertLevel')),
        Value   nvarchar(400) NOT NULL,
        SetBy   nvarchar(200) NOT NULL,
        SetUtc  datetime2(3)  NOT NULL CONSTRAINT DF_settings_SetUtc DEFAULT SYSUTCDATETIME());
GO
-- 1.2.19 (Invardia's ruling 2026-12-04): the alert sender and the standard recipients (AlertFrom / AlertTo, the portal's
-- Alerts settings; the install's -AlertFrom / -AlertTo is only the first value), the open required Get Started steps
-- the portal publishes for the watcher's daily mail (GetStartedOpen) and the directory-search switch (PeopleSearch). An
-- install from 1.2.18 gets the longer name list, in ONE transaction (security review of 858ff23, L4: never a moment
-- without the check): WITH CHECK when this sign-in may read the table (the SQL admin at install), else WITH NOCHECK (the
-- updater holds no SELECT on it; the only 1.2.18 row is WebAppAlwaysOn, which the new list allows).
-- 1.2.21 (BRAND-2.6, lane l5): NumberFormatDefault, the install's number format for everyone who has not chosen
-- their own (the portal's Settings > Web app). The same step adds it to an install from 1.2.18-1.2.20: every row such an
-- install holds is in the new list, so WITH NOCHECK keeps nothing the check would refuse.
-- 1.2.22 (framework ALERT-MAIL-1): AlertLevel, the alert level the portal's Settings card saves (Critical only / Standard /
-- Everything, per job group too); the watcher reads it with its SELECT. The same step adds it to an install from 1.2.18-1.2.21.
-- 1.2.48 (framework LICENCE-REQUEST, CONF-GAPS-1211 (e)): LicenceRequestAgain, a PERSON's new licence request after Invardia
-- rejected one (its SetUtc + SetBy; written by the Invardia Support app on the customer's request). The updater reads it with
-- its SELECT; a rejection is never asked again by time alone. The same step adds it to an install from 1.2.18-1.2.47.
IF OBJECT_ID('sit.CK_settings_Name') IS NOT NULL AND NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_settings_Name' AND definition LIKE N'%NumberFormatDefault%' AND definition LIKE N'%AlertLevel%' AND definition LIKE N'%LicenceRequestAgain%')
BEGIN
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    ALTER TABLE sit.settings DROP CONSTRAINT CK_settings_Name;
    IF HAS_PERMS_BY_NAME(N'sit.settings', N'OBJECT', N'SELECT') = 1
        ALTER TABLE sit.settings WITH CHECK ADD CONSTRAINT CK_settings_Name CHECK (Name IN (N'WebAppAlwaysOn', N'AlertFrom', N'AlertTo', N'GetStartedOpen', N'PeopleSearch', N'MailScopeProbe', N'LicenceRequestAgain', N'NumberFormatDefault', N'AlertLevel'));
    ELSE
        ALTER TABLE sit.settings WITH NOCHECK ADD CONSTRAINT CK_settings_Name CHECK (Name IN (N'WebAppAlwaysOn', N'AlertFrom', N'AlertTo', N'GetStartedOpen', N'PeopleSearch', N'MailScopeProbe', N'LicenceRequestAgain', N'NumberFormatDefault', N'AlertLevel'));
    COMMIT TRANSACTION;
END
GO
-- (PeopleSearch stays in the name list only so a row a 1.2.19 / 1.2.20 portal wrote stays valid: the 1.2.19 on-behalf-of directory
-- search is removed in 1.2.21 and nothing reads or writes that row any more.)

-- ---- the directory store (framework PEOPLE-SEARCH-1, owner 2026-12-04 "PIM's way"; 1.2.21) -----------------------------
-- The portal makes NO Graph call: a person field searches THIS table (a contains-match on name / UPN / mail, sit_web:
-- SELECT only). The ENGINE fills it - caj-sit-commands as id-sit-commands (sit_commands): a scoped collect of the people
-- ScheduleIT's own rows name (roles, the alert mail settings, the audit's people, the job list's addresses), never a
-- whole-directory crawl, plus the targeted lookups the portal asks for in sit.directory_lookups. The row Kind 'collect'
-- (ObjectId 'scoped') is the engine's own marker of its last scoped collect; the portal searches users only.
-- Same shape as PIM's pim.DirectoryPrincipal / pim.DirectoryLookupRequest (engine/_shared/PIM-DirectoryPrincipals.ps1).
IF OBJECT_ID('sit.directory_principals') IS NULL
    CREATE TABLE sit.directory_principals (
        Kind              nvarchar(10)  NOT NULL CONSTRAINT CK_dirp_Kind CHECK (Kind IN (N'user', N'group', N'collect')),
        ObjectId          nvarchar(64)  NOT NULL,
        DisplayName       nvarchar(400) NULL,
        UserPrincipalName nvarchar(400) NULL,
        Mail              nvarchar(400) NULL,
        Source            nvarchar(20)  NOT NULL,
        CollectedUtc      datetime2(3)  NOT NULL CONSTRAINT DF_dirp_Collected DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_directory_principals PRIMARY KEY (Kind, ObjectId));
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dirp_Name' AND object_id = OBJECT_ID(N'sit.directory_principals'))
    CREATE INDEX IX_dirp_Name ON sit.directory_principals (Kind, DisplayName);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dirp_Upn' AND object_id = OBJECT_ID(N'sit.directory_principals'))
    CREATE INDEX IX_dirp_Upn ON sit.directory_principals (UserPrincipalName);
-- one row per targeted lookup the portal asks for (sit_web: SELECT + INSERT only; the engine answers: SELECT / UPDATE /
-- DELETE). The QUEUE CONTRACT (Test-SitDirectoryLookupKey, web/src/Directory.cs - the portal AND again the engine): kind
-- user (key type upn | mail | id | prefix) or group (id | prefix); a request never carries a Graph URL or filter text.
IF OBJECT_ID('sit.directory_lookups') IS NULL
    CREATE TABLE sit.directory_lookups (
        Id           bigint IDENTITY(1, 1) NOT NULL CONSTRAINT PK_directory_lookups PRIMARY KEY,
        Kind         nvarchar(10)  NOT NULL CONSTRAINT CK_dirl_Kind CHECK (Kind IN (N'user', N'group')),
        KeyType      nvarchar(10)  NOT NULL CONSTRAINT CK_dirl_KeyType CHECK (KeyType IN (N'upn', N'mail', N'id', N'prefix')),
        KeyValue     nvarchar(256) NOT NULL,
        Status       nvarchar(12)  NOT NULL CONSTRAINT DF_dirl_Status DEFAULT N'pending'
                     CONSTRAINT CK_dirl_Status CHECK (Status IN (N'pending', N'done', N'notfound', N'notgranted', N'error', N'refused', N'expired')),
        RequestedUtc datetime2(3)  NOT NULL CONSTRAINT DF_dirl_Requested DEFAULT SYSUTCDATETIME(),
        RequestedBy  nvarchar(200) NULL,
        DoneUtc      datetime2(3)  NULL,
        Found        int           NULL,
        Detail       nvarchar(400) NULL);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dirl_Key' AND object_id = OBJECT_ID(N'sit.directory_lookups'))
    CREATE INDEX IX_dirl_Key ON sit.directory_lookups (Kind, KeyType, KeyValue, Id DESC);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dirl_Status' AND object_id = OBJECT_ID(N'sit.directory_lookups'))
    CREATE INDEX IX_dirl_Status ON sit.directory_lookups (Status, Id);
GO
-- The host users the ONE signed sit.usp_SetHostUser made (1.2.22, security review B2): written ONLY by that procedure (and
-- the admin's backfill in 002-host-enrollment.sql); no role holds INSERT / UPDATE / DELETE on it (deploy/sql/grants.json).
-- The updater reads it to know which servers it may leave out of the SQL audit - never the hosts rows, which every server
-- may write.
IF OBJECT_ID('sit.host_users') IS NULL
    CREATE TABLE sit.host_users (
        Name        nvarchar(128)    NOT NULL CONSTRAINT PK_host_users PRIMARY KEY,   -- the database user (host-<server>)
        AppId       uniqueidentifier NOT NULL,
        EnrolledUtc datetime2(3)     NOT NULL CONSTRAINT DF_host_users_Enrolled DEFAULT SYSUTCDATETIME());
GO
-- a request starts pending with no answer: only the engine answers it (the portal's INSERT can never write an answer)
CREATE OR ALTER TRIGGER sit.TR_directory_lookups_insert ON sit.directory_lookups AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE Status <> N'pending' OR DoneUtc IS NOT NULL OR Found IS NOT NULL OR Detail IS NOT NULL
               OR ABS(DATEDIFF(second, RequestedUtc, SYSUTCDATETIME())) > 300)
        THROW 50171, N'a directory lookup request starts pending, with its time set by the database; only the engine answers it', 1;
END
GO
-- ---- the audit trail (framework AUDIT-1; 1.2.21) ---------------------------------------------------------------------
-- sit.audit keeps its keys and its JSON row (every writer - portal, agent, CLI, cloud jobs, the signed support procedures -
-- keeps one INSERT), and gains what AUDIT-1 asks of the STORE:
--   * Id: ascending, assigned by the database (TR_audit_number). An install from 1.2.20 (or 1.2.19) gets the column and its unique
--     index in ONE transaction (XACT_ABORT) - nothing is rewritten, nothing is lost; rows written before 1.2.21 keep
--     Id NULL (TsUtc orders them)
--   * TsUtc = [Timestamp], set by the database (DEFAULT SYSUTCDATETIME()); a client time is refused (TR_audit_insert)
--   * a NEW row names its Action from the CLOSED list below, its Actor, ActorSource, Target, Outcome and WhatIf; Before /
--     AfterJson are JSON. The same lists are in web/src/AuditLog.cs and src/ScheduleIT.Common (Write-SitAudit), compared
--     by tests/ScheduleIT.Audit.Tests.ps1. A row with no Action is a writer from before 1.2.21 (an agent or a portal not
--     yet updated): kept as it came, read as legacy.event
--   * APPEND-ONLY in the database: TR_audit_appendonly refuses every UPDATE, and every DELETE except the retention purge
--   * 13-month retention: sit.usp_AuditPurge (caj-sit-updater, every run) removes whole calendar months older than 13 full
--     months - the only delete the trigger lets through - and audits itself in the same transaction. No role holds DELETE
--     or UPDATE on sit.audit (grants.json; a test checks it): the procedure reaches the table through ownership (schema sit,
--     one owner). Honest limit, as PIM's: a principal with ALTER on schema sit (the updater's DDL right, an admin) could
--     drop the trigger; it closes every UPDATE / DELETE path in the product and in ordinary DML.
-- Id: a NULLABLE column, added in one transaction with its unique index. Adding an IDENTITY column (or a NOT NULL default)
-- to a table that holds rows writes every row and needs UPDATE on it, which the updater never holds (proven in the test
-- runner, 2026-12-04). A nullable column without a default is a metadata change: no existing row is touched. Rows written
-- before 1.2.21 keep Id NULL (TsUtc orders them); every new row is numbered by sit.TR_audit_number.
IF COL_LENGTH('sit.audit', 'Id') IS NULL
BEGIN
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    ALTER TABLE sit.audit ADD Id bigint NULL;
    EXEC (N'CREATE UNIQUE INDEX UX_audit_Id ON sit.audit (Id) WHERE Id IS NOT NULL');
    COMMIT TRANSACTION;
END
GO
-- the database numbers every new row: the next Id after the highest, under a key-range lock so two writers never take the
-- same number (the trail is small; the writers wait for each other for a moment). The inner INSERT reaches the table
-- through ownership (the trigger and the table have the same owner), so no writer needs more than INSERT; the time is
-- passed through as given, and TR_audit_insert checks it.
CREATE OR ALTER TRIGGER sit.TR_audit_number ON sit.audit INSTEAD OF INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM inserted) RETURN;
    -- WHERE Id IS NOT NULL: the predicate of the filtered index UX_audit_Id, so the highest number is one index seek (and
    -- the key-range lock is on that index), never a scan of the whole trail (1.2.21 review J4)
    DECLARE @m bigint = (SELECT ISNULL(MAX(Id), 0) FROM sit.audit WITH (UPDLOCK, HOLDLOCK) WHERE Id IS NOT NULL);
    INSERT sit.audit (PartitionKey, RowKey, Doc, [Timestamp], Id)
    SELECT PartitionKey, RowKey, Doc, ISNULL([Timestamp], SYSUTCDATETIME()), @m + ROW_NUMBER() OVER (ORDER BY [Timestamp], PartitionKey, RowKey)
    FROM inserted;
END
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_audit_Ts' AND object_id = OBJECT_ID('sit.audit'))
    CREATE INDEX IX_audit_Ts ON sit.audit ([Timestamp]);
GO
CREATE OR ALTER TRIGGER sit.TR_audit_insert ON sit.audit AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE ABS(DATEDIFF(second, [Timestamp], SYSUTCDATETIME())) > 300)
        THROW 50181, N'an audit row''s time (TsUtc) is set by the database', 1;
    -- a row with no Action: a writer from before 1.2.21 (kept as it came, read as legacy.event)
    IF EXISTS (SELECT 1 FROM inserted WHERE JSON_VALUE(Doc, '$.Action') IS NOT NULL AND JSON_VALUE(Doc, '$.Action') COLLATE Latin1_General_BIN2 NOT IN (
        N'audit.export', N'audit.retention',
        N'command.queue',
        N'host.add', N'host.pause', N'host.resume', N'host.remove', N'host.forceremove', N'host.ondemand', N'host.alwayson', N'host.enroll', N'host.grant', N'host.revoke',
        N'job.trigger', N'job.edit', N'job.cloudtrigger', N'job.seed', N'job.rehash', N'job.runlimit',
        N'runas.add', N'runas.verify', N'runas.remove',
        N'package.save', N'package.approve', N'package.reject', N'package.revoke', N'package.withdraw', N'package.testrun', N'package.value.set', N'package.value.clear',
        N'package.inbox.save', N'package.inbox.refuse',
        N'role.assign', N'role.remove',
        N'setting.update', N'setting.seed', N'webapp.apply', N'sqlaudit.apply',
        N'release.apply', N'release.hold', N'release.force.start', N'release.force.end',
        N'imagepatch.request', N'imagepatch.released', N'imagepatch.rolledback', N'imagepatch.failed', N'imagepatch.gaveup', N'imagepatch.skip', N'imagepatch.notinstalled', N'image.prune', N'imageprune.switch',
        N'licence.request', N'licence.reject', N'licence.install', N'installkey.claim',
        N'support.open', N'support.close', N'support.close.unrecorded', N'support.close.sessions', N'support.refused', N'support.request.open', N'support.request.close', N'support.setting',
        N'run.interrupted',
        N'legacy.event'))
        THROW 50182, N'the audit action is not in ScheduleIT''s closed action list', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE JSON_VALUE(Doc, '$.Action') IS NOT NULL
               AND (ISNULL(JSON_VALUE(Doc, '$.ActorSource'), N'') COLLATE Latin1_General_BIN2 NOT IN (N'web', N'api', N'job', N'engine', N'setup', N'cli')
                    OR ISNULL(JSON_VALUE(Doc, '$.Outcome'), N'') COLLATE Latin1_General_BIN2 NOT IN (N'ok', N'error', N'refused', N'held')))
        THROW 50183, N'an audit row names its actor source (web, api, job, engine, setup, cli) and its outcome (ok, error, refused, held)', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE JSON_VALUE(Doc, '$.Action') IS NOT NULL
               AND (LEN(LTRIM(ISNULL(JSON_VALUE(Doc, '$.Actor'), N''))) = 0 OR LEN(LTRIM(ISNULL(JSON_VALUE(Doc, '$.Target'), N''))) = 0))
        THROW 50184, N'an audit row names its actor and its target', 1;
    IF EXISTS (SELECT 1 FROM inserted WHERE JSON_VALUE(Doc, '$.Action') IS NOT NULL AND ISNULL(JSON_VALUE(Doc, '$.WhatIf'), N'') NOT IN (N'true', N'false'))
        THROW 50185, N'an audit row says whether it is a plan (WhatIf true) or a change (false)', 1;
    -- Before / AfterJson are JSON text (a value over 4000 characters is not read by JSON_VALUE and is not checked here)
    IF EXISTS (SELECT 1 FROM inserted WHERE (JSON_VALUE(Doc, '$.BeforeJson') IS NOT NULL AND ISJSON(JSON_VALUE(Doc, '$.BeforeJson')) = 0)
                                         OR (JSON_VALUE(Doc, '$.AfterJson') IS NOT NULL AND ISJSON(JSON_VALUE(Doc, '$.AfterJson')) = 0))
        THROW 50186, N'BeforeJson and AfterJson are JSON', 1;
END
GO
CREATE OR ALTER TRIGGER sit.TR_audit_appendonly ON sit.audit INSTEAD OF UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted) THROW 50187, N'the audit trail is append-only: a row is never changed (AUDIT-1.3)', 1;
    IF NOT EXISTS (SELECT 1 FROM deleted) RETURN;
    -- only the retention purge deletes, and only rows of whole months older than 13 full months
    IF ISNULL(TRY_CONVERT(int, SESSION_CONTEXT(N'sit_audit_purge')), 0) <> 1
        THROW 50188, N'the audit trail is append-only: rows leave it only through the retention purge (sit.usp_AuditPurge)', 1;
    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    IF EXISTS (SELECT 1 FROM deleted WHERE [Timestamp] >= DATEADD(month, -13, DATEFROMPARTS(YEAR(@now), MONTH(@now), 1)))
        THROW 50189, N'the retention purge removes only rows older than 13 full months', 1;
    DELETE a FROM sit.audit a JOIN deleted d ON d.PartitionKey = a.PartitionKey AND d.RowKey = a.RowKey;
END
GO
-- the 13-month retention (AUDIT-1.3): the ONE delete path. caj-sit-updater runs it on every run (Invoke-SitAuditRetention);
-- rows cross the line once a month, so it deletes once a month - at most 50,000 rows a call, the rest on the next run -
-- and records audit.retention (cutoff, deleted, remaining) in the same transaction. Nothing to delete = nothing written.
CREATE OR ALTER PROCEDURE sit.usp_AuditPurge @by nvarchar(200) = N'caj-sit-updater'
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    DECLARE @cut datetime2(3) = DATEADD(month, -13, DATEFROMPARTS(YEAR(@now), MONTH(@now), 1));
    DECLARE @before bigint, @after bigint;
    IF @by IS NULL OR LEN(LTRIM(@by)) = 0 SET @by = N'caj-sit-updater';
    BEGIN TRY
        BEGIN TRANSACTION;
        SET @before = (SELECT COUNT_BIG(*) FROM sit.audit WHERE [Timestamp] < @cut);
        IF @before > 0
        BEGIN
            EXEC sp_set_session_context @key = N'sit_audit_purge', @value = 1;
            DELETE TOP (50000) FROM sit.audit WHERE [Timestamp] < @cut;
            EXEC sp_set_session_context @key = N'sit_audit_purge', @value = NULL;
        END
        SET @after = (SELECT COUNT_BIG(*) FROM sit.audit WHERE [Timestamp] < @cut);
        IF @before > @after
        BEGIN
            -- AfterJson is JSON TEXT (a string in the row, like every writer's): built in a variable, so FOR JSON escapes it
            DECLARE @afterJson nvarchar(max) = (SELECT 13 AS months, CONVERT(nvarchar(30), @cut, 127) + N'Z' AS cutoffUtc, @before - @after AS deleted, @after AS remaining FOR JSON PATH, WITHOUT_ARRAY_WRAPPER);
            DECLARE @ticks bigint = DATEDIFF_BIG(microsecond, CAST('0001-01-01' AS datetime2(7)), CAST(@now AS datetime2(7))) * 10;
            INSERT sit.audit (PartitionKey, RowKey, Doc)
            VALUES (FORMAT(@now, 'yyyyMM'), RIGHT(N'0000000000000000000' + CAST(9223372036854775807 - @ticks AS nvarchar(19)), 19) + N'-' + LEFT(REPLACE(CONVERT(nvarchar(36), NEWID()), N'-', N''), 6),
                    (SELECT N'audit.retention' AS Action, LEFT(@by, 200) AS Actor, N'job' AS ActorSource, N'audit|sit.audit' AS Target,
                            CONCAT(N'retention: ', @before - @after, N' row(s) from before ', CONVERT(nvarchar(10), @cut, 23), N' removed (13 full months kept)',
                                   CASE WHEN @after > 0 THEN CONCAT(N'; ', @after, N' left for the next run') ELSE N'' END) AS Details,
                            N'ok' AS Outcome, CAST(0 AS bit) AS WhatIf, CONVERT(nvarchar(30), @now, 127) + N'Z' AS AtUtc,
                            @afterJson AS AfterJson
                     FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
        END
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        EXEC sp_set_session_context @key = N'sit_audit_purge', @value = NULL;
        THROW;
    END CATCH
    SELECT @before - ISNULL(@after, @before) AS deleted, ISNULL(@after, 0) AS remaining, @cut AS cutoffUtc;
END
GO
