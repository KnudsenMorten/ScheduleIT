#Requires -Version 7.2
<#
  SitHost -- the server side of ScheduleIT: Task Scheduler reconciler + agent helpers.

  Task Scheduler is only the TIMER. Every local job is one task \ScheduleIT\<job id> whose action is
  pwsh -File <install>\runner\Invoke-SitJob.ps1 -JobId <id>. The task is ALWAYS enabled; a deactivated job has its
  TRIGGERS disabled, so "run now" still works on it (as in VisualCron) while the schedule never fires.
  Schedules Task Scheduler cannot express (first workday) get a superset trigger plus the runner's date gate.
#>
Set-StrictMode -Version 3.0
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'ScheduleIT\ScheduleIT.psm1')

$script:TaskPath = '\ScheduleIT\'
$script:Months = 'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'
$script:WeekDays = @{ Sun = 'Sunday'; Mon = 'Monday'; Tue = 'Tuesday'; Wed = 'Wednesday'; Thu = 'Thursday'; Fri = 'Friday'; Sat = 'Saturday' }

function Get-SitInstallRoot { Split-Path -Parent $PSScriptRoot }

function New-SitTaskTriggerXml([hashtable]$S, [bool]$Enabled) {
    $en = $Enabled.ToString().ToLowerInvariant()
    switch ($S.type) {
        'manual' { return '' }
        'interval' {
            $from = if ($S.ContainsKey('from') -and $S.from) { $S.from } else { '00:00' }
            $dur = if ($S.ContainsKey('to') -and $S.to) { 'PT{0}M' -f ((ConvertTo-SitMinutes $S.to) - (ConvertTo-SitMinutes $from) + 1) } else { 'P1D' }
            return "<CalendarTrigger><Repetition><Interval>PT$([int]$S.everyMinutes)M</Interval><Duration>$dur</Duration><StopAtDurationEnd>false</StopAtDurationEnd></Repetition><StartBoundary>2026-01-01T$($from):00</StartBoundary><Enabled>$en</Enabled><ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay></CalendarTrigger>"
        }
        'daily' { return "<CalendarTrigger><StartBoundary>2026-01-01T$($S.at):00</StartBoundary><Enabled>$en</Enabled><ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay></CalendarTrigger>" }
        'weekly' {
            $days = ($S.days | ForEach-Object { "<$($script:WeekDays[$_])/>" }) -join ''
            return "<CalendarTrigger><StartBoundary>2026-01-01T$($S.at):00</StartBoundary><Enabled>$en</Enabled><ScheduleByWeek><DaysOfWeek>$days</DaysOfWeek><WeeksInterval>1</WeeksInterval></ScheduleByWeek></CalendarTrigger>"
        }
        { $_ -in 'monthDays', 'firstWorkday', 'lastWorkday' } {
            # first/last workday: a superset of days; the runner's date gate (weekends + Danish holidays) picks the exact one
            $dlist = switch ($S.type) { 'firstWorkday' { 1..7 } 'lastWorkday' { 20..31 } default { @($S.days | ForEach-Object { [int]$_ }) } }
            $days = ($dlist | Sort-Object -Unique | ForEach-Object { "<Day>$_</Day>" }) -join ''
            $months = ($script:Months | ForEach-Object { "<$_/>" }) -join ''
            return "<CalendarTrigger><StartBoundary>2026-01-01T$($S.at):00</StartBoundary><Enabled>$en</Enabled><ScheduleByMonth><DaysOfMonth>$days</DaysOfMonth><Months>$months</Months></ScheduleByMonth></CalendarTrigger>"
        }
        default { throw "unsupported schedule type '$($S.type)'" }
    }
}

function New-SitTaskXml([hashtable]$Job, [string]$InstallRoot) {
    $runner = Join-Path $InstallRoot 'runner\Invoke-SitJob.ps1'
    $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    $limit = [int]$Job.timeoutMinutes + 15
    # wait-for (policy.after, phase 5): the runner may wait up to the longest withinMinutes before its tasks start
    if ($Job.Contains('policy') -and $Job.policy -and $Job.policy['after']) { $limit += [int](@($Job.policy.after | Where-Object { $_ } | ForEach-Object { [int]$_['withinMinutes'] }) | Measure-Object -Maximum).Maximum }
    $trig = New-SitTaskTriggerXml $Job.schedule ([bool]$Job.enabled)
    $name = [Security.SecurityElement]::Escape($Job.name)
    @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Author>ScheduleIT</Author><Description>__HASH__ | $name | managed by ScheduleIT - do not edit here</Description></RegistrationInfo>
  <Triggers>$trig</Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate><StartWhenAvailable>false</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable><IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand><Enabled>true</Enabled><Hidden>false</Hidden><RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun><ExecutionTimeLimit>PT$($limit)M</ExecutionTimeLimit><Priority>7</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>$pwsh</Command><Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$runner" -JobId $($Job.id)</Arguments></Exec></Actions>
</Task>
"@
}

