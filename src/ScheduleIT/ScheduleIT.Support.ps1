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
$script:SitSupportRequestKeys = @('v', 'action', 'reason', 'ticket', 'openedBy', 'sentUtc', 'hours', 'setting', 'value')
$script:SitSupportMaxAgeMinutes = 15

function ConvertFrom-SitSupportRequest {
    <# Pure. The ONE request shape caj-sit-support accepts, from a queue message (JSON, or JSON in base64 as the
       Storage queue tools send it):
         { "v": 1, "action": "open" | "close", "reason": "<3-200 characters>", "openedBy": "<who, 3-200>",
           "sentUtc": "<ISO-8601 UTC>", "ticket": "<optional, letters / digits / -, up to 40>", "hours": <open only, 1-8> }
       1.2.48 (SUPPORT-CHANGE-SIGNED-1, Invardia 2026-12-11 option B): action "setting" - a support setting change, carried
       out ONLY in the signed queue form: { ..., "action": "setting", "setting": "<one of Get-SitSupportSettable>",
       "value": "<the EXACT JSON object text the Support app then passes to sitsupport.usp_SupportSetSetting @value>",
       "ticket": required }. No hours.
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
    if ($action -cnotin 'open', 'close', 'setting') { throw "refused: the action '$action' - only open or close (or a signed setting)" }
    $setting = $null; $value = $null
    if ($action -eq 'setting') {
        if ($o['setting'] -isnot [string] -or $o['setting'] -cnotin $script:SitSupportSettable) { throw "refused: 'setting' must be one of $($script:SitSupportSettable -join ', ')" }
        $setting = $o['setting']
        $vv = $o['value']
        if ($vv -isnot [string] -or $vv.Length -lt 2 -or $vv.Length -gt 2000 -or -not $vv.StartsWith('{')) { throw "refused: 'value' must be the setting's value as JSON object text (at most 2000 characters)" }
        $vo = try { $vv | ConvertFrom-Json -AsHashtable -Depth 5 } catch { $null }
        if ($vo -isnot [System.Collections.IDictionary]) { throw "refused: 'value' is not one JSON object" }
        $value = $vv
        if (-not $o.Contains('ticket') -or $null -eq $o['ticket']) { throw "refused: a setting change names its 'ticket'" }
    } elseif ($o.Contains('setting') -or $o.Contains('value')) { throw "refused: 'setting' and 'value' belong to a setting change only" }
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
    [pscustomobject]@{ Action = $action; Reason = $reason; OpenedBy = $by; Ticket = $ticket; Hours = $hours; SentUtc = $sent; Setting = $setting; Value = $value }
}

function Get-SitSupportVerdict {
    <# Pure. The customer's level decides BEFORE anything is done (SUPPORT-ACCESS-1, Invardia 2026-12-04): none (or no
       level, or an unknown one) refuses every request; read refuses an open (read never holds admin); troubleshoot and
       setup allow both. Returns the refusal text, or $null = allowed. -Action $null = not known yet (none decides alone). #>
    param([AllowEmptyString()][AllowNull()][string]$Level, [AllowEmptyString()][AllowNull()][string]$Action)
    if ("$Level" -cnotin $script:SitSupportLevels -or $Level -eq 'none') { return "refused: the customer's support level is none - no support request is carried out" }
    if ($Action -eq 'open' -and $Level -eq 'read') { return "refused: the customer's support level is read - no admin session" }
    if ($Action -eq 'setting' -and $Level -eq 'read') { return "refused: the customer's support level is read - support changes need troubleshoot or setup" }
    $null
}

# ---- SUPPORT-CHANGE-SIGNED-1 v1 (framework, owner decision 500b88c4, 2026-12-10: "A) Invardia-signed requests") -------------
# An APPLICATION change request from the Invardia Support app runs only on Invardia's signature that this engine verifies
# itself (SECURITY-BASELINE-1 v3 point 2). Since 1.2.48 the support-change key is pinned (the shared helper support-query 1.0.3,
# vendored byte for byte with its key file support-signing-keys.json), so a support-session OPEN on the queue sit-support is
# carried out only in the rule's queue form { requestB64, signed: { envelopeB64, signature, keyId } } and only when it passes
# every check of point 5 (Test-SitSupportChangeSigned) and its nonce + requestId are recorded ONCE in SQL in the same
# transaction as the open (sitsupport.usp_SupportOpen, a second use = 'replay'). An open without a signature is refused with
# this fixed reason code, audited, and nothing changes. A request that only REMOVES access (a support-session close) runs
# unsigned and audited. The one reason code, also the text the refusal audit row carries:
$script:SitSupportUnsigned = "unsignedChange: an application change request needs Invardia's signature (SUPPORT-CHANGE-SIGNED-1)"
function Get-SitSupportUnsignedReason { $script:SitSupportUnsigned }

# the shared helper (Invardia's framework/templates/support-query, 1.0.3, byte for byte; NEVER edited here): its pinned
# support-change key(s) read from support-signing-keys.json next to it (SHA-256 pinned inside the helper) and its
# Test-SupportChangeSignature (the signature + keyId step). Loaded into this module's scope only (nothing of it is exported). Not
# there = no function = every signed open refused 'keyId' (fails closed).
$script:SitSupportQueryHelperFile = Join-Path $PSScriptRoot '../ScheduleIT.Common/vendor/support-query/SupportQuery.ps1'
if (Test-Path -LiteralPath $script:SitSupportQueryHelperFile -PathType Leaf) { . $script:SitSupportQueryHelperFile }

