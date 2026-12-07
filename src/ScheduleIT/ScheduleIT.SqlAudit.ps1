# ScheduleIT.SqlAudit.ps1 -- the Azure SQL server's audit setting (framework SECURITY-BASELINE-1 §12.23 P8; owner 2026-12-04
# via SI: "most important is that we can troubleshoot in full and can show who made wht change"; the form proven live by
# SI 2026-12-05). ONE copy, used by BOTH the deploy (deploy/Deploy-SitSql.ps1, through deploy/Get-SitSqlAuditSetting.ps1)
# and the updater (cloud/jobs/sit/Invoke-SitUpdater.ps1, every run; owner 2026-12-05 "Approve (Recommended)": SQL Security
# Manager on the install's SQL server for id-sit-updater, audit settings only). Dot-sourced by ScheduleIT.psm1.
#
#   groups     the framework's 10 (authentication, batches, every role / permission / principal / schema change, and
#              every change of the audit itself)
#   predicate  the principal-AND-action form (SECURITY-BASELINE-1, 2026-12-05):
#                (server_principal_name <> 'a@t' AND server_principal_name <> 'b@t' ...) OR (action_id <> 541934402 AND action_id <> 541934418)
#              Only the left-out identities' batch-completed (BCM = 541934402) and RPC-completed (RCM = 541934418) events
#              are dropped; every sign-in, rights change (APRL / DPRL ...), permission, principal and schema event stays
#              audited, whoever runs it. action_id is compared as an INTEGER (the 4-character code's bytes). No identity
#              to leave out = no predicate (full audit) - never a principal-only exclusion.
#   left out  id-sit-web, id-sit-watcher, the package runners id-sit-pkg-*, and the host agents (sit_host members).
#              People, the updater, dbinit (the deploy / Support app), the commands job and the user cloud jobs stay
#              fully audited; a host app id that is one of THOSE identities is refused and stays audited.
#   target     Azure Monitor: the install's ONE Log Analytics workspace (the master database's diagnostic setting, the
#              resource-specific table SQLSecurityAuditEvents), kept 90 days (owner 2026-12-05: "90 days for every
#              product"). A customer's OWN audit target is left alone: nothing is written, a WARN, the state
#              customer-target - the ONE list of SECURITY-BASELINE-1 (as PIM's Get-PimSqlAuditForeignTarget): a storage
#              account on the server's own audit (state Enabled), or a diagnostic setting on master that carries the audit
#              to another workspace, a storage account, an event hub or a partner solution (Get-SitSqlAuditForeignTarget).
#   carry     the PUT carries back every field it read and does not set (isDevopsAuditEnabled, queueDelayMs, ...): a PUT
#              resets what it omits. Never a storage field (an endpoint left on a disabled audit would switch the
#              customer's old target on again; a key is never returned).
# Everything that decides is pure here (tests/ScheduleIT.SqlAudit.Tests.ps1); Invoke-SitSqlAuditConverge is the I/O.

