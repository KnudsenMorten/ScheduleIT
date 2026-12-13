#Requires -Version 7.2
<#
  Invoke-SitUpdater.ps1 -- caj-sit-updater (every 15 min, owner 2026-11-24; no ingress). Turns portal decisions about SERVERS into access:
    Enrolling   -> grant the server's managed identity exactly the 'host' role's Azure rights (from the rights file in
                   this image), then State = Active
    Uninstalled -> (the agent removed itself) revoke those rights, then State = Removed
    Revoke      -> (force remove: server gone) revoke now, then State = Removed
  Its own right to do this is a role-assignment right ON THE STORAGE ACCOUNT ONLY, limited by an Azure ABAC condition to
  exactly these data roles for service principals (deploy/sit-identity-rights.json, role 'updater').
  It also applies the portal's availability choice to ca-sit-web (WEBAPP-ALWAYSON-APPLY-1; Container Apps Contributor on
  that app alone). Since 1.2.22 (owner 2026-12-05 "Approve (Recommended)") it keeps the SQL audit (SECURITY-BASELINE-1 P8;
  the custom role ScheduleIT SQL Audit Writer on the install's SQL server) and the run limit of its own four jobs (JOB-RUN-LIMIT;
  Container Apps Jobs Contributor only on caj-sit-updater, -events, -intune-check and -pkg-proof; Invardia 2026-12-05), each
  read back and audited, and asks the mail-send runner once a day for its scope check (ONE-SENDER-1 point 5).
  Environment: SIT_STORAGE, SIT_STORAGE_ID (ARM id), AZURE_CLIENT_ID; SIT_IDENTITY_NAMES, SIT_TENANT_ID, SIT_HOST_APPID,
  SIT_KEEP_AUDITED, SIT_SQL_AUDIT_CUSTOMER_TARGET (the SQL audit); SIT_PKG_MAILSEND.