function Get-SitDesiredHash([string]$Xml, [string]$RunAs) {
    $b = [Text.Encoding]::UTF8.GetBytes($Xml + '|' + $RunAs)
    'sit:' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($b)).Substring(0, 16).ToLowerInvariant()
}

function Set-SitDataAcl([string[]]$Accounts) {
    # The runner writes logs/runs/pending and reads config/queue as the job's identity: gMSAs need explicit rights.
    $p = Get-SitPaths
    foreach ($acct in ($Accounts | Where-Object { $_ -and $_ -ne 'SYSTEM' } | Sort-Object -Unique)) {
        foreach ($d in $p.Logs, $p.Runs, $p.Pending, $p.Queue) { & icacls.exe $d /grant "$($acct):(OI)(CI)M" /Q | Out-Null }
        & icacls.exe $p.Config /grant "$($acct):(OI)(CI)RX" /Q | Out-Null
    }
}

function Remove-SitDataAcl([string[]]$Accounts) {
    # the reverse of Set-SitDataAcl, for an account that failed its verification or was removed from the server
    $p = Get-SitPaths
    foreach ($acct in ($Accounts | Where-Object { $_ -and $_ -ne 'SYSTEM' } | Sort-Object -Unique)) {
        foreach ($d in $p.Logs, $p.Runs, $p.Pending, $p.Queue, $p.Config) { & icacls.exe $d /remove:g "$acct" /Q | Out-Null }
    }
}

# ---- run-as accounts (ADMIN-UX-1 phase 2): the server's own list + the gMSA verification -------------------------------
# The list lives on the server (state\runas.json, SYSTEM + Administrators only): only this server can mark an account
# Verified. The checks: the account resolves; NetIsServiceAccount (netapi32) says it is a managed service account this
# server may use; its EFFECTIVE SeBatchLogonRight from the local security policy (LSA, with the groups of its real token);
# and a one-off probe task \ScheduleIT\System\Probe-<account> run AS the account, which writes whoami /groups and whether
# it can write its logs and read the job list and the script folders. ScheduleIT never GRANTS the batch right (owner).
function Get-SitRunAsRegistry {
    $f = Join-Path (Get-SitPaths).State 'runas.json'
    if (-not (Test-Path -LiteralPath $f)) { return @{ accounts = @() } }
    $r = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable
    if (-not $r -or -not $r.Contains('accounts') -or $null -eq $r['accounts']) { return @{ accounts = @() } }
    $r['accounts'] = @($r['accounts'] | Where-Object { $_ })
    $r
}
function Save-SitRunAsRegistry([Parameter(Mandatory)][hashtable]$Registry) {
    $f = Join-Path (Get-SitPaths).State 'runas.json'
    $tmp = "$f.tmp"
    $Registry | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $f -Force
}

$script:NativeSrc = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
public static class SitNative {
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    static extern int NetIsServiceAccount(string ServerName, string AccountName, out bool IsService);
    public static int IsServiceAccount(string account, out bool isService) { return NetIsServiceAccount(null, account, out isService); }

