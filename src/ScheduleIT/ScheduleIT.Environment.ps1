# ScheduleIT.Environment.ps1 -- the environment's name, as Invardia holds it (framework ENV-NAME-MASTER 8.14, MAIL-ENV
# 12.11a, MAIL-3, MAIL-1 footer; SIT-CUSTOMER-INSTALL-1 part F, 1.2.18). Dot-sourced by ScheduleIT.psm1.
#
#   * Invardia is the master of the name: the updater reads GET https://invardia.com/api/enrollments/environment with the
#     install key on its tick and keeps the answer in releases/environment.json (no secret). The last good answer stays
#     while Invardia cannot be reached; without an install key the install's own configured name is used.
#   * Names are never keys: nothing matches an install on its name - the tenant id is the identity.
#   * The heartbeat's EnvironmentName, the portal's header and every mail's subject, first line and footer use it.

$script:SitEnvironmentBlob = 'environment.json'

function ConvertFrom-SitEnvironmentAnswer {
    <# Pure. Invardia's answer { environmentId, environmentName, kind, handle, customer, managedBy, displayName } -> what is
       kept: Name (environmentName, else displayName), DisplayName, Handle, Kind, CustomerName, EnvironmentId, ReadUtc.
       An answer without a name is refused (the last good value stays). #>
    param([Parameter(Mandatory)]$Answer, [datetime]$NowUtc = [datetime]::UtcNow)
    $txt = { param($v, $max) $s = "$v".Trim() -replace '[\x00-\x1f\x7f]', ''; if ($s.Length -gt $max) { $s = $s.Substring(0, $max) }; $s }
    $name = & $txt $Answer.environmentName 80
    $disp = & $txt $Answer.displayName 80
    if (-not $name) { $name = $disp }
    if (-not $name) { throw 'the environment answer names no environment - the last good value stays' }
    $handle = if ("$($Answer.handle)" -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$') { "$($Answer.handle)" } else { '' }
    $cust = if ($Answer.customer -is [string]) { & $txt $Answer.customer 120 } elseif ($Answer.customer) { & $txt $Answer.customer.name 120 } else { '' }
    [ordered]@{ environmentId = (& $txt $Answer.environmentId 64); name = $name; displayName = $(if ($disp) { $disp } else { $name }); handle = $handle
        kind = (& $txt $Answer.kind 32); customerName = $cust; readUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}

function Get-SitInvardiaEnvironment {
    # GET /api/enrollments/environment with the install key (the same header as the consent call). Never logs the key.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [string]$BaseUrl = 'https://invardia.com')
    $r = Invoke-WebRequest -Method Get -Uri "$BaseUrl/api/enrollments/environment" -Headers @{ 'x-invardia-install-key' = $Key } -SkipHttpErrorCheck -TimeoutSec 30
    $code = [int]$r.StatusCode
    $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    if ($code -ne 200) { throw "environment HTTP $code $($text.Substring(0, [math]::Min(200, $text.Length)))" }
    $text | ConvertFrom-Json
}

function Update-SitEnvironmentCache {
    <# The updater's tick: reads Invardia's answer and keeps it in releases/environment.json. On any failure nothing is
       written - the last good value stays - and the failure is returned in plain words. #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Key, [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$BaseUrl = 'https://invardia.com', [datetime]$NowUtc = [datetime]::UtcNow)
    try { $e = ConvertFrom-SitEnvironmentAnswer -Answer (Get-SitInvardiaEnvironment -Key $Key -BaseUrl $BaseUrl) -NowUtc $NowUtc }
    catch { return [pscustomobject]@{ Updated = $false; Why = "the environment name was not read ($(("$($_.Exception.Message)" -split "`n")[0])) - the last good value stays" } }
    Set-SitBlob -Account $Account -Container releases -Name $script:SitEnvironmentBlob -Content ($e | ConvertTo-Json -Compress) -Auth $Auth | Out-Null
    [pscustomobject]@{ Updated = $true; Why = "environment: $($e.name)$(if ($e.handle) { " ($($e.handle))" })"; Environment = $e }
}

function Read-SitEnvironmentCache {
    # the kept answer, or $null (none yet / not readable)
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' })
    try { $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitEnvironmentBlob -Auth $Auth; if ($b -and $b.Content) { return ($b.Content | ConvertFrom-Json) } } catch { }
    $null
}

function Resolve-SitEnvironment {
    <# Pure. The name to show: Invardia's (the cache) when there is one, else the install's configured name. Returns
       { Name; DisplayName; Handle; CustomerName; Source }. The handle falls back to the configured name. #>
    param($Cache, [AllowEmptyString()][AllowNull()][string]$Configured)
    if ($Cache -and "$($Cache.name)".Trim()) {
        return [pscustomobject]@{ Name = "$($Cache.name)"; DisplayName = $(if ("$($Cache.displayName)") { "$($Cache.displayName)" } else { "$($Cache.name)" })
            Handle = $(if ("$($Cache.handle)") { "$($Cache.handle)" } else { "$Configured" }); CustomerName = "$($Cache.customerName)"; Source = 'Invardia'
            EnvironmentId = "$($Cache.environmentId)".Trim() }   # Invardia's id of this environment (UPLINK-CAUSES link; '' = not known)
    }
    [pscustomobject]@{ Name = "$Configured"; DisplayName = "$Configured"; Handle = "$Configured"; CustomerName = ''; Source = 'the configured name'; EnvironmentId = '' }
}

# UPLINK-CAUSES "Order and links" (framework 8.16; Invardia ruling 2026-12-11, lane l48j: ADD the link, KEEP our own): a
# customer failure mail links the customer's own environment page in Invardia's portal. The line's words are the shared
# wording SecurityInsight ships for the same link (the owner's wording, 2026-10-16) - no new customer-facing words.
$script:SitInvardiaPortalLink = @{ UrlFormat = 'https://portal.invardia.com/#/environments/{0}'; Text = 'See details and history:' }
function Get-SitInvardiaEnvironmentLink {
    <# Pure. https://portal.invardia.com/#/environments/<environmentId> for Invardia's environment id (a GUID, lower-cased);
       '' when the id is unknown or not a GUID - then the mail carries no such line (never a broken or a front-page link). #>
    param([AllowNull()][AllowEmptyString()][string]$EnvironmentId = '')
    $id = "$EnvironmentId".Trim()
    if ($id -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { return '' }
    $script:SitInvardiaPortalLink.UrlFormat -f $id.ToLowerInvariant()
}
function New-SitInvardiaLinkLine {
    <# Pure. The ONE HTML line of the Invardia environment link ("See details and history: <link>"), '' without a link. #>
    param([AllowNull()][AllowEmptyString()][string]$Url = '')
    if (-not "$Url".Trim()) { return '' }
    $u = [Net.WebUtility]::HtmlEncode("$Url".Trim())
    "<p style=""margin:8px 0 0 0"" data-sit-invardia-link>$([Net.WebUtility]::HtmlEncode($script:SitInvardiaPortalLink.Text)) <a href=""$u"">$u</a></p>"
}

$script:SitMailSeverity = @{ FAILED = 'Failed'; SILENT = 'Warning'; MISSED = 'Warning'; LATE = 'Warning'; AGENT = 'Warning'; DURATION = 'Warning'; SECURITY = 'Warning'; DOCS = 'Warning'; ACTION = 'Action needed'; DIGEST = ''; UNDELIVERED = 'Failed'; RESOLVED = 'Resolved' }
function Format-SitMail {
    <# Pure. EVERY ScheduleIT mail, in ONE place (framework MAIL-3 + MAIL-ENV + the MAIL-1 footer):
       subject  [<Environment>] <handle> - <severity word if relevant>: <what happened> [ScheduleIT]   (max 120 characters;
                only <what happened> is shortened, with ...; the handle is left out when it is the name itself)
       body     the first line names the environment (its handle, and its name when it differs) and the tenant;
                the footer names the environment, the tenant (name and id), ScheduleIT and its version, and the portal.
       -Kind: FAILED | SILENT | MISSED | LATE | AGENT | DURATION | SECURITY | DOCS -> Failed / Warning; ACTION -> Action
       needed; DIGEST -> none. -Environment: Resolve-SitEnvironment's answer. #>
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$What, [AllowEmptyString()][string]$Body = '', [ValidateSet('Text', 'HTML')][string]$BodyType = 'Text',
          [Parameter(Mandatory)]$Environment, [string]$TenantId = '', [string]$Version = '', [string]$PortalUrl = '')
    $sev = if ($script:SitMailSeverity.ContainsKey($Kind)) { $script:SitMailSeverity[$Kind] } else { '' }
    $name = if ("$($Environment.Name)".Trim()) { "$($Environment.Name)".Trim() } elseif ($TenantId) { "tenant $TenantId" } else { 'unknown environment' }
    $h = "$($Environment.Handle)".Trim()
    $head = "[$name] " + $(if ($h -and $h -ne $name) { "$h - " } else { '' }) + $(if ($sev) { "${sev}: " } else { '' })
    $tail = ' [ScheduleIT]'
    $w = ($What -replace '\s+', ' ').Trim()
    $room = 120 - $head.Length - $tail.Length
    if ($room -lt 4) { $room = 4 }
    if ($w.Length -gt $room) { $w = $w.Substring(0, $room - 3) + '...' }
    $subject = $head + $w + $tail
    $tenant = if ("$($Environment.CustomerName)".Trim() -and $TenantId) { "$($Environment.CustomerName) ($TenantId)" } elseif ($TenantId) { $TenantId } else { "$($Environment.CustomerName)" }
    $first = "Environment: $(if ($h) { $h } else { $name })$(if ($h -and "$($Environment.DisplayName)" -and "$($Environment.DisplayName)" -ne $h) { " ($($Environment.DisplayName))" })$(if ($tenant) { " - tenant $tenant" })"
    $foot = "Environment: $(if ("$($Environment.DisplayName)") { $Environment.DisplayName } else { $name }) | Tenant: $(if ($tenant) { $tenant } else { 'not known' }) | ScheduleIT $(if ($Version) { $Version } else { '(version not known)' })$(if ($PortalUrl) { " | $PortalUrl" })"
    $enc = { param($s) [Net.WebUtility]::HtmlEncode("$s") }
    $out = if ($BodyType -eq 'HTML') { "<p><b>$(& $enc $first)</b></p>`n$Body`n<hr><p style=""color:#666;font-size:12px"">$(& $enc $foot)</p>" }
        else { "$first`n`n$Body`n`n--`n$foot" }
    [pscustomobject]@{ Subject = $subject; Body = $out; BodyType = $BodyType }
}
