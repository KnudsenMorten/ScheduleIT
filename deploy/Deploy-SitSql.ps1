#Requires -Version 7.2
<#
  Deploy-SitSql.ps1 -- ScheduleIT's Azure SQL (owner 2026-11-19: "should we not consider a db to make it more secure and
  reliable" / "sql now not later"), framework §12.23 SQL-ACCESS. Idempotent ARM REST + T-SQL, no modules.

    sql-sit-<t>  logical server (an install that has a server keeps it: Get-SitSqlServerName.ps1): Entra-ONLY authentication (P1), TLS 1.2, auditing to log-sit (P7; groups + filter per
                 SECURITY-BASELINE-1, deploy\Get-SitSqlAuditSetting.ps1)
    sqldb-sit    S0, 250 GB, local backup redundancy (PITR 7 days)
    schema       deploy/sql/001-schema.sql
    access       one contained user per runtime identity, created from its app id (no Graph lookup), each in ONE custom
                 role with object-level grants and no DELETE where it never deletes (P2/P3); nothing on the image-pull side
  Entra admin: -AdminAppId / -AdminName / -AdminType name one explicitly (P5). Without them - ONE path for every install,
  the internal one too (INTERNAL-VIA-SUPPORT, Invardia ruling 2026-12-08: "SQL: an admin group as at customers
  (grp-sit-sql-admins with the Support app as member) - one way") - the admin is the install's security group, below.
  Writes sqlServer / sqlDatabase into the install's facts (-Install, deploy\SitInstall.ps1; default internal).
  Every install (SECAUDIT-1a 4a, never lose SQL access): the server's standing Entra admin is the install tenant's OWN
  security group grp-sit-sql-admins (-SqlAdminGroupId names another; created when missing). A browser install adds the
  admin who runs it as a standing member. An install through the Invardia Support app makes the app a TEMPORARY member
  for this run only - recorded in the install's grant record (<name>.open-grants.json) and removed + read back by deploy\Close-SitInstallGrants.ps1 at
  the end. The Support app's standing access is a READ-ONLY database user (role sit_support_read: SELECT on schema sit).
  deploy\sql\004-support.sql adds the support grant path (SECAUDIT-1a 4b/4c) to a customer database.
  deploy\sql\005-database-stats.sql adds sitstats.usp_DatabaseStats (owner decision d7f82991; its own dbo-owned schema) to every database.
  deploy\sql\006-refresh-statistics.sql adds sitstats.usp_RefreshStatistics (owner decision 7469e135; the same route) to every database.
#>
[CmdletBinding()]
param([string]$AdminAppId, [string]$AdminName, [ValidateSet('Application', 'Group', 'User')][string]$AdminType = 'Application', [switch]$SkipAccess,
      [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal',
      # a customer install: the customer's own SQL admin group (default: the one named grp-sit-sql-admins, created if missing)
      [ValidatePattern('^$|^[0-9a-fA-F-]{36}$')][string]$SqlAdminGroupId, [string]$Reason = 'ScheduleIT install: converge Azure SQL')
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
# the internal install: only inside a Support-app run opened for the deploy (it always closes the SQL admin membership
# added below) - refused before any sign-in or write (1.2.36 review round 1 M1); a customer install is unchanged
Assert-SitInternalDeployRun -Profile $inst -Script 'deploy\Deploy-SitSql.ps1'
$base = Read-SitInstallFacts $inst
$rights = Get-SitInstallRights -Profile $inst -Rights (Get-Content (Join-Path $PSScriptRoot 'sit-identity-rights.json') -Raw | ConvertFrom-Json) -SupportQuery (Test-SitSupportQueryOn $base)
$arm = 'https://management.azure.com'
$rgId = "/subscriptions/$($base.subscriptionId)/resourceGroups/$($base.resourceGroup)"
$t = $base.storageAccount.Substring(5)            # the install suffix <t> (stsit<t>)
$db = 'sqldb-sit'
$ia = Get-SitInstallAuth -Profile $inst -Reason $Reason -ResolveObjectId   # INTERNAL-VIA-SUPPORT: the internal install's deploy identity is its Support app too
$deployAppId = $ia.AppId; $auth = $ia.Auth
# read only, before any write: Azure SQL (and the rest) is offered in the install's region
# the SQL region (Invardia 2026-12-04): a customer profile's sqlLocation (default its location); the internal install, as before, its facts' location
$sqlLoc = if ($inst.Kind -eq 'internal') { "$($base.location)" } else { $inst.SqlLocation }

$tags = @{ product = 'scheduleit'; installId = $base.installId }
# the recorded server wins, then the one already in the resource group; a list that fails stops the run (Invardia 2026-12-03)
. (Join-Path $PSScriptRoot 'Get-SitSqlServerName.ps1')
. (Join-Path $PSScriptRoot 'Get-SitSqlAuditSetting.ps1')   # the auditing setting (SECURITY-BASELINE-1)
$inRg = @((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.Sql/servers?api-version=2023-08-01-preview" -Auth $auth).value | ForEach-Object { "$($_.name)" } | Where-Object { $_ })
# before any write of a NEW customer SQL server (install review M3): Azure SQL in its region; the internal install and an
# existing server skip it
if ($inst.Kind -ne 'internal' -and -not @($inRg | Where-Object { $_ -match '^sql-sit' }).Count) { Test-SitRegionPreflight -Auth $auth -SubscriptionId $base.subscriptionId -Location $base.location -SqlLocation $sqlLoc }
$server = Get-SitSqlServerName -Suffix $t -Recorded "$($base.PSObject.Properties['sqlServer'] ? $base.sqlServer : '')" -Existing $inRg
function Put([string]$Id, [string]$Api, $Body) { $r = Invoke-SitRest -Method PUT -Uri "$arm$Id`?api-version=$Api" -Body $Body -Auth $auth; Write-SitLog "PUT $($Id.Split('/')[-1])" OK; $r }
function Wait-Ok([string]$Id, [string]$Api) {
    for ($i = 0; $i -lt 90; $i++) {
        $r = try { Invoke-SitRest -Uri "$arm$Id`?api-version=$Api" -Auth $auth -MaxRetries 1 } catch { if ("$_" -match 'HTTP 404') { Start-Sleep 10; continue } else { throw } }   # created asynchronously
        $s = "$($r.properties.state)$($r.properties.status)$($r.properties.provisioningState)"; if ($s -match 'Ready|Online|Succeeded') { return $r }; Start-Sleep 10 }
    throw "$Id not ready"
}

# ---- server + database ----------------------------------------------------------------------------------------
# every install (SECAUDIT-1a 4a; the internal install too since 1.2.36, INTERNAL-VIA-SUPPORT, Invardia ruling 2026-12-08:
# "SQL: an admin group as at customers (grp-sit-sql-admins with the Support app as member) - one way"): the install
# tenant's own admin group is the standing Entra admin, never a person or the Support app. The Support app is a member ONLY
# for this run (recorded, closed at the end by deploy\Close-SitInstallGrants.ps1 and read back); a browser install's admin
# stays a member (the customer's own break-glass). No internal special case.
$adminGroup = $null; $supportApp = $null; $supportLevel = $null
if (-not $AdminAppId) {
    $keptGroup = if ($SqlAdminGroupId) { $SqlAdminGroupId } elseif ($base.PSObject.Properties['sqlAdminGroupId'] -and $base.sqlAdminGroupId) { "$($base.sqlAdminGroupId)" } else { '' }
    $adminGroup = Resolve-SitSqlAdminGroup -Auth $auth -GroupId $keptGroup
    $AdminAppId = $adminGroup.Id; $AdminName = $adminGroup.DisplayName; $AdminType = 'Group'
    Write-SitLog "Entra admin = the group $($adminGroup.DisplayName) ($($adminGroup.Id))$(if ($adminGroup.Created) { ', created now' })" OK
    if ($ia.ObjectId -notmatch '^[0-9a-fA-F-]{36}$') { throw 'the identity that runs this install has no object id - it cannot be put in the SQL admin group' }
    if ($ia.Kind -eq 'browser') {
        if (Add-SitGroupMember -Auth $auth -GroupId $adminGroup.Id -MemberId $ia.ObjectId) { Write-SitLog "$($ia.UserName) added to $($adminGroup.DisplayName) (a standing member: the customer's own SQL admin)" OK }
    } else {
        $supportApp = @{ appId = $deployAppId; objectId = $ia.ObjectId }
        # recorded BEFORE the membership is added (and even when it was a member already): the Support app is NEVER a
        # standing member (SECAUDIT-1a 4a, last step), and a run that stops anywhere still closes it
        Add-SitOpenGrantRecord -Profile $inst -Entry "group:$($adminGroup.Id):$($ia.ObjectId)|the Invardia Support app's membership of $($adminGroup.DisplayName) (SQL admin for this install run)"
        $added = Add-SitGroupMember -Auth $auth -GroupId $adminGroup.Id -MemberId $ia.ObjectId
        Write-SitLog "the Invardia Support app is a member of $($adminGroup.DisplayName) for this run only$(if (-not $added) { ' (it was a member already)' }) - removed at the end (deploy\Close-SitInstallGrants.ps1)" WARN
    }
    $base | Add-Member -NotePropertyName sqlAdminGroupId -NotePropertyValue $adminGroup.Id -Force
}
$srvId = "$rgId/providers/Microsoft.Sql/servers/$server"
# a server name taken elsewhere in Azure is said in plain words with the way out (GLOBAL-NAME-TOKEN-1 point 3)
try {
Put $srvId '2023-08-01-preview' @{ location = $sqlLoc; tags = $tags; properties = @{
    minimalTlsVersion = '1.2'; publicNetworkAccess = 'Enabled'; restrictOutboundNetworkAccess = 'Disabled'
    administrators = @{ administratorType = 'ActiveDirectory'; principalType = $AdminType; login = $AdminName; sid = $AdminAppId; tenantId = $base.tenantId; azureADOnlyAuthentication = $true }
} } | Out-Null
} catch { $m = Get-SitNameTakenMessage -Kind 'SQL server' -Name $server -ErrorText "$_"; if ($m) { throw $m }; throw }
Wait-Ok $srvId '2023-08-01-preview' | Out-Null
Put "$srvId/azureADOnlyAuthentications/Default" '2023-08-01-preview' @{ properties = @{ azureADOnlyAuthentication = $true } } | Out-Null
# Azure-originated traffic only (Container Apps consumption + Azure VM servers); no standing client IP rules
Put "$srvId/firewallRules/AllowAllWindowsAzureIps" '2023-08-01-preview' @{ properties = @{ startIpAddress = '0.0.0.0'; endIpAddress = '0.0.0.0' } } | Out-Null
$dbId = "$srvId/databases/$db"
Put $dbId '2023-08-01-preview' @{ location = $sqlLoc; tags = $tags; sku = @{ name = 'S0'; tier = 'Standard' }; properties = @{ maxSizeBytes = 268435456000; requestedBackupStorageRedundancy = 'Local'; zoneRedundant = $false } } | Out-Null
Wait-Ok $dbId '2023-08-01-preview' | Out-Null
# P7: auditing to the install's Log Analytics workspace - the ONE target, the resource-specific table SQLSecurityAuditEvents
# (Dedicated), kept 90 days (owner 2026-12-05, below); the auditing setting itself (groups + filter, SECURITY-BASELINE-1)
# is set after the database access below, which names the hosts
$lawId = "$rgId/providers/Microsoft.OperationalInsights/workspaces/log-sit"
Put "$srvId/databases/master/providers/Microsoft.Insights/diagnosticSettings/sit-sql-audit" '2021-05-01-preview' @{ properties = @{ workspaceId = $lawId; logAnalyticsDestinationType = 'Dedicated'; logs = @(@{ category = 'SQLSecurityAuditEvents'; enabled = $true }) } } | Out-Null

# ---- schema + access (T-SQL as the admin) ------------------------------------------------------------------------
$env:SIT_SQL = "$server.database.windows.net/$db"; $env:SIT_SQL_CONNECTION = $null
# a customer admin's browser install connects from their own computer, which Azure SQL does not let in (only Azure
# traffic): a temporary rule for that ONE address, named sit-installer-<time>, removed at the end (install review H3)
$fwRule = $null
try {
# a new admin group or membership needs a few minutes before Azure SQL accepts the sign-in: waited for (a customer install)
# (the seconds waited go to the deploy report; Invardia 2026-12-04)
$loginWait = @{ seconds = 0 }
# 1.2.28 (a customer install, 2026-12-05): the sign-in alone is not enough - the server may let the new member in before it
# sees the membership, without admin rights ("CREATE TABLE permission denied"): the probe also checks the admin right
$probe = if ($adminGroup) { { $loginWait.seconds += Invoke-SitSqlLoginWait -Refresh $(if ($auth['RefreshSql']) { $auth['RefreshSql'] } else { {} }) -Probe { Assert-SitSqlAdminNow -Auth $auth } } } else { { Invoke-SitSql -Query 'SELECT 1 AS one' -Auth $auth | Out-Null } }
if ($ia.Kind -eq 'browser') { $fwRule = Open-SitInstallerSqlFirewall -Auth $auth -ServerId $srvId -Probe $probe }
elseif ($adminGroup) { & $probe }
function Invoke-Batches([string]$Text) { foreach ($b in ($Text -split '(?m)^\s*GO\s*$')) { if ($b.Trim()) { Invoke-SitSql -NonQuery -Query $b -Auth $auth | Out-Null } } }
Invoke-Batches (Get-Content (Join-Path $PSScriptRoot 'sql\001-schema.sql') -Raw)
Write-SitLog 'schema applied (001)' OK
# SQL-STATS (framework §12.27 point 1; SQL-STATS-1238, lane l38e): a page read never waits on a statistics rebuild -
# AUTO_UPDATE_STATISTICS_ASYNC ON, set here by the admin on every install and redeploy (an ALTER DATABASE: never in
# 001-schema.sql, which the updater applies without a database-level right), outside any transaction, and read back.
# A deploy NEVER stops for it (1.2.38 release review, as SI does): a lock not given in 10 s, any error or a read-back that is
# not ON is ONE WARN line and the deploy goes on - the next installer / deploy run tries again (a page may then wait on a
# statistics rebuild, never a wrong answer).
$sa = $null; $saErr = ''
try { $sa = @(Invoke-SitSql -Auth $auth -Retries 1 -Query (Get-SitStatsAsyncStatement))[0] } catch { $saErr = "$($_.Exception.Message)" }
if ($saErr) { Write-SitLog "AUTO_UPDATE_STATISTICS_ASYNC could not be set now ($saErr) - the deploy goes on; the next installer / deploy run tries again (framework SQL-STATS)" WARN }
elseif ("$($sa.statsAsync)" -ne '1') { Write-SitLog 'AUTO_UPDATE_STATISTICS_ASYNC did not read back ON - the deploy goes on; the next installer / deploy run tries again (framework SQL-STATS)' WARN }
else { Write-SitLog 'AUTO_UPDATE_STATISTICS_ASYNC ON (read back)' OK }
if (-not $SkipAccess) {
    # role -> grants: ONE source, deploy/sql/grants.json (also applied by the updater on every release through the
    # signed sit.usp_ApplyGrant). Identities from sit-identity-rights.json.
    $gj = Get-Content (Join-Path $PSScriptRoot 'sql\grants.json') -Raw | ConvertFrom-Json
    $grants = @{}
    foreach ($r in $gj.objects.PSObject.Properties) { $grants[$r.Name] = @($r.Value) }
    # a role with database-level grants only (sit_support_read) has no object list: @($null) would add an empty GRANT
# ("GRANT  TO [role]", a customer install stopped on it 2026-12-05) - only non-empty grants are kept
    foreach ($r in $gj.database.PSObject.Properties) { $grants[$r.Name] = @(@($grants[$r.Name]) + @($r.Value) | Where-Object { "$_".Trim() }) }
    # sit_job = every other id-sit-* identity; imagepatch is in its own role sit_imagepatch: INSERT on sit.security_releases
    # only (owner decision c0921405, 2026-11-29)
    $members = @{
        # the vendor's own server; a customer install has no fixed server (each one is added at enrollment)
        sit_host   = @(if (($rights.roles | Where-Object role -eq 'host').appId) { @{ name = "$((Get-SitInternalValues).HostSqlUser)"; appId = ($rights.roles | Where-Object role -eq 'host').appId } })
        sit_web     = @(@{ name = 'id-sit-web'; appId = $base.identities.'id-sit-web'.clientId })
        sit_watcher = @(@{ name = 'id-sit-watcher'; appId = $base.identities.'id-sit-watcher'.clientId })
        sit_updater = @(@{ name = 'id-sit-updater'; appId = $base.identities.'id-sit-updater'.clientId })
        sit_commands = @(@{ name = 'id-sit-commands'; appId = $base.identities.'id-sit-commands'.clientId })   # owner/Invardia 2026-11-24, option B'
        # owner decision c0921405 2026-11-29; the internal install only - a customer has no image patch job (security review M2)
        sit_imagepatch = @(if ($inst.Kind -eq 'internal') { @{ name = 'id-sit-imagepatch'; appId = $base.identities.'id-sit-imagepatch'.clientId } })
        sit_pkgrun  = @($rights.roles | Where-Object { $_.role -like 'pkg-*' } | ForEach-Object { @{ name = $_.identity; appId = $base.identities.($_.identity).clientId } })   # script packages in a container (part 3)
        # the Invardia Support app's STANDING access is read only (SECAUDIT-1a 1 / 4a): a customer install through the app
        sit_support_read = @(if ($supportApp) { @{ name = 'Invardia Support'; appId = $supportApp.appId } })
        sit_job     = @($rights.roles | Where-Object { $_.identity -like 'id-sit-*' -and $_.role -notin 'web', 'watcher', 'updater', 'commands', 'image-patch', 'pkgsync', 'support', 'support-read' -and $_.role -notlike 'pkg-*' } | ForEach-Object { @{ name = $_.identity; appId = $base.identities.($_.identity).clientId } })
    }
    $sb = [Text.StringBuilder]::new()
    # the support roles exist in a customer database only (the internal install has no support grant job; its deploy signs in as its Support app, 1.2.36)
    # (support ACCESS, not the SQL admin: the admin path above is one for every install)
    $supportRoles = 'sit_support_read', 'sit_support'; $supportAccess = $inst.Kind -ne 'internal'
    foreach ($role in @($grants.Keys | Where-Object { $supportAccess -or $_ -notin $supportRoles })) {
        [void]$sb.AppendLine("IF DATABASE_PRINCIPAL_ID('$role') IS NULL CREATE ROLE [$role];")
        foreach ($g in @($grants[$role] | Where-Object { "$_".Trim() })) { [void]$sb.AppendLine("GRANT $g TO [$role];") }
        foreach ($m in $members[$role]) {
            if ($m.appId -notmatch '^[0-9a-f-]{36}$') { throw "no app id for $($m.name) (sit-identity-rights.json / $($inst.FactsLabel))" }
            [void]$sb.AppendLine("IF DATABASE_PRINCIPAL_ID('$($m.name)') IS NULL CREATE USER [$($m.name)] WITH SID = $('0x' + [Convert]::ToHexString(([guid]$m.appId).ToByteArray())), TYPE = E;")
            [void]$sb.AppendLine("IF IS_ROLEMEMBER('$role', '$($m.name)') = 0 ALTER ROLE [$role] ADD MEMBER [$($m.name)];")
        }
    }
    Invoke-SitSql -NonQuery -Query $sb.ToString() -Auth $auth | Out-Null
    Invoke-Batches (Get-Content (Join-Path $PSScriptRoot 'sql\002-host-enrollment.sql') -Raw)   # needs the roles above; re-signs after any change
    Invoke-Batches (Get-Content (Join-Path $PSScriptRoot 'sql\003-updater-ddl.sql') -Raw)     # the updater's DDL + signed grant procedure
    # the support grant path (SECAUDIT-1a 4b/4c): consent, markers, the signed open / close / sweep - customer installs only
    if ($inst.Kind -ne 'internal') {
        Invoke-Batches (Get-Content (Join-Path $PSScriptRoot 'sql\004-support.sql') -Raw)
        # the support grant job's user (id-sit-support, role sit_support: EXECUTE on the signed open / close only)
        $sup = $base.identities.PSObject.Properties['id-sit-support']
        if (-not $sup -or "$($sup.Value.clientId)" -notmatch '^[0-9a-f-]{36}$') { throw "no app id for id-sit-support ($($inst.FactsLabel)) - run deploy\Deploy-ScheduleITBase.ps1 first" }
        $supSid = '0x' + [Convert]::ToHexString(([guid]"$($sup.Value.clientId)").ToByteArray())
        Invoke-SitSql -NonQuery -Auth $auth -Query "IF DATABASE_PRINCIPAL_ID('id-sit-support') IS NULL CREATE USER [id-sit-support] WITH SID = $supSid, TYPE = E; IF IS_ROLEMEMBER('sit_support', 'id-sit-support') = 0 ALTER ROLE [sit_support] ADD MEMBER [id-sit-support];" | Out-Null
        # the start value (SUPPORT-ACCESS-1 point 4): an install made through the Support app starts at troubleshoot, one
        # made without it at none; from then on the updater applies the level the customer sets in the Invardia portal
        if (-not @(Invoke-SitSql -Auth $auth -Query 'SELECT level FROM sitsupport.support_consent WHERE id = 1').Count) {
            $lvl = if ($supportApp) { 'troubleshoot' } else { 'none' }
            Invoke-SitSql -NonQuery -Auth $auth -Query 'INSERT sitsupport.support_consent (id, level, app_id, updated_utc, source) VALUES (1, @level, @app, SYSUTCDATETIME(), N''install'')' -Parameters @{ level = $lvl; app = $(if ($supportApp) { "$($supportApp.appId)" } else { $null }) } | Out-Null
            Write-SitLog "support access starts at '$lvl' (SUPPORT-ACCESS-1: the customer sets it in the Invardia portal; the updater applies it)" OK
        }
        $supportLevel = "$(@(Invoke-SitSql -Auth $auth -Query 'SELECT level FROM sitsupport.support_consent WHERE id = 1')[0].level)"
    }
    # the heartbeat's statistics read (owner decision d7f82991, 2026-12-08): sitstats.usp_DatabaseStats, EXECUTE AS OWNER
    # (dbo), read-only, EXECUTE for sit_watcher only - in its OWN dbo-owned schema sitstats, created with its denies and its
    # grant in one transaction (1.2.33 release review round 1, M1). The admin's step - no ScheduleIT role can create, alter
    # or drop anything in sitstats - so every install (internal and customer) gets it here, at its install or its next
    # redeploy; after 004, so the support roles are denied on it too. Read back: the SHA-256 of its definition against the
    # shipped text, owner, the one grant, the denies, no other object in sitstats, the old sit.usp_DatabaseStats gone.
    $dsText = Get-Content (Join-Path $PSScriptRoot 'sql\005-database-stats.sql') -Raw
    $dsWant = Get-SitDatabaseStatsDefinition -SqlText $dsText
    Invoke-Batches $dsText
    $dsq = @"
SELECT OBJECT_DEFINITION(OBJECT_ID(N'sitstats.usp_DatabaseStats')) AS def,
       USER_NAME(OBJECTPROPERTY(OBJECT_ID(N'sitstats.usp_DatabaseStats'), 'OwnerId')) AS owner,
       USER_NAME((SELECT principal_id FROM sys.schemas WHERE name = N'sitstats')) AS schemaOwner,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND major_id = OBJECT_ID(N'sitstats.usp_DatabaseStats') AND state IN ('G', 'W') AND permission_name = N'EXECUTE' AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'sit_watcher')) AS watcherExec,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND major_id = OBJECT_ID(N'sitstats.usp_DatabaseStats') AND state IN ('G', 'W') AND NOT (permission_name = N'EXECUTE' AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'sit_watcher'))) AS otherGrants,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 3 AND major_id = SCHEMA_ID(N'sitstats') AND state IN ('G', 'W')) AS schemaGrants,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 3 AND major_id = SCHEMA_ID(N'sitstats') AND state = 'D' AND permission_name IN (N'ALTER', N'TAKE OWNERSHIP') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'sit_updater')) AS updaterDenied,
       (SELECT COUNT(*) FROM sys.objects WHERE schema_id = SCHEMA_ID(N'sitstats') AND object_id NOT IN (ISNULL(OBJECT_ID(N'sitstats.usp_DatabaseStats'), 0), ISNULL(OBJECT_ID(N'sitstats.usp_RefreshStatistics'), 0))) AS otherObjects,
       CASE WHEN OBJECT_ID(N'sit.usp_DatabaseStats') IS NULL THEN 0 ELSE 1 END AS oldThere
