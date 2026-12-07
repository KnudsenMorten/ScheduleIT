# ScheduleIT servers: run-as accounts, the gMSA verification verdict and the agent's capabilities (ADMIN-UX-1 phase 2,
# owner 2026-12-01: "where can i define the gmsa settings for a server to onboard"). Dot-sourced by ScheduleIT.psm1.
# PURE functions only (tested in the Azure test runner); the Windows side (P/Invoke, the probe task, ACLs) is in
# src/runner/SitHost.psm1.
#
# A server's run-as list lives ON the server (C:\ProgramData\ScheduleIT\state\runas.json, SYSTEM + Administrators):
#   { "accounts": [ { "account": "DOMAIN\\gmsa-x$", "state": "Pending|Verified|Failed", "addedUtc": "...",
#                     "checkedUtc": "...", "seeded": false, "checks": [ { "name", "ok", "detail" } ] } ] }
# Only the server itself can mark an account Verified (it runs the checks); the portal and the job list cannot.

$script:RunAsNameRx = '^[A-Za-z0-9.-]+\\[A-Za-z0-9._-]+\$$'   # DOMAIN\name$ - the same rule as Test-SitJobList

function Test-SitRunAsName([AllowEmptyString()][string]$Account) {
    # $null when the name is a gMSA name ScheduleIT accepts (DOMAIN\name$), else why not
    if (-not $Account) { return 'the account name is missing' }
    if ($Account -match '^(NT AUTHORITY\\)?SYSTEM$') { return 'SYSTEM is always available - it is not added as a run-as account' }
    if ($Account -notmatch $script:RunAsNameRx) { return "'$Account' is not a gMSA name: DOMAIN\name$ (letters, digits, . _ -, ending in $)" }
    if (($Account -split '\\', 2)[1].Length -gt 16) { return "'$Account': a gMSA name is at most 15 characters before the $" }
    $null
}

function Get-SitRunAsEntry {
    # the entry for one account in a server's run-as list (case-insensitive), or $null
    param([AllowNull()][hashtable]$Registry, [Parameter(Mandatory)][string]$Account)
    if (-not $Registry -or -not $Registry.Contains('accounts')) { return $null }
    @($Registry.accounts | Where-Object { $_ -and "$($_.account)" -ieq $Account.Trim() }) | Select-Object -First 1
}

