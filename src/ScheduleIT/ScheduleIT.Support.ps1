# ScheduleIT.Support.ps1 -- the Invardia Support app's access to a customer install (framework SECAUDIT-1a 4b/4c,
# SUPPORT-ACCESS-1; SIT-CUSTOMER-INSTALL-1 part D, 1.2.18). Dot-sourced by ScheduleIT.psm1.
#
#   * The customer's level (none / read / troubleshoot / setup) comes from Invardia: the updater reads it with its own
#     install key (GET /api/support/consent) and applies it through the signed sitsupport.usp_SupportConsent - the one writer.
#   * The support grant job (caj-sit-support) takes ONE request from its queue sit-support and opens or closes the
#     Support app's just-in-time admin through the signed sitsupport.usp_SupportOpen / sitsupport.usp_SupportClose. The request
#     carries no principal and no level: both come from the database.
#   * Every run of the job, and every updater run, closes what is past its time first (the sweep).

$script:SitSupportLevels = @('none', 'read', 'troubleshoot', 'setup')
$script:SitSupportRequestKeys = @('v', 'action', 'reason', 'ticket', 'openedBy', 'sentUtc', 'hours')
$script:SitSupportMaxAgeMinutes = 15

function ConvertFrom-SitSupportRequest {
    <# Pure. The ONE request shape caj-sit-support accepts, from a queue message (JSON, or JSON in base64 as the
       Storage queue tools send it):
         { "v": 1, "action": "open" | "close", "reason": "<3-200 characters>", "openedBy": "<who, 3-200>",
           "sentUtc": "<ISO-8601 UTC>", "ticket": "<optional, letters / digits / -, up to 40>", "hours": <open only, 1-8> }
       Anything else is refused with the reason: another key, another action, a level or a principal, a message older
       than 15 minutes (or from the future), a message over 4 KB. #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [datetime]$NowUtc = [datetime]::UtcNow)
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'refused: an empty support request' }
    if ($Text.Length -gt 4096) { throw 'refused: a support request over 4 KB' }
    $json = $Text.Trim()
    if (-not $json.StartsWith('{')) {
        try { $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($json)).Trim() } catch { throw 'refused: the support request is not JSON' }
    }
    $o = try { $json | ConvertFrom-Json -AsHashtable -Depth 3 } catch { $null }
    if ($o -isnot [System.Collections.IDictionary]) { throw 'refused: the support request is not one JSON object' }
    $extra = @($o.Keys | Where-Object { "$_" -cnotin $script:SitSupportRequestKeys })
    if ($extra.Count) { throw "refused: the support request carries '$($extra -join "', '")' - only $($script:SitSupportRequestKeys -join ', ')" }
    if ($o['v'] -isnot [long] -and $o['v'] -isnot [int] -or [int]$o['v'] -ne 1) { throw 'refused: the support request is not version 1' }
    $action = "$($o['action'])"
    if ($action -cnotin 'open', 'close') { throw "refused: the action '$action' - only open or close" }
    $field = { param($k, $min, $max) $v = $o[$k]; if ($v -isnot [string] -or $v.Trim().Length -lt $min -or $v.Length -gt $max -or $v -match '[\x00-\x1f\x7f]') { throw "refused: '$k' must be text of $min-$max characters" }; $v.Trim() }
    $reason = & $field 'reason' 3 200
    $by = & $field 'openedBy' 3 200
    $ticket = $null
    if ($o.Contains('ticket') -and $null -ne $o['ticket']) {
        if ($o['ticket'] -isnot [string] -or $o['ticket'] -cnotmatch '^[A-Za-z0-9-]{1,40}$') { throw "refused: 'ticket' must be letters, digits and - (up to 40)" }
        $ticket = $o['ticket']
    }
    $hours = 8
    if ($o.Contains('hours')) {
        if ($action -ne 'open') { throw "refused: 'hours' belongs to an open only" }
        if (($o['hours'] -isnot [long] -and $o['hours'] -isnot [int]) -or [int]$o['hours'] -lt 1 -or [int]$o['hours'] -gt 8) { throw "refused: 'hours' must be a whole number 1-8" }
        $hours = [int]$o['hours']
    }
    $sent = [datetime]::MinValue
    $st = $o['sentUtc']
    # ConvertFrom-Json reads an ISO time as a date: only one that says UTC (Z) counts
    if ($st -is [datetime]) { if ($st.Kind -ne [DateTimeKind]::Utc) { throw "refused: 'sentUtc' must be an ISO-8601 UTC time" }; $sent = $st }
    elseif ($st -isnot [string] -or $st -notmatch 'Z$' -or -not [datetime]::TryParse($st, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$sent)) { throw "refused: 'sentUtc' must be an ISO-8601 UTC time" }
    $age = ($NowUtc - $sent).TotalMinutes
    if ($age -gt $script:SitSupportMaxAgeMinutes) { throw "refused: the support request is $([int]$age) minutes old (at most $script:SitSupportMaxAgeMinutes)" }
    if ($age -lt -5) { throw 'refused: the support request is from the future' }
    [pscustomobject]@{ Action = $action; Reason = $reason; OpenedBy = $by; Ticket = $ticket; Hours = $hours; SentUtc = $sent }
}

