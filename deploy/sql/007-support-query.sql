-- ScheduleIT support-query views (framework PRIVATE-SUPPORT-READ-1 v2 point 3; lane l44a; the 12 views agreed in
-- docs/drafts/support-read-views.md). Applied by deploy/Deploy-SitSql.ps1 as the SQL admin, ONLY while the install setting
-- supportQuery is on, AFTER the shared helper's journal script (Get-SupportQueryJournalSql: the schema sitsupportread owned
-- by the owner of schema sit, the two append-only ledger tables sit.SupportQueryNonce / sit.SupportQueryAudit, the journal
-- procedure and the customer's audit view SupportQueryAuditVisible - deployed verbatim, never written here).
-- Rules (point 3 c-h): every view is owned by the schema owner (no owner change here: ownership chaining reads the
-- base tables, the read identity is denied schema sit); named fields only, never a raw Doc column; no person names or
-- mail addresses (an actor only as a 16-hex SHA-256 prefix); settings through an allow-list; the newest N rows in the view
-- itself; no function or synonym is called (the view hash covers the view's own text only). Every view batch starts with
-- its CREATE line, so the stored definition is the text the pack's viewSha256 was computed from
-- (tools/Update-SitSupportQueryPack.ps1).
-- A free-text or nested-list value (ErrorDetail, CurrentTask, TaskResults, LastError, Undelivered, Interrupted, Why) is read
-- with OPENJSON(<t>.Doc) WITH (<name> nvarchar(max) '$.<name>') and cut with LEFT() after: JSON_VALUE returns NULL for a
-- value over 4000 characters (1.2.44 review B-M1, lane l45a), which lost every step of a long run and the counts and errors
-- that matter most. The WITH clause names its fields, so no raw Doc is exposed.
-- The newest N rows are taken FIRST (TOP (n) ... ORDER BY in a derived table that passes Doc through as 'Doc AS Doc', never
-- a column of the view), and only then OPENJSON(<x>.Doc) runs outside it - on those N rows, not on every Doc of the table
-- (1.2.45 review A-L5 + B-L1, lane l47c: v_runs, v_run_steps, v_alerts' events). Same rows and columns as before.
-- The install's own values for the job (product, environment, install, job name, reader, the Support app's audience):
-- written by Deploy-SitSql from the install's facts - the job reads them here, never from its start override.
IF OBJECT_ID(N'sit.support_query_install', N'U') IS NULL
    CREATE TABLE sit.support_query_install (
        Id              tinyint          NOT NULL CONSTRAINT PK_support_query_install PRIMARY KEY CONSTRAINT CK_sqinstall_one CHECK (Id = 1),
        Product         varchar(8)       NOT NULL CONSTRAINT CK_sqinstall_product CHECK (Product = 'sit'),
        EnvironmentId   nvarchar(64)     NOT NULL,
        InstallId       nvarchar(64)     NOT NULL,
        JobName         nvarchar(64)     NOT NULL CONSTRAINT CK_sqinstall_job CHECK (JobName = N'caj-sit-support-query'),
        ReaderPrincipal nvarchar(128)    NOT NULL CONSTRAINT CK_sqinstall_reader CHECK (ReaderPrincipal = N'id-sit-support-read'),
        ReaderClientId  uniqueidentifier NOT NULL,
        Audience        nvarchar(200)    NOT NULL,
        SetUtc          datetime2(3)     NOT NULL CONSTRAINT DF_sqinstall_SetUtc DEFAULT SYSUTCDATETIME());
GO
CREATE OR ALTER VIEW sitsupportread.SupportQueryInstall
AS
SELECT Product, EnvironmentId, InstallId, JobName, ReaderPrincipal, ReaderClientId, Audience, SetUtc
FROM sit.support_query_install
WHERE Id = 1;
GO
CREATE OR ALTER VIEW sitsupportread.v_runs
AS
SELECT
  x.RunId, x.[Day], x.JobId, JSON_VALUE(x.Doc, '$.JobName') AS JobName, JSON_VALUE(x.Doc, '$.Group') AS [Group],
  JSON_VALUE(x.Doc, '$.Host') AS Host, JSON_VALUE(x.Doc, '$.Runner') AS Runner, JSON_VALUE(x.Doc, '$.RunnerPool') AS RunnerPool,
  JSON_VALUE(x.Doc, '$.Trigger') AS [Trigger], x.Status,
  x.StartUtc,
  TRY_CONVERT(datetime2(3), JSON_VALUE(x.Doc, '$.EndUtc'), 127) AS EndUtc,
  TRY_CONVERT(datetime2(3), JSON_VALUE(x.Doc, '$.ScheduledUtc'), 127) AS ScheduledUtc,
  TRY_CONVERT(int, JSON_VALUE(x.Doc, '$.DurationSec')) AS DurationSec,
  TRY_CONVERT(int, JSON_VALUE(x.Doc, '$.ExitCode')) AS ExitCode,
  JSON_VALUE(x.Doc, '$.FailKind') AS FailKind,
  CAST(LEFT(d.ErrorDetail, 500) AS nvarchar(500)) AS ErrorDetail,
  TRY_CONVERT(int, JSON_VALUE(x.Doc, '$.Attempt')) AS Attempt,
  JSON_VALUE(x.Doc, '$.RetryPending') AS RetryPending,
  JSON_VALUE(x.Doc, '$.DryRun') AS DryRun,
  JSON_VALUE(x.Doc, '$.Test') AS Test,
  TRY_CONVERT(int, JSON_VALUE(x.Doc, '$.Findings')) AS Findings,
  TRY_CONVERT(int, JSON_VALUE(x.Doc, '$.TaskCount')) AS TaskCount,
  CAST(LEFT(d.CurrentTask, 200) AS nvarchar(200)) AS CurrentTask,
  TRY_CONVERT(int, JSON_VALUE(x.Doc, '$.LogLines')) AS LogLines,
  TRY_CONVERT(float, JSON_VALUE(x.Doc, '$.CpuSec')) AS CpuSec,
  TRY_CONVERT(float, JSON_VALUE(x.Doc, '$.PeakWorkingSetMB')) AS PeakWorkingSetMB,
  JSON_VALUE(x.Doc, '$.JobListVersion') AS JobListVersion,
  JSON_VALUE(x.Doc, '$.SitVersion') AS SitVersion,
  TRY_CONVERT(datetime2(3), JSON_VALUE(x.Doc, '$.HeartbeatUtc'), 127) AS HeartbeatUtc
FROM (
  SELECT TOP (500) r.RowKey AS RunId, r.PartitionKey AS [Day], r.JobId, r.Status, r.Doc AS Doc,
    TRY_CONVERT(datetime2(3), JSON_VALUE(r.Doc, '$.StartUtc'), 127) AS StartUtc
  FROM sit.runs AS r
  ORDER BY r.PartitionKey DESC, TRY_CONVERT(datetime2(3), JSON_VALUE(r.Doc, '$.StartUtc'), 127) DESC
) AS x
OUTER APPLY OPENJSON(x.Doc) WITH (ErrorDetail nvarchar(max) '$.ErrorDetail', CurrentTask nvarchar(max) '$.CurrentTask') AS d;
GO
CREATE OR ALTER VIEW sitsupportread.v_run_steps
AS
SELECT x.RunId, x.JobId, x.Host, TRY_CONVERT(int, s.[key]) + 1 AS StepNo,
  LEFT(JSON_VALUE(s.[value], '$.name'), 200) AS StepName,
  JSON_VALUE(s.[value], '$.status') AS StepStatus,
  TRY_CONVERT(int, JSON_VALUE(s.[value], '$.exitCode')) AS StepExitCode,
  TRY_CONVERT(datetime2(3), JSON_VALUE(s.[value], '$.startUtc'), 127) AS StepStartUtc,
  TRY_CONVERT(int, JSON_VALUE(s.[value], '$.durationSec')) AS StepDurationSec
FROM (
  SELECT TOP (500) r.RowKey AS RunId, r.JobId, JSON_VALUE(r.Doc, '$.Host') AS Host, r.Doc AS Doc
  FROM sit.runs AS r
  ORDER BY r.PartitionKey DESC, TRY_CONVERT(datetime2(3), JSON_VALUE(r.Doc, '$.StartUtc'), 127) DESC
) AS x
OUTER APPLY OPENJSON(x.Doc) WITH (TaskResults nvarchar(max) '$.TaskResults') AS d
CROSS APPLY OPENJSON(CASE WHEN ISJSON(d.TaskResults) = 1 THEN d.TaskResults END) AS s;
GO
CREATE OR ALTER VIEW sitsupportread.v_jobs
AS
SELECT TOP (500)
  JSON_VALUE(j.[value], '$.id') AS JobId, JSON_VALUE(j.[value], '$.name') AS Name, JSON_VALUE(j.[value], '$.group') AS [Group],
  JSON_VALUE(j.[value], '$.enabled') AS Enabled, JSON_VALUE(j.[value], '$.runner') AS Runner, JSON_VALUE(j.[value], '$.host') AS Host,
  JSON_VALUE(j.[value], '$.schedule.type') AS ScheduleType, JSON_VALUE(j.[value], '$.schedule.at') AS ScheduleAt,
  JSON_VALUE(j.[value], '$.schedule.everyMinutes') AS ScheduleEveryMinutes,
  TRY_CONVERT(int, JSON_VALUE(j.[value], '$.timeoutMinutes')) AS TimeoutMinutes,
  (SELECT COUNT(*) FROM OPENJSON(j.[value], '$.tasks')) AS TaskCount,
  JSON_VALUE(j.[value], '$.policy.calendar') AS CalendarName,
  JSON_VALUE(j.[value], '$.containerJob') AS ContainerJob,
  CASE WHEN JSON_VALUE(j.[value], '$.runAs') IS NULL AND JSON_QUERY(j.[value], '$.runAs') IS NULL THEN N'default'
       WHEN JSON_VALUE(j.[value], '$.runAs') LIKE N'%$' THEN N'gmsa' ELSE N'account' END AS RunAsKind,
  c.Version AS ConfigVersion, c.SavedUtc AS ConfigSavedUtc,
  lr.RowKey AS LastRunId, lr.Status AS LastRunStatus, lr.StartUtc AS LastRunStartUtc, lr.FailKind AS LastRunFailKind
FROM sit.config AS c
CROSS APPLY OPENJSON(CASE WHEN c.Name = N'jobs.json' AND ISJSON(c.Content) = 1 THEN c.Content END, '$.jobs') AS j
OUTER APPLY (SELECT TOP (1) r.RowKey, r.Status, TRY_CONVERT(datetime2(3), JSON_VALUE(r.Doc, '$.StartUtc'), 127) AS StartUtc, JSON_VALUE(r.Doc, '$.FailKind') AS FailKind
             FROM sit.runs AS r WHERE r.JobId = JSON_VALUE(j.[value], '$.id') ORDER BY r.PartitionKey DESC, r.RowKey DESC) AS lr
WHERE c.Name = N'jobs.json' AND j.[type] = 5
ORDER BY lr.StartUtc DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_schedule_rules
AS
SELECT TOP (100) x.RuleType, x.Id, x.Scope, x.FromUtc, x.ToUtc, x.RepeatType, x.RepeatDays, x.RepeatFrom, x.RepeatTo, x.Mode,
  CASE WHEN x.FromUtc <= SYSUTCDATETIME() AND x.ToUtc > SYSUTCDATETIME() THEN 1 ELSE 0 END AS ActiveNow,
  x.CalendarName, x.Holidays, x.ExtraDaysCount
FROM (
  SELECT N'maintenance' AS RuleType, LEFT(JSON_VALUE(m.[value], '$.id'), 100) AS Id, LEFT(JSON_VALUE(m.[value], '$.scope'), 100) AS Scope,
    TRY_CONVERT(datetime2(3), JSON_VALUE(m.[value], '$.fromUtc'), 127) AS FromUtc, TRY_CONVERT(datetime2(3), JSON_VALUE(m.[value], '$.toUtc'), 127) AS ToUtc,
    JSON_VALUE(m.[value], '$.repeat.type') AS RepeatType, LEFT(JSON_QUERY(m.[value], '$.repeat.days'), 100) AS RepeatDays,
    JSON_VALUE(m.[value], '$.repeat.from') AS RepeatFrom, JSON_VALUE(m.[value], '$.repeat.to') AS RepeatTo, JSON_VALUE(m.[value], '$.mode') AS Mode,
    CAST(NULL AS nvarchar(100)) AS CalendarName, CAST(NULL AS nvarchar(20)) AS Holidays, CAST(NULL AS int) AS ExtraDaysCount
  FROM sit.config AS c CROSS APPLY OPENJSON(CASE WHEN c.Name = N'jobs.json' AND ISJSON(c.Content) = 1 THEN c.Content END, '$.rules.maintenance') AS m
  WHERE c.Name = N'jobs.json' AND m.[type] = 5
  UNION ALL
  SELECT N'calendar', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    LEFT(k.[key], 100), LEFT(JSON_VALUE(k.[value], '$.holidays'), 20), (SELECT COUNT(*) FROM OPENJSON(k.[value], '$.extraDays'))
  FROM sit.config AS c CROSS APPLY OPENJSON(CASE WHEN c.Name = N'jobs.json' AND ISJSON(c.Content) = 1 THEN c.Content END, '$.rules.calendars') AS k
  WHERE c.Name = N'jobs.json' AND k.[type] = 5
) AS x
ORDER BY x.ToUtc DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_agents
AS
SELECT TOP (200)
  a.RowKey AS HostName, JSON_VALUE(h.Doc, '$.State') AS HostState, JSON_VALUE(h.Doc, '$.OnDemand') AS OnDemand,
  TRY_CONVERT(datetime2(3), JSON_VALUE(h.Doc, '$.ChangedUtc'), 127) AS HostChangedUtc,
  TRY_CONVERT(datetime2(3), JSON_VALUE(h.Doc, '$.UninstalledUtc'), 127) AS UninstalledUtc,
  TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.HeartbeatUtc'), 127) AS HeartbeatUtc,
  DATEDIFF(minute, TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.HeartbeatUtc'), 127), SYSUTCDATETIME()) AS HeartbeatAgeMin,
  JSON_VALUE(a.Doc, '$.AgentVersion') AS AgentVersion, JSON_VALUE(a.Doc, '$.Channel') AS Channel, JSON_VALUE(a.Doc, '$.PackageSha256') AS PackageSha256,
  LEFT(JSON_VALUE(a.Doc, '$.OS'), 100) AS OS, JSON_VALUE(a.Doc, '$.PwshVersion') AS PwshVersion, JSON_VALUE(a.Doc, '$.Paused') AS Paused,
  JSON_VALUE(a.Doc, '$.JobListVersion') AS JobListVersion,
  (SELECT c.Version FROM sit.config AS c WHERE c.Name = N'jobs.json') AS CurrentJobListVersion,
  CAST(LEFT(d.LastError, 400) AS nvarchar(400)) AS LastError,
  CASE WHEN ISJSON(d.Undelivered) = 1 THEN (SELECT COUNT(*) FROM OPENJSON(d.Undelivered)) END AS UndeliveredCount,
  CASE WHEN ISJSON(d.Interrupted) = 1 THEN (SELECT COUNT(*) FROM OPENJSON(d.Interrupted)) END AS InterruptedCount
FROM sit.agents AS a
LEFT JOIN sit.hosts AS h ON h.RowKey = a.RowKey
OUTER APPLY OPENJSON(a.Doc) WITH (LastError nvarchar(max) '$.LastError', Undelivered nvarchar(max) '$.Undelivered', Interrupted nvarchar(max) '$.Interrupted') AS d
ORDER BY TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.HeartbeatUtc'), 127) DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_commands
AS
SELECT TOP (500)
  c.PartitionKey AS [Partition], c.RowKey AS CommandId, COALESCE(JSON_VALUE(c.Doc, '$.Action'), JSON_VALUE(c.Doc, '$.action')) AS Action,
  COALESCE(JSON_VALUE(c.Doc, '$.JobId'), JSON_VALUE(c.Doc, '$.jobId')) AS JobId, c.Status,
  TRY_CONVERT(datetime2(3), COALESCE(JSON_VALUE(c.Doc, '$.QueuedUtc'), JSON_VALUE(c.Doc, '$.queuedUtc')), 127) AS QueuedUtc,
  TRY_CONVERT(datetime2(3), COALESCE(JSON_VALUE(c.Doc, '$.HandledUtc'), JSON_VALUE(c.Doc, '$.handledUtc')), 127) AS HandledUtc,
  JSON_VALUE(c.Doc, '$.RequestId') AS RequestId,
  DATEDIFF(minute, TRY_CONVERT(datetime2(3), COALESCE(JSON_VALUE(c.Doc, '$.QueuedUtc'), JSON_VALUE(c.Doc, '$.queuedUtc')), 127),
    COALESCE(TRY_CONVERT(datetime2(3), COALESCE(JSON_VALUE(c.Doc, '$.HandledUtc'), JSON_VALUE(c.Doc, '$.handledUtc')), 127), SYSUTCDATETIME())) AS WaitMin
FROM sit.commands AS c
WHERE c.PartitionKey NOT LIKE N'%[_]plan'
ORDER BY TRY_CONVERT(datetime2(3), COALESCE(JSON_VALUE(c.Doc, '$.QueuedUtc'), JSON_VALUE(c.Doc, '$.queuedUtc')), 127) DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_alerts
AS
SELECT o.RowType, o.AlertKey, o.Kind, o.Class, o.JobId, o.[Group], o.Variant, o.State, o.[Count], o.Mails, o.FirstUtc, o.LastSeenUtc, o.LastMailUtc, o.EventAction, o.AtUtc, o.Why
FROM (
  SELECT TOP (200) N'open' AS RowType, a.RowKey AS AlertKey, JSON_VALUE(a.Doc, '$.Kind') AS Kind, JSON_VALUE(a.Doc, '$.Class') AS Class,
    JSON_VALUE(a.Doc, '$.JobId') AS JobId, JSON_VALUE(a.Doc, '$.Group') AS [Group], JSON_VALUE(a.Doc, '$.Variant') AS Variant,
    JSON_VALUE(a.Doc, '$.State') AS State, TRY_CONVERT(int, JSON_VALUE(a.Doc, '$.Count')) AS [Count], TRY_CONVERT(int, JSON_VALUE(a.Doc, '$.Mails')) AS Mails,
    TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.FirstUtc'), 127) AS FirstUtc, TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.LastSeenUtc'), 127) AS LastSeenUtc,
    TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.LastMailUtc'), 127) AS LastMailUtc, JSON_VALUE(a.Doc, '$.Event') AS EventAction,
    CAST(NULL AS datetime2(3)) AS AtUtc, CAST(NULL AS nvarchar(400)) AS Why
  FROM sit.alerts AS a WHERE a.PartitionKey = N'open'
  ORDER BY TRY_CONVERT(datetime2(3), JSON_VALUE(a.Doc, '$.LastSeenUtc'), 127) DESC
) AS o
UNION ALL
SELECT e.RowType, e.AlertKey, e.Kind, e.Class, e.JobId, e.[Group], e.Variant, e.State, e.[Count], e.Mails, e.FirstUtc, e.LastSeenUtc, e.LastMailUtc, e.EventAction, e.AtUtc,
  CAST(LEFT(d.Why, 400) AS nvarchar(400)) AS Why
