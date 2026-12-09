#Requires -Version 7.2
<#
  Start-SitAgent.ps1 -- the ScheduleIT agent on a local host (a Windows server). Runs as SYSTEM from the scheduled task
  \ScheduleIT\System\Agent (at startup + every 5 min; IgnoreNew keeps one instance). OUTBOUND ONLY.

  Loop (10 s):
    * commands  : table 'commands', PartitionKey = this host, Status = Queued
                  run / rerun -> trigger file + Start-ScheduledTask; stop -> queue\<job>.stop (the runner kills the tree)
                  A command can only NAME an existing job of this host - it never carries a command line.
    * job list  : blob config/jobs.json, every 60 s by ETag; validated before use; a bad list is refused (the old one keeps
                  running) and reported. On change: local copy + Sync-SitScheduledTasks.
    * retries / catch-ups : a retry the runner scheduled, and a run a 'catchup' maintenance window skipped (once, at its end).
    * pending   : run records / logs that did not reach Azure live are re-sent.
    * heartbeat : table 'agents' row (the watcher alarms when it goes stale), with Capabilities: the allowed script
                  folders, the package opt-in and this server's run-as accounts with their verification.
    * run-as    : runas-add / -verify / -remove edits keep this server's own list (state\runas.json); a gMSA is
                  verified HERE (SitHost: Invoke-SitRunAsVerify) before 'add' or 'move' may use it.
    * hygiene   : local logs/runs older than retentionDays (agent.json, default 90) are deleted, hourly.
#>
[CmdletBinding()]
param([switch]$Once)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $here 'ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $here 'ScheduleIT\ScheduleIT.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SitHost.psm1') -Force

$paths = Get-SitPaths
$cfg = Get-SitAgentConfig
$script:Channel = if ("$($cfg.channel)" -eq 'canary') { 'canary' } else { 'stable' }   # an unknown value is stable, never canary
$acct = $cfg.storageAccount
$hostName = $env:COMPUTERNAME.ToLowerInvariant()
$retention = [int]($cfg.retentionDays ?? 90)
$agentLog = Join-Path $paths.Logs "_agent\$((Get-Date).ToString('yyyy-MM')).log"
New-Item -ItemType Directory -Force -Path (Split-Path $agentLog) | Out-Null

function Log([string]$m, [string]$l = 'INFO') {
    $line = '[{0}] [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $l, $m
    Add-Content -LiteralPath $agentLog -Value $line; Write-Host $line
}

# ---- the watchdog (1.2.16, agreed with Invardia 2026-12-01) ----------------------------------------------------------
# The agent stays ONE long-running loop (Priority 7, IgnoreNew; no task time limit). Each 10-second cycle records its
# start in $script:Dog; a background runspace - its own thread, never the main one - checks every 5 s and ends the
# PROCESS ([Environment]::Exit 97, after one log line) when the current cycle has run longer than its deadline: 2 minutes,
# or longer where a step says so up front (Step-Watchdog: a run-as probe 75 s + margin, the self-update, a big job-list
# sync, the hourly clean-up). The task's repeating trigger (every 5 min, IgnoreNew) starts the agent again. The
# decision is Test-SitWatchdogOverdue (pure); the runspace gets its text once at start - nothing is imported per cycle.
$script:Dog = [hashtable]::Synchronized(@{ CycleStartUtc = [datetime]::UtcNow; DeadlineSec = 120; Phase = 'start' })
function Start-Cycle { $script:Dog.CycleStartUtc = [datetime]::UtcNow; $script:Dog.DeadlineSec = 120; $script:Dog.Phase = 'cycle' }
function Step-Watchdog([int]$NeedSec, [string]$Phase) {
    # a step that legitimately takes longer extends THIS cycle's deadline explicitly (never shortens it)
    $script:Dog.DeadlineSec = Get-SitWatchdogDeadline -CycleStartUtc $script:Dog.CycleStartUtc -CurrentSec $script:Dog.DeadlineSec -NeedSec $NeedSec
    $script:Dog.Phase = $Phase
}
function Start-Watchdog {
    # the start phase's clock runs from HERE, not from the script's load (review 1.2.16 low: on a slow server the module
    # import counted against the first 120 s and every start could end in exit 97 before its first cycle)
    $script:Dog.CycleStartUtc = [datetime]::UtcNow
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    $null = $ps.AddScript({
        param($Dog, $LogFile, $OverdueText, $ExitCode)
        $overdue = [scriptblock]::Create($OverdueText)
        while ($true) {
            [Threading.Thread]::Sleep(5000)
            if (& $overdue -CycleStartUtc $Dog.CycleStartUtc -DeadlineSec $Dog.DeadlineSec -NowUtc ([datetime]::UtcNow)) {
                try { Add-Content -LiteralPath $LogFile -Value ('[{0}] [ERROR] watchdog: the cycle in phase ''{1}'' has run {2:N0} s (deadline {3} s) - the agent exits ({4}); its task starts it again' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Dog.Phase, ([datetime]::UtcNow - $Dog.CycleStartUtc).TotalSeconds, $Dog.DeadlineSec, $ExitCode) } catch { }
                [Environment]::Exit($ExitCode)
            }
        }
    }).AddArgument($script:Dog).AddArgument($agentLog).AddArgument((Get-Command Test-SitWatchdogOverdue).ScriptBlock.ToString()).AddArgument(97)
    $null = $ps.BeginInvoke()   # runs on its own thread for the life of the process
}

$state = @{ etag = $null; lastPull = [datetime]::MinValue; lastHygiene = [datetime]::MinValue; lastError = ''; version = '' }
$etagFile = Join-Path $paths.State 'jobs.etag'
$versionFile = Join-Path $paths.State 'jobs.version'
# The version is persisted with the ETag: after a restart the first pull is "not modified" and would otherwise leave the
# heartbeat's JobListVersion empty. An ETag without its version (older agent) is dropped so the first pull fetches once.
if ((Test-Path $etagFile) -and (Test-Path $versionFile)) {
    $state.etag = (Get-Content $etagFile -Raw).Trim(); $state.version = (Get-Content $versionFile -Raw).Trim()
}