"@
    $ds = @(Invoke-SitSql -Auth $auth -Query $dsq)[0]
    $dsSha = Get-SitSqlModuleHash "$($ds.def)"   # the live definition's hash, as Get-SitDatabaseStatsDefinition hashes the shipped text
    if (-not "$($ds.def)" -or $dsSha -ne $dsWant.Sha256 -or "$($ds.owner)" -ne 'dbo' -or "$($ds.schemaOwner)" -ne 'dbo' -or "$($ds.watcherExec)" -ne '1' -or "$($ds.otherGrants)" -ne '0' -or "$($ds.schemaGrants)" -ne '0' -or "$($ds.updaterDenied)" -ne '2' -or "$($ds.otherObjects)" -ne '0' -or "$($ds.oldThere)" -ne '0') {
        throw "sitstats.usp_DatabaseStats did not read back as set (owner decision d7f82991): definition $(if (-not "$($ds.def)") { 'MISSING' } elseif ($dsSha -eq $dsWant.Sha256) { 'as shipped' } else { "NOT as shipped (SHA-256 $dsSha, shipped $($dsWant.Sha256))" }) owner=$($ds.owner) schema owner=$($ds.schemaOwner) watcher EXECUTE=$($ds.watcherExec) other grants=$($ds.otherGrants) schema grants=$($ds.schemaGrants) updater ALTER/TAKE OWNERSHIP denied=$($ds.updaterDenied) other objects=$($ds.otherObjects) old sit.usp_DatabaseStats=$($ds.oldThere)"
    }
    Write-SitLog 'sitstats.usp_DatabaseStats: definition as shipped (SHA-256), owner dbo in its own dbo-owned schema, EXECUTE for sit_watcher only, ALTER / TAKE OWNERSHIP on the schema denied to the updater, nothing else in sitstats (read back)' OK
    # the stale-only statistics refresh (owner decision 7469e135, 2026-12-09: "Approve the procedure (recommended)";
    # SQL-STATS-1238, lane l39e): sitstats.usp_RefreshStatistics, EXECUTE AS OWNER (dbo), by the SAME route as
    # usp_DatabaseStats - created with its denies and its TWO grants (EXECUTE for sit_updater and sit_commands, nothing
    # else) in one transaction, after 005. Read back: the SHA-256 of its definition against the shipped text, owner dbo,
    # exactly the two grants, ALTER / TAKE OWNERSHIP on it denied to both callers, no CONTROL deny on the schema that would
    # take their EXECUTE, no object in sitstats but the two procedures.
    $rsText = Get-Content (Join-Path $PSScriptRoot 'sql\006-refresh-statistics.sql') -Raw
    $rsWant = Get-SitDatabaseStatsDefinition -SqlText $rsText -Name usp_RefreshStatistics
    Invoke-Batches $rsText
    $rsq = @"