    [StructLayout(LayoutKind.Sequential)] struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)] struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [StructLayout(LayoutKind.Sequential)] struct LSA_ENUMERATION_INFORMATION { public IntPtr Sid; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, uint DesiredAccess, out IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern uint LsaEnumerateAccountsWithUserRight(IntPtr PolicyHandle, ref LSA_UNICODE_STRING UserRight, out IntPtr Buffer, out uint CountReturned);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr Buffer);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint Status);
    const uint POLICY_VIEW_LOCAL_INFORMATION = 0x1, POLICY_LOOKUP_NAMES = 0x800, STATUS_NO_MORE_ENTRIES = 0x8000001A;

    // the SIDs the local security policy (incl. what Group Policy applied) lists for a user right - read only
    public static string[] AccountsWithRight(string right) {
        var oa = new LSA_OBJECT_ATTRIBUTES(); oa.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
        IntPtr h;
        uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, POLICY_VIEW_LOCAL_INFORMATION | POLICY_LOOKUP_NAMES, out h);
        if (st != 0) throw new Win32Exception(LsaNtStatusToWinError(st));
        IntPtr name = Marshal.StringToHGlobalUni(right);
        try {
            var us = new LSA_UNICODE_STRING { Buffer = name, Length = (ushort)(right.Length * 2), MaximumLength = (ushort)((right.Length + 1) * 2) };
            IntPtr buf; uint n;
            st = LsaEnumerateAccountsWithUserRight(h, ref us, out buf, out n);
            if (st == STATUS_NO_MORE_ENTRIES) return new string[0];
            if (st != 0) throw new Win32Exception(LsaNtStatusToWinError(st));
            try {
                var r = new string[n]; int sz = Marshal.SizeOf(typeof(LSA_ENUMERATION_INFORMATION));
                for (int i = 0; i < n; i++) {
                    var e = (LSA_ENUMERATION_INFORMATION)Marshal.PtrToStructure(IntPtr.Add(buf, i * sz), typeof(LSA_ENUMERATION_INFORMATION));
                    r[i] = new SecurityIdentifier(e.Sid).Value;
                }
                return r;
            } finally { LsaFreeMemory(buf); }
        } finally { Marshal.FreeHGlobal(name); LsaClose(h); }
    }
}
'@
function Initialize-SitNative { if (-not ('SitNative' -as [type])) { Add-Type -TypeDefinition $script:NativeSrc -Language CSharp } }