function Get-SitSupportVerdict {
    <# Pure. The customer's level decides BEFORE anything is done (SUPPORT-ACCESS-1, Invardia 2026-12-04): none (or no
       level, or an unknown one) refuses every request; read refuses an open (read never holds admin); troubleshoot and
       setup allow both. Returns the refusal text, or $null = allowed. -Action $null = not known yet (none decides alone). #>
    param([AllowEmptyString()][AllowNull()][string]$Level, [AllowEmptyString()][AllowNull()][string]$Action)
    if ("$Level" -cnotin $script:SitSupportLevels -or $Level -eq 'none') { return "refused: the customer's support level is none - no support request is carried out" }
    if ($Action -eq 'open' -and $Level -eq 'read') { return "refused: the customer's support level is read - no admin session" }
    $null
}

# ---- SUPPORT-CHANGE-SIGNED-1 v1 (framework, owner decision 500b88c4, 2026-12-10: "A) Invardia-signed requests") -------------
# An APPLICATION change request from the Invardia Support app runs only on Invardia's signature that this engine verifies
# itself (SECURITY-BASELINE-1 v3 point 2). Invardia's signer and the pinned support-change key are not published yet, so every
# such request is REFUSED with this fixed reason code, audited, and nothing changes. A request that only REMOVES access (a
# support-session close) runs unsigned and audited. The one reason code, also the text the refusal audit row carries:
$script:SitSupportUnsigned = "unsignedChange: an application change request needs Invardia's signature (SUPPORT-CHANGE-SIGNED-1); the signer is not live"
function Get-SitSupportUnsignedReason { $script:SitSupportUnsigned }

function Test-SitSupportChangeSigned {
    <# Pure. THE ONE place an application change request's signature is judged (SUPPORT-CHANGE-SIGNED-1 v1). Returns the
       refusal text, or $null = verified. Today it ALWAYS returns the refusal: the signer is not live and no support-change key
       is pinned, so there is nothing a request could be verified against (fail closed). When the shared helper ships the
       key's PEM file, the verifier slots in HERE - before the open's SQL call - in the rule's point 5 order: the signature +
       a pinned kid, the schema, this product / environment / install, expiry against the queue's insertionTime
       (-Message.InsertionTime, never a time inside the message), action support-session + target { op open, hours } equal
       to -Request, bodySha256 over the decoded requestB64, the ticket, the level troubleshoot or above; the nonce is then
       recorded once in the same transaction as usp_SupportOpen. -Request: the checked request; -Message: the queue message. #>
    param($Request, $Message)
    $null = $Request, $Message   # read by the verifier once the key is pinned
    $script:SitSupportUnsigned
}

