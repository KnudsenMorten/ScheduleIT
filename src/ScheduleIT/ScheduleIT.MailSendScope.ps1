# ScheduleIT.MailSendScope.ps1 -- the mail-send package runner's one-mailbox scope, checked DAILY by its OWN identity
# (framework ONE-SENDER-1 point 5, Invardia ruling 2026-12-05: id-sit-pkg-mail-send "is still scoped to that one mailbox and
# that scope is checked daily (point 4), never only at deploy"; the method is ONE-SENDER-1 D: "SI's Graph probe, NO new
# right"). Dot-sourced by ScheduleIT.psm1.
#
#   1. caj-sit-updater (every 15 min) asks once a day: ONE message { scopeProbe = 'mail-send'; probe } on sit-pkg-mail-send,
#      where it already holds Storage Queue Data Message Sender (no new right). Only when the deploy deployed
#      caj-sit-pkg-mail-send (SIT_PKG_MAILSEND=1): the updater holds no right on the runner job itself.
#   2. caj-sit-pkg-mail-send (cloud/runner/Invoke-SitSharedRunner.ps1) takes it and, as id-sit-pkg-mail-send, makes the two
#      test sends that can never be delivered (no recipient): AS its mailbox (SIT_PKG_MAILBOX; 400 = allowed) and AS the
#      install's probe mailbox outside the scope (403 = limited) - the watcher's own check (Test-SitMailSender). No job
#      runs, nothing is unpacked; the message carries no code and no job. The result goes to the logs container
#      (_scope/mail-send.json), where the runner already writes its logs.
#   3. caj-sit-watcher reads it every run: failed (another mailbox accepted = Mail.Send NOT limited) is ONE SECURITY mail a
#      day and the heartbeat's Mail.restriction 'failed'; a check that has not come back for 48 h is said (WARN).
# Everything that decides is pure here (tests/ScheduleIT.MailSendScope.Tests.ps1).

$script:SitMailSendScopeBlob = '_scope/mail-send.json'       # logs container: the runner's last result
$script:SitMailSendAskBlob = '_scope/mail-send.ask.json'     # logs container: the updater's last ask
$script:SitMailSendQueue = 'sit-pkg-mail-send'
$script:SitMailSendJob = 'caj-sit-pkg-mail-send'
$script:SitMailRx = '^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$'

function Get-SitScopeRecordTime($Record) {
    # the record's atUtc as a UTC datetime, $null when it has none
    if (-not $Record) { return $null }
    $v = if ($Record -is [System.Collections.IDictionary]) { $Record['atUtc'] } else { $Record.atUtc }
    if (-not $v) { return $null }
    try { ConvertTo-SitUtc $v } catch { $null }
}

function Test-SitMailSendDeployed {
    <# Pure. Is the mail-send runner deployed in this install? The deploy says so (Deploy-SitCloudJobs: SIT_PKG_MAILSEND = '1'
       when it deployed caj-sit-pkg-mail-send) - the updater holds no right on the runner job to look (the package runners are
       separated by design, Invardia 2026-12-05). Anything but '1' = no. #>
    param([AllowEmptyString()][string]$Flag = '')
    "$Flag".Trim() -eq '1'
}

function Test-SitMailSendProbeDue {
    <# Pure. Does the updater ask the mail-send runner for its scope check this run? Once a day: when the last result
       (-Last, _scope/mail-send.json) is missing or 24 h old - but never again while an ask (-Ask) of the last 6 h waits
       for its result (the runner wakes on the message within a minute; a lost one is asked again after 6 h). #>
    param($Last, $Ask, [datetime]$NowUtc = [datetime]::UtcNow)
    $lt = Get-SitScopeRecordTime $Last; $at = Get-SitScopeRecordTime $Ask
    if ($lt -and ($NowUtc - $lt).TotalHours -lt 24) { return $false }
    if ($at -and ($NowUtc - $at).TotalHours -lt 6 -and (-not $lt -or $lt -lt $at)) { return $false }
    $true
}

function New-SitMailSendProbeMessage {
    <# Pure. The updater's daily ask: { scopeProbe = 'mail-send'; probe = the install's probe mailbox ('' = the runner's
       own SIT_MAIL_PROBE); askedUtc }. No job, no code, no parameter of a package. #>
    param([AllowEmptyString()][string]$Probe = '', [datetime]$NowUtc = [datetime]::UtcNow)
    $p = "$Probe".Trim(); if ($p -notmatch $script:SitMailRx) { $p = '' }
    [ordered]@{ scopeProbe = 'mail-send'; probe = $p; askedUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}