$script:SitSqlAuditGroups = @(
    'SUCCESSFUL_DATABASE_AUTHENTICATION_GROUP', 'FAILED_DATABASE_AUTHENTICATION_GROUP', 'BATCH_COMPLETED_GROUP'
    'DATABASE_ROLE_MEMBER_CHANGE_GROUP', 'DATABASE_PERMISSION_CHANGE_GROUP', 'DATABASE_PRINCIPAL_CHANGE_GROUP'
    'SCHEMA_OBJECT_PERMISSION_CHANGE_GROUP', 'DATABASE_OBJECT_CHANGE_GROUP', 'SCHEMA_OBJECT_CHANGE_GROUP'
    'AUDIT_CHANGE_GROUP'   # who changed or turned off the audit itself (framework 2026-12-04: 10 groups)
)
$script:SitSqlAuditActionBcm = 541934402   # 'BCM ' batch completed, as Azure SQL compares action_id (an integer)
$script:SitSqlAuditActionRcm = 541934418   # 'RCM ' RPC completed
$script:SitSqlAuditApi = '2023-08-01-preview'
$script:SitSqlAuditTable = 'SQLSecurityAuditEvents'
$script:SitSqlAuditRetentionDays = 90
# the install's own identities whose batch / RPC traffic is left out (by name, from the install's identities)
$script:SitSqlAuditLeftOutRx = '^id-sit-(web|watcher|pkg-[a-z0-9-]+)$'
# what the updater sets and compares; everything else it read is carried back unchanged
$script:SitSqlAuditOwnFields = @('state', 'isAzureMonitorTargetEnabled', 'auditActionsAndGroups', 'predicateExpression')
# never sent back: the storage target's fields (as PIM / SI: no storage field is ever sent)
$script:SitSqlAuditStorageFields = @('storageEndpoint', 'storageAccountAccessKey', 'storageAccountSubscriptionId', 'isStorageSecondaryKeyInUse', 'isManagedIdentityInUse', 'retentionDays')
$script:SitSqlAuditSettingName = 'sit-sql-audit'   # ScheduleIT's own diagnostic setting on master (deploy/Deploy-SitSql.ps1)
$script:SitSqlAuditCustomerTargetText = 'the SQL server already sends its audit to a target of the customer''s own - ScheduleIT leaves it alone and writes nothing'
$script:SitSqlAuditNotGrantedText = 'the update job has no right on the SQL server''s audit setting yet - run the installer again (or the base deploy) to grant it; until then the audit stays as the last deploy set it'

if (-not (Get-Command Test-SitWebAppNotGranted -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'ScheduleIT.WebApp.ps1') }   # the deploy dot-sources this file alone

function Get-SitSqlAuditPrincipal {
    <# Pure. A managed identity's server_principal_name in the audit log: '<clientId>@<tenantId>' (lower case). A missing or
       malformed id is refused: an identity that cannot be named is never silently left in or out. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ClientId, [Parameter(Mandatory)][AllowEmptyString()][string]$TenantId, [string]$Name = 'an identity')
    $g = [guid]::Empty
    if (-not [guid]::TryParse($ClientId, [ref]$g) -or $g -eq [guid]::Empty) { throw "no client id for $Name - its audit exclusion cannot be named (SECURITY-BASELINE-1)" }
    $tg = [guid]::Empty
    if (-not [guid]::TryParse($TenantId, [ref]$tg) -or $tg -eq [guid]::Empty) { throw "no tenant id - the audit exclusion of $Name cannot be named (SECURITY-BASELINE-1)" }
    "$($g.ToString('D'))@$($tg.ToString('D'))"
}

