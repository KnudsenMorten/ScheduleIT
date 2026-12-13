# ScheduleIT.Release.ps1 -- dot-sourced by ScheduleIT.psm1. Releases from Invardia's Pro channel (SIT-PRO-CHANNEL;
# owner 2026-11-27 "Like the Pro products"; Invardia DESIGN ch 10 "Pull authentication = the licence + the install key").
#
# Invoke-SitProPull (caj-sit-updater, every 15 min):
#   0. the ring: Resolve-SitUpdateRing (RING-AUTHORITY-1) - POST /head without a ring, Invardia's recorded ring (below)
#   1. the install key + the signed licence from the install's OWN vault (kv-sit-<t>: invardia-install-key, invardia-licence)
#   2. POST /api/updates/scheduleit/manifest { kind: code, licence, ring } + X-Invardia-Install-Key   (204 = nothing for this ring)
#   3. the manifest verified with the PINNED update key (Test-SitSignedManifest); its sequence above the applied one (the
#      applied one is read from the CURRENT pointers' own signed manifests, so a pointer edited by hand can neither raise
#      it nor hold an older release in place: the next pull writes the ring's release again); a manual step or a
#      minFromVersion above the installed version HOLDS the release
#   4. the archive downloaded by its 15-minute link and checked (Assert-SitArchive); it must hold cloud-<v>.zip and
#      agent-<v>.zip (Publish-SitRelease.ps1 builds it) - or, a Community release, BE the public source tree: then the two
#      parts are built from its files (ConvertFrom-SitPublicTree, ScheduleIT.Common; l31)
#   5. into 'releases': the archive, the two inner zips (cloud-<v>-s<seq>.zip, agent-<v>-s<seq>.zip: a new name per
#      sequence, so a run that is reading the previous one never finds other bytes under its name), then the pointers
#      cloud-latest.json and latest-canary.json WITH the signed manifest. The cloud runner and the agent verify that
#      signature again and take their zip from inside the archive (Get-SitSignedPart); `file` + `sha256` stay in the pointer
#      for the portal's installer download and for runners / agents older than 1.2.3.

# ---- UPDATE-RETRY-AFTER-1 (framework, Invardia 2026-12-04; precise 2026-12-04) + RING-AUTHORITY-1 point 4(c) (2026-12-05) ----
# invardia.com answers an update call during its own deploy with 503 + Retry-After: 30. Every Invardia call of the updater
# (the ring call /head, the manifest pull, the archive download, the update signal, the Community channel read, the licence
# knock, its pull, the install-key claim) goes through Invoke-SitInvardiaCall: on a 503 or 429 it waits the Retry-After
# seconds and asks again, 3 attempts in all. Retry-After is read in BOTH RFC 9110 forms (delay-seconds, or an IMF-fixdate
# HTTP-date turned into seconds from now); missing = 30 s; above 120 s or unreadable = give up this check at once (never a
# guessed default, never re-asked sooner). Bounded: the waits of ONE run share a budget (Reset-SitInvardiaRetry, set by the
# updater from its run limit); a wait that does not fit gives up. Once a call gave up, the CHECK ENDS: every later Invardia
# call of the same run is not made (RING-AUTHORITY-1 4(c): no own ring, no manifest pull, no further Invardia call) and the
# updater reports state 'waiting'; the next 15-minute run asks again.
$script:SitRetryMaxSec = 120; $script:SitRetryDefaultSec = 30; $script:SitRetryAttempts = 3
$script:SitRetry = @{ BudgetSec = 240; SpentSec = 0; Busy = ''; Sleep = { param($s) Start-Sleep -Seconds $s }; Now = { [datetime]::UtcNow } }
function Reset-SitInvardiaRetry {
    <# A new check (one updater run): the busy mark cleared, the run's wait budget set. -Sleep { param($Seconds) } and
       -Now { [datetime] } are test seams (the default sleeps and reads the clock). #>
    param([ValidateRange(0, 600)][int]$BudgetSec = 240, [scriptblock]$Sleep, [scriptblock]$Now)
    $script:SitRetry = @{ BudgetSec = $BudgetSec; SpentSec = 0; Busy = ''
        Sleep = $(if ($Sleep) { $Sleep } else { { param($s) Start-Sleep -Seconds $s } }); Now = $(if ($Now) { $Now } else { { [datetime]::UtcNow } }) }
}
# 1.2.38 review A-L2 (lane l39d): an install that stays 'waiting' because Invardia stays busy (every run's check ended on a
# 503 / 429, Get-SitInvardiaRetryState Busy) is said loudly after MORE THAN 8 runs in a row = 2 h at the updater's 15 minutes.
# Why 8: Invardia's own deploy answers 503 + Retry-After 30 for minutes, not hours, so 1-2 busy runs are normal and are only a
# WARN line each; a deploy plus a slow restart fits well inside 1 h; 2 h busy is beyond any planned window, and still finds a
# stuck install the same morning (the owner reads the board by day). A longer limit hides a broken install for half a day.
$script:SitBusyAlertRuns = 8
$script:SitBusyStateBlob = 'invardia-busy.json'   # in the releases container (the updater writes, the watcher may read)
function Step-SitBusyStreak {
    <# Pure. One updater run's end: -Previous = the stored streak ({ runs; sinceUtc; lastWhy } or $null), -Busy = this run's
       Get-SitInvardiaRetryState Busy ('' = Invardia answered). -> { State (to store); Alert ($true past -AlertAfter runs);
       Line ($null or { Text; Level }) }. A run Invardia answered ends the streak (said once, OK). #>
    param($Previous, [AllowEmptyString()][AllowNull()][string]$Busy = '', [datetime]$NowUtc = [datetime]::UtcNow, [int]$AlertAfter = $script:SitBusyAlertRuns)
    $prev = 0; $since = ''
    if ($Previous) {
        $pr = if ($Previous -is [System.Collections.IDictionary]) { $Previous['runs'] } else { $Previous.runs }
        $ps = if ($Previous -is [System.Collections.IDictionary]) { $Previous['sinceUtc'] } else { $Previous.sinceUtc }
        $n = 0; if ([int]::TryParse("$pr", [ref]$n) -and $n -gt 0) { $prev = $n }
        $since = if ($ps -is [datetime]) { $ps.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { "$ps" }
    }
    $now = $NowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    if (-not "$Busy".Trim()) {
        $line = if ($prev -gt 0) { [pscustomobject]@{ Text = "Invardia answers again - the update check ran after $prev busy run(s) in a row (since $since)"; Level = 'OK' } } else { $null }
        return [pscustomobject]@{ State = [ordered]@{ runs = 0; sinceUtc = ''; lastWhy = ''; atUtc = $now }; Alert = $false; Line = $line }
    }
    $runs = $prev + 1
    if (-not $since -or $prev -eq 0) { $since = $now }
    $why = "$Busy".Trim(); if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
    $alert = $runs -gt $AlertAfter
    $text = if ($alert) { "ALERT: Invardia has been busy for $runs updater runs in a row (since $since; the limit is $AlertAfter runs = $([math]::Round($AlertAfter * 15 / 60, 1)) h) - no update check has finished since; updates wait until Invardia answers. Last: $why" }
            else { "Invardia busy: run $runs in a row (since $since) - the update check ends 'waiting'; said loudly after $AlertAfter runs" }
    [pscustomobject]@{ State = [ordered]@{ runs = $runs; sinceUtc = $since; lastWhy = $why; atUtc = $now }; Alert = $alert; Line = [pscustomobject]@{ Text = $text; Level = 'WARN' } }   # WARN: the run itself did not fail (the check waits); the ALERT word marks it
}
function Get-SitInvardiaRetryState {
    # this run's state: Busy ('' = Invardia has not said busy; else why the check ended), SpentSec, BudgetSec
    [pscustomobject]@{ Busy = "$($script:SitRetry.Busy)"; SpentSec = [int]$script:SitRetry.SpentSec; BudgetSec = [int]$script:SitRetry.BudgetSec }
}
function Get-SitRetryBudget {
    <# Pure. The seconds this run may spend waiting for Invardia: what is left of the run limit (-LimitMin, SIT_TIMEOUT_MIN)
       after the time already used and a reserve for the rest of the run, at most -CapSec, never below 0. #>
    param([int]$LimitMin = 10, [Parameter(Mandatory)][datetime]$StartedUtc, [datetime]$NowUtc = [datetime]::UtcNow, [int]$ReserveSec = 180, [int]$CapSec = 240)
    if ($LimitMin -lt 1) { $LimitMin = 10 }
    $left = [int][math]::Floor($LimitMin * 60 - ($NowUtc.ToUniversalTime() - $StartedUtc.ToUniversalTime()).TotalSeconds - $ReserveSec)
    [math]::Max(0, [math]::Min($CapSec, $left))
}
function ConvertFrom-SitRetryAfter {
    <# Pure. A Retry-After value -> the seconds to wait, or -1 = give up this check (above -MaxSec, or unreadable).
       RFC 9110 both forms: delay-seconds ('30') or an IMF-fixdate HTTP-date ('Wed, 09 Dec 2026 10:00:30 GMT', seconds from
       -NowUtc; a date in the past = 0). Missing / empty = 30 s. Takes a string, a number, a header's string[] (the first
       value) or a .NET RetryConditionHeaderValue (Delta / Date). -NoCap: no upper limit (a back-off time, never a wait). #>
    param([AllowNull()]$Value, [datetime]$NowUtc = [datetime]::UtcNow, [int]$MaxSec = 120, [switch]$NoCap)
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) { $Value = @($Value)[0] }
    if ($null -eq $Value) { return $script:SitRetryDefaultSec }
    $s = $null
    if ($Value -is [System.Net.Http.Headers.RetryConditionHeaderValue]) {
        if ($null -ne $Value.Delta) { $s = [math]::Ceiling($Value.Delta.TotalSeconds) }
        elseif ($null -ne $Value.Date) { $s = [math]::Ceiling(($Value.Date.UtcDateTime - $NowUtc.ToUniversalTime()).TotalSeconds) }
    } else {
        $t = "$Value".Trim()
        if (-not $t) { return $script:SitRetryDefaultSec }
        $d = [datetimeoffset]::MinValue
        if ($t -match '^\d{1,9}$') { $s = [long]$t }
        elseif ([datetimeoffset]::TryParseExact($t, 'r', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) {
            $s = [math]::Ceiling(($d.UtcDateTime - $NowUtc.ToUniversalTime()).TotalSeconds)
        }
    }
    if ($null -eq $s) { return -1 }
    if ($s -lt 0) { $s = 0 }
    if (-not $NoCap -and $s -gt $MaxSec) { return -1 }
    [int][math]::Min($s, [int]::MaxValue)
}
# the longest a licence request / renewal backs off for ONE busy answer (1.2.38 release review, reviewer A): 24 h - a hostile
# or bad Retry-After (a date years away, 999999999 s) never stops licence requests for longer
$script:SitLicenceBackoffMaxSec = 86400
function Get-SitLicenceBackoffSec {
    <# Pure. The seconds a licence request (retryAfterUtc) or renewal (renewRetryAfterUtc) backs off after Invardia stayed busy:
       the answer's Retry-After in either form (ConvertFrom-SitRetryAfter -NoCap), at least 60 s, at most 24 h
       ($script:SitLicenceBackoffMaxSec); missing = 60 s (30 s raised to the floor), unreadable = 60 s. #>
    param([AllowNull()]$Value, [datetime]$NowUtc = [datetime]::UtcNow)
    [int][math]::Min($script:SitLicenceBackoffMaxSec, [math]::Max(60, (ConvertFrom-SitRetryAfter -Value $Value -NowUtc $NowUtc -NoCap)))
}
function Limit-SitStoredBackoff {
    <# Pure (changes only -State). A back-off time STORED in releases/licence-request.json (-Key retryAfterUtc /
       renewRetryAfterUtc) is clamped ON READ to -NowUtc + 24 h ($script:SitLicenceBackoffMaxSec) - 1.2.38 review A-R2 (lane
       l39d): a 1.2.37 updater stored the Retry-After uncapped (up to ~68 years for a hostile 2147483647 s), and the 1.2.38 cap
       applies only to a NEW answer. The clamped time is written back into -State (the caller saves it), so the back-off then
       ENDS 24 h later - a clamp that was not stored would be re-made every run and never expire. A time that cannot be read
       is left as it is. -> $true when the state was changed. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Key, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not ($State.Contains($Key) -and "$($State[$Key])")) { return $false }
    $v = $State[$Key]
    $t = if ($v -is [datetime]) { $v.ToUniversalTime() } else {
        $p = [datetime]::MinValue
        if (-not [datetime]::TryParse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$p)) { return $false }
        $p }
    $max = $NowUtc.ToUniversalTime().AddSeconds($script:SitLicenceBackoffMaxSec)
    if ($t -le $max) { return $false }
    $State[$Key] = $max.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $true
}
function Get-SitAnswerRetryAfter {
    # the Retry-After of an answer: its RetryAfter (the -Http seams), else its Headers['Retry-After'] (Invoke-WebRequest); $null = none
    param($Answer)
    if ($null -eq $Answer) { return $null }
    if ($Answer.PSObject.Properties['RetryAfter']) { return $Answer.RetryAfter }
    if ($Answer.PSObject.Properties['Headers'] -and $Answer.Headers) { try { if ($Answer.Headers.ContainsKey('Retry-After')) { return $Answer.Headers['Retry-After'] } } catch { } }
    $null
}
function Invoke-SitInvardiaCall {
    <# One Invardia call under UPDATE-RETRY-AFTER-1. -Call returns the answer (StatusCode, Content, and RetryAfter or
       Headers['Retry-After']); a call that throws (network) is not caught here. Returns
         { Response (the last answer; $null = NOT asked); Busy ($true = gave up on a 503 / 429, or not asked); Why; Attempts }
       503 / 429: wait Retry-After (30 s when missing), ask again, 3 attempts in all; above 120 s / unreadable, the run's wait
       budget spent, or the 3rd busy answer = give up: this run is BUSY and every later call is not made (the check ends).
       The locals carry an 'ia' prefix: -Call is read in its caller's scope. #>
    param([Parameter(Mandatory)][scriptblock]$Call, [Parameter(Mandatory)][string]$What)
    if ($script:SitRetry.Busy) { return [pscustomobject]@{ Response = $null; Busy = $true; Why = "$What not asked: $($script:SitRetry.Busy)"; Attempts = 0 } }
    $iaAnswer = $null; $iaWhy = ''
    for ($iaTry = 1; $iaTry -le $script:SitRetryAttempts; $iaTry++) {
        $iaAnswer = & $Call
        $iaCode = if ($iaAnswer) { [int]$iaAnswer.StatusCode } else { 0 }
        if ($iaCode -notin 429, 503) { return [pscustomobject]@{ Response = $iaAnswer; Busy = $false; Why = ''; Attempts = $iaTry } }
        $iaRaw = Get-SitAnswerRetryAfter $iaAnswer
        $iaSec = ConvertFrom-SitRetryAfter -Value $iaRaw -NowUtc (& $script:SitRetry.Now) -MaxSec $script:SitRetryMaxSec
        $iaSaid = if ($null -eq $iaRaw -or -not "$(@($iaRaw)[0])".Trim()) { 'no Retry-After' } else { "Retry-After $("$(@($iaRaw)[0])".Trim())" }
        if ($iaSec -lt 0) { $iaWhy = "Invardia answered HTTP $iaCode with $iaSaid (above $($script:SitRetryMaxSec) s, or unreadable) - not asked again in this run"; break }
        if ($iaTry -ge $script:SitRetryAttempts) { $iaWhy = "Invardia answered HTTP $iaCode $iaTry times ($iaSaid)"; break }
        if ($script:SitRetry.SpentSec + $iaSec -gt $script:SitRetry.BudgetSec) { $iaWhy = "Invardia answered HTTP $iaCode ($iaSaid); the wait does not fit in this run's limit ($($script:SitRetry.SpentSec) of $($script:SitRetry.BudgetSec) s waited)"; break }
        Write-SitLog "$What`: Invardia answered HTTP $iaCode ($iaSaid) - asked again in $iaSec s (attempt $($iaTry + 1) of $($script:SitRetryAttempts), UPDATE-RETRY-AFTER-1)" WARN
        & $script:SitRetry.Sleep $iaSec
        $script:SitRetry.SpentSec += $iaSec
    }
    $script:SitRetry.Busy = "$What`: $iaWhy - the check ends ('waiting'); the next run asks again"
    [pscustomobject]@{ Response = $iaAnswer; Busy = $true; Why = $script:SitRetry.Busy; Attempts = $iaTry }
}
function Step-SitUplinkBeat {
    <# UPDATE-RETRY-AFTER-1, the heartbeat clause ("a heartbeat that already met 503/429 on one call does not ask the next
       Invardia call in the same beat"; 1.2.48, CONF-GAPS-1211 (g)). One uplink answer of the watcher's beat: -Code (0 = not
       reached), its Retry-After -RetryAfter (as sent: a string, a header's string[], or $null), the record's -Kind.
       A 503 or 429 marks this run BUSY - the same mark Invoke-SitInvardiaCall sets, so neither a later uplink POST of the beat
       (heartbeat, setup report, health, guard, run records) nor the update-signal read is made - and returns the ONE line
       to log (the status and the Retry-After as Invardia said it). Any other code -> $null, nothing marked.
       Retry-After is NOT waited within the beat (the clause: the beat stops; the updater's own checks are the ones that
       wait and ask again); nothing is dropped - every unsent record waits for the next beat. #>
    param([int]$Code, [AllowNull()]$RetryAfter, [AllowEmptyString()][string]$Kind = '')
    if ($Code -notin 429, 503) { return $null }
    $ra = if ($null -eq $RetryAfter) { '' } else { "$(@($RetryAfter)[0])".Trim() }
    if ($ra.Length -gt 64) { $ra = $ra.Substring(0, 64) }   # a header as sent, never a long text in the log
    $said = if ($ra) { "Retry-After $ra" } else { 'no Retry-After' }
    $what = if ("$Kind".Trim()) { "the $("$Kind".Trim()) record" } else { 'a record' }
    $script:SitRetry.Busy = "the uplink: Invardia answered HTTP $Code ($said) on $what - the rest of this beat waits for the next beat"
    "uplink: invardia.com answered HTTP $Code ($said) on $what - the rest of this beat's posts are not sent (UPDATE-RETRY-AFTER-1); nothing is dropped, the next beat sends them"
}