$script:SitSupportChange = [ordered]@{
    Schema       = 'invardia.support-change/1'
    Product      = 'sit'              # the framework product code - the same value the support-query install record carries
    Fields       = @('schema', 'requestId', 'product', 'environmentId', 'installId', 'action', 'target', 'bodySha256', 'reason', 'ticket', 'requestedBy', 'issuedAt', 'expiresAt', 'nonce')
    ValidityMax  = 900                # expiresAt <= issuedAt + 15 minutes
    SkewSec      = 120                # issuedAt may be at most 2 minutes after the queue's receipt time
    StaleHours   = 24                 # the engine never acts on a message more than 24 h past its expiresAt (its nonce may be purged)
    MaxMessage   = 16384              # the queue form: the request (<= 4 KB) + the signed envelope
}
function Get-SitSupportChangeConstant { $script:SitSupportChange }

function ConvertFrom-SitSupportQueueText {
    <# Pure. ONE message of the queue sit-support -> { Signed ($null, or @{ envelopeB64; signature; keyId }); RequestText (the
       request JSON for ConvertFrom-SitSupportRequest); RequestBytes (the EXACT decoded requestB64 bytes, $null when unsigned) }.
       Two forms (as JSON, or base64 of it as queue tools send it):
         * the plain request { "v": 1, ... } - an UNSIGNED request (a close runs on it; an open is refused unsignedChange);
         * the SUPPORT-CHANGE-SIGNED-1 point 4 queue form { "requestB64": "<base64 of the request JSON>", "signed":
           { "envelopeB64", "signature", "keyId" } } - exactly these keys, each a string; bodySha256 covers requestB64's
           decoded bytes as they are (never re-serialised).
       Anything else is refused ('refused: ...'), before any check of the request itself. #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    $K = $script:SitSupportChange
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'refused: an empty support request' }
    if ($Text.Length -gt $K.MaxMessage) { throw "refused: a support message over $([int]($K.MaxMessage / 1024)) KB" }
    $json = $Text.Trim()
    if (-not $json.StartsWith('{')) {
        try { $json = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($json)).Trim() } catch { throw 'refused: the support request is not JSON' }
    }
    $o = try { $json | ConvertFrom-Json -AsHashtable -Depth 4 } catch { $null }
    if ($o -isnot [System.Collections.IDictionary] -or -not $o.Contains('requestB64')) {
        return [pscustomobject]@{ Signed = $null; RequestText = $Text; RequestBytes = $null }   # the plain form: ConvertFrom-SitSupportRequest judges it
    }
    $keys = @($o.Keys | ForEach-Object { "$_" } | Sort-Object)
    if (($keys -join ',') -cne 'requestB64,signed') { throw "refused: the signed support request carries '$($keys -join "', '")' - only requestB64 and signed" }
    $s = $o['signed']
    if ($s -isnot [System.Collections.IDictionary] -or (@($s.Keys | ForEach-Object { "$_" } | Sort-Object) -join ',') -cne 'envelopeB64,keyId,signature' -or
        @(@($s.Values) | Where-Object { $_ -isnot [string] }).Count) { throw 'refused: signed must be { envelopeB64, signature, keyId }, each a string' }
    if ($o['requestB64'] -isnot [string]) { throw 'refused: requestB64 is not base64' }
    $bytes = try { [Convert]::FromBase64String($o['requestB64']) } catch { $null }
    if ($null -eq $bytes -or $bytes.Length -eq 0) { throw 'refused: requestB64 is not base64' }
    if ($bytes.Length -gt 4096) { throw 'refused: a support request over 4 KB' }
    $text = try { [Text.UTF8Encoding]::new($false, $true).GetString($bytes) } catch { throw 'refused: requestB64 is not UTF-8 text' }
    [pscustomobject]@{ Signed = @{ envelopeB64 = $s['envelopeB64']; signature = $s['signature']; keyId = $s['keyId'] }; RequestText = $text; RequestBytes = [byte[]]$bytes }
}