function Update-JobList {
    $b = Get-SitBlob -Account $acct -Container config -Name 'jobs.json' -Headers $(if ($state.etag) { @{ 'If-None-Match' = $state.etag } } else { @{} })
    if (-not $b -or -not $b.Content) { return }   # 404 or 304-equivalent handled below
    Step-Watchdog -NeedSec 300 -Phase 'job list sync'   # a changed list re-registers its tasks: room for a big list
    $list = $b.Content | ConvertFrom-Json -AsHashtable
    $problems = Test-SitJobList $list
    if ($problems) {
        $state.lastError = "job list version $($b.VersionId) REFUSED: $($problems -join ' | ')"
        Log $state.lastError 'ERROR'
        $state.etag = $b.ETag   # do not re-evaluate the same bad version every minute
        return
    }
    Set-Content -LiteralPath (Join-Path $paths.Config 'jobs.json') -Value $b.Content -Encoding utf8
    $state.etag = $b.ETag; $state.version = $b.VersionId; $state.lastError = ''
    Set-Content -LiteralPath $versionFile -Value "$($b.VersionId)"; Set-Content -LiteralPath $etagFile -Value $b.ETag
    $changes = Sync-SitScheduledTasks -JobList $list -HostName $hostName -Paused:$state.paused
    Log "job list $($b.VersionId) applied$(if ($state.paused) { ' (server PAUSED: triggers off)' }); $($changes.Count) task change(s)$(if ($changes) { ': ' + ($changes -join '; ') })" 'OK'
}