function Get-SitInstallPackage {
    <# A NEW Pro install's first signed release (SIT-CUSTOMER-INSTALL-1; the SI / PIM Pro installers' call): GET
       <BaseUrl>/api/install/scheduleit/package?tenantId=<tid>&ring=<n> as the installing identity (an ARM-audience bearer:
       through -Auth, so a Support-app call is recorded). The answer is flat, or nested under 'package':
       { manifestB64, signature, keyId, downloadUrl, version, sha256, size, sequence, ring }. 204 = nothing released ($null).
       Invardia's refusals are said in plain words. The signature is checked by the caller (Test-SitSignedManifest).
       UPDATE-RETRY-AFTER-1 (1.2.47, the install-package call): ONE call through Invoke-SitInvardiaCall - a 503 / 429 waits its
       Retry-After (both RFC 9110 forms; 30 s when missing; above 120 s or unreadable = give up), 3 attempts in all, inside
       the run's wait budget (Reset-SitInvardiaRetry); a give-up throws "Invardia is busy ..." and leaves the run BUSY
       (Get-SitInvardiaRetryState), which Invoke-SitProPull turns into 'waiting'. Any other status is never retried.
       -Http { param($Method, $Uri, $Headers, $Body) } = the test seam (StatusCode, Content, RetryAfter or Headers). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$TenantId, [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring,
          [Parameter(Mandatory)][hashtable]$Auth, [string]$BaseUrl = 'https://invardia.com', [scriptblock]$Http)
    $u = "$BaseUrl/api/install/scheduleit/package?tenantId=$($TenantId.ToLowerInvariant())&ring=$Ring"
    $pkHeaders = @{ Accept = 'application/json' }
    # the installing identity, ARM audience: a Proxy sign-in (the Support app, recorded; the customer's browser sign-in) sends it
    # through its own Send, any other sign-in with its ARM token
    $pkCall = if ($Http) { { & $Http 'GET' $u $pkHeaders $null } }
              elseif ($Auth.Kind -eq 'Proxy') { { & $Auth.Send 'GET' $u $null $null $pkHeaders 'https://management.azure.com' } }
              else { { Invoke-WebRequest -Uri $u -Headers @{ Authorization = "Bearer $(Get-SitAccessToken -Resource Arm -Auth $Auth)"; Accept = 'application/json' } -SkipHttpErrorCheck -TimeoutSec 60 } }
    $ia = try { Invoke-SitInvardiaCall -What 'the install package' -Call $pkCall } catch { throw (ConvertTo-SitInstallPackageError "$($_.Exception.Message)" $Ring) }
    if ($ia.Busy) { throw "Invardia is busy for the install package - $($ia.Why); run the install again in a few minutes" }
    $code = [int]$ia.Response.StatusCode
    $text = if ($ia.Response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($ia.Response.Content) } else { "$($ia.Response.Content)" }
    if ($code -eq 204) { return $null }
    if ($code -lt 200 -or $code -ge 300) { throw (ConvertTo-SitInstallPackageError "HTTP $code $($text.Substring(0, [math]::Min(300, $text.Length)))" $Ring) }
    if (-not $text.Trim()) { return $null }
    $r = try { $text | ConvertFrom-Json } catch { throw "Invardia's install package answer is not JSON (HTTP $code)" }
    if ($null -eq $r) { return $null }
    if ($r.PSObject.Properties['package'] -and $r.package) { $r = $r.package }
    foreach ($k in 'manifestB64', 'signature', 'keyId', 'downloadUrl') { if (-not "$($r.$k)") { throw "Invardia's install package answer has no $k" } }
    $r
}
function Get-SitInstallReleaseVerdict {
    <# Pure. deploy/Set-SitInstallRelease.ps1's answer to Invoke-SitProPull's outcome (1.2.38 review B-L1, lane l39d) -> { Ok; Level;
       Text }: Ok = the installer goes on (the cloud jobs are deployed from the release in the install's storage).
         applied-new / applied  the ring's signed release is in its storage                                    Ok
         ahead                  a NEWER signed release is in its storage already (a re-run after the updater
                                took a later one); the offer is not installed and nothing is lost             Ok (WARN)
         waiting                Invardia stayed busy (503 / 429 after its Retry-After) - run it again        stop
         unparseable            a version that cannot be compared - nothing written; Invardia support         stop
         held                   the release needs a manual step / a newer installed version first            stop
         none / no-channel      nothing released to the ring (or no Community channel address) yet           stop #>
    param([AllowEmptyString()][string]$Result, [Parameter(Mandatory)][string]$Install, [int]$Ring)
    $o = { param($ok, $lvl, $t) [pscustomobject]@{ Ok = $ok; Level = $lvl; Text = "install '$Install': $t" } }
    switch ("$Result") {
        'applied-new' { & $o $true 'OK' "the signed ring $Ring release is in its storage" }
        'applied' { & $o $true 'OK' "the signed ring $Ring release was already in its storage" }
        'ahead' { & $o $true 'WARN' "its storage already holds a NEWER signed release than ring $Ring offers - it stays (the offer is older and not a signed rollback); the cloud jobs are deployed from the release it holds" }
        'waiting' { & $o $false 'ERROR' "Invardia is busy (it answered 503 / 429 after waiting its Retry-After) - nothing was written; run the installer again in a few minutes" }
        'unparseable' { & $o $false 'ERROR' "the ring $Ring release's version cannot be compared with the one in its storage (not x.y.z or x.y.z.w) - nothing was written; ask Invardia support" }
        'held' { & $o $false 'ERROR' "the ring $Ring release is held (it needs a manual step, or a newer installed version first - the line above says which); nothing to deploy the cloud jobs from yet" }
        'no-channel' { & $o $false 'ERROR' "the Community channel address is not an https address - nothing to deploy the cloud jobs from; give -Channel https://... or correct the facts' communityChannel" }
        'none' { & $o $false 'ERROR' "nothing is released to ring $Ring yet - nothing to deploy the cloud jobs from; run the installer again once Invardia releases to that ring" }
        default { & $o $false 'ERROR' "the release step answered '$Result' - nothing to deploy the cloud jobs from yet" }
    }
}
function ConvertTo-SitInstallPackageError {
    # Invardia's install-package refusals in plain words (pure); anything else keeps its HTTP status
    param([Parameter(Mandatory)][string]$Message, [int]$Ring)
    if ($Message -match 'HTTP 401|notSignedIn') { return 'Invardia did not accept the sign-in for the install package (notSignedIn) - sign in again' }
    if ($Message -match 'HTTP 403|wrongTenant') { return 'Invardia refused the install package for this tenant (wrongTenant): the signed-in identity is not of the tenant the install names' }
    if ($Message -match 'noEnvironment') { return 'Invardia has no ScheduleIT environment for this tenant yet (noEnvironment) - Invardia creates it, then run the install again' }
    if ($Message -match 'nothingReleased|HTTP 404') { return "nothing is released to ring $Ring for ScheduleIT Pro yet (nothingReleased)" }
    if ($Message -match 'HTTP (503|429)') { return 'Invardia is busy or not set up for the install package yet (HTTP 503 / 429) - run the install again later' }
    "the install package could not be read: $(($Message -split "`n")[0])"
}

function Invoke-SitProPull {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName,
          # the ring this pull names (0-3): for the Pro channel the ring Resolve-SitUpdateRing gave - Invardia's record
          # (framework RING-AUTHORITY-1), the install's own ring only as its fallback; for the Community channel the own ring
          [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring, [hashtable]$Auth = @{ Kind = 'Auto' },
          [scriptblock]$Audit = { param($Action, $Details, $More) }, [string]$BaseUrl = 'https://invardia.com', [hashtable]$Keys,
          [string]$WorkDir = (Join-Path ([IO.Path]::GetTempPath()) 'sit-pro-pull'),
          # EDITIONS-1 / UPDATE-1.1: the SOURCE follows the edition (Get-SitUpdateSource). 'community' = Invardia's signed
          # Community channel, read anonymously from -CommunityUrl (channel.json on the public repo's update-channel branch,
          # or a route answering one ring); rings 2 and 3 only. Everything after the manifest is the same as the Pro channel.
          [ValidateSet('invardia', 'community', 'package')][string]$Source = 'invardia', [string]$CommunityUrl = '',
          # 'package' (SIT-CUSTOMER-INSTALL-1, Invardia 2026-12-04: "one way for all", as SI / PIM Pro): a NEW Pro install's
          # first release, before it has a key or a licence - GET /api/install/scheduleit/package?tenantId=&ring= signed in
          # as the installing identity (ARM audience, -Auth), the same signed 'code' manifest as the Pro channel
          [ValidatePattern('^$|^[0-9a-fA-F-]{36}$')][string]$TenantId = '',
          # RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h; ScheduleIT.CodeRelease.ps1): a CODE release is STAGED - the archive and its
          # parts uploaded, the expand-only schema step run (-SchemaStep, with the staged release's deploy/sql folder) - and its
          # job-code pointers are NOT written: they move only after caj-sit-imagepatch proved the release's images
          # (Invoke-SitCodeReleaseStep). An image-only release keeps its path. -ReadCodeState: the recorded staged release (seam).
          [switch]$ImagesFollow, [scriptblock]$SchemaStep, [scriptblock]$ReadCodeState)
    $script:SitLastPull = $null   # what this pull saw (Get-SitLastPull): the image-only step reads it (1.2.23)
    $kp = @{}; if ($Keys) { $kp.Keys = $Keys }
    $kp.Kind = if ($Source -eq 'community') { 'community' } else { 'code' }
    $chan = if ($Source -eq 'community') { 'Community channel' } else { 'Pro channel' }
    if ($Source -eq 'package') {
        if (-not $TenantId) { throw 'a Pro install package is asked for with the tenant id (-TenantId)' }
        # UPDATE-RETRY-AFTER-1 (1.2.47): Invardia still busy after its Retry-After = 'waiting' (Get-SitInstallReleaseVerdict says
        # "run the installer again in a few minutes"), never a failure of its own
        $pk = $null
        try { $pk = Get-SitInstallPackage -TenantId $TenantId -Ring $Ring -Auth $Auth -BaseUrl $BaseUrl }
        catch { $pkBusy = (Get-SitInvardiaRetryState).Busy; if ($pkBusy) { Write-SitLog "Pro install package: waiting - $pkBusy" WARN; return 'waiting' }; throw }
        if (-not $pk) { Write-SitLog "Pro install package: nothing released to ring $Ring"; return 'none' }
        $ans = $pk
    } elseif ($Source -eq 'community') {
        if ($Ring -notin 2, 3) { throw "a Community install takes ring 2 or 3, not ring $Ring" }
        if ($CommunityUrl -notmatch '^https://') { Write-SitLog 'Community channel: no channel address set (SIT_COMMUNITY_CHANNEL) - this install takes no updates' WARN; return 'no-channel' }
        # anonymous: no install key, no licence, no code (UPDATE-1.1)
        $u = if ($CommunityUrl -match '\.json$') { $CommunityUrl } else { "$($CommunityUrl.TrimEnd('/'))/$Ring" }
        $ia = Invoke-SitInvardiaCall -What 'the Community channel read' -Call { Invoke-WebRequest -Uri $u -SkipHttpErrorCheck -TimeoutSec 60 }
        if ($ia.Busy) { Write-SitLog "Community channel: waiting - $($ia.Why)" WARN; return 'waiting' }
        $r = $ia.Response
        $code = [int]$r.StatusCode
        if ($code -in 204, 404) { Write-SitLog "Community channel: nothing released to ring $Ring"; return 'none' }
        $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
        if ($code -ne 200) { throw "Community channel HTTP $code $($text.Substring(0, [math]::Min(300, $text.Length)))" }
        $ans = Select-SitCommunityOffer -Channel ($text | ConvertFrom-Json) -Ring $Ring
        if (-not $ans) { Write-SitLog "Community channel: nothing released to ring $Ring"; return 'none' }
    } else {
    # no key or licence = NO UPDATES for this install: a failure the run shows, never a quiet WARN (review 2026-11-29)
    $key = "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim()
    if (-not $key -or $key -eq 'not-issued') { throw "no install key in $VaultName/invardia-install-key - this install gets no updates (Invardia issues it)" }
    # the licence: the vault secret, or - a Pro customer install whose licence came through its own knock - the stored file
    $lic = Read-SitLicenceText -VaultName $VaultName -Account $Account -Auth $Auth -Channel "$env:SIT_CHANNEL"
    if (-not $lic.Trim() -or $lic.Trim() -eq 'not-issued') { throw "no licence in $VaultName/invardia-licence - this install gets no updates (Invardia issues it)" }

    # the key and the licence never reach a log
    # UPDATE-RETRY-AFTER-1: a 503 / 429 is waited through (Retry-After), then the check ends as 'waiting' - never a failure
    $mBody = @{ kind = 'code'; licence = $lic; ring = $Ring } | ConvertTo-Json -Compress
    $ia = Invoke-SitInvardiaCall -What 'the manifest pull' -Call {
        Invoke-WebRequest -Method Post -Uri "$BaseUrl/api/updates/scheduleit/manifest" -Headers @{ 'X-Invardia-Install-Key' = $key } `
            -ContentType 'application/json' -Body $mBody -SkipHttpErrorCheck -TimeoutSec 60 }
    $key = $null; $mBody = $null
    if ($ia.Busy) { Write-SitLog "Pro channel: waiting - $($ia.Why)" WARN; return 'waiting' }
    $r = $ia.Response
    $code = [int]$r.StatusCode
    if ($code -eq 204) { Write-SitLog 'Pro channel: nothing newer for this ring'; return 'none' }
    $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    if ($code -ne 200) { throw "manifest pull HTTP $code $($text.Substring(0, [math]::Min(300, $text.Length)))" }
    $ans = $text | ConvertFrom-Json
    }
    $m = Test-SitSignedManifest -ManifestB64 "$($ans.manifestB64)" -Signature "$($ans.signature)" -KeyId "$($ans.keyId)" @kp
    $ver = "$($m.version)"; $seq = [long]$m.sequence
    $script:SitLastPull = [pscustomobject]@{ Result = ''; Version = $ver; Sequence = $seq; Answer = $ans; Marker = $null; RanBefore = ''; Why = ''; Staged = $null; Commit = ''; Ring = "$($m.PSObject.Properties['ring'] ? $m.ring : '')" }
    # an answer's own (unsigned) fields must say what the signed manifest says (as SI): never a mixed answer
    foreach ($k in 'version', 'sha256', 'size', 'sequence') {
        $top = $ans.PSObject.Properties[$k]; $sig = $m.PSObject.Properties[$k]
        if ($top -and $null -ne $top.Value -and "$($top.Value)" -and $sig -and "$($top.Value)" -ne "$($sig.Value)") { throw "the answer's $k '$($top.Value)' is not the signed '$($sig.Value)' - refused" }
    }

    # what is applied = the sequence a pointer's OWN valid signature carries. An unsigned pointer, a bad signature or an
    # older signed one counts as less than the ring's release, so the release is written again: whoever can write
    # 'releases' can neither freeze the channel nor hold an older release in place - the next pull repairs it
    # (review 2026-11-29). Invardia answers every pull with the ring's current release, so the repair comes every 15 min.
    # sequences count PER RING (Invardia DESIGN ch 10): a pointer's sequence counts only when its signed ring is the ring
    # of the manifest just pulled - after a ring change, or a genuine manifest of another ring, it counts as 0 and the
    # ring's release is written again (review 2026-11-29: never a silent freeze)
    $mRing = "$($m.PSObject.Properties['ring'] ? $m.ring : '')"
    if ($mRing -ne "$Ring") { throw "the signed manifest is a ring '$mRing' release, this install pulls ring $Ring" }
    # EDITIONS-1 review (security, 1.2.17): a pointer is verified as a release of EITHER channel ('code' or 'community', the
    # same pinned key). Its sequence counts only for the SAME channel (sequences of two channels are not comparable); its
    # signed version is kept as signedVer for the cross-channel rule below.
    $kpAny = @{ Kind = @('code', 'community') }; if ($kp.ContainsKey('Keys')) { $kpAny['Keys'] = $kp['Keys'] }
    $seqOf = {
        param([string]$name)
        $b = Get-SitBlob -Account $Account -Container releases -Name $name -Auth $Auth
        if (-not $b) { return @{ seq = 0L; ver = ''; signedVer = ''; kind = '' } }
        $p = $b.Content | ConvertFrom-Json
        if (-not $p.PSObject.Properties['signed']) { return @{ seq = 0L; ver = "$($p.version)"; signedVer = ''; kind = '' } }
        try {
            $pm = Test-SitSignedManifest -ManifestB64 "$($p.signed.manifestB64)" -Signature "$($p.signed.signature)" -KeyId "$($p.signed.keyId)" @kpAny
            $pr = "$($pm.PSObject.Properties['ring'] ? $pm.ring : '')"; $pk = "$($pm.kind)"
            $r = @{ seq = 0L; ver = "$($p.version)"; signedVer = "$($pm.version)"; kind = $pk; ring = $pr }
            if ($pk -ne $kp['Kind']) { Write-SitLog "$chan`: $name is a '$pk' release of the other channel - its sequence does not count here" WARN; return $r }
            if ($pr -ne $mRing) { Write-SitLog "$chan`: $name is a ring '$pr' release, this install pulls ring $Ring - written again" WARN; return $r }
            $r.seq = [long]$pm.sequence; $r
        } catch { Write-SitLog "$chan`: $name does not verify ($($_.Exception.Message)) - written again" WARN; @{ seq = 0L; ver = "$($p.version)"; signedVer = ''; kind = '' } }
    }
    $cloudNow = & $seqOf 'cloud-latest.json'; $canaryNow = & $seqOf 'latest-canary.json'
    $curSeq = $cloudNow.seq; $curVer = $cloudNow.ver
    # the same ring with a HIGHER sequence applied than Invardia offers: something is wrong - a failure, never quiet
    if ($seq -lt $curSeq) { throw "REFUSED $ver ring $Ring sequence $seq - lower than the applied $curSeq of the same ring" }
    # a release of the OTHER channel is applied: its sequence says nothing here, so its signed VERSION decides - an offered
    # version lower than it is refused (a rollback across channels). Within one channel a signed rollback stays possible:
    # a NEW, higher sequence naming an older version (framework UPDATE-1.2) - since 1.2.36 only with `rollback: true` in the
    # signed manifest (ROLLBACK-MARK-1, below).
    $cmpVer = { param($x) $y = "$x" -replace '-dirty$', ''; if ($y -match '^\d+(\.\d+){2,3}$') { [version]$y } else { $null } }
    # ROLLBACK-OUTCOME-AHEAD (framework §12.11e ROLLBACK-MARK-1 (c), 1.2.37): a LOWER version without the signed mark, or a
    # version that cannot be compared, is NOT installed and NOT a failure: the install stays put and the pull ENDS with the
    # outcome 'ahead' (the install runs a newer version than the one offered) or 'unparseable' (a version that cannot be
    # compared) - the updater run succeeds. Reported: audited as release.hold (outcome refused) ONCE per offered version +
    # reason (releases/pull-state.json, Save-SitPullOutcome - never the same row every 15 minutes), a WARN line every run,
    # and the heartbeat's Update block (New-SitUplinkHeartbeat: lastUpdaterResult nothing-to-do, available = the offer).
    $stayPut = {
        param([string]$Outcome, [string]$Why)
        $new = Save-SitPullOutcome -Account $Account -Auth $Auth -Outcome $Outcome -Version $ver -Sequence $seq -Why $Why
        if ($new) { & $Audit 'release.hold' "REFUSED $ver sequence $seq - $Why (ROLLBACK-MARK-1)" @{ Target = "release|$ver"; Outcome = 'refused' } }
        Write-SitLog "$chan`: REFUSED $ver ring $Ring sequence $seq - $Why (ROLLBACK-MARK-1) - this install stays on the release it runs ($Outcome$(if (-not $new) { '; audited when first offered' }))" WARN
        $script:SitLastPull.Result = $Outcome; $script:SitLastPull.Why = $Why
        $Outcome
    }
    $ended = { param([string]$Outcome) $null = Save-SitPullOutcome -Account $Account -Auth $Auth -Outcome $Outcome -Version $ver -Sequence $seq; $script:SitLastPull.Result = $Outcome; $Outcome }
    foreach ($now in @($cloudNow, $canaryNow)) {
        if ($now.kind -and $now.kind -ne $kp['Kind'] -and (& $cmpVer $now.signedVer) -and (& $cmpVer $ver) -and (& $cmpVer $ver) -lt (& $cmpVer $now.signedVer)) {
            return (& $stayPut 'ahead' "lower than the applied signed $($now.signedVer) of the other channel")
        }
    }
    if ($seq -eq $curSeq -and $canaryNow.seq -ge $seq) { Write-SitLog "$chan`: $ver (sequence $seq) is applied"; return (& $ended 'applied') }
    # ROLLBACK-MARK-1 (framework §12.11e, 1.2.36): within one channel a signed version LOWER than the applied signed one is
    # taken only when the signed manifest says `rollback: true`. Without it: REFUSED - the install stays put with the
    # outcome 'ahead' (ROLLBACK-OUTCOME-AHEAD above; until 1.2.37 the run failed every 15 minutes); with it: applied, and
    # said and audited as a rollback. Only a pointer's OWN verified signature counts - an unsigned pointer can never block a
    # release.
    # Item 2 (Invardia, framework §12.11e): (a) an offered version, or an applied signed version, that does not parse as
    # x.y.z or x.y.z.w (a '-dirty' suffix stripped) is REFUSED the same way, outcome 'unparseable' - what cannot be compared
    # is never installed; (b) a ring change to a ring serving a LOWER version follows the same rule: the applied signed
    # version of the same channel counts whatever its ring. The applied version is the HIGHER of the verified signed
    # versions of cloud-latest.json and latest-canary.json (review round 1 L-A1: an unsigned cloud pointer cannot switch the
    # check off).
    if (-not (& $cmpVer $ver)) { return (& $stayPut 'unparseable' "the offered version '$ver' is not x.y.z or x.y.z.w, so it cannot be compared with the applied one") }
    $applied = $null
    foreach ($pn in @(@{ name = 'cloud-latest.json'; now = $cloudNow }, @{ name = 'latest-canary.json'; now = $canaryNow })) {
        $n = $pn.now
        if (-not $n.signedVer) { continue }   # no verified signature: never counts
        $nv = & $cmpVer $n.signedVer
        if (-not $nv) { return (& $stayPut 'unparseable' "the applied signed version '$($n.signedVer)' ($($pn.name)) is not x.y.z or x.y.z.w, so the offer cannot be compared with it") }
        if ($n.kind -ne $kp['Kind']) { continue }   # the other channel: the cross-channel rule above
        if (-not $applied -or $nv -gt $applied.v) { $applied = @{ v = $nv; ver = $n.signedVer; name = $pn.name; ring = "$($n['ring'])" } }
    }
    $isRollback = $false
    if ($applied -and (& $cmpVer $ver) -lt $applied.v) {
        $rbp = $m.PSObject.Properties['rollback']
        $from = if ($applied.ring -and $applied.ring -ne $mRing) { " ($($applied.name), ring $($applied.ring): a ring change to ring $Ring)" } else { '' }
        if (-not ($rbp -and "$($rbp.Value)" -eq 'true')) {
            return (& $stayPut 'ahead' "lower than the applied signed $($applied.ver)$from of the same channel, and the signed manifest does not carry rollback: true")
        }
        $isRollback = $true
        Write-SitLog "$chan`: $ver is a signed ROLLBACK from $($applied.ver)$from (sequence $seq, rollback: true)" WARN
    }
    $ms = $m.PSObject.Properties['manualStep']
    if ($ms -and "$($ms.Value)".Trim()) {
        Write-SitLog "$chan`: $ver HELD - it needs a manual step first: $("$($ms.Value)".Trim())" WARN
        & $Audit 'release.hold' "$ver sequence $seq needs a manual step: $("$($ms.Value)".Trim())" @{ Target = "release|$ver"; Outcome = 'held' }
        return (& $ended 'held')
    }
    # minFromVersion (signed): an install older than it cannot take this release directly - held, said
    $mf = $m.PSObject.Properties['minFromVersion']; $cv = $curVer -replace '-dirty$', ''
    if ($mf -and "$($mf.Value)" -match '^\d+(\.\d+){2,3}$' -and $cv -match '^\d+(\.\d+){2,3}$' -and [version]$cv -lt [version]"$($mf.Value)") {
        Write-SitLog "$chan`: $ver HELD - it needs at least $($mf.Value) installed first (this install runs $curVer)" WARN
        & $Audit 'release.hold' "$ver sequence $seq needs at least $($mf.Value) first; installed $curVer" @{ Target = "release|$ver"; Outcome = 'held' }
        return (& $ended 'held')
    }
    # RING0-REAL-IMAGES-1 (c): a code release already STAGED for its images is not downloaded or staged again while the image
    # patch job builds and proves them; one the job rolled back / gave up on is HELD for this sequence (code and images stay)
    if ($ImagesFollow) {
        # a record that cannot be read stops the pull (fail closed: never a second stage or a pointer on a guess)
        $cst = try { if ($ReadCodeState) { & $ReadCodeState } else { Read-SitCodeReleaseState -Account $Account -Auth $Auth } } catch { throw "the staged-release record (coderelease-state.json) could not be read ($((("$($_.Exception.Message)") -split "`n")[0])) - nothing is staged or applied this run" }
        $hold = Get-SitCodeReleaseHold -State $cst -Version $ver -Sequence $seq
        if ($hold.Action -eq 'pending') {
            Write-SitLog "$chan`: $ver (sequence $seq) is staged - $($hold.Why); its job code moves after their proof"
            $script:SitLastPull.Result = 'images-pending'; return 'images-pending'
        }
        if ($hold.Action -eq 'refused') {
            Write-SitLog "$chan`: $ver (sequence $seq) NOT applied - $($hold.Why); this install stays on the release it runs (job code and images) until Invardia offers a newer one" WARN
            $script:SitLastPull.Result = 'images-refused'; $script:SitLastPull.Why = $hold.Why; return 'images-refused'
        }
    }

    Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force $WorkDir | Out-Null
    try {
        $archive = "scheduleit-$ver.zip"; $a = Join-Path $WorkDir $archive
        $url = "$($ans.downloadUrl)"; if ($url.StartsWith('/') -and $Source -in 'invardia', 'package') { $url = "$BaseUrl$url" }
        if ($url -notmatch '^https://') { throw "the download link is not https" }
        $ia = Invoke-SitInvardiaCall -What 'the archive download' -Call { Invoke-WebRequest -Uri $url -OutFile $a -SkipHttpErrorCheck -PassThru -TimeoutSec 300 }
        if ($ia.Busy) { Write-SitLog "$chan`: waiting - $($ia.Why) ($ver not applied yet)" WARN; $script:SitLastPull.Result = 'waiting'; return 'waiting' }
        $d = $ia.Response
        if ([int]$d.StatusCode -ne 200) { throw "archive download HTTP $([int]$d.StatusCode)" }
        Assert-SitArchive -Path $a -Manifest $m
        # ARCHIVE-READERS-BOTH (1.2.37): unpacked with no entry outside its folder, then the layout decided - never guessed
        $x = Join-Path $WorkDir 'x'; Expand-SitZipSafe -Path $a -DestinationPath $x
        $lay = Get-SitReleaseLayout -Dir $x -Version $ver -Name $archive
        # the folder holding the parts: the zip of zips carries them; a FLAT release (a Community release IS the public source
        # tree, framework PUB-6; a Pro release from the release after 1.2.37) has its parts built from the files of the
        # archive just checked (ConvertFrom-SitPublicTree, l31)
        $px = $x
        if ($lay.Layout -eq 'flat') {
            $px = Join-Path $WorkDir 'parts'
            $null = ConvertFrom-SitPublicTree -TreeDir $x -OutDir $px -Version $ver
            Write-SitLog "$chan`: $archive is a flat release tree - its cloud and agent parts were built from it"
        }
        $parts = @{}
        foreach ($p in 'cloud', 'agent') {
            $f = Join-Path $px "$p-$ver.zip"
            if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "$archive has no $p-$ver.zip" }
            $null = Assert-SitZipEntries -Path $f   # no entry outside its folder, before anything is written (both layouts)
            $parts[$p] = @{ path = $f; name = "$p-$ver-s$seq.zip"; sha256 = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash }
        }
        # an IMAGE-ONLY release (1.2.23): image-only.json inside the verified archive (the release tool writes it), at the
        # root of either layout
        $io = Join-Path $lay.Root 'image-only.json'; if (Test-Path -LiteralPath $io -PathType Leaf) { $script:SitLastPull.Marker = Get-SitImageOnlyMarker -Text (Get-Content -LiteralPath $io -Raw) -Version $ver }
        $commit = if (Test-Path (Join-Path $px 'COMMIT')) { "$(Get-Content (Join-Path $px 'COMMIT') -TotalCount 1)".Trim() } else { '' }
        if ($commit -notmatch '^[0-9a-f]{7,40}$') { $commit = '' }
        $signed = [ordered]@{ manifestB64 = "$($ans.manifestB64)"; signature = "$($ans.signature)"; keyId = "$($ans.keyId)" }
        $now = [datetime]::UtcNow.ToString('o')
        $ptr = { param($p) [ordered]@{ version = $ver; commit = $commit; file = $parts[$p].name; sha256 = $parts[$p].sha256; sequence = $seq; archive = $archive; signed = $signed; publishedUtc = $now; source = $(if ($Source -eq 'community') { 'github' } else { 'invardia' }) } | ConvertTo-Json -Depth 4 -Compress }
        # RING0-REAL-IMAGES-1 (c): a CODE release (no image-only.json) with images following is STAGED, never applied here
        if ($ImagesFollow -and -not $script:SitLastPull.Marker -and $Source -ne 'package') {
            # fail closed: without its commit the images cannot be built at the release commit - nothing staged, nothing moves
            if (-not $commit) { throw "$archive names no commit (COMMIT) - its images cannot be built at the release commit; NOT applied (the job code and the images stay)" }
            # the schema step of the STAGED release BEFORE any image or code moves: expand-only, so the old images keep reading
            if ($SchemaStep) {
                $cx = Join-Path $WorkDir 'cpart'; Expand-SitZipSafe -Path $parts['cloud'].path -DestinationPath $cx
                $sd = Join-Path $cx 'repo/deploy/sql'
                $sf = Join-Path $sd '001-schema.sql'
                if (Test-Path -LiteralPath $sf -PathType Leaf) {
                    $bad = @(Test-SitExpandOnlySql (Get-Content -LiteralPath $sf -Raw))
                    if ($bad.Count) { throw "$ver's schema is not expand-only ($($bad[0])$(if ($bad.Count -gt 1) { " +$($bad.Count - 1) more" })) - the old images could not read it while the new ones are proven; NOT applied (the job code and the images stay)" }
                }
                & $SchemaStep $sd
            }
            Send-SitBlobFile -Account $Account -Container releases -Name $archive -InFile $a -ContentType 'application/zip' -Auth $Auth
            foreach ($p in 'cloud', 'agent') { Send-SitBlobFile -Account $Account -Container releases -Name $parts[$p].name -InFile $parts[$p].path -ContentType 'application/zip' -Auth $Auth }
            $script:SitLastPull.Staged = [ordered]@{ cloud = (& $ptr 'cloud'); agent = (& $ptr 'agent') }
            $script:SitLastPull.Commit = $commit; $script:SitLastPull.RanBefore = "$curVer"
            Write-SitLog "$chan`: $(if ($isRollback) { 'ROLLBACK ' })release $(if ($curVer) { "$curVer -> " })$ver STAGED (sequence $seq, commit $commit, signature + SHA-256 checked): its images are built from source and proven first; the job code moves after that" OK
            $script:SitLastPull.Result = 'staged'
            return 'staged'
        }

        Send-SitBlobFile -Account $Account -Container releases -Name $archive -InFile $a -ContentType 'application/zip' -Auth $Auth
        foreach ($p in 'cloud', 'agent') { Send-SitBlobFile -Account $Account -Container releases -Name $parts[$p].name -InFile $parts[$p].path -ContentType 'application/zip' -Auth $Auth }
        # the agent first: a run that starts between the two writes then finds a consistent cloud release either way
        Set-SitBlob -Account $Account -Container releases -Name 'latest-canary.json' -Content (& $ptr 'agent') -Auth $Auth | Out-Null
        Set-SitBlob -Account $Account -Container releases -Name 'cloud-latest.json' -Content (& $ptr 'cloud') -Auth $Auth | Out-Null
    } finally { Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
    $what = if ($curVer) { "$curVer -> $ver" } else { $ver }
    $rbWord = if ($isRollback) { 'ROLLBACK ' } else { '' }
    $after = [ordered]@{ version = $ver; sequence = $seq; commit = $commit; channel = $chan }; if ($isRollback) { $after.rollback = $true }
    & $Audit 'release.apply' "Invardia $chan`: $rbWord$what (sequence $seq, ring $($m.ring)$(if ($commit) { ", commit $commit" })$(if ($isRollback) { ', signed rollback: true' })): cloud job code now, the agent to the canary" @{ Target = "release|$ver"; Before = @{ version = "$curVer" }; After = $after }
    Write-SitLog "$chan`: $($rbWord.ToLowerInvariant())release $what applied (sequence $seq, signature + SHA-256 checked) - cloud job code from the next run; the agent on the canary pointer" OK
    $script:SitLastPull.RanBefore = "$curVer"
    & $ended 'applied-new'
}
function Get-SitLastPull { $script:SitLastPull }   # what the last Invoke-SitProPull of this process saw (the image-only step, 1.2.23)