function Get-SitSqlAuditPredicate {
    <# Pure. The ONE predicateExpression, the principal-AND-action form:
         (server_principal_name <> 'a@t' AND ...) OR (action_id <> 541934402 AND action_id <> 541934418)
       one term per principal, case-insensitively unique, sorted (the same identities always give the same string), a '
       doubled. An empty list gives '' (no filter: everything audited). #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Principals)
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $u = @($Principals | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() } | Where-Object { $seen.Add($_) } | Sort-Object { $_.ToLowerInvariant() })
    if (-not $u.Count) { return '' }
    $who = (@($u | ForEach-Object { "server_principal_name <> '$($_ -replace "'", "''")'" })) -join ' AND '
    "($who) OR (action_id <> $($script:SitSqlAuditActionBcm) AND action_id <> $($script:SitSqlAuditActionRcm))"
}

function ConvertFrom-SitIdentityNames {
    <# Pure. The install's identities as the deploy hands them to a cloud job (SIT_IDENTITY_NAMES: 'clientId=name;...'),
       as an ordered name -> client id map. A pair that is not a GUID and an id-sit-* name is skipped. #>
    param([AllowEmptyString()][string]$Text = '')
    $m = [ordered]@{}
    foreach ($p in @("$Text" -split ';' | Where-Object { $_.Trim() })) {
        $cid, $n = $p.Trim() -split '=', 2
        $g = [guid]::Empty
        if ([guid]::TryParse("$cid", [ref]$g) -and "$n".Trim() -cmatch '^id-sit-[a-z0-9-]+$') { $m["$n".Trim()] = $g.ToString('D') }
    }
    $m
}

function Get-SitSqlAuditLeftOut {
    <# Pure. Who the audit predicate leaves out, for -TenantId:
         -Identities  the install's identities (name -> client id; ConvertFrom-SitIdentityNames, or the deploy's facts):
                      id-sit-web, id-sit-watcher and id-sit-pkg-* are left out, every other one stays audited;
         -Hosts       the host agents' app ids ({ name; appId }): the deploy reads sit_host, the updater the active servers;
         -KeepAudited more app ids that must stay audited (the updater's own, the deploy / Support app's).
       A host whose app id is one of the identities that stay audited (or -KeepAudited) is REFUSED: it stays audited and is
       named in Refused. Returns { Principals (the '<clientId>@<tenant>' terms); Names; Refused }. #>
    param([System.Collections.IDictionary]$Identities = @{}, [object[]]$Hosts = @(), [string[]]$KeepAudited = @(), [Parameter(Mandatory)][string]$TenantId)
    $keep = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in @($KeepAudited | Where-Object { $_ })) { $g = [guid]::Empty; if ([guid]::TryParse("$k", [ref]$g)) { [void]$keep.Add($g.ToString('D')) } }
    $left = [ordered]@{}   # client id -> name
    foreach ($n in @($Identities.Keys | Sort-Object)) {
        $cid = "$($Identities[$n])"
        if ("$n" -cmatch $script:SitSqlAuditLeftOutRx) { $left[(Get-SitSqlAuditPrincipal -ClientId $cid -TenantId $TenantId -Name "$n")] = "$n" }
        else { $g = [guid]::Empty; if ([guid]::TryParse($cid, [ref]$g)) { [void]$keep.Add($g.ToString('D')) } }
    }
    $refused = [System.Collections.Generic.List[string]]::new()
    foreach ($h in @($Hosts | Where-Object { $_ })) {
        $an = if ($h -is [System.Collections.IDictionary]) { "$($h['appId'])" } else { "$($h.appId)" }
        $hn = if ($h -is [System.Collections.IDictionary]) { "$($h['name'])" } else { "$($h.name)" }
        $g = [guid]::Empty
        if (-not [guid]::TryParse($an, [ref]$g) -or $g -eq [guid]::Empty) { $refused.Add("$hn (no app id)"); continue }
        if ($keep.Contains($g.ToString('D'))) { $refused.Add("$hn ($($g.ToString('D')) is an identity that stays audited)"); continue }
        $p = Get-SitSqlAuditPrincipal -ClientId $g.ToString('D') -TenantId $TenantId -Name $hn
        if (-not $left.Contains($p)) { $left[$p] = $(if ($hn) { $hn } else { 'host' }) }
    }
    [pscustomobject]@{ Principals = @($left.Keys); Names = @($left.Values | Sort-Object -Unique); Refused = $refused.ToArray() }
}

function Get-SitSqlAuditProp($o, [string]$n) {
    # one field of an ARM object as read (an object or a hashtable); $null when absent
    if ($null -eq $o) { return $null }
    if ($o -is [System.Collections.IDictionary]) { return $o[$n] }
    $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } else { $null }
}

