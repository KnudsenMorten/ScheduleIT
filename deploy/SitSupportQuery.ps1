#Requires -Version 7.2
<#
  SitSupportQuery.ps1 -- the deploy side of ScheduleIT's support-query read path (framework PRIVATE-SUPPORT-READ-1 v2;
  lane l44a). Dot-sourced by deploy\Deploy-SitSql.ps1 and tools\Update-SitSupportQueryPack.ps1. Pure functions only (no
  sign-in, no call): the read identity's grants and denies, their exact read-back, the install's own values for the job,
  and the view batches of deploy\sql\007-support-query.sql (whose texts the pack's viewSha256 values are computed from).
  The journal procedure, its two append-only ledger tables and the customer's audit view are the SHARED helper's
  (src\ScheduleIT.Common\vendor\support-query\SupportQuery.ps1, Get-SupportQueryJournalSql) - deployed verbatim, never here.
  Everything here runs ONLY while the install setting supportQuery is on (Test-SitSupportQueryOn); the new rights wait
  on the owner's decision 15f4b90b. The one exception is the off teardown (1.2.44 review A-M1, lane l45a):
  Get-SitSupportQueryReaderDropSql / -GoneSql drop the read identity's user while the setting is off.
#>

$script:SitSupportQueryProduct = 'sit'
$script:SitSupportQueryBaseSchema = 'sit'
$script:SitSupportQueryReadSchema = 'sitsupportread'
$script:SitSupportQueryReader = 'id-sit-support-read'
$script:SitSupportQueryJob = 'caj-sit-support-query'
$script:SitSupportQueryQueue = 'sit-support-query'

function Get-SitSupportQueryViewBatches {
    <# Pure. The view batches of deploy\sql\007-support-query.sql: an ordered map view name -> the batch text exactly as the
       deploy sends it (split on GO lines, as Deploy-SitSql's Invoke-Batches does). Only batches that START with
       'CREATE OR ALTER VIEW sitsupportread.<name>' (leading white space aside) count; any other batch is not a view. #>
    param([Parameter(Mandatory)][string]$SqlText)
    $out = [ordered]@{}
    foreach ($b in ($SqlText -split '(?m)^\s*GO\s*$')) {
        if ($b -match '\A\s*CREATE OR ALTER VIEW sitsupportread\.([A-Za-z_][A-Za-z0-9_]*)\s') { $out[$Matches[1]] = $b }
    }
    $out
}

function Get-SitSupportQueryReaderSql {
    <# Pure. The read identity's database user (contained, from its client id) and EXACTLY its rights (PRIVATE-SUPPORT-READ-1
       point 3): SELECT on the read schema's views, EXECUTE on the journal procedure, VIEW DEFINITION on the database
       (metadata only), EXECUTE on the support-level read where the support grant path exists, and DENY on the base
       schemas (sit, and sitsupport where it exists). No role membership. -WithSupportSchema: sitsupport exists (customer). #>
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$ClientId, [bool]$WithSupportSchema = $true)
    $sid = '0x' + [Convert]::ToHexString(([guid]$ClientId).ToByteArray())
    $u = "[$script:SitSupportQueryReader]"
    $l = [System.Collections.Generic.List[string]]::new()
    $l.Add("IF DATABASE_PRINCIPAL_ID(N'$script:SitSupportQueryReader') IS NULL CREATE USER $u WITH SID = $sid, TYPE = E;")
    $l.Add("GRANT SELECT ON SCHEMA::[$script:SitSupportQueryReadSchema] TO $u;")
    $l.Add("GRANT EXECUTE ON OBJECT::[$script:SitSupportQueryReadSchema].[usp_SupportQueryJournal] TO $u;")
    $l.Add("GRANT VIEW DEFINITION TO $u;")
    $l.Add("DENY SELECT, INSERT, UPDATE, DELETE, ALTER ON SCHEMA::[$script:SitSupportQueryBaseSchema] TO $u;")
    if ($WithSupportSchema) {
        $l.Add("GRANT EXECUTE ON OBJECT::[sitsupport].[usp_SupportLevel] TO $u;")
        $l.Add("DENY SELECT, INSERT, UPDATE, DELETE, ALTER ON SCHEMA::[sitsupport] TO $u;")
    }
    $l -join "`n"
}