FROM (
  SELECT TOP (300) CASE WHEN a.PartitionKey = N'uplink' THEN N'uplink' ELSE N'event' END AS RowType, a.RowKey AS AlertKey,
    JSON_VALUE(a.Doc, '$.Kind') AS Kind, JSON_VALUE(a.Doc, '$.Class') AS Class, JSON_VALUE(a.Doc, '$.JobId') AS JobId, JSON_VALUE(a.Doc, '$.Group') AS [Group],
    JSON_VALUE(a.Doc, '$.Variant') AS Variant, JSON_VALUE(a.Doc, '$.State') AS State, TRY_CONVERT(int, JSON_VALUE(a.Doc, '$.Count')) AS [Count],
    TRY_CONVERT(int, JSON_VALUE(a.Doc, '$.Mails')) AS Mails, CAST(NULL AS datetime2(3)) AS FirstUtc, CAST(NULL AS datetime2(3)) AS LastSeenUtc,
    CAST(NULL AS datetime2(3)) AS LastMailUtc, JSON_VALUE(a.Doc, '$.Event') AS EventAction,
    TRY_CONVERT(datetime2(3), COALESCE(JSON_VALUE(a.Doc, '$.AtUtc'), JSON_VALUE(a.Doc, '$.SentUtc')), 127) AS AtUtc, a.Doc AS Doc
  FROM sit.alerts AS a
  WHERE (a.PartitionKey = N'uplink' AND a.RowKey IN (N'mailfail', N'mailscope', N'setupsent', N'docscheck'))
     OR a.PartitionKey NOT IN (N'open', N'uplink')
  ORDER BY a.[Timestamp] DESC
) AS e
OUTER APPLY OPENJSON(e.Doc) WITH (Why nvarchar(max) '$.Why') AS d;
GO
CREATE OR ALTER VIEW sitsupportread.v_settings
AS
SELECT s.Name, s.Value, s.SetUtc, CASE WHEN s.SetBy LIKE N'%@%' THEN N'person' ELSE N'system' END AS SetByKind
FROM sit.settings AS s
WHERE s.Name IN (N'WebAppAlwaysOn', N'AlertLevel', N'NumberFormatDefault', N'GetStartedOpen', N'PeopleSearch')
UNION ALL
SELECT c.Name, LEFT(c.Content, 10), c.SavedUtc, N'system'
FROM sit.config AS c
WHERE c.Name = N'packages-single-admin';
GO
CREATE OR ALTER VIEW sitsupportread.v_packages
AS
SELECT TOP (300)
  p.PackageId, p.Kind, p.Source, p.Withdrawn, p.WithdrawnUtc, v.Version, v.SavedUtc, v.ValidationState, v.ValidationRuleSet, v.ValidatedUtc,
  (SELECT COUNT(*) FROM OPENJSON(ISNULL(v.ValidationFindings, N'[]')) WITH (Level nvarchar(10) N'$.Level') AS f WHERE f.Level = N'warn') AS WarnCount,
  (SELECT COUNT(*) FROM OPENJSON(ISNULL(v.ValidationFindings, N'[]')) WITH (Level nvarchar(10) N'$.Level') AS f WHERE f.Level = N'error') AS ErrorCount,
  v.PackageHash, d.Decision AS LatestDecision, d.DecidedUtc, d.Mfa, d.SingleAdmin,
  CASE WHEN EXISTS (SELECT 1 FROM sit.vPackagesApproved AS x WHERE x.PackageId = v.PackageId AND x.Version = v.Version) THEN 1 ELSE 0 END AS IsRunnable,
  CASE WHEN ISJSON(n.Missing) = 1 THEN (SELECT COUNT(*) FROM OPENJSON(n.Missing)) END AS MissingCount, n.CheckedUtc
