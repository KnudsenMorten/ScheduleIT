#Requires -Version 7.2
<#
  Invoke-SitCommands.ps1 -- caj-sit-commands (EVENT-triggered, no ingress; owner/Invardia 2026-11-24, option B').
  Carries out the portal's cloud "Run now" / "Stop" within seconds instead of waiting for the 15-min updater, and
  validates newly saved script-package versions (part 2c: unpacked safely, Test-SitPackage, result written once).

  Trigger: an azure-queue scale rule on the storage queue 'sit-commands', authenticated with THIS job's own managed
  identity. The portal may only ENQUEUE to that one queue (Storage Queue Data Message Sender); its message is a bare
  wake-up and carries NO command. This job reads the 'commands' rows itself and validates them exactly as the updater
  does (Invoke-SitCloudCommand: a command only names a cloud job in the job list; never an override), claiming each one
  so the */15 updater (the fallback) can never act on the same command twice.

  A job on the SHARED Azure runner (ADMIN-UX-1 phase 3) is not started here: its Run now / chain is ONE message with no
  delay on its profile's queue sit-pkg-<profile> (Invoke-SitSharedRunCommand); Stop is refused for it (its timeout ends it).
  ADMIN-UX-1 phase 4: a 'dryrun' of such a job is the same message with dryRun: true; an author's 'test-run' command
  (no job) becomes ONE message on sit-pkg-none, the runner without rights (Invoke-SitTestRunCommand). Both are checked
  again by the runner. A per-job Azure job refuses 'dryrun' as an unknown action - it never becomes a real run.

  PEOPLE-SEARCH-1 (1.2.21): this job is also the ENGINE of the portal's people search - it answers the directory lookups
  the portal wrote to sit.directory_lookups (the same bare wake-up) and runs the scoped collect (ScheduleIT.Directory.ps1).

  Order: the wake-up messages are removed FIRST, then the commands are done - a wake-up that arrives during this run
  starts a new execution instead of being lost.
  Environment: SIT_STORAGE, SIT_STORAGE_ID (ARM id of the storage account), SIT_COMMANDS_QUEUE, AZURE_CLIENT_ID.
#>
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT/ScheduleIT.psm1') -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
$acct = $env:SIT_STORAGE
$queue = if ($env:SIT_COMMANDS_QUEUE) { $env:SIT_COMMANDS_QUEUE } else { 'sit-commands' }
if ($queue -notmatch '^[a-z0-9-]{3,63}$') { throw "bad queue name '$queue'" }
$rgId = ($env:SIT_STORAGE_ID -split '/providers/')[0]
if ($rgId -notmatch '^/subscriptions/[0-9a-f-]{36}/resourceGroups/[A-Za-z0-9._-]+$') { throw 'SIT_STORAGE_ID is not a storage account id' }

# 1. take the wake-up messages off the queue (receive + delete by pop receipt: Storage Queue Data Message Processor)
$base = "https://$acct.queue.core.windows.net/$queue/messages"
$woken = 0
for ($round = 0; $round -lt 10; $round++) {
    $r = Invoke-SitStorage -Uri "$base`?numofmessages=32&visibilitytimeout=60" -Auth $auth
    $body = [string]$r.Content; $body = $body.Substring([Math]::Max(0, $body.IndexOf('<')))   # the queue service answers with a UTF-8 BOM
    $msgs = @(([xml]$body).QueueMessagesList.QueueMessage | Where-Object { $_ })
    if (-not $msgs) { break }
    foreach ($m in $msgs) {
        Invoke-SitStorage -Method DELETE -Uri "$base/$($m.MessageId)?popreceipt=$([uri]::EscapeDataString($m.PopReceipt))" -AllowStatus 404 -Auth $auth | Out-Null
        $woken++
    }
}

# 2. the queued cloud commands, claimed one by one
$list = Read-SitJobListBlob -Account $acct -Auth $auth -AsHashtable
# QUEUE-START-1 (owner decision d9d532f5; 1.2.48): the jobs of another identity this engine starts ONLY through their own
# queue (the deploy's SIT_QUEUE_START; empty = none, every job as before)
$n = Invoke-SitCloudCommand -Account $acct -ResourceGroupId $rgId -JobList $list -Worker 'caj-sit-commands' -Auth $auth -QueueStartJobs (ConvertFrom-SitQueueStartList "$env:SIT_QUEUE_START")
Write-SitLog "woken by $woken message(s); $n cloud command(s) carried out" OK

# 3. script packages (part 2c): every saved version still Pending is validated once; the portal wakes this job on save
if (Test-SitSqlStore) {
    # the package repo on GitHub (owner 2026-11-28): every zip a push dropped into the inbox becomes a Pending version
    try {
        $g = @(Import-SitPackageInbox -Account $acct -Worker 'caj-sit-commands' -Auth $auth)
        foreach ($i in $g) { Write-SitLog "from GitHub: $($i.Item) $($i.State)$(if ($i.Reason) { " - $($i.Reason)" })" $(if ($i.State -eq 'Saved') { 'OK' } else { 'WARN' }) }
    } catch { Write-SitLog "package inbox: $(($_.Exception.Message -split "`n")[0])" WARN }
    try {
        $v = @(Invoke-SitPackageValidation -Worker 'caj-sit-commands' -Auth $auth)
        if ($v) { Write-SitLog "$($v.Count) package version(s) validated: $((@($v) | ForEach-Object { "$($_.PackageId) $($_.Version) $($_.State)" }) -join ', ')" OK }
    } catch { Write-SitLog "package validation: $(($_.Exception.Message -split "`n")[0])" WARN }
    # part 4: what every approved version still needs (Needs input / Ready), after a save, an approval or a value change
    try { $n = Update-SitPackageNeeds -Auth $auth; if ($n) { Write-SitLog "needs checked for $n passed package version(s)" OK } }
    catch { Write-SitLog "package needs: $(($_.Exception.Message -split "`n")[0])" WARN }
    # 4. the directory store (framework PEOPLE-SEARCH-1, 1.2.21; ScheduleIT.Directory.ps1): the portal makes no Graph call -
    # this job answers its targeted lookups (each key validated again, the Graph path built here) and runs the scoped
    # collect at most every 6 hours. Without the Graph read permission (an owner decision, pending) a lookup ends as
    # 'notgranted' and the portal says so; nothing else of this run depends on it.
    try {
        $d = Invoke-SitDirectoryLookupQueue -Auth $auth
        if ($d.processed) { Write-SitLog "directory lookups: $($d.processed) asked - $($d.found) found, $($d.notFound) not found, $($d.notGranted) not granted, $($d.refused) refused, $($d.errors) failed" $(if ($d.errors -or $d.notGranted) { 'WARN' } else { 'OK' }) }
    } catch { Write-SitLog "directory lookups: $(($_.Exception.Message -split "`n")[0])" WARN }
    try {
        $c = Invoke-SitDirectoryCollect -Auth $auth -JobListText ($list | ConvertTo-Json -Depth 30 -Compress)
        if ($c.ran) { Write-SitLog "directory collect: $($c.named) named, $($c.resolved) read$(if ($c.notGranted) { ' - the directory read permission is not granted yet' })" $(if ($c.notGranted) { 'WARN' } else { 'OK' }) }
    } catch { Write-SitLog "directory collect: $(($_.Exception.Message -split "`n")[0])" WARN }
    # SQL-STATS-1238 (lanes l38e + l39e): the collect rewrites and prunes the directory store - its stale statistics are
    # refreshed after it through sitstats.usp_RefreshStatistics (owner decision 7469e135: EXECUTE for sit_commands, no
    # ALTER on the tables; ScheduleIT.SqlStatsRefresh.ps1). Before the installer's SQL step has added the procedure: a
    # no-op with ONE WARN line. Never fails this run.
    if ($c -and $c.ran) {
        try {
            $null = Invoke-SitStatsRefresh -Tables 'directory_principals', 'directory_lookups' -When 'after the directory collect' -Identity 'id-sit-commands' -DryRun:(Test-SitDryRun) `
                -Log { param($l, $m) Write-SitLog $m $l } -Query { param($s, $p) Invoke-SitSql -Auth $auth -Retries 1 -Query $s -Parameters $p }
        } catch { Write-SitLog "database statistics: $(($_.Exception.Message -split "`n")[0])" WARN }
    }
}