function Test-SitMailSendProbeMessage {
    <# Pure. Why a scope-probe message is refused by the shared runner of -RightsProfile ('' = taken): only the mail-send
       runner takes it, and it holds nothing but scopeProbe = 'mail-send', a probe mailbox (or '') and askedUtc. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Message, [Parameter(Mandatory)][string]$RightsProfile)
    if ($RightsProfile -cne 'mail-send') { return "a mail scope check is taken only by the mail-send runner, not '$RightsProfile'" }
    if ("$($Message['scopeProbe'])" -cne 'mail-send') { return "scopeProbe '$($Message['scopeProbe'])' is not mail-send" }
    $extra = @($Message.Keys | Where-Object { "$_" -notin 'scopeProbe', 'probe', 'askedUtc' })
    if ($extra.Count) { return "a mail scope check carries nothing else (got $($extra -join ', '))" }
    $p = "$($Message['probe'])".Trim()
    if ($p -and $p -notmatch $script:SitMailRx) { return "the probe mailbox '$p' is not a mail address" }
    ''
}

function Invoke-SitGraphProbeSend {
    <# One test send that can never be delivered (no recipient, not saved) AS -Mailbox, with this job's own identity:
       returns the HTTP status (400 = Graph accepted the right and refused only the empty message; 403 = may not send as
       that mailbox). The same probe the watcher makes for its sender. #>
    param([Parameter(Mandatory)][string]$Mailbox, [hashtable]$Auth = @{ Kind = 'Auto' })
    $body = '{"message":{"subject":"ScheduleIT scope check (never sent)","body":{"contentType":"Text","content":"-"},"toRecipients":[]},"saveToSentItems":false}'
    $tk = Get-SitAccessToken -Resource Graph -Auth $Auth
    [int](Invoke-WebRequest -Method Post -Uri "https://graph.microsoft.com/v1.0/users/$([uri]::EscapeDataString($Mailbox))/sendMail" -Headers @{ Authorization = "Bearer $tk" } -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -SkipHttpErrorCheck -TimeoutSec 30).StatusCode
}

function Invoke-SitMailSendScopeProbe {
    <# The mail-send runner's own check: its mailbox (-Mailbox, SIT_PKG_MAILBOX) and the probe mailbox outside its scope
       (-Probe; Get-SitMailScopeProbe refuses the mailbox itself), the two test sends through -Send { param($mailbox) ->
       HTTP status } (Test-SitMailSender: a send that throws is not-verified with its reason). Returns the record for
       _scope/mail-send.json: { identity; from; probe; state = verified | failed | not-allowed | not-verified; why; atUtc }. #>
    param([AllowEmptyString()][string]$Mailbox = '', [AllowEmptyString()][string]$Probe = '', [Parameter(Mandatory)][scriptblock]$Send, [datetime]$NowUtc = [datetime]::UtcNow)
    $at = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $mb = "$Mailbox".Trim()
    if ($mb -notmatch $script:SitMailRx) { return [ordered]@{ identity = 'id-sit-pkg-mail-send'; from = ''; probe = ''; state = 'not-verified'; why = 'the mail-send runner names no mailbox (SIT_PKG_MAILBOX: run deploy/Deploy-SitCloudJobs.ps1)'; atUtc = $at } }
    $other = Get-SitMailScopeProbe -From $mb -Probe $Probe
    $chk = Test-SitMailSender -From $mb -Other $other -Send $Send
    [ordered]@{ identity = 'id-sit-pkg-mail-send'; from = $mb; probe = $other; state = "$($chk.State)"; why = "$($chk.Why)"; atUtc = $at }
}