SELECT OBJECT_DEFINITION(OBJECT_ID(N'sitstats.usp_RefreshStatistics')) AS def,
       USER_NAME(OBJECTPROPERTY(OBJECT_ID(N'sitstats.usp_RefreshStatistics'), 'OwnerId')) AS owner,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND major_id = OBJECT_ID(N'sitstats.usp_RefreshStatistics') AND state IN ('G', 'W') AND permission_name = N'EXECUTE' AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'sit_updater')) AS updaterExec,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND major_id = OBJECT_ID(N'sitstats.usp_RefreshStatistics') AND state IN ('G', 'W') AND permission_name = N'EXECUTE' AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'sit_commands')) AS commandsExec,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND major_id = OBJECT_ID(N'sitstats.usp_RefreshStatistics') AND state IN ('G', 'W') AND NOT (permission_name = N'EXECUTE' AND grantee_principal_id IN (DATABASE_PRINCIPAL_ID(N'sit_updater'), DATABASE_PRINCIPAL_ID(N'sit_commands')))) AS otherGrants,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND major_id = OBJECT_ID(N'sitstats.usp_RefreshStatistics') AND state = 'D' AND permission_name IN (N'ALTER', N'TAKE OWNERSHIP') AND grantee_principal_id IN (DATABASE_PRINCIPAL_ID(N'sit_updater'), DATABASE_PRINCIPAL_ID(N'sit_commands'))) AS callersDenied,
       (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 3 AND major_id = SCHEMA_ID(N'sitstats') AND state = 'D' AND permission_name = N'CONTROL' AND grantee_principal_id IN (DATABASE_PRINCIPAL_ID(N'sit_watcher'), DATABASE_PRINCIPAL_ID(N'sit_updater'), DATABASE_PRINCIPAL_ID(N'sit_commands'))) AS callersControlDenied,
       (SELECT COUNT(*) FROM sys.objects WHERE schema_id = SCHEMA_ID(N'sitstats') AND object_id NOT IN (ISNULL(OBJECT_ID(N'sitstats.usp_DatabaseStats'), 0), ISNULL(OBJECT_ID(N'sitstats.usp_RefreshStatistics'), 0))) AS otherObjects
