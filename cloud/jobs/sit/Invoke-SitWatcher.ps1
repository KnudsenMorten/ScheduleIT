#Requires -Version 7.2
<#
  Invoke-SitWatcher.ps1 -- ScheduleIT's dead-man's switch (cloud job caj-sit-watcher, every 5 min). Runs in Azure, so
  it still alarms when a server itself is down. ONE open alert per problem (framework ALERT-MAIL-1, 1.2.22; table 'alerts',
  PartitionKey 'open', key <type>|<object>): one mail when it starts, at most one 'still happening (N times)' reminder a day,
  one 'resolved' mail when it clears. Each mail says what happened, the likely cause (from the run's log and data), what
  ScheduleIT already did and the next step, with a link. The alert level (Settings, sit.settings AlertLevel) filters the
  MAILS only; every alert is recorded (Health > Alerts, this job's log):

    FAILED   a run ended Failed / Refused / TimedOut / Blocked  (with the last 40 log lines)
    SILENT   a run is 'Running' but its heartbeat is > 10 min old (runner killed, host down)
    MISSED   an enabled job's planned start passed 15 min ago with no run since (an interval job: only inside its from-to
             window, counted from the window's first planned time - Test-SitIntervalMissed); a start inside a
             maintenance window is not missed, but a 'catchup' window's catch-up run is expected when it ends
    LATE     a job with policy.sla.finishBy has not finished successfully by then (Get-SitLateRuns)
    Recipients: SIT_ALERT_TO + the job's own (policy.alerts.to) + its group's (rules.alerting.groups) - Get-SitAlertRecipients
    AGENT    a host agent's heartbeat is > 5 min old, or it refused a job list
    UNDELIVERED  a server could not send finished runs' results after its tries (the agent's heartbeat Undelivered)

  Mail: Microsoft Graph sendMail FROM the M365 shared mailbox in SIT_ALERT_FROM (owner 2026-11-19: "shared mailbox in
  m365"), as the watcher's managed identity (Mail.Send, scoped to that mailbox by an Exchange RBAC-for-Applications
  management scope). Environment: SIT_STORAGE, SIT_ALERT_FROM, SIT_ALERT_TO (comma list), AZURE_CLIENT_ID.
#>
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT/ScheduleIT.psm1') -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
$acct = $env:SIT_STORAGE
# the alert sender and the standard recipients (1.2.19, Invardia's ruling 2026-12-04): the portal's Alerts settings
# (sit.settings AlertFrom / AlertTo, read with SELECT only) win; the install's -AlertFrom / -AlertTo (this job's
# SIT_ALERT_FROM / SIT_ALERT_TO) is only the first value. The settings that are used are recorded for the portal.
$settingRows = @()
if (Test-SitSqlStore) {
    try { $settingRows = @(Invoke-SitSql -Auth $auth -Query "SELECT Name, Value, SetUtc FROM sit.settings WHERE Name IN (N'AlertFrom', N'AlertLevel', N'AlertTo', N'GetStartedOpen', N'MailScopeProbe', N'WebAppAlwaysOn')") }
    catch { Write-SitLog "the portal's mail settings could not be read - the install's values are used: $(("$_" -split "`n")[0])" WARN }
}
$mailCfg = Resolve-SitAlertMailSettings -Rows $settingRows -EnvFrom "$env:SIT_ALERT_FROM" -EnvTo "$env:SIT_ALERT_TO"
$to = @($mailCfg.To)
# ALERT-MAIL-1 point 3 (1.2.22): the alert level the portal's Settings card saved (sit.settings AlertLevel, SELECT only):
# Critical only / Standard (the default; also when nothing is stored or it cannot be read) / Everything, per job group too
$alertLevel = ConvertFrom-SitAlertLevelSetting "$(@($settingRows | Where-Object Name -eq 'AlertLevel')[0].Value)"
# ---- the Mail.Send scope self-check, and which sender is used (security review of 858ff23 M1 + L2; round 2 of 9834d5f
# N-M1 + L-a, product round 2 H) -------------------------------------------------------------------------------------------
# Two test sends that can never be delivered (no recipient): AS the sender (400 = allowed) and AS the install's fixed
# probe mailbox (SIT_MAIL_PROBE, outside the Exchange scope: 403 = Mail.Send is limited) - Get-SitSenderVerdict. Run AT ONCE
# when the wanted sender differs from the one last checked, else once per 24 h whatever the state (Test-SitScopeCheckDue).
# alerts/uplink/mailscope = the last check (State, Why, From); alerts/uplink/mailverified = the last VERIFIED sender, which
# ONLY a verified result writes. A sender set in the portal is used only once verified; until then the last verified
# sender, or none (Select-SitAlertSender) - one failed check of a new sender never stops the mail from the verified one.
$probeBody = '{"message":{"subject":"ScheduleIT scope check (never sent)","body":{"contentType":"Text","content":"-"},"toRecipients":[]},"saveToSentItems":false}'
$graphSend = { param($mb) $tk = Get-SitAccessToken -Resource Graph -Auth $auth
    [int](Invoke-WebRequest -Method Post -Uri "https://graph.microsoft.com/v1.0/users/$([uri]::EscapeDataString($mb))/sendMail" -Headers @{ Authorization = "Bearer $tk" } -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($probeBody)) -SkipHttpErrorCheck -TimeoutSec 30).StatusCode }
$scopeFailed = $false; $scopeState = ''
$msRow = @(try { Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'mailscope'" -Auth $auth } catch { })
$mvRow = @(try { Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'mailverified'" -Auth $auth } catch { })
# the last VERIFIED sender: its own row; before 1.2.19 only a verified mailscope record (made for the install's sender)
$verifiedFrom = if ($mvRow -and "$($mvRow[0].From)") { "$($mvRow[0].From)" } elseif ($msRow -and "$($msRow[0].State)" -eq 'verified') { if ("$($msRow[0].From)") { "$($msRow[0].From)" } else { $mailCfg.InstallFrom } } else { '' }
# a verified record from before 1.2.19 is carried over to its own row ONCE, before this run's check can overwrite mailscope
# (review F of d78e2cf: otherwise the fallback above lasts exactly one run)
if ($verifiedFrom -and -not ($mvRow -and "$($mvRow[0].From)")) {
    try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailverified'; From = $verifiedFrom; AtUtc = [datetime]::UtcNow } -Auth $auth }
    catch { Write-SitLog "the verified sender could not be recorded: $(("$_" -split "`n")[0])" WARN }
}
$wantFrom = $mailCfg.From
# the probe mailbox: the portal's setting (sit.settings MailScopeProbe, Get Started / Alert mail), else the install's first
# value (-MailScopeProbe -> SIT_MAIL_PROBE) - ONE store, as for the sender (Invardia 2026-12-05)
$probeMailbox = "$(@($settingRows | Where-Object Name -eq 'MailScopeProbe')[0].Value)".Trim(); if (-not $probeMailbox) { $probeMailbox = "$env:SIT_MAIL_PROBE".Trim() }
if ($msRow) { $scopeState = "$($msRow[0].State)"; $scopeFrom = "$($msRow[0].From)" } else { $scopeFrom = '' }
if (Test-SitScopeCheckDue -Want $wantFrom -LastFrom "$(if ($msRow) { $msRow[0].From })" -LastAtUtc $(if ($msRow) { $msRow[0].AtUtc }) -NowUtc ([datetime]::UtcNow) -Probe $probeMailbox -LastProbe "$(if ($msRow) { $msRow[0].Probe })") {
    try {
        # a check that throws (token, network) returns not-verified with the error: it is recorded below like any other
        # result, so it waits 24 h instead of running again every 5 minutes (1.2.19 review E/F low)
        $chk = Test-SitMailSender -From $wantFrom -Other (Get-SitMailScopeProbe -From $wantFrom -VerifiedFrom $verifiedFrom -InstallFrom $mailCfg.InstallFrom -Probe $probeMailbox) -Send $graphSend
        # a check that could not run keeps the state already on record for this sender (a recorded 'failed' keeps its daily SECURITY
        # mail; 1.2.20 review G, L3) and only notes the attempt
        if ($chk.Error -and $msRow -and "$($msRow[0].From)" -ieq $wantFrom -and "$($msRow[0].State)") { $chk.State = "$($msRow[0].State)" }
        $scopeState = $chk.State; $scopeFrom = $wantFrom
        Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailscope'; State = $chk.State; Why = $chk.Why; From = $wantFrom; Probe = $probeMailbox; AtUtc = [datetime]::UtcNow } -Auth $auth
        if ($chk.State -eq 'verified') {
            $verifiedFrom = $wantFrom
            Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailverified'; From = $wantFrom; AtUtc = [datetime]::UtcNow } -Auth $auth
        }
        Write-SitLog "mail scope self-check for $($wantFrom): $($chk.State) ($($chk.Why))" $(if ($chk.State -eq 'verified') { 'OK' } else { 'WARN' })
    } catch { Write-SitLog "mail scope self-check could not be recorded: $($_.Exception.Message)" WARN }
}
# the recorded check of the wanted sender said failed: the SECURITY alert (raised below) on every run, one key a day
$scopeAlert = Get-SitScopeSecurityAlert -State $scopeState -CheckedFrom $scopeFrom -Want $wantFrom -Day ([TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Copenhagen')))
$scopeFailed = [bool]$scopeAlert
$sender = Select-SitAlertSender -Want $wantFrom -InstallFrom $mailCfg.InstallFrom -VerifiedFrom $verifiedFrom -State $scopeState
if ($sender.Status) { Write-SitLog "alert sender: $($sender.Status)" WARN }
$env:SIT_ALERT_FROM = $sender.From
try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailcfg'; From = $mailCfg.From; Used = $sender.From; Status = $sender.Status; To = ($mailCfg.To -join ','); Source = $mailCfg.Source; InstallFrom = $mailCfg.InstallFrom; InstallTo = ($mailCfg.InstallTo -join ','); InstallProbe = "$env:SIT_MAIL_PROBE".Trim(); Probe = $probeMailbox; AtUtc = [datetime]::UtcNow } -Auth $auth } catch { }
# the mail-send package runner's ONE-mailbox scope, checked DAILY by its own identity (framework ONE-SENDER-1 point 5,
# Invardia ruling 2026-12-05; asked by caj-sit-updater, written by caj-sit-pkg-mail-send to the logs container): failed =
# ONE SECURITY mail a day (below) and the heartbeat's Mail.restriction 'failed'; a check that does not come back is said.
$msView = $null
try {
    $rdJ = { param($n) $b = Get-SitBlob -Account $acct -Container logs -Name $n -Auth $auth; if ($b) { $b.Content | ConvertFrom-Json } }
    $msView = Get-SitMailSendScopeView -Record (& $rdJ '_scope/mail-send.json') -Ask (& $rdJ '_scope/mail-send.ask.json') -Day ([TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Copenhagen')))
    # 1.2.25: the deploy says whether the runner is deployed (SIT_PKG_MAILSEND '1'; '0' only on a read-back 404 = none,
    # whatever the records hold; '' = unknown, the records' view stays and an open alert stays open)
    $msView = Resolve-SitMailSendViewDeployed -View $msView -Flag "$env:SIT_PKG_MAILSEND"
    if ("$env:SIT_PKG_MAILSEND".Trim() -eq '0') { Write-SitLog $msView.Line }
    if ($msView.State -ne 'none') { Write-SitLog $msView.Line $(if ($msView.State -eq 'verified') { 'OK' } else { 'WARN' }) }
    try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailsendscope'; State = $msView.State; Why = $msView.Line; AtUtc = [datetime]::UtcNow } -Auth $auth } catch { }
} catch { Write-SitLog "mail-send scope: the last check could not be read ($(("$_" -split "`n")[0]))" WARN }
# no sender mailbox (an install without -AlertFrom): every check and the heartbeat run, no mail is attempted
$mailOn = [bool]"$env:SIT_ALERT_FROM".Trim() -and $to.Count -gt 0
if (-not $mailOn) { Write-SitLog 'alert mail not configured (no sender mailbox) - the checks and the heartbeat run, no mail is sent' }
$tz = [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Copenhagen')
$nowUtc = [datetime]::UtcNow
$now = [TimeZoneInfo]::ConvertTimeFromUtc($nowUtc, $tz)
function L([datetime]$utc) { [TimeZoneInfo]::ConvertTimeFromUtc($utc.ToUniversalTime(), $tz) }

$list = Read-SitJobListBlob -Account $acct -Auth $auth -AsHashtable
$listMissing = Test-SitJobListMissing
# EDITIONS-1: the daily digest, the findings (ACTION) and the slow-run (DURATION) mails are Pro (Test-SitAlertAllowed); a
# failed, silent, missed, late or agent alert goes out in every edition. An edition that cannot be read holds back nothing.
# Not known yet (no summary, or one that cannot be read) holds back nothing.
$edSummary = Read-SitEditionSummary -Account $acct -Auth $auth
$edState = Get-SitEditionState -Summary $edSummary
$days =@($now.Date.AddDays(-1).ToString('yyyyMMdd'), $now.Date.ToString('yyyyMMdd'))
$runs = @(Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey ge '$($days[0])'" -Auth $auth)
$agents = @(Get-SitTableEntity -Account $acct -Table agents -Filter "PartitionKey eq 'agent'" -Auth $auth)
# 1.2.28 review L3: no job list on an install that has runs or servers is not "a fresh install" - said every run
if ($listMissing -and (@($runs | Where-Object { $_.JobId -notin 'sit-updater', 'sit-watcher', 'sit-commands', 'sit-events', 'sit-support', 'sit-watch-apis' }).Count -or $agents.Count)) {
    Write-SitLog "the job list (config/jobs.json) does not exist, but this install has $(@($runs).Count) run(s) and $($agents.Count) server(s) - it was removed or not written; the checks run on an empty list until it is saved again" WARN
}
$sent = @{}; foreach ($a in @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey ge '$($days[0])'" -Auth $auth)) { $sent[$a.RowKey] = $true }

# ENV-NAME-MASTER + MAIL-3 / MAIL-ENV: the environment's name as Invardia holds it (the updater keeps it), else the
# install's configured name; every mail and the heartbeat use it
$envInfo = Resolve-SitEnvironment -Cache (Read-SitEnvironmentCache -Account $acct -Auth $auth) -Configured "$env:SIT_ENVIRONMENT_NAME"
$verFileM = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo/VERSION'
$mailVersion = if (Test-Path $verFileM) { (Get-Content $verFileM -TotalCount 1).Trim() } else { "$env:SIT_PRODUCT_VERSION" }
# UPLINK-CAUSES "Order and links" (1.2.48; Invardia 2026-12-11: ADD the link, KEEP our own): a customer FAILURE mail (a job's
# FAILED alert, an incident) also links the customer's environment page in Invardia's portal - Invardia's environment id
# from the kept answer (releases/environment.json); unknown = no such line
$invLink = Get-SitInvardiaEnvironmentLink -EnvironmentId "$($envInfo.EnvironmentId)"
function Format-Mail([string]$Kind, [string]$What, [string]$Body, [string]$Type = 'Text') {
    Format-SitMail -Kind $Kind -What $What -Body $Body -BodyType $Type -Environment $envInfo -TenantId "$env:SIT_TENANT_ID" -Version $mailVersion -PortalUrl "$env:SIT_PORTAL_URL"
}
$alerts = [System.Collections.Generic.List[object]]::new()
$jobById = @{}; foreach ($j in $list.jobs) { $jobById[$j.id] = $j }
function Get-JobAlerts([string]$JobId) { $j = $jobById[$JobId]; if ($j -and $j.ContainsKey('policy') -and $j.policy -and $j.policy.ContainsKey('alerts')) { $j.policy.alerts } else { $null } }
# ALERT-MAIL-1 point 2 (1.2.22): ONE problem = ONE key, <type>|<object> (ConvertTo-SitProblemKey drops a time part, so the
# same problem is never a new alert every hour). -Info = the mail's explanation (What / Cause / Done / Next / Link / Extra)
# or a scriptblock that builds it only when a mail is due (a run's log is read only then). A DIGEST is a report, not a
# problem: one a day, under its day key, as before.
function Add-Alert([string]$Key, [string]$Kind, [string]$Subject, $Body, [string]$Type = 'Text', [string]$JobId, $Info = $null, $Count = $null, [string]$Variant = '', [switch]$Event, [string]$Below = '', $Cause = $null) {
    if ($Kind -eq 'DIGEST') {
        $k = $Key -replace '[\\/#?]', '_'
        if (-not $sent.ContainsKey($k) -and -not @($alerts | Where-Object { $_.Key -eq $k })) { $alerts.Add(@{ Key = $k; Kind = $Kind; Subject = $Subject; Body = $Body; Type = $Type; JobId = $JobId; Report = $true }) }
        return
    }
    $k = ConvertTo-SitProblemKey $Key
    if (@($alerts | Where-Object { $_.Key -eq $k })) { return }   # the first one in a cycle counts
    $grp = if ($JobId -and $jobById[$JobId]) { "$($jobById[$JobId].group)" } else { '' }
    # IncCause (ALERT-INCIDENT-GROUP, 1.2.48): a failed run's shared-cause signature (Get-SitIncidentCause) - many jobs with one = one mail
    $alerts.Add(@{ Key = $k; Kind = $Kind; Subject = $Subject; Body = $Body; Type = $Type; JobId = $JobId; Group = $grp; Info = $Info; Count = $Count; Variant = $Variant; Event = [bool]$Event; Below = $Below; IncCause = $Cause })
}
$logCache = @{}
function Get-LogLines($r) {
    if ($logCache.ContainsKey("$($r.LogBlob)")) { return $logCache["$($r.LogBlob)"] }
    $out = @('(log not available)')
    try { $b = Get-SitBlob -Account $acct -Container logs -Name $r.LogBlob -Auth $auth; if ($b) { $out = @($b.Content.TrimEnd("`n").Split("`n")) } } catch { }
    $logCache["$($r.LogBlob)"] = $out
    $out
}
function ConvertTo-Html([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }
function Format-LogHtml([string[]]$Lines) {
    # coloured per level, in a <pre>: Outlook strips 'extra' line breaks from plain-text mail and merges lines
    ($Lines | ForEach-Object {
        $c = if ($_ -match 'ACTION REQ|\[ERROR\]|^\[stderr\]|FAILED') { '#b00020' } elseif ($_ -match '\[WARN') { '#9a6700' } elseif ($_ -match '\[OK\]|SUCCESS') { '#1a7f37' } elseif ($_ -match '\[scheduleit\]') { '#0b5cad' } else { '#333' }
        "<span style=""color:$c"">$(ConvertTo-Html $_)</span>"
    }) -join "`n"
}
function New-RunMailBody($r, [string]$Headline) {
    $lines = Get-LogLines $r
    # findings first: what needs action, then errors - not buried in the tail
    $find = @($lines | Where-Object { $_ -match 'ACTION REQ' } | ForEach-Object { ($_ -replace '^\[stderr\]\s*', '') -replace '^\[[^\]]+\]\s*\[ERROR\]\s*', '' })
    if (-not $find) { $find = @($lines | Where-Object { $_ -match '\[ERROR\]|FAILED|REFUSED' -and $_ -notmatch '\[scheduleit\] run .* finished' } | Select-Object -Last 5) }
    $who = if ($r.RunAs -match '^[0-9a-f-]{36}$') { $idNames[$r.RunAs] ?? $r.RunAs } else { $r.RunAs }
    $start = (L ([datetime]$r.StartUtc)).ToString('yyyy-MM-dd HH:mm:ss')
    # a deep link that opens THIS run's log in the portal (ADMIN-UX-1 phase 2); none when the portal address is not set
    $link = Get-SitRunLink -PortalUrl $env:SIT_PORTAL_URL -PartitionKey ([string]$r.PartitionKey) -RowKey ([string]$r.RowKey)
    @"
<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px">
<h3 style="margin:0 0 8px 0;color:#b00020">$(ConvertTo-Html $Headline)</h3>
<table style="border-collapse:collapse;font-size:13px">
<tr><td style="padding:2px 12px 2px 0;color:#666">Job</td><td><b>$(ConvertTo-Html $r.JobName)</b> ($($r.JobId)), group $(ConvertTo-Html $r.Group)</td></tr>
<tr><td style="padding:2px 12px 2px 0;color:#666">Run</td><td>$start (Copenhagen) &middot; $($r.DurationSec) s &middot; exit $($r.ExitCode) &middot; $($r.Status)</td></tr>
<tr><td style="padding:2px 12px 2px 0;color:#666">Where</td><td>$(ConvertTo-Html $r.Host) as $(ConvertTo-Html $who)</td></tr>
<tr><td style="padding:2px 12px 2px 0;color:#666">Started by</td><td>$(ConvertTo-Html $r.Trigger) ($(ConvertTo-Html $r.TriggeredBy))</td></tr>
</table>
$(New-SitMailButton -Url $link -Text 'Open this run in ScheduleIT')<p style="margin:0 0 4px 0;color:#666;font-size:12px">$(if ($link) { 'Its full log, and Run again.' })</p>
$(if ($find) { "<h4 style=""margin:14px 0 4px 0"">Needs attention</h4><ul style=""margin:0"">" + (($find | ForEach-Object { "<li>$(ConvertTo-Html $_)</li>" }) -join '') + '</ul>' })
<p style="margin:12px 0 4px 0">Rerun: <code>scheduleit job run -Name $($r.JobId)</code> &middot; full log: <code>scheduleit job log -Name $($r.JobId)</code></p>
<h4 style="margin:14px 0 4px 0">Log (last 60 lines)</h4>
<pre style="font-family:Consolas,monospace;font-size:12px;background:#f6f8fa;padding:8px;border:1px solid #ddd;white-space:pre-wrap">$(Format-LogHtml ($lines | Select-Object -Last 60))</pre>
</div>
"@
}
# ALERT-MAIL-1 point 1: the explanation of a run's alert - what happened, the likely cause (Get-SitRunAnalysis reads the
# run's log and record), what ScheduleIT already did, the next step - with the run's facts and log below it
function New-RunInfo($r, [string]$What, [switch]$Silent) {
    $ag = $agents | Where-Object RowKey -eq ([string]$r.Host).ToLowerInvariant() | Select-Object -First 1
    $age = if ($ag -and $ag.HeartbeatUtc) { [int]($nowUtc - (ConvertTo-SitUtc $ag.HeartbeatUtc)).TotalMinutes } else { $null }
    $an = Get-SitRunAnalysis -Run $r -Lines (Get-LogLines $r) -AgentAgeMin $age -Silent:$Silent
    @{ What = $What; Cause = $an.Cause; Done = $an.Done; Next = $an.Next
       Link = (Get-SitRunLink -PortalUrl $env:SIT_PORTAL_URL -PartitionKey ([string]$r.PartitionKey) -RowKey ([string]$r.RowKey)); LinkText = 'Open this run in ScheduleIT'
       Extra = (New-RunMailBody $r 'The run') }
}
function New-JobInfo($j, [string]$What, $Analysis) {
    @{ What = $What; Cause = $Analysis.Cause; Done = $Analysis.Done; Next = $Analysis.Next; Link = (Get-SitJobLink -PortalUrl $env:SIT_PORTAL_URL -JobId $j.id); LinkText = 'Open this job in ScheduleIT' }
}
# identity client id -> name, for the mail (cloud runs record the client id of their identity)
$idNames = @{}
if ($env:SIT_IDENTITY_NAMES) { foreach ($p in ($env:SIT_IDENTITY_NAMES -split ';')) { $k, $v = $p -split '=', 2; if ($k) { $idNames[$k] = $v } } }

# FAILED: ONE alert per failing job (key fail|<job>), open while it keeps failing - a job that runs every minute and keeps
# failing never sends a mail every minute (2026-11-19 650 mails from sit-updater); its count is the failed runs since the
# job's last success. It resolves when the job succeeds again: one 'resolved' mail.
# ALERT-QUIET-1 (1.2.29, owner 2026-12-06): it MAILS only after Get-SitAlertMailAfter bad runs in a row (3; 1 for a job that
# runs once a day or less often; policy.alerts.failAfter 1-5); below that it is recorded, not mailed. A run a machine
# restart killed (Interrupted, closed by the agent) neither counts nor clears the streak: it never mails.
$isBad = { param($r) $r.Status -in 'Failed', 'Refused', 'TimedOut', 'Blocked' -and -not ($r.PSObject.Properties['RetryPending'] -and $r.RetryPending) }
$isInterrupted = { param($r) [bool]($r.PSObject.Properties['Interrupted'] -and "$($r.Interrupted)" -in 'True', 'true', '1') }
foreach ($g in ($runs | Where-Object { $_.Status -in 'Succeeded', 'Failed', 'Refused', 'TimedOut', 'Blocked' } | Group-Object JobId)) {
    $streak = [System.Collections.Generic.List[object]]::new()
    foreach ($r in ($g.Group | Sort-Object StartUtc)) { if (& $isInterrupted $r) { continue }; if ($r.Status -eq 'Succeeded') { $streak.Clear() } elseif (& $isBad $r) { $streak.Add($r) } }
    if ($streak.Count -eq 0) { continue }
    $r = $streak[$streak.Count - 1]; $n = $streak.Count
    $more = if ($n -gt 1) { " ($n failed runs in a row since $((L ([datetime]$streak[0].StartUtc)).ToString('HH:mm')))" } else { '' }
    $what = "$($r.JobId) $($r.Status.ToUpper()) at $((L ([datetime]$r.StartUtc)).ToString('yyyy-MM-dd HH:mm')) (Copenhagen) $(if ($r.Runner -eq 'cloud') { 'in Azure' } else { "on $($r.Host)" })$(if ($r.Message) { ' - ' + $r.Message })$more."
    $below = Get-SitAlertQuietHold -Kind FAILED -Count $n -MailAfter (Get-SitAlertMailAfter $jobById[$g.Name] -JobId $g.Name)
    Add-Alert "fail|$($g.Name)" 'FAILED' "ScheduleIT: $($r.JobId) $($r.Status.ToUpper())$(if ($n -gt 1) { " x$n" })" $null 'HTML' $r.JobId -Info @{ Sb = { param($a) New-RunInfo $a.r $a.w }; A = @{ r = $r; w = $what } } -Count $n -Below $below -Cause (Get-SitIncidentCause -Run $r)
}
# ACTION: the job RAN (green) but found something a person must fix ("ACTION REQ:" lines, counted by the runner). One
# open alert per job; a new or changed set of findings (its hash) mails again at once; resolved when a run has none.
foreach ($g in ($runs | Where-Object { $_.Status -ne 'Running' -and $_.EndUtc } | Group-Object JobId)) {
    $r = $g.Group | Sort-Object StartUtc | Select-Object -Last 1
    if (-not ($r.PSObject.Properties['Findings'] -and [int]$r.Findings -gt 0)) { continue }
    $n = [int]$r.Findings
    Add-Alert "action|$($g.Name)" 'ACTION' "ScheduleIT ACTION: $($r.JobId) - $n item(s) need action" $null 'HTML' $r.JobId -Variant "$($r.FindingsHash)" -Info @{ A = @{ r = $r }; Sb = { param($a) $rr = $a.r
        @{ What = "$($rr.JobId) ran fine, but it found $([int]$rr.Findings) item(s) a person must fix (its ACTION REQ lines)."; Cause = 'The job itself reports them: they are listed under Needs attention below.'
           Done = 'Nothing: ScheduleIT does not change what the job found. You get a new mail when the list changes, and a resolved mail when a run finds nothing.'
           Next = 'Fix the items under Needs attention; the next run of the job checks them again.'
           Link = (Get-SitRunLink -PortalUrl $env:SIT_PORTAL_URL -PartitionKey ([string]$rr.PartitionKey) -RowKey ([string]$rr.RowKey)); LinkText = 'Open this run in ScheduleIT'; Extra = (New-RunMailBody $rr 'The run') } } }
}
foreach ($r in $runs) {
    # DURATION: a run that ended in the last 15 min took more than <factor> x its median (last 30 days, >= 5 runs) - a
    # one-off (an event): one alert per job for 24 h
    if ($r.Status -eq 'Succeeded' -and $r.EndUtc -and ($nowUtc - [datetime]$r.EndUtc).TotalMinutes -lt 15 -and [int]$r.DurationSec -ge 60) {
        $al = Get-JobAlerts $r.JobId
        $factor = if ($al -and $al.ContainsKey('durationFactor') -and $al.durationFactor) { [double]$al.durationFactor } else { 3.0 }
        $hist = @(Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey ge '$($now.Date.AddDays(-30).ToString('yyyyMMdd'))' and JobId eq '$($r.JobId)' and Status eq 'Succeeded'" -Auth $auth | Where-Object RowKey -ne $r.RowKey | ForEach-Object { [int]$_.DurationSec } | Sort-Object)
        if ($hist.Count -ge 5) {
            $median = $hist[[math]::Floor($hist.Count / 2)]
            if ($median -gt 0 -and [int]$r.DurationSec -gt $factor * $median) {
                Add-Alert "slow|$($r.JobId)" 'DURATION' "ScheduleIT: $($r.JobId) took $([math]::Round($r.DurationSec / $median, 1))x longer than usual" $null 'HTML' $r.JobId -Event -Info @{ A = @{ r = $r; md = $median; fa = $factor }; Sb = { param($a) $rr = $a.r; $md = $a.md; $fa = $a.fa
                    @{ What = "$($rr.JobId) succeeded, but took $([int]$rr.DurationSec) s; its median over 30 days is $md s (the alert is above $fa x)."
                       Cause = 'More data than usual, a slow system it talks to, or a server that was busy at the time.'; Done = 'Nothing: the run succeeded. One mail a day at most about this job''s run time.'
                       Next = 'If it keeps getting slower, look at the run''s log for the slow step.'
                       Link = (Get-SitRunLink -PortalUrl $env:SIT_PORTAL_URL -PartitionKey ([string]$rr.PartitionKey) -RowKey ([string]$rr.RowKey)); LinkText = 'Open this run in ScheduleIT'; Extra = (New-RunMailBody $rr 'The run') } } }
            }
        }
    }
    elseif ($r.Status -eq 'Running' -and ($nowUtc - [datetime]$r.HeartbeatUtc).TotalMinutes -gt 10) {
        # recorded after 10 min without a heartbeat, MAILED only after 60 (ALERT-QUIET-1 point 2): a restart's run is closed by
        # the agent when the server is back, long before that
        $mins = [int]($nowUtc - [datetime]$r.HeartbeatUtc).TotalMinutes
        Add-Alert "silent|$($r.RowKey)" 'SILENT' "ScheduleIT: $($r.JobId) SILENT (no heartbeat for $mins min)" $null 'HTML' $r.JobId -Below (Get-SitAlertQuietHold -Kind SILENT -SilentMinutes $mins) -Info @{ A = @{ r = $r; m = $mins }; Sb = { param($a) New-RunInfo $a.r "$($a.r.JobId) has been running since $((L ([datetime]$a.r.StartUtc)).ToString('yyyy-MM-dd HH:mm')) (Copenhagen) but has not reported for $($a.m) minutes." -Silent } }
    }
}

# a PAUSED (or removed) server is quiet on purpose: no MISSED / AGENT alerts for it
$hostRows = @(Get-SitTableEntity -Account $acct -Table hosts -Filter "PartitionKey eq 'host'" -Auth $auth)
$quietHosts = @($hostRows | Where-Object { $_.State -ne 'Active' } | ForEach-Object RowKey)
# on-demand test servers: flagged by a SuperAdmin on their HOSTS row (never the agent's channel); offline is not silent
$onDemandHosts = @(Get-SitOnDemandHosts -Hosts $hostRows)
foreach ($j in @($list.jobs | Where-Object { $_.enabled -and $_.schedule.type -ne 'manual' -and ([string]$_.host).ToLowerInvariant() -notin $quietHosts })) {
    $jr = @($runs | Where-Object JobId -eq $j.id)
    # only planned times AFTER the job was activated in ScheduleIT count (before that, VisualCron ran it)
    $since = if ($j.ContainsKey('enabledSinceUtc') -and $j.enabledSinceUtc) { L (ConvertTo-SitUtc $j.enabledSinceUtc) } else { $now }
    $agRow = if ($j.runner -ne 'cloud') { $agents | Where-Object RowKey -eq ([string]$j.host).ToLowerInvariant() | Select-Object -First 1 } else { $null }
    # LATE (policy.sla.finishBy, phase 5): not finished successfully by its deadline - one open alert per job
    foreach ($lt in (Get-SitLateRuns -Job $j -JobList $list -Runs $jr -NowUtc $nowUtc -SinceUtc $(if ($j.ContainsKey('enabledSinceUtc') -and $j.enabledSinceUtc) { ConvertTo-SitUtc $j.enabledSinceUtc } else { $nowUtc }))) {
        $lr = $jr | Sort-Object StartUtc | Select-Object -Last 1
        Add-Alert $lt.key 'LATE' "ScheduleIT: $($j.id) LATE - not finished by $($lt.deadline.ToString('HH:mm'))" $null 'HTML' $j.id -Info @{ A = @{ jj = $j; ag = $agRow; lr = $lr; ltx = $lt }; Sb = { param($x) $jj = $x.jj; $lr = $x.lr; $ltx = $x.ltx
            $a = Get-SitMissedAnalysis -Job $jj -Agent $x.ag -ListVersion "$($list.version)" -NowUtc $nowUtc
            if ($lr -and $lr.Status -eq 'Running') { $a.Cause = "The run that started $((L ([datetime]$lr.StartUtc)).ToString('HH:mm')) is still running: it takes longer than usual." }
            elseif ($lr -and $lr.Status -ne 'Succeeded') { $a.Cause = "Its latest run ended $($lr.Status) - see that run's own alert." }
            New-JobInfo $jj "$($jj.id) ($(Format-SitSchedule $jj.schedule)) should have finished successfully by $($ltx.deadline.ToString('yyyy-MM-dd HH:mm')) (Copenhagen; its run planned $($ltx.planned.ToString('yyyy-MM-dd HH:mm'))). Latest run: $(if ($lr) { "$($lr.Status), started $((L ([datetime]$lr.StartUtc)).ToString('yyyy-MM-dd HH:mm'))" } else { 'none in the last 2 days' })." $a } }
    }
    if ($j.schedule.type -eq 'interval') {
        # MISSED for an interval job counts only INSIDE its from-to window, from the window's first planned time
        # (defect 2026-12-05: billing-invoice-agent, every 5 min 06:00-23:00, mailed "has not run" every hour all night)
        $last = $jr | Sort-Object StartUtc | Select-Object -Last 1
        $lastAt = if ($last) { L ([datetime]$last.StartUtc) } else { $null }
        $mi = Test-SitIntervalMissed -Schedule $j.schedule -NowLocal $now -SinceLocal $since -LastStartLocal $lastAt -Calendar (Get-SitJobCalendar $j $list)
        if ($mi -and -not (Test-SitInMaintenance $list $j $nowUtc)) {
            # the missed starts in a row: every interval since the count began (at least 3 by the time it is raised)
            $miN = [int][math]::Max(1, [math]::Floor(($now - [datetime]$mi.CountFrom).TotalMinutes / [math]::Max(1, [int]$j.schedule.everyMinutes)))
            Add-Alert "missed|$($j.id)" 'MISSED' "ScheduleIT: $($j.id) has not run for > $($mi.LimitMin) min" $null 'HTML' $j.id -Count $miN -Below (Get-SitAlertQuietHold -Kind MISSED -Count $miN -MailAfter (Get-SitAlertMailAfter $j)) -Info @{ A = @{ jj = $j; ag = $agRow; la = $lastAt }; Sb = { param($x) $jj = $x.jj; $la = $x.la
                New-JobInfo $jj "$($jj.id) ($(Format-SitSchedule $jj.schedule)) should start every $($jj.schedule.everyMinutes) minutes, but last started $(if ($la) { $la.ToString('yyyy-MM-dd HH:mm') } else { 'never (in the last 2 days)' }) (Copenhagen)." (Get-SitMissedAnalysis -Job $jj -Agent $x.ag -ListVersion "$($list.version)" -NowUtc $nowUtc) } }
        }
        continue
    }
    $cal = Get-SitJobCalendar $j $list
    $duePts = [System.Collections.Generic.List[datetime]]::new()   # ALERT-QUIET-1: the planned starts looked at, to count the missed ones in a row
    foreach ($d in $now.Date.AddDays(-1), $now.Date) {
        foreach ($pt in (Get-SitRunTimesOnDate $j.schedule $d $cal)) {
            if ($pt -gt $now.AddMinutes(-15) -or $pt -lt $now.AddHours(-26) -or $pt -lt $since) { continue }
            $mw = Test-SitInMaintenance $list $j (ConvertFrom-SitCphWall $pt)
            if ($mw) {   # skipped on purpose; a 'catchup' window's run is due when it ends (one alert per job)
                if (Test-SitCatchUpMissed -Window $mw -Runs $jr -NowUtc $nowUtc) {
                    $end = L (ConvertTo-SitUtc $mw.toUtc)
                    Add-Alert "missed|$($j.id)|cu" 'MISSED' "ScheduleIT: $($j.id) MISSED its catch-up at $($end.ToString('HH:mm'))" $null 'HTML' $j.id -Info @{ A = @{ jj = $j; ag = $agRow; ee = $end }; Sb = { param($x) $jj = $x.jj; $ee = $x.ee
                        $a = Get-SitMissedAnalysis -Job $jj -Agent $x.ag -ListVersion "$($list.version)" -NowUtc $nowUtc
                        New-JobInfo $jj "$($jj.id) ($(Format-SitSchedule $jj.schedule)) was held by a maintenance window in catch-up mode, which ended $($ee.ToString('yyyy-MM-dd HH:mm')); no catch-up run has been recorded." $a } }
                }
                continue
            }
            # a planned run is missed only when NO run started at or after it (a later run - the next planned one or a
            # Run now - means the job runs again: the problem has cleared)
            $duePts.Add($pt)
        }
    }
    # ALERT-QUIET-1: ONE alert per job, counting the planned starts missed in a row since its last start; it mails only from
    # Get-SitAlertMailAfter of them (a daily job: the first)
    $ms = Get-SitMissedStarts -Planned $duePts.ToArray() -Starts @($jr | ForEach-Object { L ([datetime]$_.StartUtc) })
    if ($ms.Count -gt 0) {
        $pt = $ms.First
        Add-Alert "missed|$($j.id)" 'MISSED' "ScheduleIT: $($j.id) MISSED its $($pt.ToString('HH:mm')) run$(if ($ms.Count -gt 1) { " (and $($ms.Count - 1) more)" })" $null 'HTML' $j.id -Count $ms.Count -Below (Get-SitAlertQuietHold -Kind MISSED -Count $ms.Count -MailAfter (Get-SitAlertMailAfter $j)) -Info @{ A = @{ jj = $j; ag = $agRow; pp = $pt; nn = $ms.Count }; Sb = { param($x) $jj = $x.jj; $pp = $x.pp
            New-JobInfo $jj "$($jj.id) ($(Format-SitSchedule $jj.schedule)) was due at $($pp.ToString('yyyy-MM-dd HH:mm')) (Copenhagen)$(if ($x.nn -gt 1) { " and $($x.nn - 1) planned start(s) after it" }) and no run has been recorded since." (Get-SitMissedAnalysis -Job $jj -Agent $x.ag -ListVersion "$($list.version)" -NowUtc $nowUtc) } }
    }
}

foreach ($h in @($list.jobs | Where-Object { $_.runner -eq 'local' -and $_.enabled } | ForEach-Object { ([string]$_.host).ToLowerInvariant() } | Sort-Object -Unique | Where-Object { $_ -notin $quietHosts })) {
    $a = $agents | Where-Object RowKey -eq $h
    $age = if ($a) { ($nowUtc - [datetime]$a.HeartbeatUtc).TotalMinutes } else { [double]::MaxValue }
    if ($age -gt 5) {
        Add-Alert "agent|$h" 'AGENT' "ScheduleIT: agent on $h SILENT" $null 'HTML' -Info @{ A = @{ hh = $h; aa = $a }; Sb = { param($x) $hh = $x.hh; $aa = $x.aa
            @{ What = "The ScheduleIT agent on $hh last reported $(if ($aa) { (L ([datetime]$aa.HeartbeatUtc)).ToString('yyyy-MM-dd HH:mm:ss') + ' (Copenhagen)' } else { 'never' })."
               Cause = 'The server is off, restarting or off the network, or the agent stopped. Its task starts the agent again every 5 minutes, so a longer gap usually means the server or its network.'
               Done = "The jobs on $hh still run from Windows Task Scheduler; only Run now, Stop and job-list changes wait until the agent reports again. You get one 'resolved' mail then."
               Next = "Check that $hh is on and can reach Azure (outbound HTTPS); the Servers page shows its last report."
               Link = (Get-SitViewLink -PortalUrl $env:SIT_PORTAL_URL -View agents); LinkText = 'Open Servers in ScheduleIT' } } }
    }
    elseif ($a.LastError) {
        Add-Alert "agenterr|$h" 'AGENT' "ScheduleIT: agent on $h refused the job list" $null 'HTML' -Info @{ A = @{ hh = $h; aa = $a }; Sb = { param($x) $hh = $x.hh; $aa = $x.aa
            @{ What = "The agent on $hh refused the newest job list."; Cause = "$($aa.LastError)"
               Done = "A guard held: $hh keeps running the job list it had, so no job ran from a list it could not check."
               Next = 'Open the job that was changed last and correct what the agent names above; the agent takes the list again within a minute.'
               Link = (Get-SitViewLink -PortalUrl $env:SIT_PORTAL_URL -View agents); LinkText = 'Open Servers in ScheduleIT' } } }
    }
}
# UNDELIVERED: run results a server could not send to Azure after its tries (the agent's heartbeat Undelivered, 1.2.22):
# ONE alert per server while any is held; the agent keeps trying once a day
foreach ($a in @($agents | Where-Object { $_.PSObject.Properties['Undelivered'] -and "$($_.Undelivered)".Trim() -and ([string]$_.RowKey).ToLowerInvariant() -notin $quietHosts })) {
    $items = @(try { "$($a.Undelivered)" | ConvertFrom-Json } catch { })
    if (-not $items.Count) { continue }
    $hh = ([string]$a.RowKey).ToLowerInvariant()
    Add-Alert "undelivered|$hh" 'UNDELIVERED' "ScheduleIT: $($items.Count) run result(s) from $hh never arrived" $null 'HTML' -Count $items.Count -Info @{ A = @{ hh = $hh; it = $items }; Sb = { param($x) $hh = $x.hh; $it = @($x.it)
        $rows = ($it | Select-Object -First 10 | ForEach-Object { "<li>$(ConvertTo-Html "$($_.jobId)") run $(ConvertTo-Html "$($_.runId)")$(if ($_.rowDone) { ' (its run row is in; the full log is not)' } else { ' (its run row is not in ScheduleIT yet)' })</li>" }) -join ''
        @{ What = "The agent on $hh could not send the result of $($it.Count) finished run(s) to ScheduleIT."; Cause = "The last error: $("$($it[0].lastError)".Trim())"
           Done = "The agent tried 8 times over about 90 minutes, then stopped trying every cycle; it tries once a day and keeps each result on the server (C:\ProgramData\ScheduleIT\pending). A run row that did reach ScheduleIT is used for its own alerts."
           Next = "Check that $hh can reach Azure storage (outbound HTTPS); then restart the agent's task (\ScheduleIT\System\Agent) to send them at once."
           Link = (Get-SitViewLink -PortalUrl $env:SIT_PORTAL_URL -View agents); LinkText = 'Open Servers in ScheduleIT'; Extra = "<ul style=""margin:8px 0 0 0"">$rows</ul>" } } }
}

# ---- daily digest (rules.alerting.digestAt, default 07:00): yesterday + today so far, one mail -------------------------
$digestAt = if ($list.rules.ContainsKey('alerting') -and $list.rules.alerting.digestAt) { $list.rules.alerting.digestAt } else { '07:00' }
$dm = ConvertTo-SitMinutes $digestAt
if (($now.Hour * 60 + $now.Minute) -ge $dm -and -not $sent.ContainsKey("digest|$($now.ToString('yyyyMMdd'))")) {
    $win = @($runs | Where-Object { (L ([datetime]$_.StartUtc)) -ge $now.AddHours(-24) })
    # the digest obeys the alert level (release review of 1.2.22, M3): only the job groups whose level mails a DIGEST
    # (Standard / Everything; a group's own level wins). None = no digest mail today - it is recorded, not mailed
    $dgOk = @(Get-SitDigestGroups -Setting $alertLevel -Groups @($win | ForEach-Object { "$($_.Group)" }))
    # mailed only when at least one group's level takes the digest; with no runs at all, the install's level decides
    # (release review of 1.2.22 round 2: every group at Critical only must not get an empty "No failures" mail)
    $dgMail = ($dgOk.Count -gt 0) -or ($win.Count -eq 0 -and (Test-SitAlertMailable -Kind DIGEST -Level $alertLevel.Level))
    $win = @($win | Where-Object { "$($_.Group)" -in $dgOk })
    $bad = @($win | Where-Object Status -in 'Failed', 'Refused', 'TimedOut', 'Blocked')
    $rows = ($win | Group-Object Group | Sort-Object Name | ForEach-Object {
        $g = $_.Group; "<tr><td>$(ConvertTo-Html $_.Name)</td><td style='text-align:right'>$($g.Count)</td><td style='text-align:right;color:#1a7f37'>$(@($g | ? Status -eq 'Succeeded').Count)</td><td style='text-align:right;color:#b00020'>$(@($g | ? Status -in 'Failed','Refused','TimedOut','Blocked').Count)</td></tr>" }) -join ''
    $failRows = ($bad | Sort-Object StartUtc | ForEach-Object { "<li>$((L ([datetime]$_.StartUtc)).ToString('dd/MM HH:mm')) <b>$(ConvertTo-Html $_.JobId)</b> $($_.Status) - $(ConvertTo-Html $_.Message)</li>" }) -join ''
    $body = "<div style='font-family:Segoe UI,Arial,sans-serif;font-size:14px'><h3 style='margin:0 0 8px;color:#1B4FE4'>ScheduleIT - last 24 hours</h3>" +
        "<p>$($win.Count) run(s), <b style='color:#1a7f37'>$(@($win | ? Status -eq 'Succeeded').Count) succeeded</b>, <b style='color:#b00020'>$($bad.Count) failed</b>.</p>" +
        "<table style='border-collapse:collapse;font-size:13px'><tr><th style='text-align:left;padding-right:16px'>Group</th><th>Runs</th><th>OK</th><th>Failed</th></tr>$rows</table>" +
        $(if ($failRows) { "<h4>Failures</h4><ul>$failRows</ul>" } else { '<p>No failures.</p>' }) + '</div>'
    Add-Alert "digest|$($now.ToString('yyyyMMdd'))" 'DIGEST' "ScheduleIT daily: $($win.Count) runs, $($bad.Count) failed" $body 'HTML'
    if (-not $dgMail) { foreach ($p in @($alerts | Where-Object { $_.Key -eq "digest|$($now.ToString('yyyyMMdd'))" })) { $p.Filtered = "the alert level is $($alertLevel.Level) - the daily digest is recorded, not mailed" } }
}

# the scope self-check found Mail.Send NOT limited to one mailbox: ONE open SECURITY alert while the record says failed
# (its key's day part is dropped: one problem, one mail, a reminder a day), resolved when a check verifies the sender.
# It names the sender that was checked (Get-SitScopeSecurityAlert).
if ($scopeFailed) { Add-Alert $scopeAlert.Key 'SECURITY' $scopeAlert.Subject $scopeAlert.Body }
# the same for the mail-send package runner's own scope check (ONE-SENDER-1 point 5): one open SECURITY alert while it says failed (ALERT-MAIL-1)
if ($msView -and $msView.Alert) { Add-Alert $msView.Alert.Key 'SECURITY' $msView.Alert.Subject $msView.Alert.Body }
# the customer trust layer (CUSTOMER-TRUST-LAYER-1 v4 point 7, owner 2026-12-09 "we must also get warnings when the cert
# expire"; lane l40a): the customer's admins get ONE open alert per certificate - mailed at 30, 14 and 7 days before its
# expiry and at expiry (the stage is the alert's variant: a new stage mails again at once), resolved when it is renewed or
# removed - and one while the layer is set but not carried / has blocks it cannot use, and ONE per episode while the layer
# itself cannot be read (CT-MAIL-5, lane l41a; one key + one variant, so the de-dup mails it once). From the updater's record
# (releases/trust-state.json, no PEM); a record that cannot be read keeps the open ones (no evidence that they cleared).
$trustRec = $null; $trustRead = $true
try { $tb = Get-SitBlob -Account $acct -Container releases -Name (Get-SitTrustStateBlobName) -Auth $auth; if ($tb -and $tb.Content) { $trustRec = $tb.Content | ConvertFrom-Json } }
catch { $trustRead = $false; Write-SitLog "customer trust layer: its record could not be read ($(("$_" -split "`n")[0])) - its open alerts are kept" WARN }
foreach ($ta in @(Get-SitTrustAlerts -Record $trustRec -NowUtc $nowUtc)) {
    # the framework's shared words (CT-MAIL-1..5), title / problem / to-do; never our own text (CUSTOMER-TRUST-LAYER-1 v4 "Text set")
    Add-Alert $ta.Key 'SECURITY' $ta.Title $ta.Problem -Variant $ta.Variant -Info @{ What = $ta.Problem; Next = $ta.ToDo; Link = (Get-SitViewLink -PortalUrl $env:SIT_PORTAL_URL -View settings) }
}

# ---- ALERT-MAIL-1 points 2-4: the open alerts. A problem not seen now is resolved only on evidence; without evidence it
# stays open (-Keep); a job deactivated / removed or a paused server closes its alerts without a mail (-Quiet) ----------
# the open alerts could not be read: no alert mail this cycle (each would count as new and mail again); tried next cycle
$openOk = $true
$openRows = @(try { Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'open'" -Auth $auth } catch { $openOk = $false; Write-SitLog "the open alerts could not be read - no alert mail this cycle: $(("$_" -split "`n")[0])" ERROR })
# the watcher's own scope alert keeps its daily reminder while no check verified the wanted sender (1.2.24): a sender change
# to one whose check is not-verified is no evidence, so the open alert is raised again - never quiet
if ($openOk -and ($sra = Get-SitScopeReminderAlert -OpenRows $openRows -State $scopeState -CheckedFrom $scopeFrom -Want $wantFrom -Day $now -Raised $scopeFailed)) { Add-Alert $sra.Key 'SECURITY' $sra.Subject $sra.Body }
$curKeys = @{}; foreach ($p in $alerts) { if (-not $p.Report) { $curKeys[$p.Key] = $true } }
$keep = [System.Collections.Generic.List[string]]::new(); $quiet = [System.Collections.Generic.List[string]]::new()
foreach ($o in @($openRows | Where-Object { "$($_.State)" -notin 'resolved', 'closed' -and -not $curKeys.ContainsKey([string]$_.RowKey) })) {
    $k = [string]$o.RowKey; $jid = "$($o.JobId)"
    if ($jid) {
        $jo = $jobById[$jid]
        if (-not $jo -or -not $jo.enabled -or ($jo.runner -ne 'cloud' -and ([string]$jo.host).ToLowerInvariant() -in $quietHosts)) { $quiet.Add($k); continue }
        $jr = @($runs | Where-Object JobId -eq $jid)
        $fromUtc = (ConvertTo-SitUtc $o.FirstUtc).AddMinutes(-2)
        switch -regex ($k) {
            '^(fail|action)\|' { if (-not @($jr | Where-Object { $_.Status -ne 'Running' -and $_.EndUtc }).Count) { $keep.Add($k) } }
            '^missed\|' { if (-not @($jr | Where-Object { (ConvertTo-SitUtc $_.StartUtc) -ge $fromUtc }).Count) { $keep.Add($k) } }
            '^late\|' { if (-not @($jr | Where-Object { $_.Status -eq 'Succeeded' -and $_.EndUtc -and (ConvertTo-SitUtc $_.EndUtc) -ge $fromUtc }).Count) { $keep.Add($k) } }
            '^silent\|' { if (-not @($runs | Where-Object { [string]$_.RowKey -eq $k.Substring(7) }).Count) { $quiet.Add($k) } }
        }
    } elseif ($k -match '^(scope|mailsend-scope)(\||$)') {
        # a SECURITY alert of a mail-scope check resolves ONLY when a check VERIFIED the sender (release review of 1.2.22, M1):
        # an unread record, not-checked, not-verified or not-allowed is no evidence - it stays open, no resolved mail, no re-mail
        # no mail-send runner (its view says none: the deploy's SIT_PKG_MAILSEND = '0', 1.2.25; or no record and no ask):
        # nothing is left to check - closed without a mail (recorded as closed)
        switch (Get-SitScopeAlertFate -Key $k -WatcherState $scopeState -WatcherFrom $scopeFrom -Want $wantFrom -MailSendState $(if ($msView) { "$($msView.State)" } else { '' })) { 'keep' { $keep.Add($k) } 'close' { $quiet.Add($k) } }
    } elseif ($k -match '^(agent|agenterr|undelivered)\|(.+)$') {
        if ($Matches[2] -in $quietHosts -or -not @($agents | Where-Object { ([string]$_.RowKey).ToLowerInvariant() -eq $Matches[2] }).Count) { $quiet.Add($k) }
        # a refused job list is no evidence of a fix while its agent is SILENT (the check raises only the silent alert then):
        # kept open until the agent reports again (1.2.22 review LOW, fixed in 1.2.24)
        elseif ($Matches[1] -eq 'agenterr' -and $curKeys.ContainsKey("agent|$($Matches[2])")) { $keep.Add($k) }
    } elseif ($k -match '^trustca\|') {
        # a customer CA alert resolves only on evidence: a FRESH record of the update job that no longer shows it (renewed,
        # removed, carried again, readable again); no record, an unreadable or a stale one keeps it open - and while the layer
        # itself is unreadable, the certificate alerts stay open too (nothing about them is known; lane l41a)
        if (Test-SitTrustAlertKeep -Key $k -Record $trustRec -Read $trustRead -NowUtc $nowUtc) { $keep.Add($k) }
    }
}
$decisions = if (-not $openOk) { @() } else { @(Step-SitOpenAlerts -Open $openRows -Current @($alerts | Where-Object { -not $_.Report }) -Keep $keep.ToArray() -Quiet $quiet.ToArray() -NowUtc $nowUtc) }
Write-SitLog "$($runs.Count) runs, $(@($list.jobs).Count) jobs, $($agents.Count) agent(s) checked; $(@($decisions | Where-Object Action -ne 'kept').Count) open or changed alert(s), $(@($alerts | Where-Object Report).Count) report(s)"
$failed = 0; $nowMin = $now.Hour * 60 + $now.Minute; $proHeld = 0
if (-not $openOk) { $failed++ }
$work = @(@($alerts | Where-Object Report) + @($decisions | Where-Object { $_.Action -notin 'kept' } | ForEach-Object {
    $p = if ($_.Problem) { $_.Problem } else { @{ Key = $_.Key; Kind = "$($_.Row.Kind)"; Subject = "$($_.Row.Subject)"; JobId = "$($_.Row.JobId)"; Group = "$($_.Row.Group)" } }
    @{ Key = $_.Key; Kind = "$($_.Row.Kind)"; Subject = "$($_.Row.Subject)"; JobId = "$($_.Row.JobId)"; Group = "$($_.Row.Group)"; Decision = $_; Problem = $p }
}))
# ALERT-INCIDENT-GROUP (1.2.48; Invardia 2026-12-10, the 31 mails of the 1.2.47 ring 0 deploy): new FAILED alerts that share
# one cause (>= 3 this cycle, or a cause mailed as an incident in the last hour) go out as ONE incident mail naming the jobs,
# their recoveries as ONE resolved mail (Get-SitIncidentPlan); every job keeps its own open row and record. The incidents
# mailed lately: alerts rows uplink / incident|<id>. Unreadable = grouped within this cycle only.
$incRows = @()
try { $incRows = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink'" -Auth $auth | Where-Object { "$($_.RowKey)" -like 'incident|*' }) }
catch { Write-SitLog "the recent incidents could not be read ($(("$_" -split "`n")[0])) - failures are grouped within this cycle only" WARN }
$incPlan = Get-SitIncidentPlan -NowUtc $nowUtc -Incidents $incRows -Items @($work | Where-Object { -not $_.Report } | ForEach-Object {
    $ic = if ($_.Problem -is [System.Collections.IDictionary] -and $_.Problem.Contains('IncCause')) { $_.Problem.IncCause } else { $null }
    [pscustomobject]@{ Key = $_.Key; Kind = $_.Kind; Action = "$($_.Decision.Action)"; CauseId = $(if ($ic) { "$($ic.Id)" } else { '' }); Incident = "$($_.Decision.Row.Incident)" } })
$deferred = [System.Collections.Generic.List[object]]::new()
# the record (alert view) and the open row of one alert decision - after its mail went out or not; returns the failed writes
function Save-AlertRows($d, $res, [string]$lv, [bool]$SentOk, [string]$Why = '') {
    $bad = 0
    # the record of this event (the alert view): SentUtc only when a mail went out (the heartbeat's last mail reads it). Its
    # own try: a record that cannot be written never makes a mail that went out count as unsent (it would go out twice)
    if ($res.Record) {
        $act = if ($res.MailAction) { $res.MailAction } else { $d.Action }
        $rec = @{ PartitionKey = $now.ToString('yyyyMMdd'); RowKey = "$($d.Key)|$act|$($nowUtc.ToString('HHmmss'))"; Kind = "$($d.Row.Kind)"; Subject = "$($d.Row.Subject)"; Action = $act; Level = $lv; Count = [int]$d.Row.Count; Why = $(if ($Why) { $Why } else { $res.Why }); Problem = $d.Key }
        if ("$($d.Row['Incident'])") { $rec.Incident = "$($d.Row['Incident'])" }
        if ($SentOk) { $rec.SentUtc = [datetime]::UtcNow }
        try { Set-SitTableEntity -Account $acct -Table alerts -Entity $rec -Auth $auth | Out-Null } catch { $bad++; Write-SitLog "alert $($d.Key): its record could not be written: $(("$_" -split "`n")[0])" ERROR }
    }
    # the open row: its state, count and last mail (a problem not seen now that stays open is not written)
    if ($d.Action -ne 'kept') {
        $row = @{}; foreach ($kk in $d.Row.Keys) { if ($null -ne $d.Row[$kk]) { $row[$kk] = $d.Row[$kk] } }
        try { Set-SitTableEntity -Account $acct -Table alerts -Entity $row -Auth $auth | Out-Null } catch { $bad++; Write-SitLog "alert $($d.Key): its open row could not be written: $(("$_" -split "`n")[0])" ERROR }
    }
    $bad
}
# ---- Invardia backend (SCHEDULEIT-BACKEND-1, framework §8.4 / §8.17): ONE install = this cloud watcher -------------------
# heartbeat once an hour (an hour counts as sent only after a 2xx), run records for finished user-job runs in end order,
# <= 20 POSTs per cycle ~2.5 s apart, stop at the first non-ok; the watermark (last sent EndUtc + RowKey) lives in
# alerts/uplink. Off until the key secret exists. Never fails the watcher; never logs the key.
# UPLINK-CAUSES "Order and links" (1.2.48, CONF-GAPS-1211 (c)): the RUN RECORDS go FIRST, here - before the alert mails
# below - so Invardia (and its run alert to the owner) has a failed run before the customer's mail about it goes out. The
# heartbeat, setup report, health and guard follow AFTER the mails (they report what the mails did). This block has its
# own try / catch and never exits: a failed or refused post never stops a mail.
# UPDATE-RETRY-AFTER-1 heartbeat clause (1.2.48, CONF-GAPS-1211 (g)): a 503 / 429 on ANY post of the beat (Step-SitUplinkBeat)
# ends the beat's posts - every later one is not made, nothing is dropped (the watermark stays at the last 2xx run record,
# the hour / setup / health / guard states are not written) and the next beat sends them.
# 1.2.29: the key is read from the install's own vault on EVERY run (SIT_INSTALL_KEY_URL; Resolve-SitUplinkKey), never a
# Container Apps secret reference that Azure refreshed only every ~30 min (a freshly claimed key was sent stale: 401)
$uk = Resolve-SitUplinkKey -SecretUrl "$env:SIT_INSTALL_KEY_URL" -EnvKey "$env:INVARDIA_UPLINK_KEY" -Auth $auth
if ($uk.Why) { Write-SitLog "uplink: $($uk.Why)$(if ($uk.Source -eq 'env') { ' - the deployed key is used this run' })" WARN }
$uplinkKey = $uk.Key
$uplinkReady = $false   # the later part (heartbeat, setup, health, guard) runs only when this one set the install up
$uplinkBusy = { [bool]"$((Get-SitInvardiaRetryState).Busy)" }   # Invardia said 503 / 429 in this beat (or the signal read gave up)
if ($uplinkKey -and $env:SIT_INSTALL_ID) {
    try {
        $uri = 'https://invardia.com/api/uplink/v1/report'
        # the product version = VERSION of the RELEASED code (repo/ in the cloud code package); the job's env value is only
        # set by a cloud-jobs deploy, so a portal-only image patch (1.1.0.3) left it behind (Invardia 2026-11-26). Env = fallback.
        $verFile = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo/VERSION'
        $prodVer = if (Test-Path $verFile) { (Get-Content $verFile -TotalCount 1).Trim() } else { $env:SIT_PRODUCT_VERSION }
        # RING-AUTHORITY-1 point 4(d): Ring = the updater's EFFECTIVE ring, Update.ringSource = record | own (releases/ring-state.json;
        # none yet = the own ring, 'own')
        $ringNow = Read-SitRingState -Account $acct -OwnRing "$env:SIT_RING" -Auth $auth
        $inst = @{ Version = $prodVer; Ring = $ringNow.Ring; RingSource = $ringNow.RingSource; InstallId = $env:SIT_INSTALL_ID; TenantId = $env:SIT_TENANT_ID; Environment = $envInfo.Name }   # ENV-NAME-MASTER: Invardia's name, never a fixed one
        $state = @{}; foreach ($e in @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink'" -Auth $auth)) { $state[$e.RowKey] = $e }
        $posts = 0
        function Send-Uplink($rec) {
            $script:uplinkBody = ''   # the last answer's text, for the heartbeat's resend line (1.2.25)
            # UPDATE-RETRY-AFTER-1: Invardia already said busy in this beat - no further post (it waits for the next beat)
            if (& $uplinkBusy) { return 0 }
            Start-Sleep -Milliseconds $(if ($script:posts) { 2500 } else { 0 }); $script:posts++
            try {
                $resp = Invoke-WebRequest -Method Post -Uri $uri -Headers @{ 'X-Ait-Uplink-Code' = $uplinkKey } -ContentType 'application/json' -Body ($rec | ConvertTo-Json -Depth 8 -Compress) -SkipHttpErrorCheck -TimeoutSec 30
                $code = [int]$resp.StatusCode; $script:uplinkBody = [string]$resp.Content
            } catch { Write-SitLog "uplink: invardia.com $($rec.Kind) error $($_.Exception.Message)" WARN; return 0 }
            # a 503 / 429: ONE line naming the status and Retry-After, and the beat's posts stop (Step-SitUplinkBeat)
            $busyLine = Step-SitUplinkBeat -Code $code -RetryAfter (Get-SitAnswerRetryAfter $resp) -Kind "$($rec.Kind)"
            if ($busyLine) { Write-SitLog $busyLine WARN; return $code }
            if ($code -lt 200 -or $code -ge 300) { Write-SitLog "uplink: invardia.com $($rec.Kind) HTTP $code $(([string]$resp.Content).Substring(0, [math]::Min(300, ([string]$resp.Content).Length)))" WARN }
            $code
        }
        $uplinkReady = $true
        # run records: first activation starts from NOW (no history flood)
        if (-not $state.ContainsKey('wm')) { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'wm'; EndUtc = $nowUtc; RunKey = '' } -Auth $auth; $state['wm'] = @{ EndUtc = $nowUtc; RunKey = '' } }
        $wmEnd = ConvertTo-SitUtc $state['wm'].EndUtc; $wmKey = [string]$state['wm'].RunKey
        $todo = @($runs | Where-Object { $_.Status -ne 'Running' -and $_.EndUtc -and $_.JobId -notin 'sit-updater', 'sit-watcher', 'sit-commands', 'sit-events', 'sit-watch-apis', 'sit-support' } |
            ForEach-Object { [pscustomobject]@{ End = (ConvertTo-SitUtc $_.EndUtc); Key = [string]$_.RowKey; Run = $_ } } |
            Where-Object { $_.End -gt $wmEnd -or ($_.End -eq $wmEnd -and $_.Key -gt $wmKey) } | Sort-Object End, Key)
        # the run records take at most 15 of the cycle's 20 posts: the heartbeat (+ its resend), the setup report and health
        # after the mails keep theirs; a longer backlog goes on the next cycles, in end order
        $runPostCap = 15
        $sentRuns = 0
        foreach ($t in $todo) {
            if ($posts -ge $runPostCap) { break }
            $code = Send-Uplink (ConvertTo-SitUplinkRun -Run $t.Run -Install $inst)
            if ($code -lt 200 -or $code -ge 300) { break }   # not sent (busy / refused / not reached): the watermark stays - nothing dropped
            Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'wm'; EndUtc = $t.End; RunKey = $t.Key } -Auth $auth
            $sentRuns++
        }
        Write-SitLog "uplink: $sentRuns of $($todo.Count) run record(s) sent$(if (& $uplinkBusy) { ' - Invardia is busy: the rest wait for the next beat' })"
    } catch { Write-SitLog "uplink: run records skipped this cycle - $(("$($_.Exception.Message)" -split "`n")[0]) - the alert mails go out as usual" WARN }
} else { Write-SitLog 'uplink: off (no install key in the vault yet)' }
foreach ($al in $work) {
    $res = $null; $d = $null; $lv = ''; $sentOk = $false
    $allowed = Test-SitAlertAllowed -Kind $al.Kind -State $edState   # EDITIONS-1: a Pro alert kind on Community is recorded, not mailed
    # per-job policy: extra recipients, quiet hours (held until they end - the alert stays unsent), digest only. Digest only
    # and quiet hours are Pro: on Community they never swallow a FAILED / SILENT / MISSED / LATE / AGENT mail (review 1.2.17 M2)
    $pol = if ($al.JobId -and (Test-SitAlertPolicyApplies -State $edState)) { Get-JobAlerts $al.JobId } else { $null }
    # the base list + the job's own + its group's (rules.alerting.groups, phase 5)
    $rcpt = @(Get-SitAlertRecipients -JobList $list -Job $(if ($al.JobId) { $jobById[$al.JobId] } else { $null }) -BaseTo $to)
    $hold = ''
    if ($pol) {
        if ($pol.ContainsKey('digestOnly') -and $pol.digestOnly -and $al.Kind -ne 'DIGEST') { $hold = 'digest' }
        elseif ($pol.ContainsKey('quietFrom') -and $pol.quietFrom -and $pol.quietTo) {
            $qf = ConvertTo-SitMinutes $pol.quietFrom; $qt = ConvertTo-SitMinutes $pol.quietTo
            $quietNow = if ($qf -le $qt) { $nowMin -ge $qf -and $nowMin -lt $qt } else { $nowMin -ge $qf -or $nowMin -lt $qt }
            if ($quietNow) { $hold = 'quiet' }
        }
    }
    if ($al.Report) {   # the daily digest: as before, one a day under its day key
        if (-not $allowed) { $proHeld++; continue }
        if ($al.Filtered) {   # a lower level filters the mail, never the record: the day's row (no SentUtc), so it is not tried again today
            Write-SitLog "digest: not mailed - $($al.Filtered)"
            try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = $now.ToString('yyyyMMdd'); RowKey = $al.Key; Kind = $al.Kind; Subject = $al.Subject; Why = $al.Filtered } -Auth $auth } catch { $failed++; Write-SitLog "digest: its record could not be written: $(("$_" -split "`n")[0])" ERROR }
            continue
        }
        if ($hold) { Write-SitLog "$(if ($hold -eq 'quiet') { "quiet hours ($($pol.quietFrom)-$($pol.quietTo)): held" } else { 'digest only:' }) '$($al.Subject)'"; continue }
        if (-not $mailOn) { Write-SitLog "alert mail not configured - not sent: $($al.Subject)"; continue }
    } else {
        $d = $al.Decision
        $lv = Get-SitAlertLevelFor -Setting $alertLevel -Group $al.Group
        # ALERT-QUIET-1: a problem still below its threshold (Get-SitAlertQuietHold) is recorded with that reason, not mailed
        $below = if ($d.Problem -and $d.Problem -is [System.Collections.IDictionary] -and $d.Problem.ContainsKey('Below')) { "$($d.Problem.Below)" } else { '' }
        $res = Resolve-SitAlertSend -Decision $d -Level $lv -Allowed $allowed -Hold $hold -MailOn $mailOn -Below $below
        if (-not $allowed -and $res.MailAction -in 'new', 'remind') { $proHeld++ }
        # ALERT-MAIL-1 point 4: EVERY alert is recorded (the alert view on Health, the watcher's log), mailed or not
        if ($d.Action -ne 'seen' -or $res.Send) { Write-SitLog "alert $($d.Key): $($d.Action)$(if ($res.Send) { " - mailing ($($res.MailAction))" } elseif ($res.Why) { " - not mailed: $($res.Why)" })" $(if ($d.Action -in 'new', 'changed', 'remind' -and (Get-SitAlertClass $al.Kind) -eq 'critical' -and -not $below) { 'WARN' } else { 'INFO' }) }
        $d.Row.State = $res.State; $d.Row.Level = $lv
        # the open row says why it is not mailed (the alerts view shows "mail after 3 in a row"); '' once it is mailed
        if ($d.Action -in 'new', 'changed', 'remind', 'seen') { $d.Row.Why = "$(if (-not $res.Send -and $res.State -ne 'mailed') { $res.Why })" }
        # ALERT-INCIDENT-GROUP: part of an incident = no mail of its own; the incident's ONE mail goes after this loop
        $ip = $incPlan["$($d.Key)"]
        if ($res.Send -and $ip -and (($ip.Mode -in 'mail', 'joined' -and $res.MailAction -eq 'new' -and $d.Action -eq 'new') -or ($ip.Mode -in 'resolved', 'remind' -and $res.MailAction -eq $ip.Mode))) {
            if ($ip.Mode -in 'mail', 'joined') { $d.Row.Incident = $ip.Id }
            $deferred.Add([pscustomobject]@{ Key = $d.Key; Id = $ip.Id; Mode = $ip.Mode; Rcpt = @($rcpt); D = $d; Res = $res; Lv = $lv; JobId = "$($al.JobId)"
                Cause = $(if ($al.Problem -is [System.Collections.IDictionary] -and $al.Problem.Contains('IncCause')) { $al.Problem.IncCause } else { $null }) })
            continue
        }
        if ($res.Send) {
            $info = $al.Problem.Info; if ($info -is [hashtable] -and $info.Sb) { try { $info = & $info.Sb $info.A } catch { Write-SitLog "alert $($d.Key): its analysis could not be built - mailed without it: $(("$_" -split "`n")[0])" WARN; $info = @{} } }
            if (-not $info) { $info = @{} }
            $prob = @{ Kind = $al.Kind; Subject = ($al.Subject -replace '^ScheduleIT( ACTION| daily)?:\s*', ''); What = $(if ($info.What) { $info.What } else { "$($al.Problem.Body)" }); Cause = $info.Cause; Done = $info.Done; Next = $info.Next
                Link = $(if ($info.Link) { $info.Link } elseif ($al.JobId) { Get-SitJobLink -PortalUrl $env:SIT_PORTAL_URL -JobId $al.JobId } else { Get-SitViewLink -PortalUrl $env:SIT_PORTAL_URL -View health }); LinkText = $info.LinkText; Extra = $info.Extra }
            # a mail-scope SECURITY alert: its own cause and next step - the watcher's sender, or the mail-send package runner and
            # its package mailbox (release review of 1.2.22, M2)
            # (never a customer CA alert: its words are the framework's shared text set alone, CT-MAIL-1..5 - lane l41a)
            if ($al.Kind -eq 'SECURITY' -and -not $prob.Cause -and $al.Key -notmatch '^trustca\|') { $si = Get-SitScopeAlertInfo -Key $al.Key -Mailbox $(if ($msView) { "$($msView.From)" } else { '' }); $prob.Cause = $si.Cause; $prob.Done = $si.Done; $prob.Next = $si.Next }
            $mm = New-SitAlertMail -Problem $prob -MailAction $res.MailAction -Row $d.Row -NowUtc $nowUtc -InvardiaLink $(if ($al.Kind -eq 'FAILED') { $invLink } else { '' })
            $al.Kind = $mm.Kind; $al.Subject = $mm.What; $al.Body = $mm.Body; $al.Type = $mm.Type
        }
    }
    $send = $al.Report -or $res.Send
    if (-not $mailOn) { $send = $false }   # no sender or no recipients: never a mail (Resolve-SitAlertSend says so for an alert)
    try {
        if ($send) {
            # MAIL-3 / MAIL-ENV / MAIL-1: "[<Environment>] <handle> - <severity>: <what> [ScheduleIT]", the environment on the first
            # line, the footer; the alert's own text is the <what> (its old "ScheduleIT ...:" prefix dropped). From the install's ONE
            # sender (Select-SitAlertSender, ALERT-MAIL-1 point 5)
            $fm = Format-Mail $al.Kind ($al.Subject -replace '^ScheduleIT( ACTION| daily)?:\s*', '') $al.Body $(if ($al.Type) { $al.Type } else { 'Text' })
            Send-SitMail -From $env:SIT_ALERT_FROM -To $rcpt -Subject $fm.Subject -Body $fm.Body -BodyType $fm.BodyType -Auth $auth
            Write-SitLog "sent: $($al.Subject)" OK; $sentOk = $true
            if (-not $al.Report) { $d.Row.Mails = [int]$d.Row.Mails + 1; $d.Row.LastMailUtc = [datetime]::UtcNow }
        }
        if ($al.Report) { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = $now.ToString('yyyyMMdd'); RowKey = $al.Key; Kind = $al.Kind; Subject = $al.Subject; SentUtc = [datetime]::UtcNow } -Auth $auth; continue }
    } catch {
        $failed++; Write-SitLog "mail FAILED for '$($al.Subject)': $($_.Exception.Message)" ERROR
        try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailfail'; LastFailedUtc = [datetime]::UtcNow } -Auth $auth } catch { }
        if (-not $al.Report -and $d.Action -in 'new', 'changed') { $d.Row.State = 'pending' }   # tried again next cycle
        elseif (-not $al.Report -and $d.Action -eq 'resolved') { $d.Row.State = 'resolved' }
    }
    # the record of this event and the open row (Save-AlertRows above)
    if (-not $al.Report) { $failed += Save-AlertRows $d $res $lv $sentOk }
}
# ALERT-INCIDENT-GROUP: ONE mail per incident (per recipient list) for the alerts deferred above; then each job's own rows
foreach ($ig in @(Group-SitIncidentSends -Members @($deferred))) {
    $mem = @($ig.Members); $iRow = @($incRows | Where-Object { "$($_.RowKey)" -eq "incident|$($ig.Id)" })[0]
    $cz = @($mem | Where-Object { $_.Cause } | ForEach-Object Cause)[0]
    $jobsOf = @($mem | ForEach-Object { if ($_.JobId) { $_.JobId } else { "$($_.D.Row.JobId)" } } | Where-Object { $_ } | Sort-Object -Unique)
    $mailIt = $ig.Mode -in 'mail', 'resolved', 'remind'
    if (-not $mailOn) { $mailIt = $false }   # no sender or no recipients: never a mail (Resolve-SitAlertSend already held them)
    $sentOk = $false; $why = ''
    if ($ig.Mode -eq 'joined') { $why = "part of incident $($ig.Id) (one mail went for it at $(if ($iRow) { "$($iRow.MailedUtc)" }) - no mail of its own)" }
    if ($mailIt) {
        try {
            $mm = New-SitIncidentMail -Jobs $jobsOf -Cause $(if ($cz) { "$($cz.Shown)" } else { '' }) -Code $(if ($cz) { "$($cz.Code)" } else { "$(if ($iRow) { $iRow.Code })" }) -MailAction $(if ($ig.Mode -in 'resolved', 'remind') { $ig.Mode } else { 'new' }) -PortalUrl "$env:SIT_PORTAL_URL" -FirstUtc $(if ($iRow -and $iRow.FirstUtc) { $iRow.FirstUtc } else { $nowUtc }) -NowUtc $nowUtc -InvardiaLink $invLink
            $fm = Format-Mail $mm.Kind $mm.What $mm.Body $mm.Type
            Send-SitMail -From $env:SIT_ALERT_FROM -To $ig.Rcpt -Subject $fm.Subject -Body $fm.Body -BodyType $fm.BodyType -Auth $auth
            Write-SitLog "sent: incident $($ig.Id) ($($ig.Mode)) - ONE mail for $($jobsOf.Count) job(s): $($jobsOf -join ', ')" OK; $sentOk = $true
            $why = "one incident mail for $($jobsOf.Count) jobs ($($ig.Id))"
        } catch {
            $failed++; Write-SitLog "mail FAILED for incident $($ig.Id): $($_.Exception.Message)" ERROR
            try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'mailfail'; LastFailedUtc = [datetime]::UtcNow } -Auth $auth } catch { }
        }
    }
    foreach ($x in $mem) {
        # a joined job counts as mailed by its incident's mail: its recovery and its reminder go with the incident's (never alone)
        if ($sentOk -or $ig.Mode -eq 'joined') { $x.D.Row.Mails = [int]$x.D.Row.Mails + 1; $x.D.Row.LastMailUtc = [datetime]::UtcNow }
        elseif ($mailIt -and $ig.Mode -eq 'mail') { $x.D.Row.State = 'pending' }   # the incident mail failed: tried again next cycle
        $failed += Save-AlertRows $x.D $x.Res $x.Lv $sentOk $why
    }
    # the incident row: when it began, its jobs, when it was mailed (a later job of the same cause joins it within the hour)
    if ($ig.Mode -in 'mail', 'joined') {
        $known = @(if ($iRow -and "$($iRow.Jobs)") { "$($iRow.Jobs)" -split ',' })
        $ent = @{ PartitionKey = 'uplink'; RowKey = "incident|$($ig.Id)"; Jobs = ((@($known) + $jobsOf | Where-Object { $_ } | Sort-Object -Unique) -join ','); LastUtc = $nowUtc
            FirstUtc = $(if ($iRow -and $iRow.FirstUtc -and $ig.Mode -eq 'joined') { $iRow.FirstUtc } else { $nowUtc }); Cause = $(if ($cz) { "$($cz.Shown)" } else { '' }); Code = $(if ($cz) { "$($cz.Code)" } else { '' }) }
        if ($sentOk) { $ent.MailedUtc = $nowUtc } elseif ($iRow -and $iRow.MailedUtc) { $ent.MailedUtc = $iRow.MailedUtc }
        if ($ent.Jobs.Length -gt 4000) { $ent.Jobs = $ent.Jobs.Substring(0, 4000) }
        try { Set-SitTableEntity -Account $acct -Table alerts -Entity $ent -Auth $auth } catch { $failed++; Write-SitLog "incident $($ig.Id): its row could not be written: $(("$_" -split "`n")[0])" ERROR }
    }
}
if ($proHeld) { Write-SitLog "$proHeld digest / findings / slow-run alert(s) recorded, not mailed: they are ScheduleIT Pro alerts and this install runs Community" }


# ---- docs check, once a day (framework DOCS-1.7, owner 2026-11-20: "we must be able to trust the docs 100% every day"):
# the RELEASED docs against the RELEASED code (repo/ in the cloud code package). Gaps -> one DOCS mail per day per set.
# A release package carries no design docs (security review H1): then the check is the release gate's (vendor side).
try {
    $repoRoot = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo'
    $dk = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'docscheck'" -Auth $auth)
    if ((Test-Path $repoRoot) -and (Test-SitFullTree $repoRoot) -and $now.Hour -ge 6 -and (-not $dk -or $dk[0].Day -ne $now.ToString('yyyyMMdd'))) {
        $gaps = @(Test-SitDocs -Root $repoRoot)
        Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'docscheck'; Day = $now.ToString('yyyyMMdd'); Gaps = $gaps.Count; AtUtc = [datetime]::UtcNow } -Auth $auth
        Write-SitLog "docs check: $($gaps.Count) gap(s)" $(if ($gaps) { 'WARN' } else { 'OK' })
        if ($gaps -and $mailOn) {
            # 1.2.33: the Health link, like every other alert mail (New-SitDocsMail -> New-SitAlertMail's Link / LinkText)
            $dm = New-SitDocsMail -Gaps @($gaps | ForEach-Object { "$_" }) -PortalUrl "$env:SIT_PORTAL_URL"
            $fm = Format-Mail 'DOCS' $dm.What $dm.Body $dm.Type
            Send-SitMail -From $env:SIT_ALERT_FROM -To $to -Subject $fm.Subject -Body $fm.Body -BodyType $fm.BodyType -Auth $auth
        }
    }
} catch { Write-SitLog "docs check: $($_.Exception.Message)" WARN }
# ---- setup checks: every cycle, saved for the portal's Health page (alerts/uplink/setup) - the SAME list the hourly
# heartbeat sends Invardia, so the two can never disagree (framework §8.7 "one source")
$setupSteps = @()
try {
    # the portal answers unauthenticated with a redirect to Microsoft's sign-in (-MaximumRedirection 0 reports the
    # redirect as an error: SilentlyContinue, then judge the response - the same as the installer)
    $portalOk = $null
    if ($env:SIT_PORTAL_URL) {
        # WEBAPP-ONDEMAND-WAKE (1.2.49): a call is traffic and wakes an on-demand portal (it never reached 0 replicas while
        # this ran every cycle) - on demand, the portal is called at most once a day and the last answer is kept between
        $ppRow = $null; try { $ppRow = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'portalping'" -Auth $auth)[0] } catch { }
        $ppState = $null; try { $pb = Get-SitBlob -Account $acct -Container releases -Name 'webapp-state.json' -Auth $auth; if ($pb -and "$($pb.Content)".Trim()) { $ppState = $pb.Content | ConvertFrom-Json } } catch { }
        if (Test-SitPortalPingDue -Applied $ppState -LastUtc $(if ($ppRow) { $ppRow.AtUtc }) -LastOk $(if ($ppRow -and $null -ne $ppRow.Ok) { [bool]$ppRow.Ok }) -NowUtc $nowUtc) {
            $pr = $null; try { $pr = Invoke-WebRequest -Uri "$($env:SIT_PORTAL_URL.TrimEnd('/'))/" -MaximumRedirection 0 -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction SilentlyContinue } catch { }
            $portalOk = [bool]($pr -and ([int]$pr.StatusCode -in 200, 401 -or ([int]$pr.StatusCode -eq 302 -and "$($pr.Headers.Location)" -match '^https://login\.microsoftonline\.com/')))
            # the record only spaces the calls: a failed write never costs the cycle its setup report (1.2.49 review A L4)
            try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'portalping'; Ok = $portalOk; AtUtc = [datetime]::UtcNow } -Auth $auth } catch { Write-SitLog "portal check: its record could not be written ($(("$_" -split "`n")[0])) - the next cycle calls the portal again" WARN }
        } elseif ($ppRow -and $null -ne $ppRow.Ok) { $portalOk = [bool]$ppRow.Ok }
    }
    $mf = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'mailfail'" -Auth $auth)
    # 1.2.33: the updater's rights check (every run since 1.2.38; releases/live-rights-state.json; the watcher holds no ARM or Graph read):
    # live-rights-<role>, keyvault-purge-protection, keyvault-secrets-only, sql-admin-group; live-rights unknown until the first read
    $liveRights = $null; try { $lb = Get-SitBlob -Account $acct -Container releases -Name 'live-rights-state.json' -Auth $auth; if ($lb) { $liveRights = $lb.Content | ConvertFrom-Json } } catch { Write-SitLog "live rights record not read: $(("$_" -split "`n")[0])" WARN }
    # 1.2.31 (f): the image patch job's self-update (the updater's copy of its record); none yet = no step
    $ipSelf = $null; try { $sb = Get-SitBlob -Account $acct -Container releases -Name 'imagepatch-self.json' -Auth $auth; if ($sb) { $ipSelf = $sb.Content | ConvertFrom-Json } } catch { }
    # RING0-REAL-IMAGES-1 (c) (1.2.48): the updater's images-follow read-back (a customer install only); none = no step
    $ipFollow = $null; try { $fb = Get-SitBlob -Account $acct -Container releases -Name 'images-follow.json' -Auth $auth; if ($fb -and "$($fb.Content)".Trim()) { $ipFollow = $fb.Content | ConvertFrom-Json } } catch { }
    $setupSteps = @(Get-SitSetupSteps -List $list -Runs $runs -Agents $agents -Alerts @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey ge '$($days[0])' and PartitionKey lt 'u'" -Auth $auth) -PortalOk $portalOk -AlertFrom $env:SIT_ALERT_FROM -LastMailFailedUtc $(if ($mf) { $mf[0].LastFailedUtc }) -NowUtc $nowUtc -ImagesFollow $ipFollow -ImagePatchSelf $ipSelf -LiveRights $liveRights -WithLiveRights)
    Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'setup'; Steps = ($setupSteps | ConvertTo-Json -Depth 4 -Compress -AsArray); AtUtc = [datetime]::UtcNow } -Auth $auth
} catch { Write-SitLog "setup checks: $($_.Exception.Message)" WARN }
# ---- MAIL-2 point 8 (1.2.19): while a REQUIRED Get Started step is open, ONE mail a day to the alert recipients (the
# customer's IT), with a blue button to the step; it stops by itself when the steps are done. No sender = no mail.
try {
    if ($mailOn) {   # a sender and recipients
        # ONE rule (product review of 858ff23, M4): the open steps as the portal decided them (sit.settings GetStartedOpen)
        $gsRow = @($settingRows | Where-Object Name -eq 'GetStartedOpen')[0]
        $gsOpen = @(Get-SitGetStartedOpenSteps -PortalOpen "$($gsRow.Value)")
        # the list is the portal's; it refreshes it at least once a day when a SuperAdmin opens the portal. Older than 7 days =
        # nobody looked for a week and the steps may have changed: no reminder from a stale list (product round 2, optional)
        if ($gsRow -and $gsRow.SetUtc -and ([datetime]::UtcNow - (ConvertTo-SitUtc $gsRow.SetUtc)).TotalDays -gt 7) { Write-SitLog "get started: the open steps were last published $(([datetime]::UtcNow - (ConvertTo-SitUtc $gsRow.SetUtc)).Days) days ago (a SuperAdmin opening the portal refreshes them) - no reminder from a stale list"; $gsOpen = @() }
        $gsDay = (L $nowUtc).ToString('yyyyMMdd')
        $gsSent = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'getstarted'" -Auth $auth)
        if (@($gsOpen | Where-Object { -not $_.optional }).Count -and -not ($gsSent -and "$($gsSent[0].Day)" -eq $gsDay)) {
            $gsMail = New-SitGetStartedMail -Open $gsOpen -PortalUrl $env:SIT_PORTAL_URL
            $fm = Format-Mail 'ACTION' $gsMail.What $gsMail.Body $gsMail.Type   # MAIL-3: "[<Environment>] Action needed: ... [ScheduleIT]"
            Send-SitMail -From $env:SIT_ALERT_FROM -To $to -Subject $fm.Subject -Body $fm.Body -BodyType $fm.BodyType -Auth $auth
            Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'getstarted'; Day = $gsDay; Steps = (@($gsOpen.key) -join ','); SentUtc = [datetime]::UtcNow } -Auth $auth
            Write-SitLog "get started: the daily mail sent - open: $(@($gsOpen.key) -join ', ')" OK
        }
    }
} catch { Write-SitLog "get started mail: $($_.Exception.Message)" WARN }
# ---- Invardia backend, part 2 (after the mails): the heartbeat, the setup report, health and guard. The install, the key and
# Send-Uplink were set up in part 1 (before the alert mails), which already sent the run records (UPLINK-CAUSES "Order and
# links"). Nothing here is asked once Invardia said 503 / 429 in this beat (UPDATE-RETRY-AFTER-1 heartbeat clause).
if ($uplinkReady) {
    try {
        # the uplink rows again: the mails above may have written one the heartbeat reports (mailfail)
        $state = @{}; foreach ($e in @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink'" -Auth $auth)) { $state[$e.RowKey] = $e }
        $hour = $nowUtc.ToString('yyyyMMddHH')
        # a FORCED update's result (UPDATE-NOW; Invardia 2026-11-29: "send your normal HEARTBEAT immediately, out of cycle"):
        # the updater leaves it in releases/update-state.json; reported once per result, on the watcher's next run
        $forced = $null
        try { $ub = Get-SitBlob -Account $acct -Container releases -Name 'update-state.json' -Auth $auth; if ($ub) { $fj = $ub.Content | ConvertFrom-Json; if ($fj -and @('id', 'lastResult', 'signalVersion', 'forced' | Where-Object { -not $fj.PSObject.Properties[$_] }).Count -eq 0) { $forced = $fj; foreach ($k in 'installed', 'reason', 'forceReason', 'final') { if (-not $forced.PSObject.Properties[$k]) { $forced | Add-Member -NotePropertyName $k -NotePropertyValue '' } } } else { Write-SitLog 'uplink: releases/update-state.json lacks its fields - ignored' WARN } } } catch { }
        # once per RESULT (the id, the result, final or not - not every retry); "installed" is the version of the SIGNED
        # release the install runs, never the state file's word, and a claimed "updated" is checked against it (review
        # 2026-11-29). The heartbeat's Version stays repo/VERSION of the running code.
        $forcedKey = if ($forced) { "$($forced.id)|$($forced.lastResult)|$($forced.final)" } else { '' }
        $forcedDue = $forced -and $forced.forced -and $forcedKey -ne "$(if ($state['forced']) { $state['forced'].Key })"
        if ($forcedDue) {
            $signedNow = Get-SitSignedInstalled -Account $acct -Auth $auth
            $forced.installed = $signedNow
            if ("$($forced.lastResult)" -eq 'updated' -and -not ($signedNow -match '^\d+(\.\d+){2,3}$' -and "$($forced.signalVersion)" -match '^\d+(\.\d+){2,3}$' -and [version]$signedNow -ge [version]"$($forced.signalVersion)")) {
                $forced.lastResult = 'not updated'; $forced.reason = "the state says updated, but the signed release the install runs is $(if ($signedNow) { $signedNow } else { 'none' }), not $($forced.signalVersion)"
            }
        }
        # UPDATE-NOW point 6 (Invardia 2026-11-30): a forced signal is up but the UPDATER has not run for 30 min (disabled,
        # stopped, broken) - nothing would pull and nothing would report. The watcher reads the live signal itself (the same
        # install key) and says so out of cycle, once per raisedAt. Never "switched off": a customer or a fault may have
        # stopped it.
        $silentDue = $false
        if (-not $forcedDue -and -not (& $uplinkBusy)) {   # UPDATE-RETRY-AFTER-1: busy in this beat = not asked (the next beat reads it)
            try {
                $ls = Get-SitUpdateSignal -Key $uplinkKey
                if ($ls -and $ls.PSObject.Properties['force'] -and $ls.force -eq $true -and "$($ls.scope)" -eq 'environment') {
                    $lastUpd = @($runs | Where-Object JobId -eq 'sit-updater' | ForEach-Object { ConvertTo-SitUtc $_.StartUtc } | Sort-Object)[-1]
                    if (-not $lastUpd -or $lastUpd -lt $nowUtc.AddMinutes(-30)) {
                        $sk = "silent|$($ls.raisedAt)|$($ls.version)"
                        if ($sk -ne "$(if ($state['forcedsilent']) { $state['forcedsilent'].Key })") {   # its OWN row: never the forced-result marker (review 2026-11-30)
                            $since = if ($lastUpd) { $lastUpd.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { 'before the last 2 days' }
                            $forced = [pscustomobject]@{ id = "$($ls.raisedAt)|$($ls.version)"; forced = $true; forceReason = "$($ls.forceReason)"; signalVersion = "$($ls.version)"
                                lastResult = 'not updated'; reason = "NOT updated: the updater (caj-sit-updater) has not run since $since"; final = $false; installed = (Get-SitSignedInstalled -Account $acct -Auth $auth) }
                            $forcedKey = $sk; $forcedDue = $true; $silentDue = $true
                            Write-SitLog "uplink: a forced update to $($ls.version) is waiting, but the updater has not run since $since - reporting it" WARN
                        }
                    }
                }
            } catch { Write-SitLog "uplink: the update signal could not be read ($($_.Exception.Message))" WARN }
        }
        # HB-EDGE-1 (framework HEARTBEAT-FIELDS; Invardia 2026-12-08: edges only, at most ONE edge heartbeat per 15 min): also a
        # heartbeat when a user-job run ended, or is still running 15 min after its start (Get-SitHeartbeatEdge; a run that
        # starts and ends within 15 min sends only its end). The hb row keeps the newest edge any sent heartbeat covered
        # (EdgeMark) and when the last EDGE heartbeat went (EdgeSentUtc); both written only after a 2xx. The hourly one is unchanged.
        $edge = Get-SitHeartbeatEdge -Runs $runs -NowUtc $nowUtc -LastMark $(if ($state.ContainsKey('hb')) { $state['hb'].EdgeMark }) -LastEdgeUtc $(if ($state.ContainsKey('hb')) { $state['hb'].EdgeSentUtc })
        # ENDPOINTS (framework §8.9, 1.2.48; customer-visible: Invardia's "Open ScheduleIT" button): the portal's address and the
        # resource group for the heartbeat AND the setup report - as the UPDATER read them from the running ca-sit-web
        # (releases/signin-state.json portalUrl / resourceGroup, at most 48 h old), else the deploy's (SIT_PORTAL_URL /
        # SIT_RESOURCE_GROUP). Read once per run, only when one of the two is sent (ConvertTo-SitHeartbeatEndpoints)
        $script:epFields = $null
        $getEp = {
            if ($null -eq $script:epFields) {
                $epRec = $null
                try { $epb = Get-SitBlob -Account $acct -Container releases -Name 'signin-state.json' -Auth $auth; if ($epb -and $epb.Content) { $epRec = $epb.Content | ConvertFrom-Json } }
                catch { Write-SitLog "uplink: the portal address record could not be read ($(("$_" -split "`n")[0])) - the deploy's address is sent" WARN }
                $script:epFields = ConvertTo-SitHeartbeatEndpoints -Record $epRec -FallbackUrl "$env:SIT_PORTAL_URL" -FallbackResourceGroup "$env:SIT_RESOURCE_GROUP" -NowUtc $nowUtc
            }
            $script:epFields
        }
        # UPDATE-RETRY-AFTER-1: once Invardia said 503 / 429 in this beat, the heartbeat waits for the next beat (its hour is
        # not marked sent, so nothing is lost)
        if (-not (& $uplinkBusy) -and ($forcedDue -or $edge.Due -or -not $state.ContainsKey('hb') -or $state['hb'].Hour -ne $hour)) {
            $msc = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'mailscope'" -Auth $auth)
            # 1.2.31 (n) + review M1: what each job / app RUNS - ONLY what the writers of the images recorded after they read the
            # image back (the deploys, caj-sit-imagepatch through the updater's copy): releases/running-images.json, newest
            # record per component; never the shipped Dockerfiles' pins (at a customer the images change only at a deploy and
            # by the image patch). A component with no record is left out; the watcher holds no ARM read (no new right).
            $runImgs = @()
            try {
                $ib = Get-SitBlob -Account $acct -Container releases -Name 'running-images.json' -Auth $auth
                $imgRec = if ($ib -and $ib.Content) { ($ib.Content | ConvertFrom-Json -AsHashtable).components } else { @{} }
                $szNames = @(); if ($env:SIT_SIZING) { try { $szNames = @(($env:SIT_SIZING | ConvertFrom-Json).items | Where-Object { $_.kind -in 'app', 'job' } | ForEach-Object { "$($_.name)" }) } catch { } }
                $cloudJobs = @($list.jobs | Where-Object { $_.runner -eq 'cloud' -and $_.containerJob })
                $runImgs = New-SitRunningImages -Components (@('caj-sit-watcher') + $szNames + @($cloudJobs | ForEach-Object { "$($_.containerJob)" })) -Records $imgRec
            } catch { Write-SitLog "uplink: the running images could not be listed ($(("$_" -split "`n")[0])) - left out" WARN }
            # 1.2.31 (o): the user jobs' last 24 h (RELEASE-KPI-GATE-1) - the same planned times as the MISSED check above
            $userRuns = $null
            try { $userRuns = New-SitUserRuns24h -List $list -Runs $runs -NowUtc $nowUtc -QuietHosts $quietHosts -Version $prodVer } catch { Write-SitLog "uplink: the user runs of the last 24 h could not be counted ($(("$_" -split "`n")[0])) - left out" WARN }
            # Jobs[] carries at most 60 (Invardia's contract max), the enabled jobs first (Select-SitHeartbeatJobs): more enabled
            # jobs than that is said, so Invardia can be asked to raise the max (its release KPI gate judges from Jobs[])
            $hbSel = Select-SitHeartbeatJobs -List $list
            if ($hbSel.Over) { Write-SitLog "uplink: $($hbSel.Enabled) enabled jobs, but the heartbeat's Jobs[] carries at most 60 (Invardia's contract max) - $($hbSel.Enabled - 60) enabled job(s) are not reported; ask Invardia to raise the max" WARN }
            # Mail.restriction: failed when EITHER sending identity (the watcher, the mail-send runner) may send as any mailbox
            $hb = New-SitUplinkHeartbeat -MailRestriction (Get-SitMailRestriction -Watcher $(if ($msc) { "$($msc[0].State)" } else { '' }) -MailSend $(if ($msView) { "$($msView.State)" } else { '' })) -List $list -Runs $runs -Alerts @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey ge '$($days[0])' and PartitionKey lt 'u'" -Auth $auth) -Install $inst -NowUtc $nowUtc -LastMailFailedUtc $(if ($state['mailfail']) { $state['mailfail'].LastFailedUtc }) `
                -Edition (Get-SitHeartbeatEdition $edState) -Licence (Get-SitHeartbeatLicence $edState) -UserRuns $userRuns -RunningImages $runImgs -PullState (Read-SitPullState -Account $acct -Auth $auth) -AlertBlock $(if ($openOk) { $dk = @{}; foreach ($x in $decisions) { $dk[[string]$x.Key] = $true }
                    New-SitHeartbeatAlerts -Open (@($decisions | ForEach-Object Row) + @($openRows | Where-Object { -not $dk.ContainsKey([string]$_.RowKey) })) -Level $alertLevel.Level -NowUtc $nowUtc })
            # HEARTBEAT-SCHEMA-1: every step's detail redacted (ConvertTo-SitRedactedText) - the live-rights steps carry read errors
            foreach ($s in @($setupSteps)) { if ($s -is [System.Collections.IDictionary] -and $s.Contains('detail') -and $s.detail) { $s.detail = ConvertTo-SitRedactedText "$($s.detail)" } }
            $hb.setupSteps = $setupSteps
            # TELEMETRY-SAME-1 (1.2.47, lane l47d; Invardia: the key is live in the wire contract): the last image patch's clean-up
            # totals as Update.imagePrune (Get-SitHeartbeatImagePrune), read as the running images above - from what the updater
            # recorded (releases/imagepatch-state.json). No state / no totals = nothing is set; a read that fails = left out.
            try {
                $ipb = Get-SitBlob -Account $acct -Container releases -Name 'imagepatch-state.json' -Auth $auth
                # IMAGEPRUNE-FRESH (1.2.48): only THIS version's clean-up (its version = the running one, atUtc set), never a stale one
                $ipKey = Get-SitHeartbeatImagePrune -State $(if ($ipb -and $ipb.Content) { $ipb.Content | ConvertFrom-Json -AsHashtable } else { $null }) -RunningVersion "$prodVer"
                if ($ipKey) { $hb.Update.imagePrune = $ipKey }
            } catch { Write-SitLog "uplink: the image prune totals could not be read ($(("$_" -split "`n")[0])) - left out" WARN }
            # SIZING-1 + WEBAPP-ONDEMAND-1 point 4: the Sizing block on EVERY heartbeat (the owner: at least daily), as the last
            # deploy set and read it (SIT_SIZING, Deploy-SitCloudJobs); a block that cannot be read is left out, never guessed
            if ($env:SIT_SIZING) { try { $hb.Sizing = $env:SIT_SIZING | ConvertFrom-Json -AsHashtable } catch { Write-SitLog "uplink: SIT_SIZING is not JSON - Sizing left out" WARN } }
            # what the web app RUNS (1.2.21 review K, Invardia 2026-12-05): what the updater recorded as applied or kept
            # (releases/webapp-state.json), else the deploy's value - never the sit.settings choice (a wish)
            if ($hb.Contains('Sizing') -and $hb.Sizing) {
                $waApplied = $null; try { $wb = Get-SitBlob -Account $acct -Container releases -Name 'webapp-state.json' -Auth $auth; if ($wb) { $waApplied = $wb.Content | ConvertFrom-Json } } catch { }
                $hb.Sizing = Resolve-SitLiveSizing -Sizing $hb.Sizing -Setting "$(@($settingRows | Where-Object Name -eq 'WebAppAlwaysOn')[0].Value)" -Applied $waApplied
            }
            if ($forcedDue) {
                foreach ($k in 'installed', 'lastResult', 'reason', 'forceReason') { if ($forced.PSObject.Properties[$k]) { $hb.Update[$k] = $(if ($k -eq 'reason') { ConvertTo-SitRedactedText "$($forced.$k)" } else { "$($forced.$k)" }) } }   # the reason is error text (HEARTBEAT-SCHEMA-1)
                $hb.Update.forced = $true
            }
            # Database (SI's shape) + Counts.sqlUsedMb / sqlMaxMb (Invardia contract live 2026-11-20); left out when unreadable
            $dbh = Get-SitSqlHealth -Auth $auth
            if ($dbh) {
                $hb.Database = $dbh
                $cnt = if ($hb.Contains('Counts') -and $hb.Counts) { $hb.Counts } else { [ordered]@{} }   # keeps the userRuns24h* keys (1.2.31 (o))
                if ($dbh.Contains('usedMb')) { $cnt.sqlUsedMb = $dbh.usedMb }; if ($dbh.Contains('maxSizeMb')) { $cnt.sqlMaxMb = $dbh.maxSizeMb }
                if ($cnt.Count) { $hb.Counts = $cnt }
            }
            # SignIn (framework HEARTBEAT-FIELDS / SEC-12, 1.2.33): the web app's sign-in layer as the UPDATER read it from the
            # running ca-sit-web (releases/signin-state.json; the watcher holds no ARM read, no new right) - left out when
            # there is no record, no web app, or the record is older than 48 h (ConvertTo-SitHeartbeatSignIn)
            try {
                $sb = Get-SitBlob -Account $acct -Container releases -Name 'signin-state.json' -Auth $auth
                $sRec = if ($sb -and $sb.Content) { $sb.Content | ConvertFrom-Json } else { $null }
                $sgn = ConvertTo-SitHeartbeatSignIn -Record $sRec -NowUtc $nowUtc
                if ($sgn) { $hb.SignIn = $sgn } elseif (-not ($sRec -and $sRec.PSObject.Properties['layer'] -and $null -eq $sRec.layer)) { Write-SitLog 'uplink: no sign-in record of the last 48 h from the updater (releases/signin-state.json) - SignIn left out' WARN }
                # WebApp (framework HEARTBEAT-FIELDS, WEBAPP-HEALTH-SIGNAL-1, 1.2.34): ca-sit-web's restarts and failed probes as
                # the UPDATER read them into the same record (key webApp) - left out when there is none or the read is > 48 h old
                $wapp = ConvertTo-SitHeartbeatWebApp -Record $sRec -NowUtc $nowUtc
                if ($wapp) { $hb.WebApp = $wapp }
            } catch { Write-SitLog "uplink: the sign-in record could not be read ($(("$_" -split "`n")[0])) - SignIn left out" WARN }
            # framework 12.6b: an identified heartbeat names the installed licence (a lower-case GUID; left out without one)
            $lid = Get-SitHeartbeatLicenceId $edSummary; if ($lid) { $hb.LicenceId = $lid }
            # RIGHTS-LIVE-1 point 4 (1.2.37): which optional components are on - pkg-mail-send from the deploy's SIT_PKG_MAILSEND
            # ('1' on, '0' off; unknown = left out), so Invardia judges the rights rows marked featureKey pkg-mail-send only when on.
            # 1.2.37 (RIGHTS-HANDOVER-CONVERTER): customer-install / vendor-install from the install kind the updater recorded
            # (releases/live-rights-state.json installKind: SIT_CHANNEL set = customer); none recorded = both left out
            $oc = @(Get-SitHeartbeatOptionalComponents -MailSendFlag "$env:SIT_PKG_MAILSEND" -InstallKind (Get-SitLiveRightsInstallKind $liveRights) -TrustLayer (Get-SitTrustOptionalState -Record $trustRec -NowUtc $nowUtc)); if ($oc.Count) { $hb.optionalComponents = $oc }
            # TrustLayer (framework HEARTBEAT-FIELDS, CUSTOMER-TRUST-LAYER-1 point 6; lane l40a): the customer trust layer as the
            # UPDATER read it (releases/trust-state.json) - never the PEM. SENT since lane l41a (Invardia 2026-12-09: live since
            # back office 1.0.1726, state / reason with helper 1.0.3); the layer off = { enabled false, nothing listed }; left out
            # when the record is older than 24 h or not known. Soft: in $SitHeartbeatResendDrop, so a refusal never costs the heartbeat.
            $tl = ConvertTo-SitHeartbeatTrustLayer -Record $trustRec -NowUtc $nowUtc; if ($tl) { $hb.TrustLayer = $tl }
            # ENDPOINTS (framework §8.9, 1.2.48): endpoints [{ kind webapp, url, label ScheduleIT }] + resourceGroup - each only when known
            $ep = & $getEp; foreach ($ek in @($ep.Keys)) { $hb[$ek] = $ep[$ek] }
            # SupportSessions (framework SUPPORT-ACCESS-1 point 3, + sessionId 2026-12-11; 1.2.48, Invardia ruling 2026-12-11: one
            # narrow read procedure for the watcher): the support sessions of this install, newest first, at most 20 - customer
            # installs only (the procedure exists there only). A read that fails leaves the field out (never the heartbeat); soft,
            # in $SitHeartbeatResendDrop. No reason, no person; sessionId only as a lower-case guid.
            if (Test-SitSqlStore) {
                try {
                    if (@(Invoke-SitSql -Auth $auth -Query "SELECT OBJECT_ID('sitsupport.usp_SupportSessions') AS id")[0].id) {
                        $hb.SupportSessions = ConvertTo-SitHeartbeatSupportSessions -Rows @(Invoke-SitSql -Auth $auth -Query 'EXEC sitsupport.usp_SupportSessions')
                    }
                } catch { Write-SitLog "uplink: the support sessions could not be read ($(("$_" -split "`n")[0])) - SupportSessions left out" WARN }
            }
            $code = Send-Uplink $hb
            # a 429 is "busy", never a refused field: no resend (UPDATE-RETRY-AFTER-1) - the hour stays unsent for the next beat
            if ($code -ge 400 -and $code -lt 500 -and -not (& $uplinkBusy)) {
                # §8.17: a refused heartbeat is lost - resend once without the optional fields, but KEEP LastRun (1.2.25: it
                # carries a release's ring 0 proof, RING0-PROOF-1). The first attempt and the resend are logged apart.
                # 1.2.38 HEARTBEAT-RESEND-KEEP-JOBS: Jobs and Alerts are kept too (the KPI gate judges from Jobs); a 4xx whose
                # answer names fields drops only those, the line says which and why.
                $rs = Get-SitHeartbeatResend -Heartbeat $hb -Code $code -Body $script:uplinkBody -Hour $hour
                Write-SitLog "uplink: $($rs.Line)" WARN
                $hb = $rs.Heartbeat
                $code = Send-Uplink $hb
                Write-SitLog "uplink: heartbeat $hour resend answered HTTP $code$(if ($code -ge 200 -and $code -lt 300) { '' } else { ' - this hour''s heartbeat is lost; the next run tries again' })" $(if ($code -ge 200 -and $code -lt 300) { 'OK' } else { 'WARN' })
            }
            if ($code -ge 200 -and $code -lt 300) {
                $hbRow = @{ PartitionKey = 'uplink'; RowKey = 'hb'; Hour = $hour; SentUtc = [datetime]::UtcNow }
                if ($edge.Mark) { $hbRow.EdgeMark = $edge.Mark }
                if ($edge.Due) { $hbRow.EdgeSentUtc = $nowUtc } elseif ($state.ContainsKey('hb') -and $state['hb'].EdgeSentUtc) { $hbRow.EdgeSentUtc = $state['hb'].EdgeSentUtc }   # the 15-min limit survives an hourly send
                Set-SitTableEntity -Account $acct -Table alerts -Entity $hbRow -Auth $auth
                # 1.2.31 (p), framework 12.6b: the answer names the licence that supersedes the installed one (supersededBy) -
                # noted for the updater, which asks Invardia for it on its next run (the watcher may not write releases/)
                $supBy = ConvertFrom-SitUplinkSupersededBy -Body $script:uplinkBody
                if ($supBy -and $supBy -ne "$lid") {
                    try { $null = Save-SitSupersededHint -Account $acct -SupersededBy $supBy -LicenceId "$lid" -Auth $auth -NowUtc $nowUtc; Write-SitLog "uplink: Invardia says the installed licence $(if ($lid) { $lid } else { '(none named)' }) was re-issued as $supBy - the updater fetches it on its next run" OK }
                    catch { Write-SitLog "uplink: Invardia re-issued the licence as $supBy, but the note for the updater could not be written ($(("$_" -split "`n")[0]))" WARN }
                }
                if ($forcedDue -and $hb.Contains('Update')) { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = $(if ($silentDue) { 'forcedsilent' } else { 'forced' }); Key = $forcedKey; SentUtc = [datetime]::UtcNow } -Auth $auth; Write-SitLog "uplink: heartbeat sent OUT OF CYCLE for the forced update ($($forced.lastResult): $($forced.reason))" OK }
                else { Write-SitLog "uplink: heartbeat $hour sent$(if ($edge.Due) { ' (a run started or ended - HB-EDGE-1)' })" OK }
            }
        }
        # Kind 'setup' (§8.7): once a day and on every change of state. 1.2.32 (UPLINK-SETUP, §8.7 "Customer consent"): default
        # ON for every identified install, like the heartbeat - sent unless SIT_SETUP_REPORT is 'off' (deploy -NoSetupReport);
        # an empty / missing value (an install deployed before 1.2.32) is ON. Never where the heartbeat does not go: the same
        # identified gate (install key + SIT_INSTALL_ID) as this block (Test-SitSetupReportOn)
        # review round 1 (1.2.32, A3): its own try / catch - an error here is a WARN and never skips health / guard below
        # (the run records went before the mails, part 1). UPDATE-RETRY-AFTER-1: not asked once Invardia said busy in this beat
        try {
            if (-not (& $uplinkBusy) -and (Test-SitSetupReportOn -Setting "$env:SIT_SETUP_REPORT" -UplinkKey $uplinkKey -InstallId "$env:SIT_INSTALL_ID") -and $setupSteps) {
                $lat = $null; try { $lat = ((Get-SitBlob -Account $acct -Container releases -Name 'latest.json' -Auth $auth).Content | ConvertFrom-Json).version } catch { }
                # the report and its hash from a set of runs (the identity-permissions probes read the latest failed runs' logs)
                $build = {
                    param($rr)
                    $denied = @{}
                    foreach ($pr in @(Get-SitRightsProbeRuns -List $list -Runs $rr -NowUtc $nowUtc | Select-Object -First 10)) {
                        if (-not $pr.LogBlob) { continue }
                        try { $d = Get-SitAuthDenial ((Get-SitBlob -Account $acct -Container logs -Name $pr.LogBlob -Auth $auth).Content); if ($d) { $denied[[string]$pr.RowKey] = $d; Write-SitLog "rights: $($pr.JobId) run $($pr.RowKey) was refused a right: $d" WARN } } catch { }
                    }
                    # the mail controls (Invardia task 39809c69, 2026-12-08; Get-SitMailControls): the CONFIGURED sender ($wantFrom,
                    # '' = mail off), the mail-check mailbox, and the recorded scope check of THAT sender ('' = not run yet)
                    $m2 = @(Get-SitTableEntity -Account $acct -Table alerts -Filter "PartitionKey eq 'uplink' and RowKey eq 'mailscope'" -Auth $auth)
                    $scopeOfSender = if ($m2 -and "$($m2[0].From)".Trim() -and "$($m2[0].From)".Trim() -ieq "$wantFrom".Trim()) { "$($m2[0].State)" } else { '' }
                    $rep = New-SitSetupReport -Install $inst -Steps $setupSteps -Runs $runs -Agents $agents -List $list -AlertTo $to -AlertFrom $wantFrom -MailProbe $probeMailbox -MailRestriction $scopeOfSender -LatestAgent $lat -SqlStore (Test-SitSqlStore) -AuthDenied $denied -NowUtc $nowUtc -OnDemandHosts $onDemandHosts `
                        -LiveRights $liveRights -SendFindings:(Test-SitSetupFindingsOn -Setting "$env:SIT_SETUP_FINDINGS") -RightsRuns $rr -Endpoints (& $getEp)
                    $sig = (@($rep.getStarted | ForEach-Object { "$($_.step)=$($_.state)" }) + @($rep.controls | ForEach-Object { "$($_.id)=$($_.state)/$($_.value)" }) + @($rep.findings | ForEach-Object { "f:$($_.id)=$($_.severity)/$($_.count)" }) + @(if ($rep.Contains('permissions')) { "p:$($rep.permissions.expected)/$($rep.permissions.missing)/$($rep.permissions.extra)/$(@($rep.missingIds) -join ',')" })) -join ';'
                    @{ Rep = $rep; Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($sig))).Substring(0, 16) }
                }
                # 1.2.35 review round 1 (B 2): first the report from the runs this run already read (the last 2 days); the OLDER
                # runs of a weekly / monthly job (identity-permissions within 2x its interval, <= 8 days; Get-SitRightsHistoryJobs,
                # <= 20 reads) are read only when a report may be due - a new UTC day, or that first report's hash changed since
                # the last one sent / refused (BaseHash) - never every 5 minutes
                $today = $nowUtc.ToString('yyyyMMdd')
                $base = & $build @($runs)
                $lastRow = if ($state['setupsent'] -and "$($state['setupsent'].Day)" -eq $today) { $state['setupsent'] } elseif ($state['setuprefused'] -and "$($state['setuprefused'].Day)" -eq $today) { $state['setuprefused'] } else { $null }
                if (Test-SitSetupBaseDue -BaseHash $base.Hash -Day $today -Sent $state['setupsent'] -Refused $state['setuprefused']) {
                    $rightsRuns = @($runs)
                    $d8 = $now.Date.AddDays(-8).ToString('yyyyMMdd')
                    $hist = @(Get-SitRightsHistoryJobs -List $list -Runs $runs -NowUtc $nowUtc)
                    foreach ($hj in $hist) {
                        try { $rightsRuns += @(Get-SitTableEntity -Account $acct -Table runs -Filter "PartitionKey ge '$d8' and PartitionKey lt '$($days[0])' and JobId eq '$hj'" -Auth $auth) }
                        catch { Write-SitLog "rights: the older runs of $hj could not be read ($(("$_" -split "`n")[0])) - judged on the last 2 days" WARN }
                    }
                    $full = if ($hist.Count) { & $build $rightsRuns } else { $base }
                    $rep = $full.Rep; $hash = $full.Hash
                    # review round 1 (1.2.32, B3): a refused report is recorded (hash + UTC day) and resent only when either changes
                    if (Test-SitSetupReportDue -Hash $hash -Day $today -Sent $state['setupsent'] -Refused $state['setuprefused']) {
                        $code = Send-Uplink $rep
                        # ENDPOINTS (1.2.48): a 4xx on a report that carries endpoints / resourceGroup is sent ONCE more without
                        # them, so the new fields never cost the setup report (the heartbeat drops them the same way)
                        if ($code -ge 400 -and $code -lt 500 -and -not (& $uplinkBusy) -and ($rep.Contains('endpoints') -or $rep.Contains('resourceGroup'))) {
                            $rep.Remove('endpoints'); $rep.Remove('resourceGroup')
                            Write-SitLog "uplink: setup report ($hash) answered HTTP $code - sent again without endpoints / resourceGroup" WARN
                            $code = Send-Uplink $rep
                        }
                        if ($code -ge 200 -and $code -lt 300) { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'setupsent'; Hash = $hash; BaseHash = $base.Hash; Day = $today; SentUtc = [datetime]::UtcNow } -Auth $auth; Write-SitLog "uplink: setup report sent ($hash)" OK }
                        # busy (503 / 429, UPDATE-RETRY-AFTER-1): NOT recorded as refused - the next beat sends it (nothing dropped)
                        elseif (-not (& $uplinkBusy)) { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = 'setuprefused'; Hash = $hash; BaseHash = $base.Hash; Day = $today; Code = [int]$code; RefusedUtc = [datetime]::UtcNow } -Auth $auth; Write-SitLog "uplink: setup report ($hash) answered HTTP $code - sent again when it changes or tomorrow" WARN }
                    } elseif ($lastRow -and "$($lastRow.BaseHash)" -ne $base.Hash) {
                        # the full report is the one already sent: remember this first report's hash, so the older runs are not read again
                        try { Set-SitTableEntity -Account $acct -Table alerts -Entity @{ PartitionKey = 'uplink'; RowKey = $(if ($lastRow -eq $state['setupsent']) { 'setupsent' } else { 'setuprefused' }); Hash = "$($lastRow.Hash)"; BaseHash = $base.Hash; Day = $today } -Auth $auth } catch { Write-SitLog "uplink: the setup report's BaseHash could not be saved ($((("$($_.Exception.Message)") -split "`n")[0])) - the older runs are read again next run" WARN }   # 1.2.35 review minor (1.2.36): said, never swallowed
                    }
                }            }
        } catch { Write-SitLog "uplink: setup report skipped this cycle - $(("$($_.Exception.Message)" -split "`n")[0])" WARN }
        # Kind 'health' (framework 12.11d, HEALTH-ALL-1) and Kind 'guard' (GUARD-1), 1.2.35 - ON by default for every identified
        # install, behind the same consent gate as the setup report (Test-SitSetupReportOn; never where the heartbeat does not go).
        # health: once per UTC-day cycle from facts this run already read (src/ScheduleIT/ScheduleIT.Health.ps1); guard: a record
        # when a guard starts tripping or what it holds changes, and one when it clears. A cycle / guard state is kept only once
        # Invardia answered (2xx, or a 4xx a resend cannot fix); no answer / 5xx = tried again next run. Its own try / catch.
        # UPDATE-RETRY-AFTER-1 (1.2.48): a 429 is "busy", never an answer - its state is not kept; once Invardia said busy in
        # this beat neither is asked (the next beat sends them)
        try {
            if (-not (& $uplinkBusy) -and (Test-SitSetupReportOn -Setting "$env:SIT_SETUP_REPORT" -UplinkKey $uplinkKey -InstallId "$env:SIT_INSTALL_ID")) {
                $answered = { param($code) $code -ge 200 -and $code -lt 500 -and $code -ne 429 }
                $cycleId = "sit-$($nowUtc.ToString('yyyy-MM-dd'))"
                if ("$(if ($state['health']) { $state['health'].SentCycleId })" -ne $cycleId) {
                    $dbOk = $null
                    if (Test-SitSqlStore) { $dbOk = $false; try { $dbOk = [bool]@(Invoke-SitSql -Auth $auth -Query 'SELECT 1 AS ok').Count } catch { Write-SitLog "health: the database did not answer ($(("$_" -split "`n")[0]))" WARN } }
                    $hs = Get-SitHealthSources -List $list -ListMissing:$listMissing -Runs $runs -Agents $agents -QuietHosts $quietHosts -OnDemandHosts $onDemandHosts -Database $dbOk -Watermark $state['wm'] -NowUtc $nowUtc
                    $hst = Step-SitHealthState -Prior $state['health'] -CycleId $cycleId -Anomalous ([bool]@($hs.Sources | Where-Object { $_.verdict -eq 'anomalous' }).Count) -NowUtc $nowUtc
                    $hRow = @{ PartitionKey = 'uplink'; RowKey = 'health'; State = $hst.State; Since = $hst.Since; Consecutive = [int]$hst.Consecutive; CycleId = $hst.CycleId; SentCycleId = "$(if ($state['health']) { $state['health'].SentCycleId })" }
                    $code = Send-Uplink (New-SitUplinkHealth -Install $inst -State $hst -CycleId $cycleId -Sources $hs.Sources -NotChecked $hs.NotChecked -NowUtc $nowUtc)
                    if (& $answered $code) { $hRow.SentCycleId = $cycleId }
                    Set-SitTableEntity -Account $acct -Table alerts -Entity $hRow -Auth $auth
                    Write-SitLog "uplink: health $cycleId $($hst.State) ($(@($hs.Sources | Where-Object { $_.verdict -eq 'anomalous' }).Count) of $(@($hs.Sources).Count) source(s) anomalous, $($hs.NotChecked) not checked) answered HTTP $code" $(if ($code -ge 200 -and $code -lt 300) { 'OK' } else { 'WARN' })
                }
                $gTrips = Get-SitGuardTrips -List $list -Runs $runs -Agents $agents -QuietHosts $quietHosts -NowUtc $nowUtc
                foreach ($g in @(Get-SitGuardRecords -Trips $gTrips -State $state -Install $inst -NowUtc $nowUtc -PortalUrl "$env:SIT_PORTAL_URL")) {
                    if (& $uplinkBusy) { break }   # UPDATE-RETRY-AFTER-1: the rest wait for the next beat, their states unchanged
                    $code = Send-Uplink $g.Record
                    if (& $answered $code) { Set-SitTableEntity -Account $acct -Table alerts -Entity $g.Row -Auth $auth }
                    Write-SitLog "uplink: guard $($g.Id) $($g.Record.GuardOutcome) answered HTTP $code" $(if ($code -ge 200 -and $code -lt 300) { 'OK' } else { 'WARN' })
                }
            }
        } catch { Write-SitLog "uplink: health / guard report skipped this cycle - $(("$($_.Exception.Message)" -split "`n")[0])" WARN }
    } catch { Write-SitLog "uplink: heartbeat / setup / health skipped this cycle - $($_.Exception.Message)" WARN }
}
# the support sweep (SECAUDIT-1a 4c: one of several independent sweepers): a support session past its time is closed,
# also when the support job and the updater do not run. A customer install only (the procedure exists there only).
if (Test-SitSqlStore) {
    try {
        if (@(Invoke-SitSql -Auth $auth -Query "SELECT OBJECT_ID('sitsupport.usp_SupportClose') AS id")[0].id) {
            $sw = @(Invoke-SitSql -Auth $auth -Query 'EXEC sitsupport.usp_SupportClose @how = @how' -Parameters @{ how = 'expiry' })
            if ($sw.Count -and [int]$sw[0].closed) { Write-SitLog "support sweep: $($sw[0].closed) session(s) past their time closed and read back" OK }
        }
    } catch { $failed++; Write-SitLog "support sweep: $(($_.Exception.Message -split "`n")[0])" ERROR }
}
if ($failed) { exit 1 }
Write-SitLog 'SUCCESS' OK
exit 0