# ---- this server's own state from the portal: Active | Paused | Removing (table 'hosts') ------------------------
$pausedFlag = Join-Path $paths.State 'paused'
$state.paused = Test-Path -LiteralPath $pausedFlag
function Update-HostState {
    $h = @(Get-SitTableEntity -Account $acct -Table hosts -Filter "PartitionKey eq 'host' and RowKey eq '$hostName'")[0]
    $want = if ($h) { "$($h.State)" } else { 'Active' }   # no row yet (the first server, from before the hosts table) = active
    if ($want -eq 'Paused' -and -not $state.paused) {
        Set-Content -LiteralPath $pausedFlag -Value "paused by $($h.ChangedBy) at $($h.ChangedUtc)" -Encoding utf8
        $state.paused = $true
        Sync-SitScheduledTasks -JobList (Read-SitJobList) -HostName $hostName -Paused | Out-Null
        Log "server PAUSED from the portal by $($h.ChangedBy): every trigger off, run-now refused" 'WARN'
    }
    elseif ($want -eq 'Active' -and $state.paused) {
        Remove-Item -LiteralPath $pausedFlag -Force -ErrorAction SilentlyContinue
        $state.paused = $false
        Sync-SitScheduledTasks -JobList (Read-SitJobList) -HostName $hostName | Out-Null
        Log "server RESUMED from the portal by $($h.ChangedBy): triggers restored" 'OK'
    }
    elseif ($want -eq 'Removing') {
        # remove ScheduleIT from this server: every job task, then the agent task itself. The updater revokes the
        # server's access once this row says Uninstalled. Logs, runs and the install folder stay for the record.
        foreach ($t in @(Get-ScheduledTask -TaskPath '\ScheduleIT\' -ErrorAction SilentlyContinue)) { Unregister-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $t.TaskName -Confirm:$false }
        Log "server REMOVED from ScheduleIT by $($h.ChangedBy): job tasks deleted, agent stopping" 'WARN'
        $e = @{}; foreach ($p in $h.PSObject.Properties) { $e[$p.Name] = $p.Value }
        $e.State = 'Uninstalled'; $e.UninstalledUtc = [datetime]::UtcNow
        Set-SitTableEntity -Account $acct -Table hosts -Entity $e
        Unregister-ScheduledTask -TaskPath '\ScheduleIT\System\' -TaskName 'Agent' -Confirm:$false -ErrorAction SilentlyContinue
        exit 0
    }
}

# ---- self-update from the published release (releases/latest.json: version + sha256 of the package; nothing is signed) -----------------
function Update-Agent {
    # a canary server (agent.json channel = canary, the admin's own file) takes every release FIRST from its own pointer;
    # without one (an install that never published to a canary, or -Channel canary by mistake) it follows the normal
    # pointer, said in the log - a canary never stops updating (review 2026-11-29)
    Step-Watchdog -NeedSec 600 -Phase 'self-update'   # download, check and copy: never cut off half-way by the watchdog
    $l = $null
    if ($script:Channel -eq 'canary') {
        $l = Get-SitBlob -Account $acct -Container releases -Name 'latest-canary.json'
        if (-not $l) { Log 'canary: no releases/latest-canary.json in this install - following the normal release' 'WARN' }
    }
    if (-not $l) { $l = Get-SitBlob -Account $acct -Container releases -Name 'latest.json' }
    if (-not $l) { return }
    $rel = $l.Content | ConvertFrom-Json
    $mine = (Get-Content (Join-Path $here 'VERSION') -ErrorAction SilentlyContinue | Select-Object -First 1)
    if (-not $rel.version -or "$mine".Trim() -eq "$($rel.version)") { return }
    # a MAJOR jump (1.x -> 2.x) is a planned install, never a silent self-update (tracked low, review 2026-11-29). A lower
    # version is allowed: a rollback is a HIGHER signed sequence naming an older version (checked below).
    $mj = if ("$mine".Trim() -match '^(\d+)\.') { [int]$Matches[1] } else { -1 }   # -1: no installed version (major 0 is a version)
    if ($mj -ge 0 -and "$($rel.version)" -match '^(\d+)\.' -and [int]$Matches[1] -ne $mj) {
        Log "update $($rel.version) REFUSED: a major version change from $("$mine".Trim()) is a planned install (run the installer), not a self-update" 'ERROR'; return
    }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "sit-agent-$($rel.version)"
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force $tmp | Out-Null
    # ONLY a release from Invardia's Pro channel (SIT-PRO-CHANNEL): the package comes from INSIDE the signed archive, checked
    # against the update key pinned in THIS agent. No unsigned path (review 2026-11-29): whoever can write 'releases'
    # cannot ship code to a 1.2.3+ agent. A lower sequence than the installed one is refused (a rollback is a HIGHER
    # sequence naming an older version, Invardia DESIGN ch 10).
    if (-not $rel.PSObject.Properties['signed']) { Log "update $($rel.version) REFUSED: the release is not Invardia-signed" 'ERROR'; return }
    try { $part = Get-SitSignedPart -Pointer $rel -Part agent -Account $acct -OutDir (Join-Path $tmp 'signed') }
    catch { Log "update $($rel.version) REFUSED: $($_.Exception.Message)" 'ERROR'; return }
    # sequences count per ring: the installed one counts only within the SAME ring (a ring change starts again)
    $mySeq = 0L; [long]::TryParse("$(Get-Content (Join-Path $here 'SEQUENCE') -TotalCount 1 -ErrorAction SilentlyContinue)".Trim(), [ref]$mySeq) | Out-Null
    $myRing = "$(Get-Content (Join-Path $here 'RING') -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
    if ($myRing -eq "$($part.Ring)" -and $part.Sequence -lt $mySeq) { Log "update $($rel.version) REFUSED: signed sequence $($part.Sequence) is lower than the installed $mySeq (ring $myRing)" 'ERROR'; return }
    $zip = $part.Zip; $h = $part.Sha256
    # no entry outside its folder (ARCHIVE-READERS-BOTH, 1.2.37): a refused part is never copied over the agent
    try { Expand-SitZipSafe -Path $zip -DestinationPath (Join-Path $tmp 'x') }
    catch { Log "update $($rel.version) REFUSED: $($_.Exception.Message)" 'ERROR'; return }
    # a Community agent part has no jobs\ folder (the public tree holds no server job scripts, l31): the install's own jobs\
    # folder - an allowed script root - is then kept, never mirrored away
    $xd = if (Test-Path -LiteralPath (Join-Path (Join-Path $tmp 'x') 'jobs') -PathType Container) { @() } else { @('/XD', (Join-Path $here 'jobs')) }
    if ($xd -and (Test-Path -LiteralPath (Join-Path $here 'jobs') -PathType Container)) { Log "update $($rel.version): the release has no jobs\ folder (a Community release) - the existing jobs\ scripts in $(Join-Path $here 'jobs') were kept and are no longer updated by the release" 'WARN' }
    & robocopy.exe (Join-Path $tmp 'x') $here /MIR @xd /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { Log "update $($rel.version) copy failed (robocopy $LASTEXITCODE)" 'ERROR'; return }
    Set-Content -LiteralPath (Join-Path $here 'VERSION') -Value $rel.version
    Set-Content -LiteralPath (Join-Path $here 'PACKAGE.sha256') -Value $h   # the installed package, in the heartbeat (the canary gate compares it)
    Set-Content -LiteralPath (Join-Path $here 'SEQUENCE') -Value $part.Sequence   # the signed sequence installed: never a lower one after it
    Set-Content -LiteralPath (Join-Path $here 'RING') -Value "$($part.Ring)"       # ... within this ring
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Log "agent updated $mine -> $($rel.version); restarting" 'OK'
    exit 0   # the agent task's 5-minute trigger starts the new version
}
$state.lastUpdateCheck = [datetime]::MinValue

#   ---- run-as accounts (ADMIN-UX-1 phase 2): this server's own list, verified here --------------------------------------
# An account a job of this server already ran as before run-as lists joins as Pending (seeded) and is verified once by
# itself; a new one comes from the portal (runas-add, then runas-verify). Reported in the heartbeat's Capabilities.
$script:RunAsReg = Get-SitRunAsRegistry
try {
    $seed = @(Add-SitSeededRunAs -Registry $script:RunAsReg -List $(if (Test-Path -LiteralPath (Join-Path $paths.Config 'jobs.json')) { Read-SitJobList }) -HostName $hostName)
    if ($seed) { Save-SitRunAsRegistry $script:RunAsReg; Log "run-as accounts already used here, to verify: $($seed -join ', ')" }
} catch { Log "run-as list: $($_.Exception.Message)" 'WARN' }
function Invoke-RunAsCheck([string]$Account) {
    # runs the checks, records the verdict, keeps the data-folder rights only for a Verified account; returns the entry
    Step-Watchdog -NeedSec (75 + 60) -Phase "run-as probe $Account"   # the probe's own 75 s timeout + margin
    $checks = Invoke-SitRunAsVerify -Account $Account -AllowedRoots @($cfg.allowedRoots)
    $e = Set-SitRunAsResult -Registry $script:RunAsReg -Account $Account -Checks $checks
    if ($e.state -ne 'Verified') {
        $used = @(try { (Read-SitJobList).jobs | Where-Object { $_.runner -eq 'local' -and ([string]$_.host).ToLowerInvariant() -eq $hostName -and "$($_.runAs)" -ieq $Account } } catch { })
        if (-not $used) { Remove-SitDataAcl @($Account) }
    }
    Save-SitRunAsRegistry $script:RunAsReg
    Log "run-as $Account verified: $($e.state)$(if ($e.state -ne 'Verified') { ' - ' + (@($e.checks | Where-Object { -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) -join '; ') })" $(if ($e.state -eq 'Verified') { 'OK' } else { 'WARN' })
    $e
}
function Invoke-RunAsEdit($edit, $c) {
    # runas-add / runas-verify / runas-remove: THIS server's run-as list (state\runas.json), never the job list
    $l = Read-SitJobListBlob -Account $acct -AsHashtable   # CLOUD-ONLY-1: no list yet = the empty list
    $what = Invoke-SitListEdit -List $l -Edit $edit -JobIds @() -AllowedRoots @($cfg.allowedRoots) -HostName $hostName -HostRunAs $script:RunAsReg
    $a = "$($edit.account)".Trim()
    if ($edit.op -eq 'runas-remove') { Remove-SitDataAcl @($a) }
    Save-SitRunAsRegistry $script:RunAsReg
    $fail = $null
    if ($edit.op -eq 'runas-verify') {
        $e = Invoke-RunAsCheck $a
        $what = "$what -> $($e.state)"
        if ($e.state -ne 'Verified') { $fail = "$a is NOT verified on $($hostName): $(@($e.checks | Where-Object { -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) -join '; ')" }
    }
    if ($fail) { throw $fail }   # the portal's dialog shows why (the list keeps the Failed entry and its checks); audited by the caller
    $what
}
# ONE audit row per handled edit command (framework AUDIT-1): the PERSON who asked is the actor (their verified identity,
# recorded by the portal / CLI on the command), this agent applied it (After.appliedBy), and the command's request id ties
# the portal's command.queue row, this row and the job-list version together (CorrelationId). Done AND refused are recorded.
function Write-CommandAudit($c, [string]$Action, [string]$Target, [string]$Details, [string]$Outcome = 'ok', [string]$ErrorText = '', $Before = $null, [hashtable]$After = @{}) {
    $actor = "$($c.RequestedBy)" -replace ' \((web|cli)\)$', ''
    if (-not $actor.Trim()) { $actor = "agent:$hostName" }
    $corr = if ($c.PSObject.Properties['RequestId'] -and "$($c.RequestId)") { "$($c.RequestId)" } else { "$hostName|$($c.RowKey)" }
    $After.appliedBy = "agent:$hostName"; $After.command = "$hostName|$($c.RowKey)"
    $null = Write-SitAudit -Action $Action -Actor $actor -ActorSource engine -Target $Target -Details $Details -Reason "$($c.Reason)" -Outcome $Outcome -ErrorText $ErrorText `
        -Before $Before -After $After -CorrelationId $corr -Account $acct
}
function Invoke-SeededRunAsCheck {
    # one never-checked seeded account per loop (each probe takes a few seconds)
    $e = @($script:RunAsReg.accounts | Where-Object { $_ -and $_.state -eq 'Pending' -and $_.seeded -and -not $_.checkedUtc }) | Select-Object -First 1
    if ($e) { try { $null = Invoke-RunAsCheck "$($e.account)" } catch { $e.checkedUtc = [datetime]::UtcNow.ToString('o'); Save-SitRunAsRegistry $script:RunAsReg; Log "run-as $($e.account): $($_.Exception.Message)" 'WARN' } }
}

function Invoke-Commands {
    $cmds = Get-SitTableEntity -Account $acct -Table commands -Filter "PartitionKey eq '$hostName' and Status eq 'Queued'"
    foreach ($c in ($cmds | Sort-Object RowKey)) {
        $result = ''; $status = 'Done'
        if ($c.Action -eq 'edit' -and "$($c.Payload)" -match '"op"\s*:\s*"runas-(add|verify|remove)"') {
            $ra = $null; try { $ra = $c.Payload | ConvertFrom-Json -AsHashtable } catch { }
            try { $result = Invoke-RunAsEdit $ra $c } catch { $status = 'Rejected'; $result = $_.Exception.Message }
            $raOp = "$($ra.op)"; if ($raOp -notin 'runas-add', 'runas-verify', 'runas-remove') { $raOp = 'runas-verify' }
            Write-CommandAudit $c ($raOp -replace '-', '.') "runas|$hostName/$($ra.account)" $(if ($status -eq 'Done') { $result } else { "$raOp $($ra.account) on $hostName" }) `
                $(if ($status -eq 'Done') { 'ok' } else { 'refused' }) $(if ($status -ne 'Done') { $result }) $null @{ op = $raOp; account = "$($ra.account)" }
            Log "command $($c.RowKey): run-as edit by $($c.RequestedBy) -> $status $result" $(if ($status -eq 'Done') { 'OK' } else { 'WARN' })
            $e = @{}; foreach ($pp in $c.PSObject.Properties) { $e[$pp.Name] = $pp.Value }
            $e.Status = $status; $e.Result = $result; $e.HandledUtc = [datetime]::UtcNow
            Set-SitTableEntity -Account $acct -Table commands -Entity $e
            continue
        }
        if ($c.Action -eq 'edit') {
            # a structured job-list edit from the web / the admin script: validated HERE with the CLI's rules, saved with
            # optimistic concurrency, audited as the person who asked (their verified identity, recorded by the web)
            $edit = $null
            try {
                $edit = $c.Payload | ConvertFrom-Json -AsHashtable
                $ids = @("$($c.JobId)" -split ',' | Where-Object { $_ })
                $b = Get-SitBlob -Account $acct -Container config -Name jobs.json
                $l = $b.Content | ConvertFrom-Json -AsHashtable
                $before = $b.Content | ConvertFrom-Json -AsHashtable   # EDITIONS-1: what used Pro before this edit
                $what = Invoke-SitListEdit -List $l -Edit $edit -JobIds $ids -AllowedRoots @($cfg.allowedRoots) -HostName $hostName -HostRunAs $script:RunAsReg -AgentConfig $cfg
                $p = Test-SitJobList $l
                if ($p) { throw "refused by the rules: $($p -join ' | ')" }
                # EDITIONS-1: on Community (or after a Pro licence lapsed) a NEW or changed Pro setting is refused; what was
                # already there stays and keeps running, and removing it is always allowed (Test-SitEditionChange)
                $why = Test-SitEditionChange -Before $before -After $l -State { Get-SitEditionNow -Account $acct }   # read only when a Pro setting was added
                if ($why) { throw $why }
                $l.version = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
                $r = Set-SitBlob -Account $acct -Container config -Name jobs.json -Content (ConvertTo-SitJson $l) -IfMatch $b.ETag
                Write-CommandAudit $c 'job.edit' $(if ($ids) { "job|$($ids -join ',')" } else { 'joblist|jobs.json' }) $what 'ok' '' @{ versionId = "$($b.VersionId)" } @{ op = "$($edit.op)"; versionId = "$($r.VersionId)" }
                $result = $what
                $state.lastPull = [datetime]::MinValue   # apply to Task Scheduler on this same loop
            } catch {
                $status = 'Rejected'; $result = $_.Exception.Message
                Write-CommandAudit $c 'job.edit' $(if ("$($c.JobId)") { "job|$($c.JobId)" } else { 'joblist|jobs.json' }) "$($edit.op) refused" 'refused' $result $null @{ op = "$($edit.op)" }
            }
            Log "command $($c.RowKey): edit by $($c.RequestedBy) -> $status $result" $(if ($status -eq 'Done') { 'OK' } else { 'WARN' })
            $e = @{}; foreach ($pp in $c.PSObject.Properties) { $e[$pp.Name] = $pp.Value }
            $e.Status = $status; $e.Result = $result; $e.HandledUtc = [datetime]::UtcNow
            Set-SitTableEntity -Account $acct -Table commands -Entity $e
            continue
        }
        try {
            $list = Read-SitJobList
            $job = $list.jobs | Where-Object { $_.id -eq $c.JobId -and $_.runner -eq 'local' -and ([string]$_.host).ToLowerInvariant() -eq $hostName }
            if (-not $job) { throw "job '$($c.JobId)' is not a local job of $hostName" }
            switch ($c.Action) {
                { $_ -in 'run', 'rerun', 'chain', 'dryrun' } {   # dryrun (phase 4): an older agent refuses it as an unknown action - never a real run
                    if ($state.paused) { throw "server $hostName is PAUSED in ScheduleIT - resume it under Servers first" }
                    # EDITIONS-1: run with options and a dry run need Pro; run now of any job does not (the remote trigger is gone, 1.2.31)
                    $rp = if ($c.PSObject.Properties['Params'] -and $c.Params) { $c.Params | ConvertFrom-Json -AsHashtable } else { $null }
                    $why = Test-SitEditionRun -Action "$($c.Action)" -Params $rp -RequestedBy "$($c.RequestedBy)" -State { Get-SitEditionNow -Account $acct }   # read only for a Pro run type
                    if ($why) { throw $why }
                    $t = Get-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $job.id -ErrorAction SilentlyContinue
                    if (-not $t) { throw "task \ScheduleIT\$($job.id) does not exist yet" }
                    if ($t.State -eq 'Running') { throw 'already running' }
                    $trig = switch -Wildcard ("$($c.Action)|$($c.RequestedBy)") { 'rerun|*' { 'rerun' } 'chain|*' { 'chain' } '*|remote:*' { 'remote' } default { 'manual' } }
                    $ti = @{ trigger = $trig; requestedBy = $c.RequestedBy; queuedUtc = [datetime]::UtcNow.ToString('o') }
                    if ($c.PSObject.Properties['Params'] -and $c.Params) { $ti.params = ($c.Params | ConvertFrom-Json -AsHashtable) }
                    if ($c.Action -eq 'dryrun') { $ti.dryRun = $true }
                    $ti | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $paths.Queue "$($job.id).trigger.json") -Encoding utf8
                    Start-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $job.id
                    $result = 'started'
                }
                'stop' {
                    $t = Get-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $job.id -ErrorAction SilentlyContinue
                    if (-not $t -or $t.State -ne 'Running') { throw 'not running' }
                    Set-Content -LiteralPath (Join-Path $paths.Queue "$($job.id).stop") -Value "stopped by $($c.RequestedBy)" -Encoding utf8
                    $result = 'stop requested'
                }
                default { throw "unknown action '$($c.Action)'" }
            }
        } catch { $status = 'Rejected'; $result = $_.Exception.Message }
        Log "command $($c.RowKey): $($c.Action) $($c.JobId) by $($c.RequestedBy) -> $status $result" $(if ($status -eq 'Done') { 'OK' } else { 'WARN' })
        $e = @{}; foreach ($p in $c.PSObject.Properties) { $e[$p.Name] = $p.Value }
        $e.Status = $status; $e.Result = $result; $e.HandledUtc = [datetime]::UtcNow
        Set-SitTableEntity -Account $acct -Table commands -Entity $e
    }
}