function Get-SitMailSendScopeView {
    <# Pure. What the watcher makes of the runner's last result (-Record) and the updater's last ask (-Ask):
         State  none         no result and no ask (no mail-send runner in this install)
                not-checked  asked more than 2 h ago, but no result of the last 48 h came back
                verified | failed | not-allowed | not-verified   the last result
         Alert  failed = the SECURITY alert under ONE key a day (mailsend-scope|yyyyMMdd), else $null
         Line   a sentence for the log and the portal. #>
    param($Record, $Ask, [datetime]$NowUtc = [datetime]::UtcNow, [datetime]$Day = [datetime]::UtcNow)
    $rt = Get-SitScopeRecordTime $Record; $at = Get-SitScopeRecordTime $Ask
    $get = { param($o, $n) if ($null -eq $o) { '' } elseif ($o -is [System.Collections.IDictionary]) { "$($o[$n])" } else { "$($o.$n)" } }
    $fresh = $rt -and ($NowUtc - $rt).TotalHours -lt 48
    if (-not $rt -and -not $at) { return [pscustomobject]@{ State = 'none'; Alert = $null; Line = 'mail-send scope: no mail-send runner has been asked (none in this install)' } }
    if (-not $fresh -and $at -and ($NowUtc - $at).TotalHours -ge 2) {
        return [pscustomobject]@{ State = 'not-checked'; Alert = $null; Line = "mail-send scope: the daily check did not come back (asked $($at.ToString('yyyy-MM-dd HH:mm'))Z$(if ($rt) { ", last result $($rt.ToString('yyyy-MM-dd HH:mm'))Z" } else { ', no result yet' })) - is caj-sit-pkg-mail-send running?" }
    }
    if (-not $rt) { return [pscustomobject]@{ State = 'not-checked'; Alert = $null; Line = 'mail-send scope: asked, the first result is on its way' } }
    $st = & $get $Record 'state'; $from = & $get $Record 'from'
    $alert = $null
    if ($st -eq 'failed') {
        $alert = [pscustomobject]@{ Key = "mailsend-scope|$($Day.ToString('yyyyMMdd'))"; Subject = 'the mail-send package runner may send mail AS ANY mailbox'
            Body = "The Mail.Send right of the mail-send package runner (id-sit-pkg-mail-send) is not limited to $from`: a test send as another mailbox of the tenant was accepted by Graph (the message had no recipient, nothing was sent). Scope it with an Exchange RBAC for Applications management scope of that one mailbox." }
    }
    [pscustomobject]@{ State = $(if ($st) { $st } else { 'not-verified' }); Alert = $alert; From = $from; Line = "mail-send scope for $(if ($from) { $from } else { '(no mailbox)' }): $st ($(& $get $Record 'why'); checked $($rt.ToString('yyyy-MM-dd HH:mm'))Z)" }
}