"@
    $rs = @(Invoke-SitSql -Auth $auth -Query $rsq)[0]
    $rsSha = Get-SitSqlModuleHash "$($rs.def)"
    if (-not "$($rs.def)" -or $rsSha -ne $rsWant.Sha256 -or "$($rs.owner)" -ne 'dbo' -or "$($rs.updaterExec)" -ne '1' -or "$($rs.commandsExec)" -ne '1' -or "$($rs.otherGrants)" -ne '0' -or "$($rs.callersDenied)" -ne '4' -or "$($rs.callersControlDenied)" -ne '0' -or "$($rs.otherObjects)" -ne '0') {
        throw "sitstats.usp_RefreshStatistics did not read back as set (owner decision 7469e135): definition $(if (-not "$($rs.def)") { 'MISSING' } elseif ($rsSha -eq $rsWant.Sha256) { 'as shipped' } else { "NOT as shipped (SHA-256 $rsSha, shipped $($rsWant.Sha256))" }) owner=$($rs.owner) updater EXECUTE=$($rs.updaterExec) commands EXECUTE=$($rs.commandsExec) other grants=$($rs.otherGrants) callers ALTER/TAKE OWNERSHIP denied=$($rs.callersDenied) callers CONTROL denied on the schema=$($rs.callersControlDenied) other objects=$($rs.otherObjects)"
    }
    Write-SitLog 'sitstats.usp_RefreshStatistics: definition as shipped (SHA-256), owner dbo, EXECUTE for sit_updater and sit_commands only, ALTER / TAKE OWNERSHIP on it denied to both, nothing else in sitstats (read back; owner decision 7469e135)' OK
    # ---- the support-query read path (framework PRIVATE-SUPPORT-READ-1 v2, lane l44a) - ONLY while the install setting
    # supportQuery is on (its role support-read is then in $rights; default off: nothing here runs, nothing is granted; NEW
    # rights, owner decision 15f4b90b). In this order, as the admin: (1) the SHARED helper's journal script VERBATIM
    # (Get-SupportQueryJournalSql: the schema sitsupportread owned by schema sit's owner, the append-only ledger tables
    # sit.SupportQueryNonce / sit.SupportQueryAudit, usp_SupportQueryJournal EXECUTE AS OWNER, the customer's audit view - only
    # the schema names and the reader's name are ours); (2) deploy\sql\007-support-query.sql (our views + the install record);
    # (3) the read identity's user and EXACTLY its rights; (4) the install's own values for the job; (5) the read-backs:
    # the helper's ownership / shape / dependency check and the reader's exact rights - a difference stops the deploy.
    if (@($rights.roles | Where-Object role -eq 'support-read').Count) {
        . (Join-Path $repo 'src\ScheduleIT.Common\vendor\support-query\SupportQuery.ps1')
        . (Join-Path $PSScriptRoot 'SitSupportQuery.ps1')
        $sqr = $base.identities.PSObject.Properties['id-sit-support-read']
        if (-not $sqr -or "$($sqr.Value.clientId)" -notmatch '^[0-9a-fA-F-]{36}$') { throw "no app id for id-sit-support-read ($($inst.FactsLabel)) - run deploy\Deploy-ScheduleITBase.ps1 -SupportQuery on first" }
        $sqSupportSchema = $inst.Kind -ne 'internal'
        Invoke-Batches (Get-SupportQueryJournalSql -Product $script:SitSupportQueryProduct -BaseSchema $script:SitSupportQueryBaseSchema -ReaderPrincipal $script:SitSupportQueryReader)
        Invoke-Batches (Get-Content (Join-Path $PSScriptRoot 'sql\007-support-query.sql') -Raw)
        Invoke-SitSql -NonQuery -Auth $auth -Query (Get-SitSupportQueryReaderSql -ClientId "$($sqr.Value.clientId)" -WithSupportSchema $sqSupportSchema) | Out-Null
        # Invardia's environment id: the updater's cache of Invardia's answer (releases/environment.json); not read yet = '' and
        # the job refuses 'scope' until the next installer run after the updater has read it
        $sqEnv = try { "$(((Get-SitBlob -Account $base.storageAccount -Container releases -Name 'environment.json' -Auth $auth).Content | ConvertFrom-Json).environmentId)" } catch { '' }
        if (-not $sqEnv) { Write-SitLog "support-query: Invardia's environment id is not read yet (releases/environment.json) - the job refuses every request ('scope') until the next installer run" WARN }
        Invoke-SitSql -NonQuery -Auth $auth -Query (Get-SitSupportQueryInstallSql) -Parameters (Get-SitSupportQueryInstallRow -InstallId "$($base.installId)" -EnvironmentId $sqEnv -ReaderClientId "$($sqr.Value.clientId)" -Audience "$($inst.SupportAppId)") | Out-Null
        $sqq = Get-SupportQueryOwnershipSql
        $sqp = @{ ReadSchema = $script:SitSupportQueryReadSchema; BaseSchema = $script:SitSupportQueryBaseSchema }
        $sqOwn = Test-SupportQueryOwnership -Product $script:SitSupportQueryProduct -ReaderPrincipal $script:SitSupportQueryReader `
            -Rows @(Invoke-SitSql -Auth $auth -Query $sqq.Objects -Parameters $sqp) -TableRows @(Invoke-SitSql -Auth $auth -Query $sqq.Tables -Parameters @{ BaseSchema = $script:SitSupportQueryBaseSchema }) `
            -DependencyRows @(Invoke-SitSql -Auth $auth -Query $sqq.Dependencies -Parameters @{ ReadSchema = $script:SitSupportQueryReadSchema })
        if (-not $sqOwn.Ok) { throw "support-query: the read schema did not read back as the shared helper ships it (PRIVATE-SUPPORT-READ-1 point 3 a / b): $($sqOwn.Errors -join '; ')" }
        $sqRights = Test-SitSupportQueryReaderRights -Rows @(Invoke-SitSql -Auth $auth -Query (Get-SitSupportQueryReaderReadSql)) -WithSupportSchema $sqSupportSchema
        if (-not $sqRights.Ok) { throw "support-query: $script:SitSupportQueryReader does not hold exactly its listed rights: $($sqRights.Errors -join '; ')" }
        Write-SitLog "support-query: sitsupportread (views + the helper's journal, owned by schema sit's owner, ledger tables as shipped, no synonym / function) and $script:SitSupportQueryReader's exact rights (SELECT on sitsupportread, EXECUTE on the journal$(if ($sqSupportSchema) { ' and sitsupport.usp_SupportLevel' }), VIEW DEFINITION, DENY on the base schemas) read back" OK
    } else {
        # supportQuery off (the default, or back from on: 1.2.44 review A-M1, lane l45a): the read identity's database user is
        # dropped when it exists - and with it every grant and deny it held - and read back as gone. The views, the journal and
        # its append-only ledger tables stay (the customer's audit of past reads; nobody else can read sitsupportread).
        . (Join-Path $PSScriptRoot 'SitSupportQuery.ps1')
        Invoke-SitSql -NonQuery -Auth $auth -Query (Get-SitSupportQueryReaderDropSql) | Out-Null
        $sqGone = @(Invoke-SitSql -Auth $auth -Query (Get-SitSupportQueryReaderGoneSql))[0]
        if ("$($sqGone.users)" -ne '0') { throw "support-query off: the database user $script:SitSupportQueryReader did not read back as dropped - run the install again" }
        Write-SitLog "support-query off: no database user $script:SitSupportQueryReader (dropped if it was there, read back)" OK
    }
    # read back: every member is in its role and in nothing broad
    $rb = Invoke-SitSql -Auth $auth -Query "SELECT r.name AS role, m.name AS member FROM sys.database_role_members x JOIN sys.database_principals r ON r.principal_id = x.role_principal_id JOIN sys.database_principals m ON m.principal_id = x.member_principal_id WHERE m.type = 'E'"
    foreach ($row in $rb) { if ($row.role -notlike 'sit_*') { throw "$($row.member) is in '$($row.role)' - only sit_* roles are allowed (P3)" } }
    Write-SitLog "access: $(@($rb).Count) contained user(s) in sit_* roles: $((@($rb) | ForEach-Object { "$($_.member)->$($_.role)" }) -join ', ')" OK
    # the Support app's read-only user exists BEFORE its install-time admin is taken away at the end of the run (4a order)
    # (an install with support access; the internal install has no support roles, so no read-only user)
    if ($supportApp -and $supportAccess -and -not @($rb | Where-Object { $_.member -eq 'Invardia Support' -and $_.role -eq 'sit_support_read' }).Count) { throw 'the Invardia Support app''s read-only database user did not read back - its install-time admin is not removed without it (SECAUDIT-1a 4a)' }
}
# the host agents for the audit filter (SECURITY-BASELINE-1): every server identity in sit_host, the enrolled ones included
$auditHosts = @(Invoke-SitSql -Auth $auth -Query "SELECT m.name AS name, LOWER(CONVERT(nvarchar(36), CAST(m.sid AS uniqueidentifier))) AS appId FROM sys.database_role_members x JOIN sys.database_principals r ON r.principal_id = x.role_principal_id JOIN sys.database_principals m ON m.principal_id = x.member_principal_id WHERE r.name = 'sit_host' AND m.type = 'E'")
} finally { if ($fwRule) { Close-SitInstallerSqlFirewall -Auth $auth -ServerId $srvId -Name $fwRule } }