function Invoke-Retries {
    # retries the runner scheduled (queue\<job>.retry.json): started once due, unless paused / in maintenance / running
    foreach ($f in @(Get-ChildItem -LiteralPath $paths.Queue -Filter '*.retry.json' -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
            if ((ConvertTo-SitUtc $r.notBeforeUtc) -gt [datetime]::UtcNow -or $state.paused) { continue }
            $t = Get-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $r.jobId -ErrorAction SilentlyContinue
            if (-not $t) { Remove-Item -LiteralPath $f.FullName -Force; continue }
            if ($t.State -eq 'Running') { continue }
            @{ trigger = 'retry'; attempt = [int]$r.attempt; requestedBy = "retry $($r.attempt) ($($r.requestedBy))"; queuedUtc = [datetime]::UtcNow.ToString('o') } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $paths.Queue "$($r.jobId).trigger.json") -Encoding utf8
            Remove-Item -LiteralPath $f.FullName -Force
            Start-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $r.jobId
            Log "retry $($r.attempt) of $($r.jobId) started" 'OK'
        } catch { Log "retry $($f.Name) failed: $($_.Exception.Message)" 'WARN' }
    }
}

function Invoke-CatchUps {
    # catch-up starts (ADMIN-UX-1 phase 5): the runner leaves queue\<job>.catchup.json when a maintenance window in
    # 'catchup' mode skipped a start; the job starts ONCE when the window has ended (one file per job). Not while paused
    # or running; a catch-up more than 6 hours late is dropped (the next planned run comes first).
    foreach ($f in @(Get-ChildItem -LiteralPath $paths.Queue -Filter '*.catchup.json' -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
            $due = ConvertTo-SitUtc $r.notBeforeUtc
            if ($due -gt [datetime]::UtcNow -or $state.paused) { continue }
            if ($due -lt [datetime]::UtcNow.AddHours(-6)) { Remove-Item -LiteralPath $f.FullName -Force; Log "catch-up of $($r.jobId) dropped: the window ended more than 6 hours ago" 'WARN'; continue }
            $t = Get-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $r.jobId -ErrorAction SilentlyContinue
            if (-not $t) { Remove-Item -LiteralPath $f.FullName -Force; continue }
            if ($t.State -eq 'Running') { continue }
            @{ trigger = 'catchup'; requestedBy = "$($r.requestedBy)"; queuedUtc = [datetime]::UtcNow.ToString('o') } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $paths.Queue "$($r.jobId).trigger.json") -Encoding utf8
            Remove-Item -LiteralPath $f.FullName -Force
            Start-ScheduledTask -TaskPath '\ScheduleIT\' -TaskName $r.jobId
            Log "catch-up of $($r.jobId) started (maintenance window $($r.windowId) ended)" 'OK'
        } catch { Log "catch-up $($f.Name) failed: $($_.Exception.Message)" 'WARN' }
    }
}