#>
$ErrorActionPreference = 'Stop'
$runStartUtc = [datetime]::UtcNow   # UPDATE-RETRY-AFTER-1: the waits for a busy Invardia fit in this run's limit (below)
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT/ScheduleIT.psm1') -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
# schema + grants of this release (framework §12.23 P4 / P9): one query when nothing changed; applied by the updater's
# DDL right + the signed sit.usp_ApplyGrant once Invardia has applied deploy/sql/003-updater-ddl.sql
$sqlDir = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo/deploy/sql'
# RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h): a customer's images follow a CODE release (ScheduleIT.CodeRelease.ps1). The switch
# turns ON BY ITSELF (Invardia 2026-12-12): a customer install (its image patch queue) whose caj-sit-imagepatch the updater reads
# back running 1.2.48 or newer - the job's image tag commit (its ARM GET, Reader on the resource group; else its last ok
# self-update record on this job's tags) against the releases this install applied (releases/images-follow.json, the job-code
# pointer's verified release added every run). No env var, no installer run, no new right. Off = today's pointer-first update,
# unchanged; the state goes to the setup step images-follow (the watcher). The vendor's install never takes this path.
# While a STAGED release's expand-only schema is ahead of the running code (its images in proof, or that release rolled back),
# the running code's older schema is NOT applied over it (Test-SitStagedSchemaAhead).
$imgFollow = $false
if ("$env:SIT_IMAGEPATCH_QUEUE" -and "$env:SIT_CHANNEL") {
    try {
        $ifRg = ("$env:SIT_STORAGE_ID" -split '/providers/')[0]
        $ifPrev = $null; try { $ifb = Get-SitBlob -Account $env:SIT_STORAGE -Container releases -Name 'images-follow.json' -Auth $auth; if ($ifb -and "$($ifb.Content)".Trim()) { $ifPrev = $ifb.Content | ConvertFrom-Json -AsHashtable } } catch { }
        $ifKnown = if ($ifPrev -and $ifPrev['known']) { $ifPrev['known'] } else { [ordered]@{} }
        # the release the job code runs now (its signed pointer, verified) joins the known releases
        try { $ifp = Get-SitBlob -Account $env:SIT_STORAGE -Container releases -Name 'cloud-latest.json' -Auth $auth; if ($ifp -and "$($ifp.Content)".Trim()) { $ifPtr = $ifp.Content | ConvertFrom-Json; $ifM = Test-SitReleasePointer -Pointer $ifPtr; $ifKnown = Update-SitKnownReleases -Known $ifKnown -Commit "$($ifPtr.commit)" -Version "$($ifM.version)" } } catch { }
        # ... and a STAGED one (the job self-updates to the staged release's commit before its pointer moves)
        try { $ifCs = Read-SitCodeReleaseState -Account $env:SIT_STORAGE -Auth $auth; if ($ifCs -and "$($ifCs['commit'])") { $ifKnown = Update-SitKnownReleases -Known $ifKnown -Commit "$($ifCs['commit'])" -Version "$($ifCs['version'])" } } catch { }
        $ifJob = try { "$((Invoke-SitRest -Uri "https://management.azure.com$ifRg/providers/Microsoft.App/jobs/caj-sit-imagepatch?api-version=2025-01-01" -Auth $auth).properties.template.containers[0].image)" } catch { '' }
        $ifSelf = try { ConvertFrom-SitSelfUpdateTag (Invoke-SitRest -Uri "https://management.azure.com$ifRg/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $auth).tags } catch { $null }
        $ifSt = Get-SitImagesFollowState -JobImage $ifJob -SelfCommit $(if ($ifSelf -and "$($ifSelf.state)" -eq 'ok') { "$($ifSelf.commit)" } else { '' }) -Known $ifKnown
        $imgFollow = Test-SitImagesFollow -Queue "$env:SIT_IMAGEPATCH_QUEUE" -On $ifSt.On
        if (-not $ifPrev -or [bool]$ifPrev['on'] -ne $ifSt.On -or "$($ifPrev['line'])" -ne $ifSt.Line) { Write-SitLog "images-follow: $($ifSt.Line)" $(if ($ifSt.On) { 'OK' } else { 'INFO' }) }
        try { Set-SitBlob -Account $env:SIT_STORAGE -Container releases -Name 'images-follow.json' -Content ([ordered]@{ on = $ifSt.On; jobVersion = $ifSt.JobVersion; jobCommit = $ifSt.JobCommit; line = $ifSt.Line; checkedUtc = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); known = $ifKnown } | ConvertTo-Json -Depth 5 -Compress) -Auth $auth | Out-Null } catch { }
    } catch { $imgFollow = $false; Write-SitLog "images-follow: not read this run ($(("$($_.Exception.Message)" -split "`n")[0])) - code releases update pointer-first" WARN }
}
$codeAhead = $false
if ($imgFollow) { try { $cs0 = Read-SitCodeReleaseState -Account $env:SIT_STORAGE -Auth $auth; if (Test-SitStagedSchemaAhead $cs0) { $codeAhead = $true; Write-SitLog "schema: the staged release $($cs0.version)'s schema is in place (expand-only, $($cs0.outcome)) - the running code's older schema is not applied over it" } }
    catch { $codeAhead = $true; Write-SitLog "schema: the staged release record could not be read ($(("$($_.Exception.Message)" -split "`n")[0])) - the schema step waits for the next run" WARN } }
if (-not $codeAhead -and (Test-SitSqlStore) -and (Test-Path (Join-Path $sqlDir 'grants.json'))) {
    try {
        if (@(Invoke-SitSql -Auth $auth -Query "SELECT OBJECT_ID('sit.usp_ApplyGrant') AS id")[0].id) { $s = Update-SitSchema -SqlDir $sqlDir -Auth $auth; if ($s -notmatch 'already applied') { Write-SitLog $s OK } }
    } catch { Write-SitLog "schema update: $($_.Exception.Message)" WARN }
}
# SQL-STATS (framework §12.27; SQL-STATS-1238, lanes l38e + l39e; ScheduleIT.SqlStatsRefresh.ps1): the stale statistics of
# schema sit refreshed - only those with more than 10 % of their rows changed, sampled, bounded, never failing this run -
# through ONE procedure, sitstats.usp_RefreshStatistics (owner decision 7469e135: EXECUTE for sit_updater and
# sit_commands; deploy/sql/006-refresh-statistics.sql). The updater runs no UPDATE STATISTICS itself (its ALTER ON
# SCHEMA::sit is its DDL right only). Before the installer's SQL step has added the procedure: a no-op with one WARN.
# At run start, the whole pass when the last one is more than a day old (releases/stats-refresh.json); after the audit
# purge below, the audit table's.
$statsRefresh = { param([string[]]$Tables, [string]$When)
    Invoke-SitStatsRefresh -Tables $Tables -When $When -Identity 'id-sit-updater' -DryRun:(Test-SitDryRun) -Log { param($l, $m) Write-SitLog $m $l } `
        -Query { param($s, $p) Invoke-SitSql -Auth $auth -Retries 1 -Query $s -Parameters $p }
}
if (Test-SitSqlStore) {
    try {
        $stPrev = $null; try { $sb = Get-SitBlob -Account $env:SIT_STORAGE -Container releases -Name 'stats-refresh.json' -Auth $auth; if ($sb -and $sb.Content) { $stPrev = ($sb.Content | ConvertFrom-Json).lastFullUtc } } catch { }
        if (Test-SitStatsRefreshDue -LastUtc $stPrev) {
            $st = & $statsRefresh @() 'at run start (daily)'
            if (-not $st.Stopped -and -not (Test-SitDryRun)) {
                try { Set-SitBlob -Account $env:SIT_STORAGE -Container releases -Name 'stats-refresh.json' -Content ((ConvertTo-SitStatsRefreshRecord -Result $st) | ConvertTo-Json -Compress) -Auth $auth | Out-Null }
                catch { Write-SitLog "stats-refresh.json not written: $(("$_" -split "`n")[0]) - the next run checks again" WARN }
            }
        }
    } catch { Write-SitLog "database statistics: $(($_.Exception.Message -split "`n")[0]) - no data is affected" WARN }
}
# the audit trail's 13-month retention (framework AUDIT-1.3): every run; the database removes whole months older than 13
# full months only, and records it (sit.usp_AuditPurge). Before the schema has the procedure, nothing to do.
if (Test-SitSqlStore) {
    try {
        if (@(Invoke-SitSql -Auth $auth -Query "SELECT OBJECT_ID('sit.usp_AuditPurge') AS id")[0].id) {
            $ar = Invoke-SitAuditRetention -By 'caj-sit-updater' -Auth $auth
            if ($ar -notmatch 'nothing older') {
                Write-SitLog $ar OK
                # a bulk delete: the audit table's stale statistics refreshed (SQL-STATS-1238); never fails this step
                try { $null = & $statsRefresh @('audit') 'after the audit retention purge' } catch { Write-SitLog "database statistics: $(($_.Exception.Message -split "`n")[0])" WARN }
            }
        }
    } catch { Write-SitLog "ACTION REQ: audit retention failed: $(($_.Exception.Message -split "`n")[0])" WARN }
}
$acct = $env:SIT_STORAGE; $stId = $env:SIT_STORAGE_ID; $arm = 'https://management.azure.com'
# the rights file of the RELEASE this run executes (its root, as Ship builds the cloud part), else the image's copy: after a
# code-only update or a failed image build the image's file is older (1.2.33 release review round 1, minor 2)
$rightsFile = Get-SitRightsFilePath -ReleaseRoot (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent)
$rights = Get-Content -LiteralPath $rightsFile -Raw | ConvertFrom-Json
$hostRights = @(($rights.roles | Where-Object role -eq 'host').rights.azure | ForEach-Object { $n, $s = $_ -split '@', 2; @{ role = $n.Trim(); scope = $s.Trim() } })
# a server's rights are on the storage account or one of its blob containers (review 2026-11-28: no server writes
# releases or config, so a process on a server can never replace the agent release)
foreach ($r in $hostRights) {
    if ($r.scope -eq '<st>') { $r.id = $stId }
    elseif ($r.scope -match '^<st>/containers/([a-z0-9-]{3,63})$') { $r.id = "$stId/blobServices/default/containers/$($Matches[1])" }
    else { throw "the host role names the scope '$($r.scope)'; the updater only grants on the storage account or one of its containers" }
}

$roleIds = @{}
function RoleId([string]$name) {
    if (-not $roleIds.ContainsKey($name)) {
        $f = [uri]::EscapeDataString("roleName eq '$name'")
        $rd = @((Invoke-SitRest -Uri "$arm$stId/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$f" -Auth $auth).value)
        if ($rd.Count -ne 1) { throw "role '$name' not found" }
        $roleIds[$name] = $rd[0].id
    }
    $roleIds[$name]
}
# the updater's audit rows (framework AUDIT-1): also handed to the release / licence / forced-update functions as their
# -Audit scriptblock (param Action, Details, More: Target, Outcome, Actor, Reason, Before, After, CorrelationId). A change a
# PERSON asked for (a forced update) names that person as the actor; everything else is the job.
# AUDIT-1.1 (1.2.21 review F2 M2): every row carries this run (RunId = the Container Apps execution name); a row the job
# writes for a person's change records appliedBy = the job AND jobRun = this run; ErrorText = the error of an error /
# refused row.
$jobRun = "$env:CONTAINER_APP_JOB_EXECUTION_NAME"
function Audit([string]$Action, [string]$Details, [hashtable]$More = @{}) {
    $a = @{ Action = $Action; Details = $Details; ActorSource = 'job'; Account = $acct; Auth = $auth
        Actor = $(if ($More['Actor']) { "$($More.Actor)" } else { 'caj-sit-updater' }); Target = $(if ($More['Target']) { "$($More.Target)" } else { $Action.Split('.')[0] }) }
    foreach ($k in 'Outcome', 'ErrorText', 'Reason', 'Before', 'After', 'CorrelationId') { if ($More.ContainsKey($k) -and $null -ne $More[$k]) { $a[$k] = $More[$k] } }
    if ($jobRun) { $a.RunId = $jobRun }
    if ($More['Actor']) { $a.After = @{ appliedBy = 'caj-sit-updater'; jobRun = $jobRun; request = $a['After'] } }
    $null = Write-SitAudit @a
}
function Set-Host($h, [string]$state, [hashtable]$extra = @{}) {
    $e = @{}; foreach ($p in $h.PSObject.Properties) { $e[$p.Name] = $p.Value }
    $e.State = $state; $e.ChangedBy = 'caj-sit-updater'; $e.ChangedUtc = [datetime]::UtcNow
    foreach ($k in $extra.Keys) { $e[$k] = $extra[$k] }
    Set-SitTableEntity -Account $acct -Table hosts -Entity $e -Auth $auth
}

# 1.2.22 (security review B2): the app ids that always stay fully audited and can never be a server - the deploy principal,
# the SQL server's Entra admin and the Support app (SIT_KEEP_AUDITED, from the deploy), this job itself, and every identity
# of the install (SIT_IDENTITY_NAMES)
$installIds = ConvertFrom-SitIdentityNames "$env:SIT_IDENTITY_NAMES"
$keepAudited = @(ConvertFrom-SitKeepAudited "$env:SIT_KEEP_AUDITED") + @(ConvertFrom-SitKeepAudited "$env:AZURE_CLIENT_ID")
# the container jobs this job holds Container Apps Jobs Contributor on (Invardia ruling 2026-12-05: only its own four)
$ownJobs = @(Get-SitUpdaterJobs -Rights $rights)
$todo = @(Get-SitTableEntity -Account $acct -Table hosts -Filter "PartitionKey eq 'host'" -Auth $auth | Where-Object { $_.State -in 'Enrolling', 'Uninstalled', 'Revoke' })
Write-SitLog "$($todo.Count) server(s) to process"
$failed = 0
foreach ($h in $todo) {
    $p = "$($h.PrincipalId)"
    try {
        if ($h.State -eq 'Enrolling') {
            if ($p -notmatch '^[0-9a-f-]{36}$') { throw 'no valid principal id' }
            # a server row anyone with table access can write never makes one of the install's own identities a server
            if (Test-SitKeptAuditedId -AppId "$($h.AppId)" -KeepAudited $keepAudited -Identities $installIds) { throw "the app id $($h.AppId) is one of the install's own identities - it is never enrolled as a server" }
            foreach ($r in $hostRights) {
                $name = [guid]::new([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("$($r.id)|$p|$($r.role)".ToLowerInvariant()))).ToString()
                try {
                    Invoke-SitRest -Method PUT -Uri "$arm$($r.id)/providers/Microsoft.Authorization/roleAssignments/$name`?api-version=2022-04-01" -Auth $auth `
                        -Body @{ properties = @{ roleDefinitionId = (RoleId $r.role); principalId = $p; principalType = 'ServicePrincipal' } } | Out-Null
                } catch { if ("$_" -notmatch 'RoleAssignmentExists') { throw } }
            }
            # its database user, through the ONE signed procedure (framework §12.23 P4) - the updater holds no user-admin right
            if (Test-SitSqlStore) {
                if ("$($h.AppId)" -notmatch '^[0-9a-f-]{36}$') { throw 'no app id recorded at enrollment - the server cannot get its database user' }
                Invoke-SitSql -NonQuery -Auth $auth -Parameters @{ n = [string]$h.RowKey; a = [string]$h.AppId } -Query 'EXEC sit.usp_SetHostUser @name = @n, @appId = @a' | Out-Null
            }
            Set-Host $h 'Active' @{ GrantedUtc = [datetime]::UtcNow }
            Audit 'host.grant' "$($h.RowKey): $p granted $(($hostRights.role) -join ' + ') on $acct" @{ Target = "host|$($h.RowKey)"; After = @{ principalId = $p; roles = @($hostRights.role) } }
            Write-SitLog "$($h.RowKey): access granted -> Active" OK
        } else {
            $ras = @((Invoke-SitRest -Uri "$arm$stId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$([uri]::EscapeDataString("principalId eq '$p'"))" -Auth $auth).value)
            # every host role on the account or one of its containers (also the account-wide Blob Data Contributor a
            # server got before 2026-11-28), never anything else
            $mine = @(@($hostRights | ForEach-Object { RoleId $_.role }) + (RoleId 'Storage Blob Data Contributor') | Select-Object -Unique)
            foreach ($ra in $ras) {
                $sc = "$($ra.properties.scope)"
                if (-not ($sc -eq $stId -or $sc -like "$stId/blobServices/default/containers/*") -or $ra.properties.roleDefinitionId -notin $mine) { continue }
                Invoke-SitRest -Method DELETE -Uri "$arm$($ra.id)?api-version=2022-04-01" -Auth $auth | Out-Null
            }
            if (Test-SitSqlStore) { Invoke-SitSql -NonQuery -Auth $auth -Parameters @{ n = [string]$h.RowKey } -Query 'EXEC sit.usp_SetHostUser @name = @n, @remove = 1' | Out-Null }
            Set-Host $h 'Removed' @{ RevokedUtc = [datetime]::UtcNow }
            Audit 'host.revoke' "$($h.RowKey): $p access to $acct removed ($($h.State))" @{ Target = "host|$($h.RowKey)"; Before = @{ principalId = $p; state = "$($h.State)" } }
            Write-SitLog "$($h.RowKey): access revoked -> Removed" OK
        }
    } catch { $failed++; Write-SitLog "$($h.RowKey): $($h.State) failed: $($_.Exception.Message)" ERROR }
}
# ---- the edition (EDITIONS-1): FIRST, before the cloud commands below read it (review 1.2.17, high). The licence from
# the install's own vault, verified HERE with the pinned licensing keys against the REAL tenant of this job's own token,
# published as releases/edition.json on every run (Community included) for the portal, the agents, the commands job and
# the watcher. A licence or tenant that cannot be read keeps the published edition (never a downgrade by accident). The
# licence text never reaches a log.
$kv = if ($env:SIT_KEYVAULT) { $env:SIT_KEYVAULT } elseif ("$acct" -match '^stsit([0-9a-f]{6})$') { "kv-sit-$($Matches[1])" }
$ed = $null
if ($kv) {
    try {
        $ed = Publish-SitEdition -Account $acct -VaultName $kv -Auth $auth
        Write-SitLog "edition: $($ed.edition) ($($ed.status)$(if ($ed.validTo) { ", valid to $($ed.validTo)" })$(if ($null -ne $ed.serverLimit) { ", $($ed.serverLimit) servers" }))" OK
        # a server limit the licence states but that is not a whole number: new servers are refused, running ones keep
        # running - REPORTED as a failed run until Invardia corrects the licence (owner 2026-12-01)
        if ("$($ed.limitProblem)") { $failed++; Write-SitLog "edition: $($ed.limitProblem) - new servers are refused until Invardia corrects the licence; enrolled servers keep running" ERROR }
    } catch { $failed++; Write-SitLog "edition: $(($_.Exception.Message -split "`n")[0])" ERROR }
}
# ---- cloud run / stop (commands partition 'cloud'): the FALLBACK worker. caj-sit-commands carries them out within
# seconds of the portal's wake-up message; whatever is still queued (no wake-up, CLI, a failed commands run) is done here
# within 15 min. Each command is claimed first (Invoke-SitCloudCommand), so the two never act twice on one command.
$rgId = ($stId -split '/providers/')[0]
$list = Read-SitJobListBlob -Account $acct -Auth $auth -AsHashtable
# only on its own jobs (1.2.22): a run / stop of any other container job stays Queued for caj-sit-commands
# QUEUE-START-1 (1.2.48 review B M1): a run of an own job that starts through its queue is sent as its start message
Invoke-SitCloudCommand -Account $acct -ResourceGroupId $rgId -JobList $list -Worker 'caj-sit-updater' -Auth $auth -OnlyJobs $ownJobs -QueueStartJobs @(ConvertFrom-SitQueueStartList "$env:SIT_QUEUE_START") | Out-Null

# ---- the SHARED Azure runner (ADMIN-UX-1 phase 3; SHARED-AZURE-RUNNER-1): every due run of an Azure job without a container
# job of its own, for the next 2 h, as a message on its profile's queue sit-pkg-<profile>, hidden until its start (<= 7 days).
# A per-job high-water mark (commands partition '_plan') moves only after the job's messages are sent, so a re-run never
# enqueues a start twice; a duplicate after a failure is refused by the run's own claim (its run record's key).
try {
    $sp = Invoke-SitSharedRunPlanning -Account $acct -JobList $list -Auth $auth
    if ($sp.Jobs) { Write-SitLog "shared runner: $($sp.Sent) run(s) of $($sp.Jobs) Azure job(s) enqueued for the next 2 h" OK }
    foreach ($f in $sp.Failed) { $failed++; Write-SitLog "shared runner planning: $f" ERROR }
} catch { $failed++; Write-SitLog "shared runner planning: $($_.Exception.Message)" ERROR }
# ---- QUEUE-START-1 (owner decisions d9d532f5 + f750ea9c, 2026-12-11; 1.2.48): the SCHEDULED runs of the jobs started through
# their own queue (the deploy's SIT_QUEUE_START: only the jobs the rights file switches on) - the same planner, each due run of
# the next 2 h as a delayed six-field start message on the job's queue (this job's Message Sender there, nothing else); the
# same high-water marks, so a re-run never plans a start twice, and the run id of (job, start) refuses a duplicate run
$qsPlanJobs = @(ConvertFrom-SitQueueStartList "$env:SIT_QUEUE_START")
if ($qsPlanJobs.Count) {
    try {
        $qp = Invoke-SitSharedRunPlanning -Account $acct -JobList $list -Auth $auth -QueueStartJobs $qsPlanJobs
        if ($qp.Jobs) { Write-SitLog "queue start: $($qp.Sent) scheduled run(s) of $($qp.Jobs) job(s) enqueued on their own queue for the next 2 h" OK }
        foreach ($f in $qp.Failed) { $failed++; Write-SitLog "queue start planning: $f" ERROR }
    } catch { $failed++; Write-SitLog "queue start planning: $($_.Exception.Message)" ERROR }
}

# ---- cloud job TRIGGERS follow the job list (portal schedule / activate / deactivate) and the UTC offset (DST) --------
# Only the trigger of a USER cloud job is changed (Schedule + cron, or Manual when deactivated / manual) - never its image,
# command, identity or environment, and never the watcher or the updater itself. Since 1.2.22 (Invardia ruling 2026-12-05)
# only the user cloud jobs this job holds a right on ($ownJobs); any other (caj-sit-dismiss-riskyuser) is skipped and keeps
# the trigger its deploy set.
$notMine = @($list.jobs | Where-Object { $_.runner -eq 'cloud' -and $_.containerJob -and $_.containerJob -notin 'caj-sit-watcher', 'caj-sit-updater' -and $_.containerJob -notin $ownJobs -and -not (Test-SitSharedRunnerJob $_) } | ForEach-Object containerJob | Sort-Object -Unique)
if ($notMine) { Write-SitLog "trigger sync: $($notMine -join ', ') - not this job's (separated by design); the deploy keeps its trigger" }
# QUEUE-START-1 (1.2.48): a job started through its own queue is EVENT-triggered by that queue (the deploy set it) - its trigger
# is never turned back into a cron or Manual here
$qsOn = @(ConvertFrom-SitQueueStartList "$env:SIT_QUEUE_START")
if (@($list.jobs | Where-Object { $_.containerJob -in $qsOn }).Count) { Write-SitLog "trigger sync: $($qsOn -join ', ') - started through its own queue (event-triggered by it); not synced" }
foreach ($j in @($list.jobs | Where-Object { $_.runner -eq 'cloud' -and $_.containerJob -and $_.containerJob -notin 'caj-sit-watcher', 'caj-sit-updater' -and $_.containerJob -in $ownJobs })) {
    if ($j.containerJob -in $qsOn) { continue }   # QUEUE-START-1: event-triggered by its own queue
    try {
        $jobPath = "$rgId/providers/Microsoft.App/jobs/$($j.containerJob)"
        $want = if ($j.enabled -and $j.schedule.type -ne 'manual') { @{ type = 'Schedule'; cron = (ConvertTo-SitUtcCron $j.schedule) } } else { @{ type = 'Manual'; cron = '' } }
        # framework ACA-WRITE-API-1: the GET and the trigger PATCH at 2025-01-01 (an older write drops a scale rule's identity)
        $def = Invoke-SitRest -Uri "$arm$jobPath`?api-version=2025-01-01" -Auth $auth
        $cfg = $def.properties.configuration
        $have = @{ type = "$($cfg.triggerType)"; cron = $(if ($cfg.triggerType -eq 'Schedule') { "$($cfg.scheduleTriggerConfig.cronExpression)" } else { '' }) }
        if ($have.type -eq $want.type -and $have.cron -eq $want.cron) { continue }
        $patch = @{ triggerType = $want.type }
        if ($want.type -eq 'Schedule') { $patch.scheduleTriggerConfig = @{ cronExpression = $want.cron; parallelism = 1; replicaCompletionCount = 1 } }
        else { $patch.manualTriggerConfig = @{ parallelism = 1; replicaCompletionCount = 1 } }
        Invoke-SitRest -Method PATCH -Uri "$arm$jobPath`?api-version=2025-01-01" -Auth $auth -Body @{ properties = @{ configuration = $patch } } | Out-Null
        $msg = "$($j.containerJob): trigger $($have.type) $($have.cron) -> $($want.type) $($want.cron) (UTC; job $($j.id) $(if ($j.enabled) { 'active' } else { 'inactive' }))"
        Audit 'job.cloudtrigger' $msg @{ Target = "job|$($j.id)"; Before = $have; After = $want }
        Write-SitLog $msg OK
    } catch { $failed++; Write-SitLog "$($j.id): trigger sync failed: $($_.Exception.Message)" ERROR }
}