FROM sit.package_versions AS v
JOIN sit.packages AS p ON p.PackageId = v.PackageId
OUTER APPLY (SELECT TOP (1) a.Decision, a.DecidedUtc, a.Mfa, a.SingleAdmin FROM sit.package_approvals AS a WHERE a.PackageId = v.PackageId AND a.Version = v.Version ORDER BY a.ApprovalId DESC) AS d
LEFT JOIN sit.package_needs AS n ON n.PackageId = v.PackageId AND n.Version = v.Version
ORDER BY v.SavedUtc DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_security_releases
AS
SELECT TOP (200) r.Id, r.TaskId, r.Step, r.AtUtc, r.RecordedUtc, LEFT(r.Detail, 300) AS Detail
FROM sit.security_releases AS r
ORDER BY r.AtUtc DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_release_licence_events
AS
SELECT TOP (200)
  a.Id, a.[Timestamp] AS TsUtc, JSON_VALUE(a.Doc, '$.Action') AS Action, JSON_VALUE(a.Doc, '$.ActorSource') AS ActorSource,
  LOWER(LEFT(CONVERT(char(64), HASHBYTES('SHA2_256', LOWER(ISNULL(JSON_VALUE(a.Doc, '$.Actor'), N''))), 2), 16)) AS ActorHash,
  CASE WHEN CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) > 0 THEN LEFT(JSON_VALUE(a.Doc, '$.Target'), CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) - 1) END AS TargetEntity,
  JSON_VALUE(a.Doc, '$.Outcome') AS Outcome, JSON_VALUE(a.Doc, '$.WhatIf') AS WhatIf, JSON_VALUE(a.Doc, '$.CorrelationId') AS CorrelationId, JSON_VALUE(a.Doc, '$.RunId') AS RunId