# ---- auditing (framework SECURITY-BASELINE-1 §12.23 P8, owner 2026-12-04; the principal-AND-action form proven by SI
# 2026-12-05) ------------------------------------------------------------------------------------------------------------
# ONE converge, the same function the cloud updater runs on every update (src/ScheduleIT/ScheduleIT.SqlAudit.ps1):
# extendedAuditingSettings (the only place the predicate exists; it also updates auditingSettings) with the 10 groups and
# the predicate (... <> ...) OR (action_id <> BCM AND action_id <> RCM): only the batch / RPC-completed traffic of the
# high-volume service identities is left out - the host agents (every sit_host member), id-sit-web, id-sit-watcher and
# the package runners id-sit-pkg-*. Every sign-in, rights change (APRL / DPRL), permission, principal and schema event of
# theirs stays audited, so the watcher's support sweep (sitsupport.usp_SupportClose: ALTER ROLE ... DROP MEMBER) is still
# recorded. People, the updater, dbinit (this run), the commands job, the user cloud jobs and the Invardia Support app stay
# fully audited: a host app id that is one of them is refused and stays audited. Resolved from THIS install's identities
# at every deploy; every field the PUT does not set is carried back; read back (a difference stops the deploy).
$auditIdentities = [ordered]@{}
foreach ($p in @($base.identities.PSObject.Properties)) { if ("$($p.Value.clientId)" -match '^[0-9a-fA-F-]{36}$') { $auditIdentities[$p.Name] = "$($p.Value.clientId)" } }
$auditLeft = Get-SitSqlAuditLeftOut -Identities $auditIdentities -Hosts $auditHosts -TenantId "$($base.tenantId)" `
    -KeepAudited @(Get-SitKeepAuditedIds -DeployAppId "$deployAppId" -AdminSid $(if ($AdminType -eq 'Application') { "$AdminAppId" } else { '' }) -SupportAppId $(if ($supportApp) { "$($supportApp.appId)" } else { "$($inst.SupportAppId)" }))
foreach ($r in $auditLeft.Refused) { Write-SitLog "SQL audit: host $r - it stays fully audited" WARN }
$audit = Invoke-SitSqlAuditConverge -ServerId $srvId -Principals $auditLeft.Principals -Names $auditLeft.Names -Auth $auth -WorkspaceId $lawId
foreach ($l in $audit.Lines) { Write-SitLog $l $(switch ($audit.Action) { { $_ -in 'applied', 'keep' } { 'OK' } 'customer-target' { 'WARN' } default { 'ERROR' } }) }
if ($audit.Action -notin 'applied', 'keep', 'customer-target') { throw "SQL auditing on $server is not as set (SECURITY-BASELINE-1): $($audit.Action) - $($audit.Lines -join ' ')" }
# what was found is handed to the updater (Deploy-SitCloudJobs: SIT_SQL_AUDIT_CUSTOMER_TARGET): it cannot read master's
# diagnostic settings itself, and writes nothing while a customer's own target is there
$base | Add-Member -NotePropertyName sqlAuditCustomerTarget -NotePropertyValue $(if ($audit.Action -eq 'customer-target') { "$($audit.CustomerTarget)" } else { '' }) -Force
# 90 days for the audit table (owner 2026-12-05: "90 days for every product"): raised, never lowered, read back. The table
# appears with the first audit events, so a brand-new workspace may not have it yet: said, and set by the next deploy.
$auditRet = Set-SitSqlAuditRetention -WorkspaceId $lawId -Auth $auth
Write-SitLog "SQL audit retention: $($auditRet.Line)" $(if ($auditRet.Ok) { 'OK' } else { 'WARN' })
# the updater keeps this audit on every update (owner 2026-12-05 "Approve (Recommended)"): its '<sql>' rights in the rights
# file (the custom role ScheduleIT SQL Audit Writer, Invardia ruling 2026-12-05) on THIS server alone, granted here because a
# first install creates the server after the base deploy (Deploy-ScheduleITBase grants the same assignment name on every
# later run). The custom role is created / updated in the resource group first and read back. Read back.
$upd = $base.identities.PSObject.Properties['id-sit-updater']
if ($upd -and "$($upd.Value.principalId)" -match '^[0-9a-fA-F-]{36}$') {
    foreach ($rn in @(Get-SitSqlScopedRights -Rights $rights -Role 'updater')) {
        $rd = if (Test-SitSqlAuditWriterRowName $rn) {
            # the install's own custom role, named with its global token <t> (unique per tenant)
            @([pscustomobject]@{ id = "/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions/$(((Set-SitSqlAuditWriterRole -ResourceGroupId $rgId -Token $t -Auth $auth) -split '/')[-1])" })
        } else {
            $rdq = [uri]::EscapeDataString("roleName eq '$rn'")
            @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$rdq" -Auth $auth).value)
        }
        if ($rd.Count -ne 1) { throw "role '$rn' not found" }
        $an = Get-SitRoleAssignmentName -Scope $srvId -PrincipalId $upd.Value.principalId -Role $rn
        try { Invoke-SitRest -Method PUT -Uri "$arm$srvId/providers/Microsoft.Authorization/roleAssignments/$an`?api-version=2022-04-01" -Auth $auth -Body @{ properties = @{ roleDefinitionId = $rd[0].id; principalId = $upd.Value.principalId; principalType = 'ServicePrincipal' } } | Out-Null }
        catch { if ("$_" -notmatch 'RoleAssignmentExists') { throw } }
        if (-not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $srvId -PrincipalId $upd.Value.principalId -RoleDefinitionId $rd[0].id -RoleName $rn -Auth $auth | Out-Null }
        Write-SitLog "id-sit-updater: $rn on $server (read back) - it keeps the SQL audit on every update" OK
    }
} else { Write-SitLog "id-sit-updater has no principal id in $($inst.FactsLabel) - its SQL audit right is granted by the next base deploy" WARN }
# support level none (SUPPORT-ACCESS-1, Invardia 2026-12-04): this setup run takes the Support app's queue sender right on
# sit-support away and reads it back (the updater holds no role-assignment right; Invardia can also do it on request)
if ($inst.Kind -ne 'internal' -and $supportLevel) {
    $base | Add-Member -NotePropertyName supportLevel -NotePropertyValue $supportLevel -Force
    if ($supportLevel -eq 'none') {
        $f = [uri]::EscapeDataString("roleName eq 'Storage Queue Data Message Sender'")
        $senderId = @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$f" -Auth $auth).value)[0].name
        $n = Remove-SitSupportSender -Auth $auth -QueueId "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)/queueServices/default/queues/sit-support" -SenderRoleId "$senderId"
        Write-SitLog "support level none: the Support app's sender right on sit-support is not there ($n removed, read back)" OK
        # PRIVATE-SUPPORT-READ-1 v2 (lane l44a): ... and on the support-query queue, while the read path is on (its queue exists)
        if (@($rights.roles | Where-Object role -eq 'support-read').Count) {
            $n = Remove-SitSupportSender -Auth $auth -QueueId "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)/queueServices/default/queues/sit-support-query" -SenderRoleId "$senderId"
            Write-SitLog "support level none: the Support app's sender right on sit-support-query is not there ($n removed, read back)" OK
        }
    }
}
# supportQuery off (1.2.44 review A-M1, lane l45a; the decision 15f4b90b promises the sender goes at off): the Support app's
# sender right on sit-support-query is taken away whatever the support level, when the queue is there, and read back
if ($inst.Kind -ne 'internal' -and -not @($rights.roles | Where-Object role -eq 'support-read').Count) {
    $f = [uri]::EscapeDataString("roleName eq 'Storage Queue Data Message Sender'")
    $sqSenderId = @((Invoke-SitRest -Uri "$arm/subscriptions/$($base.subscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$f" -Auth $auth).value)[0].name
    $n = Remove-SitSupportQuerySender -Auth $auth -QueueId "$rgId/providers/Microsoft.Storage/storageAccounts/$($base.storageAccount)/queueServices/default/queues/sit-support-query" -SenderRoleId "$sqSenderId"
    Write-SitLog "support-query off: the Support app's sender right on sit-support-query is not there ($(if ($n -lt 0) { 'no queue' } else { "$n removed, read back" }))" OK
}
if ($adminGroup) { $base | Add-Member -NotePropertyName sqlLoginWaitSeconds -NotePropertyValue ([int]$loginWait.seconds) -Force }
$base | Add-Member -NotePropertyName sqlServer -NotePropertyValue "$server.database.windows.net" -Force
$base | Add-Member -NotePropertyName sqlDatabase -NotePropertyValue $db -Force
# a NEW customer install has nothing to move: it keeps its data in SQL from the start (the internal install moved with Switch-SitStore)
if ($inst.Kind -ne 'internal' -and -not ($base.PSObject.Properties['store'] -and $base.store)) { $base | Add-Member -NotePropertyName store -NotePropertyValue 'sql' -Force; Write-SitLog 'a new customer install: its data store is SQL from the start' OK }
Save-SitInstallFacts -Profile $inst -Facts $base
Write-SitLog "SQL ready: $server.database.windows.net/$db (SIT_SQL)" OK