# ---- the portal's availability (framework WEBAPP-ALWAYSON-APPLY-1 §12.4e + WEBAPP-ONDEMAND-1; owner 2026-12-04) -------
# A SuperAdmin's choice (sit.settings WebAppAlwaysOn, written by the portal only) is applied HERE, within one run (~15 min):
# ONE PATCH of ca-sit-web's min replicas (1 = 24x7, 0 = on demand) + the portal's SIT_WEBAPP_ALWAYSON + the tag, only when it
# differs, then read back (src/ScheduleIT/ScheduleIT.WebApp.ps1). Its right: Container Apps Contributor on ca-sit-web ALONE
# (decision 371a80f9). The web identity never patches its own app. A failure fails the run (never silent); the next run
# tries again. A 403 is "the right is not granted yet" (1.2.21 review K1: an install updated through the channel gets this
# code before the installer / base deploy grants the right): a WARN saying what to do, never a failed run. Every result is
# recorded in releases/webapp-state.json for the portal's availability card and the watcher's heartbeat (K2).
# AUDIT-1.1 (K3): the row's SetBy is the person whose choice is applied (the webapp.apply row's actor; the job = appliedBy),
# its SetUtc the setting.update row's correlation id.
try {
    # ONE stored setting (Invardia's ruling 2026-12-05): the row, else the app's tag, else on demand
    $waRow = if (Test-SitSqlStore) { @(Invoke-SitSql -Auth $auth -Query "SELECT Value AS v, SetBy AS setBy, CONVERT(char(19), SetUtc, 126) AS setAt FROM sit.settings WHERE Name = N'WebAppAlwaysOn'")[0] }
    $wa = Invoke-SitWebAppAlwaysOn -AppId "$rgId/providers/Microsoft.App/containerApps/ca-sit-web" -Setting $(if ($waRow) { "$($waRow.v)" } else { '' }) -Auth $auth -Audit ${function:Audit} `
        -SetBy $(if ($waRow) { "$($waRow.setBy)" } else { '' }) -Correlation $(if ($waRow) { Get-SitSettingCorrelation -Name 'WebAppAlwaysOn' -At "$($waRow.setAt)" } else { '' })
    foreach ($l in $wa.Lines) { Write-SitLog $l $(switch ($wa.Action) { 'failed' { 'ERROR' } 'not-granted' { 'WARN' } 'applied' { 'OK' } default { 'INFO' } }) }
    if ($wa.Action -eq 'failed') { $failed++ }
    # display state only: a failed write never fails the run
    # F2 M1: the live fact of this run's read; a run without a read keeps the recorded one ("the last fact stays")
    $waPrev = $null; try { $wp = Get-SitBlob -Account $acct -Container releases -Name 'webapp-state.json' -Auth $auth; if ($wp) { $waPrev = $wp.Content | ConvertFrom-Json } } catch { }
    try { Set-SitBlob -Account $acct -Container releases -Name 'webapp-state.json' -Content (New-SitWebAppState -Result $wa -Previous $waPrev | ConvertTo-Json -Compress) -Auth $auth | Out-Null }
    catch { Write-SitLog "webapp-state.json not written: $(("$_" -split "`n")[0])" WARN }
} catch { $failed++; Write-SitLog "web app: the portal's availability choice could not be read ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" ERROR }