# The re-send of a run that did not reach Azure live (defect found 2026-12-05: one TimedOut run failed 2,189 times in 6.5 h,
# never reached the run store and was never alerted). Per pending run (state\pending-tries.json keeps its tries):
#   - the LOG: only the missing tail is appended to the runner's live append blob (a block-blob PUT over it is 409
#     InvalidBlobType for ever); a remote log that is not a prefix of the local one is written as <run>.agent.log and
#     the row points there (Send-SitRunLog);
#   - the RUN ROW: written whatever the log upload did - a failed log never holds back the row (or its alerts);
#   - a failure waits 1, 2, 4, 8, 15, 30 ... minutes (Step-SitPendingTry), never the 10-second cycle; after 8 tries (about 90 minutes) the
#     agent gives up (one try a day after that), logs ONE error and reports the run in its heartbeat (Undelivered), so
#     the watcher raises ONE alert. A run that gets through later leaves the list, and the alert resolves.
$script:PendingTriesFile = Join-Path $paths.State 'pending-tries.json'
$script:Undelivered = '[]'
function Send-Pending {
    $tries = @{}
    if (Test-Path -LiteralPath $script:PendingTriesFile) { try { $tries = Get-Content -LiteralPath $script:PendingTriesFile -Raw | ConvertFrom-Json -AsHashtable } catch { $tries = @{} } }
    if (-not $tries) { $tries = @{} }
    $files = @(Get-ChildItem -LiteralPath $paths.Pending -Filter *.json -ErrorAction SilentlyContinue)
    foreach ($k in @($tries.Keys)) { if ($k -notin $files.Name) { $tries.Remove($k) } }   # sent, or removed by a person
    $now = [datetime]::UtcNow
    foreach ($f in $files) {
        $st = $tries[$f.Name]
        if (-not (Test-SitPendingDue -State $(if ($st) { [pscustomobject]$st }) -NowUtc $now)) { continue }
        $errs = [System.Collections.Generic.List[string]]::new()
        $r = $null; $readErr = ''
        try { $r = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -AsHashtable } catch { $readErr = "the file cannot be read: $(("$($_.Exception.Message)" -split "`n")[0])" }
        if (-not $r -or -not $r.RowKey) {
            # an unreadable pending file counts toward giving up like any failed re-send (release review of 1.2.22): backed
            # off, never a WARN every 10 seconds, reported as undelivered after 8 tries; the file stays for a person
            $ns = Step-SitPendingTry -State $(if ($st) { [pscustomobject]$st }) -NowUtc $now -Message $(if ($readErr) { $readErr } else { 'the file holds no run record' })
            if ($ns.GaveUp -and -not ($st -and $st.GaveUp)) { Log "re-send $($f.Name) GAVE UP after $($ns.Tries) tries: $($ns.LastError) - one try a day from now; the watcher alerts" 'ERROR' }
            elseif (-not $ns.GaveUp) { Log "re-send $($f.Name): $($ns.LastError) (try $($ns.Tries), next $($ns.NextUtc.ToString('HH:mm'))Z)" 'WARN' }
            $h = [ordered]@{}; foreach ($p in $ns.PSObject.Properties) { $h[$p.Name] = $p.Value }
            $h.JobId = ''; $h.RunId = [IO.Path]::GetFileNameWithoutExtension($f.Name)
            $tries[$f.Name] = $h
            continue
        }
        $logDone = [bool]($st -and $st.LogDone); $rowDone = [bool]($st -and $st.RowDone)
        if ($st -and "$($st.LogBlob)") { $r.LogBlob = "$($st.LogBlob)" }
        if (-not $logDone) {
            $log = Join-Path $paths.Logs "$($r.JobId)\$($r.RowKey).log"
            try {
                if (Test-Path -LiteralPath $log) {
                    $up = Send-SitRunLog -Account $acct -Name $r.LogBlob -LocalPath $log
                    if ($up.Blob -ne $r.LogBlob) { Log "re-send $($r.RowKey): its live log in Azure is not the start of the local one - the whole log is in $($up.Blob)" 'WARN'; $r.LogBlob = $up.Blob; $rowDone = $false }
                }
                $logDone = $true
            } catch { $errs.Add("log: $(("$($_.Exception.Message)" -split "`n")[0])") }
        }
        if (-not $rowDone) {
            try {
                foreach ($k in 'StartUtc', 'EndUtc', 'HeartbeatUtc') { if ($r[$k]) { $r[$k] = [datetime]$r[$k] } }
                Set-SitTableEntity -Account $acct -Table runs -Entity $r
                $rowDone = $true
            } catch { $errs.Add("run row: $(("$($_.Exception.Message)" -split "`n")[0])") }
        }
        if ($logDone -and $rowDone) {
            Remove-Item -LiteralPath $f.FullName -Force
            $tries.Remove($f.Name)
            Log "re-sent run $($r.RowKey)$(if ($st) { " after $([int]$st.Tries + 1) tries" })" 'OK'
            continue
        }
        $ns = Step-SitPendingTry -State $(if ($st) { [pscustomobject]$st }) -NowUtc $now -Message ($errs -join '; ')
        $ns.RowDone = $rowDone; $ns.LogDone = $logDone; $ns.LogBlob = "$($r.LogBlob)"
        if ($ns.GaveUp -and -not ($st -and $st.GaveUp)) {
            Log "re-send of run $($r.RowKey) ($($r.JobId)) GAVE UP after $($ns.Tries) tries$(if ($rowDone) { ' (its run row is in; the log is not)' }): $($ns.LastError) - one try a day from now; the watcher alerts" 'ERROR'
        } else { Log "re-send $($f.Name) failed (try $($ns.Tries), next $($ns.NextUtc.ToString('HH:mm'))Z): $($ns.LastError)" 'WARN' }
        $h = [ordered]@{}; foreach ($p in $ns.PSObject.Properties) { $h[$p.Name] = $p.Value }
        $h.JobId = "$($r.JobId)"; $h.RunId = "$($r.RowKey)"
        $tries[$f.Name] = $h
    }
    try { $tries | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:PendingTriesFile -Encoding utf8 } catch { Log "pending tries could not be saved: $($_.Exception.Message)" 'WARN' }
    # what the heartbeat reports (the watcher's UNDELIVERED alert): the runs given up on, at most 20
    $script:Undelivered = ConvertTo-Json -Compress -Depth 3 -InputObject @(@($tries.Values | Where-Object { $_.GaveUp } | Select-Object -First 20 | ForEach-Object {
        [ordered]@{ jobId = "$($_.JobId)"; runId = "$($_.RunId)"; tries = [int]$_.Tries; sinceUtc = "$($_.FirstUtc)"; rowDone = [bool]$_.RowDone; lastError = "$($_.LastError)" } }))
}

# the customer trust layer on a Windows host (CUSTOMER-TRUST-LAYER-1 point 8; lane l40a): a server uses the Windows
# certificate store, never the layer - the agent only CHECKS that the customer's CA certificates of the install setting (the
# update job's releases/trust-state.json: thumbprints and subjects, never the PEM) are in LocalMachine\Root (an intermediate
# also counts in LocalMachine\CA) and SAYS so in its log, once per change; the customer imports them. Hourly, read only.
$script:TrustLine = ''
function Invoke-TrustCheck {
    try {
        $b = Get-SitBlob -Account $acct -Container releases -Name (Get-SitTrustStateBlobName)
        $rec = if ($b -and $b.Content) { $b.Content | ConvertFrom-Json } else { $null }
        $read = { param($n) $s = [Security.Cryptography.X509Certificates.X509Store]::new($n, [Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
            try { $s.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly); @($s.Certificates) } finally { $s.Close() } }
        $r = Test-SitHostCustomerTrust -Record $rec -Root @(& $read 'Root') -Intermediate @(& $read 'CA')
        if ($r.Line -ne $script:TrustLine) { $script:TrustLine = $r.Line; if ($r.State -ne 'unknown' -or $r.Level -ne 'INFO') { Log $r.Line $(if ($r.Level -eq 'OK') { 'INFO' } else { $r.Level }) } }
    } catch { Log "customer trust layer: not checked ($(("$($_.Exception.Message)" -split "`n")[0]))" 'WARN' }
}

function Invoke-Hygiene {
    $cut = (Get-Date).AddDays(-$retention)
    Step-Watchdog -NeedSec 600 -Phase 'hygiene'   # many old files on a big server
    foreach ($d in $paths.Logs, $paths.Runs) {
        Get-ChildItem -LiteralPath $d -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cut } | Remove-Item -Force -ErrorAction SilentlyContinue
    }
}