function Invoke-SitSupportMessage {
    <# The decision of caj-sit-support (cloud/jobs/sit/Invoke-SitSupport.ps1) for ONE message it has taken and deleted, in this
       order, each refusal audited with its reason and NO SQL call made:
         1. the customer's level FIRST (Invardia 2026-12-04): none (or unknown) refuses every request, whatever it says;
         2. the one request shape (ConvertFrom-SitSupportRequest);
         3. the level for the action (Get-SitSupportVerdict): read refuses an open;
         4. an OPEN is an application change request: Invardia's signature (Test-SitSupportChangeSigned, SUPPORT-CHANGE-SIGNED-1
            v1) - refused with the fixed reason code 'unsignedChange' until the signer is live. A CLOSE only removes access:
            it runs unsigned (framework point 1);
         5. the signed procedure (Get-SitSupportCall; an open without a ticket is refused there), then the ok audit row.
       -Sql { param($Query, $Parameters) -> rows } runs ONE call; -Audit { param($Action, $Reason, $OpenedBy, $Ticket, $Outcome,
       $Why) } writes the AUDIT-1 row. -> { Ok; Action ('' when the shape was refused); Why; Request; Rows } #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [AllowEmptyString()][AllowNull()][string]$Level,
        [Parameter(Mandatory)][scriptblock]$Sql, [Parameter(Mandatory)][scriptblock]$Audit, $Message, [datetime]$NowUtc = [datetime]::UtcNow)
    $out = { param($Ok, $Action, $Why, $Req, $Rows) [pscustomobject]@{ Ok = [bool]$Ok; Action = "$Action"; Why = "$Why"; Request = $Req; Rows = @($Rows) } }
    $no = Get-SitSupportVerdict -Level $Level -Action $null
    if ($no) { $null = & $Audit 'support.refused' '' '' '' 'refused' $no; return (& $out $false '' $no $null @()) }
    try { $req = ConvertFrom-SitSupportRequest -Text $Text -NowUtc $NowUtc }
    catch {
        $why = ($_.Exception.Message -split "`n")[0]
        $null = & $Audit 'support.refused' '' '' '' 'refused' $why
        return (& $out $false '' $why $null @())
    }
    $act = "support.request.$($req.Action)"
    $no = Get-SitSupportVerdict -Level $Level -Action $req.Action
    if (-not $no -and $req.Action -eq 'open') { $no = Test-SitSupportChangeSigned -Request $req -Message $Message }
    if ($no) { $null = & $Audit $act $req.Reason $req.OpenedBy $req.Ticket 'refused' $no; return (& $out $false $req.Action $no $req @()) }
    try {
        $call = Get-SitSupportCall -Request $req
        $rows = @(& $Sql $call.Query $call.Parameters)
        $null = & $Audit $act $req.Reason $req.OpenedBy $req.Ticket 'ok' ''
        & $out $true $req.Action '' $req $rows
    } catch {
        $why = ($_.Exception.Message -split "`n")[0]
        $null = & $Audit $act $req.Reason $req.OpenedBy $req.Ticket 'refused' $why
        & $out $false $req.Action $why $req @()
    }
}

function Get-SitSupportSessionKey {
    <# Pure. The key ONE support session is known by (security review L2: at most 8 hours in total from its own start, a
       key that ran out is never opened again; Invardia 2026-12-04): the session id when there is one; else the ticket of
       the active ticket the access is open through; else $null = NO admin ("support access is open without a session or
       ticket - admin not granted"). Never a hash of who opened it or the reason. -Source invardia | queue. #>
    param([Parameter(Mandatory)][ValidateSet('invardia', 'queue')][string]$Source, [string]$Id, [string]$Ticket)
    if ("$Id" -cmatch '^[A-Za-z0-9._:-]{1,80}$') { return "${Source}:session:$Id" }
    if ("$Ticket" -cmatch '^[A-Za-z0-9-]{1,40}$') { return "${Source}:ticket:$Ticket" }
    $null
}
$script:SitSupportNoKey = 'support access is open without a session or ticket - admin not granted'