function Get-SitSqlAuditForeignTarget {
    <# Pure (SECURITY-BASELINE-1's ONE list, as PIM's Get-PimSqlAuditForeignTarget). Does the server already send its audit
       somewhere that is NOT this install's workspace (-WorkspaceId)? -Extended / -Auditing: the server's
       extendedAuditingSettings / auditingSettings as read ($null = none); -DiagnosticSettings: the master database's
       diagnostic settings (the list's items). A storage target on the server's own audit (state Enabled), or a diagnostic
       setting that carries the audit (SQLSecurityAuditEvents, or the audit / allLogs group) to another workspace, a storage
       account, an event hub (rule id or name) or a marketplace partner. ScheduleIT's own setting (sit-sql-audit) is not a
       foreign target. '' = none; else one plain line naming it. #>
    param([AllowNull()]$Extended, [AllowNull()]$Auditing, [object[]]$DiagnosticSettings = @(), [Parameter(Mandatory)][string]$WorkspaceId)
    foreach ($a in @($Auditing, $Extended)) {
        $p = Get-SitSqlAuditProp $a 'properties'
        $ep = "$(Get-SitSqlAuditProp $p 'storageEndpoint')".Trim()
        if ($ep -and "$(Get-SitSqlAuditProp $p 'state')" -eq 'Enabled') { return "the server's auditing already writes to the storage account $ep" }
    }
    $mine = "$WorkspaceId".Trim().TrimEnd('/').ToLowerInvariant()
    foreach ($s in @($DiagnosticSettings | Where-Object { $null -ne $_ })) {
        $name = "$(Get-SitSqlAuditProp $s 'name')"
        if ($name -ieq $script:SitSqlAuditSettingName) { continue }
        $sp = Get-SitSqlAuditProp $s 'properties'
        $audit = @(@(Get-SitSqlAuditProp $sp 'logs') | Where-Object { $_ -and [bool](Get-SitSqlAuditProp $_ 'enabled') -and ("$(Get-SitSqlAuditProp $_ 'category')" -eq 'SQLSecurityAuditEvents' -or "$(Get-SitSqlAuditProp $_ 'categoryGroup')" -in @('audit', 'allLogs')) }).Count
        if (-not $audit) { continue }
        $ws = "$(Get-SitSqlAuditProp $sp 'workspaceId')".Trim().TrimEnd('/'); $st = "$(Get-SitSqlAuditProp $sp 'storageAccountId')".Trim()
        $eh = "$(Get-SitSqlAuditProp $sp 'eventHubAuthorizationRuleId')".Trim(); $ehn = "$(Get-SitSqlAuditProp $sp 'eventHubName')".Trim(); $mp = "$(Get-SitSqlAuditProp $sp 'marketplacePartnerId')".Trim()
        if ($ws -and $ws.ToLowerInvariant() -ne $mine) { return "the diagnostic setting '$name' already sends the SQL audit to the workspace $(($ws -split '/')[-1])" }
        if ($eh -or $ehn) { return "the diagnostic setting '$name' already sends the SQL audit to an event hub" }
        if ($st) { return "the diagnostic setting '$name' already sends the SQL audit to the storage account $(($st -split '/')[-1])" }
        if ($mp) { return "the diagnostic setting '$name' already sends the SQL audit to a partner solution (marketplace)" }
    }
    ''
}

function Get-SitAuditHosts {
    <# Pure (security review B2, 1.2.22). The host agents the updater may leave out of the SQL audit: ONLY the host users the
       signed sit.usp_SetHostUser made (-Enrolled: the rows of its own record sit.host_users, { name; appId }), plus the
       install's fixed server (-FixedHostAppId, SIT_HOST_APPID). Never a hosts-table row: every server may write those. #>
    param([object[]]$Enrolled = @(), [AllowEmptyString()][string]$FixedHostAppId = '')
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($e in @($Enrolled | Where-Object { $_ })) {
        $n = "$(Get-SitSqlAuditProp $e 'name')"; $a = "$(Get-SitSqlAuditProp $e 'appId')"
        if ($a -match '^[0-9a-fA-F-]{36}$') { $out.Add(@{ name = $n; appId = $a.ToLowerInvariant() }) }
    }
    if ("$FixedHostAppId" -match '^[0-9a-fA-F-]{36}$') { $out.Add(@{ name = 'host (the install''s own server)'; appId = "$FixedHostAppId".ToLowerInvariant() }) }
    $out.ToArray()
}

function ConvertFrom-SitKeepAudited {
    <# Pure. The app ids that always stay fully audited, as the deploy hands them over (SIT_KEEP_AUDITED: ids separated by
       ; or , or blanks): lower-case GUIDs, unique; anything else is skipped. #>
    param([AllowEmptyString()][string]$Text = '')
    @("$Text" -split '[;,\s]+' | Where-Object { $_ } | ForEach-Object { $g = [guid]::Empty; if ([guid]::TryParse($_, [ref]$g) -and $g -ne [guid]::Empty) { $g.ToString('D') } } | Sort-Object -Unique)
}