function Test-SitSupportChangeSigned {
    <# THE ONE place an application change request on the queue sit-support is verified (SUPPORT-CHANGE-SIGNED-1 v1 points 4 + 5;
       here the receiving job IS the engine, so this one verification covers points 5 and 6). In point 5's order, stopping at
       the first failure (nothing changes), each with its fixed code:
         unsignedChange  no signed part (-Signed $null: the plain request form);
         keyId / signature   the shared helper's Test-SupportChangeSignature: the pinned support-change kid the request names
                         (one of at most two; the update key, the support-query key or an unknown kid = keyId), the RS256
                         signature over the decoded envelope bytes;
         schema          invardia.support-change/1, exactly its field set, each field's shape (uuid requestId, 32-hex nonce,
                         64-hex bodySha256, SUP- ticket, ISO UTC times, reason <= 200 plain text, requestedBy);
         install         this product ('sit'), this environment and this install (-Install: the deploy's values; one not
                         known = refused);
         expired         the receipt time is the queue's OWN insertionTime (-Message.InsertionTime), never a time inside the
                         message: none = refused; expiresAt after issuedAt and at most 15 min after it; issuedAt not more than
                         2 min after the receipt; the receipt not after expiresAt; and this job's clock not more than 24 h past
                         expiresAt (the engine's bound - the nonce ledger keeps a nonce at least that long);
         action          the envelope's action + target ARE this request: an open = support-session + exactly { op: "open",
                         hours } with the request's hours; a setting change (1.2.48, option B) = setting + exactly { name } with
                         the request's setting name;
         bodyHash        bodySha256 = SHA-256 of the EXACT decoded requestB64 bytes (-RequestBytes);
         ticket          the request's ticket equals the envelope's ticket;
         consent         the install's own recorded support level is troubleshoot or above (-Level).
       The nonce + requestId are recorded next, ONCE, in the same SQL transaction as the open (sitsupport.usp_SupportOpen
       @nonce / @requestId; a second use = 'replay'). Returns { Ok; Code; Why ('<code>: <reason>' - the audit's full reason);
       RequestId; Nonce; ExpiresUtc; RequestedBy; Ticket; KeyId }. Pure apart from the helper's read of its key file. #>
    param($Request, $Message, $Signed, [AllowNull()][byte[]]$RequestBytes, [AllowEmptyString()][AllowNull()][string]$Level, $Install,
        [datetime]$NowUtc = [datetime]::UtcNow)
    $K = $script:SitSupportChange
    $r = [pscustomobject]@{ Ok = $false; Code = ''; Why = ''; RequestId = $null; Nonce = $null; ExpiresUtc = $null; RequestedBy = $null; Ticket = $null; KeyId = $null }
    $no = { param($code, $why) $r.Code = $code; $r.Why = "${code}: $why"; $r }
    $g = { param($o, $n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    if ($null -eq $Signed) { $r.Code = 'unsignedChange'; $r.Why = $script:SitSupportUnsigned; return $r }
    # ---- 1. signature + keyId: the shared helper, the pinned support-change key ONLY
    if (-not (Get-Command Test-SupportChangeSignature -CommandType Function -ErrorAction SilentlyContinue)) { return (& $no 'keyId' 'the shared support helper is not loaded - no support-change key is pinned') }
    $sig = try { Test-SupportChangeSignature -Request $Signed } catch { $null }
    if (-not $sig) { return (& $no 'signature' 'the signed request could not be read') }
    if (-not $sig.Ok) { return (& $no "$($sig.Refused)" "$($sig.Reason)") }
    $r.KeyId = "$($sig.KeyId)"
    # ---- 2. schema: a closed field set (the helper's strict JSON reader: ordinal keys, a repeated key refused)
    $e = try { ConvertFrom-SupportQueryJsonBytes -Bytes ([byte[]]$sig.EnvelopeBytes) } catch { $null }
    if ($e -isnot [System.Collections.IDictionary]) { return (& $no 'schema' 'the envelope is not one JSON object (or repeats a key)') }
    if ("$($e['schema'])" -cne $K.Schema) { return (& $no 'schema' "schema is not '$($K.Schema)'") }
    foreach ($f in $K.Fields) { if (-not $e.ContainsKey($f)) { return (& $no 'schema' "the envelope has no '$f'") } }
    foreach ($f in $e.Keys) { if ($K.Fields -cnotcontains $f) { return (& $no 'schema' 'the envelope has a field outside its closed field set') } }
    foreach ($f in $K.Fields) { if ($f -ne 'target' -and $e[$f] -isnot [string]) { return (& $no 'schema' "'$f' is not a string") } }
    if ($e['target'] -isnot [System.Collections.IDictionary]) { return (& $no 'schema' "'target' is not an object") }
    $gid = [guid]::Empty
    if (-not [guid]::TryParseExact($e['requestId'], 'D', [ref]$gid)) { return (& $no 'schema' 'requestId is not a uuid') }
    if ($e['nonce'] -cnotmatch '^[0-9a-f]{32}\z') { return (& $no 'schema' 'nonce is not 32 lower-case hex') }
    if ($e['bodySha256'] -cnotmatch '^[0-9a-f]{64}\z') { return (& $no 'schema' 'bodySha256 is not 64 lower-case hex') }
    if ($e['action'] -cnotin 'fix', 'setting', 'support-session') { return (& $no 'schema' 'action is not fix, setting or support-session') }
    if ($e['reason'].Length -lt 1 -or $e['reason'].Length -gt 200 -or $e['reason'] -match '\p{Cc}') { return (& $no 'schema' 'reason must be 1..200 characters of plain text') }
    if ($e['ticket'] -cnotmatch '^SUP-[A-Za-z0-9][A-Za-z0-9-]{0,35}\z') { return (& $no 'schema' "ticket is not 'SUP-...' (at most 40 characters)") }
    if ($e['requestedBy'] -cne 'auto-apply' -and ($e['requestedBy'] -notmatch '^[^@\s]{1,100}@[A-Za-z0-9.-]{1,99}\.[A-Za-z]{2,}\z' -or $e['requestedBy'].Length -gt 200)) { return (& $no 'schema' "requestedBy is not a person's e-mail or 'auto-apply'") }
    $t = @{}
    foreach ($f in 'issuedAt', 'expiresAt') {
        $dto = [DateTimeOffset]::MinValue
        if ($e[$f] -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?Z\z' -or
            -not [DateTimeOffset]::TryParse($e[$f], [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) { return (& $no 'schema' "$f is not an ISO UTC time") }
        $t[$f] = $dto.UtcDateTime
    }
    $r.RequestId = $gid.ToString('D'); $r.Nonce = $e['nonce']; $r.ExpiresUtc = $t['expiresAt']; $r.RequestedBy = $e['requestedBy']; $r.Ticket = $e['ticket']
    # ---- 3. its OWN product, environment and install (the deploy's values; one not known = nothing can match)
    if ($e['product'] -cne $K.Product) { return (& $no 'install' 'the request names another product') }
    $envId = "$(& $g $Install 'environmentId')"; $instId = "$(& $g $Install 'installId')"
    if (-not $envId -or -not [string]::Equals($e['environmentId'], $envId, [StringComparison]::OrdinalIgnoreCase)) { return (& $no 'install' "the request names another environment$(if (-not $envId) { " (this install's environment id is not known - run the installer again)" })") }
    if (-not $instId -or -not [string]::Equals($e['installId'], $instId, [StringComparison]::OrdinalIgnoreCase)) { return (& $no 'install' 'the request names another install') }
    # ---- 4. expiry: against the queue's own receipt time
    $iss = $t['issuedAt']; $exp = $t['expiresAt']
    if ($exp -le $iss) { return (& $no 'expired' 'expiresAt is not after issuedAt') }
    if (($exp - $iss).TotalSeconds -gt $K.ValidityMax) { return (& $no 'expired' 'the request is valid for more than 15 minutes') }
    $rc = & $g $Message 'InsertionTime'
    if ($rc -isnot [datetime]) { return (& $no 'expired' "the queue message carries no receipt time (insertionTime) - a request is never timed by itself") }
    $rcv = $rc.ToUniversalTime()
    if (($iss - $rcv).TotalSeconds -gt $K.SkewSec) { return (& $no 'expired' 'issuedAt is in the future (more than 2 minutes after the queue received the message)') }
    if ($rcv -gt $exp) { return (& $no 'expired' 'the queue received the message after the request expired') }
    if (($NowUtc.ToUniversalTime() - $exp).TotalHours -gt $K.StaleHours) { return (& $no 'expired' 'the message is more than 24 hours past its expiry - never carried out') }
    # ---- 5. action + target = this call: an open for the request's hours, or a setting change of the request's setting
    $tg = $e['target']; $tkeys = (@($tg.Keys | ForEach-Object { "$_" } | Sort-Object) -join ',')
    switch -CaseSensitive ("$(& $g $Request 'Action')") {
        'open' {
            if ($e['action'] -cne 'support-session') { return (& $no 'action' "the request signs action '$($e['action'])', not support-session") }
            if ($tkeys -cne 'hours,op' -or $tg['op'] -cne 'open') { return (& $no 'action' 'the target is not exactly { op: open, hours }') }
            $h = $tg['hours']
            if (($h -isnot [decimal] -and $h -isnot [double] -and $h -isnot [int] -and $h -isnot [long]) -or [double]$h -ne [math]::Floor([double]$h) -or [double]$h -lt 1 -or [double]$h -gt 8) { return (& $no 'action' 'the target hours is not a whole number 1-8') }
            if ([int]$h -ne [int](& $g $Request 'Hours')) { return (& $no 'action' 'the signed target is not this request (an open for its hours)') }
        }
        'setting' {
            if ($e['action'] -cne 'setting') { return (& $no 'action' "the request signs action '$($e['action'])', not setting") }
            if ($tkeys -cne 'name' -or $tg['name'] -isnot [string]) { return (& $no 'action' 'the target is not exactly { name }') }
            if ($tg['name'] -cne "$(& $g $Request 'Setting')") { return (& $no 'action' 'the signed target is not this request (another setting)') }
        }
        default { return (& $no 'action' 'only an open or a setting change is a signed request') }
    }
    # ---- 6. bodySha256 over the exact bytes received
    if ($null -eq $RequestBytes -or $RequestBytes.Length -eq 0) { return (& $no 'bodyHash' 'no request bytes to hash') }
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]$RequestBytes)).ToLowerInvariant() -cne $e['bodySha256']) { return (& $no 'bodyHash' 'bodySha256 is not the SHA-256 of the request received') }
    # ---- 7. the ticket of the body = the envelope's
    if ("$(& $g $Request 'Ticket')" -cne $e['ticket']) { return (& $no 'ticket' "the request's ticket is not the signed ticket") }
    # ---- 8. the install's own recorded support level: troubleshoot or above
    if ("$Level" -cnotin 'troubleshoot', 'setup') { return (& $no 'consent' "the customer's support level is $(if ("$Level") { $Level } else { 'not known' }) - a signed change needs troubleshoot or above") }
    $r.Ok = $true
    $r
}

function Invoke-SitSupportMessage {
    <# The decision of caj-sit-support (cloud/jobs/sit/Invoke-SitSupport.ps1) for ONE message it has taken and deleted, in this
       order, each refusal audited with its reason and NO SQL call made:
         1. the customer's level FIRST (Invardia 2026-12-04): none (or unknown) refuses every request, whatever it says;
         2. the one request shape (ConvertFrom-SitSupportRequest);
         3. the level for the action (Get-SitSupportVerdict): read refuses an open;
         4. an OPEN is an application change request: Invardia's signature (Test-SitSupportChangeSigned, SUPPORT-CHANGE-SIGNED-1
            v1, the queue form of ConvertFrom-SitSupportQueueText) in point 5's order - an unsigned open is refused
            'unsignedChange', every failed check with its own code. A CLOSE only removes access: it runs unsigned (point 1);
         5. the signed procedure (Get-SitSupportCall; an open without a ticket is refused there; a signed open carries its
            nonce + requestId, recorded ONCE in the open's own transaction - a second use is refused 'replay'), then the ok
            audit row.
       -Sql { param($Query, $Parameters) -> rows } runs ONE call; -Audit { param($Action, $Reason, $OpenedBy, $Ticket, $Outcome,
       $Why, $Signed) } writes the AUDIT-1 row ($Signed: { RequestId; RequestedBy; KeyId } of a verified request, else $null);
       -Install: { environmentId; installId } - this install's own values (the deploy's), for the signed request's binding;
       -Message: the queue message (its InsertionTime is the receipt time). -> { Ok; Action ('' when the shape was refused);
       Why; Code (the refusal's fixed code, '' when none); Request; Rows; Signed } #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [AllowEmptyString()][AllowNull()][string]$Level,
        [Parameter(Mandatory)][scriptblock]$Sql, [Parameter(Mandatory)][scriptblock]$Audit, $Message, $Install, [datetime]$NowUtc = [datetime]::UtcNow)
    $out = { param($Ok, $Action, $Why, $Req, $Rows, $Code = '', $Sig = $null) [pscustomobject]@{ Ok = [bool]$Ok; Action = "$Action"; Why = "$Why"; Code = "$Code"; Request = $Req; Rows = @($Rows); Signed = $Sig } }
    $no = Get-SitSupportVerdict -Level $Level -Action $null
    if ($no) { $null = & $Audit 'support.refused' '' '' '' 'refused' $no $null; return (& $out $false '' $no $null @() 'consent') }
    try {
        $form = ConvertFrom-SitSupportQueueText -Text $Text
        $req = ConvertFrom-SitSupportRequest -Text $form.RequestText -NowUtc $NowUtc
    } catch {
        $why = ($_.Exception.Message -split "`n")[0]
        $null = & $Audit 'support.refused' '' '' '' 'refused' $why $null
        return (& $out $false '' $why $null @() 'shape')
    }
    $act = if ($req.Action -eq 'setting') { 'support.setting' } else { "support.request.$($req.Action)" }   # a setting change: the existing support.setting action
    $no = Get-SitSupportVerdict -Level $Level -Action $req.Action
    $code = if ($no) { 'consent' } else { '' }
    $sig = $null
    if (-not $no -and $req.Action -in 'open', 'setting') {
        $v = Test-SitSupportChangeSigned -Request $req -Message $Message -Signed $form.Signed -RequestBytes $form.RequestBytes -Level $Level -Install $Install -NowUtc $NowUtc
        if ($v.Ok) { $sig = [pscustomobject]@{ RequestId = $v.RequestId; Nonce = $v.Nonce; ExpiresUtc = $v.ExpiresUtc; RequestedBy = $v.RequestedBy; KeyId = $v.KeyId } }
        else { $no = $v.Why; $code = $v.Code }
    }
    $audSig = if ($sig) { [pscustomobject]@{ RequestId = $sig.RequestId; RequestedBy = $sig.RequestedBy; KeyId = $sig.KeyId } } else { $null }
    if ($no) { $null = & $Audit $act $req.Reason $req.OpenedBy $req.Ticket 'refused' $no $audSig; return (& $out $false $req.Action $no $req @() $code) }
    try {
        $call = Get-SitSupportCall -Request $req -Signed $sig
        $rows = @(& $Sql $call.Query $call.Parameters)
        $null = & $Audit $act $req.Reason $req.OpenedBy $req.Ticket 'ok' '' $audSig
        & $out $true $req.Action '' $req $rows '' $audSig
    } catch {
        $why = ($_.Exception.Message -split "`n")[0]
        # the open's / the setting approval's own transaction refuses a nonce / requestId seen before: 'replay' (THROW 50107)
        $c = if ($why -match '\breplay:') { 'replay' } else { 'failed' }
        $null = & $Audit $act $req.Reason $req.OpenedBy $req.Ticket 'refused' $why $audSig
        & $out $false $req.Action $why $req @() $c $audSig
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
       principal or a level. -Sweep = close only what is past its time. -Signed (SUPPORT-CHANGE-SIGNED-1, a VERIFIED open:
       { RequestId; Nonce; ExpiresUtc; RequestedBy }): its nonce + requestId go to the procedure, which records them ONCE in
       the open's own transaction. #>
    param($Request, $Signed, [switch]$Sweep)
    if ($Sweep) { return [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportClose @how = @how'; Parameters = @{ how = 'expiry' } } }
    if (-not $Request) { throw 'no request' }
    # an open needs a session or a ticket (Invardia 2026-12-04): a request without a ticket opens nothing
    if ($Request.Action -eq 'open' -and -not (Get-SitSupportSessionKey -Source queue -Ticket $Request.Ticket)) { throw "refused: $script:SitSupportNoKey" }
    switch ($Request.Action) {
        'open'  { $c = [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportOpen @reason = @reason, @ticket = @ticket, @openedBy = @openedBy, @minutes = @minutes, @sessionKey = @sessionKey'
                    Parameters = @{ reason = $Request.Reason; ticket = $Request.Ticket; openedBy = $Request.OpenedBy; minutes = [int]$Request.Hours * 60
                        sessionKey = (Get-SitSupportSessionKey -Source queue -Ticket $Request.Ticket) } }
                  if ($Signed) {
                      $c.Query += ', @requestId = @requestId, @nonce = @nonce, @expiresUtc = @expiresUtc, @requestedBy = @requestedBy'
                      $c.Parameters.requestId = "$($Signed.RequestId)"; $c.Parameters.nonce = "$($Signed.Nonce)"
                      $c.Parameters.expiresUtc = ([datetime]$Signed.ExpiresUtc).ToUniversalTime(); $c.Parameters.requestedBy = "$($Signed.RequestedBy)"
                  }
                  $c }
        'close' { [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportClose @how = @how'; Parameters = @{ how = 'close' } } }
        # a VERIFIED setting change (SUPPORT-CHANGE-SIGNED-1, Invardia 2026-12-11 option B): the job records ONE approval -
        # the setting, the SHA-256 of the exact value text, requestId, nonce - in the same transaction as the nonce ledger;
        # sitsupport.usp_SupportSetSetting consumes it ONCE (exactly that setting + value hash + requestId, < 15 min old)
        'setting' {
            if (-not $Signed) { throw "refused: $script:SitSupportUnsigned" }
            [pscustomobject]@{ Query = 'EXEC sitsupport.usp_SupportApproveSetting @setting = @setting, @valueSha256 = @valueSha256, @requestId = @requestId, @nonce = @nonce, @expiresUtc = @expiresUtc, @requestedBy = @requestedBy, @ticket = @ticket'
                Parameters = @{ setting = "$($Request.Setting)"; valueSha256 = (Get-SitSupportValueHash -Value "$($Request.Value)"); requestId = "$($Signed.RequestId)"; nonce = "$($Signed.Nonce)"
                    expiresUtc = ([datetime]$Signed.ExpiresUtc).ToUniversalTime(); requestedBy = "$($Signed.RequestedBy)"; ticket = "$($Request.Ticket)" } }
        }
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
            # (its start = the first time this install saw it open, kept in the marker); else no admin at all.
            # 1.2.50 (found by a live proof at a customer installation): both are on the supportConsent answer ($c), as the
            # framework's 2026-12-04 change says - never on the support state object ($s), which carries no sessionId; reading
            # $s refused every session that had no ticket
            $sid = if ($c -and $c.PSObject.Properties['sessionId'] -and "$($c.sessionId)") { "$($c.sessionId)" } else { '' }
            $start = $null
            if ($sid -and $c.PSObject.Properties['openedUtc'] -and $c.openedUtc) {
                $t0 = [datetime]::MinValue
                if ($c.openedUtc -is [datetime]) { $start = $c.openedUtc.ToUniversalTime() }
                elseif ([datetime]::TryParse("$($c.openedUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t0)) { $start = $t0 }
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

function ConvertTo-SitHeartbeatSupportSessions {
    <# Pure. The heartbeat's state field SupportSessions (framework SUPPORT-ACCESS-1 point 3, 2026-12-04 + sessionId 2026-12-11;
       Invardia ruling 2026-12-11) from the rows of sitsupport.usp_SupportSessions (the watcher's ONE read): newest first, at
       most 20, each { openedUtc, untilUtc, closedUtc (null = still open or ended by itself), level ('troubleshoot' | 'setup'),
       ticket?, sessionId? } - ISO UTC times; ticket and sessionId left out when unknown; sessionId ONLY a lower-case guid
       (anything else is left out, never sent raw). A row without its times or with another level is left out. No reason,
       no person. #>
    param([AllowNull()][AllowEmptyCollection()][object[]]$Rows = @())
    $v = { param($r, $n) $x = if ($null -eq $r) { $null } elseif ($r -is [System.Collections.IDictionary]) { $r[$n] } elseif ($r.PSObject.Properties[$n]) { $r.$n } else { $null }; if ($x -is [DBNull]) { $null } else { $x } }
    $iso = { param($d)
        if ($null -eq $d) { return $null }
        $t = [datetime]::MinValue
        if ($d -is [datetime]) { $t = [datetime]::SpecifyKind($d, [DateTimeKind]::Utc) }
        elseif (-not [datetime]::TryParse("$d", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) { return $null }
        $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    $out = foreach ($r in @($Rows | Where-Object { $_ })) {
        $o = & $iso (& $v $r 'openedUtc'); $u = & $iso (& $v $r 'untilUtc'); $lv = "$(& $v $r 'level')"
        if (-not $o -or -not $u -or $lv -cnotin 'troubleshoot', 'setup') { continue }
        $i = [ordered]@{ openedUtc = $o; untilUtc = $u; closedUtc = (& $iso (& $v $r 'closedUtc')); level = $lv }
        $tk = "$(& $v $r 'ticket')"; if ($tk -cmatch '^[A-Za-z0-9-]{1,40}$') { $i.ticket = $tk }
        $sid = "$(& $v $r 'sessionId')"; if ($sid -cmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { $i.sessionId = $sid }
        $i
    }
    , @(@($out | Sort-Object { $_.openedUtc } -Descending) | Select-Object -First 20)
}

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

function Get-SitSupportValueHash {
    <# Pure. THE hash that ties a verified setting request to the procedure's call: SHA-256 (64 lower-case hex) of the value
       text's UTF-16LE bytes - exactly what SQL Server's HASHBYTES('SHA2_256', @value) gives for the nvarchar @value that
       sitsupport.usp_SupportSetSetting receives (a test proves both on the runner's SQL Server). #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::Unicode.GetBytes($Value))).ToLowerInvariant()
}

function Get-SitSupportSettingCall {
    <# Pure. The ONE call by which the Support app changes a setting, for Invardia's audited SQL call inside an open support
       session: EXEC sitsupport.usp_SupportSetSetting with the setting, its value (one JSON object), the ticket, the reason and
       who. Refuses here, before any call, what the procedure would refuse on its shape: a setting not on the closed list, no
       ticket, no reason. The procedure checks everything again (the caller, the customer's level, the open session, the
       value) and audits every call, a refusal too. #>
    param([Parameter(Mandatory)][string]$Setting, [Parameter(Mandatory)][System.Collections.IDictionary]$Value,
        [AllowEmptyString()][AllowNull()][string]$Ticket, [AllowEmptyString()][AllowNull()][string]$Reason, [string]$By = '', [string]$RequestId = '')
    if ($Setting -cnotin $script:SitSupportSettable) { throw "refused: '$Setting' is not on ScheduleIT's support-settable list ($($script:SitSupportSettable -join ', '))" }
    if ("$Ticket" -cnotmatch '^[A-Za-z0-9-]{1,40}$') { throw 'refused: a support change names its ticket (letters, digits and -, up to 40 characters)' }
    $r = "$Reason".Trim()
    if ($r.Length -lt 3 -or $r.Length -gt 200) { throw 'refused: a support change needs a reason (3-200 characters)' }
    $json = $Value | ConvertTo-Json -Depth 5 -Compress
    if ($json.Length -gt 2000) { throw 'refused: the value is over 2000 characters' }
    [pscustomobject]@{
        # 1.2.48: @requestId names the SIGNED, verified request (caj-sit-support's approval) this call consumes; the value text
        # must be the request's 'value' byte for byte (its hash is compared)
        Query = 'EXEC sitsupport.usp_SupportSetSetting @setting = @setting, @value = @value, @ticket = @ticket, @reason = @reason, @by = @by, @requestId = @requestId'
        Parameters = @{ setting = $Setting; value = $json; ticket = $Ticket; reason = $r; by = $(if ("$By".Trim()) { "$By".Trim() } else { $null }); requestId = $(if ($RequestId) { $RequestId } else { $null }) }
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

# ---- PRIVATE-SUPPORT-READ-1 point 13 (v3, Invardia 2026-12-11; PSR-2, lane l48k): the support-query identity's oid registered ----
# Invardia accepts a support-query result only with an app-only managed-identity token whose oid is the one the install
# registered: PUT /api/support/sit/query-identity with the install key + install id (the headers of the ring call,
# Get-SitInvardiaInstallHeaders), body { objectId } -> 200 { registered, replaced }. One oid per environment + product +
# install; only the same install replaces it. SETUP registers it (deploy\Deploy-ScheduleITBase.ps1, right after the identity
# is read back) and the UPDATER on every run where it is due (Invoke-SitSupportQueryRegistration: the oid changed - a re-made
# identity, IDENTITY-MOVE-1 - the install id changed, or 24 h since the last 200). The updater reads the oid with the Reader
# on its own resource group it already holds (owner decision ebf4ff4a) - no new right. Only while the read path is on
# (caj-sit-support-query AND id-sit-support-read exist). A non-2xx = one plain line, retried next run, never a failed run;
# 503 / 429 per UPDATE-RETRY-AFTER-1 (Invoke-SitInvardiaCall).
$script:SitSupportQueryIdentityName = 'id-sit-support-read'
$script:SitSupportQueryJobName = 'caj-sit-support-query'
$script:SitSupportQueryIdentityBlob = 'support-query-identity.json'
$script:SitSupportQueryRegisterHours = 24
$script:SitGuidRx = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

function Register-SitSupportQueryIdentity {
    <# ONE registration call (PRIVATE-SUPPORT-READ-1 point 13). -> [pscustomobject]@{ Ok; Registered; Replaced; Status (HTTP,
       0 = not reached); Busy (Invardia stayed busy: 503 / 429 given up, or busy earlier in this run - not asked); Why (plain,
       never the key) }. Never throws on an answer. -Http { param($Method, $Uri, $Headers, $Body) } = the test seam. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$InstallId, [Parameter(Mandatory)][string]$ObjectId,
          [string]$BaseUrl = 'https://invardia.com', [scriptblock]$Http)
    $no = { param($why, $st = 0, [bool]$busy = $false) [pscustomobject]@{ Ok = $false; Registered = $false; Replaced = $false; Status = $st; Busy = $busy; Why = (Hide-SitInstallKey $why) } }
    if (-not $Key.Trim() -or $Key.Trim() -eq 'not-issued') { return (& $no 'no install key yet') }
    if ($InstallId -notmatch $script:SitGuidRx) { return (& $no 'no install id (SIT_INSTALL_ID)') }
    if ($ObjectId -notmatch $script:SitGuidRx) { return (& $no 'the identity has no object id') }
    if ($BaseUrl -cnotmatch '^https://[A-Za-z0-9.-]+(:\d{1,5})?/?\z') { return (& $no 'the Invardia address is not https') }
    if (-not $Http) { $Http = { param($Method, $Uri, $Headers, $Body) Invoke-SitInvardiaJson -Method $Method -Uri $Uri -Headers $Headers -Body $Body } }
    $h = Get-SitInvardiaInstallHeaders -Key $Key -InstallId $InstallId
    $uri = "$($BaseUrl.TrimEnd('/'))/api/support/sit/query-identity"
    $body = @{ objectId = $ObjectId.ToLowerInvariant() } | ConvertTo-Json -Compress
    $ia = Invoke-SitInvardiaCall -What 'the support-query identity registration' -Call { & $Http 'PUT' $uri $h $body }
    if ($ia.Busy) { return (& $no "Invardia is busy ($($ia.Why))" $(if ($ia.Response) { [int]$ia.Response.StatusCode } else { 0 }) $true) }
    $r = $ia.Response; $code = if ($r) { [int]$r.StatusCode } else { 0 }
    $j = try { if ("$($r.Content)".Trim()) { "$($r.Content)" | ConvertFrom-Json } } catch { $null }
    if ($code -ge 200 -and $code -lt 300) {
        $reg = [bool]($j -and $j.PSObject.Properties['registered'] -and $j.registered -eq $true)
        $rep = [bool]($j -and $j.PSObject.Properties['replaced'] -and $j.replaced -eq $true)
        if (-not $reg) { return (& $no "Invardia answered HTTP $code without registered: true" $code) }
        return [pscustomobject]@{ Ok = $true; Registered = $true; Replaced = $rep; Status = $code; Busy = $false; Why = "registered$(if ($rep) { ' (replaced the earlier object id)' })" }
    }
    $err = if ($j -and $j.PSObject.Properties['error']) { " $("$($j.error)" -replace '[^A-Za-z0-9 _.-]', '' | ForEach-Object { $_.Substring(0, [math]::Min(60, $_.Length)) })" } else { '' }
    & $no $(if ($code -eq 0) { 'Invardia could not be reached' } else { "Invardia answered HTTP $code$err" }) $code
}

function Get-SitSupportQueryIdentityState {
    <# The read path's state as the updater sees it with its Reader on its OWN resource group (GET only, no new right):
       -> [pscustomobject]@{ On; ObjectId; Why }. On only when caj-sit-support-query AND id-sit-support-read exist (the
       setting supportQuery is on: the job is deleted at off); ObjectId = the identity's principalId (its Entra object id).
       -Get { param($Uri) } = the test seam (returns the resource, $null for 404). #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [hashtable]$Auth = @{ Kind = 'Auto' }, [scriptblock]$Get)
    if (-not $Get) { $Get = { param($u) try { Invoke-SitRest -Uri $u -Auth $Auth -MaxRetries 1 } catch { if ("$_" -match 'HTTP 404|ResourceNotFound|NotFound') { $null } else { throw } } } }
    $rg = "https://management.azure.com$($ResourceGroupId.TrimEnd('/'))"
    if (-not (& $Get "$rg/providers/Microsoft.App/jobs/$($script:SitSupportQueryJobName)?api-version=2025-01-01")) { return [pscustomobject]@{ On = $false; ObjectId = ''; Why = "$($script:SitSupportQueryJobName) is not deployed (supportQuery off)" } }
    $i = & $Get "$rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$($script:SitSupportQueryIdentityName)?api-version=2023-01-31"
    if (-not $i) { return [pscustomobject]@{ On = $false; ObjectId = ''; Why = "$($script:SitSupportQueryIdentityName) does not exist" } }
    $oid = "$($i.properties.principalId)"
    if ($oid -notmatch $script:SitGuidRx) { return [pscustomobject]@{ On = $true; ObjectId = ''; Why = "$($script:SitSupportQueryIdentityName) reads back without an object id" } }
    [pscustomobject]@{ On = $true; ObjectId = $oid.ToLowerInvariant(); Why = '' }
}

function Test-SitSupportQueryRegistrationDue {
    <# Pure. Due when nothing was registered yet, the object id changed (a re-made identity, IDENTITY-MOVE-1), the install id
       changed, or the last 200 is 24 h old or more (an idempotent refresh). -State: releases/support-query-identity.json. #>
    param($State, [Parameter(Mandatory)][string]$ObjectId, [Parameter(Mandatory)][string]$InstallId, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $State) { return $true }
    if ("$($State.objectId)" -ne $ObjectId.ToLowerInvariant() -or "$($State.installId)" -ne $InstallId.ToLowerInvariant()) { return $true }
    $at = [datetime]::MinValue
    if (-not [datetime]::TryParse("$($State.registeredUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$at)) { return $true }
    ($NowUtc.ToUniversalTime() - $at).TotalHours -ge $script:SitSupportQueryRegisterHours
}

function Invoke-SitSupportQueryRegistration {
    <# The updater's step (every run): -> [pscustomobject]@{ Text; Level } - Text '' when there is nothing to say
       (the read path is off, or registered and not due). Never throws for an Invardia answer: a non-2xx = ONE WARN line and
       the next run tries again (no state written); never a failed run. -ReadKey { } returns the install key - read only
       when a call is due. -Http / -Get: test seams. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][scriptblock]$ReadKey,
          [AllowEmptyString()][AllowNull()][string]$InstallId = '', [string]$BaseUrl = 'https://invardia.com', [hashtable]$Auth = @{ Kind = 'Auto' },
          [datetime]$NowUtc = [datetime]::UtcNow, [scriptblock]$Http, [scriptblock]$Get)
    $out = { param($t, $l = 'INFO') [pscustomobject]@{ Text = $t; Level = $l } }
    $st = Get-SitSupportQueryIdentityState -ResourceGroupId $ResourceGroupId -Auth $Auth -Get $Get
    if (-not $st.On) { return (& $out '') }
    if (-not $st.ObjectId) { return (& $out "support-query identity: not registered - $($st.Why); the next run tries again" 'WARN') }
    if ("$InstallId" -notmatch $script:SitGuidRx) { return (& $out 'support-query identity: not registered - no install id (SIT_INSTALL_ID: run deploy/Deploy-SitCloudJobs.ps1)' 'WARN') }
    $prev = $null
    try { $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitSupportQueryIdentityBlob -Auth $Auth; if ($b -and "$($b.Content)".Trim()) { $prev = $b.Content | ConvertFrom-Json } } catch { }
    if (-not (Test-SitSupportQueryRegistrationDue -State $prev -ObjectId $st.ObjectId -InstallId $InstallId -NowUtc $NowUtc)) { return (& $out '') }
    $key = "$(& $ReadKey)".Trim()
    try { $r = Register-SitSupportQueryIdentity -Key $key -InstallId $InstallId -ObjectId $st.ObjectId -BaseUrl $BaseUrl -Http $Http } finally { $key = $null }
    if (-not $r.Ok) { return (& $out "support-query identity: not registered ($($r.Why)) - the next run tries again" 'WARN') }
    $rec = [ordered]@{ objectId = $st.ObjectId; installId = $InstallId.ToLowerInvariant(); registeredUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); replaced = $r.Replaced }
    try { Set-SitBlob -Account $Account -Container releases -Name $script:SitSupportQueryIdentityBlob -Content ($rec | ConvertTo-Json -Compress) -ContentType 'application/json' -Auth $Auth | Out-Null }
    catch { return (& $out "support-query identity: registered with Invardia (object id $($st.ObjectId)) but releases/$($script:SitSupportQueryIdentityBlob) not written - registered again next run" 'WARN') }
    & $out "support-query identity: $($script:SitSupportQueryIdentityName) (object id $($st.ObjectId)) $($r.Why) with Invardia" 'OK'
}