function Get-SitSupportCall {
    <# Pure. The SQL call for one checked request (or the sweep): the signed procedure and its parameters - never a
       principal or a level. -Sweep = close only what is past its time. #>
    param($Request, [switch]$Sweep)
    if ($Sweep) { return [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportClose @how = @how'; Parameters = @{ how = 'expiry' } } }
    if (-not $Request) { throw 'no request' }
    # an open needs a session or a ticket (Invardia 2026-12-04): a request without a ticket opens nothing
    if ($Request.Action -eq 'open' -and -not (Get-SitSupportSessionKey -Source queue -Ticket $Request.Ticket)) { throw "refused: $script:SitSupportNoKey" }
    switch ($Request.Action) {
        'open'  { [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportOpen @reason = @reason, @ticket = @ticket, @openedBy = @openedBy, @minutes = @minutes, @sessionKey = @sessionKey'
                    Parameters = @{ reason = $Request.Reason; ticket = $Request.Ticket; openedBy = $Request.OpenedBy; minutes = [int]$Request.Hours * 60
                        sessionKey = (Get-SitSupportSessionKey -Source queue -Ticket $Request.Ticket) } } }
        'close' { [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportClose @how = @how'; Parameters = @{ how = 'close' } } }
        default { throw "refused: the action '$($Request.Action)'" }
    }
}

function ConvertFrom-SitSupportConsent {
    <# Pure. Invardia's answer to GET /api/support/consent -> what the updater applies: Level (unknown = none), AppId
       (lower-case GUID or $null = the one on record), Session ('open' with Until / Reason / Ticket / OpenedBy, or
       'closed'). Another product's answer is refused. #>
    param([Parameter(Mandatory)]$Answer, [datetime]$NowUtc = [datetime]::UtcNow)
    if ("$($Answer.product)" -ne 'scheduleit') { throw "the support answer is for '$($Answer.product)', not scheduleit - not applied" }
    $c = $Answer.supportConsent
    $lvl = if ($c -and "$($c.level)" -cin $script:SitSupportLevels) { "$($c.level)" } else { 'none' }
    $app = if ($c -and "$($c.appId)" -match '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { "$($c.appId)".ToLowerInvariant() } else { $null }
    $s = $Answer.support
    $session = [pscustomobject]@{ State = 'closed'; Until = $null; Reason = $null; Ticket = $null; OpenedBy = $null; Minutes = 0; Key = $null; StartUtc = $null }
    # 'read' and 'none' never hold an admin session, whatever the session says (SUPPORT-ACCESS-1, 2026-12-04)
    if ($s -and "$($s.state)" -eq 'open' -and $lvl -in 'troubleshoot', 'setup') {
        $until = [datetime]::MinValue
        if ($s.maxUntil -is [datetime]) { $until = $s.maxUntil.ToUniversalTime() }
        if (($s.maxUntil -is [datetime]) -or [datetime]::TryParse("$($s.maxUntil)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$until) -and $until -gt $NowUtc) {
            # minutes, so the session ends AT maxUntil (never rounded up), at most 8 hours
            $m = [int][math]::Floor(($until - $NowUtc).TotalMinutes); if ($m -gt 480) { $m = 480 }; if ($m -lt 1) { $m = 1 }
            $reason = "$($s.reason)".Trim(); if ($reason.Length -lt 3) { $reason = 'Invardia support session' }; if ($reason.Length -gt 200) { $reason = $reason.Substring(0, 200) }
            $by = "$($s.openedBy)".Trim(); if ($by.Length -lt 3) { $by = 'Invardia support' }; if ($by.Length -gt 200) { $by = $by.Substring(0, 200) }
            $tk = if ("$($s.ticketNumber)" -cmatch '^[A-Za-z0-9-]{1,40}$') { "$($s.ticketNumber)" } else { $null }
            # the session's identity (Invardia 2026-12-04): sessionId with openedUtc as its start; else the active ticket
            # (its start = the first time this install saw it open, kept in the marker); else no admin at all
            $sid = if ($s.PSObject.Properties['sessionId'] -and "$($s.sessionId)") { "$($s.sessionId)" } else { '' }
            $start = $null
            if ($sid -and $s.PSObject.Properties['openedUtc'] -and $s.openedUtc) {
                $t0 = [datetime]::MinValue
                if ($s.openedUtc -is [datetime]) { $start = $s.openedUtc.ToUniversalTime() }
                elseif ([datetime]::TryParse("$($s.openedUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t0)) { $start = $t0 }
            }
            $key = Get-SitSupportSessionKey -Source invardia -Id $sid -Ticket $tk
            $session = if ($key) { [pscustomobject]@{ State = 'open'; Until = $until; Reason = $reason; Ticket = $tk; OpenedBy = $by; Minutes = $m; Key = $key; StartUtc = $start } }
                else { [pscustomobject]@{ State = 'refused'; Until = $until; Reason = $reason; Ticket = $null; OpenedBy = $by; Minutes = 0; Key = $null; StartUtc = $null; Refusal = $script:SitSupportNoKey } }
        }
    }
    [pscustomobject]@{ Level = $lvl; AppId = $app; Session = $session }
}

function Get-SitSupportConsent {
    # Invardia's answer for this install (its own environment + product; no-store). Never logs the key.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [string]$BaseUrl = 'https://invardia.com')
    $r = Invoke-WebRequest -Method Get -Uri "$BaseUrl/api/support/consent" -Headers @{ 'x-invardia-install-key' = $Key } -SkipHttpErrorCheck -TimeoutSec 30
    $code = [int]$r.StatusCode
    $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    if ($code -ne 200) { throw "support consent HTTP $code $($text.Substring(0, [math]::Min(200, $text.Length)))" }
    $text | ConvertFrom-Json
}

function New-SitSupportState {
    <# Pure. What the portal may show of the support access (releases/support-state.json, written by the updater after it
       applied Invardia's answer; Invardia's ruling 2026-12-04: no new right): the level, whether a support session is open
       and until when, and when it was read. Nothing secret: no ticket, reason, person or app id. #>
    param([Parameter(Mandatory)]$Consent, [datetime]$NowUtc = [datetime]::UtcNow)
    $open = "$($Consent.Session.State)" -eq 'open'
    [ordered]@{ level = "$($Consent.Level)"; sessionOpen = $open
        until = $(if ($open -and $Consent.Session.Until) { ([datetime]$Consent.Session.Until).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } else { $null })
        checkedUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}
function Get-SitLastSupportState { $script:SitLastSupportState }

# ---- SUPPORT-SETTABLE-1 (framework 2026-12-08; owner decision 371072cf "A) Approve the lists, WITHOUT items 1-3") --------
# The CLOSED list of settings the Invardia Support app may change, the twin of the VALUES row in
# sitsupport.usp_SupportSetSetting (deploy/sql/004-support.sql), which is the gate itself; a test keeps both equal.
#   alert-level-group   the alert level of ONE job group (critical / standard / everything; there is no off)
#   maintenance-window  add one one-off maintenance window (at most 14 days) or remove one
#   holiday-calendar    set or remove one named holiday calendar (holidays dk / none, extra days MM-dd)
#   number-format       the install's default number format
# "Hold alerts for one job for a while" (the owner's item 2) is NOT on it: ScheduleIT has no time-bounded hold of a job's
# alerts, and no feature is built for this list.
$script:SitSupportSettable = @('alert-level-group', 'maintenance-window', 'holiday-calendar', 'number-format')
function Get-SitSupportSettable { $script:SitSupportSettable }

function Get-SitSupportSettingCall {
    <# Pure. The ONE call by which the Support app changes a setting, for Invardia's audited SQL call inside an open support
       session: EXEC sitsupport.usp_SupportSetSetting with the setting, its value (one JSON object), the ticket, the reason and
       who. Refuses here, before any call, what the procedure would refuse on its shape: a setting not on the closed list, no
       ticket, no reason. The procedure checks everything again (the caller, the customer's level, the open session, the
       value) and audits every call, a refusal too. #>
    param([Parameter(Mandatory)][string]$Setting, [Parameter(Mandatory)][System.Collections.IDictionary]$Value,
        [AllowEmptyString()][AllowNull()][string]$Ticket, [AllowEmptyString()][AllowNull()][string]$Reason, [string]$By = '')
    if ($Setting -cnotin $script:SitSupportSettable) { throw "refused: '$Setting' is not on ScheduleIT's support-settable list ($($script:SitSupportSettable -join ', '))" }
    if ("$Ticket" -cnotmatch '^[A-Za-z0-9-]{1,40}$') { throw 'refused: a support change names its ticket (letters, digits and -, up to 40 characters)' }
    $r = "$Reason".Trim()
    if ($r.Length -lt 3 -or $r.Length -gt 200) { throw 'refused: a support change needs a reason (3-200 characters)' }
    $json = $Value | ConvertTo-Json -Depth 5 -Compress
    if ($json.Length -gt 2000) { throw 'refused: the value is over 2000 characters' }
    [pscustomobject]@{
        Query = 'EXEC sitsupport.usp_SupportSetSetting @setting = @setting, @value = @value, @ticket = @ticket, @reason = @reason, @by = @by'
        Parameters = @{ setting = $Setting; value = $json; ticket = $Ticket; reason = $r; by = $(if ("$By".Trim()) { "$By".Trim() } else { $null }) }
    }
}   # the state the last Invoke-SitSupportConsent applied ($null = none yet)

function Invoke-SitSupportConsent {
    <# The updater (SUPPORT-ACCESS-1: the ONE writer of the level): reads Invardia's answer and applies it - the level and
       the Support app through sitsupport.usp_SupportConsent, then the session: open = sitsupport.usp_SupportOpen until Invardia's
       maxUntil (at most 8 h), closed = sitsupport.usp_SupportClose. Unreachable = the last level stays. Returns a short line. #>
    param([Parameter(Mandatory)][string]$Key, [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$BaseUrl = 'https://invardia.com', [datetime]$NowUtc = [datetime]::UtcNow)
    $a = ConvertFrom-SitSupportConsent -Answer (Get-SitSupportConsent -Key $Key -BaseUrl $BaseUrl) -NowUtc $NowUtc
    # the non-secret state the portal shows (1.2.19, Invardia's ruling): the level, a session open or not, until when
    $script:SitLastSupportState = New-SitSupportState -Consent $a -NowUtc $NowUtc
    Invoke-SitSql -NonQuery -Auth $Auth -Query 'EXEC sitsupport.usp_SupportConsent @level = @level, @appId = @appId' -Parameters @{ level = $a.Level; appId = $a.AppId } | Out-Null
    if ($a.Session.State -eq 'open') {
        Invoke-SitSql -NonQuery -Auth $Auth -Query 'EXEC sitsupport.usp_SupportOpen @reason = @reason, @ticket = @ticket, @openedBy = @openedBy, @minutes = @minutes, @sessionKey = @sessionKey, @sessionStartUtc = @sessionStartUtc' `
            -Parameters @{ reason = $a.Session.Reason; ticket = $a.Session.Ticket; openedBy = $a.Session.OpenedBy; minutes = $a.Session.Minutes; sessionKey = $a.Session.Key; sessionStartUtc = $a.Session.StartUtc } | Out-Null
        return "support: level $($a.Level); a session is open until $($a.Session.Until.ToString('yyyy-MM-ddTHH:mm:ssZ'))"
    }
    if ($a.Session.State -eq 'refused') {
        # no session and no ticket: no admin - audited, and whatever is open is closed
        # the AUDIT-1 row (New-SitAuditEntity, the closed lists): the person Invardia names asked, the updater refused it
        $ae = New-SitAuditEntity -Action support.refused -Actor $(if ("$($a.Session.OpenedBy)".Trim()) { "$($a.Session.OpenedBy)" } else { 'caj-sit-updater' }) -ActorSource job `
            -Target 'support|admin' -Details 'support admin session refused' -Outcome refused -ErrorText "$($a.Session.Refusal)" -After @{ appliedBy = 'caj-sit-updater'; level = "$($a.Level)" } -NowUtc $NowUtc
        $ae.AtUtc = $NowUtc.ToString('o')
        Invoke-SitSql -NonQuery -Auth $Auth -Query 'INSERT sit.audit (PartitionKey, RowKey, Doc) VALUES (@pk, @rk, @doc)' `
            -Parameters @{ pk = $ae.PartitionKey; rk = $ae.RowKey; doc = ($ae | ConvertTo-Json -Compress -Depth 4) } | Out-Null
        Invoke-SitSql -NonQuery -Auth $Auth -Query 'EXEC sitsupport.usp_SupportClose @how = @how' -Parameters @{ how = 'close' } | Out-Null
        return "support: level $($a.Level); $($a.Session.Refusal)"
    }
    Invoke-SitSql -NonQuery -Auth $Auth -Query 'EXEC sitsupport.usp_SupportClose @how = @how' -Parameters @{ how = 'close' } | Out-Null
    "support: level $($a.Level); no session open"
}