function Resolve-SitMailSendViewDeployed {
    <# Pure (1.2.25: the 1.2.24 text "the mailsend-scope alert closes when its runner is removed" made true). The watcher's
       view of the mail-send runner, corrected by what the DEPLOY says (Deploy-SitCloudJobs gives the watcher
       SIT_PKG_MAILSEND = '1' when it deployed caj-sit-pkg-mail-send, '0' ONLY when it read back that the job does not exist
       (GET 404), '' (unknown) when the runner was skipped with an error or could not be read - '' keeps the records' view):
         '1'          deployed: the view stays as the records say
         '0'          NOT deployed: State none whatever _scope/mail-send.json and .ask.json still hold (nothing deletes them),
                      so an open mailsend-scope alert closes quietly (recorded, no resolved mail - Get-SitScopeAlertFate) and
                      an old 'failed' record no longer turns the heartbeat's Mail.restriction to failed
         anything else (unset: a watcher last deployed before 1.2.25) = unknown: the view stays as the records say - a
                      SECURITY alert is never closed on a guess; the next deploy sets the flag. #>
    param($View, [AllowNull()][AllowEmptyString()][string]$Flag)
    if ("$Flag".Trim() -ne '0') { return $View }
    [pscustomobject]@{ State = 'none'; Alert = $null; Line = 'mail-send scope: no mail-send runner is deployed in this install (the deploy says so) - its last records are not used' }
}

function Get-SitHeartbeatOptionalComponents {
    <# Pure (1.2.37, framework RIGHTS-LIVE-1 point 4). The heartbeat's optionalComponents [{ key, state }]: the optional
       components whose rights rows carry a featureKey in deploy/sit-identity-rights.json, so Invardia's daily rights read
       judges a 'feature' row only when its component is on. Today ONE: 'pkg-mail-send', the shared mail-send runner
       caj-sit-pkg-mail-send, from the DEPLOY's flag SIT_PKG_MAILSEND (Deploy-SitCloudJobs, Get-SitMailSendDeployFlag):
       '1' = deployed -> on, '0' = read back as not existing (GET 404) -> off, anything else (unset, '', a skipped or
       unreadable runner) = unknown -> LEFT OUT, never guessed (Invardia: "unreadable ones are left out"). -> an array
       (empty = send no optionalComponents).
       1.2.37 (RIGHTS-HANDOVER-CONVERTER; both keys approved by Invardia 2026-12-09): 'customer-install' and 'vendor-install',
       the per-install conditions of the rights list handed over (tools/ConvertTo-SitInvardiaRights.ps1): -InstallKind
       'customer' -> customer-install on + vendor-install off; 'vendor' (the vendor's own install) -> the reverse; anything
       else (no record yet, a record from before 1.2.37) = unknown -> both LEFT OUT. The kind is the updater's
       (SIT_CHANNEL set = a customer install, the same test its daily rights check uses), recorded in
       releases/live-rights-state.json (installKind), which the watcher reads.
       lane l40a (CUSTOMER-TRUST-LAYER-1 v4 point 11): 'customer-trust' - the opt-in customer trust layer, whose rights rows
       the hand-over writes as feature customer-trust - from -TrustLayer 'on' | 'off' (Get-SitTrustOptionalState: the updater's
       fresh record); '' = LEFT OUT (no fresh known record). Sent since lane l41a: Invardia 2026-12-09 - the TrustLayer field is
       live and customer-trust is THE feature key for all products.
       lane l44a (PRIVATE-SUPPORT-READ-1): 'support-query' - the support-query read path, whose rights rows the hand-over writes
       as feature support-query - from -SupportQuery 'on' | 'off'; '' = LEFT OUT. The watcher does not send it yet (the key
       waits on Invardia's acceptance and the owner decision 15f4b90b; until then the rows are never held). #>
    param([AllowNull()][AllowEmptyString()][string]$MailSendFlag, [AllowNull()][AllowEmptyString()][string]$InstallKind = '', [AllowNull()][AllowEmptyString()][string]$TrustLayer = '',
        [AllowNull()][AllowEmptyString()][string]$SupportQuery = '')
    $f = "$MailSendFlag".Trim(); $k = "$InstallKind".Trim(); $tl = "$TrustLayer".Trim(); $sq = "$SupportQuery".Trim()
    @(if ($f -eq '1') { [ordered]@{ key = 'pkg-mail-send'; state = 'on' } } elseif ($f -eq '0') { [ordered]@{ key = 'pkg-mail-send'; state = 'off' } }
      if ($k -ceq 'customer') { [ordered]@{ key = 'customer-install'; state = 'on' }; [ordered]@{ key = 'vendor-install'; state = 'off' } }
      elseif ($k -ceq 'vendor') { [ordered]@{ key = 'customer-install'; state = 'off' }; [ordered]@{ key = 'vendor-install'; state = 'on' } }
      if ($tl -cin 'on', 'off') { [ordered]@{ key = 'customer-trust'; state = $tl } }
      if ($sq -cin 'on', 'off') { [ordered]@{ key = 'support-query'; state = $sq } })
}
function Get-SitLiveRightsInstallKind {
    <# Pure (1.2.37). The install kind the updater recorded in releases/live-rights-state.json (-State, parsed): 'customer' |
       'vendor', '' when there is no record or it names none (never guessed). #>
    param($State)
    if (-not $State) { return '' }
    $p = $State.PSObject.Properties['installKind']; $v = if ($p) { "$($p.Value)" } else { '' }
    if ($v -cin 'customer', 'vendor') { $v } else { '' }
}

function Get-SitMailRestriction {
    <# Pure. The heartbeat's Mail.restriction (verified | not-verified | failed) from the watcher's own check (-Watcher) and the
       mail-send runner's (-MailSend, Get-SitMailSendScopeView's State): failed when EITHER sending identity may send as
       any mailbox - otherwise the watcher's, as before (a mail-send runner that is not there, or not checked yet, never
       turns a verified install into not-verified). #>
    param([AllowEmptyString()][string]$Watcher = '', [AllowEmptyString()][string]$MailSend = '')
    if ($Watcher -eq 'failed' -or $MailSend -eq 'failed') { return 'failed' }
    if ($Watcher -eq 'verified') { return 'verified' }
    'not-verified'
}