function Get-SitSupportQueryReaderDropSql {
    <# Pure. supportQuery off (1.2.44 review A-M1, lane l45a): the read identity's database user is dropped when it exists -
       DROP USER takes every grant and deny it held with it. Nothing else: the views, the journal procedure and its
       append-only ledger tables stay (the customer's audit of past reads). #>
    "IF DATABASE_PRINCIPAL_ID(N'$script:SitSupportQueryReader') IS NOT NULL DROP USER [$script:SitSupportQueryReader];"
}

function Get-SitSupportQueryReaderGoneSql {
    # the read-back of Get-SitSupportQueryReaderDropSql: users = 0 when the read identity has no database user (and so no right)
    "SELECT COUNT(*) AS users FROM sys.database_principals WHERE name = N'$script:SitSupportQueryReader';"
}

function Get-SitSupportQueryReaderExpected {
    <# Pure. The read identity's rights as the read-back returns them ('Class|Target|Permission|State'), sorted ordinal -
       exactly these, nothing more (CONNECT comes with CREATE USER). #>
    param([bool]$WithSupportSchema = $true)
    $x = [System.Collections.Generic.List[string]]::new()
    $x.Add('DATABASE||CONNECT|GRANT'); $x.Add('DATABASE||VIEW DEFINITION|GRANT')
    $x.Add("SCHEMA|$script:SitSupportQueryReadSchema|SELECT|GRANT")
    $x.Add("OBJECT_OR_COLUMN|$script:SitSupportQueryReadSchema.usp_SupportQueryJournal|EXECUTE|GRANT")
    $schemas = @($script:SitSupportQueryBaseSchema) + @(if ($WithSupportSchema) { 'sitsupport' })
    foreach ($s in $schemas) { foreach ($p in 'SELECT', 'INSERT', 'UPDATE', 'DELETE', 'ALTER') { $x.Add("SCHEMA|$s|$p|DENY") } }
    if ($WithSupportSchema) { $x.Add('OBJECT_OR_COLUMN|sitsupport.usp_SupportLevel|EXECUTE|GRANT') }
    $a = [string[]]$x.ToArray(); [Array]::Sort($a, [StringComparer]::Ordinal); , $a
}

function Get-SitSupportQueryReaderReadSql {
    # every permission and role membership of the read identity, one Line each (Get-SitSupportQueryReaderExpected's form)
    @"
SELECT CONCAT(p.class_desc, N'|',
  CASE p.class WHEN 0 THEN N'' WHEN 3 THEN SCHEMA_NAME(p.major_id) WHEN 1 THEN CONCAT(OBJECT_SCHEMA_NAME(p.major_id), N'.', OBJECT_NAME(p.major_id), CASE WHEN p.minor_id <> 0 THEN N':column' ELSE N'' END) ELSE CONCAT(N'class', p.class, N':', p.major_id) END,
  N'|', p.permission_name, N'|', p.state_desc) AS Line
FROM sys.database_permissions AS p
WHERE p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'$script:SitSupportQueryReader')
UNION ALL
SELECT CONCAT(N'ROLE|', USER_NAME(m.role_principal_id), N'|MEMBER|GRANT') FROM sys.database_role_members AS m
WHERE m.member_principal_id = DATABASE_PRINCIPAL_ID(N'$script:SitSupportQueryReader');
"@
}

function Test-SitSupportQueryReaderRights {
    <# Pure. The read-back rows (Line) against Get-SitSupportQueryReaderExpected: any missing or extra line (another grant,
       a role membership, a column grant, WITH GRANT OPTION) is refused. -> @{ Ok; Errors } #>
    param([AllowNull()][object[]]$Rows, [bool]$WithSupportSchema = $true)
    $have = [string[]]@($Rows | Where-Object { $_ } | ForEach-Object { "$($_.Line)" })
    [Array]::Sort($have, [StringComparer]::Ordinal)
    $want = Get-SitSupportQueryReaderExpected -WithSupportSchema $WithSupportSchema
    $e = [System.Collections.Generic.List[string]]::new()
    if (-not $have.Count) { $e.Add("the database user $script:SitSupportQueryReader does not exist (no permission read back)") }
    foreach ($w in $want) { if ($have -cnotcontains $w) { $e.Add("missing: $w") } }
    foreach ($h in $have) { if ($want -cnotcontains $h) { $e.Add("not allowed: $h") } }
    @{ Ok = ($e.Count -eq 0); Errors = $e.ToArray() }
}

function Get-SitSupportQueryInstallId {
    # the install id Invardia knows (the heartbeat's InstallId, SIT_INSTALL_ID): MD5-GUID of 'scheduleit|<installId>'
    param([Parameter(Mandatory)][string]$InstallId)
    ([guid][Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("scheduleit|$InstallId"))).ToString()
}

function Get-SitSupportQueryInstallRow {
    <# Pure. The install's own values for the job (PRIVATE-SUPPORT-READ-1 point 10: never from the request or anything a
       queue message could set): -> the SQL parameters of Get-SitSupportQueryInstallSql. -EnvironmentId = Invardia's
       environment id (releases/environment.json, the updater's cache; '' = not read yet: the job then refuses 'scope'). #>
    param([Parameter(Mandatory)][string]$InstallId, [AllowEmptyString()][string]$EnvironmentId = '',
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$ReaderClientId, [Parameter(Mandatory)][string]$Audience)
    @{ product = $script:SitSupportQueryProduct; env = "$EnvironmentId".Trim(); install = (Get-SitSupportQueryInstallId -InstallId $InstallId)
       job = $script:SitSupportQueryJob; reader = $script:SitSupportQueryReader; client = $ReaderClientId.ToLowerInvariant(); aud = "$Audience".Trim() }
}

function Get-SitSupportQueryInstallSql {
    # the one row of sit.support_query_install (deploy\sql\007-support-query.sql), written by the SQL admin at every deploy
    @'
MERGE sit.support_query_install AS t
USING (SELECT CAST(1 AS tinyint) AS Id) AS s ON t.Id = s.Id
WHEN MATCHED THEN UPDATE SET Product = @product, EnvironmentId = @env, InstallId = @install, JobName = @job, ReaderPrincipal = @reader,
     ReaderClientId = CONVERT(uniqueidentifier, @client), Audience = @aud, SetUtc = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (Id, Product, EnvironmentId, InstallId, JobName, ReaderPrincipal, ReaderClientId, Audience)
     VALUES (1, @product, @env, @install, @job, @reader, CONVERT(uniqueidentifier, @client), @aud);
'@
}