Log "agent started on $hostName as $([Security.Principal.WindowsIdentity]::GetCurrent().Name), storage $acct"

# ---- runs a machine restart killed (1.2.29; Invardia fix request 9c45b1eb) ------------------------------------------------
# Once per start: every run of THIS server still 'Running' that started before the machine started (its process cannot have
# survived the restart) is closed as Failed + Interrupted ("the server restarted during the run"; Get-SitInterruptedRuns /
# New-SitInterruptedRun), audited (run.interrupted), sent through the pending folder (the row and the log, Send-Pending, in
# this first cycle) and named in this agent's heartbeat (Interrupted). It is never left Running for ever, and the watcher
# never mails about it (ALERT-QUIET-1). A run that started after the boot is never touched.
$script:Interrupted = '[]'
try {
    $bootUtc = Get-SitBootUtc
    $local = @(foreach ($m in (Get-Date), (Get-Date).AddMonths(-1)) {
            foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $paths.Runs $m.ToString('yyyy-MM')) -Filter *.json -ErrorAction SilentlyContinue)) {
                try { $x = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -AsHashtable; if ($x -and "$($x['Status'])" -eq 'Running') { $x } } catch { }
            }
        })
    $remote = @(try { Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey ge '$((Get-Date).AddDays(-7).ToString('yyyyMMdd'))' and Status eq 'Running'" }
        catch { Log "interrupted runs: the run store could not be read ($(("$($_.Exception.Message)" -split "`n")[0])) - only this server's own records are closed" 'WARN' })
    $closed = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @(Get-SitInterruptedRuns -Runs (@($local) + @($remote)) -HostName $hostName -BootUtc $bootUtc)) {
        $c = New-SitInterruptedRun -Run $r -BootUtc $bootUtc
        $json = $c | ConvertTo-Json -Depth 5
        $runFile = Join-Path (Join-Path $paths.Runs ((ConvertTo-SitUtc $c['StartUtc']).ToLocalTime().ToString('yyyy-MM'))) "$($c['RowKey']).json"
        if (Test-Path -LiteralPath $runFile) { Set-Content -LiteralPath $runFile -Value $json -Encoding utf8 }
        $logFile = Join-Path $paths.Logs "$($c['JobId'])\$($c['RowKey']).log"
        if (Test-Path -LiteralPath $logFile) { [IO.File]::AppendAllText($logFile, ('[{0}] [ERROR] [scheduleit] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $c['Message']) + "`n") }
        if (-not (Test-Path -LiteralPath $paths.Pending)) { New-Item -ItemType Directory -Force -Path $paths.Pending | Out-Null }
        Set-Content -LiteralPath (Join-Path $paths.Pending "$($c['RowKey']).json") -Value $json -Encoding utf8   # sent by Send-Pending (row + log)
        $null = Write-SitAudit -Action 'run.interrupted' -Actor "agent:$hostName" -ActorSource engine -Target "run|$($c['JobId'])/$($c['RowKey'])" `
            -Details "$($c['JobId']) run $($c['RowKey']) closed as Failed (interrupted): the server restarted during the run" -Outcome ok `
            -Before @{ status = 'Running'; startUtc = "$($r.StartUtc)" } -After @{ status = 'Failed'; interrupted = $true; endUtc = (ConvertTo-SitUtc $c['EndUtc']).ToString('o'); bootUtc = $bootUtc.ToString('o') } -Account $acct
        Log "run $($c['RowKey']) of $($c['JobId']) was still Running from before the restart ($($bootUtc.ToString('yyyy-MM-dd HH:mm'))Z) - closed as Failed (interrupted), audited, re-sent" 'WARN'
        $closed.Add([ordered]@{ jobId = "$($c['JobId'])"; runId = "$($c['RowKey'])"; bootUtc = $bootUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") })
    }
    $script:Interrupted = ConvertTo-Json -Compress -Depth 3 -InputObject @($closed | Select-Object -First 20)
} catch { Log "interrupted runs: not checked ($($_.Exception.Message))" 'WARN' }
if (-not $Once) {
    Start-Watchdog
    # once per start: the task must restart an agent the watchdog ended (a repeating trigger; no time limit is added)
    try { Repair-SitAgentTask -Log { param($m) Log $m 'WARN' } } catch { Log "agent task check: $($_.Exception.Message)" 'WARN' }
}
while ($true) {
    Start-Cycle   # the watchdog's clock: this cycle starts now (2 minutes unless a step extends it)
    try {
        Update-HostState
        if (((Get-Date) - $state.lastPull).TotalSeconds -ge 60) { $state.lastPull = Get-Date; Update-JobList }
        Invoke-Commands
        Invoke-Retries
        Invoke-CatchUps
        Send-Pending
        Invoke-SeededRunAsCheck
        $ver = "$(Get-Content (Join-Path $here 'VERSION') -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
        Set-SitTableEntity -Account $acct -Table agents -Entity @{
            PartitionKey = 'agent'; RowKey = $hostName; HeartbeatUtc = [datetime]::UtcNow; JobListVersion = $state.version; JobListETag = "$($state.etag)"
            LastError = $state.lastError; AgentVersion = (Get-Content (Join-Path $here 'VERSION') -ErrorAction SilentlyContinue)
            Paused = [bool]$state.paused; OS = [Environment]::OSVersion.VersionString; PwshVersion = "$($PSVersionTable.PSVersion)"; Channel = $script:Channel
            Undelivered = $script:Undelivered   # finished runs whose result could not be sent after 8 tries (the watcher alerts)
            Interrupted = $script:Interrupted   # 1.2.29: the runs a restart killed that this start closed (Failed, interrupted)
            PackageSha256 = "$(Get-Content (Join-Path $here 'PACKAGE.sha256') -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
            # what this server offers (ADMIN-UX-1 phase 2): allowed script folders, package opt-in, verified run-as accounts
            Capabilities = (New-SitCapabilities -Config $cfg -Registry $script:RunAsReg -AgentVersion $ver | ConvertTo-Json -Depth 8 -Compress)
        }
        if (((Get-Date) - $state.lastHygiene).TotalHours -ge 1) { $state.lastHygiene = Get-Date; Invoke-Hygiene; Invoke-TrustCheck }
        if (((Get-Date) - $state.lastUpdateCheck).TotalMinutes -ge 30) { $state.lastUpdateCheck = Get-Date; try { Update-Agent } catch { Log "update check failed: $($_.Exception.Message)" 'WARN' } }
    } catch { Log "loop error: $($_.Exception.Message)" 'ERROR' }
    if ($Once) { break }
    Start-Sleep -Seconds 10
}