# ---- the web app's sign-in layer for the heartbeat (framework HEARTBEAT-FIELDS SignIn / SEC-12, 1.2.33) -------------------
# Read from the RUNNING ca-sit-web (its containers + authConfigs/current) with the right this job already holds on it
# (Container Apps Contributor on ca-sit-web alone) and recorded in releases/signin-state.json; the watcher, which holds no
# ARM read, sends it as SignIn while the record is at most 48 h old. Telemetry only: a failed read or write never fails the
# run - the last record stays and ages out (src/ScheduleIT/ScheduleIT.WebApp.ps1 Read-SitSignInState).
# 1.2.34 (framework HEARTBEAT-FIELDS WebApp, WEBAPP-HEALTH-SIGNAL-1): the SAME record carries the web app's restarts (key
# webApp): the active revisions' replicas read through ARM with the same right (Read-SitWebAppHealth), counted against the
# previous record's restart counts; the watcher sends them while the read is at most 48 h old (ConvertTo-SitHeartbeatWebApp).
try {
    $si = Read-SitSignInState -AppId "$rgId/providers/Microsoft.App/containerApps/ca-sit-web" -Auth $auth
    Write-SitLog $si.Line $si.Level
    $siPrev = $null; try { $sp = Get-SitBlob -Account $acct -Container releases -Name 'signin-state.json' -Auth $auth; if ($sp -and $sp.Content) { $siPrev = $sp.Content | ConvertFrom-Json -AsHashtable } } catch { }
    $wh = Read-SitWebAppHealth -AppId "$rgId/providers/Microsoft.App/containerApps/ca-sit-web" -Previous $(if ($siPrev -and $siPrev.Contains('webApp')) { $siPrev.webApp }) -Auth $auth
    Write-SitLog $wh.Line $wh.Level
    # the sign-in part as read now, else as recorded (a failed sign-in read keeps its old time and ages out as before)
    # 1.2.35 review round 1 (B 5): only the web-app read succeeded and nothing is recorded yet = an EMPTY record that carries
    # webApp alone (the watcher leaves SignIn out of it: no sign-in fields)
    $siRec = Select-SitSignInRecord -SignIn $si.Record -Previous $siPrev -WebApp $wh.Record
    if ($siRec) {
        if ($wh.Record) { $siRec.webApp = $wh.Record } elseif ($siPrev -and $siPrev.Contains('webApp')) { $siRec.webApp = $siPrev.webApp }   # a failed read keeps the last one (it ages out)
        if ($si.Record -or $wh.Record) {
            try { Set-SitBlob -Account $acct -Container releases -Name 'signin-state.json' -Content ($siRec | ConvertTo-Json -Compress -Depth 6) -Auth $auth | Out-Null }
            catch { Write-SitLog "signin-state.json not written: $(("$_" -split "`n")[0])" WARN }
        }
    }
} catch { Write-SitLog "sign-in layer / web app restarts: not read ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }

# ---- the sign-in's allowed audiences (framework SECURITY-BASELINE-1 v2 point 2, Invardia 11bdd108b + e2f00080c; 1.2.44 l44b) --
# ca-sit-web's built-in sign-in allows ONLY api://<client id> (never the bare client id, an ID token's audience) unless the app
# registration issues v2 access tokens (requestedAccessTokenVersion 2: kept and reported). Converged here on every run with
# the rights this job already holds - Container Apps Contributor on ca-sit-web alone (authConfigs/current) and the read-only
# Graph Application.Read.All (the registration's api) - and read back (src/ScheduleIT/ScheduleIT.WebApp.ps1
# Invoke-SitWebAudience). A refused write is reported drift (WARN), never a failed run; a failed write / read-back fails it.
try {
    $wau = Invoke-SitWebAudience -AppId "$rgId/providers/Microsoft.App/containerApps/ca-sit-web" -Auth $auth -Audit ${function:Audit}
    Write-SitLog $wau.Line $wau.Level
    if ($wau.Action -eq 'failed' -and $wau.Level -eq 'ERROR') { $failed++ }
} catch { Write-SitLog "sign-in allowed audiences: not checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }

# ---- the customer trust layer (framework CUSTOMER-TRUST-LAYER-1 v5, opt-in; lane l40a, target 1.2.41; v5 lane l42d) ------
# OFF until Invardia support sets the install setting (Key Vault secret customer-trust-ca) with the customer through the
# Support app + support/Set-ScheduleITCustomerTrustCa.ps1. On every check: the setting read (ARM, Reader on the resource
# group) and the bundle read through the API (Key Vault Secrets User on that ONE secret, only while set - owner decision
# 1b081f4f); the VALUE-route parts kept in step - ca-sit-web (point 10) and this job itself (point 13: the self-heal path
# never depends on the secret it repairs) - whole PATCH, read back by SHA-256, with the rights the job already holds; a
# stored value byte-identical to the vault bundle is carried as it is, its expiry never re-checked (v5 point 14); while
# set (or it was), every app / job read into the shared helper's TrustLayer block. A read that is not ABSENT (403, 429,
# 5xx, SubscriptionNotFound, ResourceGroupNotFound, the vault gone) changes nothing and is recorded as state 'unreadable' +
# reason. Only an ABSENT secret (SecretNotFound / ResourceNotFound, helper 1.0.4) is taken off what still carries it, with
# the rights this job already holds and no right removed: with the setup script's removal marker a readable off, without
# it "deleted outside setup" until no part carries it and no read right is left on the item (v5 points 15 / 16).
# Recorded in releases/trust-state.json (NEVER the PEM) for the portal's read-only card, the watcher's expiry mails and - once
# Invardia says live - the heartbeat. A failure is a WARN, never a failed run; the next check tries again.
$script:SitTrustCheckMaxSec = 75
try {
    $tPrev = $null; try { $tp = Get-SitBlob -Account $acct -Container releases -Name (Get-SitTrustStateBlobName) -Auth $auth; if ($tp -and $tp.Content) { $tPrev = $tp.Content | ConvertFrom-Json } } catch { }
    # 1.2.41 review B-L2 (lane l42c): the check's OWN time cap - 75 s - so a slow ARM day never spends the Retry-After budget
    # of the Invardia calls below (Get-SitRetryBudget). A capped check writes no record: the last complete one stays.
    $tc = Invoke-SitTrustCheck -ResourceGroupId $rgId -VaultName "$kv" -Names (Get-SitTrustResourceNames -DeployedJobs "$env:SIT_DEPLOYED_JOBS") -Auth $auth -Audit ${function:Audit} -Previous $tPrev -MaxSec $script:SitTrustCheckMaxSec
    foreach ($l in $tc.Lines) { Write-SitLog $l.Text $l.Level }
    if ($tc.Capped) { throw 'stopped at its time cap - the last complete record stays' }
    try { Set-SitBlob -Account $acct -Container releases -Name (Get-SitTrustStateBlobName) -Content ($tc.Record | ConvertTo-Json -Compress -Depth 6) -Auth $auth | Out-Null }
    catch { Write-SitLog "trust-state.json not written: $(("$_" -split "`n")[0])" WARN }
} catch { Write-SitLog "customer trust layer: not checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }

# ---- the SQL audit (framework SECURITY-BASELINE-1 §12.23 P8; owner 2026-12-05 "Approve (Recommended)", 1.2.22) -------------
# The SAME converge the deploy runs (src/ScheduleIT/ScheduleIT.SqlAudit.ps1): the 10 groups to the install's Log Analytics
# workspace and the principal-AND-action predicate that leaves out only the batch / RPC-completed traffic of id-sit-web,
# id-sit-watcher, the package runners and the host agents - every rights change of theirs stays audited. The identities come
# from the deploy (SIT_IDENTITY_NAMES). The host agents (security review B2, 1.2.22) are ONLY the host users the signed
# sit.usp_SetHostUser made - its own record sit.host_users, which no role may write - plus the install's fixed server
# (SIT_HOST_APPID); never a hosts row, which every server may write. Any id in the keep list (SIT_KEEP_AUDITED: the deploy
# principal, the SQL Entra admin, the Support app; this job; every install identity) is never left out. ONE PUT only when
# something differs (every other field carried back), read back, audited (sqlaudit.apply). Its right: the custom role
# ScheduleIT SQL Audit Writer on this server alone (rights file '<sql>'). A 403 is "not granted yet": a WARN and a state,
# never a failed run. A customer's own audit target (SIT_SQL_AUDIT_CUSTOMER_TARGET from the deploy, where this job cannot
# read master's diagnostic settings) = nothing written, customer-target. The 90-day table retention stays with the deploy
# (this job holds no right on the workspace). releases/sqlaudit-state.json = the portal's state.
try {
    $sqlAudit = $null; $leftOut = @(); $refused = @()
    if (-not (Test-SitSqlStore) -or "$env:SIT_SQL" -notmatch '^([a-z0-9-]+)\.database\.windows\.net/') { $sqlAudit = [pscustomobject]@{ Action = 'not-sql'; Lines = @('SQL audit: this install keeps its data in Storage - no SQL audit to keep') } }
    else {
        $srvName = ([regex]::Match("$env:SIT_SQL", '^([a-z0-9-]+)\.database\.windows\.net/')).Groups[1].Value
        $tidA = if ("$env:SIT_TENANT_ID" -match '^[0-9a-fA-F-]{36}$') { "$env:SIT_TENANT_ID" } else { Get-SitTokenTenant (Get-SitAccessToken -Resource Storage -Auth $auth) }
        if (-not $installIds.Count) { Write-SitLog 'SQL audit: this job does not know the install''s identities yet (SIT_IDENTITY_NAMES: run deploy/Deploy-SitCloudJobs.ps1) - only the host agents are left out, everything else stays audited' WARN }
        # the host users the signed procedure made (its own record); a schema without it yet = no host left out (more audit)
        $hostIds = @(try { Invoke-SitSql -Auth $auth -Query 'SELECT Name AS name, LOWER(CONVERT(nvarchar(36), AppId)) AS appId FROM sit.host_users' }
            catch { Write-SitLog "SQL audit: the host-user record could not be read ($(("$_" -split "`n")[0])) - no server is left out this run" WARN })
        $hostIds = @(Get-SitAuditHosts -Enrolled $hostIds -FixedHostAppId "$env:SIT_HOST_APPID")
        $lo = Get-SitSqlAuditLeftOut -Identities $installIds -Hosts $hostIds -KeepAudited $keepAudited -TenantId $tidA
        $leftOut = @($lo.Names); $refused = @($lo.Refused)
        foreach ($r in $refused) { Write-SitLog "SQL audit: host $r - it stays fully audited" WARN }
        $sqlAudit = Invoke-SitSqlAuditConverge -ServerId "$rgId/providers/Microsoft.Sql/servers/$srvName" -Principals $lo.Principals -Names $lo.Names -Auth $auth -Audit ${function:Audit} -KnownCustomerTarget "$env:SIT_SQL_AUDIT_CUSTOMER_TARGET"
    }
    foreach ($l in $sqlAudit.Lines) { Write-SitLog $l $(switch ($sqlAudit.Action) { 'failed' { 'ERROR' } { $_ -in 'not-granted', 'customer-target' } { 'WARN' } 'applied' { 'OK' } default { 'INFO' } }) }
    if ($sqlAudit.Action -eq 'failed') { $failed++ }
    try { Set-SitBlob -Account $acct -Container releases -Name 'sqlaudit-state.json' -Content (New-SitSqlAuditState -Result $sqlAudit -LeftOut $leftOut -Refused $refused | ConvertTo-Json -Compress) -Auth $auth | Out-Null }
    catch { Write-SitLog "sqlaudit-state.json not written: $(("$_" -split "`n")[0])" WARN }
} catch { $failed++; Write-SitLog "SQL audit: could not be checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" ERROR }

# ---- every job's run limit (framework JOB-RUN-LIMIT §12.24: "every update raises an existing job to it"; owner 2026-12-05
# "Approve (Recommended)", 1.2.22) -------------------------------------------------------------------------------------------
# This job's OWN jobs (caj-sit-updater, -events, -intune-check, -pkg-proof: Invardia ruling 2026-12-05): replicaTimeout
# 604800 s (raised when lower) and replicaRetryLimit 0, ONE configuration PATCH only when it differs, read back, audited
# (job.runlimit). Never the image, command, identity, environment or trigger. Every other caj-sit-* is separated by design
# (DESIGN "Security": the deploy and the image patch keep theirs). A 403 = not granted yet: a WARN, never a failed run.
try {
    # at most 60 s per changed job (the run has 10 min; every job has had 604800 s since the 1.2.21 deploy, so a change is rare)
    # 1.2.29: only the jobs THIS install deploys (the deploy's record SIT_DEPLOYED_JOBS; a customer never has the vendor-only ones)
    $rlJobs = @(Select-SitInstallJobs -Jobs @(Get-SitRunLimitJobs -Rights $rights) -Deployed "$env:SIT_DEPLOYED_JOBS" -Customer ([bool]"$env:SIT_CHANNEL".Trim()))
    $rl = Invoke-SitJobRunLimit -ResourceGroupId $rgId -Jobs $rlJobs -Auth $auth -Audit ${function:Audit} -WaitSeconds 60
    foreach ($x in $rl.Results) { if ($x.Action -ne 'none') { Write-SitLog $x.Line $(switch ($x.Action) { 'failed' { 'ERROR' } 'not-granted' { 'WARN' } 'applied' { 'OK' } default { 'INFO' } }) } }
    if ($rl.Failed) { $failed++ }
    try { Set-SitBlob -Account $acct -Container releases -Name 'runlimit-state.json' -Content (New-SitRunLimitState -Result $rl | ConvertTo-Json -Compress -Depth 5) -Auth $auth | Out-Null }
    catch { Write-SitLog "runlimit-state.json not written: $(("$_" -split "`n")[0])" WARN }
} catch { $failed++; Write-SitLog "run limit: could not be checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" ERROR }

# ---- the mail-send runner's one-mailbox scope, checked DAILY (framework ONE-SENDER-1 point 5, Invardia ruling 2026-12-05) ----
# Once a day this job asks caj-sit-pkg-mail-send - when the deploy deployed it (SIT_PKG_MAILSEND=1; this job holds no right
# on the runner job to look: the package runners are separated by design, Invardia 2026-12-05) - for its scope check: ONE
# message on sit-pkg-mail-send (its existing Message Sender right; no new right). The runner makes the two never-delivered
# test sends with ITS OWN identity and writes the result to the logs container; the watcher reports it
# (src/ScheduleIT/ScheduleIT.MailSendScope.ps1).
try {
    if (Test-SitMailSendDeployed "$env:SIT_PKG_MAILSEND") {
        $rdJ = { param($n) $b = Get-SitBlob -Account $acct -Container logs -Name $n -Auth $auth; if ($b) { $b.Content | ConvertFrom-Json } }
        $last = & $rdJ '_scope/mail-send.json'; $ask = & $rdJ '_scope/mail-send.ask.json'
        if (Test-SitMailSendProbeDue -Last $last -Ask $ask) {
            $probeMb = if (Test-SitSqlStore) { "$(@(Invoke-SitSql -Auth $auth -Query "SELECT Value AS v FROM sit.settings WHERE Name = N'MailScopeProbe'")[0].v)".Trim() } else { '' }
            $m = New-SitMailSendProbeMessage -Probe $probeMb
            Send-SitQueueMessage -Account $acct -Queue 'sit-pkg-mail-send' -Text (ConvertTo-SitQueueText $m) -Auth $auth | Out-Null
            Set-SitBlob -Account $acct -Container logs -Name '_scope/mail-send.ask.json' -Content ([ordered]@{ atUtc = $m.askedUtc; probe = $m.probe } | ConvertTo-Json -Compress) -Auth $auth | Out-Null
            Write-SitLog 'mail-send scope: the daily check asked of caj-sit-pkg-mail-send' OK
        }
    }
} catch { Write-SitLog "mail-send scope: the daily check could not be asked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }

# ---- the identities' live rights, the Key Vault and the SQL admin group, checked EVERY RUN (1.2.38; daily 1.2.33-1.2.37; owner decisions ebf4ff4a +
# eaf4ff4a, 2026-12-08: Reader on the resource group, Graph Application.Read.All + GroupMember.Read.All - read only) -------
# Framework RIGHTS-1.8 (every ScheduleIT identity's live Azure + Graph rights against the install's rights file),
# SECURITY-BASELINE-1 / SECURE-WEB-1 point 4 (a Never right on an internet-facing identity = a SECURITY finding; this job
# never removes one), ALIGN-AUTO-ALL SEC-10 (purge protection; secrets only in Key Vault) and SQL-ADMIN-GROUP G5a (the
# admin group's members). GET calls only (src/ScheduleIT/ScheduleIT.LiveRights.ps1); the result goes to
# releases/live-rights-state.json, which the watcher reports (heartbeat setupSteps; the setup report). Every run (every 15 min)
# since 1.2.38 (framework RIGHTS-1.8 "every updater run"). A customer install gets the rights at its next installer
# run: until then a 403 is reported as the right missing - never a failed run; nothing here ever fails the run.
# B-L2 (lane l39d): the read's own time cap - 120 s. The run limit is 10 min (SIT_TIMEOUT_MIN); Get-SitRetryBudget keeps a
# 180 s reserve and gives the Invardia calls at most 240 s, which leaves ~180 s for everything before them - the rights read
# may take 120 s of that (a normal read is a few dozen GET calls, well under it).
$script:SitLiveRightsMaxSec = 120
try {
    # 1.2.35 LIVE-RIGHTS-VENDOR-FILE: the VENDOR's install (no SIT_CHANNEL - it is set for every customer install, pro or
    # community) is judged against the FULL rights file (its vendor-only roles, the 'customer installs' marks); a release
    # package carries only the shipped copy, so the vendor's comes from its image (/app). A customer: the release's file first.
    $lrCustomer = [bool]"$env:SIT_CHANNEL".Trim()
    $liveRightsFile = Get-SitRightsFilePath -ReleaseRoot (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Vendor:(-not $lrCustomer)
    $rightsText = Get-Content -LiteralPath $liveRightsFile -Raw
    $liveRights = $rightsText | ConvertFrom-Json
    # 1.2.37 (LIVE-RIGHTS-VENDOR-FILE m6): the vendor's full file from /app can be OLDER than the release (a code-only update, a
    # failed image build) - every right the RELEASE's own copy lists that it lacks is added (Merge-SitReleaseRights), and the
    # check says which file it used. The release's text joins the hash, so a new release re-checks at once.
    $lrRelFile = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'sit-identity-rights.json'
    $lrUsed = "rights check: judged against $liveRightsFile"; $lrUsedLevel = 'INFO'
    if (-not $lrCustomer -and $liveRightsFile -ne $lrRelFile -and (Test-Path -LiteralPath $lrRelFile -PathType Leaf)) {
        $lrRelText = Get-Content -LiteralPath $lrRelFile -Raw
        $lrMerge = Merge-SitReleaseRights -Full $liveRights -Release ($lrRelText | ConvertFrom-Json)
        if ($lrMerge.Same) { $lrUsed += " (the full file; it lists every right of the release's copy $lrRelFile)" }
        else {
            $liveRights = $lrMerge.Rights; $rightsText += "`n" + $lrRelText; $lrUsedLevel = 'WARN'
            $lrUsed += " + $($lrMerge.Added.Count) right(s) from the release's copy $lrRelFile that the full file lacks (it is older than the release): $(@($lrMerge.Added | Select-Object -First 5) -join '; ')$(if ($lrMerge.Added.Count -gt 5) { '; ...' })"
        }
    }
    $rightsHash = Get-SitRightsHash $rightsText
    $lrPrev = $null; try { $lb = Get-SitBlob -Account $acct -Container releases -Name 'live-rights-state.json' -Auth $auth; if ($lb) { $lrPrev = $lb.Content | ConvertFrom-Json } } catch { }
    # 1.2.38 RIGHTS-1.8 (Invardia 2026-12-09: a daily read plus a read on change is not enough - a right removed by hand
    # between days must show): read on EVERY run, GET only. The record is overwritten every run (fixed size, no history);
    # the full log lines (and a SECURITY finding's ACTION REQ) only on a changed result or 24 h after the last full report
    # (Get-SitLiveRightsReport) - else one summary line, so the log and the finding mails do not grow per run.
    $lr = Invoke-SitLiveRightsRead -ResourceGroupId $rgId -Rights $liveRights -RightsHash $rightsHash -Customer:$lrCustomer -VaultName "$kv" `
        -SqlServerName $(if ("$env:SIT_SQL" -match '^([a-z0-9-]+)\.database\.windows\.net/') { $Matches[1] } else { '' }) -NoSql:(-not (Test-SitSqlStore)) `
        -IdentityNames $installIds -InstallAppIds @(ConvertFrom-SitKeepAudited "$env:SIT_KEEP_AUDITED") -Auth $auth -MaxSec $script:SitLiveRightsMaxSec
    # 1.2.38 review B-L2 (lane l39d): the read has its OWN time cap ($script:SitLiveRightsMaxSec), so a slow read never spends
    # the Retry-After budget of the Invardia calls below (Get-SitRetryBudget is what is left of the run limit). A capped read
    # keeps the last complete record (no 'not read' identities reported for a read that was only cut short).
    if ($lr.Capped -and $lrPrev) { foreach ($l in @($lr.Lines | Where-Object { $_.Text -match 'time cap' })) { Write-SitLog $l.Text $l.Level }; throw 'stopped at its time cap - the last complete result stays' }
    $lrRep = Get-SitLiveRightsReport -Read $lr -Previous $lrPrev
    if ($lrRep.Full) {
        Write-SitLog $lrUsed $lrUsedLevel
        if (-not $lrCustomer -and -not (Test-SitFullRights $liveRights)) { Write-SitLog 'rights check: the full rights file was not found (no vendor-only roles in the release or the image) - judged against the shipped copy; its customer-only rows may show as missing' WARN }
    }
    foreach ($l in $lrRep.Lines) { Write-SitLog $l.Text $l.Level }
    Set-SitBlob -Account $acct -Container releases -Name 'live-rights-state.json' -Content ($lrRep.State | ConvertTo-Json -Depth 8 -Compress) -Auth $auth | Out-Null
} catch { Write-SitLog "rights check: not done this run ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }

# ---- releases from Invardia's Pro channel (SIT-PRO-CHANNEL; owner 2026-11-27 "Like the Pro products"; Invardia 2026-11-29) --
# Every run: POST /api/updates/scheduleit/manifest with the install key + the licence (both in the install's own vault).
# 204 = nothing newer for this install's ring. 200 = a signed manifest: verified with the PINNED update key, a sequence
# above the applied one, no manual step; the archive downloaded by its 15-minute link and checked (SHA-256, size); then
# into 'releases': the archive, its two inner zips, and the pointers WITH the signed manifest, which the cloud runner and
# the agent verify again before they install. The agent goes to the canary pointer first (latest-canary.json); every
# server gets it when the canary has checked in on it (deploy/Publish-SitAgentPackage.ps1).
# the install's vault: SIT_KEYVAULT, else kv-sit-<t> from the storage account stsit<t> (the same <t>, framework §5.5) -
# so the first pull needs no redeploy of this job
$kv = if ($env:SIT_KEYVAULT) { $env:SIT_KEYVAULT } elseif ("$acct" -match '^stsit([0-9a-f]{6})$') { "kv-sit-$($Matches[1])" }
# the RING (framework RING-AUTHORITY-1, owner 2026-11-30 "Invardia's record (Recommended)"; replaces UPDATE-1.7's "set in
# the product"): a Pro install asks POST /head WITHOUT a ring and pulls exactly the ring Invardia's record names
# (Resolve-SitUpdateRing). The install's OWN ring (SIT_RING, from the resource-group tag 'ring', Deploy-SitCloudJobs) is used
# only when Invardia cannot be reached (network / timeout / 5xx), on 409 noRingOnRecord, or on an old server's 422 ring - never
# on a 401 / 403. The Community channel (anonymous, out of scope of the rule) keeps the own ring. The effective ring and its
# source go to releases/ring-state.json: the heartbeat's Ring + Update.ringSource, the portal header. No ring = no pull.
$updSource = 'invardia'
# RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h): with images following, a CODE release is STAGED by the pull (its pointers wait for
# the images' proof) and its schema step runs first - the staged release's deploy/sql, expand-only (Test-SitExpandOnlySql in the
# pull), through the same procedure as the run-start step; a failed or refused step stages nothing (the next run tries again)
$followArgs = @{}
if ($imgFollow) {
    $followArgs = @{ ImagesFollow = $true; SchemaStep = {
            param($Dir)
            if (-not (Test-SitSqlStore)) { return }
            if (-not (Test-Path -LiteralPath (Join-Path $Dir 'grants.json') -PathType Leaf)) { throw 'the staged release has no deploy/sql/grants.json - its schema step cannot run' }
            if (-not @(Invoke-SitSql -Auth $auth -Query "SELECT OBJECT_ID('sit.usp_ApplyGrant') AS id")[0].id) { throw 'sit.usp_ApplyGrant is not there yet (the installer applies deploy/sql/003) - the staged release waits for it' }
            $s = Update-SitSchema -SqlDir $Dir -Auth $auth
            Write-SitLog "schema of the staged release (expand-only, before its images move): $s" OK
        } }
}
# UPDATE-RETRY-AFTER-1 + RING-AUTHORITY-1 4(c): from here every Invardia call (licence knock / pull / key claim, the ring call,
# the signal, the manifest, the archive, the Community channel) waits through a 503 / 429 (Retry-After, 3 attempts); the waits
# of this run share ONE budget that fits in its run limit (SIT_TIMEOUT_MIN, a reserve kept for the steps after it; at most
# 240 s), so the run never outlives its limit. Once Invardia stayed busy the check ENDS: no further Invardia call, no own
# ring, no pull - the run says 'waiting' and is not failed; the next 15-minute run asks again.
Reset-SitInvardiaRetry -BudgetSec (Get-SitRetryBudget -LimitMin ([int]("$env:SIT_TIMEOUT_MIN" -replace '[^0-9]', '' -replace '^$', '10')) -StartedUtc $runStartUtc)
if ($kv) {
    # UPDATE-1.1: the update SOURCE follows the edition - the Pro channel with the install key + licence, else the signed
    # Community channel (anonymous). An opt-in install key alone never makes the Pro channel the source.
    # Only a secret that does not exist counts as missing; any other read error keeps the Pro channel (a passing vault
    # error must never switch a Pro install to the Community channel).
    $readOrEmpty = { param($n) try { "$(Get-SitKeyVaultSecret -VaultName $kv -Name $n -Auth $auth)" } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } } }
    $updWaiting = $false
    # ENV-NAME-MASTER (framework 8.14): Invardia's name for this environment, read on every tick with the install key and
    # kept in releases/environment.json; Invardia down = the last good value stays; no key yet = the configured name
    try {
        $ek = "$(& $readOrEmpty 'invardia-install-key')".Trim()
        if ($ek -and $ek -ne 'not-issued') { $er = Update-SitEnvironmentCache -Account $acct -Key $ek -Auth $auth; Write-SitLog $er.Why $(if ($er.Updated) { 'OK' } else { 'WARN' }) }
    } catch { Write-SitLog "environment name: $(Hide-SitInstallKey ($_.Exception.Message -split "`n")[0]) - the last good value stays" WARN }
    finally { $ek = $null }
    # a Pro CUSTOMER install (SIT_CHANNEL pro, SIT-CUSTOMER-INSTALL-1): knock for its licence, pull it once approved, claim
    # its install key into its own vault (the UPLINK every Pro product runs). A real key already there = never claimed again;
    # 1.2.31 (p): the licence is still renewed / re-issued when due (Invoke-SitLicenceRenewal: 'renewed' / 'superseded <old>-><new>'
    # re-publishes the edition below)
    if ("$env:SIT_CHANNEL" -eq 'pro') {
        $kr = ''
        try {
            $tidK = Get-SitTokenTenant (Get-SitAccessToken -Resource Storage -Auth $auth)
            if ("$env:SIT_INSTALL_ID" -notmatch '^[0-9a-fA-F-]{36}$' -or -not $tidK) { throw 'no install id (SIT_INSTALL_ID) or tenant - run deploy/Deploy-SitCloudJobs.ps1' }
            # LICENCE-REQUEST (1.2.48): a rejected request is asked again ONLY after a person's new request - the sit.settings
            # row LicenceRequestAgain (its time + who; SELECT on sit.settings is the updater's existing grant). Unreadable = no request.
            $lra = $null
            if (Test-SitSqlStore) {
                try { $lra = ConvertFrom-SitLicenceRequestRow (@(Invoke-SitSql -Auth $auth -Query "SELECT SetBy AS setBy, CONVERT(char(19), SetUtc, 126) AS setAt FROM sit.settings WHERE Name = N'LicenceRequestAgain'")[0]) }
                catch { Write-SitLog "licence: a person's new licence request could not be read ($(("$($_.Exception.Message)" -split "`n")[0])) - a rejection stays" WARN }
            }
            $kr = Invoke-SitLicenceKnock -Account $acct -VaultName $kv -TenantId $tidK -InstallId $env:SIT_INSTALL_ID -Version "$env:SIT_PRODUCT_VERSION" -Auth $auth -Audit ${function:Audit} `
                -RequestAgainUtc $(if ($lra) { $lra.At } else { $null }) -RequestAgainBy $(if ($lra) { $lra.By } else { '' })
            if ($kr -ne 'has-key') { Write-SitLog "licence / install key: $kr" }
        } catch { $failed++; if (-not $kr) { $kr = 'failed' }; Write-SitLog "licence / install key: $(Hide-SitInstallKey ($_.Exception.Message -split "`n")[0])" ERROR }
        # 1.2.31 (h): the edition was published FIRST (above); a knock that claimed the key or stored the licence changes it,
        # so it is published AGAIN in this run - never 'community' / waiting for another 15 min (Test-SitEditionRepublish)
        if (Test-SitEditionRepublish -Knock $kr -Published $ed) {
            try {
                $before = if ($ed) { "$($ed.edition)/$($ed.status)" } else { 'none' }
                $ed = Publish-SitEdition -Account $acct -VaultName $kv -Auth $auth
                if ("$($ed.edition)/$($ed.status)" -ne $before) { Write-SitLog "edition: re-published after the licence knock ($kr): $before -> $($ed.edition)/$($ed.status)$(if ($ed.validTo) { ", valid to $($ed.validTo)" })" OK }
            } catch { $failed++; Write-SitLog "edition (after the licence knock): $(($_.Exception.Message -split "`n")[0])" ERROR }
        }
        # support access (SUPPORT-ACCESS-1, SECAUDIT-1a 4b; part D 1.2.18): the updater is the ONE writer of the customer's
        # level - read from Invardia with this install's own key, applied through the signed procedures. Unreachable = the
        # last level stays. Then the sweep: whatever is past its time is closed, also when Invardia cannot be reached.
        if (Test-SitSqlStore) {
            try {
                $keyS = "$(& $readOrEmpty 'invardia-install-key')".Trim()
                # UPDATE-RETRY-AFTER-1: Invardia said busy earlier in this run - not asked again; the last level stays
                if ((Get-SitInvardiaRetryState).Busy) { Write-SitLog "support: not asked - $((Get-SitInvardiaRetryState).Busy); the last level stays" WARN }
                elseif ($keyS -and $keyS -ne 'not-issued') {
                    Write-SitLog (Invoke-SitSupportConsent -Key $keyS -Auth $auth) OK
                    # what the portal shows (1.2.19, Invardia's ruling): the level and the session, non-secret, in the releases
                    # container the portal already reads - written only after the level was applied
                    if (Get-SitLastSupportState) { Set-SitBlob -Account $acct -Container releases -Name 'support-state.json' -Content (Get-SitLastSupportState | ConvertTo-Json -Compress) -Auth $auth | Out-Null }
                }
                else { Write-SitLog 'support: no install key yet - the level set at install stays' }
            } catch { Write-SitLog "support: $(Hide-SitInstallKey ($_.Exception.Message -split "`n")[0]) - the last level stays" WARN }
            finally {
                $keyS = $null
                try { Invoke-SitSql -NonQuery -Auth $auth -Query 'EXEC sitsupport.usp_SupportClose @how = @how' -Parameters @{ how = 'expiry' } | Out-Null }
                catch { $failed++; Write-SitLog "support sweep: $(($_.Exception.Message -split "`n")[0])" ERROR }
            }
        }
    }
    try {
        $kT = & $readOrEmpty 'invardia-install-key'; $lT = Read-SitLicenceText -VaultName $kv -Account $acct -Auth $auth -Channel "$env:SIT_CHANNEL"
        $updSource = Get-SitUpdateSource -InstallKey $kT -LicenceText $lT
        # INSTALL-1 (owner 2026-12-01): a Pro install with its key but no licence yet waits on the PRO source - no pull, no
        # failure, no silent Community fallback. The knock above brings the licence and the key (12.6b, 1.2.18).
        $updWaiting = Test-SitWaitingForLicence -InstallKey $kT -LicenceText $lT
        # a Pro customer install never falls back to the Community channel while it has no key: it waits (INSTALL-1)
        if ("$env:SIT_CHANNEL" -eq 'pro' -and $updSource -eq 'community') { $updSource = 'invardia'; $updWaiting = $true }
        $kT = $null; $lT = $null
    } catch { $updSource = 'invardia'; Write-SitLog "update source: the vault could not be read ($(($_.Exception.Message -split "`n")[0])) - the Pro channel is kept" WARN }
}
if ($kv -and $updSource -eq 'community') {
    # a Community install: Invardia's signed Community channel (its API by default; SIT_COMMUNITY_CHANNEL may point at the
    # mirror's channel.json), rings 2 / 3, its OWN ring (anonymous: RING-AUTHORITY-1 point 1 leaves it out)
    if ("$env:SIT_RING" -notmatch '^[0-3]$') { $failed++; Write-SitLog 'Community channel: no ring set (SIT_RING 0-3) - this install gets no updates; run deploy/Deploy-SitCloudJobs.ps1' ERROR }
    else {
        try {
            try { Save-SitRingState -Account $acct -Ring ([int]$env:SIT_RING) -RingSource own -Why 'the Community channel takes the install''s own ring' -Auth $auth } catch { Write-SitLog "ring-state.json not written: $(("$_" -split "`n")[0])" WARN }
            if ($imgFollow) { Invoke-SitProPull -Source community -CommunityUrl (Get-SitCommunityChannel "$env:SIT_COMMUNITY_CHANNEL") -Account $acct -VaultName $kv -Ring ([int]$env:SIT_RING) @followArgs -Auth $auth -Audit ${function:Audit} | Out-Null }
            else { Invoke-SitProPull -Source community -CommunityUrl (Get-SitCommunityChannel "$env:SIT_COMMUNITY_CHANNEL") -Account $acct -VaultName $kv -Ring ([int]$env:SIT_RING) -Auth $auth -Audit ${function:Audit} | Out-Null }
        } catch { $failed++; Write-SitLog "Community channel: $($_.Exception.Message)" ERROR }
    }
}
elseif ($kv -and $updWaiting) { Write-SitLog 'Pro channel: ScheduleIT Pro - waiting for its licence; updates and Pro features start when it arrives' WARN }
elseif ($kv) {
    try {
        # RING-AUTHORITY-1: the ring first - Invardia's record, the own ring only as the rule's fallback. A refusal (401 / 403)
        # or no ring at all fails the run here: nothing is pulled. The key and the licence never reach a log.
        $kH = "$(Get-SitKeyVaultSecret -VaultName $kv -Name 'invardia-install-key' -Auth $auth)".Trim()
        if (-not $kH -or $kH -eq 'not-issued') { throw "no install key in $kv/invardia-install-key - this install gets no updates (Invardia issues it)" }
        $lH = Read-SitLicenceText -VaultName $kv -Account $acct -Auth $auth -Channel "$env:SIT_CHANNEL"
        if (-not $lH.Trim() -or $lH.Trim() -eq 'not-issued') { throw "no licence in $kv/invardia-licence - this install gets no updates (Invardia issues it)" }
        try { $rs = Resolve-SitUpdateRing -Key $kH -LicenceText $lH -OwnRing "$env:SIT_RING" -InstallId "$env:SIT_INSTALL_ID" } finally { $kH = $null; $lH = $null }
        # RING-AUTHORITY-1 4(c) + UPDATE-RETRY-AFTER-1: Invardia stayed busy (503 / 429) - the check ENDS: no own ring, no
        # ring-state change, no signal, no manifest pull. State 'waiting', not a failure; the next run asks again. The heartbeat
        # adds no value of its own: 'waiting' is not in lastUpdaterResult's closed list (a value outside it drops the whole Update)
        if ($rs.State -eq 'waiting') { Write-SitLog "Pro channel: waiting - $($rs.Why)" WARN }
        else {
            $ring = $rs.Ring
            # display state only: a failed write never stops the update (1.2.20 review H, L5)
            try { Save-SitRingState -Account $acct -Ring $ring -RingSource $rs.RingSource -Why $rs.Why -Auth $auth } catch { Write-SitLog "ring-state.json not written: $(("$_" -split "`n")[0])" WARN }
            Write-SitLog "Pro channel: ring $ring ($($rs.RingSource): $($rs.Why))" $(if ($rs.RingSource -eq 'record') { 'OK' } else { 'WARN' })
            # "Update now" (UPDATE-NOW): Invardia's LIVE signal, read fresh every run. A forced update is attempted only while
            # that signal is forced (a cancel or expiry at Invardia ends it), once per run, at most 4 attempts for one signal;
            # a finished one (final) is not repeated. Everything else is the normal pull. The report is the watcher's next
            # heartbeat (releases/update-state.json).
            $sig = $null
            try { $sig = Get-SitUpdateSignal -Key "$(Get-SitKeyVaultSecret -VaultName $kv -Name 'invardia-install-key' -Auth $auth)".Trim() }
            catch { $failed++; Write-SitLog "update signal: $($_.Exception.Message)" ERROR }
            $force = $null; $attempt = 1
            if ($sig -and $sig.PSObject.Properties['force'] -and $sig.force -eq $true -and "$($sig.scope)" -eq 'environment') {
                $id = "$($sig.raisedAt)|$($sig.version)"
                $u = $null; try { $ub = Get-SitBlob -Account $acct -Container releases -Name 'update-state.json' -Auth $auth; if ($ub) { $u = $ub.Content | ConvertFrom-Json } } catch { }
                if ($u -and "$($u.id)" -eq $id -and $u.final) { Write-SitLog "update now: the forced update to $($sig.version) is done ($($u.lastResult): $($u.reason)) - the normal pull" }
                else { $force = $sig; if ($u -and "$($u.id)" -eq $id) { $attempt = [int]$u.attempt + 1 } }
            }
            if ($force) {
                $fr = Invoke-SitForcedUpdate -Account $acct -VaultName $kv -Ring $ring -Signal $force -Attempt $attempt -ResourceGroupId $rgId -JobList $list -Auth $auth -Audit ${function:Audit} -OwnJobs $ownJobs
                if ($fr.lastResult -ne 'updated' -and $fr.final) { $failed++ }
            } else {
                if ($sig) { Write-SitLog "update now: $($sig.version) asked by $($sig.by) ($($sig.scope)) - pulling now" }
                # RING0-REAL-IMAGES-1 (c): with images following, a code release is STAGED (its pointers wait for the images' proof)
                if ($imgFollow) { Invoke-SitProPull -Account $acct -VaultName $kv -Ring $ring @followArgs -Auth $auth -Audit ${function:Audit} | Out-Null }
                else { Invoke-SitProPull -Account $acct -VaultName $kv -Ring $ring -Auth $auth -Audit ${function:Audit} | Out-Null }
            }
        }
    } catch { $failed++; Write-SitLog "Pro channel: $($_.Exception.Message)" ERROR }
} else { $failed++; Write-SitLog 'Pro channel: no vault known (SIT_KEYVAULT) - this install gets no updates' ERROR }
# PRIVATE-SUPPORT-READ-1 point 13 (v3; PSR-2, lane l48k): the support-query identity's object id registered with Invardia -
# PUT /api/support/sit/query-identity on the install key + install id of the ring call. Only while the read path is on
# (caj-sit-support-query and id-sit-support-read exist); the oid read with this job's EXISTING Reader on its own resource
# group (owner decision ebf4ff4a, no new right); due when it changed (a re-made identity, IDENTITY-MOVE-1) or 24 h after the
# last 200 (releases/support-query-identity.json). The install key is read only when a call is due. A non-2xx = one WARN
# line, retried next run - never a failed run; 503 / 429 per UPDATE-RETRY-AFTER-1 (a busy Invardia earlier in this run =
# not asked).
if ($kv) {
    try {
        $sqReg = Invoke-SitSupportQueryRegistration -Account $acct -ResourceGroupId $rgId -InstallId "$env:SIT_INSTALL_ID" -Auth $auth `
            -ReadKey { "$(Get-SitKeyVaultSecret -VaultName $kv -Name 'invardia-install-key' -Auth $auth)" }
        if ($sqReg.Text) { Write-SitLog $sqReg.Text $sqReg.Level }
    } catch { Write-SitLog "support-query identity: not registered this run ($(Hide-SitInstallKey ("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }
}
# 1.2.38 review A-L2 (lane l39d): the runs in a row whose check ended 'waiting' because Invardia stayed busy - an ALERT line
# past 8 runs (2 h; Step-SitBusyStreak says why 8), the streak kept in releases/invardia-busy.json. Never fails the run.
try {
    $bsPrev = $null; try { $bsb = Get-SitBlob -Account $acct -Container releases -Name 'invardia-busy.json' -Auth $auth; if ($bsb -and "$($bsb.Content)".Trim()) { $bsPrev = $bsb.Content | ConvertFrom-Json } } catch { }
    $bs = Step-SitBusyStreak -Previous $bsPrev -Busy (Get-SitInvardiaRetryState).Busy
    if ($bs.Line) { Write-SitLog $bs.Line.Text $bs.Line.Level }
    if ($bs.State.runs -gt 0 -or ($bsPrev -and [int]"$($bsPrev.runs)" -gt 0)) { Set-SitBlob -Account $acct -Container releases -Name 'invardia-busy.json' -Content ($bs.State | ConvertTo-Json -Compress) -Auth $auth | Out-Null }
} catch { Write-SitLog "Invardia busy streak: not kept this run ($(("$($_.Exception.Message)" -split "`n")[0]))" WARN }

# ---- a CUSTOMER install's image-only security release (1.2.23; SEC-PATCH-PIPELINE-1 points 2-3, SEC-LANE-1 G5, IMAGE-30MIN-1,
# SEC-AUTO-UPDATE-1; Invardia ruling 2026-12-05) - every run, right after the pull above. This job rebuilds nothing and holds
# no right on the image patch job: when the release it applied is image-only (<base>.N, image-only.json in the signed archive,
# patching the version this install ran) it WAKES caj-sit-imagepatch with ONE message on the install's own queue (the signed
# release; the job verifies the signature itself), then reads the job's release record on its OWN job's tags each run:
# audited once (imagepatch.request / .released / .rolledback / .failed / .gaveup, image.prune), a rollback or failure fails
# this run once, the imagePrune totals go into releases/imagepatch-state.json (src/ScheduleIT/ScheduleIT.ImagePatch.ps1).
# The switch SIT_Updater_ImagePrune (framework IMAGE-PRUNE point 1): sit.settings, set only by Invardia through the Support
# app's audited SQL call; default on; read back here every run, a change audited (imageprune.switch), sent with the wake.
# a CUSTOMER install whose deploy predates 1.2.23 (no SIT_IMAGEPATCH_QUEUE) gets an image-only release: said, and a visible
# state - never silent (product review of 75e54db)
# every channel (product review round 2, F4): SIT_CHANNEL is set for every customer install (pro or community), never the vendor's
if (-not "$env:SIT_IMAGEPATCH_QUEUE" -and "$env:SIT_CHANNEL") {
    try {
        $lp = Get-SitLastPull
        if ($lp -and "$($lp.Result)" -eq 'applied-new' -and $lp.Marker) {
            $ob = $null; try { $ob = Get-SitBlob -Account $acct -Container releases -Name 'imagepatch-state.json' -Auth $auth } catch { }
            $was = if ($ob) { try { ($ob.Content | ConvertFrom-Json) } catch { $null } }
            Set-SitBlob -Account $acct -Container releases -Name 'imagepatch-state.json' -Content ([ordered]@{ version = $lp.Version; outcome = 'not-installed'; why = 'images not patched - run the installer again'; atUtc = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } | ConvertTo-Json -Compress) -Auth $auth | Out-Null
            # once per release: an audit row, not only a line
            if (-not ($was -and "$($was.outcome)" -eq 'not-installed' -and "$($was.version)" -eq "$($lp.Version)")) { Audit 'imagepatch.notinstalled' "$(Get-SitImageUpdateLabel (Get-SitImageUpdateName -Digests @(Get-SitImageDiffDigests $lp.Marker.ImageDiff))): images not patched - this install has no image patch job yet; run the installer again" @{ Target = "release|$($lp.Version)"; Outcome = 'held' } }
        }
        $nb = Get-SitBlob -Account $acct -Container releases -Name 'imagepatch-state.json' -Auth $auth
        if ($nb -and "$(($nb.Content | ConvertFrom-Json).outcome)" -eq 'not-installed') { Write-SitLog "an image update: images not patched - run the installer again (this install has no image patch job yet)" WARN }
    } catch { Write-SitLog "image-only release: the state could not be kept ($(("$($_.Exception.Message)" -split "`n")[0]))" WARN }
}
if ("$env:SIT_IMAGEPATCH_QUEUE") {
    try {
        $pw = $null; try { $pb = Get-SitBlob -Account $acct -Container releases -Name 'imageprune-switch.json' -Auth $auth; if ($pb) { $pw = $pb.Content | ConvertFrom-Json } } catch { }
        # a setting that cannot be read keeps the LAST read-back value, never "on" by default, and is no switch change
        # (product review of 75e54db)
        $pruneRead = $true
        $pruneSet = if (Test-SitSqlStore) { try { "$(@(Invoke-SitSql -Auth $auth -Query "SELECT Value AS v FROM sit.settings WHERE Name = N'SIT_Updater_ImagePrune'")[0].v)".Trim() } catch { $pruneRead = $false; Write-SitLog "SIT_Updater_ImagePrune could not be read ($(("$_" -split "`n")[0])) - the last read-back value ($(if ($pw) { $pw.value } else { 'none yet: on' })) is used" WARN; '' } } else { '' }
        $pruneNow = if (-not $pruneRead -and $pw -and "$($pw.value)" -in 'on', 'off') { "$($pw.value)" } elseif ($pruneSet.ToLowerInvariant() -in 'off', 'false', '0', 'no') { 'off' } else { 'on' }
        if ($pruneRead -and "$($pw.value)" -ne $pruneNow) {
            Set-SitBlob -Account $acct -Container releases -Name 'imageprune-switch.json' -Content (@{ value = $pruneNow; readUtc = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } | ConvertTo-Json -Compress) -Auth $auth | Out-Null
            Audit 'imageprune.switch' "SIT_Updater_ImagePrune read back as $pruneNow$(if ($pw) { " (was $($pw.value))" }) - the image patch's clean-up is $(if ($pruneNow -eq 'on') { 'on' } else { 'OFF: no old image is deleted' })" @{ Target = 'setting|SIT_Updater_ImagePrune'; Before = $(if ($pw) { "$($pw.value)" }); After = $pruneNow }
            Write-SitLog "image prune switch (SIT_Updater_ImagePrune): $pruneNow (read back, audited)" $(if ($pruneNow -eq 'on') { 'OK' } else { 'WARN' })
        }
        $ip = Invoke-SitImagePatchStep -Account $acct -ResourceGroupId $rgId -Pull (Get-SitLastPull) -Auth $auth -Audit ${function:Audit} -Prune $pruneNow -Queue "$env:SIT_IMAGEPATCH_QUEUE"
        foreach ($l in $ip.Lines) { Write-SitLog $l.Text $l.Level }
        if ($ip.Failed) { $failed++ }
    } catch { $failed++; Write-SitLog "image-only release: $(("$($_.Exception.Message)" -split "`n")[0]) - the next run tries again" ERROR }
    # RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h): a CODE release's images (ScheduleIT.CodeRelease.ps1) - a staged release opens
    # its record and wakes caj-sit-imagepatch (kind code-release, the same queue and wake path); the job's record moves the
    # job-code pointers ONLY on 'released' (proven images); a rollback / give-up holds the release (code and images stay)
    if ($imgFollow) {
        try {
            $cr = Invoke-SitCodeReleaseStep -Account $acct -ResourceGroupId $rgId -Pull (Get-SitLastPull) -Auth $auth -Audit ${function:Audit} -Prune "$pruneNow" -Queue "$env:SIT_IMAGEPATCH_QUEUE"
            foreach ($l in $cr.Lines) { Write-SitLog $l.Text $l.Level }
            if ($cr.Failed) { $failed++ }
        } catch { $failed++; Write-SitLog "code release images: $(("$($_.Exception.Message)" -split "`n")[0]) - the job code stays where it is; the next run tries again" ERROR }
    }
    # the image patch job's SELF-UPDATE record (1.2.31 (f)) -> releases/imagepatch-self.json, the heartbeat's setupStep
    # image-patch-self (the watcher). Never fails this run: the job itself says a refused self-update.
    try {
        $ss = Sync-SitSelfUpdateState -ReadTags { (Invoke-SitRest -Uri "https://management.azure.com$rgId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $auth).tags } `
            -ReadState { $b = Get-SitBlob -Account $acct -Container releases -Name 'imagepatch-self.json' -Auth $auth; if ($b) { $b.Content | ConvertFrom-Json } } `
            -WriteState { param($S) Set-SitBlob -Account $acct -Container releases -Name 'imagepatch-self.json' -Content ($S | ConvertTo-Json -Compress) -Auth $auth | Out-Null }
        foreach ($l in $ss.Lines) { Write-SitLog $l.Text $l.Level }
    } catch { Write-SitLog "image patch self-update record: $(("$($_.Exception.Message)" -split "`n")[0])" WARN }
}
# the image records of caj-sit-imagepatch (1.2.31 review M1): what a proven patch / a self-update set, left on THIS job's tags
# (sit-img-<repo>) -> releases/running-images.json, the heartbeat's Update.runningImages (the watcher). Every install, both
# modes; the newest record per component wins, so a copy taken again changes nothing. Never fails this run.
try {
    $imgTags = (Invoke-SitRest -Uri "https://management.azure.com$rgId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $auth).tags
    $imgRecs = @(ConvertFrom-SitImageRecordTags $imgTags)
    if ($imgRecs.Count) {
        $ir = Update-SitImageRecordBlob -Account $acct -Auth $auth -Records $imgRecs
        if ($ir.Changed) { Write-SitLog "running images: the image patch's records copied ($(@($imgRecs | ForEach-Object { "$($_.repo) $(if ($_.base) { $_.base.Substring(0, 19) } else { 'base unknown' }) on $(@($_.components).Count)" }) -join '; '))" OK }
    }
} catch { Write-SitLog "running images: the image patch's records could not be copied ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }
# IMAGEPRUNE-FRESH's leftover (1.2.48, lane l48h): the VENDOR's install - caj-sit-imagepatch's own clean-up (after a proven
# patch) leaves its totals on THIS job's tags (sit-patch-prune / -counts / -at; it holds no storage right); recorded here in
# releases/imagepatch-state.json for the version this code runs (Get-SitInternalPruneUpdate), so the heartbeat sends a fresh
# imagePrune. A customer install's goes through the release record above. Never fails this run.
if (-not "$env:SIT_CHANNEL") {
    try {
        $ipTags = (Invoke-SitRest -Uri "https://management.azure.com$rgId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $auth).tags
        $ipVerFile = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo/VERSION'
        $ipVer = if (Test-Path -LiteralPath $ipVerFile) { "$(Get-Content -LiteralPath $ipVerFile -TotalCount 1)".Trim() } else { "$env:SIT_PRODUCT_VERSION" }
        $ipb = Get-SitBlob -Account $acct -Container releases -Name 'imagepatch-state.json' -Auth $auth
        $ipNew = Get-SitInternalPruneUpdate -Tags $ipTags -State $(if ($ipb -and "$($ipb.Content)".Trim()) { $ipb.Content | ConvertFrom-Json -AsHashtable } else { $null }) -RunningVersion $ipVer
        if ($ipNew) {
            Set-SitBlob -Account $acct -Container releases -Name 'imagepatch-state.json' -Content ($ipNew | ConvertTo-Json -Depth 8 -Compress) -Auth $auth | Out-Null
            Write-SitLog "image prune: caj-sit-imagepatch's clean-up of $($ipNew.imagePruneAtUtc) recorded for $ipVer ($(if ($ipNew.imagePrune.done) { 'done' } else { 'NOT done' }), $($ipNew.imagePrune.deleted) deleted)" OK
        }
    } catch { Write-SitLog "image prune: the image patch job's clean-up totals were not recorded ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }
}

# ---- running images: PROOF BY LAYERS (1.2.33 lane l33e; src/ScheduleIT.Common/ScheduleIT.BaseImages.ps1 Invoke-SitLayerProof).
# An image built before the image records (1.2.31) and never rebuilt has no record, so the heartbeat left it out ("Not
# known" on Invardia's Security images page). For each component WITHOUT a record, at most once a day: which image it runs
# (the ARM read this job already has - Reader on the resource group since 1.2.33 where the installer granted it, else its
# Container Apps (Jobs) Contributor on ca-sit-web and its own jobs; a 403 = tried again tomorrow), that image's layers from
# the install's OWN registry (AcrPull@<acr>, the right this job pulls its own image with), the candidate Microsoft bases'
# layers from mcr.microsoft.com (anonymous). Only a FULL ordered layer-prefix match writes a record (source 'layers', the
# deploy's shape) into releases/running-images.json, and never over an existing record (Merge-SitImageRecords). The tries:
# releases/image-layer-proof.json. No new right. Never fails this run.
try {
    $lpBlob = Get-SitBlob -Account $acct -Container releases -Name 'running-images.json' -Auth $auth
    $lpRecs = if ($lpBlob -and $lpBlob.Content) { ($lpBlob.Content | ConvertFrom-Json -AsHashtable).components } else { $null }
    if ($null -eq $lpRecs) { $lpRecs = @{} }
    $lpTried = Get-SitBlob -Account $acct -Container releases -Name 'image-layer-proof.json' -Auth $auth
    $lpState = if ($lpTried -and $lpTried.Content) { $lpTried.Content | ConvertFrom-Json -AsHashtable } else { $null }
    $lpComps = @(@('caj-sit-updater', 'caj-sit-watcher', 'ca-sit-web') + @("$env:SIT_DEPLOYED_JOBS" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) +
        @(@($list.jobs) | Where-Object { $_ -and "$($_.runner)" -eq 'cloud' -and "$($_.containerJob)" } | ForEach-Object { "$($_.containerJob)" }))
    if (@(Select-SitLayerProofDue -Components $lpComps -Records $lpRecs -State $lpState).Count) {
        $lpSelf = Invoke-SitRest -Uri "https://management.azure.com$rgId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $auth
        $lpOwnReg = "$((Split-SitImageRef "$($lpSelf.properties.template.containers[0].image)").Registry)"
        # the release's Dockerfiles (the cloud part's repo/ folder, the same place as deploy/sql above): the pin per part
        $lpRepo = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo'
        $lpDocker = @{}; foreach ($p in (Get-SitBaseImageParts)) { $fp = Join-Path $lpRepo $p.file; if (Test-Path -LiteralPath $fp) { $lpDocker[$p.file] = Get-Content -LiteralPath $fp -Raw } }
        $lpAcrCache = @{}
        $lp = Invoke-SitLayerProof -Components $lpComps -Records $lpRecs -State $lpState -Dockerfiles $lpDocker -OwnRegistry $lpOwnReg -StorageAccount $acct `
            -ReadResource { param($n) $k = if ($n -like 'ca-*') { 'containerApps' } else { 'jobs' }; $x = Invoke-SitRest -Uri "https://management.azure.com$rgId/providers/Microsoft.App/$k/$n`?api-version=2025-01-01" -Auth $auth; @{ image = "$($x.properties.template.containers[0].image)"; tags = $x.tags } } `
            -RegistryFetch { param($Path, $Accept) Invoke-SitAcrRead -Registry $lpOwnReg -Path $Path -Accept $Accept -Auth $auth -Cache $lpAcrCache } `
            -McrFetch (New-SitMcrFetch)
        foreach ($l in $lp.Lines) { Write-SitLog $l.Text $l.Level }
        if (@($lp.Records).Count) {
            $ir = Update-SitImageRecordBlob -Account $acct -Auth $auth -Records $lp.Records
            if ($ir.Changed) { Write-SitLog "running images: $(@($lp.Records).Count) component(s) proven by layers and recorded ($(@($lp.Records | ForEach-Object { "$($_.components[0]) $($_.base.Substring(0, 19))" }) -join '; '))" OK }
        }
        Set-SitBlob -Account $acct -Container releases -Name 'image-layer-proof.json' -Content ($lp.State | ConvertTo-Json -Depth 6 -Compress) -Auth $auth | Out-Null
    }
} catch { Write-SitLog "running images: the proof by layers was not done this run ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" WARN }

# ---- running images: the RUNNING image's own digest (RING0-REAL-IMAGES-1 (b), 1.2.47 lane l47d; Invardia 2026-12-10). The
# heartbeat's runningImages.digest is the manifest digest of what each component RUNS (its record's <repo>:<tag> in the
# install's OWN registry), the Microsoft base moved to baseRepo / baseDigest. Read only for a record whose digest is not known
# for its current tag (a new deploy / patch record), one read per repo:tag, with the AcrPull this job pulls its own image
# with (Invoke-SitAcrRead) and its Blob Data Contributor on releases - no new right. Never fails this run.
try {
    $rdBlob = Get-SitBlob -Account $acct -Container releases -Name 'running-images.json' -Auth $auth
    $rdState = if ($rdBlob -and $rdBlob.Content) { $rdBlob.Content | ConvertFrom-Json -AsHashtable } else { $null }
    if (@(Select-SitRunningDigestDue -State $rdState).Count) {
        $rdSelf = Invoke-SitRest -Uri "https://management.azure.com$rgId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $auth
        $rdReg = "$((Split-SitImageRef "$($rdSelf.properties.template.containers[0].image)").Registry)"
        if (-not (Test-SitOwnRegistry -Registry $rdReg -OwnRegistry $rdReg -StorageAccount $acct)) { Write-SitLog "running images: '$rdReg' is not this install's own registry - no running digest read (no token sent)" WARN }
        else {
            $rdCache = @{}
            $rd = Update-SitRunningDigestBlob -Account $acct -Auth $auth -Resolve { param($Repo, $Tag) "$((Invoke-SitAcrRead -Registry $rdReg -Path "/v2/$Repo/manifests/$Tag" -Auth $auth -Cache $rdCache).digest)" }
            foreach ($l in @($rd.Lines)) { Write-SitLog $l.Text $l.Level }
        }
    }
} catch { Write-SitLog "running images: the running digests were not read this run ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run reads again" WARN }

if ($failed) { exit 1 }
Write-SitLog 'SUCCESS' OK
exit 0