function Test-SitKeptAuditedId {
    <# Pure. Is -AppId one that always stays audited: in -KeepAudited, or the client id of any of the install's identities
       (-Identities, name -> client id)? Such an id is never left out of the SQL audit and never enrolled as a server. #>
    param([AllowEmptyString()][string]$AppId = '', [string[]]$KeepAudited = @(), [System.Collections.IDictionary]$Identities = @{})
    $g = [guid]::Empty
    if (-not [guid]::TryParse("$AppId", [ref]$g)) { return $false }
    $id = $g.ToString('D')
    ($id -in @($KeepAudited | ForEach-Object { "$_".ToLowerInvariant() })) -or ($id -in @($Identities.Values | ForEach-Object { "$_".ToLowerInvariant() }))
}

function New-SitSqlAuditSetting {
    <# Pure. The body for PUT .../extendedAuditingSettings/default: enabled, the Azure Monitor target, the 10 groups and the
       predicate for -Principals. -Current (the setting as read): every field it has that ScheduleIT does not set is
       carried back unchanged (a PUT resets what it omits). #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Principals, $Current)
    $props = [ordered]@{}
    $cp = Get-SitSqlAuditProp $Current 'properties'
    if ($cp) {
        $names = if ($cp -is [System.Collections.IDictionary]) { @($cp.Keys) } else { @($cp.PSObject.Properties.Name) }
        foreach ($n in $names) { if ("$n" -notin $script:SitSqlAuditOwnFields -and "$n" -notin $script:SitSqlAuditStorageFields) { $v = Get-SitSqlAuditProp $cp "$n"; if ($null -ne $v -and "$v" -ne '') { $props["$n"] = $v } } }
    }
    $props.state = 'Enabled'; $props.isAzureMonitorTargetEnabled = $true
    $props.auditActionsAndGroups = @($script:SitSqlAuditGroups)
    # nobody left out = NO predicateExpression at all: Azure refuses '' (HTTP 400 BlobAuditingPredicateExpressionEmpty; framework,
    # Invardia main 6a40ce3, found live by PIM 2026-12-06). The read-back counts a missing and an empty predicate the same.
    $pred = Get-SitSqlAuditPredicate -Principals $Principals
    if ($pred) { $props.predicateExpression = $pred }
    @{ properties = $props }
}

function Test-SitSqlAuditSetting {
    <# Pure. What the setting as read (-Actual, GET .../extendedAuditingSettings/default) differs in from -Expected; nothing =
       as set. Groups compare as a set (Azure may return them in another order); an empty predicate and none are the same. #>
    param([Parameter(Mandatory)]$Expected, [AllowNull()]$Actual)
    $e = $Expected.properties
    $a = Get-SitSqlAuditProp $Actual 'properties'
    if (-not $a) { return @('no auditing setting read back') }
    $out = [System.Collections.Generic.List[string]]::new()
    if ("$(Get-SitSqlAuditProp $a 'state')" -ne 'Enabled') { $out.Add("state is '$(Get-SitSqlAuditProp $a 'state')', not Enabled") }
    if (-not [bool](Get-SitSqlAuditProp $a 'isAzureMonitorTargetEnabled')) { $out.Add('the Azure Monitor (Log Analytics) target is off') }
    $have = @(Get-SitSqlAuditProp $a 'auditActionsAndGroups' | ForEach-Object { "$_".ToUpperInvariant() })
    $missing = @($e.auditActionsAndGroups | Where-Object { $_ -notin $have })
    $extra = @($have | Where-Object { $_ -notin $e.auditActionsAndGroups })
    if ($missing.Count) { $out.Add("groups missing: $($missing -join ', ')") }
    if ($extra.Count) { $out.Add("groups not asked for: $($extra -join ', ')") }
    $p = "$(Get-SitSqlAuditProp $a 'predicateExpression')"
    $want = "$(Get-SitSqlAuditProp $e 'predicateExpression')"   # none asked for (nobody left out) = missing or empty on read-back
    if ($p -cne $want) { $out.Add("the predicate reads back as '$p', not '$(if ($want) { $want } else { '(none)' })'") }
    @($out)
}