# ---- ROLLBACK-OUTCOME-AHEAD (1.2.37): the updater's last stay-put outcome, releases/pull-state.json ----------------------
# { outcome 'ahead' | 'unparseable' | <the outcome that ended it>, version, sequence, why, sinceUtc }. Written by
# Invoke-SitProPull after a VERIFIED manifest only (a 204 or no channel leaves it as it is); read by the watcher for the
# heartbeat's Update block (New-SitUplinkHeartbeat -PullState).
$script:SitPullStateBlob = 'pull-state.json'
$script:SitStayPutOutcomes = @('ahead', 'unparseable')
function Read-SitPullState {
    # the recorded pull state, or $null (none, unreadable, or not this file's shape - never a guess)
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' })
    try {
        $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitPullStateBlob -Auth $Auth
        if (-not $b -or -not "$($b.Content)".Trim()) { return $null }
        $j = $b.Content | ConvertFrom-Json
        if ($j -and $j.PSObject.Properties['outcome'] -and $j.PSObject.Properties['version']) { return $j }
    } catch { }
    $null
}
function Save-SitPullOutcome {
    <# Records what a verified pull decided. A stay-put outcome (ahead / unparseable) is written ONCE per offered version +
       reason and returns $true when it is new - the caller audits it then; $false when it was recorded before (no second
       audit row every 15 minutes). Any other outcome writes only to END a recorded stay-put (so the same refusal later is
       new again) and returns $false. A failed read counts as new; a failed write is said and never fails the pull. #>
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [Parameter(Mandatory)][string]$Outcome,
          [string]$Version = '', [long]$Sequence = 0, [string]$Why = '')
    $was = Read-SitPullState -Account $Account -Auth $Auth
    $stay = $Outcome -in $script:SitStayPutOutcomes
    if ($stay -and $was -and "$($was.outcome)" -eq $Outcome -and "$($was.version)" -eq $Version -and "$($was.why)" -eq $Why) { return $false }
    if (-not $stay -and -not ($was -and "$($was.outcome)" -in $script:SitStayPutOutcomes)) { return $false }
    $rec = [ordered]@{ outcome = $Outcome; version = $Version; sequence = $Sequence; why = $Why; sinceUtc = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    try { Set-SitBlob -Account $Account -Container releases -Name $script:SitPullStateBlob -Content ($rec | ConvertTo-Json -Compress) -Auth $Auth | Out-Null }
    catch { Write-SitLog "the pull outcome '$Outcome' could not be recorded in releases/$($script:SitPullStateBlob) ($(("$($_.Exception.Message)" -split "`n")[0]))$(if ($stay) { ' - it is audited again on the next run' })" WARN }
    $stay
}

# ---- the ring this install updates from (framework RING-AUTHORITY-1, owner 2026-11-30 "Invardia's record (Recommended)") --
# Invardia's RECORD of the install is the ring authority for a Pro install; the install's own ring (SIT_RING) is the
# fallback only. Invardia's contract (apps/front/src/updates.ts, the head call):
#   POST /api/updates/scheduleit/head { kind: 'code', licence } (NO ring) + X-Invardia-Install-Key [+ X-Invardia-Install-Id]
#     200 { version, sequence, ring, ringSource: 'record'[, wave][, expedite] }    -> the recorded ring
#     409 { error: 'noRingOnRecord' }                                               -> the own ring
#     422 { fields: [.., 'ring'] } (an OLD Invardia that needs the ring)            -> the call again WITH the own ring; own
#     network error / timeout / 408 / a 5xx OTHER than 503                          -> the own ring
#     503 / 429 ("busy / slow down", NOT unreachable - point 4(c), Invardia 2026-12-05) -> UPDATE-RETRY-AFTER-1: waited
#       through and asked again (Invoke-SitInvardiaCall); when that gives up the check ENDS: State 'waiting', no ring, no
#       own ring, no manifest pull, no further Invardia call in this run - the next 15-minute run asks again
#     401 / 403 (key, licence, installKeyBound)                                     -> a refusal: NEVER the own ring, no pull
#     200 without a usable ring (missing, not 0-3, text instead of a JSON number)   -> malformed: nothing ring-dependent
#       this run (no update, no fallback, no second call); said in the run record, asked again next run
# Anything else is a failure of the run (never a guessed ring). The effective ring + where it came from go to
# releases/ring-state.json; the watcher reports them in the heartbeat (Ring, Update.ringSource) and the portal header shows it.
$script:SitRingStateBlob = 'ring-state.json'
function Get-SitInvardiaInstallHeaders {
    <# Pure. The headers this install sends on its key-authenticated Invardia calls (the ring call /head, the support-query
       identity registration - PRIVATE-SUPPORT-READ-1 point 13): X-Invardia-Install-Key, and X-Invardia-Install-Id when the
       install id is a GUID (SIT_INSTALL_ID, the heartbeat's InstallId). Never logged. #>
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][AllowNull()][string]$InstallId = '')
    $h = @{ 'X-Invardia-Install-Key' = $Key.Trim() }
    if ("$InstallId" -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { $h['X-Invardia-Install-Id'] = "$InstallId".ToLowerInvariant() }
    $h
}
function Invoke-SitInvardiaJson {
    <# One JSON call to Invardia -> { StatusCode (0 = not reached: DNS, TLS, timeout); Content; RetryAfter } - never throws on an
       HTTP status (the caller decides; Invoke-SitInvardiaCall waits through 503 / 429). #>
    param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Uri, [hashtable]$Headers = @{}, $Body)
    try { $r = Invoke-WebRequest -Method $Method -Uri $Uri -Headers $Headers -Body $Body -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction Stop }
    catch { return [pscustomobject]@{ StatusCode = 0; Content = ''; RetryAfter = $null } }
    [pscustomobject]@{ StatusCode = [int]$r.StatusCode; Content = $(if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }); RetryAfter = (Get-SitAnswerRetryAfter $r) }
}
function Resolve-SitUpdateRing {
    <# Returns [pscustomobject]@{ State ('ok' | 'waiting'); Ring; RingSource ('record' | 'own'); Why; Head (the /head answer,
       or $null) }. State 'waiting' (UPDATE-RETRY-AFTER-1 gave up on a 503 / 429): Ring -1, RingSource '' - the caller pulls
       nothing and asks Invardia nothing more this run. Throws on a refusal, a malformed 200, and when the own ring is needed
       but not set. Neither the key nor the licence reaches a returned or thrown text. -Http is a test seam (Method, Uri,
       Headers, Body -> StatusCode, Content, RetryAfter); StatusCode 0 = not reached. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][AllowEmptyString()][string]$LicenceText,
          [AllowEmptyString()][AllowNull()][string]$OwnRing = '', [AllowEmptyString()][AllowNull()][string]$InstallId = '',
          [string]$BaseUrl = 'https://invardia.com', [scriptblock]$Http)
    if (-not $Http) { $Http = { param($Method, $Uri, $Headers, $Body) Invoke-SitInvardiaJson -Method $Method -Uri $Uri -Headers $Headers -Body $Body } }
    $h = Get-SitInvardiaInstallHeaders -Key $Key -InstallId $InstallId
    $uri = "$BaseUrl/api/updates/scheduleit/head"
    $parse = { param($r) try { if ("$($r.Content)".Trim()) { "$($r.Content)" | ConvertFrom-Json } } catch { $null } }
    $field = { param($j, $n) if ($j -and $j.PSObject.Properties[$n]) { $j.$n } }
    $own = {
        param([string]$why, $head)
        if ("$OwnRing" -notmatch '^[0-3]$') { throw "$why, and this install has no own ring set (SIT_RING 0-3) - no update this run; run deploy/Deploy-SitCloudJobs.ps1" }
        [pscustomobject]@{ State = 'ok'; Ring = [int]$OwnRing; RingSource = 'own'; Why = $why; Head = $head }
    }
    $waiting = { param([string]$why) [pscustomobject]@{ State = 'waiting'; Ring = -1; RingSource = ''; Why = (Hide-SitInstallKey $why); Head = $null } }
    $refused = { param($code, $j) "Invardia refused the ring call (HTTP $code $(& $field $j 'error')$(if (& $field $j 'reason') { " $(& $field $j 'reason')" })) - a refusal never falls back to the own ring; no update this run" }

    # (a) WITHOUT a ring: Invardia's record decides. 503 / 429 = busy: waited through, else the check ends (point 4(c))
    $headBody = @{ kind = 'code'; licence = $LicenceText } | ConvertTo-Json -Compress
    $ia = Invoke-SitInvardiaCall -What 'the ring call (/head)' -Call { & $Http 'POST' $uri $h $headBody }
    if ($ia.Busy) { return (& $waiting $ia.Why) }
    $r = $ia.Response
    $code = [int]$r.StatusCode; $j = & $parse $r
    if ($code -eq 200) {
        # the ring is a JSON NUMBER 0-3 (point 4(c), 2026-12-04): missing, out of range or text = malformed
        $rv = & $field $j 'ring'; $src = "$(& $field $j 'ringSource')"
        $num = ($rv -is [long] -or $rv -is [int]) -and $rv -ge 0 -and $rv -le 3
        if ($src -eq 'record' -and $num) { return [pscustomobject]@{ State = 'ok'; Ring = [int]$rv; RingSource = 'record'; Why = "Invardia's record names ring $rv"; Head = $j } }
        throw "Invardia's ring answer names no recorded ring (ring '$rv'$(if ($null -ne $rv -and -not ($rv -is [long] -or $rv -is [int])) { ' - not a number' }), ringSource '$src') - malformed: nothing ring-dependent this run (no update, no own ring); asked again next run"
    }
    # not reached / 408 / a 5xx other than 503 = unreachable -> the own ring (a 503 that stayed busy ended the check above)
    if ($code -in 0, 408 -or ($code -ge 500 -and $code -ne 503)) { return (& $own "Invardia could not be reached for the ring ($(if ($code) { "HTTP $code" } else { 'no answer' }))" $null) }
    if ($code -eq 409 -and "$(& $field $j 'error')" -eq 'noRingOnRecord') { return (& $own 'Invardia has no ring on record for this install (noRingOnRecord)' $null) }
    if ($code -in 401, 403) { throw (Hide-SitInstallKey (& $refused $code $j)) }
    if ($code -eq 422 -and @(& $field $j 'fields') -contains 'ring') {
        # an OLD Invardia: the old contract, WITH the own ring, and the own ring for this run
        $why = 'an older Invardia needs the ring in the call (422 ring) - the own ring'
        if ("$OwnRing" -notmatch '^[0-3]$') { return (& $own $why $null) }
        $oldBody = @{ kind = 'code'; licence = $LicenceText; ring = [int]$OwnRing } | ConvertTo-Json -Compress
        $ia2 = Invoke-SitInvardiaCall -What 'the ring call (/head, old contract)' -Call { & $Http 'POST' $uri $h $oldBody }
        if ($ia2.Busy) { return (& $waiting $ia2.Why) }
        $r2 = $ia2.Response
        $c2 = [int]$r2.StatusCode; $j2 = & $parse $r2
        if ($c2 -in 401, 403) { throw (Hide-SitInstallKey (& $refused $c2 $j2)) }
        return (& $own $why $(if ($c2 -eq 200) { $j2 }))
    }
    $t = "$($r.Content)"; throw (Hide-SitInstallKey "Invardia's ring call answered HTTP $code $($t.Substring(0, [math]::Min(200, $t.Length))) - no update this run")
}
function Save-SitRingState {
    # the updater's effective ring and where it came from, for the watcher's heartbeat and the portal header (non-secret)
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring,
          [Parameter(Mandatory)][ValidateSet('record', 'own')][string]$RingSource, [string]$Why = '', [hashtable]$Auth = @{ Kind = 'Auto' })
    $c = [ordered]@{ ring = $Ring; ringSource = $RingSource; why = $Why; atUtc = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } | ConvertTo-Json -Compress
    Set-SitBlob -Account $Account -Container releases -Name $script:SitRingStateBlob -Content $c -ContentType 'application/json' -Auth $Auth | Out-Null
}
function Read-SitRingState {
    <# The heartbeat's ring: releases/ring-state.json when it holds a ring 0-3 and a source record | own; else the install's
       own ring (-OwnRing, SIT_RING) with source 'own' (an updater that has not resolved a ring yet uses its own). A ring
       that cannot be read at all is 0, as before. Never throws. #>
    param([Parameter(Mandatory)][string]$Account, [AllowEmptyString()][AllowNull()][string]$OwnRing = '', [hashtable]$Auth = @{ Kind = 'Auto' })
    try {
        $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitRingStateBlob -Auth $Auth
        if ($b -and "$($b.Content)".Trim()) {
            $s = "$($b.Content)" | ConvertFrom-Json
            if ("$($s.ring)" -match '^[0-3]$' -and "$($s.ringSource)" -in 'record', 'own') { return [pscustomobject]@{ Ring = [int]"$($s.ring)"; RingSource = "$($s.ringSource)" } }
        }
    } catch { }
    [pscustomobject]@{ Ring = $(if ("$OwnRing" -match '^[0-3]$') { [int]$OwnRing } else { 0 }); RingSource = 'own' }
}

# ---- the licence knock + the install-key claim (UPLINK; framework 12.6b / INSTALL-1; Invardia DESIGN §6 "Licence requests
# from the updater" + §8; the same contract SI and PIM run). A NEW Pro customer install has no key and no licence:
#   1. POST /api/licence-requests { product, version, tenantId (the updater's OWN token), installId, edition } -> 202
#      { requestId, pullToken, status, pollAfterSeconds }; the owner approves it at Invardia
#   2. POST /api/licence-requests/pull (X-Invardia-Pull-Token, body {}) -> Pending | Rejected | Approved { licence }
#   3. POST /api/install-keys/claim { product, tenantId, licence } -> 201 { key }; the key into the install's own
#      kv-sit-<t>/invardia-install-key, read back; never in a log line
# A real key already there (the internal install) = nothing to do. Everything secret-like lives in the install's OWN
# vault, each in its own secret with its own secret-scoped right for the updater (Invardia 2026-12-04, security review
# M1: the releases container is read by servers, the portal and every package runner): the pull token
# (invardia-licence-pull-token, cleared once the licence is stored), the approved licence (invardia-licence, where the
# internal install keeps its own) and the install key (invardia-install-key). Only the non-secret request state (status,
# times) is a blob: releases/licence-request.json.
$script:SitLicenceStateBlob = 'licence-request.json'
function Hide-SitInstallKey {
    # an install key (inv-...) never reaches a log line or an error text (pure)
    param([AllowEmptyString()][AllowNull()][string]$Text)
    "$Text" -replace 'inv-[^\s"'',;]{4,}', 'inv-***' -replace '(?i)(lr-)[^\s"'',;]{4,}', '$1***'
}
function Resolve-SitUplinkKey {
    <# The install key the watcher sends (1.2.29): read from the install's OWN vault on EVERY run (-SecretUrl = SIT_INSTALL_KEY_URL,
       the secret's versionless URI), as the updater reads it - never the Container Apps secret reference, which Azure
       refreshed only every ~30 min (two customer installs 2026-12-06: 401 unknownCode for half an hour after the claim).
       A watcher deployed before 1.2.29 has no URI: its -EnvKey (INVARDIA_UPLINK_KEY) is used until its next deploy; a vault
       that cannot be read also falls back to it. 'not-issued' and a missing secret = no key (the uplink stays off).
       Returns { Key; Source = vault | env | none; Why } - Why never holds the key. -Read { param($Vault, $Name) } is a test seam. #>
    param([AllowEmptyString()][string]$SecretUrl = '', [AllowEmptyString()][string]$EnvKey = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [scriptblock]$Read)
    $k = ''; $src = 'none'; $why = ''
    if ("$SecretUrl".Trim()) {
        $m = [regex]::Match("$SecretUrl".Trim(), '^https://(?<v>[A-Za-z0-9-]{3,24})\.vault\.azure\.net/secrets/(?<n>[A-Za-z0-9-]{1,127})/?$')
        if (-not $m.Success) { $why = 'SIT_INSTALL_KEY_URL is not a Key Vault secret address' }
        else {
            try {
                $k = "$(if ($Read) { & $Read $m.Groups['v'].Value $m.Groups['n'].Value } else { Get-SitKeyVaultSecret -VaultName $m.Groups['v'].Value -Name $m.Groups['n'].Value -Auth $Auth })".Trim()
                $src = 'vault'
            } catch {
                $em = ("$($_.Exception.Message)" -split "`n")[0]
                if ($em -match '(?i)SecretNotFound|404|not found') { $src = 'vault'; $k = '' }   # not there = no key yet (the uplink stays off)
                else { $why = "the install key could not be read from the vault: $(Hide-SitInstallKey $em)" }
            }
        }
    }
    if ($src -ne 'vault' -and "$EnvKey".Trim()) { $k = "$EnvKey".Trim(); $src = 'env' }
    if ($k -eq 'not-issued') { $k = '' }
    [pscustomobject]@{ Key = $k; Source = $(if ($k) { $src } else { 'none' }); Why = $why }
}
function Read-SitLicenceText {
    <# The install's licence text: the vault secret invardia-licence (Invardia's issue, or - a Pro customer install - the
       licence its updater's knock brought). Verified by its reader (signature, product, the REAL tenant). '' = none.
       A vault error other than "not found" throws. -Account / -Channel are accepted for the callers; the licence is
       never anywhere but the vault (security review M1). #>
    param([Parameter(Mandatory)][string]$VaultName, [string]$Account = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$Channel = '')
    try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-licence' -Auth $Auth)" } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }
}
function ConvertTo-SitUplinkError {
    # Invardia's answers to the knock / pull / claim in plain words (pure), never with a key or token in them
    param([Parameter(Mandatory)][ValidateSet('request', 'pull', 'claim')][string]$Step, [int]$Status, [AllowEmptyString()][AllowNull()][string]$Content)
    $j = try { "$Content" | ConvertFrom-Json } catch { $null }
    $err = if ($j -and $j.PSObject.Properties['error']) { "$($j.error)" } else { '' }
    $why = if ($j -and $j.PSObject.Properties['reason']) { "$($j.reason)" } else { '' }
    $flds = if ($j -and $j.PSObject.Properties['fields']) { @($j.fields) -join ', ' } else { '' }
    $what = switch ($Step) { 'request' { 'the licence request' } 'pull' { 'the licence pull' } 'claim' { 'the install key claim' } }
    $msg = switch ($Status) {
        0 { "Invardia could not be reached for $what - tried again on a later run" }
        403 { "Invardia refused the licence for $what$(if ($why) { ": $why" })" }
        409 { if ($err -eq 'tenantBelongsToAnotherCompany') { "this tenant belongs to another company at Invardia - contact Invardia support" } else { "Invardia says this install's key was reset or exists - ask Invardia support to reset this install's key" } }
        422 { if ($Step -eq 'request' -and $flds -match '\bproduct\b') { 'Invardia does not take licence requests for ScheduleIT yet (product) - asked again in 1 h' } else { "Invardia refused $what as invalid$(if ($flds) { "; fields: $flds" })" } }
        429 { "Invardia asked to slow down - $what is tried again on a later run" }
        default { if ($Status -ge 500) { "Invardia answered $Status to $what - tried again on a later run" } else { "Invardia answered $Status to $what" } }
    }
    Hide-SitInstallKey $msg
}
function Get-SitBackOfficeVersion {
    <# Invardia's back-office version: GET <BaseUrl>/version.json { version } (the file its build writes, e.g. 1.0.1621).
       '' when it cannot be read or says dev - never guessed. -Http { param($Method, $Uri, $Headers, $Body) } = the knock's
       seam (StatusCode, Content). #>
    param([string]$BaseUrl = 'https://invardia.com', [scriptblock]$Http)
    try {
        $r = if ($Http) { & $Http 'GET' "$BaseUrl/version.json" @{} $null } else { Invoke-WebRequest -Uri "$BaseUrl/version.json" -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction Stop }
        if (-not $r -or [int]$r.StatusCode -ne 200) { return '' }
        $t = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
        $v = "$(($t | ConvertFrom-Json).version)".Trim()
        if ($v -match '^[0-9][0-9A-Za-z.+-]{0,40}$') { $v } else { '' }
    } catch { '' }
}
function Test-SitLicenceAskedAgain {
    <# Pure (framework LICENCE-REQUEST: "A rejection is shown and never re-requested by itself"; CONF-GAPS-1211 (e), 1.2.48).
       Does a PERSON's new request lift a rejection? -> $true only when a request exists (-RequestUtc, the time of the
       sit.settings row LicenceRequestAgain) and it was made AFTER the rejection (-RejectedUtc; none recorded = any request
       counts). Time alone never lifts a rejection: no request = $false, however long ago the rejection was. #>
    param($RejectedUtc, $RequestUtc)
    if ($null -eq $RequestUtc -or "$RequestUtc" -eq '') { return $false }
    $q = ([datetime]$RequestUtc).ToUniversalTime()
    if ($null -eq $RejectedUtc -or "$RejectedUtc" -eq '') { return $true }
    $q -gt ([datetime]$RejectedUtc).ToUniversalTime()
}
function ConvertFrom-SitLicenceRequestRow {
    <# Pure. The sit.settings row LicenceRequestAgain ({ setBy; setAt = CONVERT(char(19), SetUtc, 126) }) -> { At (UTC
       [datetime]); By } or $null (no row, no readable time). The row is a person's new licence request after a rejection:
       written by the Invardia Support app (the SQL admin group, audited by Invardia) on the customer's request - the portal
       says "contact Invardia" - and read by the updater (SELECT on sit.settings, already granted). #>
    param($Row)
    if (-not $Row) { return $null }
    $t = "$($Row.setAt)".Trim()
    if (-not $t) { return $null }
    try { $d = [datetime]::Parse($t, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) } catch { return $null }
    [pscustomobject]@{ At = $d; By = "$($Row.setBy)".Trim() }
}
function Invoke-SitLicenceKnock {
    <#
    .SYNOPSIS
    caj-sit-updater, every run of a Pro customer install (SIT_CHANNEL pro): knocks for its licence, pulls it once approved,
    claims its install key and stores it in the install's own vault. Returns has-key | waiting | rejected | claimed - and, once
    the key is held (1.2.31 (p), Invoke-SitLicenceRenewal): has-key | pending | rejected | no newer licence | renewed <old>-><new>
    | superseded <old>-><new> | current | current mismatch | check failed (1.2.32 (r), the daily safety check).
    Throws a plain-words reason on a refusal. -Http is a test seam (Method, Uri, Headers, Body -> StatusCode, Content,
    RetryAfter); every other call is the module's own.
    LICENCE-REQUEST (1.2.48): a rejected request is NEVER asked again by itself - not after 7 days, not after 30, not when
    the pull token is gone. Only a person's new request made after the rejection (-RequestAgainUtc / -RequestAgainBy, the
    sit.settings row LicenceRequestAgain, ConvertFrom-SitLicenceRequestRow) asks again, and its answer clears the rejection.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName,
          [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$TenantId, [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$InstallId,
          [string]$Version = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$BaseUrl = 'https://invardia.com',
          [datetime]$NowUtc = [datetime]::UtcNow, [scriptblock]$Http, [scriptblock]$Audit = { param($Action, $Details, $More) },
          [Nullable[datetime]]$RequestAgainUtc = $null, [string]$RequestAgainBy = '')
    if (-not $Http) {
        $Http = {
            param($Method, $Uri, $Headers, $Body)
            $p = @{ Method = $Method; Uri = $Uri; Headers = $Headers; SkipHttpErrorCheck = $true; TimeoutSec = 60; ErrorAction = 'Stop' }
            if ($null -ne $Body) { $p.Body = $Body; $p.ContentType = 'application/json' }
            try { $r = Invoke-WebRequest @p } catch { return [pscustomobject]@{ StatusCode = 0; Content = ''; RetryAfter = $null } }
            # the header as sent (delay-seconds or an HTTP-date, UPDATE-RETRY-AFTER-1); read by ConvertFrom-SitRetryAfter
            [pscustomobject]@{ StatusCode = [int]$r.StatusCode; Content = $(if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }); RetryAfter = (Get-SitAnswerRetryAfter $r) }
        }
    }
    $TenantId = $TenantId.ToLowerInvariant()
    # 1. a real key = nothing to claim (the internal install; a customer that claimed already) - never claimed twice
    $key = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim() } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }
    $hasKey = [bool]($key -and $key -ne 'not-issued'); $key = $null
    # 1.2.31 (p): with the key the install still asks for a RENEWED or RE-ISSUED licence when one is due (never claims again)
    if ($hasKey) { return (Invoke-SitLicenceRenewal -Account $Account -VaultName $VaultName -TenantId $TenantId -InstallId $InstallId -Version $Version -Auth $Auth -BaseUrl $BaseUrl -NowUtc $NowUtc -Http $Http -Audit $Audit -RequestAgainUtc $RequestAgainUtc -RequestAgainBy $RequestAgainBy) }
    $sb = Get-SitBlob -Account $Account -Container releases -Name $script:SitLicenceStateBlob -Auth $Auth
    $st = if ($sb -and "$($sb.Content)".Trim()) { "$($sb.Content)" | ConvertFrom-Json -AsHashtable } else { @{} }
    $st.Remove('pullToken')   # never in the state blob: the token lives in the vault only
    # the pull token: its own secret in the install's vault (one scoped right), 'none' = no token
    $tokName = 'invardia-licence-pull-token'
    $getTok = { $v = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name $tokName -Auth $Auth)".Trim() } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }; if ($v -in 'not-issued', 'none') { '' } else { $v } }
    $setTok = { param($v) $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/$tokName`?api-version=7.4" -Resource KeyVault -Auth $Auth -Body @{ value = $(if ($v) { $v } else { 'none' }); contentType = 'text/plain'; tags = @{ purpose = 'the licence request pull token (UPLINK)' } } }
    $save = { Set-SitBlob -Account $Account -Container releases -Name $script:SitLicenceStateBlob -Content ($st | ConvertTo-Json -Depth 4) -ContentType 'application/json' -Auth $Auth | Out-Null }
    # a time in the state (ConvertFrom-Json may already have made it a DateTime) -> UTC, or $null
    $at = { param($k) if (-not ($st.Contains($k) -and "$($st[$k])")) { return $null }; $v = $st[$k]; if ($v -is [datetime]) { return $v.ToUniversalTime() }; [datetime]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
    $iso = { param($d) $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

    # 2. the licence: already here, or knock / pull
    $lic = Read-SitLicenceText -VaultName $VaultName -Account $Account -Auth $Auth -Channel 'pro'
    if (-not ($lic.Trim() -and $lic.Trim() -ne 'not-issued')) {
        # A-R2 (lane l39d): a back-off a 1.2.37 updater stored uncapped is clamped to now + 24 h and saved, so it ends
        if (Limit-SitStoredBackoff -State $st -Key 'retryAfterUtc' -NowUtc $NowUtc) { & $save; Write-SitLog "licence: the stored back-off was further than 24 h away - asked again at $($st['retryAfterUtc']) at the latest" WARN }
        $wait = & $at 'retryAfterUtc'
        if ($wait -and $NowUtc -lt $wait) {
            # a refused request is asked again after 1 h - and AT ONCE after a validation 422 when Invardia's back office has a
            # new version since (Invardia ruling 2026-12-05: the refusal may be fixed on their side)
            if ("$($st['refusedKind'])" -ne 'validation' -or -not "$($st['refusedBoVersion'])") { return 'waiting' }
            $bo = Get-SitBackOfficeVersion -BaseUrl $BaseUrl -Http $Http
            if (-not $bo -or $bo -eq "$($st['refusedBoVersion'])") { return 'waiting' }
            Write-SitLog "licence: Invardia's back office is $bo now ($($st['refusedBoVersion']) refused the request as invalid) - asking again at once" OK
            $st.Remove('retryAfterUtc')
        }
        $knocked = & $at 'knockedUtc'; $rejected = & $at 'rejectedUtc'
        $pullTok = & $getTok
        # LICENCE-REQUEST (1.2.48): a rejection holds until a PERSON asks again after it - never by time (the old 7 days),
        # never by the 30-day re-knock, never because the pull token is gone
        $askedAgain = $false
        if ("$($st['status'])" -eq 'Rejected') {
            if (-not (Test-SitLicenceAskedAgain -RejectedUtc $rejected -RequestUtc $RequestAgainUtc)) { return 'rejected' }
            $askedAgain = $true
            Write-SitLog "licence: $(if ($RequestAgainBy) { $RequestAgainBy } else { 'a person' }) asked again at $(& $iso ([datetime]$RequestAgainUtc)) after the rejection - the licence is requested again" OK
        }
        $needKnock = $askedAgain -or -not $pullTok -or -not $knocked -or ($NowUtc - $knocked).TotalDays -ge 30
        if ($needKnock) {
            $body = @{ product = 'scheduleit'; version = $Version; tenantId = $TenantId; installId = $InstallId.ToLowerInvariant(); edition = 'pro-single-tenant' } | ConvertTo-Json -Compress   # Invardia's catalogue edition id (Invardia 2026-12-05); the internal model stays pro/community
            # UPDATE-RETRY-AFTER-1: 503 / 429 waited through (Retry-After); not asked at all when Invardia said busy earlier
            $ia = Invoke-SitInvardiaCall -What 'the licence request' -Call { & $Http 'POST' "$BaseUrl/api/licence-requests" @{} $body }
            $r = $ia.Response
            if (-not $r) { Write-SitLog "licence: waiting - $($ia.Why)" WARN; return 'waiting' }
            if ($r.StatusCode -eq 202 -or $r.StatusCode -eq 200) {
                $a = $r.Content | ConvertFrom-Json
                & $setTok "$($a.pullToken)"; $pullTok = "$($a.pullToken)"   # the token into the vault first, never the state
                $st = @{ requestId = "$($a.requestId)"; status = "$($a.status)"; knockedUtc = (& $iso $NowUtc)
                    nextPollUtc = (& $iso $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { 1800 }))) }
                & $save
                & $Audit 'licence.request' "ScheduleIT Pro asked Invardia for its licence (request $($a.requestId)); the owner approves it"
                Write-SitLog "licence: requested at Invardia (request $($a.requestId), $($a.status)) - waiting for the approval" OK
                if ("$($a.status)" -ne 'Approved') { return 'waiting' }
            } elseif ($r.StatusCode -in 429, 503) {
                # still busy after the retries: backed off for the Retry-After it named (both forms), at least 60 s, at most 24 h
                $st.retryAfterUtc = & $iso $NowUtc.AddSeconds((Get-SitLicenceBackoffSec -Value (Get-SitAnswerRetryAfter $r) -NowUtc $NowUtc)); & $save
                Write-SitLog (ConvertTo-SitUplinkError request $r.StatusCode $r.Content) WARN; return 'waiting'
            } elseif ($r.StatusCode -eq 422) {
                # Invardia ruling 2026-12-05: a 422 never backs off 24 h - asked again after 1 h, and at once after a VALIDATION
                # 422 (error invalid) when the back office's version has changed since (its version recorded now)
                $ej = try { "$($r.Content)" | ConvertFrom-Json } catch { $null }
                $kind = if ($ej -and $ej.PSObject.Properties['error'] -and "$($ej.error)" -eq 'invalid') { 'validation' } else { 'other' }
                $st.retryAfterUtc = & $iso $NowUtc.AddHours(1); $st.refusedKind = $kind; $st.refusedUtc = & $iso $NowUtc
                $st.refusedBoVersion = $(if ($kind -eq 'validation') { Get-SitBackOfficeVersion -BaseUrl $BaseUrl -Http $Http } else { '' })
                & $save
                $why = ConvertTo-SitUplinkError request 422 $r.Content
                Write-SitLog "licence: $why - asked again in 1 h$(if ($kind -eq 'validation') { ", or at once when Invardia's back office changes$(if ($st.refusedBoVersion) { " (now $($st.refusedBoVersion))" })" })" WARN
                throw $why
            } else { throw (ConvertTo-SitUplinkError request $r.StatusCode $r.Content) }
        } else {
            $next = & $at 'nextPollUtc'
            if ($next -and $NowUtc -lt $next) { return 'waiting' }
        }
        $ia = Invoke-SitInvardiaCall -What 'the licence pull' -Call { & $Http 'POST' "$BaseUrl/api/licence-requests/pull" @{ 'X-Invardia-Pull-Token' = $pullTok } '{}' }
        $r = $ia.Response; $pullTok = $null
        if (-not $r) { Write-SitLog "licence: waiting - $($ia.Why)" WARN; return 'waiting' }
        if ($r.StatusCode -eq 401) { & $setTok ''; & $save; Write-SitLog 'licence: the request is no longer known at Invardia - asked again on the next run' WARN; return 'waiting' }
        if ($r.StatusCode -in 0, 429, 503 -or $r.StatusCode -ge 500) { Write-SitLog (ConvertTo-SitUplinkError pull $r.StatusCode $r.Content) WARN; return 'waiting' }
        if ($r.StatusCode -ne 200) { throw (ConvertTo-SitUplinkError pull $r.StatusCode $r.Content) }
        $a = $r.Content | ConvertFrom-Json
        switch ("$($a.status)") {
            'Pending' { $st.status = 'Pending'; $st.nextPollUtc = & $iso $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { 1800 })); & $save; return 'waiting' }
            'Rejected' { $st.status = 'Rejected'; $st.rejectedUtc = & $iso $NowUtc; & $save; & $Audit 'licence.reject' "Invardia rejected the licence request$(if ($a.PSObject.Properties['reason']) { ": $($a.reason)" })" @{ Target = 'licence|scheduleit'; Outcome = 'refused' }; Write-SitLog "licence: Invardia rejected the request$(if ($a.PSObject.Properties['reason']) { ": $($a.reason)" }) - never asked again by itself; a person's new request asks again (contact Invardia)" WARN; return 'rejected' }
            'Approved' {
                # approved while the signer has not delivered yet (signing: true, no licence object - three customer installs,
                # 2026-12-06 01:30): WAITING, polled again at pollAfterSeconds - never a failed run (as PIM does)
                $b64 = if ($a.PSObject.Properties['licence'] -and $a.licence -and $a.licence.PSObject.Properties['contentBase64']) { "$($a.licence.contentBase64)".Trim() } else { '' }
                if (-not $b64) {
                    $st.status = 'Signing'; $st.nextPollUtc = & $iso $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { 300 })); & $save
                    Write-SitLog "licence: approved - the licence is being signed; asked again at $($st.nextPollUtc)" OK
                    return 'waiting'
                }
                $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
                if ($a.licence.PSObject.Properties['sha256'] -and "$($a.licence.sha256)" -match '^[0-9a-fA-F]{64}$') {
                    $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text)))
                    if ($h -ne "$($a.licence.sha256)".ToUpperInvariant()) { throw 'the approved licence is not the bytes Invardia named (SHA-256) - not stored' }
                }
                # verified BEFORE it is stored: Invardia's signature, ScheduleIT, the REAL tenant, the dates
                $chk = ConvertFrom-SitLicence -Text $text -TenantId $TenantId -NowUtc $NowUtc
                if ("$($chk.Status)" -notin 'Valid', 'Grace') { throw "the approved licence does not verify ($($chk.Status): $($chk.Reason)) - not stored" }
                # into the install's own vault (its secret-scoped right), read back; then the pull token is cleared
                $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/invardia-licence?api-version=7.4" -Resource KeyVault -Auth $Auth `
                    -Body @{ value = $text; contentType = 'text/plain'; tags = @{ purpose = 'Invardia licence file (sitlicense), sent with every manifest pull'; state = 'approved' } }
                if ((Read-SitLicenceText -VaultName $VaultName -Auth $Auth) -cne $text) { throw 'the approved licence did not read back from the install''s vault - asked again on the next run' }
                & $setTok ''
                $st.status = 'Approved'; $st.approvedUtc = & $iso $NowUtc; & $save
                & $Audit 'licence.install' "the signed licence $($chk.LicenceId) is stored ($($chk.Sku), valid to $("$($chk.ValidTo)"))"
                Write-SitLog "licence: approved - the signed licence $($chk.LicenceId) is stored" OK
                $lic = $text
            }
            default { throw "Invardia's licence pull answered status '$($a.status)'" }
        }
    }

    # 3. the install key: claimed with the licence, stored in the install's own vault, read back - never logged
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($lic.Trim())))
    # a refused claim is asked again with a new licence at once, with the same licence once every 24 h (install review L4)
    $refusedAt = & $at 'claimRefusedUtc'
    if ("$($st['claimRefusedSha'])" -eq $sha -and $refusedAt -and ($NowUtc - $refusedAt).TotalHours -lt 24) { Write-SitLog "install key: the claim with this licence was refused ($($st['claimRefusedWhy'])) - asked again 24 h after the refusal" WARN; return 'waiting' }
    $body = @{ product = 'scheduleit'; tenantId = $TenantId; licence = $lic } | ConvertTo-Json -Compress
    $ia = Invoke-SitInvardiaCall -What 'the install key claim' -Call { & $Http 'POST' "$BaseUrl/api/install-keys/claim" @{} $body }
    $r = $ia.Response; $lic = $null; $body = $null
    if (-not $r) { Write-SitLog "install key: waiting - $($ia.Why)" WARN; return 'waiting' }
    if ($r.StatusCode -ne 201) {
        $why = ConvertTo-SitUplinkError claim $r.StatusCode $r.Content
        if ($r.StatusCode -in 403, 409, 422) { $st.claimRefusedSha = $sha; $st.claimRefusedWhy = $why; $st.claimRefusedUtc = & $iso $NowUtc; & $save }
        if ($r.StatusCode -in 0, 429 -or $r.StatusCode -ge 500) { Write-SitLog $why WARN; return 'waiting' }
        throw $why
    }
    $k = "$(($r.Content | ConvertFrom-Json).key)"
    if ($k -notmatch '^inv-[^\s]{8,}$') { $k = $null; throw 'Invardia''s claim answer holds no install key - nothing stored' }
    $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/invardia-install-key?api-version=7.4" -Resource KeyVault -Auth $Auth `
        -Body @{ value = $k; contentType = 'text/plain'; tags = @{ purpose = 'Invardia install key (X-Invardia-Install-Key)'; state = 'claimed' } }
    $back = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim() } catch { '' }
    $ok = $back -ceq $k; $k = $null; $back = $null
    if (-not $ok) { throw 'the install key was claimed but did not read back from the install''s vault - Invardia support resets it' }
    $st.claimedUtc = & $iso $NowUtc; $st.Remove('claimRefusedSha'); $st.Remove('claimRefusedWhy'); $st.Remove('claimRefusedUtc'); & $save
    & $Audit 'installkey.claim' 'the install key was claimed at Invardia and stored in the install''s own vault (not shown)'
    Write-SitLog 'install key: claimed and stored in the install''s own vault - the Pro channel from this run on' OK
    'claimed'
}

