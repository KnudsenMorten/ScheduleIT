#Requires -Version 7.2
<#
.SYNOPSIS
  ScheduleIT CLI.

.EXAMPLE
  scheduleit today -Watch                                   # live board of today's runs
  scheduleit job list -Group BACKUP
  scheduleit job show -Name backup-invardia                 # details + next 5 runs + last runs
  scheduleit job disable -Group BACKUP -Reason "maintenance"
  scheduleit job enable -Name backup-invardia,backup-local-keys
  scheduleit job run -Name backup-invardia                  # run now (also on a deactivated job)
  scheduleit job run -Failed                                # rerun every job whose last run today failed
  scheduleit job stop -Name backup-invardia
  scheduleit job watch -Name backup-invardia                # live log of the running (or last) run
  scheduleit job log -Name backup-invardia -Last 3
  scheduleit job history -Name backup-invardia -Days 30
  scheduleit job set-schedule -Name x -Daily 05:30
  scheduleit job set-schedule -Name x -EveryMinutes 10 [-From 06:00 -To 22:00]
  scheduleit job set-schedule -Name x -MonthDays 3..20 -At 05:45
  scheduleit job set-schedule -Name x -FirstWorkday -At 10:46
  scheduleit job set-schedule -Name x -Weekly Mon,Thu -At 07:00
  scheduleit job set-schedule -Name x -Manual
  scheduleit job clone -Name x -NewId y [-NewName "..."]
  scheduleit job add -NewId y -NewName "..." -Group BACKUP -Script C:\BACKUP\JOBS\backup-job-y.ps1 [-Arguments ..] [-RunAs SYSTEM] -Daily 08:00
  scheduleit job add -NewId z -NewName "..." -Group G -Package get-report [-PackageVersion 1.2.0] -RunAs 'DOMAIN\gMSA-x$'   (an approved script package)
  scheduleit task add -Name y -Script C:\...\step2.ps1 [-TaskName step2] [-Arguments ..] [-ContinueOnError]
  scheduleit task set -Name y [-TaskName main] -Arguments "-PolicyType Initial"   # edit a task (and/or -Script)
  scheduleit job rehash -Name x                             # re-approve changed scripts (records the new SHA-256)
  scheduleit job remove -Name x
  scheduleit runas list [-HostName srv01]                    # each server's run-as accounts and their checks
  scheduleit runas add|verify|remove -HostName srv01 -RunAs 'DOMAIN\gmsa-x$'   # queued to that server, which verifies it

  Script packages, on a developer's own workstation (no storage account needed; src/cli/ScheduleIT.PackageCli.ps1):
  scheduleit package new my-report -Template graph-report   # job | library | graph-report | ad-read
  scheduleit package check .\my-report                      # rehash the files into sit-package.json + the package check
  scheduleit package run .\my-report -Values .\values.json -Param UserType=Guests -DryRun
  scheduleit package push .\my-report -Portal https://<your ScheduleIT portal>   # browser sign-in; a new Pending version
  scheduleit package convert .\Old-Job.ps1,.\Functions.ps1 -Out .\old-job [-Library C:\legacy\functions]

  Every change is validated (blackout window, one job per 15-min slot, billing only later on the same date), written with
  optimistic concurrency (ETag), versioned by blob versioning and audited (table 'audit'). New and cloned jobs start
  DEACTIVATED. Identity: the managed identity of the host it runs on - no secrets.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][ValidateSet('job', 'task', 'today', 'runs', 'agent', 'runas', 'package')][string]$Noun = 'today',
    [Parameter(Position = 1)][string]$Verb,
    [Parameter(Position = 2)][string[]]$Target, [string]$Template, [string]$Values, [string[]]$Param, [switch]$DryRun, [string]$Out, [string[]]$Library, [string]$Portal, [string]$Prefix = $env:SIT_PACKAGE_PREFIX,
    [string[]]$Name, [string[]]$Group, [switch]$Failed, [string]$Reason = '',
    [string]$NewId, [string]$NewName, [string]$Script, [string]$Package, [string]$PackageVersion, [string]$RightsProfile, [string]$ContainerJob, [string]$Arguments = '', [string]$RunAs = 'SYSTEM', [string]$TaskName = 'main',
    [switch]$ContinueOnError, [int]$TimeoutMinutes = 120, [string]$Description = '', [string]$CloudScript, [string]$CloudIdentity,
    [string]$Daily, [int]$EveryMinutes, [string]$From, [string]$To, [int[]]$MonthDays, [switch]$FirstWorkday, [string[]]$Weekly, [string]$At, [switch]$Manual,
    [switch]$OwnerApproved, [int]$Last = 1, [int]$Days = 7, [string]$Run, [switch]$Watch, [string]$Account, [string]$HostName = "$env:COMPUTERNAME".ToLowerInvariant()
)
$ErrorActionPreference = 'Stop'
$src = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $src 'ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $src 'ScheduleIT\ScheduleIT.psm1') -Force