FROM sit.audit AS a
WHERE JSON_VALUE(a.Doc, '$.Action') LIKE N'release.%' OR JSON_VALUE(a.Doc, '$.Action') LIKE N'licence.%' OR JSON_VALUE(a.Doc, '$.Action') LIKE N'imagepatch.%'
   OR JSON_VALUE(a.Doc, '$.Action') IN (N'installkey.claim', N'image.prune', N'imageprune.switch', N'sqlaudit.apply', N'webapp.apply')
ORDER BY a.[Timestamp] DESC;
GO
CREATE OR ALTER VIEW sitsupportread.v_audit
AS
SELECT TOP (1000)
  a.Id, a.[Timestamp] AS TsUtc, JSON_VALUE(a.Doc, '$.Action') AS Action, JSON_VALUE(a.Doc, '$.ActorSource') AS ActorSource,
  LOWER(LEFT(CONVERT(char(64), HASHBYTES('SHA2_256', LOWER(ISNULL(JSON_VALUE(a.Doc, '$.Actor'), N''))), 2), 16)) AS ActorHash,
  CASE WHEN CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) > 0 THEN LEFT(JSON_VALUE(a.Doc, '$.Target'), CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) - 1) END AS TargetEntity,
  CASE WHEN CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) > 0
        AND LEFT(JSON_VALUE(a.Doc, '$.Target'), CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) - 1) IN (N'job', N'host', N'package', N'setting', N'release', N'image', N'webapp', N'sqlaudit')
       THEN LEFT(SUBSTRING(JSON_VALUE(a.Doc, '$.Target'), CHARINDEX(N'|', JSON_VALUE(a.Doc, '$.Target')) + 1, 200), 200) END AS TargetKey,
  LOWER(LEFT(CONVERT(char(64), HASHBYTES('SHA2_256', ISNULL(JSON_VALUE(a.Doc, '$.Target'), N'')), 2), 16)) AS TargetHash,
  JSON_VALUE(a.Doc, '$.Outcome') AS Outcome, JSON_VALUE(a.Doc, '$.WhatIf') AS WhatIf, JSON_VALUE(a.Doc, '$.CorrelationId') AS CorrelationId, JSON_VALUE(a.Doc, '$.RunId') AS RunId
FROM sit.audit AS a
ORDER BY a.[Timestamp] DESC;
GO