function Invoke-SitRunAsVerify {
    <# Runs every check for one account ON this server and returns the checks (name, ok, detail). Grants the account the
       data-folder rights (Set-SitDataAcl) so the probe can prove them; the caller revokes them when the verdict is Failed. #>
    param([Parameter(Mandatory)][string]$Account, [string[]]$AllowedRoots = @(), [int]$TimeoutSec = 75)
    $checks = [System.Collections.Generic.List[object]]::new()
    $p = Get-SitPaths
    # 1. the account resolves to a SID in the domain
    $sid = $null
    try { $sid = ([Security.Principal.NTAccount]::new($Account)).Translate([Security.Principal.SecurityIdentifier]).Value; $checks.Add(@{ name = 'account-found'; ok = $true; detail = "found in the domain ($sid)" }) }
    catch {
        $m = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        $checks.Add(@{ name = 'account-found'; ok = $false; detail = "the domain does not know $Account ($m) - create the gMSA first" }); return , $checks.ToArray()
    }
    # 2. a managed service account this server may use (its password retrievable here)
    Initialize-SitNative
    try {
        $isSvc = $false; $st = [SitNative]::IsServiceAccount($Account, [ref]$isSvc)
        $checks.Add($(if ($st -eq 0 -and $isSvc) { @{ name = 'service-account'; ok = $true; detail = 'a managed service account this server may use' } }
            elseif ($st -eq 0) { @{ name = 'service-account'; ok = $false; detail = "not usable as a managed service account on this server: allow the server to retrieve its password (PrincipalsAllowedToRetrieveManagedPassword), then purge the server's tickets (klist -li 0x3e7 purge) or reboot" } }
            else { @{ name = 'service-account'; ok = $false; detail = "NetIsServiceAccount failed with status 0x$('{0:X8}' -f $st)" } }))
    } catch { $checks.Add(@{ name = 'service-account'; ok = $false; detail = "NetIsServiceAccount: $($_.Exception.Message)" }) }
    # 3. the probe task AS the account (proves the logon, the token's groups, the folders)
    $safe = ($Account -replace '[^A-Za-z0-9-]', '-').Trim('-')
    $tn = "Probe-$safe"; $tp = '\ScheduleIT\System\'
    # the result file (review 1.2.16 L): a RANDOM name in a folder only SYSTEM and Administrators can write (no inherited
    # rights), created here first; the account gets Modify on THAT file only - another job's account cannot plant or
    # overwrite a result. The account reaches it through the folder by traverse (bypass traverse checking).
    $outDir = Join-Path $p.Root 'probe'
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    & icacls.exe $outDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /Q | Out-Null
    $out = Join-Path $outDir ('probe-' + [guid]::NewGuid().ToString('N') + '.json')
    New-Item -ItemType File -Path $out -Force | Out-Null
    & icacls.exe $out /grant "$($Account):M" /Q | Out-Null
    Set-SitDataAcl @($Account)
    $probe = Join-Path $PSScriptRoot 'Invoke-SitProbe.ps1'
    $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    $write = (@($p.Logs, $p.Runs, $p.Pending, $p.Queue) -join '|')
    $read = (@(@($p.Config) + @($AllowedRoots | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) -join '|')
    $probeJson = ''; $startFail = $null
    try {
        $act = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$probe`" -Out `"$out`" -Write `"$write`" -Read `"$read`""
        $pr = New-ScheduledTaskPrincipal -UserId $Account -LogonType Password -RunLevel Highest   # the same principal a job gets
        $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskPath $tp -TaskName $tn -Action $act -Principal $pr -Settings $set -Description 'ScheduleIT run-as check - removed when done' -Force | Out-Null
        $t0 = Get-Date
        Start-ScheduledTask -TaskPath $tp -TaskName $tn
        $deadline = $t0.AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            $t = Get-ScheduledTask -TaskPath $tp -TaskName $tn -ErrorAction SilentlyContinue
            if ((Test-Path -LiteralPath $out) -and (Get-Item -LiteralPath $out).Length -gt 0 -and $t -and "$($t.State)" -ne 'Running') { break }
            $i = if ($t) { $t | Get-ScheduledTaskInfo } else { $null }
            if ($i -and "$($t.State)" -ne 'Running' -and $i.LastRunTime -and $i.LastRunTime -ge $t0.AddSeconds(-2) -and [long]$i.LastTaskResult -notin 0, 267009, 267011) { $startFail = [long]$i.LastTaskResult; break }
        }
        if (Test-Path -LiteralPath $out) { $probeJson = Get-Content -LiteralPath $out -Raw }
        elseif ($null -eq $startFail) { $i = Get-ScheduledTask -TaskPath $tp -TaskName $tn -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue; if ($i) { $startFail = [long]$i.LastTaskResult } }
    } catch { $checks.Add(@{ name = 'probe-ran'; ok = $false; detail = "the probe task could not be created as $($Account): $($_.Exception.Message)" }) }
    finally {
        Unregister-ScheduledTask -TaskPath $tp -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }
    $groups = @()
    # the result counts only when it comes from the account's own token (its SID = the account's, review 1.2.16 L)
    if ("$probeJson".Trim()) { $pr2 = Read-SitProbeResult $probeJson -ExpectedSid $sid; $groups = @($pr2.groupSids); foreach ($c in $pr2.checks) { $checks.Add($c) } }
    elseif (-not @($checks | Where-Object { $_.name -eq 'probe-ran' })) { $checks.Add(@{ name = 'probe-ran'; ok = $false; detail = $(if ($null -ne $startFail) { Get-SitProbeStartFailure $startFail } else { 'the probe wrote no result' }) }) }
    # 4. the EFFECTIVE batch logon right (with the token's real groups when the probe ran)
    try {
        $hold = @([SitNative]::AccountsWithRight('SeBatchLogonRight')); $deny = @([SitNative]::AccountsWithRight('SeDenyBatchLogonRight'))
        if (-not $groups) { $groups = @(Get-SitWellKnownSids $sid) }
        $names = @{}; foreach ($s in @($hold + $deny)) { try { $names["$s".ToUpperInvariant()] = ([Security.Principal.SecurityIdentifier]::new($s)).Translate([Security.Principal.NTAccount]).Value } catch { } }
        $b = Test-SitBatchRight -AccountSid $sid -GroupSids $groups -Holders $hold -Denied $deny -Names $names
        $checks.Add(@{ name = 'batch-logon-right'; ok = $b.ok; detail = $b.detail })
    } catch { $checks.Add(@{ name = 'batch-logon-right'; ok = $false; detail = "could not read the local security policy: $($_.Exception.Message)" }) }
    , $checks.ToArray()
}

function Sync-SitScheduledTasks {
    <#
      Converges \ScheduleIT\* to the local job list for this host. Returns a change list.
      -WhatIf shows what would change.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([hashtable]$JobList = (Read-SitJobList), [string]$HostName = $env:COMPUTERNAME, [switch]$Paused)
    $root = Get-SitInstallRoot
    $changes = [System.Collections.Generic.List[string]]::new()
    $mine = @($JobList.jobs | Where-Object { $_.runner -eq 'local' -and ([string]$_.host).ToLowerInvariant() -eq $HostName.ToLowerInvariant() })
    $existing = @{}
    foreach ($t in @(Get-ScheduledTask -TaskPath $script:TaskPath -ErrorAction SilentlyContinue)) { $existing[$t.TaskName] = $t }

    Set-SitDataAcl @($mine | ForEach-Object { $_.runAs })

    foreach ($j in $mine) {
        # a PAUSED server keeps every task but with its triggers off (resume = reconcile again without -Paused)
        if ($Paused) { $j = $j.Clone(); $j.enabled = $false }
        $xml = New-SitTaskXml $j $root
        $hash = Get-SitDesiredHash $xml $j.runAs
        $xml = $xml.Replace('__HASH__', $hash)
        $cur = $existing[$j.id]
        if ($cur -and $cur.Description -and $cur.Description.StartsWith($hash)) { continue }
        $verb = if ($cur) { 'update' } else { 'create' }
        if ($PSCmdlet.ShouldProcess("$($script:TaskPath)$($j.id)", $verb)) {
            Register-ScheduledTask -TaskPath $script:TaskPath -TaskName $j.id -Xml $xml -Force | Out-Null
            if ($j.runAs -ne 'SYSTEM') {
                $pr = New-ScheduledTaskPrincipal -UserId $j.runAs -LogonType Password -RunLevel Highest
                Set-ScheduledTask -TaskPath $script:TaskPath -TaskName $j.id -Principal $pr | Out-Null
            }
        }
        $changes.Add("$verb $($j.id) [$(Format-SitSchedule $j.schedule), $(if ($j.enabled) { 'active' } else { 'inactive' }), $($j.runAs)]")
    }
    foreach ($name in $existing.Keys) {
        if ($mine.id -contains $name) { continue }
        if ($PSCmdlet.ShouldProcess("$($script:TaskPath)$name", 'delete')) { Unregister-ScheduledTask -TaskPath $script:TaskPath -TaskName $name -Confirm:$false }
        $changes.Add("delete $name (not in the job list)")
    }
    return , $changes.ToArray()
}

function Get-SitTaskState([string]$JobId) {
    $t = Get-ScheduledTask -TaskPath $script:TaskPath -TaskName $JobId -ErrorAction SilentlyContinue
    if (-not $t) { return $null }
    $i = $t | Get-ScheduledTaskInfo
    [pscustomobject]@{ JobId = $JobId; State = "$($t.State)"; NextRun = $i.NextRunTime; LastRun = $i.LastRunTime; LastResult = $i.LastTaskResult; RunAs = $t.Principal.UserId }
}

function Repair-SitAgentTask {
    <# The agent's watchdog (1.2.16, agreed with Invardia 2026-12-01) ends a hung agent; the agent task must then start it
       again within a few minutes. Both installers register a repeating trigger (every 5 min, IgnoreNew). A task that
       lacks one (Test-SitAgentTaskSettings) gets it added here - the agent calls this ONCE when it starts. The time
       limit stays as it is (none, PT0S) and the running instance is not touched. -Log gets one line when it added one. #>
    param([scriptblock]$Log = { param($m) })
    $t = Get-ScheduledTask -TaskPath '\ScheduleIT\System\' -TaskName 'Agent' -ErrorAction SilentlyContinue
    if (-not $t) { return }
    $iv = @($t.Triggers | Where-Object { $_.Repetition -and $_.Repetition.Interval } | ForEach-Object { "$($_.Repetition.Interval)" })
    $why = Test-SitAgentTaskSettings -Intervals $iv
    if (-not $why) { return }
    $every = New-ScheduledTaskTrigger -Once -At ([datetime]::Today) -RepetitionInterval (New-TimeSpan -Minutes 5)
    Set-ScheduledTask -TaskPath '\ScheduleIT\System\' -TaskName 'Agent' -Trigger (@($t.Triggers) + $every) | Out-Null
    & $Log "agent task \ScheduleIT\System\Agent: $why (added, so the watchdog's restart works)"
}

Export-ModuleMember -Function New-SitTaskXml, New-SitTaskTriggerXml, Sync-SitScheduledTasks, Get-SitTaskState, Set-SitDataAcl, Get-SitInstallRoot,
    Remove-SitDataAcl, Get-SitRunAsRegistry, Save-SitRunAsRegistry, Invoke-SitRunAsVerify, Repair-SitAgentTask