# ---- 1.2.31 (p): the licence's renewal and re-issue (2026-12-07: a customer install's re-issued Pro Business licence never arrived) --
# Before 1.2.31 the knock returned 'has-key' at once once the install key was claimed, so the updater never asked Invardia
# again: no renewal before the end, no re-issued (superseded / upgraded) licence. Invardia's contract (licencerequests.ts,
# framework 12.6b / CR8 B2): a knock that names its licence (currentLicenceId) and PROVES it holds it (the id and the SHA-256
# of the licence file it keeps, currentLicenceSha256) gets the newest licence that supersedes it, or a licence that ends later
# (a renewal), approved automatically - no owner mail. 1.2.32 (r): since Invardia 1.0.1661 a proven knock whose licence is
# already the newest valid one is answered 200 { status: 'current', licenceId } - no request, no mail, never a second licence -
# so the install also knocks once a day as a safety check (nothing stored on 'current', the time recorded in
# releases/licence-request.json licenceCheckedUtc). The uplink heartbeat's answer names a re-issue (supersededBy, uplink.ts): the
# watcher leaves it for the updater (it may not write releases/), the updater records it in releases/licence-request.json.
$script:SitSupersededHintBlob = 'uplink/licence-superseded.json'   # in the logs container: the watcher writes, the updater reads
$script:SitGuidPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
function ConvertFrom-SitUplinkSupersededBy {
    <# Pure. The licence id in an uplink report answer's supersededBy (uplink.ts: 202 { supersededBy: <licenceId>, ... }) -
       a lower-case GUID, else '' (no answer, not JSON, another shape, anything that is not one GUID). #>
    param([AllowNull()]$Body)
    try {
        $j = if ($null -eq $Body) { $null } elseif ($Body -is [string]) { if ("$Body".Trim()) { $Body | ConvertFrom-Json -ErrorAction Stop } else { $null } } else { $Body }
        if ($null -eq $j) { return '' }
        $v = if ($j -is [System.Collections.IDictionary]) { $j['supersededBy'] } elseif ($j.PSObject.Properties['supersededBy']) { $j.supersededBy } else { $null }
        if ($v -isnot [string]) { return '' }
        $v = $v.Trim().ToLowerInvariant()
        if ($v -match $script:SitGuidPattern) { $v } else { '' }
    } catch { '' }
}
function Get-SitLicenceFileSha256 {
    <# Pure. The proof of possession's hash (CR8 B2): SHA-256, 64 lower-case hex, of the licence file as the install keeps it -
       UTF-8, a leading byte-order mark left out, trimmed (Invardia accepts that form next to the raw bytes'). '' = no text. #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    $t = "$Text".TrimStart([char]0xFEFF).Trim()
    if (-not $t) { return '' }
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($t))).ToLowerInvariant()
}
function ConvertTo-SitKnockEdition {
    <# Pure. The catalogue edition a knock names for the licence the install holds (validateLicenceRequest takes a paid catalogue
       id): sku Pro -> pro-single-tenant, Pro-Business -> pro-business, Pro-MSP -> pro-msp; anything else (a 60-day trial, a
       design-partner sku) -> pro-single-tenant. It decides only what the owner sees when no newer licence exists. #>
    param([AllowEmptyString()][AllowNull()][string]$Sku)
    switch -Regex ("$Sku".Trim().ToLowerInvariant()) { '^pro-business$' { 'pro-business' } '^pro-msp$' { 'pro-msp' } default { 'pro-single-tenant' } }
}
function Get-SitLicenceRenewalDue {
    <# Pure. Does an install that holds its install key knock again this run? -> { Action = none | wait | knock | pull; Reason =
       superseded | renewal | daily | ''; Why }.
         a licence that cannot prove anything (no verified id, another tenant / product) -> none
         Reason superseded: the state's supersededBy (the uplink's word) is a licence id other than the stored one
         Reason renewal:    the stored licence ends within 30 days, or is in grace / expired
         Reason daily:      neither (1.2.32 (r), the daily safety check): knocked when the last knock AND the last 'current'
                            answer (licenceCheckedUtc) are 24 h old or more, else none - Invardia answers a proven knock with
                            nothing newer as 'current' (no request, no owner mail), so it never reaches the owner
         a request open at Invardia (Pending / Signing, its pull token held, knocked < 30 days ago) -> pulled at its poll time
                  with its OWN token, whatever the reason now (review round 2 M-a: a new knock would replace the request and
                  its token, so an approval of the old one could never be collected) - as the first-claim path
         a back-off after a refusal (422 / 429) -> wait until renewRetryAfterUtc
         rejected -> LICENCE-REQUEST (1.2.48): NEVER asked again by itself, whatever the reason (renewal, superseded, daily) or
                  the time since - only a person's new request made after the rejection (-RequestAgainUtc, Test-SitLicenceAskedAgain)
                  knocks again, at once (Why 'asked again'; a back-off still holds it). Any other knock within 24 h -> wait.
                  No exception for a NEW supersededBy (review round 2: the note's blob is writable by servers and package
                  runners, so a forged note must cause at most one proven knock a day) #>
    param($Licence, [hashtable]$State = @{}, [datetime]$NowUtc = [datetime]::UtcNow, [bool]$HasPullToken = $false, $RequestAgainUtc = $null)
    $NowUtc = $NowUtc.ToUniversalTime()
    $o = { param($a, $r, $w) [pscustomobject]@{ Action = $a; Reason = $r; Why = $w } }
    $at = { param($k) if (-not ($State.Contains($k) -and "$($State[$k])")) { return $null }; $v = $State[$k]; if ($v -is [datetime]) { return $v.ToUniversalTime() }; try { [datetime]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) } catch { $null } }
    $id = if ($Licence) { "$($Licence.LicenceId)".ToLowerInvariant() } else { '' }
    if (-not $Licence -or "$($Licence.Status)" -notin 'Valid', 'Grace', 'Expired' -or $id -notmatch $script:SitGuidPattern) { return (& $o 'none' '' 'no verified licence of this tenant to renew') }
    $status = "$($State['renewStatus'])"
    $knocked = & $at 'renewKnockedUtc'
    if ($HasPullToken -and $status -in 'Pending', 'Signing' -and $knocked -and ($NowUtc - $knocked).TotalDays -lt 30) {
        $pr = "$($State['renewReason'])"
        $next = & $at 'renewNextPollUtc'
        if ($next -and $NowUtc -lt $next) { return (& $o 'wait' $pr 'poll') }
        return (& $o 'pull' $pr 'a request is open at Invardia')
    }
    $hint = "$($State['supersededBy'])".ToLowerInvariant()
    $to = if ($Licence.ValidTo) { ([datetime]$Licence.ValidTo).ToUniversalTime() } else { $null }
    $reason = if ($hint -match $script:SitGuidPattern -and $hint -ne $id) { 'superseded' }
              elseif ("$($Licence.Status)" -in 'Grace', 'Expired' -or ($to -and $to -le $NowUtc.AddDays(30))) { 'renewal' } else { 'daily' }
    # A-R2 (lane l39d): the caller (Invoke-SitLicenceRenewal) clamps a stored back-off to now + 24 h and SAVES it first
    # (Limit-SitStoredBackoff) - a clamp made only here would move with the clock and never end
    $retry = & $at 'renewRetryAfterUtc'
    if ($retry -and $NowUtc -lt $retry) { return (& $o 'wait' $reason 'backoff') }
    if ($status -eq 'Rejected') {
        if (-not (Test-SitLicenceAskedAgain -RejectedUtc (& $at 'renewRejectedUtc') -RequestUtc $RequestAgainUtc)) { return (& $o 'wait' $reason 'rejected') }
        # a person asked after the rejection: at once - but a knock or a failed check made SINCE that request still holds the
        # next one for 24 h (at most one knock a day per request, whatever Invardia answers)
        $q = ([datetime]$RequestAgainUtc).ToUniversalTime()
        $since = @($knocked, (& $at 'licenceCheckAttemptUtc') | Where-Object { $_ -and $_ -gt $q } | Sort-Object -Descending)[0]
        if ($since -and ($NowUtc - $since).TotalHours -lt 24) { return (& $o 'wait' $reason 'asked within 24 h') }
        return (& $o 'knock' $reason 'asked again')
    }
    if ($reason -eq 'daily') {
        # 1.2.32 (r): the daily safety check - Invardia answers a proven knock whose licence is the newest valid one with
        # 'current' (no request, no mail, never a second licence), so a knock at most once per 24 h is safe. The last knock or
        # check within 24 h = nothing to do (the old 'has-key').
        # review round 1 (1.2.32, B1): a daily check that was refused or failed (licenceCheckAttemptUtc, any answer) counts too,
        # so the daily check is at most one knock per 24 h whatever Invardia answers
        $checked = & $at 'licenceCheckedUtc'
        $tried = & $at 'licenceCheckAttemptUtc'
        $last = @($knocked, $checked, $tried | Where-Object { $_ } | Sort-Object -Descending)[0]
        if ($last -and ($NowUtc - $last).TotalHours -lt 24) { return (& $o 'none' '' "checked within 24 h; the licence is valid until $(if ($to) { $to.ToString('yyyy-MM-dd') }) and not re-issued") }
    }
    if ($knocked -and ($NowUtc - $knocked).TotalHours -lt 24) { return (& $o 'wait' $reason 'asked within 24 h') }
    & $o 'knock' $reason $(switch ($reason) { 'superseded' { "Invardia re-issued the licence as $hint" } 'renewal' { "the licence ends $(if ($to) { $to.ToString('yyyy-MM-dd') })" } default { 'the daily licence check' } })
}
function Read-SitSupersededHint {
    <# The watcher's note of the uplink answer's supersededBy (logs/uplink/licence-superseded.json { supersededBy, licenceId,
       seenUtc }): the id when it is a GUID and was seen within the last 3 h (the watcher sends a heartbeat every hour) and not
       later than now + 5 min (a note dated in the future is not believed), else ''. The note is NOT trusted: the logs
       container is writable by servers and package runners, so it only ever leads to a proven knock (at most one a day,
       Get-SitLicenceRenewalDue) and every delivered licence is verified in full.
       Never throws: a note that cannot be read = none (the next knock that is due still names the licence). #>
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow)
    try {
        $b = Get-SitBlob -Account $Account -Container logs -Name $script:SitSupersededHintBlob -Auth $Auth
        if (-not $b -or -not "$($b.Content)".Trim()) { return '' }
        $j = "$($b.Content)" | ConvertFrom-Json -AsHashtable
        $id = ConvertFrom-SitUplinkSupersededBy -Body $j
        $seen = $j['seenUtc']; $seen = if ($seen -is [datetime]) { $seen.ToUniversalTime() } else { [datetime]::Parse("$seen", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
        $now = $NowUtc.ToUniversalTime()
        if ($id -and $seen -le $now.AddMinutes(5) -and ($now - $seen).TotalHours -le 3) { $id } else { '' }
    } catch { '' }
}
function Save-SitSupersededHint {
    <# The watcher: the uplink answer named a licence that supersedes the installed one - noted for the updater (non-secret:
       two licence ids and a time), in the logs container the watcher may write. -> $true when written. #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$SupersededBy, [AllowEmptyString()][string]$LicenceId = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow)
    if ($SupersededBy -notmatch $script:SitGuidPattern) { return $false }
    $c = [ordered]@{ supersededBy = $SupersededBy.ToLowerInvariant(); licenceId = "$LicenceId".ToLowerInvariant(); seenUtc = $NowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } | ConvertTo-Json -Compress
    Set-SitBlob -Account $Account -Container logs -Name $script:SitSupersededHintBlob -Content $c -ContentType 'application/json' -Auth $Auth | Out-Null
    $true
}
function Invoke-SitLicenceRenewal {
    <#
    .SYNOPSIS
    1.2.31 (p), from Invoke-SitLicenceKnock once the install key is held: asks Invardia for a renewed or re-issued licence WHEN
    ONE IS DUE (Get-SitLicenceRenewalDue), pulls it with the pull token, verifies it exactly like the first one and stores it in
    invardia-licence (the same secret). The install key is never claimed again. Returns
      has-key            nothing due (the old answer: nothing sent)
      pending            asked / waiting for Invardia (the stored licence stays and works)
      rejected           Invardia rejected the request (never asked again by itself - only a person's new request, LICENCE-REQUEST 1.2.48)
      no newer licence   Invardia delivered nothing newer than the stored licence (nothing stored)
      current            1.2.32 (r): Invardia says the stored licence is the newest valid one (nothing stored, the check's time
                         recorded); 'current mismatch' when the answer names another licence id (WARN, nothing stored);
                         a 'current' answer to a renewal knock (the licence ends within 30 days / grace) is a WARN
      check failed       1.2.32 review round 1: the DAILY check was refused or failed (any non-2xx answer) - WARN, the attempt
                         recorded, asked again in 24 h; never a throw (the stored licence is valid)
      renewed <old>-><new> / superseded <old>-><new>   the new licence is stored; the caller publishes the edition again
    Throws (the stored licence kept) on a licence that does not verify, a 422 (asked again after 1 h, at once when Invardia's
    back office changed), and an answer it does not know.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName, [Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$InstallId,
          [string]$Version = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$BaseUrl = 'https://invardia.com', [datetime]$NowUtc = [datetime]::UtcNow,
          [Parameter(Mandatory)][scriptblock]$Http, [scriptblock]$Audit = { param($Action, $Details, $More) },
          [Nullable[datetime]]$RequestAgainUtc = $null, [string]$RequestAgainBy = '')
    $TenantId = $TenantId.ToLowerInvariant()
    $lic = Read-SitLicenceText -VaultName $VaultName -Account $Account -Auth $Auth -Channel 'pro'
    if (-not ($lic.Trim() -and $lic.Trim() -ne 'not-issued')) { return 'has-key' }   # nothing held = nothing to prove with
    $cur = ConvertFrom-SitLicence -Text $lic -TenantId $TenantId -NowUtc $NowUtc
    $curId = "$($cur.LicenceId)".ToLowerInvariant()
    $sb = Get-SitBlob -Account $Account -Container releases -Name $script:SitLicenceStateBlob -Auth $Auth
    $st = if ($sb -and "$($sb.Content)".Trim()) { "$($sb.Content)" | ConvertFrom-Json -AsHashtable } else { @{} }
    $st.Remove('pullToken')
    $tokName = 'invardia-licence-pull-token'
    $getTok = { $v = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name $tokName -Auth $Auth)".Trim() } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }; if ($v -in 'not-issued', 'none') { '' } else { $v } }
    $setTok = { param($v) $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/$tokName`?api-version=7.4" -Resource KeyVault -Auth $Auth -Body @{ value = $(if ($v) { $v } else { 'none' }); contentType = 'text/plain'; tags = @{ purpose = 'the licence request pull token (UPLINK)' } } }
    $save = { Set-SitBlob -Account $Account -Container releases -Name $script:SitLicenceStateBlob -Content ($st | ConvertTo-Json -Depth 4) -ContentType 'application/json' -Auth $Auth | Out-Null }
    $iso = { param($d) $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $poll = { param($a, [int]$def) $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { $def })) }
    # the watcher's note of the uplink's supersededBy -> recorded in the state (non-secret); cleared once it IS the stored licence
    $hint = Read-SitSupersededHint -Account $Account -Auth $Auth -NowUtc $NowUtc
    if ($hint -and $hint -ne $curId -and $hint -ne "$($st['supersededBy'])") {
        $st.supersededBy = $hint; $st.supersededSeenUtc = & $iso $NowUtc
        if ($hint -ne "$($st['supersededNotedId'])") { $st.supersededNotedId = $hint; Write-SitLog "licence: Invardia says the licence $curId was re-issued as $hint - asked for when due (at most once a day)" OK }
        & $save
    }
    if ("$($st['supersededBy'])" -and "$($st['supersededBy'])" -eq $curId) { $st.Remove('supersededBy'); $st.Remove('supersededSeenUtc'); & $save }
    # review round 2: the recorded supersededBy is cleared after EVERY answer that is not a stored licence (Pending, Rejected,
    # no newer licence, refused) - a forged note never keeps a reason alive; a genuine one is noted again by the next heartbeat
    $clearHint = { $st.Remove('supersededBy'); $st.Remove('supersededSeenUtc') }
    $hasTok = [bool](& $getTok)
    # A-R2 (lane l39d): a renewal back-off a 1.2.37 updater stored uncapped is clamped to now + 24 h and saved, so it ends
    if (Limit-SitStoredBackoff -State $st -Key 'renewRetryAfterUtc' -NowUtc $NowUtc) { & $save; Write-SitLog "licence: the stored renewal back-off was further than 24 h away - asked again at $($st['renewRetryAfterUtc']) at the latest" WARN }
    $due = Get-SitLicenceRenewalDue -Licence $cur -State $st -NowUtc $NowUtc -HasPullToken $hasTok -RequestAgainUtc $RequestAgainUtc
    $what = switch ($due.Reason) { 'superseded' { "the re-issued licence$(if ("$($st['supersededBy'])") { " $($st['supersededBy'])" })" } 'daily' { 'a newer licence (the daily check)' } default { 'a renewed licence' } }
    if ($due.Action -eq 'wait' -and $due.Why -eq 'backoff' -and "$($st['renewRefusedKind'])" -eq 'validation' -and "$($st['renewRefusedBoVersion'])") {
        # as the first knock (Invardia ruling 2026-12-05): a validation 422 is asked again at once when the back office changed
        $bo = Get-SitBackOfficeVersion -BaseUrl $BaseUrl -Http $Http
        if ($bo -and $bo -ne "$($st['renewRefusedBoVersion'])") {
            Write-SitLog "licence: Invardia's back office is $bo now ($($st['renewRefusedBoVersion']) refused the renewal request as invalid) - asking again at once" OK
            $st.Remove('renewRetryAfterUtc'); $due = Get-SitLicenceRenewalDue -Licence $cur -State $st -NowUtc $NowUtc -HasPullToken $hasTok -RequestAgainUtc $RequestAgainUtc
        }
    }
    switch ($due.Action) {
        'none' { return 'has-key' }
        'wait' { return $(if ($due.Why -eq 'rejected') { 'rejected' } elseif ("$($st['renewStatus'])" -eq 'NoNewer') { 'no newer licence' } else { 'pending' }) }
    }
    if ($due.Why -eq 'asked again') { Write-SitLog "licence: $(if ($RequestAgainBy) { $RequestAgainBy } else { 'a person' }) asked again at $(& $iso ([datetime]$RequestAgainUtc)) after the rejection - $what is requested again" OK }
    if ($due.Action -eq 'knock') {
        # the proof of possession (CR8 B2): the stored licence's id AND the SHA-256 of its file; its end (renewalFor's "ends later")
        $body = [ordered]@{ product = 'scheduleit'; version = $Version; tenantId = $TenantId; installId = $InstallId.ToLowerInvariant(); edition = (ConvertTo-SitKnockEdition $cur.Sku)
            currentLicenceId = $curId; currentValidTo = ([datetime]$cur.ValidTo).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture); currentLicenceSha256 = (Get-SitLicenceFileSha256 $lic) } | ConvertTo-Json -Compress
        # UPDATE-RETRY-AFTER-1: 503 / 429 waited through; not asked when Invardia said busy earlier in this run (asked next run)
        $ia = Invoke-SitInvardiaCall -What 'the licence renewal request' -Call { & $Http 'POST' "$BaseUrl/api/licence-requests" @{} $body }
        $r = $ia.Response
        if (-not $r) { Write-SitLog "licence: waiting - $($ia.Why); the licence $curId stays" WARN; return 'pending' }
        if ($r.StatusCode -eq 202 -or $r.StatusCode -eq 200) {
            $a = $r.Content | ConvertFrom-Json
            if ("$($a.status)" -eq 'current') {
                # 1.2.32 (r): Invardia says the proven licence is already the newest valid one - no request was made, nothing is
                # stored, no pull token. The time is recorded (the 24 h limit), the recorded supersededBy cleared as after any
                # answer that stores nothing. An answer naming ANOTHER licence id is an error: WARN, nothing stored.
                $cid = "$($a.licenceId)".Trim().ToLowerInvariant()
                foreach ($k in 'renewRetryAfterUtc', 'renewRefusedKind', 'renewRefusedBoVersion', 'renewRefusedUtc') { $st.Remove($k) }
                $st.renewKnockedUtc = & $iso $NowUtc; $st.renewReason = $due.Reason
                & $clearHint
                if ($cid -ne $curId) {
                    $st.renewStatus = 'CurrentMismatch'; & $save
                    Write-SitLog "licence: Invardia answered 'current' for the licence '$cid', but the stored licence is $curId - nothing stored; asked again in 24 h" WARN
                    return 'current mismatch'
                }
                $st.renewStatus = 'Current'; $st.licenceCheckedUtc = & $iso $NowUtc; & $save
                if ($due.Reason -eq 'renewal') {
                    # review round 1 (1.2.32, B2): the licence ends within 30 days or is in grace / expired and nothing newer
                    # exists - said as a WARN, so the install never walks silently into grace (the knock body is unchanged)
                    $end = if ($cur.ValidTo) { ([datetime]$cur.ValidTo).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { 'unknown' }
                    Write-SitLog "licence: Invardia says no newer licence exists; the licence ends $end ($curId, $($cur.Status)) - renew it with Invardia; checked again in 24 h" WARN
                    return 'current'
                }
                Write-SitLog "licence: Invardia says the licence $curId is the newest valid one ($($due.Why)) - nothing stored; checked again in 24 h" OK
                return 'current'
            }
            if (-not "$($a.pullToken)") { Write-SitLog "licence: Invardia answered the renewal request without a pull token ($($a.status)) - asked again in 24 h" WARN; $st.renewKnockedUtc = & $iso $NowUtc; & $clearHint; & $save; return 'pending' }
            & $setTok "$($a.pullToken)"
            foreach ($k in 'renewRetryAfterUtc', 'renewRefusedKind', 'renewRefusedBoVersion', 'renewRefusedUtc', 'renewRejectedUtc') { $st.Remove($k) }
            $st.renewRequestId = "$($a.requestId)"; $st.renewStatus = "$($a.status)"; $st.renewReason = $due.Reason; $st.renewKnockedUtc = & $iso $NowUtc
            $st.renewNextPollUtc = & $iso (& $poll $a 1800)
            if ("$($a.status)" -ne 'Approved') { & $clearHint }
            & $save
            & $Audit 'licence.request' "ScheduleIT Pro asked Invardia for $what (request $($a.requestId), $($a.status); its licence $curId named and proven)"
            Write-SitLog "licence: asked Invardia for $what ($($due.Why); request $($a.requestId), $($a.status))" OK
            if ("$($a.status)" -ne 'Approved') { return 'pending' }
        } elseif ($due.Reason -eq 'daily') {
            # review round 1 (1.2.32, B1): a refused or failed DAILY check (429, 422, any other 4xx, 0 / 5xx) records its attempt
            # (licenceCheckAttemptUtc, read by Get-SitLicenceRenewalDue), logs a WARN and returns - never a throw: the stored
            # licence is valid and the update run must not fail. Asked again in 24 h whatever the answer (no 1 h retry). The
            # renewal / superseded knocks keep their own handling below.
            $st.licenceCheckAttemptUtc = & $iso $NowUtc; $st.renewReason = 'daily'; & $save
            Write-SitLog "licence: the daily licence check was not answered: $(ConvertTo-SitUplinkError request $r.StatusCode $r.Content) - the licence $curId stays valid and in use; checked again in 24 h" WARN
            return 'check failed'
        } elseif ($r.StatusCode -in 429, 503) {
            # still busy after the retries: backed off for the Retry-After it named (both forms), at least 60 s, at most 24 h
            $st.renewRetryAfterUtc = & $iso $NowUtc.AddSeconds((Get-SitLicenceBackoffSec -Value (Get-SitAnswerRetryAfter $r) -NowUtc $NowUtc)); & $save
            Write-SitLog "licence: $(ConvertTo-SitUplinkError request $r.StatusCode $r.Content) - the licence $curId stays" WARN; return 'pending'
        } elseif ($r.StatusCode -eq 422) {
            $ej = try { "$($r.Content)" | ConvertFrom-Json } catch { $null }
            $kind = if ($ej -and $ej.PSObject.Properties['error'] -and "$($ej.error)" -eq 'invalid') { 'validation' } else { 'other' }
            $st.renewRetryAfterUtc = & $iso $NowUtc.AddHours(1); $st.renewRefusedKind = $kind; $st.renewRefusedUtc = & $iso $NowUtc
            $st.renewRefusedBoVersion = $(if ($kind -eq 'validation') { Get-SitBackOfficeVersion -BaseUrl $BaseUrl -Http $Http } else { '' }); & $save
            $why = ConvertTo-SitUplinkError request 422 $r.Content
            Write-SitLog "licence: $why - asked again in 1 h; the licence $curId stays" WARN
            throw $why
        } elseif ($r.StatusCode -eq 0 -or $r.StatusCode -ge 500) {
            Write-SitLog "licence: $(ConvertTo-SitUplinkError request $r.StatusCode $r.Content) - the licence $curId stays" WARN; return 'pending'
        } else { throw (ConvertTo-SitUplinkError request $r.StatusCode $r.Content) }
    }
    # the pull: the request's pull token (the vault only), never logged
    $tok = & $getTok
    if (-not $tok) { $st.Remove('renewStatus'); & $save; return 'pending' }
    $ia = Invoke-SitInvardiaCall -What 'the licence renewal pull' -Call { & $Http 'POST' "$BaseUrl/api/licence-requests/pull" @{ 'X-Invardia-Pull-Token' = $tok } '{}' }
    $r = $ia.Response; $tok = $null
    if (-not $r) { Write-SitLog "licence: waiting - $($ia.Why); the licence $curId stays" WARN; return 'pending' }
    if ($r.StatusCode -eq 401) { & $setTok ''; $st.Remove('renewStatus'); & $save; Write-SitLog 'licence: the renewal request is no longer known at Invardia - asked again when due' WARN; return 'pending' }
    if ($r.StatusCode -in 0, 429 -or $r.StatusCode -ge 500) { Write-SitLog "licence: $(ConvertTo-SitUplinkError pull $r.StatusCode $r.Content) - the licence $curId stays" WARN; return 'pending' }
    if ($r.StatusCode -ne 200) { throw (ConvertTo-SitUplinkError pull $r.StatusCode $r.Content) }
    $a = $r.Content | ConvertFrom-Json
    switch ("$($a.status)") {
        'Pending' { $st.renewStatus = 'Pending'; $st.renewNextPollUtc = & $iso (& $poll $a 1800); & $clearHint; & $save; Write-SitLog "licence: $what is pending at Invardia - the licence $curId stays in use" OK; return 'pending' }
        'Rejected' {
            & $setTok ''; $st.renewStatus = 'Rejected'; $st.renewRejectedUtc = & $iso $NowUtc; & $clearHint; & $save
            Write-SitLog "licence: Invardia rejected the request for $what$(if ($a.PSObject.Properties['reason'] -and $a.reason) { ": $($a.reason)" }) - the licence $curId stays; never asked again by itself, a person's new request asks again (contact Invardia)" WARN
            return 'rejected'
        }
        'Approved' { }
        default { throw "Invardia's licence pull answered status '$($a.status)'" }
    }
    $b64 = if ($a.PSObject.Properties['licence'] -and $a.licence -and $a.licence.PSObject.Properties['contentBase64']) { "$($a.licence.contentBase64)".Trim() } else { '' }
    if (-not $b64) { $st.renewStatus = 'Signing'; $st.renewNextPollUtc = & $iso (& $poll $a 300); & $save; Write-SitLog "licence: $what is approved and being signed - asked again at $($st.renewNextPollUtc)" OK; return 'pending' }
    # every check BEFORE anything is stored; a refusal clears the token (the request is spent) and keeps the stored licence
    $refuse = { param($why) & $setTok ''; $st.renewStatus = 'Refused'; $st.renewRefusedWhy = $why; $st.renewRefusedUtc = & $iso $NowUtc; & $clearHint; & $save; throw "$why - not stored; the licence $curId stays" }
    $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
    if ($a.licence.PSObject.Properties['sha256'] -and "$($a.licence.sha256)" -match '^[0-9a-fA-F]{64}$') {
        $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text)))
        if ($h -ne "$($a.licence.sha256)".ToUpperInvariant()) { & $refuse 'the delivered licence is not the bytes Invardia named (SHA-256)' }
    }
    # verified exactly like the first licence: Invardia's signature, ScheduleIT, the REAL tenant, the dates, a Pro / trial sku
    $new = ConvertFrom-SitLicence -Text $text -TenantId $TenantId -NowUtc $NowUtc
    if ("$($new.Status)" -notin 'Valid', 'Grace') { & $refuse "the delivered licence does not verify ($($new.Status): $($new.Reason))" }
    if ("$($new.Sku)" -notmatch '^(?i)(pro|trial)(-.+)?$') { & $refuse "the delivered licence is a '$($new.Sku)' licence, not Pro" }
    $newId = "$($new.LicenceId)".ToLowerInvariant()
    $succ = "$($st['supersededBy'])".ToLowerInvariant()
    $isSuccessor = [bool]($succ -and $newId -eq $succ)
    $older = $cur.ValidTo -and $new.ValidTo -and ([datetime]$new.ValidTo) -lt ([datetime]$cur.ValidTo)
    if ($newId -eq $curId -or ($older -and -not $isSuccessor)) {
        & $setTok ''; $st.renewStatus = 'NoNewer'; & $clearHint; & $save
        Write-SitLog "licence: Invardia delivered no newer licence ($newId, valid to $(([datetime]$new.ValidTo).ToString('yyyy-MM-dd'))) - the licence $curId stays" WARN
        return 'no newer licence'
    }
    $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/invardia-licence?api-version=7.4" -Resource KeyVault -Auth $Auth `
        -Body @{ value = $text; contentType = 'text/plain'; tags = @{ purpose = 'Invardia licence file (sitlicense), sent with every manifest pull'; state = 'approved' } }
    if ((Read-SitLicenceText -VaultName $VaultName -Auth $Auth) -cne $text) { throw "the $(if ($isSuccessor) { 're-issued' } else { 'renewed' }) licence did not read back from the install's vault - asked again on the next run" }
    & $setTok ''
    $kind = if ($isSuccessor -or $due.Reason -eq 'superseded') { 'superseded' } else { 'renewed' }
    foreach ($k in 'supersededBy', 'supersededSeenUtc', 'renewStatus', 'renewNextPollUtc', 'renewRefusedWhy', 'renewRefusedUtc', 'renewKnockHint') { $st.Remove($k) }
    $st.renewedUtc = & $iso $NowUtc; $st.renewedFrom = $curId; $st.renewedTo = $newId; & $save
    & $Audit 'licence.install' "the signed licence $newId is stored ($($new.Sku), valid to $(([datetime]$new.ValidTo).ToString('yyyy-MM-dd'))); it replaces $curId ($kind)"
    Write-SitLog "licence: $kind $curId -> $newId ($($new.Sku), valid to $(([datetime]$new.ValidTo).ToString('yyyy-MM-dd'))) - stored; the edition is published again" OK
    "$kind $curId->$newId"
}