# via scheduleit.cmd a list arrives as ONE string 'a,b' - split it (job ids and group names never contain a comma)
if ($Name) { $Name = @($Name -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
if ($Group) { $Group = @($Group -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
if ($Weekly) { $Weekly = @($Weekly -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

# ---- package verbs (ADMIN-UX-1 phase 4) -------------------------------------------------------------------------
# A developer's own workstation: no storage account, no job list. Everything is in ScheduleIT.PackageCli.ps1.
if ($Noun -eq 'package') {
    . (Join-Path $PSScriptRoot 'ScheduleIT.PackageCli.ps1')
    $code = @(Invoke-SitPackageCli -Verb $Verb -Target @($Target) -Template $Template -Values $Values -Param @($Param | ForEach-Object { "$_" -split ',' } | Where-Object { $_ }) -DryRun:$DryRun -Out $Out -Library @($Library | ForEach-Object { "$_" -split ',' } | Where-Object { $_ }) -Portal $Portal -Prefix $Prefix)
    exit ([int]$code[-1])
}

if (-not $Account) { $Account = $env:SCHEDULEIT_STORAGE }
if (-not $Account) { try { $Account = (Get-SitAgentConfig).storageAccount } catch { } }
if (-not $Account) { throw 'storage account unknown: pass -Account or set SCHEDULEIT_STORAGE' }
$who = "$env:USERDOMAIN\$env:USERNAME@$env:COMPUTERNAME"

# ---- job list I/O ---------------------------------------------------------------------------------------------
function Get-List { $b = Get-SitBlob -Account $Account -Container config -Name jobs.json; if (-not $b) { throw 'config/jobs.json not found in storage' }; @{ List = ($b.Content | ConvertFrom-Json -AsHashtable); ETag = $b.ETag; Version = $b.VersionId } }
function Save-List([hashtable]$Cur, [string]$What, [string]$Details) {
    $p = Test-SitJobList $Cur.List
    if ($p) { $p | ForEach-Object { Write-Host "  x $_" -ForegroundColor Red }; throw "change refused: $($p.Count) rule violation(s); nothing was saved" }
    # EDITIONS-1: the same edition check as the agent - a NEW or changed Pro setting on Community is refused (the saved list
    # is read again as the "before"; the save below is bound to the same ETag)
    $was = Get-SitBlob -Account $Account -Container config -Name jobs.json
    if ($was) { $why = Test-SitEditionChange -Before ($was.Content | ConvertFrom-Json -AsHashtable) -After $Cur.List -State { Get-SitEditionNow -Account $Account }; if ($why) { throw "change refused: $why" } }
    $Cur.List.version = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $r = Set-SitBlob -Account $Account -Container config -Name jobs.json -Content (ConvertTo-SitJson $Cur.List) -IfMatch $Cur.ETag
    # the audit row (framework AUDIT-1): the person at the command line; the list is saved already, so a failed audit
    # write is reported (an ACTION REQ line) and never undoes the change
    $null = Write-SitAudit -Action job.edit -Actor $who -ActorSource cli -Target 'joblist|jobs.json' -Details "$What`: $Details" -Reason $Reason `
        -Before @{ versionId = "$($Cur.Version)" } -After @{ op = $What; versionId = "$($r.VersionId)" } -Account $Account
    Write-Host "saved ($What). The agent applies it within ~1 minute." -ForegroundColor Green
}
function Select-Jobs([hashtable]$L) {
    $sel = @($L.jobs | Where-Object { $j = $_; ($Name | Where-Object { $j.id -like $_ }) -or ($Group | Where-Object { $j.group -eq $_ }) })
    if (-not $sel) { throw "no job matches -Name $($Name -join ',') / -Group $($Group -join ',')" }
    return $sel
}
function New-ScheduleFromParams {
    if ($Manual) { return @{ type = 'manual' } }
    if ($Daily) { return @{ type = 'daily'; at = $Daily } }
    if ($EveryMinutes) { $s = @{ type = 'interval'; everyMinutes = $EveryMinutes }; if ($From) { $s.from = $From; $s.to = $To }; return $s }
    if ($MonthDays) { return @{ type = 'monthDays'; days = @($MonthDays); at = $At } }
    if ($FirstWorkday) { return @{ type = 'firstWorkday'; at = $At } }
    if ($Weekly) { return @{ type = 'weekly'; days = @($Weekly); at = $At } }
    return $null
}

# ---- runs -----------------------------------------------------------------------------------------------------
function Get-Runs([int]$DaysBack, [string]$JobId) {
    $cut = (Get-Date).AddDays(-$DaysBack).ToString('yyyyMMdd')
    $f = "PartitionKey ge '$cut'"; if ($JobId) { $f += " and JobId eq '$JobId'" }
    @(Get-SitTableEntity -Account $Account -Table runs -Filter $f)
}
$colors = @{ Succeeded = 'Green'; Running = 'Cyan'; Failed = 'Red'; Refused = 'Red'; TimedOut = 'Red'; Stopped = 'Yellow'; Missed = 'Magenta'; Planned = 'DarkGray' }
function Format-Dur($s) { if ($null -eq $s -or "$s" -eq '') { return '' }; $t = [timespan]::FromSeconds([double]$s); if ($t.TotalHours -ge 1) { $t.ToString('h\:mm\:ss') } else { $t.ToString('m\:ss') } }
function LocalTime($u) { if (-not $u) { return $null }; ([datetime]$u).ToLocalTime() }

function Show-Today {
    $l = (Get-List).List
    $now = Get-Date
    $runs = @(Get-SitTableEntity -Account $Account -Table runs -Filter "PartitionKey eq '$($now.ToString('yyyyMMdd'))'")
    $agent = @(Get-SitTableEntity -Account $Account -Table agents -Filter "PartitionKey eq 'agent'")
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($j in ($l.jobs | Where-Object { -not $Group -or $_.group -in $Group })) {
        $jr = @($runs | Where-Object JobId -eq $j.id | Sort-Object StartUtc)
        if ($j.schedule.type -eq 'interval') {
            $last = $jr | Select-Object -Last 1
            $bad = @($jr | Where-Object Status -in 'Failed', 'Refused', 'TimedOut').Count
            $st = if (-not $j.enabled) { 'inactive' } elseif ($last) { $last.Status } else { 'Planned' }
            $rows.Add([pscustomobject]@{ Group = $j.group; Time = (Format-SitSchedule $j.schedule); Job = $j.id; Status = $st; Duration = (Format-Dur $last.DurationSec); Info = "$($jr.Count) run(s) today, $bad failed$(if ($last) { ', last ' + (LocalTime $last.StartUtc).ToString('HH:mm') })" })
            continue
        }
        $planned = if ($j.enabled) { @(Get-SitRunTimesOnDate $j.schedule $now.Date) } else { @() }
        foreach ($pt in $planned) {
            $r = $jr | Where-Object { $s = LocalTime $_.StartUtc; $s -ge $pt.AddMinutes(-2) -and $s -le $pt.AddMinutes(30) -and $_.Trigger -eq 'schedule' } | Select-Object -First 1
            if ($r) {
                $info = if ($r.Status -eq 'Running') { "running $(Format-Dur ((Get-Date).ToUniversalTime() - [datetime]$r.StartUtc).TotalSeconds), task $($r.CurrentTask)" } else { $r.Message }
                $rows.Add([pscustomobject]@{ Group = $j.group; Time = $pt.ToString('HH:mm'); Job = $j.id; Status = $r.Status; Duration = (Format-Dur $r.DurationSec); Info = $info })
            } elseif ($j['enabledSinceUtc'] -and $pt -lt (ConvertTo-SitUtc $j['enabledSinceUtc']).ToLocalTime()) {
                # due before this job moved to ScheduleIT - VisualCron owned that slot (same as the portal)
                $rows.Add([pscustomobject]@{ Group = $j.group; Time = $pt.ToString('HH:mm'); Job = $j.id; Status = 'before move'; Duration = ''; Info = 'ran in VisualCron (before the move to ScheduleIT)' })
            } elseif ($pt -lt $now.AddMinutes(-5)) {
                $rows.Add([pscustomobject]@{ Group = $j.group; Time = $pt.ToString('HH:mm'); Job = $j.id; Status = 'Missed'; Duration = ''; Info = 'no run recorded (late or missed)' })
            } else {
                $rows.Add([pscustomobject]@{ Group = $j.group; Time = $pt.ToString('HH:mm'); Job = $j.id; Status = 'Planned'; Duration = ''; Info = '' })
            }
        }
        # ONE row per job for its manual runs (the latest; earlier ones counted). A manual run after a slot that ScheduleIT
        # did not run (VisualCron's / missed) is that slot's catch-up: it fills that row instead of adding one.
        $man = @($jr | Where-Object Trigger -ne 'schedule')
        if ($man) {
            $r = $man[-1]; $rt = LocalTime $r.StartUtc
            $more = if ($man.Count -gt 1) { " ($($man.Count) manual runs today)" } else { '' }
            # ... and a rerun after a FAILED slot is that slot's second attempt (owner 2026-11-20: "why does some job exist twice")
            $slot = $rows | Where-Object { $_.Job -eq $j.id -and $_.Status -in 'before move', 'Missed', 'Failed', 'Refused', 'TimedOut' -and $_.Time -le $rt.ToString('HH:mm') } | Select-Object -Last 1
            $info = "$($r.Trigger) by $($r.TriggeredBy) at $($rt.ToString('HH:mm'))$more $($r.Message)"
            if ($slot) {
                $was = switch ($slot.Status) { 'before move' { 'VisualCron ran it' } 'Missed' { 'missed' } default { "$($slot.Status.ToLower()) at $($slot.Time) ($($slot.Info))" } }
                $slot.Info = "$was; rerun $info"
                $slot.Status = $r.Status; $slot.Duration = Format-Dur $r.DurationSec
            } else {
                $rows.Add([pscustomobject]@{ Group = $j.group; Time = $rt.ToString('HH:mm'); Job = $j.id; Status = $r.Status; Duration = (Format-Dur $r.DurationSec); Info = $info })
            }
        }
    }
    Write-Host ("ScheduleIT - today {0}   ({1})" -f $now.ToString('yyyy-MM-dd HH:mm:ss'), $(if ($env:SIT_SQL) { "sql $env:SIT_SQL" } else { "storage $Account" })) -ForegroundColor White
    foreach ($a in $agent) { $age = [int]((Get-Date).ToUniversalTime() - [datetime]$a.HeartbeatUtc).TotalSeconds; Write-Host ("agent {0}: heartbeat {1}s ago, job list {2} {3}" -f $a.RowKey, $age, $a.JobListVersion, $a.LastError) -ForegroundColor $(if ($age -gt 120 -or $a.LastError) { 'Red' } else { 'DarkGray' }) }
    foreach ($g in ($rows | Group-Object Group | Sort-Object Name)) {
        $sum = ($g.Group | Group-Object Status | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
        Write-Host "`n== $($g.Name)  ($sum)" -ForegroundColor White
        foreach ($r in ($g.Group | Sort-Object Time)) {
            Write-Host ('  {0,-12} {1,-36} ' -f $r.Time, $r.Job) -NoNewline
            Write-Host ('{0,-10}' -f $r.Status) -ForegroundColor ($colors[$r.Status] ?? 'Gray') -NoNewline
            Write-Host (' {0,8}  {1}' -f $r.Duration, $r.Info)
        }
    }
}

function Write-LogLine([string]$line) {
    $c = if ($line -match '^\[stderr\]|\[(ERROR|FAIL|FAILED)\]|\bFAILED\b') { 'Red' } elseif ($line -match '\[WARN') { 'Yellow' } elseif ($line -match '\[OK\]|SUCCESS') { 'Green' } elseif ($line -match '\[scheduleit\]') { 'Cyan' } else { 'Gray' }
    Write-Host $line -ForegroundColor $c
}

function Watch-Run($r) {
    Write-Host "== run $($r.RowKey)  status $($r.Status)  started $((LocalTime $r.StartUtc).ToString('yyyy-MM-dd HH:mm:ss'))" -ForegroundColor White
    $offset = 0
    while ($true) {
        $b = Get-SitBlob -Account $Account -Container logs -Name $r.LogBlob -Headers @{ Range = "bytes=$offset-" }
        if ($b -and $b.Content) { $offset += [Text.Encoding]::UTF8.GetByteCount($b.Content); $b.Content.TrimEnd("`n").Split("`n") | ForEach-Object { Write-LogLine $_ } }
        $cur = @(Get-SitTableEntity -Account $Account -Table runs -Filter "PartitionKey eq '$($r.PartitionKey)' and RowKey eq '$($r.RowKey)'")[0]
        if ($cur.Status -ne 'Running') {
            Start-Sleep 1
            $b = Get-SitBlob -Account $Account -Container logs -Name $r.LogBlob -Headers @{ Range = "bytes=$offset-" }
            if ($b -and $b.Content) { $b.Content.TrimEnd("`n").Split("`n") | ForEach-Object { Write-LogLine $_ } }
            Write-Host "== $($cur.Status) exit $($cur.ExitCode) in $(Format-Dur $cur.DurationSec) $($cur.Message)" -ForegroundColor ($colors[$cur.Status] ?? 'Gray'); break
        }
        Start-Sleep 3
    }
}

function Send-Command([string]$Action, [string]$JobId, [string]$Partition = $HostName) {
    # cloud jobs: partition 'cloud', carried out by caj-sit-updater (every 15 min). The CLI sends no wake-up: the host
    # identity holds no queue right (only the portal may wake caj-sit-commands, owner/Invardia 2026-11-24).
    $rk = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmssfff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    Set-SitTableEntity -Account $Account -Table commands -Entity @{ PartitionKey = $Partition.ToLowerInvariant(); RowKey = $rk; Action = $Action; JobId = $JobId; RequestedBy = $who; Status = 'Queued'; QueuedUtc = [datetime]::UtcNow }
    Write-Host "queued $Action $JobId ($rk); $(if ($Partition -eq 'cloud') { 'the updater starts it within ~15 min (the portal starts cloud jobs within seconds)' } else { 'the agent picks it up within ~10 s' })"
    return "$($Partition.ToLowerInvariant())|$rk"
}
# NO-SILENT-ACTION-1 (1.2.20, lane l4): run / stop from the CLI - refused BEFORE they are queued when the agent would refuse
# them (Get-SitRunRefusal, the portal's RunGuard rule and texts), then followed until the agent answered: done, refused
# with its reason, or never to be answered (the server was removed). "queued" is never the last word. Ctrl+C stops
# watching only - the command stays queued and the portal's Commands bar keeps following it.
function Send-RunCommands([string]$Action, [object[]]$Jobs) {
    $hs = @{}; foreach ($h in @(Get-SitTableEntity -Account $Account -Table hosts -Filter "PartitionKey eq 'host'")) { $hs["$($h.RowKey)".ToLowerInvariant()] = "$($h.State)" }
    $run = Get-SitRunningJobs -Runs @(Get-Runs 1 $null)
    $keys = @(); $refused = 0
    foreach ($j in $Jobs) {
        $part = if ($j.runner -eq 'cloud') { 'cloud' } else { ([string]$j.host).ToLowerInvariant() }
        if (-not $part) { Write-Host "  x $($j.id) has no server - not sent" -ForegroundColor Red; $refused++; continue }
        $why = Get-SitRunRefusal -Action $Action -JobId $j.id -HostName $part -HostState $hs[$part] -Running $(if ($Action -eq 'stop') { $run.Any.Contains($j.id) } else { $run.Fresh.Contains($j.id) })
        if ($why) { Write-Host "  x not sent: $why" -ForegroundColor Red; $refused++; continue }
        $keys += Send-Command $Action $j.id $part
    }
    if ($keys) { $refused += Watch-Commands $keys $hs }
    if ($refused) { Write-Host "$refused of $(@($Jobs).Count) not done - see above" -ForegroundColor Red }
}
function Watch-Commands([string[]]$Keys, [hashtable]$HostState) {
    $left = [Collections.Generic.List[string]]::new([string[]]$Keys); $bad = 0; $t0 = Get-Date; $said = 0
    while ($left.Count) {
        Start-Sleep 3
        # the server states are read again each round, so a server removed while this follows ends its commands (1.2.20 review G)
        try { foreach ($h in @(Get-SitTableEntity -Account $Account -Table hosts -Filter "PartitionKey eq 'host'")) { $HostState["$($h.RowKey)".ToLowerInvariant()] = "$($h.State)" } } catch { }
        foreach ($k in @($left)) {
            $pk, $rk = $k -split '\|', 2
            $c = @(Get-SitTableEntity -Account $Account -Table commands -Filter "PartitionKey eq '$pk' and RowKey eq '$rk'")[0]
            $st = if (-not $c) { 'Lost' } elseif ("$($c.Status)" -in 'Queued', 'Handling' -and $HostState[$pk] -in 'Removing', 'Revoke', 'Uninstalled', 'Removed') { 'Lost' } else { "$($c.Status)" }
            if ($st -in 'Queued', 'Handling') { continue }
            [void]$left.Remove($k)
            $what = "$($c.Action) $($c.JobId)".Trim()
            switch ($st) {
                'Done' { Write-Host "  ok $what on ${pk}: $($c.Result)" -ForegroundColor Green }
                'Lost' { $bad++; Write-Host "  x $(if ($what) { $what } else { $k }): $(if ($c) { "its server $pk is $($HostState[$pk].ToLowerInvariant()) - nothing will carry it out" } else { 'the command is no longer recorded' })" -ForegroundColor Red }
                default { $bad++; Write-Host "  x $what on ${pk} refused: $(if ("$($c.Result)") { $c.Result } else { $st })" -ForegroundColor Red }
            }
        }
        $m = [int]((Get-Date) - $t0).TotalMinutes
        if ($left.Count -and $m -gt $said) { $said = $m; Write-Host "  ... $($left.Count) still waiting for the server after $m min (a server that is off takes it when it is back) - Ctrl+C stops watching, the command stays queued" -ForegroundColor DarkGray }
    }
    $bad
}

# ---- dispatch -------------------------------------------------------------------------------------------------
switch ("$Noun $Verb".Trim()) {
    'today' { if ($Watch) { while ($true) { Clear-Host; Show-Today; Start-Sleep 5 } } else { Show-Today } }
    'agent' { Get-SitTableEntity -Account $Account -Table agents -Filter "PartitionKey eq 'agent'" | Format-Table RowKey, HeartbeatUtc, JobListVersion, AgentVersion, LastError -AutoSize }
    { $_ -in 'job list', 'job' } {
        $l = (Get-List).List
        $runs = Get-Runs 3 $null
        $l.jobs | Where-Object { $j = $_; (-not $Group -or $j.group -in $Group) -and (-not $Name -or ($Name | Where-Object { $j.id -like $_ })) } |
            Sort-Object group, id | ForEach-Object {
                # never $last here: ForEach-Object runs in the script scope, where $last IS the [int] parameter -Last (the
                # 2026-12-04 cast error "Cannot convert ... PSCustomObject to System.Int32" when a job had a last run)
                $lastRun = $runs | Where-Object JobId -eq $_.id | Sort-Object StartUtc | Select-Object -Last 1
                $next = (Get-SitNextRuns $_.schedule -Count 1) | Select-Object -First 1
                [pscustomobject]@{ Group = $_.group; Id = $_.id; Active = $_.enabled; Runner = $_.runner; Schedule = (Format-SitSchedule $_.schedule)
                    Next = $(if ($_.enabled -and $next) { $next.ToString('MM-dd HH:mm') } else { '' }); Last = $(if ($lastRun) { "$($lastRun.Status) $((LocalTime $lastRun.StartUtc).ToString('MM-dd HH:mm'))" } else { '' }) }
            } | Format-Table -AutoSize
    }
    'job show' {
        $l = (Get-List).List
        foreach ($j in (Select-Jobs $l)) {
            $j | ConvertTo-Json -Depth 6 | Write-Host
            Write-Host "next runs: $(((Get-SitNextRuns $j.schedule -Count 5) | ForEach-Object { $_.ToString('ddd yyyy-MM-dd HH:mm') }) -join ' | ')" -ForegroundColor Cyan
            Get-Runs $Days $j.id | Sort-Object StartUtc -Descending | Select-Object -First 10 |
                Format-Table @{ n = 'Start'; e = { (LocalTime $_.StartUtc).ToString('MM-dd HH:mm:ss') } }, Status, ExitCode, @{ n = 'Dur'; e = { Format-Dur $_.DurationSec } }, Trigger, TriggeredBy, Message -AutoSize
        }
    }
    { $_ -in 'job enable', 'job disable' } {
        $cur = Get-List; $sel = Select-Jobs $cur.List; $on = ($Verb -eq 'enable')
        foreach ($j in $sel) { if ($on -and -not $j.enabled) { $j.enabledSinceUtc = [datetime]::UtcNow.ToString('o') }; $j.enabled = $on }
        Save-List $cur "$Verb" ($sel.id -join ',')
    }
    'job run' {
        if ($Failed) {
            $today = Get-Runs 0 $null
            $ids = $today | Group-Object JobId | ForEach-Object { $_.Group | Sort-Object StartUtc | Select-Object -Last 1 } | Where-Object Status -in 'Failed', 'TimedOut', 'Refused' | ForEach-Object JobId
            if (-not $ids) { Write-Host 'no failed jobs today'; break }
            # 1.2.20 (lane l4): each rerun goes to ITS job's server (or 'cloud') - it went to this computer's partition,
            # where the agent refused every job of another server or of Azure ("not a local job")
            Send-RunCommands 'rerun' @((Get-List).List.jobs | Where-Object { $_.id -in $ids })
        } else { Send-RunCommands 'run' @(Select-Jobs (Get-List).List) }
    }
    'job stop' { Send-RunCommands 'stop' @(Select-Jobs (Get-List).List) }
    'job watch' {
        $j = @(Select-Jobs (Get-List).List)[0]
        $r = Get-Runs 2 $j.id | Sort-Object StartUtc | Select-Object -Last 1
        if (-not $r) { throw "no run of $($j.id) in the last 2 days" }
        Watch-Run $r
    }
    'job log' {
        $j = @(Select-Jobs (Get-List).List)[0]
        $rs = if ($Run) { @(Get-Runs 400 $j.id | Where-Object RowKey -eq $Run) } else { Get-Runs $Days $j.id | Sort-Object StartUtc | Select-Object -Last $Last }
        foreach ($r in $rs) {
            Write-Host "== run $($r.RowKey)  $($r.Status)  exit $($r.ExitCode)  $(Format-Dur $r.DurationSec)  $($r.Trigger)/$($r.TriggeredBy)" -ForegroundColor ($colors[$r.Status] ?? 'White')
            $b = Get-SitBlob -Account $Account -Container logs -Name $r.LogBlob
            if ($b) { $b.Content.TrimEnd("`n").Split("`n") | ForEach-Object { Write-LogLine $_ } }
        }
    }
    { $_ -in 'job history', 'runs' } {
        $id = if ($Name) { @(Select-Jobs (Get-List).List)[0].id } else { $null }
        $rs = Get-Runs $Days $id
        if ($Failed) { $rs = $rs | Where-Object Status -in 'Failed', 'TimedOut', 'Refused', 'Stopped' }
        $rs | Sort-Object StartUtc -Descending | Format-Table @{ n = 'Start'; e = { (LocalTime $_.StartUtc).ToString('MM-dd HH:mm:ss') } }, JobId, Status, ExitCode, @{ n = 'Dur'; e = { Format-Dur $_.DurationSec } }, @{ n = 'CPU s'; e = { $_.CpuSec } }, @{ n = 'MB'; e = { $_.PeakWorkingSetMB } }, Trigger, Message -AutoSize
    }
    'job set-schedule' {
        $cur = Get-List; $sel = Select-Jobs $cur.List; $s = New-ScheduleFromParams
        if (-not $s) { throw 'give one of -Daily / -EveryMinutes / -MonthDays -At / -FirstWorkday -At / -Weekly -At / -Manual' }
        foreach ($j in $sel) {
            $why = Test-SitScheduleChange -Job $j -NewSchedule $s -Rules $cur.List.rules
            if ($why -and -not $OwnerApproved) { throw "$($j.id): $why (pass -OwnerApproved -Reason '...' only with the owner's explicit approval)" }
            $old = Format-SitSchedule $j.schedule; $j.schedule = $s
            Write-Host "$($j.id): $old -> $(Format-SitSchedule $s); next: $(((Get-SitNextRuns $s -Count 5) | ForEach-Object { $_.ToString('ddd MM-dd HH:mm') }) -join ' | ')"
        }
        Save-List $cur 'set-schedule' (($sel.id -join ',') + ' -> ' + (Format-SitSchedule $s) + $(if ($OwnerApproved) { ' (owner-approved)' }))
    }
    'job set-props' {
        # the job's time limit (a package job may not allow more than its package's limits.timeoutMinutes)
        $cur = Get-List; $j = @(Select-Jobs $cur.List)[0]
        if (-not $PSBoundParameters.ContainsKey('TimeoutMinutes')) { throw '-TimeoutMinutes is required' }
        if ($TimeoutMinutes -lt 1 -or $TimeoutMinutes -gt 1440) { throw 'timeout must be 1..1440 minutes' }
        $j.timeoutMinutes = $TimeoutMinutes
        Save-List $cur 'set-props' "$($j.id): timeout -> $TimeoutMinutes min"
    }
    'job clone' {
        $cur = Get-List; $src = @(Select-Jobs $cur.List)[0]
        if (-not $NewId) { throw '-NewId is required' }
        $c = $src | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
        $c.id = $NewId; $c.name = $NewName ? $NewName : "$($src.name) (copy)"; $c.enabled = $false; $c.source = @{ clonedFrom = $src.id }
        $cur.List.jobs += $c
        Save-List $cur 'clone' "$($src.id) -> $NewId (deactivated)"
    }
    'job add' {
        $cur = Get-List; $s = New-ScheduleFromParams; if (-not $s) { $s = @{ type = 'manual' } }
        if ($CloudScript) {   # one of ScheduleIT's own cloud scripts (cloud/jobs) in its own Container Apps job and identity
            if (-not ($NewId -and $NewName -and $Group)) { throw '-NewId, -NewName and -Group are required' }
            if ($CloudScript -cnotmatch '^[a-z]+/Invoke-Sit[A-Za-z]+\.ps1$|^[a-z]+/[A-Z][a-z]+-[A-Za-z]+\.ps1$') { throw "-CloudScript is a script under cloud/jobs, e.g. sit/Invoke-SitWatchApis.ps1" }
            if ($CloudIdentity -cnotmatch '^id-sit-[a-z0-9-]{2,40}$' -or $ContainerJob -cnotmatch '^caj-sit-[a-z0-9-]{2,30}$') { throw '-CloudIdentity id-sit-<name> and -ContainerJob caj-sit-<name> are required for a cloud job' }
            if (@($cur.List.jobs | Where-Object { $_.containerJob -eq $ContainerJob }).Count) { throw "container job $ContainerJob is already used by another job" }
            # never a system job's container or identity, and never a system script (the deploy also binds the identity to
            # the one the rights file names for the container job)
            if ($ContainerJob -in 'caj-sit-watcher', 'caj-sit-updater', 'caj-sit-commands', 'caj-sit-imagepatch' -or $CloudIdentity -in 'id-sit-watcher', 'id-sit-updater', 'id-sit-commands', 'id-sit-imagepatch', 'id-sit-web', 'id-sit-pkgsync' -or
                $CloudScript -in 'sit/Invoke-SitWatcher.ps1', 'sit/Invoke-SitUpdater.ps1', 'sit/Invoke-SitCommands.ps1', 'sit/Invoke-SitPackageRun.ps1') { throw "$NewId would run a ScheduleIT system job, script or identity - refused" }
            $cur.List.jobs += [ordered]@{ id = $NewId; name = $NewName; group = $Group[0]; enabled = $false; description = $Description; runner = 'cloud'; containerJob = $ContainerJob
                cloud = [ordered]@{ rights = "as deploy/sit-identity-rights.json lists for $CloudIdentity"; identity = $CloudIdentity; script = $CloudScript }; schedule = $s; timeoutMinutes = $TimeoutMinutes; source = @{ addedBy = $who }; tasks = @() }
            Save-List $cur 'add' "$NewId (cloud script $CloudScript in $ContainerJob as $CloudIdentity, deactivated)"; break
        }
        if (-not ($NewId -and $NewName -and $Group -and ($Script -or $Package))) { throw '-NewId, -NewName, -Group and -Script (or -Package: an approved script package) are required' }
        $nt = if ($Package) { New-SitPackageTask $TaskName @{ package = $Package; version = $PackageVersion; continueOnError = [bool]$ContinueOnError } }
              else { [ordered]@{ name = $TaskName; type = 'pwsh'; path = $Script; arguments = $Arguments; sha256 = ''; continueOnError = [bool]$ContinueOnError } }
        $null = Set-SitTaskPin $nt
        if ($RightsProfile) {   # a script package in a container (part 3): its own Container Apps job, the profile's identity
            if (-not $Package) { throw '-RightsProfile needs -Package' }
            if ($RightsProfile -cnotmatch '^[a-z][a-z0-9-]{1,30}$' -or $ContainerJob -cnotmatch '^caj-sit-pkg-[a-z0-9-]{1,20}$') { throw '-RightsProfile <name> and -ContainerJob caj-sit-pkg-<name> are required for a container package job' }
            if (@($cur.List.jobs | Where-Object { $_.containerJob -eq $ContainerJob }).Count) { throw "container job $ContainerJob is already used by another job" }
            $cur.List.jobs += [ordered]@{ id = $NewId; name = $NewName; group = $Group[0]; enabled = $false; description = $Description; runner = 'cloud'; containerJob = $ContainerJob
                cloud = [ordered]@{ script = 'sit/Invoke-SitPackageRun.ps1'; identity = "id-sit-pkg-$RightsProfile"; profile = $RightsProfile }
                schedule = $s; timeoutMinutes = $TimeoutMinutes; source = @{ addedBy = $who }; tasks = @($nt) }
            Save-List $cur 'add' "$NewId (package $Package in container $ContainerJob, profile $RightsProfile, deactivated)"; break
        }
        $cur.List.jobs += [ordered]@{ id = $NewId; name = $NewName; group = $Group[0]; enabled = $false; description = $Description; runner = 'local'; host = $HostName; runAs = $RunAs
            schedule = $s; timeoutMinutes = $TimeoutMinutes; source = @{ addedBy = $who }
            tasks = @($nt) }
        Save-List $cur 'add' "$NewId ($(if ($Package) { "package $Package" } else { $Script }), deactivated)"
    }
    'task add' {
        $cur = Get-List; $j = @(Select-Jobs $cur.List)[0]
        if (-not $Script) { throw '-Script is required' }
        if (@($j.tasks) | Where-Object { $_.name -eq $TaskName }) { throw "$($j.id) already has a task '$TaskName' - pass -TaskName (task names are how the portal deletes and reorders tasks)" }
        $nt = [ordered]@{ name = $TaskName; type = 'pwsh'; path = $Script; arguments = $Arguments; sha256 = ''; continueOnError = [bool]$ContinueOnError }; $null = Set-SitTaskPin $nt
        $j.tasks = @($j.tasks) + @($nt)
        Save-List $cur 'task add' "$($j.id) += $TaskName ($Script)"
    }
    'task set' {
        # edit one task of a job (VisualCron "Edit job" parity): -TaskName (default main), -Arguments and/or -Script
        $cur = Get-List; $j = @(Select-Jobs $cur.List)[0]
        $t = @($j.tasks) | Where-Object { $_.name -eq $TaskName } | Select-Object -First 1
        if (-not $t) { throw "$($j.id) has no task '$TaskName' (tasks: $(@($j.tasks).name -join ', '))" }
        $d = @()
        if ($PSBoundParameters.ContainsKey('Arguments')) { $d += "arguments '$($t.arguments)' -> '$Arguments'"; $t.arguments = $Arguments }
        if ($Script) { $d += "script $($t.path) -> $Script"; $t.path = $Script; $null = Set-SitTaskPin $t }
        if (-not $d) { throw 'give -Arguments and/or -Script' }
        Save-List $cur 'task set' "$($j.id)/$TaskName : $($d -join '; ')"
    }
    'job rehash' {
        $cur = Get-List; $sel = Select-Jobs $cur.List; $d = @()
        foreach ($j in $sel) { foreach ($t in @($j.tasks)) { $c = Set-SitTaskPin $t; if ($c) { $d += "$($j.id)/$($t.name): $c" } } }
        if (-not $d) { Write-Host 'hashes unchanged'; break }
        $d | Write-Host
        Save-List $cur 'rehash' ($d -join '; ')
    }
    'job remove' {
        $cur = Get-List; $sel = Select-Jobs $cur.List
        $cur.List.jobs = @($cur.List.jobs | Where-Object { $_.id -notin $sel.id })
        Save-List $cur 'remove' (($sel.id -join ',') + ' (history kept)')
    }
    'runas list' {
        # each server's run-as accounts as its agent reports them (heartbeat Capabilities, ADMIN-UX-1 phase 2)
        foreach ($a in @(Get-SitTableEntity -Account $Account -Table agents -Filter "PartitionKey eq 'agent'" | Where-Object { -not $PSBoundParameters.ContainsKey('HostName') -or $_.RowKey -eq $HostName.ToLowerInvariant() })) {
            if (-not ($a.PSObject.Properties['Capabilities'] -and $a.Capabilities)) { Write-Host "$($a.RowKey): an older agent (no run-as list reported)" -ForegroundColor DarkGray; continue }
            $cap = $a.Capabilities | ConvertFrom-Json
            Write-Host "$($a.RowKey): SYSTEM (always)$(if (-not @($cap.runAs).Count) { ', no gMSA' })" -ForegroundColor White
            foreach ($e in @($cap.runAs)) {
                Write-Host ("  {0,-34} {1,-9} {2}" -f $e.account, $e.state, $(if ($e.checkedUtc) { "checked $((LocalTime $e.checkedUtc).ToString('yyyy-MM-dd HH:mm'))" })) -ForegroundColor $(switch ($e.state) { 'Verified' { 'Green' } 'Failed' { 'Red' } default { 'Cyan' } })
                foreach ($k in @($e.checks | Where-Object { -not $_.ok })) { Write-Host "      x $($k.name): $($k.detail)" -ForegroundColor Red }
            }
        }
    }
    { $_ -in 'runas add', 'runas verify', 'runas remove' } {
        # queued to THAT server's agent, which keeps its own list and runs the checks; waits for its answer (2 min)
        if (-not $PSBoundParameters.ContainsKey('HostName') -or "$RunAs" -notmatch '^[A-Za-z0-9.-]+\\[A-Za-z0-9._-]+\$$') { throw "-HostName <server> and -RunAs 'DOMAIN\gmsa-name$' are required" }
        $h = $HostName.ToLowerInvariant()
        $rk = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmssfff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        Set-SitTableEntity -Account $Account -Table commands -Entity @{ PartitionKey = $h; RowKey = $rk; Action = 'edit'; JobId = ''; Payload = (@{ op = "runas-$Verb"; account = $RunAs } | ConvertTo-Json -Compress); RequestedBy = $who; Reason = $Reason; Status = 'Queued'; QueuedUtc = [datetime]::UtcNow }
        Write-Host "queued runas-$Verb $RunAs to $h; waiting for its answer (a verify takes up to a minute)"
        $until = (Get-Date).AddMinutes(2)
        while ((Get-Date) -lt $until) {
            Start-Sleep 3
            $c = @(Get-SitTableEntity -Account $Account -Table commands -Filter "PartitionKey eq '$h' and RowKey eq '$rk'")[0]
            if ($c -and $c.Status -ne 'Queued') { Write-Host "$($c.Status): $($c.Result)" -ForegroundColor $(if ($c.Status -eq 'Done') { 'Green' } else { 'Red' }); break }
        }
    }
    default { Get-Help $PSCommandPath -Examples }
}