function Test-SitRunAsVerified {
    # $null when a job may run as $Account on this server (SYSTEM always; a gMSA only when Verified here), else why not
    param([AllowNull()][hashtable]$Registry, [AllowEmptyString()][string]$Account, [string]$HostName = $env:COMPUTERNAME)
    if (-not $Account -or $Account -match '^(NT AUTHORITY\\)?SYSTEM$') { return $null }
    $e = Get-SitRunAsEntry $Registry $Account
    if (-not $e) { return "runAs '$Account' is not a run-as account of $($HostName.ToLowerInvariant()): add it under Servers > $($HostName.ToLowerInvariant()) > Run-as accounts, and the server verifies it" }
    if ($e.state -ne 'Verified') {
        $why = @($e.checks | Where-Object { $_ -and -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) -join '; '
        return "runAs '$Account' is $($e.state) on $($HostName.ToLowerInvariant()), not Verified$(if ($why) { " ($why)" }) - fix it and press Verify again"
    }
    $null
}

function Test-SitBatchRight {
    <# The EFFECTIVE "Log on as a batch job" right of an account: it holds SeBatchLogonRight itself or through one of its
       groups, and neither it nor a group is listed in SeDenyBatchLogonRight. -Holders / -Denied = the SIDs the local
       security policy lists for the two rights (LsaEnumerateAccountsWithUserRight). Returns @{ ok; detail }. #>
    param([Parameter(Mandatory)][string]$AccountSid, [string[]]$GroupSids = @(), [string[]]$Holders = @(), [string[]]$Denied = @(), [hashtable]$Names = @{})
    $mine = @(@($AccountSid) + @($GroupSids) | Where-Object { $_ } | ForEach-Object { "$_".ToUpperInvariant() } | Select-Object -Unique)
    $nm = { param($s) if ($Names.ContainsKey($s)) { "$($Names[$s]) ($s)" } else { $s } }
    $deny = @($mine | Where-Object { $_ -in @($Denied | ForEach-Object { "$_".ToUpperInvariant() }) })
    if ($deny) { return @{ ok = $false; detail = "denied by 'Deny log on as a batch job' for $(& $nm $deny[0])" } }
    $hold = @($Holders | ForEach-Object { "$_".ToUpperInvariant() })
    if ($AccountSid.ToUpperInvariant() -in $hold) { return @{ ok = $true; detail = 'granted to the account' } }
    $via = @($mine | Where-Object { $_ -in $hold })
    if ($via) { return @{ ok = $true; detail = "granted through the group $(& $nm $via[0])" } }
    @{ ok = $false; detail = "the account does not hold 'Log on as a batch job' (Computer Configuration > Windows Settings > Security Settings > Local Policies > User Rights Assignment, by Group Policy); ScheduleIT never grants it" }
}

function Get-SitWellKnownSids([Parameter(Mandatory)][string]$AccountSid) {
    # the groups a domain gMSA is in before its token is known: Everyone, Authenticated Users, Users and (its primary
    # group) Domain Computers. The probe's token replaces this guess with the real list.
    $out = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545')
    if ($AccountSid -match '^(S-1-5-21-\d+-\d+-\d+)-\d+$') { $out += "$($Matches[1])-515" }
    $out
}

function Read-SitProbeResult {
    <# The probe's JSON (src/runner/Invoke-SitProbe.ps1, run AS the account) -> @{ user; groupSids; checks }. The group
       SIDs come from the token (groupSids) or, as a fallback, from 'whoami /groups /fo csv' (the SID column).
       -ExpectedSid (review 1.2.16 L): the account being checked; a result whose userSid is another (or none) is not the
       account's own and counts as no result - its groups and folder checks are ignored. #>
    param([AllowEmptyString()][string]$Json, [string]$ExpectedSid)
    $checks = [System.Collections.Generic.List[object]]::new()
    if (-not "$Json".Trim()) { return @{ user = ''; groupSids = @(); checks = @(@{ name = 'probe-ran'; ok = $false; detail = 'the probe wrote no result' }) } }
    try { $p = $Json | ConvertFrom-Json -AsHashtable } catch { return @{ user = ''; groupSids = @(); checks = @(@{ name = 'probe-ran'; ok = $false; detail = 'the probe result is not readable' }) } }
    if ($ExpectedSid -and "$($p['userSid'])".Trim() -ine $ExpectedSid.Trim()) {
        return @{ user = "$($p['user'])"; groupSids = @(); checks = @(@{ name = 'probe-ran'; ok = $false; detail = "the probe result is not from the account being checked (it names $(if ("$($p['user'])") { "$($p['user'])" } else { 'no account' })) - ignored" }) }
    }
    $sids = @($p['groupSids'] | Where-Object { "$_" -match '^S-1-[0-9-]+$' })
    if (-not $sids -and $p['groupsCsv']) {
        # "Group Name","Type","SID","Attributes" per line
        $sids = @(foreach ($l in ("$($p['groupsCsv'])" -split "`r?`n")) { if ($l -match '"(S-1-[0-9-]+)"') { $Matches[1] } })
    }
    $checks.Add(@{ name = 'probe-ran'; ok = $true; detail = "ran as $($p['user']) with PowerShell $($p['pwsh']), $($sids.Count) group(s) in its token" })
    $w = @($p['folders'] | Where-Object { $_ -and $_.need -eq 'write' })
    $wBad = @($w | Where-Object { -not $_.ok })
    if ($w) { $checks.Add(@{ name = 'folder-write'; ok = -not $wBad; detail = $(if ($wBad) { "cannot write to $(@($wBad | ForEach-Object { $_.path }) -join ', '): $($wBad[0].error)" } else { "writes its logs and run records ($($w.Count) folders)" }) }) }
    $r = @($p['folders'] | Where-Object { $_ -and $_.need -eq 'read' })
    $rBad = @($r | Where-Object { -not $_.ok })
    if ($r) { $checks.Add(@{ name = 'script-folders-read'; ok = -not $rBad; detail = $(if ($rBad) { "cannot read $(@($rBad | ForEach-Object { $_.path }) -join ', '): $($rBad[0].error)" } else { "reads the job list and the script folders ($($r.Count))" }) }) }
    @{ user = "$($p['user'])"; groupSids = $sids; checks = $checks.ToArray() }
}

function Get-SitProbeStartFailure([long]$TaskResult) {
    # why Task Scheduler could not start the probe as the account (its LastTaskResult, an unsigned HRESULT), in words
    $v = if ($TaskResult -gt [int]::MaxValue) { $TaskResult - 4294967296 } else { $TaskResult }
    switch ($v) {
        -2147023511 { "Windows refused the logon type: the account lacks 'Log on as a batch job' (0x80070569)" }
        -2147023570 { 'Windows could not log the account on: the server may not retrieve its managed password (0x8007052E) - check PrincipalsAllowedToRetrieveManagedPassword and purge the server''s tickets' }
        -2147023565 { 'the account is disabled (0x80070533)' }
        -2147023566 { 'the account is restricted (0x80070532)' }
        267011      { 'the probe task did not start in time' }
        default     { "Task Scheduler could not start the probe as the account (result 0x$('{0:X8}' -f [int]$v))" }
    }
}

function Get-SitRunAsVerdict([object[]]$Checks) {
    # Verified when there is at least one check and every check is ok; else Failed
    $c = @($Checks | Where-Object { $_ })
    if ($c.Count -and -not @($c | Where-Object { -not $_.ok }).Count) { 'Verified' } else { 'Failed' }
}

function Set-SitRunAsResult {
    # records a verification on the server's run-as list; returns the entry
    param([Parameter(Mandatory)][hashtable]$Registry, [Parameter(Mandatory)][string]$Account, [object[]]$Checks = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $e = Get-SitRunAsEntry $Registry $Account
    if (-not $e) { throw "'$Account' is not in this server's run-as list" }
    $e.checks = @($Checks | Where-Object { $_ } | ForEach-Object { [ordered]@{ name = "$($_.name)"; ok = [bool]$_.ok; detail = ("$($_.detail)" -replace '\s+', ' ').Trim() } })
    $e.state = Get-SitRunAsVerdict $e.checks
    $e.checkedUtc = $NowUtc.ToString('o')
    $e
}

function Add-SitSeededRunAs {
    # an account a job of THIS server already runs as (from before run-as lists) joins the list as Pending + seeded, so
    # the agent verifies it once by itself. Returns the accounts added.
    param([Parameter(Mandatory)][hashtable]$Registry, [AllowNull()][hashtable]$List, [Parameter(Mandatory)][string]$HostName)
    if (-not $Registry.Contains('accounts') -or $null -eq $Registry.accounts) { $Registry.accounts = @() }
    $added = @()
    foreach ($j in @(if ($List) { $List.jobs })) {
        if (-not $j -or $j.runner -ne 'local' -or "$($j['host'])" -ine $HostName) { continue }
        $a = "$($j['runAs'])".Trim()
        if (-not $a -or $a -match '^(NT AUTHORITY\\)?SYSTEM$' -or (Test-SitRunAsName $a) -or (Get-SitRunAsEntry $Registry $a)) { continue }
        $Registry.accounts = @($Registry.accounts) + @([ordered]@{ account = $a; state = 'Pending'; addedUtc = [datetime]::UtcNow.ToString('o'); checkedUtc = $null; seeded = $true; checks = @() })
        $added += $a
    }
    $added
}

function New-SitCapabilities {
    <# The agent's heartbeat Capabilities (the portal's Servers page and New job read it):
       { allowedRoots, packages: { enabled, runAs }, runAs: [ { account, state, checkedUtc, checks } ], pwsh, dotnet,
         agentVersion }. A server without it in its heartbeat runs an agent from before run-as lists. #>
    param($Config, [AllowNull()][hashtable]$Registry, [string]$AgentVersion = '', [string]$Pwsh = "$($PSVersionTable.PSVersion)",
          [string]$Dotnet = [System.Runtime.InteropServices.RuntimeInformation]::FrameworkDescription)
    $pk = if ($Config -and $Config.PSObject.Properties['packages'] -and $Config.packages) { $Config.packages } else { $null }
    [ordered]@{
        allowedRoots = @(if ($Config) { @($Config.allowedRoots) | Where-Object { $_ } | ForEach-Object { "$_" } })
        packages     = [ordered]@{ enabled = [bool]($pk -and $pk.enabled); runAs = @(if ($pk) { @($pk.runAs) | Where-Object { $_ } | ForEach-Object { "$_" } }) }
        runAs        = @(if ($Registry -and $Registry.Contains('accounts')) { foreach ($e in @($Registry.accounts | Where-Object { $_ })) {
                            [ordered]@{ account = "$($e.account)"; state = "$($e.state)"; checkedUtc = $e.checkedUtc; checks = @($e.checks | Where-Object { $_ }) } } })
        pwsh         = $Pwsh
        dotnet       = $Dotnet
        agentVersion = "$AgentVersion".Trim()
    }
}

function Get-SitRunLink {
    <# The portal address of one run, for an alert mail: <portal>/?run=<day>-<run id>#run-<day>-<run id>. The portal
       opens that run's log from the hash; the query part survives the sign-in round trip (a hash does not). $null when
       the portal address or the run is not known. #>
    param([AllowEmptyString()][string]$PortalUrl, [AllowEmptyString()][string]$PartitionKey, [AllowEmptyString()][string]$RowKey)
    if (-not $PortalUrl -or $PartitionKey -notmatch '^\d{8}$' -or $RowKey -notmatch '^[0-9]{8}-[0-9]{6}-[a-z0-9-]+$') { return $null }
    $k = "$PartitionKey-$RowKey"
    "$($PortalUrl.TrimEnd('/'))/?run=$k#run-$k"
}

# ---- framework MAIL-2 (1.2.19): the blue button, and the daily "Get Started not completed" mail ------------------------
function New-SitMailButton {
    <# ONE clear blue button (BRAND-2 brand blue #1B4FE4, white text) that deep-links into the portal. Inline styles only:
       mail clients drop style sheets. '' when there is no link. Pure. #>
    param([AllowEmptyString()][string]$Url, [Parameter(Mandatory)][string]$Text)
    if (-not $Url) { return '' }
    $h = { param($s) [Net.WebUtility]::HtmlEncode("$s") }
    "<p style=""margin:14px 0 6px 0""><a href=""$(& $h $Url)"" style=""display:inline-block;background:#1B4FE4;color:#FFFFFF;text-decoration:none;font-weight:600;padding:9px 18px;border-radius:6px"">$(& $h $Text)</a></p>"
}
function Get-SitGetStartedLink {
    <# The portal's Get Started page at one step. The query part survives the sign-in round trip (a hash does not); the
       portal opens the step from either. $null when the portal address is not known. Pure. #>
    param([AllowEmptyString()][string]$PortalUrl, [Parameter(Mandatory)][ValidatePattern('^[a-z]+$')][string]$Step)
    if (-not $PortalUrl) { return $null }
    "$($PortalUrl.TrimEnd('/'))/?getstarted=$Step#getstarted?step=$Step"
}
# the Get Started steps as the daily mail names them - the same titles as web/src/GetStarted.cs Plan (a test compares them)
$script:SitGetStartedSteps = [ordered]@{
    admins = @{ title = 'Administrators'; why = 'Fewer than two people have the SuperAdmin role: a script package one of them saved cannot be approved, and nobody can get in if that one person is away.' }
    alerts = @{ title = 'Alerts'; why = 'ScheduleIT cannot mail an alert when a job fails or is late.' }
    mailprobe = @{ title = 'Mail check mailbox'; why = 'No mailbox is named for the mail check, so ScheduleIT cannot prove that it sends only from its own mailbox, and a new alert sender cannot be saved.' }
    server = @{ title = 'Your first server'; why = 'No server runs the ScheduleIT agent yet, so no job can run on a server. Install the agent on a Windows server: Get Started shows the command.' }
    availability = @{ title = 'Portal availability'; why = 'Nobody has chosen yet whether the portal starts when someone opens it (on demand, the default) or runs all the time (24x7).' }
    profiles = @{ title = 'Rights for Azure jobs'; why = 'No rights profile for Azure jobs is set up: jobs run only on your servers.' }
    licence = @{ title = 'Licence'; why = 'The edition is not settled yet (waiting for its licence, unreadable or ended).' }
    support = @{ title = 'Support access'; why = 'ScheduleIT does not know yet how much Invardia''s support may do.' }
}
function Get-SitGetStartedOpenSteps {
    <# The open Get Started steps for the watcher's daily mail - ONE rule, the portal's (product review of 858ff23, M4):
       web/src/GetStarted.cs decides every step, and the portal publishes the open ones in sit.settings GetStartedOpen as
       "req:<keys>;opt:<keys>" (a plain comma list from before = required). The watcher only reads it (SELECT). "Alerts" is
       never in the mail: a mail that goes out proves it. Returns [ { key, title, why, optional } ]. Pure. #>
    param([AllowEmptyString()][string]$PortalOpen = '')
    $req = @(); $opt = @()
    foreach ($part in "$PortalOpen" -split ';') {
        $p = $part.Trim(); if (-not $p) { continue }
        if ($p -like 'opt:*') { $opt += @($p.Substring(4) -split ',' | ForEach-Object Trim | Where-Object { $_ }) }
        elseif ($p -like 'req:*') { $req += @($p.Substring(4) -split ',' | ForEach-Object Trim | Where-Object { $_ }) }
        else { $req += @($p -split ',' | ForEach-Object Trim | Where-Object { $_ }) }
    }
    $mk = { param($k, $o) $s = $script:SitGetStartedSteps[$k]; if ($s -and $k -ne 'alerts') { [pscustomobject]@{ key = $k; title = $s.title; why = $s.why; optional = $o } } }
    @(@($req | Select-Object -Unique | ForEach-Object { & $mk $_ $false }) + @($opt | Select-Object -Unique | ForEach-Object { & $mk $_ $true }))
}
function Get-SitMailScopeProbe {
    <# The OTHER mailbox the scope self-check tries to send as (security round 2 of 9834d5f, N-M1 + L-a): ONE fixed
       mailbox of the tenant that the install records at deploy (-MailScopeProbe -> SIT_MAIL_PROBE), outside ScheduleIT's
       Exchange scope - never a sender, old or new, and never a recipient (a scope that covers both the old and the new
       sender would read as "may send as anyone"). A SuperAdmin chooses it in the portal (Invardia 2026-12-05). '' = none:
       the check is then not-verified. Pure. #>
    param([AllowEmptyString()][string]$From, [AllowEmptyString()][string]$VerifiedFrom = '', [AllowEmptyString()][string]$InstallFrom = '', [AllowEmptyString()][string]$Probe = '')
    $p = "$Probe".Trim()
    if (-not $p -or $p -notmatch '^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$') { return '' }
    foreach ($s in @($From, $VerifiedFrom, $InstallFrom)) { if ("$s".Trim() -and $p -ieq "$s".Trim()) { return '' } }
    $p
}
function Test-SitScopeCheckDue {
    <# Is the scope self-check due this watcher run? (product round 2 of 9834d5f, H): AT ONCE when the wanted sender
       differs from the sender the last recorded check was for; otherwise once per 24 h, whatever its state - never every
       cycle (a failed or not-verified state used to re-run it, and its SECURITY mail, every 5 minutes). Pure. #>
    param([AllowEmptyString()][string]$Want, [AllowEmptyString()][string]$LastFrom = '', $LastAtUtc = $null, [datetime]$NowUtc = [datetime]::UtcNow,
          [AllowEmptyString()][string]$Probe = '', [AllowEmptyString()][string]$LastProbe = '')   # a new probe mailbox: at once too
    if (-not "$Want".Trim()) { return $false }
    if (-not $LastAtUtc -or "$LastFrom".Trim() -ine "$Want".Trim() -or "$Probe".Trim() -ine "$LastProbe".Trim()) { return $true }
    ($NowUtc - (ConvertTo-SitUtc $LastAtUtc)).TotalHours -ge 24
}
function Get-SitSenderVerdict {
    <# The scope self-check's verdict from two test sends that can never be delivered (no recipient): AS the sender
       (-SelfCode) and AS another mailbox of the tenant (-OtherCode). 400 = Graph accepted the right and refused only the
       empty message; 403 = the identity may not send as that mailbox.
         verified     the sender may send (400) and another mailbox may not (403): Mail.Send is limited to the sender
         failed       another mailbox is accepted (400): Mail.Send is NOT limited - it may send as anyone
         not-allowed  the sender itself is refused (403): an Exchange admin must allow this mailbox first
         not-verified anything else (no other mailbox to try, a network error)
       Pure. #>
    param([int]$SelfCode, [int]$OtherCode)
    if ($OtherCode -eq 400) { return 'failed' }
    if ($SelfCode -eq 403) { return 'not-allowed' }
    if ($SelfCode -eq 400 -and $OtherCode -eq 403) { return 'verified' }
    'not-verified'
}
function Test-SitMailSender {
    <# The scope self-check for one sender (M1 of the security review of 858ff23): the two test sends, then the verdict.
       -Send { param($mailbox) -> the HTTP status } (the watcher passes the Graph call; tests pass a fake). A send that
       THROWS (no token, a network error) is a result too: not-verified with the error (1.2.19 review E/F low), so the
       watcher records the attempt and waits as after any other result - never a repeat every cycle. #>
    param([Parameter(Mandatory)][string]$From, [AllowEmptyString()][string]$Other, [Parameter(Mandatory)][scriptblock]$Send)
    try {
        $self = [int](& $Send $From)
        $oth = if ($Other) { [int](& $Send $Other) } else { 0 }
    } catch {
        return [pscustomobject]@{ From = $From; Other = $Other; State = 'not-verified'; Error = $true; Why = "the mail check could not run: $((("$($_.Exception.Message)") -split "`n")[0])" }
    }
    [pscustomobject]@{ From = $From; Other = $Other; Error = $false; State = (Get-SitSenderVerdict -SelfCode $self -OtherCode $oth); Why = $(if ($Other) { "as the sender: HTTP $self; as the probe mailbox: HTTP $oth" } else { "as the sender: HTTP $self; no mail check mailbox is set - choose one in Get Started > Mail check mailbox (or -MailScopeProbe at install)" }) }
}
function Get-SitScopeSecurityAlert {
    <# The SECURITY alert of a FAILED scope check (Mail.Send not limited to one mailbox), or $null (1.2.19 review E/F lows):
       raised on EVERY run while the recorded check for the wanted sender says failed - not only on the run that checked -
       under ONE key a day, so a send that failed is tried again on a later run the same day and at most one is delivered a
       day (the watcher records a key only once its mail went out). It names the sender that was CHECKED (-CheckedFrom, the
       record's From), never the sender the watcher happens to send from. Pure. #>
    param([AllowEmptyString()][string]$State, [AllowEmptyString()][string]$CheckedFrom, [AllowEmptyString()][string]$Want, [datetime]$Day)
    if ($State -ne 'failed' -or -not "$CheckedFrom".Trim() -or "$CheckedFrom".Trim() -ine "$Want".Trim()) { return $null }
    [pscustomobject]@{
        Key = "scope|$($Day.ToString('yyyyMMdd'))"; Subject = 'the watcher may send mail AS ANY mailbox'
        Body = "The watcher's Mail.Send right is not limited to $("$CheckedFrom".Trim()): a test send as another mailbox of the tenant was accepted by Graph (the message had no recipient, nothing was sent). Scope it with an Exchange RBAC for Applications management scope."
    }
}
function Select-SitAlertSender {
    <# Which sender the watcher sends from this run (M1 of the security review of 858ff23): the install's own sender, as
       before; a sender set in the portal only once the scope self-check has verified it - until then the last verified
       sender, else the install's own sender (trusted as in 1.2.18; review F of d78e2cf M1: an unverified portal sender
       plus a redeploy with a new -AlertFrom must never stop all mail), else none (an install with no sender of its own).
       Returns { From; Status } (Status = plain words for the portal, '' when all is well). Pure. #>
    param([AllowEmptyString()][string]$Want, [AllowEmptyString()][string]$InstallFrom = '', [AllowEmptyString()][string]$VerifiedFrom = '', [AllowEmptyString()][string]$State = '')
    if (-not $Want -or $Want -ieq $InstallFrom -or $Want -ieq $VerifiedFrom) { return [pscustomobject]@{ From = $Want; Status = '' } }
    $why = switch ($State) {
        'not-allowed' { 'Exchange does not let ScheduleIT send from it yet - an Exchange admin must allow it' }
        'failed' { "ScheduleIT's mail right is not limited to one mailbox - an Exchange admin must limit it first" }
        default { 'the mail check could not verify it yet' }
    }
    if ($VerifiedFrom) { [pscustomobject]@{ From = $VerifiedFrom; Status = "The new sender $Want is not used yet: $why. Alerts are still sent from $VerifiedFrom." } }
    elseif ($InstallFrom) { [pscustomobject]@{ From = $InstallFrom; Status = "The new sender $Want is not used yet: $why. Alerts are still sent from $InstallFrom." } }
    else { [pscustomobject]@{ From = ''; Status = "The sender $Want is not used yet: $why. No alert mail is sent until it is." } }
}
function Resolve-SitAlertMailSettings {
    <# The watcher's alert sender and standard recipients (1.2.19, Invardia's ruling 2026-12-04): the portal's Alerts
       settings (sit.settings AlertFrom / AlertTo) when the portal has them, else the install's first value (-AlertFrom /
       -AlertTo, the watcher job's SIT_ALERT_FROM / SIT_ALERT_TO). Pure. #>
    param([object[]]$Rows = @(), [AllowEmptyString()][string]$EnvFrom = '', [AllowEmptyString()][string]$EnvTo = '')
    $v = @{}; foreach ($r in @($Rows)) { if ($r -and "$($r.Name)") { $v["$($r.Name)"] = "$($r.Value)" } }
    $split = { param($s) @("$s" -split '[,;]' | ForEach-Object Trim | Where-Object { $_ }) }
    $portal = $v.ContainsKey('AlertFrom') -or $v.ContainsKey('AlertTo')
    [pscustomobject]@{
        From = $(if ($v.ContainsKey('AlertFrom')) { $v['AlertFrom'].Trim() } else { "$EnvFrom".Trim() })
        To = @(if ($v.ContainsKey('AlertTo')) { & $split $v['AlertTo'] } else { & $split $EnvTo })
        Source = $(if ($portal) { 'portal' } else { 'install' })
        InstallFrom = "$EnvFrom".Trim(); InstallTo = @(& $split $EnvTo)
    }
}
function New-SitGetStartedMail {
    <# The daily mail while a REQUIRED Get Started step is open (MAIL-2 point 8): each required step, why it matters, a blue
       button straight to it and a documentation link; the optional open steps listed apart, as optional - they never make
       the mail go out on their own. $null when no required step is open (it stops by itself). What = the subject's "what
       happened"; the watcher formats the mail with Format-SitMail (kind ACTION: "[<Environment>] Action needed: ..."). Pure. #>
    param([object[]]$Open = @(), [AllowEmptyString()][string]$PortalUrl)
    $req = @($Open | Where-Object { -not $_.optional }); $opt = @($Open | Where-Object { $_.optional })
    if (-not $req.Count) { return $null }
    $h = { param($s) [Net.WebUtility]::HtmlEncode("$s") }
    $doc = if ($PortalUrl) { "$($PortalUrl.TrimEnd('/'))/#help" } else { '' }   # the product documentation, in the portal's Help
    $docLink = if ($doc) { '<span style="font-size:12px"><a href="' + (& $h $doc) + '">How it works (Help)</a></span>' } else { '' }
    $item = { param($s) "<li style=""margin:0 0 10px 0""><b>$(& $h $s.title)</b>: $(& $h $s.why)$(New-SitMailButton -Url (Get-SitGetStartedLink -PortalUrl $PortalUrl -Step $s.key) -Text "Open: $($s.title)")$docLink</li>" }
    $n = $req.Count
    [pscustomobject]@{
        What    = "$n required setup step$(if ($n -ne 1) { 's' }) still open"
        Type    = 'HTML'
        Body    = @"
<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px">
<p>ScheduleIT is not fully set up yet. Until these required steps are done, some of it cannot work:</p>
<ul style="padding-left:18px">$(($req | ForEach-Object { & $item $_ }) -join '')</ul>
$(if ($opt.Count) { "<p>Optional - not needed, but worth a look:</p><ul style=""padding-left:18px"">$(($opt | ForEach-Object { & $item $_ }) -join '')</ul>" })
<p style="color:#666;font-size:12px">This mail comes once a day while a required step is open, and stops by itself when they are done.</p>
</div>
"@
    }
}

function Get-SitOnDemandHosts {
    <# The servers a SuperAdmin flagged as on-demand test servers (OnDemand = true on their HOSTS row, set in the portal;
       never the agent's own channel - a channel-based exemption would let a dead production canary hide). Lower-case
       names; such a server is not counted as silent while it is offline. Pure. #>
    param([AllowNull()][object[]]$Hosts)
    @($Hosts | Where-Object { $_ -and ($_.OnDemand -eq $true -or "$($_.OnDemand)" -eq 'True') } | ForEach-Object { "$($_.RowKey)".ToLowerInvariant() } | Where-Object { $_ } | Sort-Object -Unique)
}

# ---- the agent's watchdog (1.2.16, agreed with Invardia 2026-12-01) -------------------------------------------------
# The agent stays ONE long-running loop (Priority 7, IgnoreNew; no task time limit, PT0S). A watcher that does not share
# its thread ends the process when the current 10-second cycle runs longer than its deadline (2 minutes, or longer for a
# step that says so: a run-as probe, the self-update, a big job-list sync); the task's repeating trigger starts it again.
$script:SitWatchdogDefaultSec = 120
$script:SitWatchdogExitCode = 97
function Get-SitWatchdogDeadline {
    <# The cycle's deadline in seconds after its start when a step needs -NeedSec from NOW (pure): never shorter than
       the current deadline, never shorter than the 2-minute default. #>
    param([Parameter(Mandatory)][datetime]$CycleStartUtc, [int]$CurrentSec = $script:SitWatchdogDefaultSec, [Parameter(Mandatory)][int]$NeedSec, [datetime]$NowUtc = [datetime]::UtcNow)
    $elapsed = [math]::Max(0, ($NowUtc - $CycleStartUtc).TotalSeconds)
    [int][math]::Ceiling([math]::Max([math]::Max($CurrentSec, $script:SitWatchdogDefaultSec), $elapsed + [math]::Max(0, $NeedSec)))
}
function Test-SitWatchdogOverdue {
    <# $true when the current cycle has run longer than its deadline (pure; the watcher's one decision). A deadline
       below 30 s counts as 30 s; an unknown start is not overdue. #>
    param([Nullable[datetime]]$CycleStartUtc, [int]$DeadlineSec = $script:SitWatchdogDefaultSec, [datetime]$NowUtc = [datetime]::UtcNow)
    if ($null -eq $CycleStartUtc) { return $false }
    ($NowUtc - [datetime]$CycleStartUtc).TotalSeconds -gt [math]::Max(30, $DeadlineSec)
}
function Test-SitAgentTaskSettings {
    <# What is wrong with the agent task's definition for the watchdog (pure): a stopped agent must be started again
       within a few minutes, so a repeating trigger of at most 15 minutes must exist (the installers: every 5 min,
       IgnoreNew). The time limit stays as it is (none, PT0S). Empty = right. #>
    param([AllowEmptyCollection()][string[]]$Intervals = @())
    $ok = @($Intervals | Where-Object { $_ } | Where-Object { try { [Xml.XmlConvert]::ToTimeSpan("$_").TotalMinutes -le 15 } catch { $false } })
    if (-not $ok) { return 'no repeating trigger that starts a stopped agent again within 15 minutes -> every 5 minutes' }
}