function Get-SitSqlAuditSummary {
    <# Pure. The audit row's Before / After of a setting (as read or as set): state, groups (count), the predicate. #>
    param($Setting)
    $p = Get-SitSqlAuditProp $Setting 'properties'
    if (-not $p) { return $null }
    [ordered]@{ state = "$(Get-SitSqlAuditProp $p 'state')"; groups = @(Get-SitSqlAuditProp $p 'auditActionsAndGroups').Count; predicate = "$(Get-SitSqlAuditProp $p 'predicateExpression')" }
}

function Invoke-SitSqlAuditConverge {
    <# The ONE converge of the SQL audit setting (deploy and updater): reads the server's extendedAuditingSettings/default
       (-ServerId, the server's ARM id), and when it differs from the form for -Principals sends ONE PUT (every field it
       does not set carried back) and reads it back (up to -ReadBackTries reads, -StepSeconds apart: Azure applies it
       asynchronously). -Audit { param($Action, $Details, $More) } writes the sqlaudit.apply row of a PUT that was sent
       (ok after a clean read-back, refused / error otherwise; framework AUDIT-1). -Names: the left-out identities' names,
       for the lines. Before any write it checks for a customer's own audit target (Get-SitSqlAuditForeignTarget over the
       extended and the classic auditing setting and master's diagnostic settings; -WorkspaceId = the install's own
       workspace, default log-sit in the server's resource group). A diagnostic-settings list it may not read (the updater's
       role holds no Microsoft.Insights right) is replaced by -KnownCustomerTarget, what the deploy found ('' = none).
       Returns { Action = none | keep | applied | failed | not-granted | customer-target; Lines; Diff; Before; After;
       CustomerTarget }. Never throws: a 403 / AuthorizationFailed is not-granted (a WARN and a state, never a failed run). #>
    param([Parameter(Mandatory)][string]$ServerId, [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Principals, [hashtable]$Auth = @{ Kind = 'Auto' },
          [scriptblock]$Audit, [string[]]$Names = @(), [int]$ReadBackTries = 12, [int]$StepSeconds = 10,
          [string]$WorkspaceId = '', [AllowEmptyString()][string]$KnownCustomerTarget = '')
    if (-not $WorkspaceId) { $WorkspaceId = "$(($ServerId -split '/providers/')[0])/providers/Microsoft.OperationalInsights/workspaces/log-sit" }
    $script:SitSqlAuditLastTarget = ''
    $lines = [System.Collections.Generic.List[string]]::new()
    $server = ($ServerId -split '/')[-1]
    $uri = "https://management.azure.com$($ServerId.TrimEnd('/'))/extendedAuditingSettings/default?api-version=$($script:SitSqlAuditApi)"
    $who = if (@($Names).Count) { "$(@($Names).Count) service identit$(if (@($Names).Count -eq 1) { 'y' } else { 'ies' }) left out ($(@($Names) -join ', '))" } else { 'nothing left out (full audit)' }
    $ret = { param($a, $d, $b, $af) [pscustomobject]@{ Action = $a; Lines = $lines.ToArray(); Diff = @($d); Before = $b; After = $af; CustomerTarget = $script:SitSqlAuditLastTarget } }
    $row = { param($msg, $outcome, $err, $b, $af)
        if (-not $Audit) { return }
        $m = @{ Target = "sqlaudit|$server"; Before = $b; After = $af }
        if ($outcome -ne 'ok') { $m.Outcome = $outcome; if ("$err".Trim()) { $m.ErrorText = "$err".Trim() } }
        try { & $Audit 'sqlaudit.apply' $msg $m } catch { $lines.Add("SQL audit: the audit row was not written ($(("$($_.Exception.Message)" -split "`n")[0]))") } }
    $cur = $null
    try {
        $denied = $false; $gone = $false
        $cur = try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { $gone = $true; $null } elseif (Test-SitWebAppNotGranted "$_") { $denied = $true; $null } else { throw } }
        if ($denied) { $lines.Add("SQL audit: $($script:SitSqlAuditNotGrantedText)"); return (& $ret 'not-granted' @() $null $null) }
        if ($gone) { $lines.Add("SQL audit: no SQL server $server in this install - nothing to keep"); return (& $ret 'none' @() $null $null) }
        # a customer's own target (SECURITY-BASELINE-1's ONE list): the classic setting and master's diagnostic settings too
        $base = "https://management.azure.com$($ServerId.TrimEnd('/'))"
        $classic = try { Invoke-SitRest -Uri "$base/auditingSettings/default?api-version=$($script:SitSqlAuditApi)" -Auth $Auth } catch { if ("$_" -match 'HTTP 404|ResourceNotFound' -or (Test-SitWebAppNotGranted "$_")) { $null } else { throw } }
        $diagRead = $true
        $diag = try { @((Invoke-SitRest -Uri "$base/databases/master/providers/Microsoft.Insights/diagnosticSettings?api-version=2021-05-01-preview" -Auth $Auth).value) } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { @() } elseif (Test-SitWebAppNotGranted "$_") { $diagRead = $false; @() } else { throw } }
        $foreign = Get-SitSqlAuditForeignTarget -Extended $cur -Auditing $classic -DiagnosticSettings $diag -WorkspaceId $WorkspaceId
        if (-not $foreign -and -not $diagRead -and "$KnownCustomerTarget".Trim()) { $foreign = "$KnownCustomerTarget".Trim() + ' (found by the last deploy)' }
        if ($foreign) {
            $script:SitSqlAuditLastTarget = $foreign
            $lines.Add("SQL audit: $server - $foreign; the customer's own target is left alone and nothing is written")
            return (& $ret 'customer-target' @() (Get-SitSqlAuditSummary $cur) $null)
        }
        $set = New-SitSqlAuditSetting -Principals $Principals -Current $cur
        $before = Get-SitSqlAuditSummary $cur; $after = Get-SitSqlAuditSummary $set
        $diff = @(Test-SitSqlAuditSetting -Expected $set -Actual $cur)
        if (-not $diff.Count) { $lines.Add("SQL audit: $server is as set - $($script:SitSqlAuditGroups.Count) groups to Log Analytics, $who"); return (& $ret 'keep' @() $before $after) }
        try { Invoke-SitRest -Method PUT -Uri $uri -Body $set -Auth $Auth | Out-Null }
        catch {
            $em = ("$($_.Exception.Message)" -split "`n")[0]
            $how = if ($em -match '\bHTTP 4\d\d\b') { 'refused' } else { 'error' }
            & $row "$server's SQL audit was NOT set ($($diff -join '; ')): the change was $(if ($how -eq 'refused') { 'refused' } else { 'not made' })" $how $em $before $after
            if (Test-SitWebAppNotGranted $em) { $lines.Add("SQL audit: $($script:SitSqlAuditNotGrantedText)"); return (& $ret 'not-granted' $diff $before $after) }
            $lines.Add("SQL audit: $server was NOT set ($em) - the next run tries again"); return (& $ret 'failed' $diff $before $after)
        }
        $bad = @()
        for ($i = 1; $i -le [math]::Max(1, $ReadBackTries); $i++) {
            $rb = try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { $null }
            $bad = @(Test-SitSqlAuditSetting -Expected $set -Actual $rb)
            if (-not $bad.Count) { break }
            if ($i -lt $ReadBackTries -and $StepSeconds -gt 0) { Start-Sleep -Seconds $StepSeconds }
        }
        if ($bad.Count) {
            $lines.Add("SQL audit: $server was set, but the read-back differs ($($bad -join '; ')) - the next run tries again")
            & $row "$server's SQL audit was set ($($diff -join '; ')); the read-back differs" 'error' ($bad -join '; ') $before $after
            return (& $ret 'failed' $bad $before $after)
        }
        $msg = "$server's SQL audit set ($($diff -join '; ')): $($script:SitSqlAuditGroups.Count) groups to Log Analytics, $who; read back"
        $lines.Add("SQL audit: $msg")
        & $row $msg 'ok' '' $before $after
        & $ret 'applied' $diff $before $after
    } catch {
        $lines.Add("SQL audit: $server could not be checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again")
        & $ret 'failed' @() $null $null
    }
}

function Set-SitSqlAuditRetention {
    <# The SQL audit table's retention in the install's Log Analytics workspace (-WorkspaceId, its ARM id): raised to -Days
       (90, owner 2026-12-05 "90 days for every product"), never lowered, and read back. A table that is not there yet (it
       appears with the first events) is said; the next deploy sets it. Returns { Ok; Days; Line }. Never throws. #>
    param([Parameter(Mandatory)][string]$WorkspaceId, [int]$Days = $script:SitSqlAuditRetentionDays, [hashtable]$Auth = @{ Kind = 'Auto' })
    $uri = "https://management.azure.com$($WorkspaceId.TrimEnd('/'))/tables/$($script:SitSqlAuditTable)?api-version=2022-10-01"
    try {
        $t = Invoke-SitRest -Uri $uri -Auth $Auth
        $cur = Get-SitSqlAuditProp (Get-SitSqlAuditProp $t 'properties') 'retentionInDays'
        if ($null -ne $cur -and "$cur" -match '^\d+$' -and [int]$cur -ge $Days) { return [pscustomobject]@{ Ok = $true; Days = [int]$cur; Line = "$($script:SitSqlAuditTable) is kept $([int]$cur) days" } }
        Invoke-SitRest -Method PATCH -Uri $uri -Body @{ properties = @{ retentionInDays = $Days } } -Auth $Auth | Out-Null
        $now = Get-SitSqlAuditProp (Get-SitSqlAuditProp (Invoke-SitRest -Uri $uri -Auth $Auth) 'properties') 'retentionInDays'
        if ($null -ne $now -and "$now" -match '^\d+$' -and [int]$now -ge $Days) { return [pscustomobject]@{ Ok = $true; Days = [int]$now; Line = "$($script:SitSqlAuditTable) is kept $([int]$now) days (read back)" } }
        [pscustomobject]@{ Ok = $false; Days = $now; Line = "$($script:SitSqlAuditTable): the retention reads '$now' after the change - the next deploy sets it again" }
    } catch {
        [pscustomobject]@{ Ok = $false; Days = $null; Line = "$($script:SitSqlAuditTable): the $Days-day retention is set when the table exists (it appears with the first audit events; the next deploy sets it): $((("$($_.Exception.Message)") -split "`n")[0])" }
    }
}

function New-SitSqlAuditState {
    <# Pure. What the updater records in releases/sqlaudit-state.json after every run (non-secret; the portal reads the
       releases container): { state = none | keep | applied | failed | not-granted | customer-target | not-sql; message (a
       plain sentence, '' when all is well); leftOut (names); refused (host app ids that stay audited); atUtc }. #>
    param([Parameter(Mandatory)]$Result, [string[]]$LeftOut = @(), [string[]]$Refused = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $msg = switch ("$($Result.Action)") {
        'not-granted' { $script:SitSqlAuditNotGrantedText }
        'failed' { 'the last check of the SQL audit did not succeed - the update job tries again on its next run' }
        'customer-target' { $script:SitSqlAuditCustomerTargetText }
        'not-sql' { 'this install keeps its data in Storage, not in SQL - there is no SQL audit to keep' }
        default { '' }
    }
    [ordered]@{ state = "$($Result.Action)"; message = $msg; groups = $script:SitSqlAuditGroups.Count; leftOut = @($LeftOut); refused = @($Refused)
        atUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}
