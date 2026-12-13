#Requires -Version 7.2
<#
  SitInstall.ps1 -- WHICH install a deploy works on (SIT-CUSTOMER-INSTALL-1 part A; Invardia's install decision 2026-12-04).
  Dot-sourced by the deploy scripts that build or converge an install. Pure where it can be; only Get-SitInstallAuth signs in.

  Two kinds of install:
    internal   the vendor's own install (-Install internal, the default): the MFN tenant / subscription, rg-sit, edition
               internal, ring 0, facts in internal\azure-base.json. Since 1.2.36 (INTERNAL-VIA-SUPPORT, owner decision
               c5ee0575) signed in through the Invardia Support app of its Support environment (SupportHandle / SupportAppId
               in deploy\internal\SitInternalInstall.ps1), like a customer - never the Tier-0 management identity, never a
               fallback to it: no Support environment = refused.
    customer   any other name: internal\installs\<name>.json (gitignored: it holds the tenant and subscription ids) says
               { name, supportHandle, tenantId, subscriptionId, resourceGroup, location (compute), sqlLocation (default location),
               edition, ring, company, production,
               nameToken (optional: pins the token of its global names, GLOBAL-NAME-TOKEN-1) };
               its facts live in internal\installs\<name>.facts.json, its portal facts in internal\installs\<name>.web.json.
               Every call is made through the Invardia Support app (Connect-InvardiaSupport -Environment <handle>), so the
               customer's audit log records each change. Never the MFN SPN.

  The guards: no profile ever gets the Tier-0 (MFN management SPN) sign-in; a facts file is
  written only to its own profile's path and only with that profile's tenant / subscription / resource group; a customer
  never gets edition internal, the vendor-only roles, or the vendor-only jobs.

  Test seam: $script:SitInstallSeam.Session / .Connect (scriptblocks) replace the sign-ins in tests (.Mfn is never called).
#>

$script:SitRepo = Split-Path -Parent $PSScriptRoot
$script:SitInstallSeam = @{ Mfn = $null; Session = $null; Connect = $null }
# the vendor's own install: its ids, people and sign-in are in deploy\internal\SitInternalInstall.ps1, which is in the
# vendor's tree only - a release package never carries it (security review H1). Without it only customer installs deploy.
$script:SitInternalFile = Join-Path $PSScriptRoot 'internal\SitInternalInstall.ps1'
if (Test-Path -LiteralPath $script:SitInternalFile) { . $script:SitInternalFile }
function Get-SitInternalValues {
    # the internal install's values (deploy\internal\SitInternalInstall.ps1), or a plain refusal in a release package
    $v = Get-Variable -Scope Script -Name SitInternal -ValueOnly -ErrorAction SilentlyContinue
    if (-not $v) { throw "the internal install's values are not in this tree (a release package carries none) - the internal install deploys from the vendor's tree" }
    $v
}
# rights-file roles a customer install never gets: they name the vendor's own infrastructure or jobs
#   watch-apis         the vendor's weekly API retirement watch (owner 2026-11-29: "not with all customers")
#   dismiss-riskyuser  the vendor's own cloud jobs (the internal job list)
#   intune-check
#   pkgsync            GitHub Actions in the vendor's private package repo (federated to that repo)
#   events             Invardia's support-event doorbell: its queue and environment are in the vendor's tenant (part B)
#   invardia-security-scan  Invardia does not scan customer registries (Invardia 2026-12-04)
#   (image-patch was here until 1.2.22: since 1.2.23 every install has its OWN id-sit-imagepatch and caj-sit-imagepatch,
#   Invardia ruling 2026-12-05 - built-in roles on its own registry / caj-sit-* / ca-sit-web only, see Get-SitInstallRights)
$script:SitInternalOnlyRoles = @('watch-apis', 'dismiss-riskyuser', 'intune-check', 'pkgsync', 'events', 'invardia-security-scan')
# ... and the container jobs of those roles (1.2.31, REQUIREMENTS (h) tail): a customer's rights file is the SHIPPED one, which
# no longer has the vendor-only roles, so their job names are not in it - a right on one of these jobs is dropped by name
# (a test keeps this list equal to the jobs of the roles above in the full file, + caj-sit-pkg-proof). caj-sit-pkg-proof
# (1.2.37, RIGHTS-HANDOVER-CONVERTER): the vendor's own package proof job - no role of its own (it runs as id-sit-pkg-none)
# and never deployed at a customer (ScheduleIT.RunLimit.ps1 $SitVendorOnlyJobs), so no customer identity holds a right on it
$script:SitInternalOnlyJobs = @('caj-sit-watch-apis', 'caj-sit-dismiss-riskyuser', 'caj-sit-intune-check', 'caj-sit-events', 'caj-sit-pkg-proof')
# ... and their start queues (QUEUE-START-1, owner decision d9d532f5; 1.2.48): the SHIPPED rights file keeps no note, so a right
# on one of these queues is dropped by name at a customer install - the queue never exists there (a test keeps this list equal
# to the queues of the vendor-only queue-start jobs, ScheduleIT.QueueStart.ps1)
$script:SitInternalOnlyQueues = @('sit-intune-check', 'sit-dismiss-riskyuser', 'sit-pkg-proof')
# the container jobs a CUSTOMER's image patch never holds a right on (Invardia ruling 2026-12-05): the support grant job -
# a start with an override would run as id-sit-support, which may open the Support app's just-in-time admin
# ... and the support-query job (framework PRIVATE-SUPPORT-READ-1 v2, lane l44a): a start with an override runs as
# id-sit-support-read, so no other identity holds a right on it; every installer run builds and sets its image
$script:SitPatchExcludedJobs = @('caj-sit-support', 'caj-sit-support-query')
# PRIVATE-SUPPORT-READ-1 (lane l44a): the rights-file feature key of the support-query read identity. Its role is in the
# install's rights copy ONLY while the install setting supportQuery is 'on' (facts; default off): the NEW rights wait on
# the owner's one decision for the products' read identities (docs/drafts/support-read-rights-decision.md)
$script:SitSupportQueryFeature = 'support-query'
# the image patch's built-in roles at a customer install (Invardia ruling 2026-12-05, point 1): nothing else is granted. Since
# 1.2.31 one of them is on its OWN job caj-sit-imagepatch (owner decision a5491fd1: the self-update) - never in the scope it patches
$script:SitPatchRolesAllowed = @('AcrPull', 'Container Registry Tasks Contributor', 'Container Apps Jobs Contributor', 'Container Apps Contributor')
# rights a CUSTOMER install only gets (their rights-file text says "customer installs"): the UPLINK secrets the updater
# writes - the internal install's key and licence are Invardia's, never written by its updater (install review L1)
$script:SitCustomerOnlyRightRx = '\bcustomer installs\b'
# ... and the counterpart (1.2.37): a right only the VENDOR's install holds says "vendor install only" (the image patch's
# Invardia app role in rights.appRoles) - a customer install drops it
$script:SitVendorOnlyRightRx = '\bvendor install only\b'
# roles a CUSTOMER install only has (customerOnly in the rights file): the support grant job and the Support app's own
# standing rights (SECAUDIT-1a 4b, SUPPORT-ACCESS-1) - the internal install has neither (its deploy role is its Support app, 1.2.36)
$script:SitGuidRx = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
$script:SitNameRx = '^[a-z0-9-]{2,40}$'

# ---- global names (framework GLOBAL-NAME-TOKEN-1 §12.11d, owner 2026-12-04) --------------------------------------
# A name unique across all of Azure (storage, Key Vault, registry, SQL server) carries the install token <t>. A NEW install:
# 12 hex = SHA-256("tenant|subscription|resourceGroup"). An EXISTING install keeps the token it has (Azure cannot rename);
# the internal install's is the 6-hex legacy token: SHA-256(installId), installId = 'sit-' + 12 hex of the same hash.
function Get-SitSha256Hex([string]$s) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($s))).ToLowerInvariant() }
function Get-SitInstallId {
    param([Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$ResourceGroup)
    'sit-' + (Get-SitSha256Hex "$TenantId|$SubscriptionId|$ResourceGroup").Substring(0, 12)
}
function Get-SitNameToken {
    # -Legacy: the 6-hex token of installs made before GLOBAL-NAME-TOKEN-1
    param([Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$ResourceGroup, [switch]$Legacy)
    if ($Legacy) { return (Get-SitSha256Hex (Get-SitInstallId -TenantId $TenantId -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup)).Substring(0, 6) }
    (Get-SitSha256Hex "$TenantId|$SubscriptionId|$ResourceGroup").Substring(0, 12)
}
function Get-SitGlobalNames {
    # the install's globally unique names for a token, each checked against Azure's limits
    param([Parameter(Mandatory)][string]$Token)
    if ($Token -cnotmatch '^([0-9a-f]{6}|[0-9a-f]{12})$') { throw "the name token '$Token' is not 12 hex (a new install) or 6 hex (an existing one)" }
    $n = [ordered]@{ Storage = "stsit$Token"; KeyVault = "kv-sit-$Token"; Registry = "acrsit$Token"; SqlServer = "sql-sit-$Token" }
    if ($n.Storage -cnotmatch '^[a-z0-9]{3,24}$') { throw "storage name $($n.Storage) is not 3-24 lower-case letters and digits" }
    if ($n.KeyVault -cnotmatch '^[a-zA-Z][a-zA-Z0-9-]{1,22}[a-zA-Z0-9]$' -or $n.KeyVault -match '--') { throw "Key Vault name $($n.KeyVault) is not 3-24 letters, digits and single hyphens" }
    if ($n.Registry -cnotmatch '^[a-zA-Z0-9]{5,50}$') { throw "registry name $($n.Registry) is not 5-50 letters and digits" }
    if ($n.SqlServer -cnotmatch '^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]$') { throw "SQL server name $($n.SqlServer) is not 1-63 lower-case letters, digits and hyphens" }
    $n
}
function Resolve-SitNameToken {
    <# Which token the install's global names use (pure; -Existing = the resource names in its resource group):
       1. a pinned token (-NameToken, else the profile's nameToken; the internal install pins its 6-hex legacy token);
       2. the token of a ScheduleIT global name already in the resource group (an existing or half-done install keeps it);
       3. a new install: 12 hex. Two different tokens in one resource group = refused. #>
    param([Parameter(Mandatory)]$Profile, [AllowEmptyCollection()][string[]]$Existing = @(), [string]$NameToken)
    $pin = if ($NameToken) { $NameToken } elseif ($Profile.PSObject.Properties['NameToken'] -and $Profile.NameToken) { "$($Profile.NameToken)" } else { '' }
    if ($pin) {
        if ($pin -cnotmatch '^([0-9a-f]{6}|[0-9a-f]{12})$') { throw "the name token '$pin' is not 12 hex (or the 6 hex of an existing install)" }
        return $pin
    }
    $found = @($Existing | ForEach-Object { if ("$_" -cmatch '^(stsit|acrsit|kv-sit-|sql-sit-?)([0-9a-f]{6}|[0-9a-f]{12})$') { $Matches[2] } } | Sort-Object -Unique)
    if ($found.Count -gt 1) { throw "the resource group holds ScheduleIT names with $($found.Count) tokens ($($found -join ', ')) - nothing is created; pin the right one (-NameToken)" }
    if ($found.Count -eq 1) { return $found[0] }
    Get-SitNameToken -TenantId $Profile.TenantId -SubscriptionId $Profile.SubscriptionId -ResourceGroup $Profile.ResourceGroup
}
function Assert-SitOwnRegistry {
    # before a raw token goes to a registry (RAW-TOKEN-1): it is acrsit<token>.azurecr.io and <token> is THIS install's own
    # (the facts' nameToken, else its storage account's token) - never another host (security review L1). Pure.
    param([AllowEmptyString()][string]$Registry, [Parameter(Mandatory)]$Facts)
    if ("$Registry" -cnotmatch '^acrsit([0-9a-f]{6}|[0-9a-f]{12})\.azurecr\.io$') { throw "the registry '$Registry' is not a ScheduleIT registry (acrsit<token>.azurecr.io) - no token is sent to it" }
    $tok = $Matches[1]
    $own = "$(Get-SitInstallFactValue $Facts 'nameToken')"
    if (-not $own -and "$(Get-SitInstallFactValue $Facts 'storageAccount')" -cmatch '^stsit([0-9a-f]{6}|[0-9a-f]{12})$') { $own = $Matches[1] }
    if ($tok -cne $own) { throw "the registry '$Registry' is not this install's own (its token is '$own') - no token is sent to it" }
}
function Get-SitNameTakenMessage {
    # a create refused because a global name is taken or held, in plain words with the way out; $null = another error
    param([Parameter(Mandatory)][ValidateSet('storage', 'Key Vault', 'registry', 'SQL server')][string]$Kind, [Parameter(Mandatory)][string]$Name, [AllowEmptyString()][string]$ErrorText)
    # the named refusals only: another 409 (an operation in progress on our own resource) is not a taken name
    if ("$ErrorText" -notmatch 'AlreadyTaken|AlreadyExists|NameNotAvailable|NameInUse|AlreadyInUse|already (exists|taken|in use)|is not available|deleted but recoverable|soft.?delete|deleted state') { return $null }
    $held = "$ErrorText" -match 'soft.?delete|deleted state|deleted but recoverable'
    "the $Kind name $Name is already used elsewhere in Azure$(if ($held) { ' (a deleted vault still holds it)' }) - nothing more is created. Way out: " +
        $(if ($held) { "purge the deleted vault $Name if it is this install's, or " } else { '' }) + 'pass -NameToken <12 hex> (any other 12 hex) for a new install'
}

# ---- the region preflight (read only, before any write; owner 2026-12-04: a customer DEV install in swedencentral) ----
$script:SitProviders = @('Microsoft.Sql', 'Microsoft.App', 'Microsoft.KeyVault', 'Microsoft.Storage', 'Microsoft.ContainerRegistry', 'Microsoft.OperationalInsights', 'Microsoft.ManagedIdentity', 'Microsoft.Insights')
$script:SitSqlOffer = @{ Edition = 'Standard'; Objective = 'S0' }   # what Deploy-SitSql creates (sqldb-sit S0)
$script:SitRegionFallbacks = @('westeurope', 'northeurope', 'swedencentral', 'germanywestcentral', 'francecentral')
function ConvertTo-SitRegionKey([string]$s) { ("$s" -replace '\s', '').ToLowerInvariant() }
function Get-SitUnregisteredProviders {
    # the resource providers ScheduleIT needs that the subscription has not registered (pure)
    param([AllowEmptyCollection()][object[]]$Providers = @())
    $byNs = @{}; foreach ($x in @($Providers | Where-Object { $_ })) { $byNs["$($x.namespace)".ToLowerInvariant()] = $x }
    @($script:SitProviders | Where-Object { $x = $byNs[$_.ToLowerInvariant()]; -not $x -or "$($x.registrationState)" -ne 'Registered' })
}
function Test-SitInstallExists {
    # the resource group already holds this install's global names (a re-converge, not a new install) - pure
    param([AllowEmptyCollection()][string[]]$Names = @())
    [bool]@($Names | Where-Object { "$_" -cmatch '^(stsit|acrsit|kv-sit-)([0-9a-f]{6}|[0-9a-f]{12})$' }).Count
}
function Get-SitPackagePreflightVerdict {
    <# The Pro install package's answer, read once before any write (pure; Invardia 2026-12-04): { Ok; Message }.
       A 404 'noRelease' (or 204) = "ring N holds no ScheduleIT release yet"; every other failure in plain words. #>
    param([int]$Status, [AllowEmptyString()][AllowNull()][string]$Content, [Parameter(Mandatory)][int]$Ring)
    $ok = { param($m) [pscustomobject]@{ Ok = $true; Message = $m } }; $no = { param($m) [pscustomobject]@{ Ok = $false; Message = $m } }
    if ($Status -eq 200) {
        $j = try { "$Content" | ConvertFrom-Json } catch { $null }
        if ($j -and $j.PSObject.Properties['package'] -and $j.package) { $j = $j.package }
        if ($j -and "$($j.manifestB64)" -and "$($j.signature)") { return (& $ok "ring $Ring holds a signed ScheduleIT release$(if ($j.PSObject.Properties['version'] -and $j.version) { " ($($j.version))" })") }
        return (& $no "Invardia's install package answer for ring $Ring holds no signed release")
    }
    if ($Status -eq 204 -or ($Status -eq 404 -and "$Content" -match 'noRelease|nothingReleased')) { return (& $no "ring $Ring holds no ScheduleIT release yet") }
    if ($Status -eq 404 -and "$Content" -match 'noEnvironment') { return (& $no 'Invardia has no ScheduleIT environment for this tenant yet (noEnvironment) - Invardia creates it, then run the install again') }
    if ($Status -eq 401) { return (& $no 'Invardia did not accept the sign-in for the install package (notSignedIn) - sign in again') }
    if ($Status -eq 403) { return (& $no 'Invardia refused the install package for this tenant (wrongTenant): the signed-in identity is not of the tenant the install names') }
    if ($Status -in 429, 503) { return (& $no "Invardia is busy or not set up for the install package yet (HTTP $Status) - run the install again later") }
    if ($Status -eq 0) { return (& $no 'Invardia could not be reached for the install package - check the connection and run the install again') }
    & $no "Invardia answered $Status to the install package check"
}
function Test-SitPackagePreflight {
    # ONE real read-only call before any write of a Pro customer install: GET /api/install/scheduleit/package?tenantId=&ring=
    # signed in as for the install (-Auth; a Support-app call is recorded). Throws the plain verdict when it is not Ok.
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][int]$Ring, [string]$BaseUrl = 'https://invardia.com')
    $status = 200; $content = ''
    try { $r = Invoke-SitRest -Uri "$BaseUrl/api/install/scheduleit/package?tenantId=$($TenantId.ToLowerInvariant())&ring=$Ring" -Resource Arm -Auth $Auth -Headers @{ Accept = 'application/json' } -MaxRetries 3
          if ($null -eq $r) { $status = 204 } else { $content = $r | ConvertTo-Json -Depth 10 -Compress } }
    catch { $m = "$($_.Exception.Message)"; if ($m -match 'HTTP (\d{3})\s*(.*)$') { $status = [int]$Matches[1]; $content = $Matches[2] } else { $status = 0 } }
    $v = Get-SitPackagePreflightVerdict -Status $status -Content $content -Ring $Ring
    if (-not $v.Ok) { throw $v.Message }
    Write-SitLog "install package: $($v.Message)" OK
}
function Get-SitRegionVerdict {
    <# Pure. -Location = the compute region (Container Apps, storage, registry, Key Vault, identities, Log Analytics);
       -SqlLocation = the SQL region (default -Location). -Providers = the subscription's providers (GET /providers:
       namespace, registrationState, resourceTypes[].resourceType / locations); -SqlCapabilities = GET
       .../Microsoft.Sql/locations/<sqlLocation>/capabilities ($null = none read). Returns { Ok; Problems; Message } - the
       message names both regions and another to try, never a raw error. It only reports: it never moves a region. #>
    param([Parameter(Mandatory)][string]$Location, [string]$SqlLocation, [AllowEmptyCollection()][object[]]$Providers = @(), $SqlCapabilities, [string]$SqlError)
    if (-not $SqlLocation) { $SqlLocation = $Location }
    $loc = ConvertTo-SitRegionKey $Location; $sqlLoc = ConvertTo-SitRegionKey $SqlLocation
    $p = [System.Collections.Generic.List[string]]::new()
    $byNs = @{}; foreach ($x in @($Providers | Where-Object { $_ })) { $byNs["$($x.namespace)".ToLowerInvariant()] = $x }
    foreach ($ns in $script:SitProviders) {
        $x = $byNs[$ns.ToLowerInvariant()]
        if (-not $x -or "$($x.registrationState)" -ne 'Registered') { $p.Add("the resource provider $ns is not registered in the subscription (register it, then run again)") }
    }
    $appLocs = @()
    $app = $byNs['microsoft.app']
    $computeBad = $false; $sqlBad = $false
    if ($app) {
        $me = @($app.resourceTypes | Where-Object { "$($_.resourceType)" -eq 'managedEnvironments' })[0]
        $appLocs = @($me.locations | ForEach-Object { ConvertTo-SitRegionKey $_ })
        if ($loc -notin $appLocs) { $p.Add("Container Apps is not offered in $Location"); $computeBad = $true }
    }
    $ok = 'Available', 'Default'
    if (-not $SqlCapabilities) { $sqlBad = $true; $p.Add("Azure SQL could not be read for $SqlLocation$(if ($SqlError) { " ($(("$SqlError" -split "`n")[0] -replace 'Invoke-SitRest \S+ \S+ -> ', ''))" })") }
    elseif ("$($SqlCapabilities.status)" -notin $ok) { $sqlBad = $true; $p.Add("Azure SQL cannot be created in $SqlLocation for this subscription (status '$($SqlCapabilities.status)'$(if ($SqlCapabilities.PSObject.Properties['reason'] -and $SqlCapabilities.reason) { ": $($SqlCapabilities.reason)" }))") }
    else {
        $eds = @($SqlCapabilities.supportedServerVersions | Where-Object { "$($_.status)" -in $ok } | ForEach-Object { @($_.supportedEditions) } | Where-Object { "$($_.name)" -eq $script:SitSqlOffer.Edition -and "$($_.status)" -in $ok })
        $slo = @($eds | ForEach-Object { @($_.supportedServiceLevelObjectives) } | Where-Object { "$($_.name)" -eq $script:SitSqlOffer.Objective -and "$($_.status)" -in $ok })
        if (-not $slo) { $sqlBad = $true; $p.Add("Azure SQL in $SqlLocation does not offer $($script:SitSqlOffer.Edition) $($script:SitSqlOffer.Objective) for this subscription") }
    }
    $where = if ($sqlLoc -eq $loc) { "region ${Location}" } else { "regions ${Location} (compute) and ${SqlLocation} (SQL)" }
    $bad = @($(if ($computeBad -or -not $sqlBad) { $loc }) + $(if ($sqlBad) { $sqlLoc }) | Select-Object -Unique)
    $try = @($script:SitRegionFallbacks | Where-Object { $_ -notin $bad -and (-not $appLocs.Count -or $_ -in $appLocs) } | Select-Object -First 2)
    $field = if ($sqlLoc -eq $loc) { "the profile's location" } elseif ($computeBad -and -not $sqlBad) { "the profile's location" } elseif ($sqlBad -and -not $computeBad) { "the profile's sqlLocation" } else { "the profile's location / sqlLocation" }
    $msg = if ($p.Count) { "$where cannot hold this install: $($p -join '; '). Nothing was created. Try another region$(if ($try) { ", e.g. $($try -join ' or ')" }) ($field)." }
        else { "${where}: the providers are registered, Container Apps is offered in $Location, Azure SQL $($script:SitSqlOffer.Edition) $($script:SitSqlOffer.Objective) in $SqlLocation" }
    [pscustomobject]@{ Ok = ($p.Count -eq 0); Problems = @($p); Message = $msg }
}
function Test-SitRegionPreflight {
    # before any write of a NEW install: the providers and Container Apps in -Location, Azure SQL in -SqlLocation (default
    # -Location). Throws the plain message; never moves a region. -Register (a new customer install, install review M3):
    # a resource provider that is not registered is registered (a subscription write the Support app may do), said, and
    # waited for until Registered - instead of stopping.
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$Location, [string]$SqlLocation,
          [switch]$Register, [int]$WaitSeconds = 600)
    if (-not $SqlLocation) { $SqlLocation = $Location }
    $arm = "https://management.azure.com/subscriptions/$SubscriptionId"
    $readProv = { try { @(Invoke-SitRest -Uri "$arm/providers?api-version=2021-04-01" -Auth $Auth -All) } catch { throw "region preflight: the subscription's resource providers could not be read ($((("$_" -split "`n")[0])))" } }
    $prov = & $readProv
    if ($Register) {
        $missing = @(Get-SitUnregisteredProviders -Providers $prov)
        foreach ($ns in $missing) {
            Write-SitLog "the subscription has not registered the resource provider $ns - registering it now (a new install needs it)" WARN
            $null = Invoke-SitRest -Method POST -Uri "$arm/providers/$ns/register?api-version=2021-04-01" -Auth $Auth
        }
        for ($i = 0; $missing -and $i -lt [math]::Ceiling($WaitSeconds / 15); $i++) {
            Start-Sleep -Seconds 15; $prov = & $readProv; $missing = @(Get-SitUnregisteredProviders -Providers $prov)
        }
        if ($missing) { throw "the resource provider(s) $($missing -join ', ') did not finish registering within $([int]($WaitSeconds / 60)) minutes - run the install again in a few minutes" }
        if ($i) { Write-SitLog 'the resource providers are registered' OK }
    }
    $cap = $null; $capErr = $null
    try { $cap = Invoke-SitRest -Uri "$arm/providers/Microsoft.Sql/locations/$(ConvertTo-SitRegionKey $SqlLocation)/capabilities?api-version=2021-11-01" -Auth $Auth -MaxRetries 2 } catch { $capErr = "$_" }
    $v = Get-SitRegionVerdict -Location $Location -SqlLocation $SqlLocation -Providers $prov -SqlCapabilities $cap -SqlError $capErr
    if (-not $v.Ok) { throw $v.Message }
    Write-SitLog $v.Message OK
}

function Get-SitInstallsDir {
    # where customer profiles and their facts live: internal\installs in the vendor's tree; the installer points it at a
    # durable folder outside its work folder (SIT_INSTALLS_DIR, install review M2) so a re-run finds them again
    param([string]$Repo = $script:SitRepo)
    if ("$env:SIT_INSTALLS_DIR".Trim()) { return "$env:SIT_INSTALLS_DIR".Trim() }
    Get-SitInternalConfigPath -Name 'installs' -Repo $Repo
}
# ---- INTERNAL-CONFIG-STORE (3) + (4), 1.2.48: the internal\ config of a worktree is its MAIN checkout's ----------------------
# The 1.2.47 ring 0 deploy ran from a release worktree whose gitignored internal\azure-base.json was hand-built without
# `store` and `pkgMailbox`: every cloud job lost SIT_SQL (403 on config/jobs.json, 31 alert mails). A linked git worktree
# (.git is a FILE naming <main>\.git\worktrees\<name>) therefore reads internal\ from the main checkout - the one copy that is
# kept current - whenever that holds azure-base.json; a plain checkout, a clone and a release package read their own.
function Get-SitMainCheckout {
    <# The MAIN checkout of the linked git worktree -Repo, or $null (a plain checkout / clone / release package, or a .git
       file that does not name <main>\.git\worktrees\<name>). Reads only -Repo's .git file. #>
    param([Parameter(Mandatory)][string]$Repo)
    $g = Join-Path $Repo '.git'
    if (-not (Test-Path -LiteralPath $g -PathType Leaf)) { return $null }
    $line = "$(Get-Content -LiteralPath $g -TotalCount 1)".Trim()
    if ($line -notmatch '^gitdir:\s*(.+)$') { return $null }
    $gd = $Matches[1].Trim()
    if (-not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $Repo $gd }
    $gd = [IO.Path]::GetFullPath($gd)
    if ($gd -notmatch '^(.+)[\\/]\.git[\\/]worktrees[\\/][^\\/]+[\\/]?$') { return $null }
    $main = $Matches[1]
    if ([IO.Path]::GetFullPath($main).TrimEnd('\', '/') -eq [IO.Path]::GetFullPath($Repo).TrimEnd('\', '/')) { return $null }
    $main
}
function Get-SitInternalConfigPath {
    <# The path of internal\<Name> (azure-base.json, web.json, installs, ...) a deploy / tool reads: the MAIN checkout's when
       -Repo is a linked worktree and the main checkout holds internal\azure-base.json, else -Repo's own. Never a copy. #>
    param([Parameter(Mandatory)][string]$Name, [string]$Repo = $script:SitRepo)
    $main = Get-SitMainCheckout -Repo $Repo
    if ($main -and (Test-Path -LiteralPath (Join-Path $main 'internal\azure-base.json'))) { return (Join-Path $main "internal\$Name") }
    Join-Path $Repo "internal\$Name"
}
function Get-SitInstallFactsPath {
    # the facts file of an install, from its NAME only (never from a field a caller could change)
    param([Parameter(Mandatory)][string]$Name, [string]$Repo = $script:SitRepo)
    if ($Name -cnotmatch $script:SitNameRx) { throw "install name '$Name' is not ^[a-z0-9-]{2,40}$" }
    if ($Name -eq 'internal') { return (Get-SitInternalConfigPath -Name 'azure-base.json' -Repo $Repo) }
    Join-Path (Get-SitInstallsDir -Repo $Repo) "$Name.facts.json"
}

function Get-SitInstallProfile {
    <# -Install internal (default) = the vendor's own install; any other name reads internal\installs\<name>.json.
       -Override: the internal install's explicit deploy parameters (TenantId / SubscriptionId / ResourceGroup / Location);
       a customer profile refuses them (its file is the only source). #>
    param([string]$Install = 'internal', [string]$Repo = $script:SitRepo, [System.Collections.IDictionary]$Override = @{})
    if ($Install -cnotmatch $script:SitNameRx) { throw "install name '$Install' is not ^[a-z0-9-]{2,40}$" }
    $keys = @('TenantId', 'SubscriptionId', 'ResourceGroup', 'Location')
    $o = @{}; foreach ($k in @($Override.Keys)) { $o["$k"] = $Override[$k] }; $Override = $o   # $PSBoundParameters too
    if ($Install -eq 'internal') {
        $iv = Get-SitInternalValues
        $v = [ordered]@{ TenantId = $iv.TenantId; SubscriptionId = $iv.SubscriptionId; ResourceGroup = $iv.ResourceGroup; Location = $iv.Location }
        foreach ($k in $keys) { if ($Override.Contains($k) -and "$($Override[$k])") { $v[$k] = "$($Override[$k])" } }
        return [pscustomobject]@{
            # INTERNAL-VIA-SUPPORT (owner decision c5ee0575): through the Invardia Support app like a customer, never Tier 0;
            # its Support environment is in deploy\internal\SitInternalInstall.ps1 (none = every sign-in refused)
            Name = 'internal'; Kind = 'internal'; Auth = 'support'
            SupportHandle = $(if ("$($iv['SupportHandle'])".Trim()) { "$($iv['SupportHandle'])".Trim() } else { $null })
            Production = $(if ($null -ne $iv['SupportProduction']) { [bool]$iv['SupportProduction'] } else { $true })   # environment internal is Production
            SupportAppId = $(if ("$($iv['SupportAppId'])".Trim()) { "$($iv['SupportAppId'])".Trim().ToLowerInvariant() } else { $null })
            TenantId = $v.TenantId; SubscriptionId = $v.SubscriptionId; ResourceGroup = $v.ResourceGroup; Location = $v.Location; SqlLocation = $v.Location   # one region, as before
            Edition = 'internal'; Ring = 0; Company = "$($iv.Company)"; Channel = $null   # its key and licence are Invardia's
            # pinned: the internal install keeps its 6-hex legacy token (GLOBAL-NAME-TOKEN-1 point 2)
            NameToken = (Get-SitNameToken -TenantId $v.TenantId -SubscriptionId $v.SubscriptionId -ResourceGroup $v.ResourceGroup -Legacy)
            FactsPath = (Get-SitInstallFactsPath -Name 'internal' -Repo $Repo); FactsLabel = 'internal\azure-base.json'
            WebFile = (Get-SitInternalConfigPath -Name 'web.json' -Repo $Repo); Repo = $Repo
        }
    }
    foreach ($k in $keys) { if ($Override.Contains($k)) { throw "install '$Install' is a customer install: -$k comes from its profile (internal\installs\$Install.json), never a parameter" } }
    $file = Join-Path (Get-SitInstallsDir -Repo $Repo) "$Install.json"
    if (-not (Test-Path -LiteralPath $file)) { throw "no install profile internal\installs\$Install.json - write it first (name, supportHandle, tenantId, subscriptionId, ring)" }
    $j = try { Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable } catch { throw "install profile internal\installs\$Install.json does not parse: $($_.Exception.Message)" }
    ConvertTo-SitInstallProfile -Data $j -Install $Install -Repo $Repo
}

function ConvertTo-SitInstallProfile {
    # a customer profile from its file's data (pure): every field validated, refusals said in plain words
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Data, [Parameter(Mandatory)][string]$Install, [string]$Repo = $script:SitRepo)
    $f = "internal\installs\$Install.json"
    $get = { param($k) if ($Data.Contains($k) -and $null -ne $Data[$k]) { "$($Data[$k])".Trim() } else { '' } }
    $name = & $get 'name'
    if ($name -cne $Install) { throw "$f names install '$name', not '$Install'" }
    if ($Install -eq 'internal') { throw "'internal' is the vendor's own install - it has no profile file" }
    # who deploys: 'support' (default) = Invardia through the Support app; 'browser' = the customer's own admin (the
    # installer's browser sign-in). Never the MFN management SPN.
    $authKind = & $get 'auth'; if (-not $authKind) { $authKind = 'support' }
    if ($authKind -cnotin 'support', 'browser') { throw "$f`: auth '$authKind' is support (the Invardia Support app) or browser (the customer's own admin) - never the MFN management SPN" }
    $handle = & $get 'supportHandle'
    if (($authKind -eq 'support' -or $handle) -and $handle -cnotmatch $script:SitNameRx) { throw "$f`: supportHandle '$handle' is not ^[a-z0-9-]{2,40}$ (the Invardia Support environment)" }
    # the Invardia Support app's app id recorded for that environment (framework INSTALL-HANDOFF check 2, owner decision
    # e05da3df): the ONLY app the Support session may sign in as (Assert-SitSupportSession)
    $supApp = & $get 'supportAppId'
    if ($supApp -and $supApp -notmatch $script:SitGuidRx) { throw "$f`: supportAppId '$supApp' is not a GUID (the Invardia Support app's app id for the environment)" }
    foreach ($k in 'tenantId', 'subscriptionId') { if ((& $get $k) -notmatch $script:SitGuidRx) { throw "$f`: $k '$(& $get $k)' is not a GUID" } }
    $tenant = (& $get 'tenantId').ToLowerInvariant(); $sub = (& $get 'subscriptionId').ToLowerInvariant()
    # a customer install never lives in the vendor's own subscription (it would converge over the internal install)
    $ivs = Get-Variable -Scope Script -Name SitInternal -ValueOnly -ErrorAction SilentlyContinue
    if ($ivs -and $sub -eq "$($ivs.SubscriptionId)") { throw "$f`: subscription $sub is the internal install's - a customer install has its own" }
    $rg = & $get 'resourceGroup'; if (-not $rg) { $rg = 'rg-sit' }
    if ($rg -notmatch '^[A-Za-z0-9._()-]{1,89}[A-Za-z0-9_()-]$') { throw "$f`: resourceGroup '$rg' is not a resource group name" }
    $loc = & $get 'location'; if (-not $loc) { $loc = 'westeurope' }
    if ($loc -cnotmatch '^[a-z0-9]{2,30}$') { throw "$f`: location '$loc' is not an Azure region name" }
    $sqlLoc = & $get 'sqlLocation'; if (-not $sqlLoc) { $sqlLoc = $loc }   # SQL may live in another region (Invardia 2026-12-04)
    if ($sqlLoc -cnotmatch '^[a-z0-9]{2,30}$') { throw "$f`: sqlLocation '$sqlLoc' is not an Azure region name" }
    # the edition (framework tags: pro | community, from the licence / the installer; never 'customer'). Since 1.2.29
    # (installer 1.0.7, PUBLIC-LAUNCH-1 points 4 / 5): community = the free edition from the signed Community channel; pro
    # = the Pro install package, then the licence knock - a trial is a Pro install (its licence says trial, Invardia's)
    $ed = & $get 'edition'; if (-not $ed) { $ed = 'pro' }
    if ($ed -eq 'internal') { throw "$f`: edition 'internal' is the vendor's own install only - a customer install is never internal" }
    if ($ed -cnotin 'pro', 'community') { throw "$f`: edition '$ed' is not pro or community" }
    $ringRaw = & $get 'ring'
    if ($ringRaw -notmatch '^[0-3]$') { throw "$f`: ring '$ringRaw' is not 0-3 (from Invardia's record; required)" }
    # the edition the installer was run as (framework SITE-PARITY-1 row 4, INSTALL-1: Community / Trial / Pro recorded);
    # left out = the edition. A trial is a Pro install; Community is never a trial
    $ie = & $get 'installEdition'; if (-not $ie) { $ie = $ed }
    if ($ie -cnotin 'pro', 'trial', 'community') { throw "$f`: installEdition '$ie' is not pro, trial or community" }
    if (($ie -eq 'community') -ne ($ed -eq 'community')) { throw "$f`: installEdition '$ie' does not match edition '$ed' (a trial and Pro are edition pro; Community is edition community)" }
    $co = & $get 'company'; if (-not $co) { $co = $Install }
    if ($co -cnotmatch $script:SitNameRx) { throw "$f`: company '$co' is not ^[a-z0-9-]{2,40}$" }
    $prod = if ($Data.Contains('production') -and $null -ne $Data['production']) { [bool]$Data['production'] } else { $true }
    # the channel (SIT-CUSTOMER-INSTALL-1 part C): pro (default) = the Pro install package, then the licence knock and the
    # install-key claim; community = the public channel (rings 2-3 only)
    $chan = & $get 'channel'; if (-not $chan) { $chan = $(if ($ed -eq 'community') { 'community' } else { 'pro' }) }
    if ($chan -cnotin 'pro', 'community') { throw "$f`: channel '$chan' is not pro or community" }
    if ($chan -ne $ed) { throw "$f`: channel '$chan' does not match edition '$ed' (Pro takes the Pro channel, Community the Community channel)" }
    if ($chan -eq 'community' -and [int]$ringRaw -notin 2, 3) { throw "$f`: a Community install takes ring 2 or 3, not ring $ringRaw" }
    $tok = & $get 'nameToken'
    if ($tok -and $tok -cnotmatch '^([0-9a-f]{6}|[0-9a-f]{12})$') { throw "$f`: nameToken '$tok' is not 12 hex (or the 6 hex of an existing install)" }
    # WEBAPP-ONDEMAND-1: the installer's last explicit choice (true / false) and when it was made; not set = not chosen
    $wao = & $get 'webAppAlwaysOn'; $waoUtc = & $get 'webAppAlwaysOnUtc'
    if ("$wao" -eq '') { $wao = $null }
    if ($null -ne $wao -and "$wao" -notin 'True', 'False', 'true', 'false') { throw "$f`: webAppAlwaysOn '$wao' is not true or false" }
    [pscustomobject]@{
        Name = $Install; Kind = 'customer'; Auth = $authKind; SupportHandle = $(if ($handle) { $handle } else { $null }); Production = $prod
        SupportAppId = $(if ($supApp) { $supApp.ToLowerInvariant() } else { $null })
        TenantId = $tenant; SubscriptionId = $sub; ResourceGroup = $rg; Location = $loc; SqlLocation = $sqlLoc
        Edition = $ed; InstallEdition = $ie; Ring = [int]$ringRaw; Company = $co; Channel = $chan; NameToken = $(if ($tok) { $tok } else { $null })
        WebAppAlwaysOn = $(if ($null -ne $wao) { "$wao" -eq 'true' }); WebAppAlwaysOnUtc = $(if ($waoUtc) { "$waoUtc" })
        FactsPath = (Get-SitInstallFactsPath -Name $Install -Repo $Repo); FactsLabel = "internal\installs\$Install.facts.json"
        WebFile = (Join-Path (Get-SitInstallsDir -Repo $Repo) "$Install.web.json"); Repo = $Repo
    }
}

function Assert-SitInstallProfile {
    # the profile object is one this file made: kind, name, sign-in and facts path agree (a hand-edited object is refused)
    param([Parameter(Mandatory)]$Profile)
    $n = "$($Profile.Name)"
    $want = Get-SitInstallFactsPath -Name $n -Repo $Profile.Repo
    if ($n -eq 'internal') {
        if ($Profile.Kind -ne 'internal' -or $Profile.Auth -ne 'support' -or $Profile.Edition -ne 'internal') { throw "the internal install signs in through the Invardia Support app only (never the Tier-0 management identity, owner decision c5ee0575), with edition internal - refused" }
    } else {
        if ($Profile.Kind -ne 'customer' -or $Profile.Auth -notin 'support', 'browser') { throw "install '$n' is a customer install: it signs in through the Invardia Support app only, never the MFN management SPN - refused" }
        if ($Profile.Edition -eq 'internal') { throw "install '$n' is a customer install: never edition internal - refused" }
        if ($Profile.Auth -eq 'support' -and "$($Profile.SupportHandle)" -cnotmatch $script:SitNameRx) { throw "install '$n' names no Support environment - refused" }
    }
    if ($Profile.FactsPath -ne $want) { throw "install '$n' would use the facts file $($Profile.FactsPath), not its own ($want) - refused" }
}

function Get-SitConfiguredEnvironmentName {
    # the install's OWN name, used only until Invardia has answered (ENV-NAME-MASTER: no install key = the configured name):
    # a customer install = its Support environment, else its install name; the vendor's own install = 'internal'
    param([Parameter(Mandatory)]$Profile)
    if ($Profile.Kind -eq 'internal') { return 'internal' }
    if ($Profile.SupportHandle) { "$($Profile.SupportHandle)" } else { "$($Profile.Name)" }
}
function Get-SitInstallTags {
    # the 7 resource-group tags (framework §5.5) + installId. internal = exactly today's tags; a customer's never say internal
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)][string]$InstallId)
    Assert-SitInstallProfile $Profile
    if ($Profile.Kind -eq 'internal') {
        $iv = Get-SitInternalValues
        return @{ product = 'scheduleit'; ring = 'r0'; edition = 'internal'; hosting = 'ca'; tenant = "$($iv.Company)"; owner = "$($iv.Owner)"; purpose = "$($iv.Purpose)"; installId = $InstallId }
    }
    @{ product = 'scheduleit'; ring = "r$($Profile.Ring)"; edition = "$($Profile.Edition)"; hosting = 'ca'; tenant = "$($Profile.Company)"; owner = 'invardia'; purpose = 'job scheduling'; installId = $InstallId }
}

function Get-SitListedAzureRows {
    <# Pure (1.2.37, RIGHTS-HANDOVER-CONVERTER (e)). The Azure rights the install's rights copy (-Rights, Get-SitInstallRights)
       lists for its id-sit-* identities, as { Identity; Role; Scope } with the scope still a placeholder (<st>/..., <caj>/...):
       the rows the deploy grants. A '[when: ...]' row (never granted) and every bracketed note are left out - except a
       '[when: customer-trust]' row (lane l40a, CUSTOMER-TRUST-LAYER-1 v4 point 11): granted by the setup script while the
       opt-in layer is set, so it IS listed and its assignment is never reported as unlisted.
       -CustomerTrustSet (1.2.41 review A-L1, lane l42c): those rows count as listed only while the install setting is set (the
       deploy passes the setting it read; a setting it could NOT read counts as set - no WARN guessed). $false = the layer is
       off, so an assignment left over after a failed -Remove of the setup script IS reported. Default $true (the hand-over
       and the converter list every row the install may hold). #>
    param([Parameter(Mandatory)]$Rights, [bool]$CustomerTrustSet = $true)
    @(foreach ($r in @($Rights.roles | Where-Object { "$($_.identity)" -like 'id-sit-*' })) {
        foreach ($a in @($r.rights.azure)) {
            if (-not $a -or ("$a" -match '\[when:' -and "$a" -notmatch '\[when:\s*customer-trust\]')) { continue }
            if (-not $CustomerTrustSet -and "$a" -match '\[when:\s*customer-trust\]') { continue }
            $name, $scope = ("$a" -replace '\s*\[[^\]]*\]', '').Trim() -split '@', 2
            [pscustomobject]@{ Identity = "$($r.identity)"; Role = "$name".Trim(); Scope = "$scope".Trim() }
        }
    })
}
function Find-SitUnlistedRoleAssignments {
    <# Pure (1.2.37, RIGHTS-HANDOVER-CONVERTER (e)). The live Azure role assignments (-Live: ARM roleAssignments items, at,
       above and below the install's resource group) of ScheduleIT's identities (-Principals: principalId -> id-sit-<role>)
       that the rights list does not name (-Expected: { Scope; PrincipalId; RoleDefinitionId } = every listed row resolved).
       Compared on principal + role definition (its GUID) + scope, case-insensitive. Any other principal is not ours and
       is never reported. -> { Identity; PrincipalId; RoleDefinitionId; Scope; Id } sorted by identity, scope. The deploy
       REPORTS them and removes nothing (a leftover like the updater's Jobs Operator of 2026-11-19 went unnoticed 3 weeks). #>
    param([AllowEmptyCollection()][object[]]$Expected = @(), [AllowEmptyCollection()][object[]]$Live = @(), [Parameter(Mandatory)][System.Collections.IDictionary]$Principals)
    $norm = { param($s) "$s".Trim().TrimEnd('/').ToLowerInvariant() }
    $rid = { param($s) ("$s".Trim().TrimEnd('/') -split '/')[-1].ToLowerInvariant() }
    $byPid = @{}; foreach ($k in @($Principals.Keys)) { $byPid["$k".ToLowerInvariant()] = "$($Principals[$k])" }
    $want = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($e in @($Expected)) { if ($e) { $null = $want.Add("$("$($e.PrincipalId)".ToLowerInvariant())|$(& $rid $e.RoleDefinitionId)|$(& $norm $e.Scope)") } }
    @(foreach ($x in @($Live)) {
        if (-not $x) { continue }
        $p = if ($x.PSObject.Properties['properties']) { $x.properties } else { $x }
        $prn = "$($p.principalId)".ToLowerInvariant()
        if (-not $byPid.ContainsKey($prn)) { continue }
        if ($want.Contains("$prn|$(& $rid $p.roleDefinitionId)|$(& $norm $p.scope)")) { continue }
        [pscustomobject]@{ Identity = $byPid[$prn]; PrincipalId = $prn; RoleDefinitionId = (& $rid $p.roleDefinitionId); Scope = "$($p.scope)"; Id = "$($x.id)" }
    }) | Sort-Object Identity, Scope
}
function Find-SitRgJobWriteAssignments {
    <# Pure (1.2.48, ENGINE-JOB-RIGHT-NARROW part 2; owner decision 3ef43d9b, framework RIGHTS-1 v2 point 7b). Of the live Azure
       role assignments (-Live: ARM roleAssignments items at, above and below the install's resource group -ResourceGroupId),
       those of a ScheduleIT identity (-Principals: principalId -> id-sit-<role>) that are a job WRITE right
       (Test-SitJobWriteRole: Owner / Contributor by GUID, the Container Apps roles by name - -RoleNames: role definition GUID,
       lower case -> name) at the resource group or wider (Test-SitRgWideScope). Listed or not: the rights file can never
       name one (Get-SitJobRightRowFindings), so each is REFUSED - the installer stops (deploy/Deploy-ScheduleITBase.ps1) with
       the removal of each; the deploy itself never removes a right. -> { Identity; PrincipalId; RoleDefinitionId; RoleName;
       Scope; Id; Item } #>
    param([AllowEmptyCollection()][object[]]$Live = @(), [Parameter(Mandatory)][System.Collections.IDictionary]$Principals,
        [Parameter(Mandatory)][string]$ResourceGroupId, [System.Collections.IDictionary]$RoleNames = @{})
    $byPid = @{}; foreach ($k in @($Principals.Keys)) { $byPid["$k".ToLowerInvariant()] = "$($Principals[$k])" }
    @(foreach ($x in @($Live | Where-Object { $_ })) {
        $p = if ($x.PSObject.Properties['properties']) { $x.properties } else { $x }
        $prn = "$($p.principalId)".ToLowerInvariant()
        if (-not $byPid.ContainsKey($prn)) { continue }
        $rid = ("$($p.roleDefinitionId)".Trim().TrimEnd('/') -split '/')[-1].ToLowerInvariant()
        $rn = if ($RoleNames.Contains($rid)) { "$($RoleNames[$rid])" } else { '' }
        if (-not (Test-SitJobWriteRole -RoleName $rn -RoleId $rid)) { continue }
        if (-not (Test-SitRgWideScope -Scope "$($p.scope)" -RgId $ResourceGroupId)) { continue }
        [pscustomobject]@{ Identity = $byPid[$prn]; PrincipalId = $prn; RoleDefinitionId = $rid; RoleName = $rn; Scope = "$($p.scope)"; Id = "$($x.id)"; Item = $x }
    }) | Sort-Object Identity, Scope
}
function Remove-SitQueueStartOldRight {
    <# QUEUE-START-1 (owner decision d9d532f5, 1.2.48): removes the STARTER's old role (-RoleDefinitionId: Container Apps Jobs
       Contributor) of -PrincipalId made AT the queue-start job's scope (-JobScope; never one inherited from above, never
       another principal's or another role's), then reads the job's assignments back until it is gone. Called by
       deploy/Deploy-SitCloudJobs.ps1 only after the job read back event-triggered by its own queue and the new queue rights
       read back. -> how many were removed (0 = none there). #>
    param([Parameter(Mandatory)][string]$JobScope, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$RoleDefinitionId,
        [hashtable]$Auth = @{ Kind = 'Auto' }, [int]$Reads = 6, [int]$StepSeconds = 5)
    if ($PrincipalId -notmatch '^[0-9a-fA-F-]{36}$') { throw "no principal id for the starter - its old job right on $JobScope is kept" }
    $list = { @((Invoke-SitRest -Uri "https://management.azure.com$JobScope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $Auth).value) }
    $mine = { param($l) @($l | Where-Object { $_ -and $_.properties -and "$($_.properties.principalId)" -ieq $PrincipalId -and ("$($_.properties.roleDefinitionId)" -split '/')[-1] -ieq ("$RoleDefinitionId" -split '/')[-1] -and "$($_.properties.scope)".TrimEnd('/') -ieq $JobScope.TrimEnd('/') }) }
    $old = & $mine (& $list)
    foreach ($a in $old) { Invoke-SitRest -Method DELETE -Uri "https://management.azure.com$($a.id)?api-version=2022-04-01" -Auth $Auth | Out-Null }
    if (-not $old.Count) { return 0 }
    for ($i = 1; ; $i++) {
        if (-not (& $mine (& $list)).Count) { return $old.Count }
        if ($i -ge $Reads) { throw "read back: the starter's old job right on $JobScope is still listed after the removal" }
        Start-Sleep -Seconds $StepSeconds
    }
}
function Get-SitUnlistedRightLine {
    <# Pure (1.2.37). The deploy's WARN line for one unlisted assignment (Find-SitUnlistedRoleAssignments; -RoleName: the
       role definition's name, '' when it could not be read). #>
    param([Parameter(Mandatory)]$Unlisted, [AllowEmptyString()][string]$RoleName = '')
    $rn = if ($RoleName) { $RoleName } else { "role definition $($Unlisted.RoleDefinitionId)" }
    "rights read-back: $($Unlisted.Identity) holds '$rn' on $($Unlisted.Scope) - NOT in sit-identity-rights.json; left in place (the deploy never removes a right): remove it if it is a leftover, or add it to the list"
}
function Test-SitPatchRightAllowed {
    # one image-patch rights row at a CUSTOMER install (pure): a conditional row (never granted) passes; a granted row only
    # when it is one of the four ruled built-in roles on <acr>, <caj>/caj-sit-* (never an excluded job) or <ca>/ca-sit-web
    param([Parameter(Mandatory)][string]$Row)
    if ($Row -match '\[when:') { return $true }
    # its own wake queue (Invardia ruling 2026-12-05: within EVENTS-WAKE-1 / STANDING-PERMISSION-1, a dedicated queue)
    if (($Row -replace '\s*\[[^\]]*\]\s*$', '') -cmatch '^Storage Queue Data (Message Processor|Reader)@<st>/queues/sit-imagepatch$') { return $true }
    $name, $scope = ($Row -replace '\s*\[[^\]]*\]\s*$', '') -split '@', 2
    $name = "$name".Trim(); $scope = "$scope".Trim()
    if ($name -notin $script:SitPatchRolesAllowed) { return $false }
    switch -Regex ($scope) {
        '^<acr>$' { return $name -in 'AcrPull', 'Container Registry Tasks Contributor' }
        '^<caj>/(caj-sit-[a-z0-9-]+)$' { return $name -eq 'Container Apps Jobs Contributor' -and $Matches[1] -notin $script:SitPatchExcludedJobs -and $Matches[1] -notin $script:SitInternalOnlyJobs }
        '^<ca>/ca-sit-web$' { return $name -eq 'Container Apps Contributor' }
    }
    $false
}
function Get-SitInstallRights {
    <# The rights file as THIS install uses it. internal = the file unchanged (the same object). A customer: without the
       vendor-only roles, without any right on a vendor-only container job, the host role without the vendor's fixed server
       (servers are granted at enrollment), and the deploy role as the Support app (-DeployPrincipalId).
       -SupportQuery (lane l44a, PRIVATE-SUPPORT-READ-1): the support-query read identity's role (featureKey support-query)
       is kept ONLY when $true (Test-SitSupportQueryOn: the install setting supportQuery = on); default off = dropped, so
       no deploy creates or grants it. #>
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)]$Rights, [string]$DeployPrincipalId, [bool]$SupportQuery = $false)
    Assert-SitInstallProfile $Profile
    $copy = $Rights | ConvertTo-Json -Depth 30 | ConvertFrom-Json
    if (-not $SupportQuery) {
        # off: the read identity's role and every row of another role that serves it ('[when: support-query]': the Support
        # app's sender on the job's queue) are left out - nothing of the read path is created or granted
        $copy.roles = @($copy.roles | Where-Object { -not ($_.PSObject.Properties['featureKey'] -and "$($_.featureKey)" -ceq $script:SitSupportQueryFeature) })
        foreach ($r in @($copy.roles)) { if ($r.PSObject.Properties['rights'] -and $r.rights -and $r.rights.PSObject.Properties['azure']) { $r.rights.azure = @(@($r.rights.azure) | Where-Object { "$_" -notmatch '\[when:\s*support-query\]' }) } }
    }
    if ($Profile.Kind -eq 'internal') {
        # the internal install: the file, without the roles and the rights only a customer install gets
        $copy.roles = @($copy.roles | Where-Object { -not ($_.PSObject.Properties['customerOnly'] -and $_.customerOnly) })
        foreach ($r in @($copy.roles)) { if ($r.PSObject.Properties['rights'] -and $r.rights -and $r.rights.PSObject.Properties['azure']) { $r.rights.azure = @(@($r.rights.azure) | Where-Object { $_ -notmatch $script:SitCustomerOnlyRightRx }) } }
        # INTERNAL-VIA-SUPPORT (owner decision c5ee0575): the deploy role is the identity that runs the deploy - the Invardia
        # Support app (-DeployPrincipalId), as at a customer. The file's principal (the Tier-0 management identity) is never
        # granted to again: no -DeployPrincipalId = no principal, and Deploy-ScheduleITBase refuses the role. Its rights are
        # the customer's: opened for the install run and closed at its end (Close-SitInstallGrants; Invardia ruling 2026-12-08)
        foreach ($r in @($copy.roles | Where-Object role -eq 'deploy')) {
            $dp = $(if ($DeployPrincipalId) { $DeployPrincipalId } else { $null })
            if ($r.PSObject.Properties['principalId']) { $r.principalId = $dp } else { $r | Add-Member -NotePropertyName principalId -NotePropertyValue $dp }
            $r.identity = 'the Invardia Support app of the internal install''s Support environment (for the install run only)'
        }
        return $copy
    }
    $drop = @($copy.roles | Where-Object { $_.role -in $script:SitInternalOnlyRoles })
    $dropJobs = @(@($drop | ForEach-Object { ("$($_.job)" -split '\s')[0] } | Where-Object { $_ -match '^caj-sit-[a-z0-9-]+$' }) + $script:SitInternalOnlyJobs | Sort-Object -Unique)
    $keep = @(foreach ($r in @($copy.roles | Where-Object { $_.role -notin $script:SitInternalOnlyRoles })) {
        if ($r.PSObject.Properties['rights'] -and $r.rights -and $r.rights.PSObject.Properties['azure']) {
            $r.rights.azure = @(@($r.rights.azure) | Where-Object { -not ($_ -match '@<caj>/(caj-sit-[a-z0-9-]+)' -and $Matches[1] -in $dropJobs) } |
                Where-Object { -not ($_ -match '@<st>/queues/([a-z0-9-]+)' -and $Matches[1] -in $script:SitInternalOnlyQueues) })
        }
        if ($r.PSObject.Properties['rights'] -and $r.rights) {
            foreach ($k in 'azure', 'graph', 'appRoles') { if ($r.rights.PSObject.Properties[$k]) { $r.rights.$k = @(@($r.rights.$k) | Where-Object { "$_" -notmatch $script:SitVendorOnlyRightRx }) } }
        }
        if ($r.role -eq 'host') {
            foreach ($k in 'principalId', 'appId') { if ($r.PSObject.Properties[$k]) { $r.$k = $null } }
        }
        if ($r.role -eq 'image-patch') {
            # Invardia ruling 2026-12-05 (1.2.23): a customer's image patch holds BUILT-IN roles only, on ITS registry, ITS
            # caj-sit-* that run our images (never caj-sit-support) and ITS ca-sit-web - nothing else is granted. A row
            # still waiting for a ruling ('[when: ...]') stays listed and is never granted (Deploy-ScheduleITBase skips it).
            $r.rights.azure = @(@($r.rights.azure) | Where-Object { Test-SitPatchRightAllowed "$_" })
            foreach ($k in 'sql', 'keyVault', 'graph', 'exchange', 'groups', 'appRoles') { if ($r.rights.PSObject.Properties[$k]) { $r.rights.$k = @() } }
        }
        if ($r.role -eq 'deploy') {
            if ($r.PSObject.Properties['principalId']) { $r.principalId = $(if ($DeployPrincipalId) { $DeployPrincipalId } else { $null }) }
            else { $r | Add-Member -NotePropertyName principalId -NotePropertyValue $(if ($DeployPrincipalId) { $DeployPrincipalId } else { $null }) }
            $r.identity = 'the Invardia Support app of the customer tenant'
        }
        $r
    })
    $copy.roles = $keep
    $copy
}

function Test-SitSupportQueryOn {
    <# Pure (lane l44a, PRIVATE-SUPPORT-READ-1). $true only when the install's facts say supportQuery = 'on' (written by
       deploy\Deploy-ScheduleITBase.ps1 -SupportQuery on, once the owner has decided the new rights); anything else = off. #>
    param([AllowNull()]$Facts)
    if ($null -eq $Facts) { return $false }
    "$(Get-SitInstallFactValue -Facts $Facts -Key 'supportQuery')" -ceq 'on'
}

function Get-SitInstallFactValue([Parameter(Mandatory)]$Facts, [Parameter(Mandatory)][string]$Key) {
    if ($Facts -is [System.Collections.IDictionary]) { if ($Facts.Contains($Key)) { return $Facts[$Key] } else { return $null } }
    $p = $Facts.PSObject.Properties[$Key]; if ($p) { $p.Value } else { $null }
}

function Assert-SitInstallFacts {
    # facts belong to the profile: the same tenant / subscription / resource group; a customer's name their install, the
    # internal install's never name a customer install
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)]$Facts)
    Assert-SitInstallProfile $Profile
    foreach ($k in @(@('tenantId', 'TenantId'), @('subscriptionId', 'SubscriptionId'), @('resourceGroup', 'ResourceGroup'))) {
        $have = "$(Get-SitInstallFactValue $Facts $k[0])"
        if ($have -and $have -ne "$($Profile.($k[1]))") { throw "the facts name $($k[0]) $have, install '$($Profile.Name)' is $($Profile.($k[1])) - refused (a facts file of another install)" }
    }
    $ins = "$(Get-SitInstallFactValue $Facts 'install')"
    if ($Profile.Kind -eq 'internal' -and $ins -and $ins -ne 'internal') { throw "the facts are install '$ins''s - never the internal install's facts file" }
    if ($Profile.Kind -ne 'internal' -and $ins -ne $Profile.Name) { throw "the facts are $(if ($ins) { "install '$ins''s" } else { "the internal install's" }), not install '$($Profile.Name)''s - refused" }
}

function Read-SitInstallFacts {
    # the install's facts (what Deploy-ScheduleITBase wrote), checked against the profile
    param([Parameter(Mandatory)]$Profile)
    Assert-SitInstallProfile $Profile
    if (-not (Test-Path -LiteralPath $Profile.FactsPath)) { throw "no facts for install '$($Profile.Name)' ($($Profile.FactsLabel)) - run deploy\Deploy-ScheduleITBase.ps1 -Install $($Profile.Name) first" }
    $f = Get-Content -LiteralPath $Profile.FactsPath -Raw | ConvertFrom-Json
    Assert-SitInstallFacts -Profile $Profile -Facts $f
    # a customer install's data store is ITS OWN: never the SIT_SQL this host may carry for the internal install
    # (ScheduleIT.Common reads ProgramData\ScheduleIT\store.json at import - on the support host that is the internal SQL)
    if ($Profile.Kind -ne 'internal') {
        $env:SIT_SQL_CONNECTION = $null
        $env:SIT_SQL = if ($f.PSObject.Properties['store'] -and $f.store -eq 'sql' -and $f.PSObject.Properties['sqlServer'] -and $f.sqlServer) { "$($f.sqlServer)/$($f.sqlDatabase)" } else { $null }
    }
    $f
}

# ---- INTERNAL-CONFIG-STORE (1) + (2) + (4), 1.2.48: a deploy never drops the data store or the package-runner mailbox ------
function Get-SitLiveEnvValue {
    <# Pure. The value of env -Name in a container app / job as ARM returns it (-Resource: properties.template.containers[0]),
       '' when it has none. #>
    param($Resource, [Parameter(Mandatory)][string]$Name)
    if (-not $Resource -or -not $Resource.properties -or -not $Resource.properties.template) { return '' }
    $c = @($Resource.properties.template.containers)[0]
    if (-not $c) { return '' }
    "$(@(@($c.env) | Where-Object { $_ -and "$($_.name)" -eq $Name })[0].value)".Trim()
}
function Resolve-SitDeployStore {
    <# Pure. The SIT_SQL a deploy sets on every cloud job / the portal, from the install's facts (-Facts, -Label = its file) and
       what the RUNNING install's jobs / app carry (-LiveSql, every SIT_SQL value read; '' = none). Returns { Sql ('' = no SQL
       store); Source facts | live; Line }:
         facts store = sql            -> the facts' sqlServer/sqlDatabase (refused when either is missing)
         facts store = something else -> no SQL, unless the running install uses SQL: then REFUSED (a deploy never removes
                                         SIT_SQL; tools\Switch-SitStore.ps1 is the one way to change the store)
         facts without store          -> the running install's ONE SQL store (said loudly), else REFUSED: a config without
                                         `store` is never deployed blind (the 1.2.47 ring 0 deploy dropped SIT_SQL that way) #>
    # -StoreSwitch: tools\Switch-SitStore.ps1's own redeploys (SIT_STORE_SWITCH=1) - the one way the store may change
    param([Parameter(Mandatory)]$Facts, [string]$Label = 'the install''s facts', [string[]]$LiveSql = @(), [switch]$StoreSwitch)
    $live = @($LiveSql | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    $store = if ($Facts.PSObject.Properties['store']) { "$($Facts.store)".Trim() } else { '' }
    $fix = 'copy the main checkout''s internal\ (a release / lane worktree reads it from there), or run deploy\Deploy-ScheduleITBase.ps1 and deploy\Deploy-SitSql.ps1 for this install'
    if ($store -eq 'sql') {
        $srv = if ($Facts.PSObject.Properties['sqlServer']) { "$($Facts.sqlServer)".Trim() } else { '' }
        $db = if ($Facts.PSObject.Properties['sqlDatabase']) { "$($Facts.sqlDatabase)".Trim() } else { '' }
        if (-not $srv -or -not $db) { throw "$Label says store sql but names no sqlServer / sqlDatabase - refused: $fix" }
        $v = "$srv/$db"
        $other = @($live | Where-Object { $_ -ne $v })
        return [pscustomobject]@{ Sql = $v; Source = 'facts'; Line = "data store: SQL $v ($Label)$(if ($other) { " - the running install also used $($other -join ', '); this deploy sets $v" })" }
    }
    if ($store) {
        if ($live -and $StoreSwitch) { return [pscustomobject]@{ Sql = ''; Source = 'facts'; Line = "data store: $store ($Label) - the store switch takes SIT_SQL $($live -join ', ') off" } }
        if ($live) { throw "$Label says store '$store', but the running install uses SQL ($($live -join ', ')) - a deploy never removes SIT_SQL from a job that has it (STOP); switch the store only with tools\Switch-SitStore.ps1, or $fix" }
        return [pscustomobject]@{ Sql = ''; Source = 'facts'; Line = "data store: $store ($Label)" }
    }
    if ($live.Count -eq 1) { return [pscustomobject]@{ Sql = $live[0]; Source = 'live'; Line = "data store: $Label names no store - kept the running install's SQL $($live[0]) (never dropped); $fix" } }
    if ($live.Count -gt 1) { throw "$Label names no store and the running install's jobs use different SQL stores ($($live -join ', ')) - refused: $fix" }
    throw "$Label names no data store (store) and no running job carries one - refused, a deploy without it would run every job without its data: $fix"
}
function Assert-SitKeepsSqlStore {
    <# Pure. INTERNAL-CONFIG-STORE (2): the env a deploy is about to PUT on -Name (-Env, the list of { name; value }) against the
       job / app as it runs now (-Live, its ARM GET; $null = new): a PUT that would REMOVE SIT_SQL from one that has it = STOP
       (throws before the PUT). #>
    param([Parameter(Mandatory)][string]$Name, $Live, [object[]]$Env = @(), [switch]$StoreSwitch)
    $had = Get-SitLiveEnvValue -Resource $Live -Name 'SIT_SQL'
    if (-not $had -or $StoreSwitch) { return }
    $will = "$(@(@($Env) | Where-Object { $_ -and "$($_.name)" -eq 'SIT_SQL' })[0].value)".Trim()
    if (-not $will) { throw "STOP: $Name runs with SIT_SQL $had and this deploy would remove it - nothing more is deployed (a deploy never drops the data store; check the install's facts: store / sqlServer / sqlDatabase)" }
}
function Resolve-SitDeployPkgMailbox {
    <# Pure. INTERNAL-CONFIG-STORE (4): the package runner's ONE mailbox a deploy sets (SIT_PKG_MAILBOX on caj-sit-pkg-mail-send):
       the facts' pkgMailbox, else the RUNNING runner's (-Live), so a config without it never takes the mail-send runner off.
       Returns { Mailbox ('' = none); Source facts | live | none; Line }. #>
    param([Parameter(Mandatory)]$Facts, [AllowEmptyString()][string]$Live = '', [string]$Label = 'the install''s facts')
    $rx = '^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$'
    $f = if ($Facts.PSObject.Properties['pkgMailbox']) { "$($Facts.pkgMailbox)".Trim() } else { '' }
    if ($f -match $rx) { return [pscustomobject]@{ Mailbox = $f; Source = 'facts'; Line = '' } }
    if ("$Live".Trim() -match $rx) { return [pscustomobject]@{ Mailbox = "$Live".Trim(); Source = 'live'; Line = "the package runner's mailbox: $Label names none - kept the running mail-send runner's $("$Live".Trim()) (never dropped)" } }
    [pscustomobject]@{ Mailbox = ''; Source = 'none'; Line = '' }
}

function Save-SitInstallFacts {
    # writes the facts to the profile's OWN path only (recomputed from its name), after the same checks
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)]$Facts, [int]$Depth = 6)
    Assert-SitInstallProfile $Profile
    Assert-SitInstallFacts -Profile $Profile -Facts $Facts
    $path = Get-SitInstallFactsPath -Name $Profile.Name -Repo $Profile.Repo
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $Facts | ConvertTo-Json -Depth $Depth | Set-Content -LiteralPath $path -Encoding utf8
}

# ---- a verified release package (the installer runs the deploys from INSIDE the signed release; no git there) -------
function Get-SitPackageInfo {
    # SIT-PACKAGE.json in a tree without .git = a verified release package (support\Install-ScheduleIT.ps1 writes it after
    # the signature and SHA-256 checks): { version, commit, sequence, ring }. $null = a git working tree (the vendor's).
    param([Parameter(Mandatory)][string]$Repo)
    $p = Join-Path $Repo 'SIT-PACKAGE.json'
    if ((Test-Path -LiteralPath (Join-Path $Repo '.git')) -or -not (Test-Path -LiteralPath $p)) { return $null }
    $j = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
    if ("$($j.commit)" -notmatch '^[0-9a-f]{7,40}$' -or "$($j.version)" -notmatch '^\d+(\.\d+){2,3}$') { throw "SIT-PACKAGE.json names no commit / version - not a verified release package" }
    $j
}
function Get-SitTreeText {
    # a COMMITTED file's text: git show <commit>:<path> in a git tree; the file itself in a verified release package
    # (whose files are that commit). $null = not there.
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$Path)
    if (Get-SitPackageInfo -Repo $Repo) {
        $f = Join-Path $Repo ($Path -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $f -PathType Leaf) { return ([IO.File]::ReadAllText($f) -replace "`r`n", "`n").TrimEnd("`n") } else { return $null }
    }
    $t = (git -C $Repo show "$($Commit):$Path") -join "`n"
    if ($LASTEXITCODE) { return $null }
    $t
}
function Get-SitTreeFiles {
    # the committed files directly in a folder, as <dir>/<name>: git ls-tree in a git tree; the folder in a package
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$Dir)
    $d = $Dir.TrimEnd('/')
    if (Get-SitPackageInfo -Repo $Repo) {
        $p = Join-Path $Repo $d
        return @(if (Test-Path -LiteralPath $p) { Get-ChildItem -LiteralPath $p -File | Sort-Object Name | ForEach-Object { "$d/$($_.Name)" } })
    }
    @(git -C $Repo ls-tree --name-only "$Commit" "$d/")
}

# ---- a customer admin's browser install reaches Azure SQL from their computer (install review H3) ----------------------
function Get-SitClientIpFromSqlError {
    # the caller's public address from Azure SQL's refusal ("Client with IP address 'x' is not allowed ...") - pure
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if ("$Text" -match "IP address '([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9a-fA-F:]{2,39})'") { $Matches[1] } else { $null }
}
function Open-SitInstallerSqlFirewall {
    <# -Probe (one harmless read) first: when Azure SQL refuses this computer's address, a temporary firewall rule
       sit-installer-<yyyyMMddHHmm> for exactly that address is added, said in plain words, and waited for (up to 5 min).
       Returns the rule's name, or $null when none was needed. #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$ServerId, [Parameter(Mandatory)][scriptblock]$Probe, [datetime]$NowUtc = [datetime]::UtcNow, [int]$WaitSeconds = 300)
    # a rule an earlier, interrupted install left behind is removed first (security review L-A)
    $rules = @(try { @((Invoke-SitRest -Uri "https://management.azure.com$ServerId/firewallRules?api-version=2023-08-01-preview" -Auth $Auth).value) } catch { @() })
    foreach ($old in @($rules | Where-Object { "$($_.name)" -match '^sit-installer-\d{12}$' })) { Close-SitInstallerSqlFirewall -Auth $Auth -ServerId $ServerId -Name "$($old.name)" }
    try { & $Probe; return $null } catch { $ip = Get-SitClientIpFromSqlError "$($_.Exception.Message)"; if (-not $ip) { throw } }
    $name = 'sit-installer-' + $NowUtc.ToString('yyyyMMddHHmm')
    Write-SitLog "Azure SQL does not let this computer ($ip) in - a temporary firewall rule $name opens it for this install, and is removed at the end" WARN
    $null = Invoke-SitRest -Method PUT -Uri "https://management.azure.com$ServerId/firewallRules/$name`?api-version=2023-08-01-preview" -Auth $Auth -Body @{ properties = @{ startIpAddress = $ip; endIpAddress = $ip } }
    for ($i = 0; ; $i++) {
        try { & $Probe; break }
        catch {
            if ($i -ge [math]::Ceiling($WaitSeconds / 15) -or -not (Get-SitClientIpFromSqlError "$($_.Exception.Message)")) {
                # the caller never gets the rule's name when this fails: it is removed HERE, never left open (security review L-A)
                $err = $_; Close-SitInstallerSqlFirewall -Auth $Auth -ServerId $ServerId -Name $name; throw $err
            }
            Start-Sleep -Seconds 15
        }
    }
    Write-SitLog "firewall rule $name is in place" OK
    $name
}
function Close-SitInstallerSqlFirewall {
    # removes the installer's temporary rule; a failure is said with the way out (never a silent rule left open)
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$ServerId, [Parameter(Mandatory)][string]$Name)
    try { $null = Invoke-SitRest -Method DELETE -Uri "https://management.azure.com$ServerId/firewallRules/$Name`?api-version=2023-08-01-preview" -Auth $Auth; Write-SitLog "temporary firewall rule $Name removed" OK }
    catch { Write-SitLog "the temporary firewall rule $Name could NOT be removed - delete it by hand on the SQL server (Networking): $(("$_" -split "`n")[0])" ERROR }
}

function Invoke-SitStorageRightWait {
    # runs -Action; a storage 403 AuthorizationPermissionMismatch (a role assignment still spreading) is waited for and the
    # action run again, up to -Seconds (about 5 minutes); anything else, or the wait running out, throws - said plainly
    param([Parameter(Mandatory)][scriptblock]$Action, [string]$What = 'the storage write', [int]$Seconds = 300, [int]$Every = 15)
    for ($i = 0; ; $i++) {
        try { return (& $Action) }
        catch {
            $m = "$($_.Exception.Message)"
            if ($m -notmatch 'HTTP 403' -or $m -notmatch 'AuthorizationPermissionMismatch|AuthorizationFailure') { throw }
            if ($i -ge [math]::Ceiling($Seconds / $Every)) { throw "$What`: the storage right granted by the base deploy has not reached the storage account after $([int]($Seconds / 60)) minutes - run the step again in a few minutes" }
            if ($i -eq 0) { Write-SitLog "$What`: the storage right is still spreading in Azure - waiting (up to $([int]($Seconds / 60)) minutes)" WARN }
            Start-Sleep -Seconds $Every
        }
    }
}

function Get-SitArmProvisioningError {
    # Azure's own error text of a resource that failed to provision (pure): the fields ARM fills for it, else ''
    param($Resource)
    if (-not $Resource) { return '' }
    $p = $Resource.PSObject.Properties['properties']; $p = if ($p) { $p.Value } else { $null }
    foreach ($c in @(
            $(if ($p -and $p.PSObject.Properties['provisioningError']) { $p.provisioningError })
            $(if ($p -and $p.PSObject.Properties['deploymentErrors']) { $p.deploymentErrors })
            $(if ($p -and $p.PSObject.Properties['error']) { $p.error })
            $(if ($Resource.PSObject.Properties['error']) { $Resource.error }))) {
        if ($null -eq $c) { continue }
        $t = if ($c -is [string]) { $c } elseif ($c.PSObject.Properties['message']) { "$(if ($c.PSObject.Properties['code'] -and $c.code) { "$($c.code): " })$($c.message)" } else { ($c | ConvertTo-Json -Depth 5 -Compress) }
        if ("$t".Trim()) { return "$t".Trim() }
    }
    ''
}
function Wait-SitContainerAppsEnvironment {
    <# The Container Apps environment (cae-sit) until it is Succeeded (1.2.29; a customer install 2026-12-05 21:36: Azure was slow,
       still "Waiting" after 15 min, nothing was wrong). Waits up to -Minutes (45) while Azure says Waiting / InProgress /
       ScheduledForCreate (or Updating, or not readable yet right after the create), and says so every -SayEveryMinutes;
       stops AT ONCE only on Failed / Canceled, with Azure's own error. -Get returns the resource ($null = not there yet);
       -Sleep and -Now are test seams. Returns the resource. #>
    param([Parameter(Mandatory)][scriptblock]$Get, [string]$Name = 'cae-sit', [int]$Minutes = 45, [int]$PollSeconds = 20, [int]$SayEveryMinutes = 3,
          [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s }, [scriptblock]$Now = { [datetime]::UtcNow })
    $start = & $Now; $lastSay = $start; $state = ''
    while ($true) {
        $r = & $Get
        $state = if ($r -and $r.PSObject.Properties['properties'] -and $r.properties.PSObject.Properties['provisioningState']) { "$($r.properties.provisioningState)" } else { '' }
        if ($state -eq 'Succeeded') { return $r }
        if ($state -in 'Failed', 'Canceled') {
            $e = Get-SitArmProvisioningError $r
            throw "the Container Apps environment $Name is $state in Azure$(if ($e) { ": $e" } else { ' (Azure gave no error text)' }) - fix the cause and run the install again"
        }
        $at = & $Now; $waited = $at - $start   # never $now: PowerShell names are case-blind and -Now is the clock
        if ($waited.TotalMinutes -ge $Minutes) {
            throw "the Container Apps environment $Name is still $(if ($state) { $state } else { 'not readable' }) in Azure after $Minutes minutes (Azure is slow; nothing failed) - run the install again later: every step is safe to repeat"
        }
        if (($at - $lastSay).TotalMinutes -ge $SayEveryMinutes) {
            Write-SitLog "the Container Apps environment $Name is $(if ($state) { $state } else { 'not readable yet' }) in Azure - waited $([int][math]::Floor($waited.TotalMinutes)) of up to $Minutes minutes (Azure can be slow here; nothing is wrong)" WARN
            $lastSay = $at
        }
        & $Sleep $PollSeconds
    }
}

function ConvertFrom-SitOpenGrant {
    <# One install-time grant the run opened (the facts' openGrants; pure): "<role assignment id>|<role>" or
       "group:<group id>:<member id>|<what>". Returns { Kind = arm | group; Id; GroupId; MemberId; What }. Anything else
       is refused - the close removes only what the open recorded. #>
    param([Parameter(Mandatory)][string]$Entry)
    $id, $what = $Entry -split '\|', 2
    if ($id -cmatch '^group:([0-9a-fA-F-]{36}):([0-9a-fA-F-]{36})$') {
        return [pscustomobject]@{ Kind = 'group'; Id = $id; GroupId = $Matches[1]; MemberId = $Matches[2]; What = $(if ($what) { $what } else { 'a group membership' }) }
    }
    # ARM answers ids in either case (resourcegroups / resourceGroups): the shape is checked case-insensitive
    if ($id -match '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/.+/providers/Microsoft\.Authorization/roleAssignments/[0-9a-fA-F-]{36}$' -or $id -match '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.Authorization/roleAssignments/[0-9a-fA-F-]{36}$') {
        $scope = ($id -replace '/providers/Microsoft\.Authorization/roleAssignments/.*$', '') -replace '^.*/providers/', ''
        return [pscustomobject]@{ Kind = 'arm'; Id = $id; GroupId = $null; MemberId = $null; What = "$(if ($what) { $what } else { 'a role' }) on $scope" }
    }
    throw "'$Entry' is not an install-time grant this install opened - nothing is removed"
}
function Close-SitOpenGrants {
    <# Removes exactly the recorded install-time grants and reads each back (a group membership: the group's members; a
       role assignment: GET answers 404). Returns { Closed = @({ what; closedUtc }); Left = @(entries not read back as gone) }.
       An entry the close does not know is refused before anything is removed. #>
    param([Parameter(Mandatory)][hashtable]$Auth, [string[]]$Entries = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $parsed = @(foreach ($e in @($Entries | Where-Object { $_ })) { [pscustomobject]@{ Entry = $e; Grant = (ConvertFrom-SitOpenGrant $e) } })
    $closed = [System.Collections.Generic.List[object]]::new(); $left = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $parsed) {
        $g = $p.Grant
        try {
            if ($g.Kind -eq 'group') {
                try { $null = Invoke-SitGraph -Method DELETE -Path "groups/$($g.GroupId)/members/$($g.MemberId)/`$ref" -Auth $Auth } catch { if ("$_" -notmatch 'HTTP 404') { throw } }
                $gone = $g.MemberId -notin @(Invoke-SitGraph -Path "groups/$($g.GroupId)/members?`$select=id" -Auth $Auth -All | ForEach-Object { "$($_.id)" })
            } else {
                try { $null = Invoke-SitRest -Method DELETE -Uri "https://management.azure.com$($g.Id)?api-version=2022-04-01" -Auth $Auth } catch { if ("$_" -notmatch 'HTTP 404') { throw } }
                $gone = try { $null = Invoke-SitRest -Uri "https://management.azure.com$($g.Id)?api-version=2022-04-01" -Auth $Auth -MaxRetries 1; $false } catch { "$_" -match 'HTTP 404' }
            }
        } catch { $gone = $false; Write-SitLog "$($g.What): not closed - $(("$_" -split "`n")[0])" ERROR }
        if ($gone) { $closed.Add([ordered]@{ what = $g.What; closedUtc = $NowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ') }); Write-SitLog "closed and read back: $($g.What)" OK }
        else { $left.Add($p.Entry) }
    }
    [pscustomobject]@{ Closed = @($closed); Left = @($left) }
}
# The install-time grants are kept in their OWN file next to the facts, written the moment a grant is about to be made
# (install review HIGH, 2026-12-04): a run that stops anywhere - also before the base deploy writes its facts - leaves
# every grant it made on record for the close. <name>.open-grants.json = { open: [entries], closed: [{ what, closedUtc }] }.
function Get-SitOpenGrantsPath {
    # every install, the internal one too (INTERNAL-VIA-SUPPORT, Invardia ruling 2026-12-08: its install-time grants are
    # opened for the run and closed at its end, as at a customer): internal = internal\internal.open-grants.json
    param([Parameter(Mandatory)]$Profile)
    Join-Path (Split-Path -Parent $Profile.FactsPath) "$($Profile.Name).open-grants.json"
}
function Read-SitOpenGrants {
    # the record (and any openGrants an older facts file still holds)
    param([Parameter(Mandatory)]$Profile)
    $p = Get-SitOpenGrantsPath $Profile
    $r = if (Test-Path -LiteralPath $p) { Get-Content -LiteralPath $p -Raw | ConvertFrom-Json } else { $null }
    $open = @(if ($r) { @($r.open) }) + @(if (Test-Path -LiteralPath $Profile.FactsPath) { @((Get-Content -LiteralPath $Profile.FactsPath -Raw | ConvertFrom-Json).PSObject.Properties['openGrants'].Value) })
    [pscustomobject]@{ open = @($open | Where-Object { $_ } | ForEach-Object { "$_" } | Select-Object -Unique); closed = @(if ($r) { @($r.closed | Where-Object { $_ }) }) }
}
function Save-SitOpenGrants {
    param([Parameter(Mandatory)]$Profile, [string[]]$Open = @(), [object[]]$Closed = @())
    $p = Get-SitOpenGrantsPath $Profile
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p) | Out-Null
    [ordered]@{ open = @($Open | Where-Object { $_ } | Select-Object -Unique); closed = @(@($Closed | Where-Object { $_ }) | Select-Object -Last 50) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $p -Encoding utf8
}
function Add-SitOpenGrantRecord {
    # records one install-time grant AT ONCE (before it is made); kept once; only the two shapes the close knows
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)][string]$Entry)
    $null = ConvertFrom-SitOpenGrant $Entry
    $r = Read-SitOpenGrants $Profile
    Save-SitOpenGrants -Profile $Profile -Open (@($r.open) + $Entry) -Closed $r.closed
}
function Select-SitDeployRoleSweep {
    <# Pure. The fallback of the close (install review HIGH): the role assignments of the identity that ran a Support-app
       install that hold one of the deploy role's roles on THIS install's resource group itself, its storage account
       stsit<token> or its vault kv-sit-<token> (re-check LOW 2: a resource group shared with another product is never
       touched). Never the Support app's standing sender (another role). Returns their ids. #>
    param([object[]]$Assignments = @(), [Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string[]]$RoleDefinitionIds,
          [Parameter(Mandatory)][ValidatePattern('^([0-9a-f]{6}|[0-9a-f]{12})$')][string]$Token)
    $rg = $ResourceGroupId.TrimEnd('/').ToLowerInvariant()
    $mine = @("$rg/providers/microsoft.storage/storageaccounts/stsit$Token", "$rg/providers/microsoft.keyvault/vaults/kv-sit-$Token")
    @(foreach ($a in @($Assignments | Where-Object { $_ })) {
        $sc = "$($a.properties.scope)".TrimEnd('/').ToLowerInvariant()
        $rd = ("$($a.properties.roleDefinitionId)" -split '/')[-1].ToLowerInvariant()
        if ("$($a.properties.principalId)" -ne $PrincipalId) { continue }
        if ($sc -ne $rg -and -not @($mine | Where-Object { $sc -eq $_ -or $sc.StartsWith("$_/") }).Count) { continue }
        if ($rd -notin @($RoleDefinitionIds | ForEach-Object { "$_".ToLowerInvariant() })) { continue }
        "$($a.id)"
    })
}

# DEPLOY-REPORT-1 (framework, owner 2026-12-03): one complete report at the end of a customer install, in five parts
function ConvertTo-SitDanishTime([datetime]$Utc) {
    $tz = try { [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Copenhagen') } catch { [TimeZoneInfo]::FindSystemTimeZoneById('Romance Standard Time') }
    [TimeZoneInfo]::ConvertTimeFromUtc([datetime]::SpecifyKind($Utc, [DateTimeKind]::Utc), $tz).ToString('yyyy-MM-dd HH:mm:ss') + ' (Danish time)'
}
function Get-SitReportRights {
    <# Pure. Every identity's rights as this install has them, one line per identity and right, in the rights file's own
       words: "<identity>: <right>" - azure, graph and sql rights, the support roles included. #>
    param([Parameter(Mandatory)]$Rights, $SqlGrants, [System.Collections.IDictionary]$Names = @{})
    # the install's REAL resource names in place of the rights file's placeholders (install review LOW)
    $real = { param([string]$s) foreach ($k in @('kv-sit-<t>', 'sql-sit<t>', '<pkg-reader-rgs>', '<caj>/', '<ca>/', '<sql>', '<st>', '<kv>', '<acr>', '<rg>')) { if ($Names.Contains($k) -and "$($Names[$k])") { $s = $s.Replace($k, "$($Names[$k])") } }; $s }
    $supportWho = 'the Invardia Support app (standing, with the customer''s consent; SUPPORT-ACCESS-1, owner 2026-11-04: "customer can control it through invardia customer portal"; SECAUDIT-1a 4b, owner 2026-10-31: "we must be able to support all customers with the support app if they agreed with support app")'
    $deployWho = 'the identity that ran the install (opened for the run and closed at its end; SECAUDIT-1a, owner 2026-10-31: the Support app''s access becomes just-in-time)'
    # the SQL rights from deploy/sql/grants.json (what ships in a release package), and the support grant job's own
    if ($SqlGrants) {
        foreach ($sec in 'objects', 'database') { foreach ($p in @($SqlGrants.$sec.PSObject.Properties)) { foreach ($g in @($p.Value)) { "SQL role $($p.Name): $g" } } }
        'SQL role sit_support (id-sit-support): EXECUTE ON sitsupport.usp_SupportOpen, sitsupport.usp_SupportClose (signed), sitsupport.usp_SupportApproveSetting (deploy/sql/004-support.sql; SUPPORT-CHANGE-SIGNED-1 point 5: the verified-approval row (option B); Invardia ruling 2026-12-11: in-product, one narrow procedure, the sitsupport schema DENY kept)'
        'SQL role sit_watcher (id-sit-watcher): EXECUTE ON sitsupport.usp_SupportSessions (deploy/sql/004-support.sql; SUPPORT-ACCESS-1 point 3 telemetry (SupportSessions + sessionId); Invardia ruling 2026-12-11: in-product, one narrow read procedure, the sitsupport schema DENY kept)'
        "SQL role db_owner: $supportWho ONLY during an open support session, at most 8 h (sitsupport.usp_SupportOpen / sitsupport.usp_SupportClose)"
    }
    @(foreach ($r in @($Rights.roles)) {
        $who = if ("$($r.identity)" -match '^id-sit-[a-z0-9-]+$') { "$($r.identity)" }
            elseif ($r.role -eq 'support-app') { $supportWho }
            elseif ($r.role -eq 'deploy') { $deployWho }
            elseif ("$($r.identity)") { "$($r.identity) (role $($r.role))" } else { "role $($r.role)" }
        foreach ($k in 'azure', 'graph', 'sql') { foreach ($x in @($r.rights.$k | Where-Object { $_ })) { "${who}: $(& $real $x)" } }
    })
}
function New-SitDeployReport {
    <# Pure. The report text: 1 who / where, 2 addresses (read back live), 3 what was created (resources, identities,
       rights, the Support app's own grants and whether they were closed), 4 result + times (Danish time), 5 next steps. #>
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)]$Facts, $Web, [string[]]$RightsLines = @(), [string]$SubscriptionName = '',
          [string]$Version = '', [string]$LicenceId = '', [object[]]$Addresses = @(), [Parameter(Mandatory)][datetime]$StartedUtc,
          [Parameter(Mandatory)][datetime]$EndedUtc, [string]$StoppedAt = '', [string]$Why = '', [string]$CloseError = '', [string]$By = '', [string[]]$GrantsOpen = @(), [object[]]$GrantsClosed = @(),
          # the installer's job list seed (CLOUD-ONLY-1, installer 1.0.5+): "job list: seeded empty" / "present, kept" / ...
          [string]$JobListLine = '',
          # installer 1.0.7 (1.2.29): its own facts for part 1 - where the ring came from, the edition it was run as
          [string[]]$InstallerLines = @(),
          # installer 1.0.7 (SUPPORT-JIT-SUB-GRANT-1): the Support app's just-in-time subscription grant, for part 3
          [string[]]$SupportGrantLines = @())
    $f = { param($k) Get-SitInstallFactValue -Facts $Facts -Key $k }
    $L = [System.Collections.Generic.List[string]]::new()
    $ok = -not $StoppedAt
    $community = "$($Profile.Edition)" -eq 'community'
    $trial = $Profile.PSObject.Properties['InstallEdition'] -and "$($Profile.InstallEdition)" -eq 'trial'
    $L.Add("ScheduleIT install report - $($Profile.Name) - $(if ($ok) { 'DEPLOYED' } else { 'STOPPED' })"); $L.Add('')
    $L.Add('1. Who / where')
    $L.Add("   company:          $($Profile.Company)")
    $L.Add("   environment:      $(if ($Profile.SupportHandle) { $Profile.SupportHandle } else { '(no Support environment: installed by a customer admin)' })")
    $L.Add("   installed by:     $(if ($By) { $By } elseif ($Profile.Auth -eq 'support') { 'the Invardia Support app' } else { 'a customer admin (browser sign-in)' })")
    $L.Add("   tenant:           $($Profile.TenantId)")
    $L.Add("   subscription:     $(if ($SubscriptionName) { "$SubscriptionName ($($Profile.SubscriptionId))" } else { $Profile.SubscriptionId })")
    $L.Add("   resource group:   $($Profile.ResourceGroup)")
    $L.Add("   region:           $($Profile.Location)$(if ($Profile.SqlLocation -and $Profile.SqlLocation -ne $Profile.Location) { " (SQL in $($Profile.SqlLocation))" })")
    $L.Add('   mode:             public')
    $L.Add("   ring:             $($Profile.Ring)")
    $L.Add("   product:          ScheduleIT $(if ($Version) { $Version } else { '(version not known)' })")
    $L.Add("   edition:          $(if ($community) { 'community; licence: none needed (ScheduleIT Community)' } else { "$($Profile.Edition)$(if ($trial) { ' - the 60-day trial (installed with -Edition Trial)' }); licence: $(if ($LicenceId) { $LicenceId } else { "not assigned yet ($(if ($trial) { 'Invardia issues the trial licence' } else { 'assigned at Invardia' }); the install picks it up by itself)" })" })")
    foreach ($x in @($InstallerLines | Where-Object { "$_".Trim() })) { $L.Add("   $x") }
    $L.Add(''); $L.Add('2. Addresses (read back live)')
    if (-not @($Addresses).Count) { $L.Add('   none yet (the portal was not deployed in this run)') }
    foreach ($a in @($Addresses)) { $L.Add("   $($a.What): $($a.Url) - $($a.Answer)") }
    $L.Add(''); $L.Add('3. What was created')
    foreach ($p in @(@('storage', 'storageAccount'), @('registry', 'registry'), @('Key Vault', 'keyVault'), @('SQL server', 'sqlServer'), @('SQL database', 'sqlDatabase'))) {
        $v = & $f $p[1]; if ($v) { $L.Add("   $($p[0]): $v") }
    }
    $L.Add("   Container Apps environment and workspace: cae-sit, log-sit")
    if ($Web) { $L.Add("   portal: ca-sit-web; app registration ScheduleIT, app id $($Web.appId)$(if ($Web.PSObject.Properties['appOwnerUpdater'] -and $Web.appOwnerUpdater) { ' - owner id-sit-updater (read back)' })$(if ($Web.PSObject.Properties['supportAppOwnerRemoved'] -and $Web.supportAppOwnerRemoved) { '; the Invardia Support app is not an owner (read back)' })") }
    if ($Web -and $Web.PSObject.Properties['supportSpOwnerRemoved'] -and $Web.supportSpOwnerRemoved) { $L.Add('   enterprise app ScheduleIT: the Invardia Support app is not an owner (read back)') }
    if ($Web -and $Web.PSObject.Properties['ownerAction'] -and $Web.ownerAction) { $L.Add("   app registration owner still to set: $($Web.ownerAction)") }
    $ids = & $f 'identities'
    if ($ids) { $L.Add("   identities: $(@($ids.PSObject.Properties.Name | Sort-Object) -join ', ')") }
    $g = & $f 'sqlAdminGroupId'; if ($g) { $L.Add("   SQL admin: the group grp-sit-sql-admins ($g) - the customer's own admins") }
    $sw = & $f 'sqlLoginWaitSeconds'; if ($null -ne $sw) { $L.Add("   SQL sign-in after the admin group change: waited $([int]$sw) s for a fresh token") }
    if ($JobListLine) { $L.Add("   $JobListLine") }
    $sl = & $f 'supportLevel'; if ($sl) { $L.Add("   Invardia support level: $sl$(if ($sl -eq 'none') { ' (the Support app''s sender right on sit-support removed, read back)' })") }
    $L.Add('   rights (one line per identity and right):')
    foreach ($x in @($RightsLines)) { $L.Add("     $x") }
    # DEPLOY-REPORT-1 point 3 (1.2.26): through the Support app these are the rights the Support app GRANTED ITSELF - said
    # as such, with the owner words behind them
    $bySupport = $Profile.Auth -eq 'support' -or "$By" -match 'Invardia Support app'
    $L.Add($(if ($bySupport) { '   the rights the Invardia Support app granted ITSELF for this run (each role + scope; opened for this run, closed at its end and read back - SECAUDIT-1a, owner 2026-10-31: the Support app''s access becomes just-in-time):' }
        else { '   the install''s own grants to the identity that ran it (opened for this run, closed at its end - SECAUDIT-1a):' }))
    $closed = @(@(& $f 'closedGrants') + @($GrantsClosed) | Where-Object { $_ })
    $open = @(@(& $f 'openGrants') + @($GrantsOpen) | Where-Object { $_ } | Select-Object -Unique)
    foreach ($c in $closed) { $L.Add("     closed and read back: $($c.what) ($($c.closedUtc))") }
    foreach ($o in $open) { $L.Add("     STILL OPEN: $((ConvertFrom-SitOpenGrant $o).What) - run deploy\Close-SitInstallGrants.ps1 -Install $($Profile.Name)") }
    if (-not $closed.Count -and -not $open.Count) { $L.Add('     none') }
    if ($CloseError) { $L.Add("     the close stopped: $CloseError") }
    # SUPPORT-JIT-SUB-GRANT-1 (installer 1.0.7, -SupportGrantsSubscription): the subscription right the Support app granted
    # ITSELF for this run - granted, removed and read back (or still open, said loudly)
    foreach ($x in @($SupportGrantLines | Where-Object { "$_".Trim() })) { $L.Add("   $x") }
    $L.Add(''); $L.Add('4. Result and times')
    $L.Add("   started:  $(ConvertTo-SitDanishTime $StartedUtc)")
    $L.Add("   ended:    $(ConvertTo-SitDanishTime $EndedUtc)")
    $d = $EndedUtc - $StartedUtc; $L.Add("   duration: $([int][math]::Floor($d.TotalMinutes)) min $($d.Seconds) s")
    if ($ok) { $L.Add($(if ($community) { '   result:   succeeded - deployed; ScheduleIT Community needs no licence' } else { "   result:   succeeded - deployed, waiting for its $(if ($trial) { 'trial ' })licence to be assigned at Invardia" })) }
    else { $L.Add("   result:   stopped at: $StoppedAt"); $L.Add("   why:      $Why") }
    $L.Add(''); $L.Add('5. Next steps')
    if (-not $ok) { $L.Add('   - fix the cause above and run the same two lines again: every step is safe to repeat') }
    if ($community) { $L.Add("   - nothing to license: the updater takes its updates from the signed Community channel on ring $($Profile.Ring) by itself") }
    elseif ($trial) { $L.Add('   - Invardia issues the 60-day trial licence; the updater asks for it, picks it up by itself and then takes its updates on its ring') }
    else { $L.Add('   - Invardia assigns the licence; the updater picks it up by itself and then takes its updates on its ring') }
    if ($Web) { $L.Add("   - the portal admins sign in at $($Web.url) (Microsoft sign-in; assignment required)") }
    if (-not $community) { $L.Add('   - the customer sets the Invardia Support level (none / read / troubleshoot / setup) in the Invardia customer portal') }
    $L.Add('   - add the customer''s SQL admins to the group grp-sit-sql-admins (break-glass); a server is optional for cloud jobs (CLOUD-ONLY-1): enrol one with the agent installer from the portal only for jobs that run on a server; Get Started and the setup checklist still list a first server (or an Azure runner) as a step')
    if ($Web -and $Web.PSObject.Properties['ownerAction'] -and $Web.ownerAction) { $L.Add("   - $($Web.ownerAction)") }
    if ($open.Count) { $L.Add("   - close the grants still open: deploy\Close-SitInstallGrants.ps1 -Install $($Profile.Name)") }
    $L -join [Environment]::NewLine
}
function New-SitDeployReportMail {
    <# Pure (DEPLOY-REPORT-1, 1.2.26): the ONE mail to the owner that Invardia sends for a NEW install through the Support
       app - the product hands it over at once, as text: { to = owner; sentBy = Invardia; product; install; environment;
       result; subject; body = the report text }. #>
    param([Parameter(Mandatory)][string]$Report, [Parameter(Mandatory)][string]$Install, [AllowEmptyString()][string]$Environment = '',
          [AllowEmptyString()][string]$StoppedAt = '', [AllowEmptyString()][string]$Version = '')
    $res = if ($StoppedAt) { "STOPPED at $StoppedAt" } else { 'deployed' }
    [ordered]@{ to = 'owner'; sentBy = 'Invardia'; rule = 'DEPLOY-REPORT-1'; product = 'scheduleit'; version = $Version; install = $Install; environment = $Environment
        result = $(if ($StoppedAt) { 'stopped' } else { 'succeeded' })
        subject = "ScheduleIT install $res - $(if ($Environment) { $Environment } else { $Install })"
        body = $Report }
}
function Save-SitDeployReportHandover {
    <# DEPLOY-REPORT-1 (1.2.26): hands the report to Invardia at once - a NEW folder under -Root (Invardia's hand-over folder
       on the machine that ran the Support-app install): deploy-report.txt, mail.json (New-SitDeployReportMail) and
       SHA256SUMS.txt, read back. Never rewrites a folder. Returns the folder. #>
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Mail, [datetime]$NowUtc = [datetime]::UtcNow)
    if ("$($Mail.install)" -notmatch '^[a-z0-9-]{2,40}$') { throw "the install name '$($Mail.install)' is not a hand-over folder name" }
    $dir = Join-Path (Join-Path $Root $Mail.install) $NowUtc.ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    if (Test-Path -LiteralPath $dir) { throw "$dir exists - a hand-over is never rewritten" }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'deploy-report.txt') -Value $Mail.body -Encoding utf8NoBOM
    Set-Content -LiteralPath (Join-Path $dir 'mail.json') -Value ($Mail | ConvertTo-Json -Depth 4) -Encoding utf8NoBOM
    $sums = foreach ($n in 'deploy-report.txt', 'mail.json') { "$((Get-FileHash -LiteralPath (Join-Path $dir $n) -Algorithm SHA256).Hash.ToLowerInvariant())  $n" }
    Set-Content -LiteralPath (Join-Path $dir 'SHA256SUMS.txt') -Value $sums -Encoding utf8NoBOM
    foreach ($l in $sums) { $h, $n = $l -split '  ', 2; if ((Get-FileHash -LiteralPath (Join-Path $dir $n) -Algorithm SHA256).Hash.ToLowerInvariant() -ne $h) { throw "read-back: $n does not match" } }
    $dir
}

function Resolve-SitAlertMail {
    <# Pure (install review HIGH, 2026-12-04): the watcher's sender mailbox and recipients for this deploy. ONLY an explicit
       parameter changes them (an explicit empty sender clears the mail); else the LIVE watcher job's values; else the
       install's facts; else none (the watcher then sends no mail, and still its heartbeat). Returns { From; To; Source }. #>
    param([AllowEmptyString()][AllowNull()][string]$From, [bool]$FromGiven, [AllowNull()][string[]]$To, [bool]$ToGiven,
          [AllowEmptyString()][AllowNull()][string]$LiveFrom, [AllowEmptyString()][AllowNull()][string]$LiveTo,
          [AllowEmptyString()][AllowNull()][string]$FactsFrom, [AllowEmptyString()][AllowNull()][string]$FactsTo)
    $split = { param($s) @("$s" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $f = if ($FromGiven) { "$From".Trim() } elseif ("$LiveFrom".Trim()) { "$LiveFrom".Trim() } elseif ("$FactsFrom".Trim()) { "$FactsFrom".Trim() } else { '' }
    $fs = if ($FromGiven) { 'the parameter' } elseif ("$LiveFrom".Trim()) { 'the live watcher' } elseif ("$FactsFrom".Trim()) { 'the facts' } else { 'none' }
    $t = if ($ToGiven) { @($To | ForEach-Object { & $split $_ }) } elseif ("$LiveTo".Trim()) { & $split $LiveTo } elseif ("$FactsTo".Trim()) { & $split $FactsTo } else { @() }
    [pscustomobject]@{ From = $f; To = @($t); Source = $fs }
}
function Resolve-SitMailScopeProbe {
    <# Pure (1.2.20, review E/F low): the watcher's mail check mailbox (SIT_MAIL_PROBE) for this deploy, as the sender and
       recipients: ONLY an explicit -MailScopeProbe changes it (an explicit empty value clears it); else the LIVE watcher
       job's value - so a redeploy of the internal install, which keeps no facts, no longer clears it; else the facts;
       else none. #>
    param([AllowEmptyString()][AllowNull()][string]$Probe, [bool]$ProbeGiven, [AllowEmptyString()][AllowNull()][string]$LiveProbe,
          [AllowEmptyString()][AllowNull()][string]$FactsProbe)
    if ($ProbeGiven) { return "$Probe".Trim() }
    if ("$LiveProbe".Trim()) { return "$LiveProbe".Trim() }
    "$FactsProbe".Trim()
}

# ---- WEBAPP-ONDEMAND-1 (framework, owner 2026-11-29): the web app on demand by default, 24x7 by choice --------------
$script:SitWebAppAlwaysOnTag = 'invardia-webapp-alwayson'
function Resolve-SitWebAppAlwaysOn {
    <# Pure. The setting WebAppAlwaysOn (true = 24x7, min 1 replica; false = on demand, the default) this deploy applies.
       ONE stored setting (Invardia's ruling 2026-12-05, like SI): sit.settings WebAppAlwaysOn, written by the portal only.
       -Seed = the installer's -WebAppAlwaysOn ('true' | 'false'; this run's parameter, else the profile's) is only its FIRST
       value: the portal writes it once, audited and insert-only, when no row exists (web/src/Seed.cs); it never overrides
       a row.
         1. -SqlStore and the row could NOT be read (-SettingRead $false): nothing is applied - min replicas stay AS FOUND
            (-LiveMinReplicas; no app yet = on demand), the profile is never used. Kept = $true.
         2. the row (-Setting), when there is one;
         3. else the app's tag invardia-webapp-alwayson (-Tag);
         4. else false (on demand) - exactly as the updater reads it (Invardia 2026-12-05: with a readable but EMPTY row
            the installer's value is NOT applied; it only seeds the row, and a new install stays on demand until then).
       -Seed is applied only by an install WITHOUT the SQL store (-SqlStore $false), which has no portal setting at all.
       Returns { Value; Source; Kept }. #>
    param([bool]$SqlStore = $true, [bool]$SettingRead = $true, [AllowNull()][AllowEmptyString()][string]$Setting = '',
          [AllowNull()][AllowEmptyString()][string]$Seed = '', [AllowNull()][AllowEmptyString()][string]$Tag = '', $LiveMinReplicas)
    $o = { param([bool]$v, [string]$s, [bool]$k = $false) [pscustomobject]@{ Value = $v; Source = $s; Kept = $k } }
    if ($SqlStore -and -not $SettingRead) {
        if ($null -ne $LiveMinReplicas -and "$LiveMinReplicas" -ne '') { return (& $o ([int]$LiveMinReplicas -ge 1) 'kept as found - the portal setting could not be read, so nothing is changed and the installer''s value is not applied' $true) }
        return (& $o $false 'the default (on demand) for a new app - the portal setting could not be read, so the installer''s value is not applied' $true)
    }
    if ("$Setting".Trim() -in 'true', 'false') { return (& $o ("$Setting".Trim() -eq 'true') 'the portal setting') }
    if (-not $SqlStore -and "$Seed".Trim() -in 'true', 'false') { return (& $o ("$Seed".Trim() -eq 'true') 'the installer''s value (no SQL store, so no portal setting)') }
    if ("$Tag".Trim() -in 'true', 'false') { return (& $o ("$Tag".Trim() -eq 'true') 'the web app''s tag') }
    & $o $false 'the default (on demand)'
}

# ---- WEBAPP-ALWAYSON-APPLY-1 (owner 2026-12-04, decision 371a80f9): a grant on ONE resource, idempotent, read back ------
function Get-SitRoleAssignmentName {
    <# Pure. The fixed role-assignment name of (scope, principal, role) - the same in every deploy script, so a second
       grant of the same right is the same assignment (idempotent). #>
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$Role)
    [guid]::new([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("$Scope|$PrincipalId|$Role".ToLowerInvariant()))).ToString()
}
function Get-SitGraphRolesNotHeld {
    <# Pure (1.2.33). The Graph app roles of -Want that the read-back (-Held: the role values the identity holds on Microsoft
       Graph after the grant) does not show - Grant-SitGraphRoles stops on any. #>
    param([AllowEmptyCollection()][string[]]$Want = @(), [AllowEmptyCollection()][string[]]$Held = @())
    @(@($Want) | Where-Object { $_ -and $_ -cnotin @($Held) })
}
function Wait-SitGraphRolesReadBack {
    <# 1.2.33 release review round 1 (B, MAJOR): Microsoft Graph replicates a new app role assignment with a delay, so a read
       right after the grant may miss it. Reads back (-Read { } -> the role values held) every -IntervalSec, at most -MaxSec,
       until every role of -Want is there. -> { Held; Missing; Reads; Seconds } - Missing empty = all read back. Never throws
       on a missing role (the caller decides); a -Read error is retried like a miss and, at the end, thrown. #>
    param([AllowEmptyCollection()][string[]]$Want = @(), [Parameter(Mandatory)][scriptblock]$Read, [int]$IntervalSec = 10, [int]$MaxSec = 120,
          [scriptblock]$Wait = { param($Sec) Start-Sleep -Seconds $Sec })
    $reads = 0; $waited = 0; $held = @(); $missing = @($Want | Where-Object { $_ }); $err = $null
    while ($true) {
        $reads++
        try { $held = @(& $Read); $err = $null; $missing = @(Get-SitGraphRolesNotHeld -Want $Want -Held $held) } catch { $err = $_ }
        if (-not $err -and -not $missing.Count) { break }
        if ($waited + $IntervalSec -gt $MaxSec) { break }
        & $Wait $IntervalSec; $waited += $IntervalSec
    }
    if ($err) { throw $err }
    [pscustomobject]@{ Held = $held; Missing = $missing; Reads = $reads; Seconds = $waited }
}
function Get-SitAppScopedRights {
    <# Pure. The role names a role of the rights file holds on ONE container app (-App), written '<role>@<ca>/<app>'
       (a trailing [note] is the right's reason). #>
    param([Parameter(Mandatory)]$Rights, [Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][string]$App)
    @(@(@($Rights.roles | Where-Object { $_.role -eq $Role })[0].rights.azure) | ForEach-Object { "$_" -replace '\s*\[[^\]]*\]\s*$', '' } |
        Where-Object { $_ -match "^(.+)@<ca>/$([regex]::Escape($App))$" } | ForEach-Object { ($_ -split '@', 2)[0].Trim() })
}
function Get-SitKeepAuditedIds {
    <# Pure (security review B2, 1.2.22). The app ids that always stay fully audited in the SQL audit and are never enrolled as
       a server - ONE list for Deploy-SitSql (-KeepAudited) and the updater (SIT_KEEP_AUDITED from Deploy-SitCloudJobs): the
       deploy's own principal (-DeployAppId), the SQL server's Entra admin (-AdminSid, when it is an app) and the Invardia
       Support app (-SupportAppId). Lower-case GUIDs, unique, sorted; empty or malformed values are skipped. #>
    param([AllowEmptyString()][string]$DeployAppId = '', [AllowEmptyString()][string]$AdminSid = '', [AllowEmptyString()][string]$SupportAppId = '')
    @(@($DeployAppId, $AdminSid, $SupportAppId) | ForEach-Object { $g = [guid]::Empty; if ([guid]::TryParse("$_", [ref]$g) -and $g -ne [guid]::Empty) { $g.ToString('D') } } | Sort-Object -Unique)
}

# ---- ScheduleIT SQL Audit Writer (Invardia ruling 2026-12-05): the updater's custom role on the install's SQL server -------
# Narrower than the built-in SQL Security Manager (which also holds firewallRules/* and azureADOnlyAuthentications/*):
# exactly the 5 actions the audit converge needs. Assignable in the install's resource group only; created or updated
# idempotently by the deploy and read back. A role NAME is unique per tenant, and two installs may share one (a DEV
# and a PROD install; a customer's second install), so the name carries the install's global token: "ScheduleIT SQL Audit Writer
# (<t>)" (GLOBAL-NAME-TOKEN-1, the same <t> as sql-sit-<t>; 6 hex for an install from before it). The definition's GUID is
# fixed per install (resource group + token). The rights file names it "ScheduleIT SQL Audit Writer (<t>)" (coordinator
# 2026-12-05). No definition without the token was ever created, so there is nothing to clean up.
$script:SitSqlAuditWriterRole = 'ScheduleIT SQL Audit Writer'
$script:SitSqlAuditWriterRowName = 'ScheduleIT SQL Audit Writer (<t>)'   # the rights file's readable name
$script:SitSqlAuditWriterActions = @('Microsoft.Sql/servers/read', 'Microsoft.Sql/servers/extendedAuditingSettings/read', 'Microsoft.Sql/servers/extendedAuditingSettings/write',
    'Microsoft.Sql/servers/auditingSettings/read', 'Microsoft.Sql/servers/databases/read')
function Get-SitSqlAuditWriterRoleName {
    <# Pure. The custom role's name for the install's global token (-Token: 12 hex, or 6 hex for an install from before
       GLOBAL-NAME-TOKEN-1): 'ScheduleIT SQL Audit Writer (<t>)'. Anything else is refused. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Token)
    if ($Token -cnotmatch '^([0-9a-f]{6}|[0-9a-f]{12})$') { throw "the install token '$Token' is not 12 hex (or 6 hex) - the custom role cannot be named" }
    "$($script:SitSqlAuditWriterRole) ($Token)"
}
function Test-SitSqlAuditWriterRowName {
    <# Pure. Does a rights-file role name (-Name) mean the custom role (the readable '... (<t>)' form, or a resolved one)? #>
    param([AllowEmptyString()][string]$Name = '')
    $Name -ceq $script:SitSqlAuditWriterRowName -or $Name -cmatch "^$([regex]::Escape($script:SitSqlAuditWriterRole)) \(([0-9a-f]{6}|[0-9a-f]{12})\)$"
}
function Get-SitSqlAuditWriterRoleId {
    <# Pure. The custom role's fixed definition name (a GUID) for the install's resource group (-ResourceGroupId) and global
       token (-Token) - the same every run. #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$Token)
    [guid]::new([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("scheduleit-sql-audit-writer|$($ResourceGroupId.TrimEnd('/'))|$Token".ToLowerInvariant()))).ToString()
}
function New-SitSqlAuditWriterRoleBody {
    <# Pure. The role definition body: the install's role name, exactly the 5 actions, no data actions, assignable in
       -ResourceGroupId only. #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$Token)
    @{ properties = @{ roleName = (Get-SitSqlAuditWriterRoleName -Token $Token); type = 'CustomRole'
        description = 'ScheduleIT: the update job keeps the SQL audit setting (SECURITY-BASELINE-1 P8) - extendedAuditingSettings read/write and server / database read only; never firewall or Entra settings.'
        permissions = @(@{ actions = @($script:SitSqlAuditWriterActions); notActions = @(); dataActions = @(); notDataActions = @() })
        assignableScopes = @($ResourceGroupId.TrimEnd('/')) } }
}
function Test-SitSqlAuditWriterRole {
    <# Pure. What the role definition as read (-Definition) differs in from the body for -ResourceGroupId / -Token; nothing =
       as set. #>
    param($Definition, [Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$Token)
    if (-not $Definition -or -not $Definition.properties) { return @('the role definition could not be read back') }
    $p = $Definition.properties; $d = [System.Collections.Generic.List[string]]::new()
    if ("$($p.roleName)" -cne (Get-SitSqlAuditWriterRoleName -Token $Token)) { $d.Add("roleName '$($p.roleName)'") }
    $acts = @(@($p.permissions) | ForEach-Object { @($_.actions) } | ForEach-Object { "$_" } | Sort-Object -Unique)
    if (($acts -join '|') -ne ((@($script:SitSqlAuditWriterActions) | Sort-Object -Unique) -join '|')) { $d.Add("actions $($acts -join ', ')") }
    if (@(@($p.permissions) | ForEach-Object { @($_.dataActions) } | Where-Object { $_ }).Count) { $d.Add('data actions present') }
    if (@($p.assignableScopes | Where-Object { "$_".TrimEnd('/') -ieq $ResourceGroupId.TrimEnd('/') }).Count -ne 1 -or @($p.assignableScopes).Count -ne 1) { $d.Add("assignable scopes $(@($p.assignableScopes) -join ', ')") }
    $d.ToArray()
}
function Set-SitSqlAuditWriterRole {
    <# The deploy's step: PUT the install's custom role (-Token: the install's global token) at -ResourceGroupId under its
       fixed definition name (create or update, idempotent), then read it back (up to -Reads reads). Returns the role
       definition's full id. A dry run sends nothing and returns the id. #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$Token, [hashtable]$Auth = @{ Kind = 'Auto' }, [int]$Reads = 6, [int]$StepSeconds = 5)
    $rg = $ResourceGroupId.TrimEnd('/'); $name = Get-SitSqlAuditWriterRoleId -ResourceGroupId $rg -Token $Token
    $id = "$rg/providers/Microsoft.Authorization/roleDefinitions/$name"
    $uri = "https://management.azure.com$id`?api-version=2022-04-01"
    Invoke-SitRest -Method PUT -Uri $uri -Body (New-SitSqlAuditWriterRoleBody -ResourceGroupId $rg -Token $Token) -Auth $Auth | Out-Null
    if (Get-Command Test-SitDryRun -ErrorAction SilentlyContinue) { if (Test-SitDryRun) { return $id } }
    for ($i = 1; ; $i++) {
        $diff = @(Test-SitSqlAuditWriterRole -Definition $(try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { $null }) -ResourceGroupId $rg -Token $Token)
        if (-not $diff.Count) { return $id }
        if ($i -ge $Reads) { throw "the custom role '$(Get-SitSqlAuditWriterRoleName -Token $Token)' did not read back as set: $($diff -join '; ')" }
        Start-Sleep -Seconds $StepSeconds
    }
}

function Get-SitWakeQueueRights {
    <# Pure (1.2.23). The rights on the image patch's own wake queue <st>/queues/sit-imagepatch, as the install's rights file
       names them: @{ Identity; Role } - a customer install: the updater's Sender and the job's Processor + Reader (Invardia
       ruling 2026-12-05); the vendor's install: none (Invardia wakes it on its own queue). #>
    param([Parameter(Mandatory)]$Rights)
    @(foreach ($r in @($Rights.roles | Where-Object role -in 'updater', 'image-patch')) {
        foreach ($x in @($r.rights.azure)) {
            if ("$x" -match '\[when:') { continue }
            $v = "$x" -replace '\s*\[[^\]]*\]\s*$', ''
            if ($v -match '^(.+)@<st>/queues/sit-imagepatch$') { [pscustomobject]@{ Identity = "$($r.identity)"; Role = $Matches[1].Trim() } }
        }
    })
}
function Get-SitJobScopedRights {
    <# Pure (1.2.22, JOB-RUN-LIMIT). The role names a role of the rights file holds on ONE container job (-Job), written
       '<role>@<caj>/<job>' (a trailing [note] is the right's reason). #>
    param([Parameter(Mandatory)]$Rights, [Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][string]$Job)
    @(@(@($Rights.roles | Where-Object { $_.role -eq $Role })[0].rights.azure) | ForEach-Object { "$_" -replace '\s*\[[^\]]*\]\s*$', '' } |
        Where-Object { $_ -match "^(.+)@<caj>/$([regex]::Escape($Job))$" } | ForEach-Object { ($_ -split '@', 2)[0].Trim() })
}
function Get-SitSqlScopedRights {
    <# Pure (1.2.22, owner 2026-12-05 "Approve (Recommended)"). The role names a role of the rights file holds on the
       install's SQL server, written '<role>@<sql>' (a trailing [note] is the right's reason). #>
    param([Parameter(Mandatory)]$Rights, [Parameter(Mandatory)][string]$Role)
    @(@(@($Rights.roles | Where-Object { $_.role -eq $Role })[0].rights.azure) | ForEach-Object { "$_" -replace '\s*\[[^\]]*\]\s*$', '' } |
        Where-Object { $_ -match '^(.+)@<sql>$' } | ForEach-Object { ($_ -split '@', 2)[0].Trim() })
}
function Test-SitRoleAssignmentPresent {
    <# Pure. Does one of -Assignments (as listed AT -Scope) give -PrincipalId the role -RoleDefinitionId (its GUID or full
       id) exactly at -Scope - never one inherited from above? #>
    param([object[]]$Assignments = @(), [Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$RoleDefinitionId)
    $rd = ($RoleDefinitionId -split '/')[-1]
    [bool]@(@($Assignments) | Where-Object { $_ -and $_.properties -and "$($_.properties.principalId)" -eq $PrincipalId -and ("$($_.properties.roleDefinitionId)" -split '/')[-1] -eq $rd -and "$($_.properties.scope)".TrimEnd('/') -eq $Scope.TrimEnd('/') }).Count
}
function Select-SitRightsThatChange {
    <# Pure (1.2.34 hotfix; Invardia ruling 2026-12-05: the updater holds NO right that can CHANGE the image patch job).
       -Assignments = the role assignments listed at -Scope (ARM's list INCLUDES the ones inherited from above, such as the
       updater's Reader on the install's resource group, owner decision ebf4ff4a). Returns those of -PrincipalId that could
       change -Scope: every one made AT -Scope (or below it), whatever its role, and every inherited one unless its role is
       the built-in Reader. Strict and simple: no other role counts as read-only. #>
    param([object[]]$Assignments = @(), [Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$PrincipalId)
    $s = $Scope.TrimEnd('/').ToLowerInvariant()
    $reader = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'   # the built-in Reader (read-only): the same id in every tenant
    @(foreach ($a in @($Assignments | Where-Object { $_ -and $_.properties })) {
        if ("$($a.properties.principalId)" -ne $PrincipalId) { continue }
        $sc = "$($a.properties.scope)".TrimEnd('/').ToLowerInvariant()
        $rd = ("$($a.properties.roleDefinitionId)" -split '/')[-1].ToLowerInvariant()
        $direct = (-not $sc) -or $sc -eq $s -or $sc.StartsWith("$s/")
        if (-not $direct -and $rd -eq $reader) { continue }   # inherited Reader: reads, never changes
        $a
    })
}
function Format-SitRoleAssignmentRemoval {
    <# Pure (1.2.34 release review follow-up). One line per role assignment for a stop message: its id, its role NAME
       (-RoleNames: role definition GUID, lower case -> name, as the deploy resolved it from the role definition; '(name not
       resolved)' otherwise) and the role definition GUID, its scope, and the ready-to-run removal - the az command (with
       the subscription named, always explicit) or the ARM DELETE. #>
    param([object[]]$Assignments = @(), [hashtable]$RoleNames = @{})
    @(foreach ($a in @($Assignments | Where-Object { $_ -and $_.properties })) {
        $id = "$($a.id)"
        $g = ("$($a.properties.roleDefinitionId)" -split '/')[-1].ToLowerInvariant()
        $name = if ($g -and $RoleNames.ContainsKey($g) -and "$($RoleNames[$g])") { "'$($RoleNames[$g])'" } else { '(name not resolved)' }
        $sub = if ($id -match '^/subscriptions/([0-9a-fA-F-]{36})/') { " --subscription $($Matches[1])" } else { '' }
        "assignment $id - role $name ($g) at $(if ("$($a.properties.scope)") { "$($a.properties.scope)" } else { 'no scope' }) - remove it: az role assignment delete --ids `"$id`"$sub  (or ARM: DELETE https://management.azure.com$($id)?api-version=2022-04-01)"
    })
}
function Confirm-SitRoleAssignment {
    <# The read-back of a grant: lists the assignments AT -Scope and returns when -PrincipalId holds -RoleDefinitionId
       there; a new assignment can take some seconds to list (up to -Reads reads, -StepSeconds apart), then it throws. #>
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$RoleDefinitionId, [string]$RoleName = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [int]$Reads = 6, [int]$StepSeconds = 5)
    for ($i = 1; ; $i++) {
        $l = @((Invoke-SitRest -Uri "https://management.azure.com$Scope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $Auth).value)
        if (Test-SitRoleAssignmentPresent -Assignments $l -Scope $Scope -PrincipalId $PrincipalId -RoleDefinitionId $RoleDefinitionId) { return $true }
        if ($i -ge $Reads) { throw "read back: $(if ($RoleName) { $RoleName } else { $RoleDefinitionId }) for $PrincipalId is not on $Scope after the grant" }
        Start-Sleep -Seconds $StepSeconds
    }
}
function Get-SitRevisionVerdict {
    <# Pure (WEBAPP-ONDEMAND-1 point 7; the same reading as the other products): is the latest revision's every
       REPLICA running? healthState alone is not enough - the old pod reads Healthy. -MinReplicas 0 (on demand): a revision
       with no replica is scaled to zero, ready; one still Processing / Activating / Degraded is still starting. -> @{ state
       = ready | wait | stuck; idle; reason }. stuck = a failed revision, or a replica that cannot start (image pull, crash). #>
    param($Revision, [object[]]$Replicas = @(), [int]$MinReplicas = 0, [bool]$ReplicasRead = $true, [bool]$ActivationOver = $false)
    if (-not $Revision -or -not $Revision.properties) { return @{ state = 'wait'; idle = $false; reason = 'the latest revision cannot be read yet' } }
    $p = $Revision.properties; $name = "$($Revision.name)".Trim()
    $ps = "$($p.provisioningState)".Trim(); $rs = "$($p.runningState)".Trim(); $hs = "$($p.healthState)".Trim(); $det = "$($p.runningStateDetails)".Trim()
    if ($ps -match '(?i)^failed$' -or $rs -match '(?i)^(failed|activationfailed)$' -or $det -match '(?i)\bActivationFailed\b') { return @{ state = 'stuck'; idle = $false; reason = "revision $name reads provisioning '$ps', running '$rs'$(if ($det) { " ($det)" })" } }
    if ($ps -match '(?i)^(provisioning|deprovisioning)$') { return @{ state = 'wait'; idle = $false; reason = "revision $name is still $($ps.ToLowerInvariant())" } }
    if (-not $ReplicasRead) { return @{ state = 'wait'; idle = $false; reason = "the replicas of revision $name could not be read" } }
    $bad = '(?i)ImagePullBackOff|ErrImagePull|InvalidImageName|CrashLoopBackOff|CreateContainerConfigError|CreateContainerError'
    $reps = @(@($Replicas) | Where-Object { $_ }); $waiting = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $reps) {
        $rn = "$($r.name)".Trim()
        if ("$($r.properties.runningStateDetails)" -match $bad) { return @{ state = 'stuck'; idle = $false; reason = "replica ${rn}: $($r.properties.runningStateDetails)" } }
        foreach ($c in @(@($r.properties.initContainers) + @($r.properties.containers) | Where-Object { $_ })) {
            if ("$($c.runningStateDetails)" -match $bad) { return @{ state = 'stuck'; idle = $false; reason = "replica $rn, container $($c.name): $($c.runningStateDetails)" } }
        }
        $notRun = @(@($r.properties.containers) | Where-Object { $_ -and ("$($_.runningState)" -notmatch '(?i)^running$' -or "$($_.ready)" -notmatch '(?i)^true$') })
        if ("$($r.properties.runningState)" -notmatch '(?i)^running$' -or $notRun.Count) { $waiting.Add("$rn $($r.properties.runningState)") }
    }
    if (-not $reps.Count) {
        # an on-demand revision with no replica that still reads Degraded after the activation window is scaled to zero
        # (install review LOW): ready, said as a warning
        if ($MinReplicas -le 0 -and $ActivationOver -and $rs -match '(?i)^degraded$') { return @{ state = 'ready'; idle = $true; warn = $true; reason = "revision $name reads Degraded with no replica after the activation window - read as scaled to zero (on demand)" } }
        if ($MinReplicas -le 0 -and $rs -match '(?i)^(processing|activating|degraded)$') { return @{ state = 'wait'; idle = $false; reason = "revision $name is still starting ($rs)" } }
        if ($MinReplicas -le 0) { return @{ state = 'ready'; idle = $true; reason = "revision $name is scaled to zero (on demand): the next request starts a replica on the new configuration" } }
        return @{ state = 'wait'; idle = $false; reason = "revision $name has no replica running yet" }
    }
    if ($waiting.Count) { return @{ state = 'wait'; idle = $false; reason = "replica(s) not running yet: $($waiting -join '; ')" } }
    if ($hs -match '(?i)^unhealthy$') { return @{ state = 'wait'; idle = $false; reason = "revision $name reads Unhealthy" } }
    @{ state = 'ready'; idle = $false; reason = "every replica of revision $name is running" }
}
function Wait-SitWebRevision {
    <# The wait after the built-in sign-in is set (WEBAPP-ONDEMAND-1 point 7): -Read returns @{ Revision; Replicas;
       ReplicasRead; MinReplicas } of the latest revision, -Restart restarts it. Ready = done. Stuck twice in a row = ONE
       restart; stuck again after it = stop with "run the install again". Still waiting after -MaxReads = the same stop. #>
    param([Parameter(Mandatory)][scriptblock]$Read, [Parameter(Mandatory)][scriptblock]$Restart, [int]$StepSeconds = 15, [int]$MaxReads = 60, [int]$ActivationReads = 20)
    $restarted = $false; $stuckRun = 0; $last = $null
    for ($i = 0; $i -lt $MaxReads; $i++) {
        $x = & $Read
        $v = Get-SitRevisionVerdict -Revision $x.Revision -Replicas @($x.Replicas) -MinReplicas ([int]$x.MinReplicas) -ReplicasRead ([bool]$x.ReplicasRead) -ActivationOver ($i -ge $ActivationReads)
        $last = $v
        if ($v.state -eq 'ready') { if ($v.warn) { Write-SitLog $v.reason WARN }; return $v }
        if ($v.state -eq 'stuck') {
            $stuckRun++
            if ($stuckRun -ge 2) {
                if ($restarted) { throw "the web app's new revision does not start ($($v.reason)) - run the install again" }
                Write-SitLog "the web app's new revision does not start ($($v.reason)) - restarting it once" WARN
                & $Restart; $restarted = $true; $stuckRun = 0
            }
        } else { $stuckRun = 0 }
        Start-Sleep -Seconds $StepSeconds
    }
    throw "the web app's new revision is not running after $([int]($MaxReads * $StepSeconds / 60)) minutes ($($last.reason)) - run the install again"
}
function Invoke-SitColdStartCall {
    <# WEBAPP-ONDEMAND-1 point 6: a check against an on-demand web app allows at least 90 s for the first call (a cold
       start), plus ONE retry, before it reports a failure. -Call gets the timeout in seconds and returns its result;
       -Accept says whether the result is the answer wanted. Returns the last result (the caller judges a miss). #>
    param([Parameter(Mandatory)][scriptblock]$Call, [Parameter(Mandatory)][scriptblock]$Accept, [int]$FirstTimeoutSec = 90, [int]$Retries = 1, [int]$PauseSec = 10)
    $r = $null
    for ($i = 0; $i -le $Retries; $i++) {
        $r = try { & $Call $(if ($i -eq 0) { [math]::Max(90, $FirstTimeoutSec) } else { [math]::Max(60, $FirstTimeoutSec) }) } catch { $null }
        if ($null -ne $r -and (& $Accept $r)) { return $r }
        if ($i -lt $Retries) { Start-Sleep -Seconds $PauseSec }
    }
    $r
}

# SECAUDIT-1a 2 + Invardia ruling 2026-11-07: the web sign-in app registration's owner is the install's own updater
# (id-sit-updater), never the Invardia Support app
function Get-SitWebAppDrift {
    <# Pure. What the portal's app registration lacks against what this release sets (the sign-in address, the API
       address, the admin script's sign-in, the idtyp claim, the federated credential of id-sit-web; and the retired trigger
       role ScheduleIT.Trigger must be gone, 1.2.31).
       Empty = nothing to change. #>
    param([Parameter(Mandatory)]$App, [Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$FicSubject, $Fics = @())
    $d = [System.Collections.Generic.List[string]]::new()
    if (@($App.identifierUris) -notcontains "api://$($App.appId)") { $d.Add("the API address api://$($App.appId)") }
    if (@($App.web.redirectUris) -notcontains "$Url/.auth/login/aad/callback") { $d.Add("the sign-in address $Url/.auth/login/aad/callback") }
    if ("$($App.web.logoutUrl)" -ne "$Url/.auth/logout") { $d.Add("the sign-out address $Url/.auth/logout") }
    if (-not $App.web.implicitGrantSettings.enableIdTokenIssuance) { $d.Add('ID tokens') }
    if (@($App.publicClient.redirectUris) -notcontains 'http://localhost') { $d.Add('the admin script''s sign-in http://localhost') }
    if ((Get-SitTriggerRoleRemoval -AppRoles @($App.appRoles)).Present) { $d.Add('the removal of the retired app role ScheduleIT.Trigger') }
    if (-not @($App.optionalClaims.accessToken | Where-Object { "$($_.name)" -eq 'idtyp' })) { $d.Add('the idtyp claim') }
    if (-not @($Fics | Where-Object { "$($_.subject)" -eq $FicSubject })) { $d.Add('the federated credential of id-sit-web') }
    @($d)
}
function Get-SitTriggerRoleRemoval {
    <# Pure. 1.2.31 (SEC-DEVIATION-1 b, Invardia code audit 2026-12-07): the remote trigger is gone, so its app role
       ScheduleIT.Trigger (fixed id b8d1c0a4-...) leaves the portal's app registration. Entra refuses removing an ENABLED
       app role, so a registration that still has it enabled is first PATCHed with the role disabled (Disable), then with
       the role left out (Final). Every other app role is kept as it is. Present = the role is still there. #>
    param($AppRoles = @())
    $id = 'b8d1c0a4-5f3e-4c2a-9d7b-1e6f0a2c3b4d'
    $all = @($AppRoles | Where-Object { $_ })
    $isTrig = { param($r) "$(if ($r -is [System.Collections.IDictionary]) { $r['id'] } else { $r.id })" -eq $id }
    $trig = @($all | Where-Object { & $isTrig $_ })
    $final = @($all | Where-Object { -not (& $isTrig $_) })
    $disable = $null
    if (@($trig | Where-Object { $(if ($_ -is [System.Collections.IDictionary]) { $_['isEnabled'] } else { $_.isEnabled }) -eq $true }).Count) {
        $disable = @(foreach ($r in $all) {
            if (-not (& $isTrig $r)) { $r; continue }
            $c = [ordered]@{}
            if ($r -is [System.Collections.IDictionary]) { foreach ($k in $r.Keys) { $c[$k] = $r[$k] } } else { foreach ($pp in $r.PSObject.Properties) { $c[$pp.Name] = $pp.Value } }
            $c['isEnabled'] = $false
            [pscustomobject]$c
        })
    }
    [pscustomobject]@{ Present = [bool]$trig.Count; Disable = $disable; Final = $final }
}
function Remove-SitSpOwner {
    <# The Invardia Support app is never owner of the portal's enterprise app (service principal) either (Invardia
       2026-12-04): removed, read back. Returns $true when it is not an owner (now or before). #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$SpObjectId, [Parameter(Mandatory)][string]$SupportId)
    $owners = { @(Invoke-SitGraph -Path "servicePrincipals/$SpObjectId/owners?`$select=id" -Auth $Auth -All | ForEach-Object { "$($_.id)" }) }
    if ($SupportId -notin (& $owners)) { return $true }
    $null = Invoke-SitGraph -Method DELETE -Path "servicePrincipals/$SpObjectId/owners/$SupportId/`$ref" -Auth $Auth
    for ($i = 0; $i -lt 6; $i++) { if ($SupportId -notin (& $owners)) { return $true }; Start-Sleep 5 }
    throw "the Invardia Support app still reads back as owner of the ScheduleIT enterprise app ($SpObjectId) - run the install again"
}
function Remove-SitSupportSender {
    <# Support level none (SUPPORT-ACCESS-1, Invardia 2026-12-04): the customer's setup run takes the Support app's ONE
       right away - every Storage Queue Data Message Sender assignment on the queue sit-support (only the Support app
       holds one there) - and reads it back. Returns how many it removed. #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$QueueId, [Parameter(Mandatory)][string]$SenderRoleId)
    $list = { @((Invoke-SitRest -Uri "https://management.azure.com$QueueId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $Auth).value |
        Where-Object { "$($_.properties.scope)" -eq $QueueId -and "$($_.properties.roleDefinitionId)" -match "/$([regex]::Escape($SenderRoleId))$" }) }
    $have = & $list
    foreach ($a in $have) { try { $null = Invoke-SitRest -Method DELETE -Uri "https://management.azure.com$($a.id)?api-version=2022-04-01" -Auth $Auth } catch { if ("$_" -notmatch 'HTTP 404') { throw } } }
    if (@(& $list).Count) { throw "the Support app's sender right on $(("$QueueId" -split '/')[-1]) did not read back as removed - run the install again" }
    @($have).Count
}
function Remove-SitSupportQuerySender {
    <# supportQuery off (PRIVATE-SUPPORT-READ-1 v2; 1.2.44 review A-M1, lane l45a - the decision 15f4b90b promises the sender
       goes at off): the Support app's Storage Queue Data Message Sender on the queue sit-support-query is taken away and read
       back (Remove-SitSupportSender), whatever the customer's support level. The queue not there = nothing to take: -1. #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$QueueId, [Parameter(Mandatory)][string]$SenderRoleId)
    $q = try { Invoke-SitRest -Uri "https://management.azure.com$QueueId`?api-version=2023-05-01" -Auth $Auth -MaxRetries 1 } catch { if ("$_" -match 'HTTP 404') { $null } else { throw } }
    if (-not $q) { return -1 }
    Remove-SitSupportSender -Auth $Auth -QueueId $QueueId -SenderRoleId $SenderRoleId
}
# ---- SUPPORT-CHANGE-SIGNED-1 point 4 (1.2.48): on the queue path the caller allow-list IS RBAC - only the registered Support
# app may send to sit-support. Every deploy (setup and every re-run = the update path for rights) reads it back: every role
# assignment AT or ABOVE the queue (subscription, resource group, storage account, queue) whose role can add a message.
$script:SitQueueSendAction = 'Microsoft.Storage/storageAccounts/queueServices/queues/messages/add/action'
function Test-SitRoleGrantsDataAction {
    <# Pure. Does a role definition (ARM roleDefinitions item) grant -Action through its dataActions (wildcards '*' allowed),
       not taken away again by notDataActions in the same permission block? #>
    param($RoleDefinition, [string]$Action = $script:SitQueueSendAction)
    foreach ($p in @($RoleDefinition.properties.permissions)) {
        if (-not $p) { continue }
        $yes = @(@($p.dataActions) | Where-Object { $_ -and $Action -like "$_" })
        $not = @(@($p.notDataActions) | Where-Object { $_ -and $Action -like "$_" })
        if ($yes.Count -and -not $not.Count) { return $true }
    }
    $false
}
function Get-SitQueueSenderVerdict {
    <# Pure. -Assignments: the role assignments at or above the queue; -RoleDefinitions: roleDefinitionId (any case, full id or
       GUID) -> its definition ($null = could not be read: counted as a sender, never assumed safe); -Allowed: the principal ids
       that may send (the Support app's object id; none at support level none or an install not made through it).
       -> { Foreign [{ PrincipalId; RoleDefinitionId; Scope; Why }]; AllowedHolds } #>
    param([AllowEmptyCollection()][object[]]$Assignments = @(), [Parameter(Mandatory)][System.Collections.IDictionary]$RoleDefinitions,
        [AllowEmptyCollection()][string[]]$Allowed = @(), [string]$Action = $script:SitQueueSendAction)
    $ok = @($Allowed | Where-Object { $_ } | ForEach-Object { "$_".ToLowerInvariant() })
    $rd = @{}; foreach ($k in @($RoleDefinitions.Keys)) { $rd[(("$k".TrimEnd('/') -split '/')[-1]).ToLowerInvariant()] = $RoleDefinitions[$k] }
    $foreign = [System.Collections.Generic.List[object]]::new(); $holds = $false
    foreach ($a in @($Assignments | Where-Object { $_ })) {
        $id = (("$($a.properties.roleDefinitionId)".TrimEnd('/') -split '/')[-1]).ToLowerInvariant()
        $def = $rd[$id]
        $sends = if ($null -eq $def) { $true } else { Test-SitRoleGrantsDataAction -RoleDefinition $def -Action $Action }
        if (-not $sends) { continue }
        $prin = "$($a.properties.principalId)".ToLowerInvariant()
        if ($prin -in $ok) { $holds = $true; continue }
        $foreign.Add([pscustomobject]@{ PrincipalId = $prin; RoleDefinitionId = $id; Scope = "$($a.properties.scope)"; Why = $(if ($null -eq $def) { 'its role could not be read' } else { 'its role can add a message' }) })
    }
    [pscustomobject]@{ Foreign = $foreign.ToArray(); AllowedHolds = $holds }
}
function Test-SitSupportQueueSenders {
    <# The read-back (GET only): every role assignment at or above -QueueId (ARM atScope()), each role definition read once, judged
       by Get-SitQueueSenderVerdict against -Allowed. -> its verdict. A read that fails throws (the caller says "not read"). #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$QueueId, [AllowEmptyCollection()][string[]]$Allowed = @())
    $arm = 'https://management.azure.com'
    $ras = @(Invoke-SitRest -Uri "$arm$QueueId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $Auth -All)
    $defs = @{}
    foreach ($rid in @($ras | ForEach-Object { "$($_.properties.roleDefinitionId)" } | Where-Object { $_ } | Sort-Object -Unique)) {
        $defs[$rid] = try { Invoke-SitRest -Uri "$arm$rid`?api-version=2022-04-01" -Auth $Auth -MaxRetries 1 } catch { $null }
    }
    Get-SitQueueSenderVerdict -Assignments $ras -RoleDefinitions $defs -Allowed $Allowed
}
function Remove-SitSupportQueryJob {
    <# supportQuery off (PRIVATE-SUPPORT-READ-1 v2; 1.2.44 review A-M1, lane l45a): the container job caj-sit-support-query is
       deleted when it exists and read back as gone (GET until 404). -> 'removed' | 'none'. A job still there after the wait
       throws (never a silent 'off' while the job can still be woken). #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$JobId, [int]$Tries = 30, [int]$WaitSec = 10)
    $uri = "https://management.azure.com$JobId`?api-version=2025-01-01"
    $get = { try { Invoke-SitRest -Uri $uri -Auth $Auth -MaxRetries 1 } catch { if ("$_" -match 'HTTP 404') { $null } else { throw } } }
    if (-not (& $get)) { return 'none' }
    try { $null = Invoke-SitRest -Method DELETE -Uri $uri -Auth $Auth } catch { if ("$_" -notmatch 'HTTP 404') { throw } }
    if (Test-SitDryRun) { return 'removed' }
    for ($i = 0; $i -lt $Tries; $i++) { if (-not (& $get)) { return 'removed' }; if ($WaitSec) { Start-Sleep -Seconds $WaitSec } }
    throw "$(("$JobId" -split '/')[-1]) did not read back as deleted - run the install again"
}
function Remove-SitSupportReadLeftovers {
    <# supportQuery on -> off (1.2.45 review B-L3, lane l47b), AFTER caj-sit-support-query is gone (Remove-SitSupportQueryJob):
       what the read path left behind goes too, each read back -
         1. id-sit-support-read's Azure roles at THIS install: its AcrPull on the registry and its assignments at the queue
            sit-support-query (its Message Processor + Reader; the Support app's Sender there goes with them - the decision
            15f4b90b takes it away at off, deploy\Deploy-SitSql.ps1 does the same);
         2. the queue sit-support-query itself (a request on it can never be served: its job is gone) - deleted only once no
            role assignment on it remains and the job reads back as gone; otherwise it is KEPT and the line says why.
       The identity id-sit-support-read is not deleted here (Deploy-ScheduleITBase owns identities; it holds no right after
       this). Nothing there = nothing done. -> the lines to log. #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)][string]$AcrId,
          [Parameter(Mandatory)][string]$QueueId, [Parameter(Mandatory)][string]$JobId, [string]$Identity = 'id-sit-support-read', [int]$Tries = 6, [int]$WaitSec = 5,
          [string]$SenderRoleId = 'c6a89b2d-59bc-44d0-9896-0f6e12d7b80a')   # Azure built-in Storage Queue Data Message Sender (the Support app's role there)
    $arm = 'https://management.azure.com'
    $lines = [System.Collections.Generic.List[string]]::new()
    $get = { param($u) try { Invoke-SitRest -Uri $u -Auth $Auth -MaxRetries 1 } catch { if ("$_" -match 'HTTP 404') { $null } else { throw } } }
    $atScope = { param($scope) @((Invoke-SitRest -Uri "$arm$scope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $Auth).value | Where-Object { "$($_.properties.scope)" -ieq $scope }) }
    $del = { param($ids) foreach ($i in @($ids)) { try { $null = Invoke-SitRest -Method DELETE -Uri "$arm$i`?api-version=2022-04-01" -Auth $Auth } catch { if ("$_" -notmatch 'HTTP 404') { throw } } } }
    $dry = Test-SitDryRun
    # 1a. the identity's AcrPull (and any other role it holds) on the registry
    $idObj = & $get "$arm$ResourceGroupId/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$Identity`?api-version=2023-01-31"
    $prin = if ($idObj) { "$($idObj.properties.principalId)" } else { '' }
    if ($prin) {
        $mine = { @(& $atScope $AcrId | Where-Object { "$($_.properties.principalId)" -eq $prin }) }
        $acr = @(& $mine)
        if ($acr.Count) {
            & $del @($acr | ForEach-Object { "$($_.id)" })
            if (-not $dry) { for ($i = 0; $i -lt $Tries -and @(& $mine).Count; $i++) { if ($WaitSec) { Start-Sleep -Seconds $WaitSec } }
                if (@(& $mine).Count) { throw "$Identity's role on the registry did not read back as removed - run the install again" } }
            $lines.Add("support-query off: $Identity's $($acr.Count) role(s) on the registry (AcrPull) removed$(if (-not $dry) { ', read back' })")
        } else { $lines.Add("support-query off: $Identity holds no role on the registry") }
    } else { $lines.Add("support-query off: $Identity does not exist - no registry role to remove") }
    # 1b + 2. the queue: the known principals' assignments AT it (A-L2 below), then the queue itself
    $q = & $get "$arm$QueueId`?api-version=2023-05-01"
    if (-not $q -and -not $prin) { return @('support-query off: nothing of the read path is left (no id-sit-support-read, no queue sit-support-query)') }
    if (-not $q) { $lines.Add('support-query off: the queue sit-support-query is not there'); return @($lines) }
    # 1.2.47 review A-L2 (1.2.48): only the two KNOWN principals' rights are taken - id-sit-support-read's (any role) and the
    # Support app's Sender (the Storage Queue Data Message Sender role, which only it holds there) - never another principal's
    $ours = { param($a) ($prin -and "$($a.properties.principalId)" -eq $prin) -or "$($a.properties.roleDefinitionId)" -match "/$([regex]::Escape($SenderRoleId))$" }
    $allQ = @(& $atScope $QueueId)
    $onQ = @($allQ | Where-Object { & $ours $_ })
    $foreign = @($allQ | Where-Object { -not (& $ours $_) })
    if ($onQ.Count) {
        & $del @($onQ | ForEach-Object { "$($_.id)" })
        if (-not $dry) { for ($i = 0; $i -lt $Tries -and @(& $atScope $QueueId | Where-Object { & $ours $_ }).Count; $i++) { if ($WaitSec) { Start-Sleep -Seconds $WaitSec } } }
    }
    if ($foreign.Count) { $lines.Add("support-query off: $($foreign.Count) role assignment(s) of another principal on the queue sit-support-query are not ScheduleIT's - left as they are") }
    # what still holds a right on the queue: ours that did not go, and every other principal's (the queue is kept for both)
    $left = if ($dry) { @($foreign) } else { @(& $atScope $QueueId) }
    $lines.Add("support-query off: $($onQ.Count) role assignment(s) on the queue sit-support-query removed ($Identity's Processor / Reader, the Support app's Sender)$(if (-not $dry) { if ($left.Count) { " - $($left.Count) still read back" } else { ', read back' } })")
    # the queue goes only when it is safe: its job reads back as gone and nothing holds a right on it any more
    $jobThere = & $get "$arm$JobId`?api-version=2025-01-01"
    if ($jobThere -or $left.Count) {
        $lines.Add("support-query off: the queue sit-support-query is KEPT (a leftover, unusable without its job) - $(if ($jobThere) { 'caj-sit-support-query still reads back' } else { "$($left.Count) role assignment(s) on it still read back" }); the next run removes it")
        return @($lines)
    }
    $waiting = if ($q.properties -and $q.properties.PSObject.Properties['approximateMessageCount']) { [int]$q.properties.approximateMessageCount } else { 0 }
    try { $null = Invoke-SitRest -Method DELETE -Uri "$arm$QueueId`?api-version=2023-05-01" -Auth $Auth } catch { if ("$_" -notmatch 'HTTP 404') { throw } }
    if (-not $dry) {
        for ($i = 0; $i -lt $Tries -and (& $get "$arm$QueueId`?api-version=2023-05-01"); $i++) { if ($WaitSec) { Start-Sleep -Seconds $WaitSec } }
        if (& $get "$arm$QueueId`?api-version=2023-05-01") { throw 'the queue sit-support-query did not read back as deleted - run the install again' }
    }
    $lines.Add("support-query off: the queue sit-support-query deleted$(if (-not $dry) { ' (read back)' })$(if ($waiting) { " with $waiting request message(s) on it that could never be served (their job is gone)" })")
    @($lines)
}
function Test-SitCalledByInstaller {
    <# 1.2.45 review A-L2 (lane l47b): is this deploy run by the customer installer (support\Install-ScheduleIT.ps1 somewhere
       up the call stack)? -Stack = Get-PSCallStack (a test seam). Pure. #>
    param([object[]]$Stack = @(Get-PSCallStack))
    [bool]@($Stack | Where-Object { "$($_.ScriptName)" -match '[\\/]Install-ScheduleIT\.ps1$' }).Count
}
function Set-SitWebAppOwner {
    <# The app registration's owner becomes the install's updater (added, read back); then the Invardia Support app is
       removed as owner (read back) - only once the updater reads back as owner, so the registration never ends up
       without the owner that makes its later changes. Returns { UpdaterOwner; SupportRemoved; Action } - Action is the ONE
       step a customer Application Administrator takes when this run cannot (the Support app is no longer owner). #>
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$AppObjectId, [Parameter(Mandatory)][string]$AppId,
          [Parameter(Mandatory)][string]$UpdaterId, [string]$SupportId)
    if ($UpdaterId -notmatch $script:SitGuidRx) { throw 'id-sit-updater has no object id in the facts - run deploy\Deploy-ScheduleITBase.ps1 first' }
    $owners = { @(Invoke-SitGraph -Path "applications/$AppObjectId/owners?`$select=id" -Auth $Auth -All | ForEach-Object { "$($_.id)" }) }
    $now = & $owners
    $action = $null
    if ($UpdaterId -notin $now) {
        if ($SupportId -and $SupportId -notin $now) {
            $action = "a customer Application Administrator adds the managed identity id-sit-updater (object id $UpdaterId) as an owner of the app registration ScheduleIT (app id $AppId)"
        } else {
            # the app and id-sit-updater may both be minutes old (Entra replication): Invoke-SitGraphNewObjectCall
            $null = Invoke-SitGraphNewObjectCall -What 'the app registration''s new owner' -Call { Invoke-SitGraph -Method POST -Path "applications/$AppObjectId/owners/`$ref" -Auth $Auth -Body @{ '@odata.id' = "https://graph.microsoft.com/v1.0/directoryObjects/$UpdaterId" } }
            for ($i = 0; $i -lt 6 -and $UpdaterId -notin ($now = & $owners); $i++) { Start-Sleep 5 }
        }
    }
    $upd = $UpdaterId -in $now
    $removed = $null
    if ($SupportId -and $SupportId -in $now) {
        if (-not $upd) { throw "id-sit-updater did not read back as owner of the app registration ScheduleIT ($AppId) - the Invardia Support app stays its owner until it does; run the install again" }
        $null = Invoke-SitGraph -Method DELETE -Path "applications/$AppObjectId/owners/$SupportId/`$ref" -Auth $Auth
        for ($i = 0; $i -lt 6 -and $SupportId -in ($now = & $owners); $i++) { Start-Sleep 5 }
        $removed = $SupportId -notin $now
        if (-not $removed) { throw "the Invardia Support app still reads back as owner of the app registration ScheduleIT ($AppId) - run the install again" }
    } elseif ($SupportId) { $removed = $true }
    [pscustomobject]@{ UpdaterOwner = $upd; SupportRemoved = $removed; Action = $action }
}

# SECAUDIT-1a 4a (never lose SQL access): the server's standing Entra admin is the customer's OWN admin group
$script:SitSqlAdminGroupName = 'grp-sit-sql-admins'
function Resolve-SitSqlAdminGroup {
    <# The SQL admin group: -GroupId (given, or kept in the facts) must be a security group; else the one named
       grp-sit-sql-admins; else it is created (security group, no mail). Returns { Id; DisplayName; Created }. #>
    param([Parameter(Mandatory)][hashtable]$Auth, [string]$GroupId)
    if ($GroupId) {
        if ($GroupId -notmatch $script:SitGuidRx) { throw "-SqlAdminGroupId '$GroupId' is not a GUID" }
        $g = try { Invoke-SitGraph -Path "groups/$GroupId`?`$select=id,displayName,securityEnabled" -Auth $Auth } catch { if ("$_" -match 'HTTP 404') { $null } else { throw } }
        if (-not $g) { throw "the SQL admin group $GroupId does not exist in this tenant" }
        if (-not $g.securityEnabled) { throw "the SQL admin group '$($g.displayName)' is not a security group - Azure SQL takes a security group as its admin" }
        return [pscustomobject]@{ Id = "$($g.id)"; DisplayName = "$($g.displayName)"; Created = $false }
    }
    $f = [uri]::EscapeDataString("displayName eq '$script:SitSqlAdminGroupName'")
    $found = @((Invoke-SitGraph -Path "groups?`$filter=$f&`$select=id,displayName,securityEnabled" -Auth $Auth).value | Where-Object { $_ })
    if ($found.Count -gt 1) { throw "$($found.Count) groups are named $script:SitSqlAdminGroupName - name the one to use with -SqlAdminGroupId" }
    if ($found.Count -eq 1) {
        if (-not $found[0].securityEnabled) { throw "the group $script:SitSqlAdminGroupName is not a security group - name another with -SqlAdminGroupId" }
        return [pscustomobject]@{ Id = "$($found[0].id)"; DisplayName = "$($found[0].displayName)"; Created = $false }
    }
    $g = try {
        Invoke-SitGraph -Method POST -Path 'groups' -Auth $Auth -Body @{
            displayName = $script:SitSqlAdminGroupName; mailEnabled = $false; mailNickname = $script:SitSqlAdminGroupName; securityEnabled = $true
            description = 'ScheduleIT: the Entra admin of its Azure SQL server (the customer''s own admins; break-glass)' }
    } catch {
        # no right to create a group (Group.Create): the customer makes it (Invardia 2026-12-04)
        if ("$_" -match 'HTTP 403|Authorization_RequestDenied|Insufficient privileges') { throw "no group $script:SitSqlAdminGroupName exists and this sign-in may not create one - create a security group for the SQL admins and pass -SqlAdminGroupId <object id>" }
        throw
    }
    for ($i = 0; $i -lt 12; $i++) { try { $null = Invoke-SitGraph -Path "groups/$($g.id)?`$select=id" -Auth $Auth; break } catch { Start-Sleep 5 } }   # Entra replication
    [pscustomobject]@{ Id = "$($g.id)"; DisplayName = $script:SitSqlAdminGroupName; Created = $true }
}
function Test-SitGraphReplicationError([string]$Text) {
    # pure: Entra has not replicated an object created moments ago - a 404 (Request_ResourceNotFound) or, on a new app's
    # service principal, 400 NoBackingApplicationObject; or a 400 "One or more added object references do not exist for the
    # following modified properties" when a new MEMBER or OWNER is not replicated yet (review L4)
    "$Text" -match 'NoBackingApplicationObject|HTTP 404|Request_ResourceNotFound|One or more added object references do not exist'
}
function Invoke-SitGraphNewObjectCall {
    <# A Graph call that names an object created in THIS run (Entra replication races at customer installs, 2026-12-05: the portal's
       service principal POST answered 400 NoBackingApplicationObject one second after its app was created; the SQL admin
       group's members/$ref POST answered 404 although the members read had worked). Only that answer is tried again,
       -StepSeconds apart, -Tries in all (12 x 5 s = about 1 minute); any other error is thrown at once, and the last
       replication error when it does not clear. Returns what -Call returns. #>
    param([Parameter(Mandatory)][scriptblock]$Call, [string]$What = 'the Graph call', [int]$Tries = 12, [int]$StepSeconds = 5)
    for ($i = 1; ; $i++) {
        try { return (& $Call) }
        catch {
            if (-not (Test-SitGraphReplicationError "$($_.Exception.Message)") -or $i -ge $Tries) { throw }
            if ($i -eq 1) { Write-SitLog "$What`: Entra has not replicated the new object yet - trying again every $StepSeconds s (about $([int]($Tries * $StepSeconds / 60)) min)" WARN }
            Start-Sleep -Seconds $StepSeconds
        }
    }
}
function Add-SitGroupMember {
    # adds one member to a group; $true when it was added now, $false when it was a member already
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$GroupId, [Parameter(Mandatory)][string]$MemberId)
    if ($GroupId -notmatch $script:SitGuidRx -or $MemberId -notmatch $script:SitGuidRx) { throw 'a group and a member are GUIDs' }
    # a group created moments ago can still answer 404 on its members AND on the member add (Entra replication; a customer
    # install stopped on each, 2026-12-05): up to 12 tries 5 s apart on a 404, any other error at once
    $members = @(Invoke-SitGraphNewObjectCall -What 'the SQL admin group''s members' -Call { Invoke-SitGraph -Path "groups/$GroupId/members?`$select=id" -Auth $Auth -All } | ForEach-Object { "$($_.id)" })
    if ($MemberId -in $members) { return $false }
    try { $null = Invoke-SitGraphNewObjectCall -What 'the SQL admin group''s new member' -Call { Invoke-SitGraph -Method POST -Path "groups/$GroupId/members/`$ref" -Auth $Auth -Body @{ '@odata.id' = "https://graph.microsoft.com/v1.0/directoryObjects/$MemberId" } } }
    catch { if ("$_" -notmatch 'already exist') { throw } ; return $false }
    $true
}
function Assert-SitSqlAdminNow {
    <# The probe after an admin-group change (1.2.28, a customer install 2026-12-05): signed in AND holding the admin's
       right in the database. A sign-in the server lets in before it sees the new membership has no CREATE TABLE: that
       throws the "not an admin yet" text Invoke-SitSqlLoginWait waits for. #>
    param([Parameter(Mandatory)][hashtable]$Auth)
    $r = @(Invoke-SitSql -Query "SELECT HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'CREATE TABLE') AS can" -Auth $Auth)[0]
    if ("$($r.can)" -ne '1') { throw 'SQL admin not yet: signed in, but the server does not see the SQL admin group membership yet (no CREATE TABLE in the database)' }
}
function Invoke-SitSqlLoginWait {
    <# Runs -Probe until a sign-in to Azure SQL works: a new admin group or a new membership takes a few minutes to reach
       the server. Only a refused LOGIN is waited for - and, with Assert-SitSqlAdminNow as the probe, a sign-in that has no
       admin right yet (1.2.28); anything else (a firewall refusal included) goes to the caller at once. Every retry signs in
       with a fresh token, within the same -WaitSeconds budget.
       Returns the seconds it waited (0 = the first sign-in worked), for the deploy report. #>
    param([Parameter(Mandatory)][scriptblock]$Probe, [int]$WaitSeconds = 300, [int]$StepSeconds = 20, [scriptblock]$Refresh)
    for ($i = 0; ; $i++) {
        # every retry signs in with a NEW token (install review MEDIUM): a cached one never carries the new membership
        if ($i -gt 0 -and $Refresh) { & $Refresh }
        try { $null = & $Probe; return [int]($i * $StepSeconds) }
        catch {
            $m = "$($_.Exception.Message)"
            if ((Get-SitClientIpFromSqlError $m) -or $m -notmatch 'Login failed|18456|token-identified principal|^SQL admin not yet:') { throw }
            if ($i * $StepSeconds -ge $WaitSeconds) {
                if ($m -match '^SQL admin not yet:') { throw "Azure SQL still gives no admin right after $WaitSeconds s (the server does not see the SQL admin group membership yet) - run the install again" }
                throw "Azure SQL still refuses the sign-in after $WaitSeconds s (a new SQL admin group or membership needs a fresh sign-in) - run the install again: $(($m -split "`n")[0])"
            }
            Start-Sleep -Seconds $StepSeconds
        }
    }
}

function Get-SitSupportSession {
    if ($script:SitInstallSeam.Session) { return (& $script:SitInstallSeam.Session) }
    $s = Get-Variable -Scope Global -Name InvardiaSupportState -ValueOnly -ErrorAction SilentlyContinue
    if ($s -is [hashtable]) { $s } else { $null }
}

function Assert-SitSupportSession {
    # the Support session is the profile's: its environment, its tenant, a subscription the environment names
    param([Parameter(Mandatory)]$Profile, $Session)
    if (-not ($Session -is [System.Collections.IDictionary])) { throw "no Invardia Support session for install '$($Profile.Name)' - connect with . Connect-InvardiaSupport.ps1 -Environment $($Profile.SupportHandle) -Production -Reason '<why>'" }
    if ("$($Session['Environment'])" -ne $Profile.SupportHandle) { throw "the Support session is for environment '$($Session['Environment'])', not '$($Profile.SupportHandle)' (install '$($Profile.Name)') - refused" }
    if ("$($Session['TenantId'])".ToLowerInvariant() -ne $Profile.TenantId) { throw "the Support session signs in to tenant $($Session['TenantId']), install '$($Profile.Name)' is tenant $($Profile.TenantId) - refused" }
    $subs = @($Session['Subscriptions'] | Where-Object { $_ } | ForEach-Object { "$_".ToLowerInvariant() })
    if ($Profile.SubscriptionId -notin $subs) { throw "Support environment '$($Profile.SupportHandle)' does not name subscription $($Profile.SubscriptionId) - refused (the environment's subscriptions are the only ones it may touch)" }
    if ("$($Session['AppId'])" -notmatch $script:SitGuidRx) { throw "the Support session has no app id - refused" }
    # framework INSTALL-HANDOFF check 2, owner decision e05da3df (2026-12-04): an app sign-in is accepted ONLY as the
    # Invardia Support app recorded for this environment (the install answer's supportAppId) - the exact app id, nothing else
    if ("$($Profile.SupportAppId)" -notmatch $script:SitGuidRx) { throw "install '$($Profile.Name)' records no supportAppId (the Invardia Support app's app id for environment '$($Profile.SupportHandle)') - refused: add it to its profile (Install-ScheduleIT.ps1 -SupportAppId)" }
    if ("$($Session['AppId'])".ToLowerInvariant() -ne "$($Profile.SupportAppId)".ToLowerInvariant()) { throw "the Support session signs in as app $($Session['AppId']), not the Invardia Support app recorded for environment '$($Profile.SupportHandle)' ($($Profile.SupportAppId)) - refused" }
}

function Get-SitProductionMismatch {
    <# Pure (reads nothing). 1.2.31 (e), 2026-12-07 image-patch redeploy: a profile said production:true while the Support
       app has the environment as DEVELOPMENT, so Connect-InvardiaSupport refused -Production with a bare message. The install
       profile's "production" must follow the Support environment's kind (Production <-> true; Development / Test <-> false).
       -Message = the connect script's refusal ("-Production given, but this environment is <Kind>" / "this is a PRODUCTION
       environment"), or -SessionProduction = the kind an already connected session was opened as. -> the mismatch in plain
       words, naming the profile file and the right value; $null when it is not a production mismatch. #>
    param([Parameter(Mandatory)]$Profile, [AllowEmptyString()][string]$Message = '', [Nullable[bool]]$SessionProduction = $null)
    $dir = try { Get-SitInstallsDir -Repo $(if ($Profile.Repo) { $Profile.Repo } else { $script:SitRepo }) } catch { 'internal\installs' }
    $file = Join-Path $dir "$($Profile.Name).json"
    $h = "$($Profile.SupportHandle)"
    $say = { param([bool]$want, [string]$kind)
        "The install profile $file says `"production`": $(([bool]$Profile.Production).ToString().ToLowerInvariant()), but Invardia's Support app has environment '$h' as $kind. Set `"production`": $($want.ToString().ToLowerInvariant()) in $file (the Support environment's kind decides; the installer records it from the environment it connects to) and run again - nothing was changed." }
    if ($Message -match '-Production given, but this environment is (\w+)') { return (& $say $false "$($Matches[1].ToUpperInvariant()) (not production)") }
    if ($Message -match '(?i)this is a PRODUCTION environment') { return (& $say $true 'PRODUCTION') }
    if ($null -ne $SessionProduction -and [bool]$SessionProduction -ne [bool]$Profile.Production) {
        return (& $say ([bool]$SessionProduction) $(if ($SessionProduction) { 'PRODUCTION (the Support session in this window was connected with -Production)' } else { 'a non-production environment (the Support session in this window was connected without -Production)' }))
    }
    $null
}
function Get-SitInstallAuth {
    <# Signs in for the install, ALWAYS through the Invardia Support app of the install's Support environment
       (New-SitSupportProxy: every call recorded in the environment's audit log, SQL and Key Vault through their own recorded
       calls) - the internal install too since 1.2.36 (INTERNAL-VIA-SUPPORT, owner decision c5ee0575: "Yes - Support app,
       never Tier 0"); or - a customer's auth 'browser' - the customer admin's own browser sign-in (the installer).
       The Tier-0 management identity is never used and never a fallback: a profile that asks for it ('mfn') is refused, and
       an internal install whose Support environment is not registered is refused with the name of what is missing.
       Returns { Kind; Auth (for -Auth); AppId; TenantId; ObjectId; PrincipalType; UserName }. -ResolveObjectId: the
       Support app's object id in the install's tenant (one Graph read), for the deploy role's grants. #>
    param([Parameter(Mandatory)]$Profile, [string]$Reason = 'ScheduleIT deploy', [switch]$ResolveObjectId)
    if ($Profile.Auth -eq 'mfn') {
        if ($Profile.Kind -ne 'internal') { throw 'a customer install signs in through the Invardia Support app only, never the MFN management SPN - refused' }
        throw 'the internal install never signs in as the Tier-0 management identity (owner decision c5ee0575, INTERNAL-VIA-SUPPORT): it signs in through the Invardia Support app - refused'
    }
    Assert-SitInstallProfile $Profile
    if (-not (Get-Command New-SitAuth -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $script:SitRepo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force -Global }
    if ($Profile.Kind -eq 'internal') {
        # no automatic fallback to Tier 0 (owner decision c5ee0575): a missing Support environment refuses, naming it. A
        # security patch that truly needs the management identity is told to Invardia first and run by hand - never here.
        if ("$($Profile.SupportHandle)" -cnotmatch $script:SitNameRx) { throw "the internal install names no Invardia Support environment (SupportHandle in deploy\internal\SitInternalInstall.ps1) - refused: Invardia must register the internal install's Support environment (handle 'internal', tenant $($Profile.TenantId), subscription $($Profile.SubscriptionId)); the Tier-0 management identity is never a fallback (owner decision c5ee0575)" }
        if ("$($Profile.SupportAppId)" -notmatch $script:SitGuidRx) { throw "the internal install records no supportAppId for Support environment '$($Profile.SupportHandle)' (SupportAppId in deploy\internal\SitInternalInstall.ps1) - refused: Invardia names the Support app of that environment; the Tier-0 management identity is never a fallback (owner decision c5ee0575)" }
    }
    if ($Profile.Auth -eq 'browser') {
        if ($Profile.Kind -ne 'customer') { throw 'the internal install never signs in with a browser - refused' }
        return (New-SitBrowserInstallAuth -Profile $Profile -ResolveObjectId:$ResolveObjectId)
    }
    if ("$Reason".Trim().Length -lt 3) { throw 'a deploy through the Invardia Support app needs -Reason (shown in the environment''s audit log)' }
    $s = Get-SitSupportSession
    if (-not ($s -is [System.Collections.IDictionary]) -or "$($s['Environment'])" -ne $Profile.SupportHandle) {
        # 1.2.31 (e): a profile whose production flag is not the Support environment's kind is said in plain words - which
        # file, which value - instead of the connect script's bare refusal (Get-SitProductionMismatch)
        try {
            if ($script:SitInstallSeam.Connect) { & $script:SitInstallSeam.Connect $Profile $Reason }
            else {
                # the Support app is connected in this window first (the installer), or - in the vendor's tree on the support
                # host - connected here with Invardia's connect script
                $ivc = Get-Variable -Scope Script -Name SitInternal -ValueOnly -ErrorAction SilentlyContinue
                $connect = if ($ivc) { "$($ivc.SupportConnect)" } else { '' }
                if (-not $connect -or -not (Test-Path -LiteralPath $connect)) { throw "no Invardia Support session for environment $($Profile.SupportHandle) in this window - connect it first (Connect-InvardiaSupport -Environment $($Profile.SupportHandle)$(if ($Profile.Production) { ' -Production' }) -Reason '<why>')" }
                . $connect -Environment $Profile.SupportHandle -Production:([bool]$Profile.Production) -Reason $Reason
            }
        } catch {
            $why = Get-SitProductionMismatch -Profile $Profile -Message "$($_.Exception.Message)"
            if ($why) { throw $why }
            throw
        }
        $s = Get-SitSupportSession
    }
    Assert-SitSupportSession -Profile $Profile -Session $s
    # a session connected before (the installer's window) carries the kind it was connected as: a profile that says otherwise
    # is said, never silently used for the next connect
    if ($s.Contains('Production') -and $null -ne $s['Production'] -and [bool]$s['Production'] -ne [bool]$Profile.Production) {
        $msg = Get-SitProductionMismatch -Profile $Profile -SessionProduction ([bool]$s['Production'])
        if (Get-Command Write-SitLog -ErrorAction SilentlyContinue) { Write-SitLog $msg WARN } else { Write-Warning $msg }
    }
    $auth = New-SitSupportProxy -TenantId $Profile.TenantId -AppId "$($s['AppId'])" -Reason ($Reason.Trim())
    $oid = $null
    if ($ResolveObjectId) {
        $sp = Invoke-SitGraph -Path "servicePrincipals(appId='$($s['AppId'])')?`$select=id" -Auth $auth
        $oid = "$($sp.id)"
        if ($oid -notmatch $script:SitGuidRx) { throw "the Support app's service principal in tenant $($Profile.TenantId) could not be read" }
    }
    [pscustomobject]@{ Kind = 'support'; Auth = $auth; AppId = "$($s['AppId'])"; TenantId = $Profile.TenantId; ObjectId = $oid; PrincipalType = 'ServicePrincipal'; UserName = $null }
}

# INTERNAL-VIA-SUPPORT rights (Invardia ruling 2026-12-08 on owner decision c5ee0575): the decision covers EXACTLY the rights
# the Invardia Support app holds at a CUSTOMER ScheduleIT install for the installer - the same roles, the same scopes, rg-sit
# only. ONE list for both kinds: Kinds = the installs the row applies to; Held = setup (the Support app's Setup level, given
# outside these scripts), run (opened by the install run and closed at its end, deploy\Close-SitInstallGrants.ps1) or
# standing. The internal install uses a SUBSET of the customer rows (tests/ScheduleIT.InternalViaSupport.Tests.ps1).
$script:SitSupportAppRights = @(
    [pscustomobject]@{ Right = 'Contributor'; Scope = '<rg>'; Held = 'setup'; Kinds = @('customer', 'internal'); Use = 'the deploys create and change the resources in the install''s resource group; the release run reads and starts caj-sit-updater (at a customer Invardia''s Invoke-InvardiaInstallJob does the same)' }
    [pscustomobject]@{ Right = 'User Access Administrator'; Scope = '<rg>'; Held = 'setup'; Kinds = @('customer', 'internal'); Use = 'the deploys grant the identities their rights from sit-identity-rights.json, create the SQL audit writer role and open the run''s own grants' }
    [pscustomobject]@{ Right = 'Storage Blob Data Contributor'; Scope = '<st>/containers/releases'; Held = 'run'; Kinds = @('customer', 'internal'); Use = 'the deploy role: opened by Deploy-ScheduleITBase for the run (at internal also by a Support-app run, Invoke-SitInternalRun), closed by Close-SitInstallGrants' }
    [pscustomobject]@{ Right = 'Key Vault Secrets Officer'; Scope = '<kv>'; Held = 'run'; Kinds = @('customer', 'internal'); Use = 'the deploy role: the install key placeholders; opened for the run (at internal also by a Support-app run, Invoke-SitInternalRun), closed by Close-SitInstallGrants' }
    [pscustomobject]@{ Right = 'member of grp-sit-sql-admins (the SQL server''s Entra admin)'; Scope = '<sql>'; Held = 'run'; Kinds = @('customer', 'internal'); Use = 'Deploy-SitSql: the schema and the access (at internal also a Support-app run, Invoke-SitInternalRun: the storage-to-SQL copy); recorded before it is added, removed by Close-SitInstallGrants' }
    [pscustomobject]@{ Right = 'Microsoft Graph AppRoleAssignment.ReadWrite.All'; Scope = 'tenant'; Held = 'setup'; Kinds = @('customer', 'internal'); Use = 'Grant-SitGraphRoles: the job identities'' Graph roles from sit-identity-rights.json (the Support app''s Graph set, framework G6)' }
    [pscustomobject]@{ Right = 'Microsoft Graph: find or create grp-sit-sql-admins and change its members'; Scope = 'tenant'; Held = 'setup'; Kinds = @('customer', 'internal'); Use = 'Deploy-SitSql: the SQL admin group (the Support app''s Graph set, framework G6)' }
    [pscustomobject]@{ Right = 'Microsoft Graph: the portal''s app registration'; Scope = 'tenant'; Held = 'setup'; Kinds = @('customer', 'internal'); Use = 'Deploy-SitWeb: the sign-in app registration (the Support app''s Graph set, framework G6)' }
    [pscustomobject]@{ Right = 'Storage Queue Data Message Sender'; Scope = '<st>/queues/sit-support'; Held = 'standing'; Kinds = @('customer'); Use = 'the one support request, with the customer''s consent (the internal install has no support queue)' }
    [pscustomobject]@{ Right = 'SQL sit_support_read (the read-only user [Invardia Support])'; Scope = '<sql>'; Held = 'standing'; Kinds = @('customer'); Use = 'support access, with the customer''s level (the internal install has no support roles)' }
)
# what the internal install's vendor scripts would need BEYOND the customer rows and is NOT decided: never granted, never
# used - a path that needs one is refused (Get-SitNewRightRefusal) until the owner decides. EMPTY since lane l36d:
#  - (a)-(d) the agent rollout, the unsigned cloud code publish, the break-glass pull and the storage-to-SQL copy run INSIDE a
#    Support-app run of the internal install (Invardia ruling 2026-12-08, AUTO-DECIDE-1, no new right; $script:SitInternalRunOps);
#  - (e) the environment join is decided and granted: $script:SitInternalExtraRights below.
$script:SitInternalNewRights = [ordered]@{}
# the ONE right the internal install's Support app holds BEYOND the customer set (REQUIREMENTS INTERNAL-NEW-RIGHTS (e)): owner
# decision cf06e931 ("A) Grant the one right"), granted by Invardia 2026-12-08 - a custom role holding ONLY
# Microsoft.App/managedEnvironments/join/action, assignable only at Invardia's environment cae-invardia, assigned to the
# internal Support app there. Used by Deploy-SitCloudJobs (caj-sit-events) and Deploy-SitImagePatchJob (internal
# caj-sit-imagepatch): those jobs run in Invardia's environment because its queue account's firewall admits that subnet.
# Nothing in these scripts grants it (Invardia does); a job in ANY other environment outside rg-sit is refused.
$script:SitInternalExtraRights = @(
    [pscustomobject]@{ Right = 'Microsoft.App/managedEnvironments/join/action (custom role "Invardia Container Apps environment join", that action only)'; Scope = 'cae-invardia (Invardia''s Container Apps environment: EventsEnvironmentRg / EventsEnvironmentName in the vendor-only install file)'; Held = 'setup (granted by Invardia)'; Decision = 'cf06e931'; Use = 'deploy\Deploy-SitCloudJobs.ps1 (caj-sit-events), deploy\Deploy-SitImagePatchJob.ps1 (internal caj-sit-imagepatch)' }
)
function Get-SitInternalExtraRights {
    # Pure. The rights the internal install's Support app holds beyond the customer set - exactly the one environment join
    @($script:SitInternalExtraRights | ForEach-Object { [pscustomobject]@{ Right = $_.Right; Scope = $_.Scope; Held = $_.Held; Decision = $_.Decision; Use = $_.Use } })
}
function Get-SitInternalJoinEnvironmentId {
    # the ONE environment outside rg-sit the internal install may join (cae-invardia), from the vendor-only install file
    param([Parameter(Mandatory)]$Profile)
    if ($Profile.Kind -ne 'internal') { return $null }
    $iv = Get-SitInternalValues
    if (-not "$($iv.EventsEnvironmentRg)" -or -not "$($iv.EventsEnvironmentName)") { return $null }
    "/subscriptions/$($Profile.SubscriptionId)/resourceGroups/$($iv.EventsEnvironmentRg)/providers/Microsoft.App/managedEnvironments/$($iv.EventsEnvironmentName)"
}
function Test-SitJobEnvironmentAllowed {
    <# True when a container job of this install may run in -EnvironmentId: an environment in the install's resource group
       (every install), or - the internal install only - Invardia's environment cae-invardia (owner decision cf06e931, the one
       join right). Anything else outside rg-sit is refused (case-insensitive ARM ids). #>
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)][AllowEmptyString()][string]$EnvironmentId, [Parameter(Mandatory)][string]$ResourceGroupId)
    if (Test-SitScopeInResourceGroup -Scope $EnvironmentId -ResourceGroupId $ResourceGroupId) { return $true }
    $join = Get-SitInternalJoinEnvironmentId -Profile $Profile
    [bool]($join -and "$EnvironmentId".TrimEnd('/').ToLowerInvariant() -eq $join.ToLowerInvariant())
}
function Get-SitJobEnvironmentRefusal {
    # Pure. The refusal of a job in an environment outside the install's resource group that is not the one granted join
    param([Parameter(Mandatory)][string]$What, [string]$EnvironmentId)
    "$What`: refused - the environment $("$EnvironmentId".Split('/')[-1]) is outside the install's resource group and is not the one environment the internal install's Invardia Support app may join (cae-invardia: owner decision cf06e931, the custom role 'Invardia Container Apps environment join', granted by Invardia). A customer install's jobs run in its own environment in its resource group; any other environment is a new right for the owner to decide. Never a fallback to another identity."
}
function Get-SitSupportAppRights {
    <# Pure. The rights the Invardia Support app holds for a ScheduleIT install of this kind (customer / internal): one row
       per right { Right; Scope; Held; Use }. The internal rows are a subset of the customer rows (one list). #>
    param([Parameter(Mandatory)][ValidateSet('customer', 'internal')][string]$Kind)
    @($script:SitSupportAppRights | Where-Object { $Kind -in $_.Kinds } | ForEach-Object { [pscustomobject]@{ Right = $_.Right; Scope = $_.Scope; Held = $_.Held; Use = $_.Use } })
}
function Get-SitInternalNewRights {
    # Pure. What the internal install would need beyond the customer rows - never granted; each path refuses
    @(foreach ($k in $script:SitInternalNewRights.Keys) { $n = $script:SitInternalNewRights[$k]; [pscustomobject]@{ Use = $k; Right = $n.Right; Scope = $n.Scope; Held = $n.Held; Script = $n.Script; Why = $n.Why } })
}
function Get-SitNewRightRefusal {
    <# Pure. The refusal of a path that needs a right the Support app does not hold at a customer install ($script:SitInternalNewRights). #>
    param([Parameter(Mandatory)][string]$Use, [string]$What)
    $n = $script:SitInternalNewRights[$Use]
    if (-not $n) { throw "'$Use' is not a known new right" }
    "$(if ($What) { "$What`: " })refused - needs owner decision (new right): $($n.Right) on $($n.Scope), held $($n.Held) - $($n.Why). The Invardia Support app holds at the internal install exactly the rights it holds at a customer ScheduleIT install (owner decision c5ee0575, Invardia ruling 2026-12-08); anything beyond is the owner's to decide (REQUIREMENTS INTERNAL-VIA-SUPPORT). Never a fallback to another identity."
}
function Test-SitScopeInResourceGroup {
    # Pure. True when an ARM id is the resource group itself or inside it (case-insensitive, as ARM answers ids)
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Scope, [Parameter(Mandatory)][string]$ResourceGroupId)
    $s = "$Scope".TrimEnd('/').ToLowerInvariant(); $rg = "$ResourceGroupId".TrimEnd('/').ToLowerInvariant()
    [bool]($s -and ($s -eq $rg -or $s.StartsWith("$rg/")))
}

# ---- INTERNAL-RUN-1 (lane l36d, 1.2.36; Invardia ruling 2026-12-08, AUTO-DECIDE-1 - no new right) -------------------------
# The agent rollout, the unsigned cloud code publish, the break-glass pull and the storage-to-SQL copy run INSIDE a
# Support-app run of the internal install, like a customer install run: the run-time rights the customer installer opens
# (the customer rows of $script:SitSupportAppRights held 'run') are opened at the run's start, recorded BEFORE each is made
# (internal\internal.open-grants.json), and ALWAYS closed and read back at its end (deploy\Close-SitInstallGrants.ps1
# -Install internal), also when a step fails. One way, as at a customer. Outside such a run each path refuses, naming the
# wrapper (deploy\Invoke-SitInternalRun.ps1). The run is marked by internal\internal.run.json (its run id) and the
# process variable SIT_INTERNAL_RUN (the same id; a child pwsh inherits it, so the rollout's Publish-SitAgentPackage child
# is inside the run too). (e) the join on cae-invardia is a granted setup right (owner decision cf06e931,
# $script:SitInternalExtraRights), never opened or closed by a run.
$script:SitInternalRunOps = [ordered]@{
    AgentRollout     = [pscustomobject]@{ Use = 'agent-rollout'; Script = 'tools\Invoke-SitAgentRollout.ps1'; SignsIn = 'deploy\Publish-SitAgentPackage.ps1'; Grants = @('releases'); What = 'the agent rollout (agent-<version>.zip, latest.json, latest-canary.json in releases/)' }
    CloudCode        = [pscustomobject]@{ Use = 'cloud-code-publish'; Script = 'deploy\Publish-SitCloudCode.ps1'; SignsIn = 'deploy\Publish-SitCloudCode.ps1'; Grants = @('releases'); What = 'the unsigned cloud code publish (cloud-<version>.zip, cloud-latest.json in releases/)' }
    PullNow          = [pscustomobject]@{ Use = 'break-glass-pull'; Script = 'deploy\Invoke-SitProPullNow.ps1'; SignsIn = 'deploy\Invoke-SitProPullNow.ps1'; Grants = @('releases', 'vault'); What = 'the break-glass pull (the install key and the licence from the vault, the release into releases/)' }
    CopyStorageToSql = [pscustomobject]@{ Use = 'storage-to-sql-copy'; Script = 'tools\Copy-SitStorageToSql.ps1'; SignsIn = 'tools\Copy-SitStorageToSql.ps1'; Grants = @('sql-admin'); What = 'the storage-to-SQL copy (every table, as the SQL admin)' }
    # the internal deploy (1.2.36 review round 1 M1): the base deploy and the SQL deploy open their own run-time grants (the
    # deploy role, the SQL admin membership: recorded before each is made) - the run opens nothing before them, but ALWAYS
    # closes and reads back what they opened. Outside a run both refuse at -Install internal (Assert-SitInternalDeployRun).
    Deploy           = [pscustomobject]@{ Use = 'internal-deploy'; Script = 'deploy\Deploy-ScheduleITBase.ps1, Deploy-SitSql.ps1, Grant-SitGraphRoles.ps1, Deploy-SitWeb.ps1, Deploy-SitCloudJobs.ps1, Deploy-SitImagePatchJob.ps1'; SignsIn = 'deploy\Deploy-ScheduleITBase.ps1'; Grants = @(); Opens = 'Storage Blob Data Contributor on <st>/containers/releases + Key Vault Secrets Officer on <kv> (opened by the base deploy) + member of grp-sit-sql-admins on <sql> (added by the SQL deploy)'; What = 'the internal deploy (the base deploy and the SQL deploy open the deploy role and the SQL admin membership for the run)' }
}
# the run-time grants by key: each one IS a customer row of $script:SitSupportAppRights (Held run) - looked up there, never a
# right of its own (Get-SitInternalRunRights refuses a key that is not exactly one such row)
$script:SitInternalRunGrantRows = [ordered]@{
    'releases'  = @{ Right = 'Storage Blob Data Contributor'; Scope = '<st>/containers/releases' }
    'vault'     = @{ Right = 'Key Vault Secrets Officer'; Scope = '<kv>' }
    'sql-admin' = @{ Right = 'member of grp-sit-sql-admins (the SQL server''s Entra admin)'; Scope = '<sql>' }
}
$script:SitInternalRunOpNames = @('AgentRollout', 'CloudCode', 'PullNow', 'CopyStorageToSql', 'Deploy')
function Get-SitInternalRunRights {
    <# Pure. The rights a Support-app run of the internal install opens for -Operation: the customer run-time rows of
       $script:SitSupportAppRights the operations need (one per grant key, never twice) - { Key; Right; Scope; Held; Use }.
       Deploy opens none here: its own scripts open (and record) theirs. #>
    param([Parameter(Mandatory)][ValidateSet('AgentRollout', 'CloudCode', 'PullNow', 'CopyStorageToSql', 'Deploy')][string[]]$Operation)
    $keys = @($Operation | ForEach-Object { @($script:SitInternalRunOps[$_].Grants) } | Select-Object -Unique)
    @(foreach ($k in $script:SitInternalRunGrantRows.Keys) {
        if ($k -notin $keys) { continue }
        $g = $script:SitInternalRunGrantRows[$k]
        $row = @($script:SitSupportAppRights | Where-Object { $_.Right -eq $g.Right -and $_.Scope -eq $g.Scope -and $_.Held -eq 'run' -and 'customer' -in $_.Kinds -and 'internal' -in $_.Kinds })
        if ($row.Count -ne 1) { throw "run grant '$k' ($($g.Right) on $($g.Scope)) is not one run-time right the Support app holds at a customer install - refused (no new right)" }
        [pscustomobject]@{ Key = $k; Right = $row[0].Right; Scope = $row[0].Scope; Held = $row[0].Held; Use = $row[0].Use }
    })
}
function Get-SitInternalRunPath {
    # the run marker next to the install's grant record: internal\internal.run.json
    param([Parameter(Mandatory)]$Profile)
    Join-Path (Split-Path -Parent $Profile.FactsPath) "$($Profile.Name).run.json"
}
function Get-SitInternalRun {
    <# The Support-app run of the internal install this process is inside, or $null: SIT_INTERNAL_RUN names a run id AND
       internal\internal.run.json (written by that run, removed at its end) holds the same id. #>
    param([string]$Repo = $script:SitRepo)
    $id = "$env:SIT_INTERNAL_RUN".Trim()
    if ($id -notmatch $script:SitGuidRx) { return $null }
    $p = try { Get-SitInternalRunPath (Get-SitInstallProfile -Install 'internal' -Repo $Repo) } catch { return $null }
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $r = try { Get-Content -LiteralPath $p -Raw | ConvertFrom-Json } catch { return $null }
    if (-not $r -or "$($r.runId)" -ne $id) { return $null }
    $r
}
function Test-SitInternalRunUse {
    # True when this process is inside a Support-app run of the internal install that was opened for -Use
    param([Parameter(Mandatory)][string]$Use, [string]$Repo = $script:SitRepo)
    $r = Get-SitInternalRun -Repo $Repo
    [bool]($r -and $Use -in @($r.uses | ForEach-Object { "$_" }))
}
function Get-SitInternalRunRefusal {
    <# Pure. The refusal of an internal run operation called OUTSIDE a Support-app run of the internal install: names the
       script, the run-time rights it needs and the wrapper command that runs it inside one. #>
    param([Parameter(Mandatory)][string]$Use, [string]$Script)
    $op = @($script:SitInternalRunOps.Keys | Where-Object { $script:SitInternalRunOps[$_].Use -eq $Use })
    if (-not $op.Count) { throw "'$Use' is not an internal run operation" }
    $o = $script:SitInternalRunOps[$op[0]]
    $need = if (@($o.Grants).Count) { @(Get-SitInternalRunRights -Operation $op[0] | ForEach-Object { "$($_.Right) on $($_.Scope)" }) -join ' + ' } else { "$($o.Opens)" }
    "$(if ($Script) { $Script } else { $o.SignsIn }): refused outside a Support-app run of the internal install - $($o.What) needs $need, which the Invardia Support app holds only for an install / update run (opened at its start, closed at its end, as at a customer; Invardia ruling 2026-12-08, AUTO-DECIDE-1). Run it inside one: pwsh -NoProfile -File deploy\Invoke-SitInternalRun.ps1 -Operation $($op[0]) -Reason '<why>' (it opens the run's grants, runs it and always closes them). Never a fallback to another identity."
}
function Assert-SitInternalDeployRun {
    <# 1.2.36 review round 1 M1: the deploy role and the SQL admin membership are never standing at the internal install
       either. Deploy-ScheduleITBase and Deploy-SitSql open them for the run, so at -Install internal they run ONLY inside a
       Support-app run of the internal install opened for the deploy (deploy\Invoke-SitInternalRun.ps1 -Operation Deploy:
       its finally always closes and reads back); outside one they refuse BEFORE any sign-in or write, naming the wrapper.
       A customer install is unchanged (its installer closes in its own finally). #>
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)][string]$Script)
    if ($Profile.Kind -ne 'internal') { return }
    $repo = if ($Profile.PSObject.Properties['Repo'] -and $Profile.Repo) { "$($Profile.Repo)" } else { $script:SitRepo }
    if (-not (Test-SitInternalRunUse -Use 'internal-deploy' -Repo $repo)) { throw (Get-SitInternalRunRefusal -Use 'internal-deploy' -Script $Script) }
}

function Get-SitInternalSupportAuth {
    <# INTERNAL-VIA-SUPPORT (owner decision c5ee0575): the sign-in of the vendor's own release / publish scripts that work on
       the internal install - the internal install's Invardia Support app, exactly as its deploy (Get-SitInstallAuth). Never
       the Tier-0 management identity, never a fallback to it: a missing Support environment refuses with its name.
       -Use names what the sign-in is for (Invardia ruling 2026-12-08: only the rights the Support app holds at a customer
       install): updater-start (the release run's read and start of caj-sit-updater: Contributor on rg-sit) signs in at any
       time; agent-rollout, cloud-code-publish, break-glass-pull and storage-to-sql-copy need a run-time right, so they sign
       in only INSIDE a Support-app run of the internal install opened for them (Invoke-SitInternalRun, lane l36d;
       Invardia ruling 2026-12-08, AUTO-DECIDE-1) - outside one they are refused BEFORE any sign-in, naming the wrapper.
       Returns the -Auth value (a Proxy). #>
    param([Parameter(Mandatory)][ValidateLength(3, 500)][string]$Reason,
        [Parameter(Mandatory)][ValidateSet('updater-start', 'agent-rollout', 'cloud-code-publish', 'break-glass-pull', 'storage-to-sql-copy')][string]$Use, [string]$Repo = $script:SitRepo)
    if ($script:SitInternalNewRights.Contains($Use)) { throw (Get-SitNewRightRefusal -Use $Use -What $script:SitInternalNewRights[$Use].Script) }
    if ($Use -ne 'updater-start' -and -not (Test-SitInternalRunUse -Use $Use -Repo $Repo)) { throw (Get-SitInternalRunRefusal -Use $Use) }
    (Get-SitInstallAuth -Profile (Get-SitInstallProfile -Install 'internal' -Repo $Repo) -Reason $Reason).Auth
}

function Open-SitRunRoleGrant {
    <# One run-time role assignment of the identity that runs the install, exactly as the base deploy's Grant opens the deploy
       role (deploy\Deploy-ScheduleITBase.ps1): the fixed assignment name (Get-SitRoleAssignmentName), RECORDED in the
       install's grant record BEFORE it is made (Add-SitOpenGrantRecord), the same right under another name recorded too,
       then read back (Confirm-SitRoleAssignment). Closed by deploy\Close-SitInstallGrants.ps1. #>
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$Scope,
          [Parameter(Mandatory)][string]$PrincipalId, [Parameter(Mandatory)][string]$Role, [string]$PrincipalType = 'ServicePrincipal')
    $arm = 'https://management.azure.com'; $subId = "/subscriptions/$($Profile.SubscriptionId)"
    $f = [uri]::EscapeDataString("roleName eq '$Role'")
    $rd = @(Invoke-SitRest -Uri "$arm$subId/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$f" -Auth $Auth -All)
    if ($rd.Count -ne 1) { throw "built-in role '$Role' not found" }
    $rdId = "$subId/providers/Microsoft.Authorization/roleDefinitions/$($rd[0].name)"
    $name = Get-SitRoleAssignmentName -Scope $Scope -PrincipalId $PrincipalId -Role $Role
    Add-SitOpenGrantRecord -Profile $Profile -Entry "$Scope/providers/Microsoft.Authorization/roleAssignments/$name|$Role"
    $body = @{ properties = @{ roleDefinitionId = $rdId; principalId = $PrincipalId; principalType = $PrincipalType } }
    try { $null = Invoke-SitRest -Method PUT -Uri "$arm$Scope/providers/Microsoft.Authorization/roleAssignments/$name`?api-version=2022-04-01" -Body $body -Auth $Auth; Write-SitLog "$Role opened for this run on $(($Scope -split '/')[-1])" WARN }
    catch {
        if ("$_" -notmatch 'RoleAssignmentExists') { throw }
        # the same right under another assignment name: recorded too, so the close removes it
        foreach ($x in @((Invoke-SitRest -Uri "$arm$Scope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $Auth).value | Where-Object { "$($_.properties.principalId)" -eq $PrincipalId -and "$($_.properties.roleDefinitionId)" -eq $rdId -and "$($_.properties.scope)" -eq $Scope })) {
            Add-SitOpenGrantRecord -Profile $Profile -Entry "$($x.id)|$Role"
        }
        Write-SitLog "$Role on $(($Scope -split '/')[-1]) exists - recorded, closed at the end of this run" WARN
    }
    $null = Confirm-SitRoleAssignment -Scope $Scope -PrincipalId $PrincipalId -RoleDefinitionId $rdId -RoleName $Role -Auth $Auth
    $rdId
}
function Wait-SitKeyVaultRight {
    # the base deploy's Key Vault wait: a 403 (the Secrets Officer right still spreading) is waited for, up to -Tries x
    # -StepSeconds; the probe LISTS the secrets (no value is read)
    param([Parameter(Mandatory)][hashtable]$Auth, [Parameter(Mandatory)][string]$VaultName, [int]$Tries = 12, [int]$StepSeconds = 15)
    for ($i = 1; ; $i++) {
        try { $null = Invoke-SitRest -Uri "https://$VaultName.vault.azure.net/secrets?maxresults=1&api-version=7.4" -Resource KeyVault -Auth $Auth -MaxRetries 1; return }
        catch {
            if ("$_" -notmatch 'HTTP 403') { throw }
            if ($i -ge $Tries) { throw "$VaultName`: no data access after $([int]($Tries * $StepSeconds / 60)) min (the Secrets Officer right has not reached the vault yet) - run again" }
            if ($i -eq 1) { Write-SitLog "$VaultName`: the Secrets Officer right is still spreading in Azure - waiting" WARN }
            Start-Sleep -Seconds $StepSeconds
        }
    }
}
function Open-SitInternalRunGrants {
    <# Opens the run-time grants of a Support-app run of the internal install (-Rights from Get-SitInternalRunRights), the
       way the customer installer opens them, and waits until Azure gives them:
         releases   Storage Blob Data Contributor on releases - the deploy role row of the rights file (as the base deploy),
                    waited for with Invoke-SitStorageRightWait (a probe read of releases/)
         vault      Key Vault Secrets Officer on the install's vault - the deploy role row, waited for as the base deploy does
         sql-admin  the Support app a member of the SQL admin group (grp-sit-sql-admins, the facts' sqlAdminGroupId), recorded
                    BEFORE it is added (as Deploy-SitSql), waited for with Invoke-SitSqlLoginWait + Assert-SitSqlAdminNow
       Every grant is in internal\internal.open-grants.json before it is made: the caller ALWAYS closes them. #>
    param([Parameter(Mandatory)]$Profile, [Parameter(Mandatory)]$InstallAuth, [Parameter(Mandatory)][object[]]$Rights, [string]$RightsFile)
    if ($Profile.Kind -ne 'internal') { throw 'Open-SitInternalRunGrants is for the internal install only (a customer''s grants are opened by its installer)' }
    $auth = $InstallAuth.Auth; $oid = "$($InstallAuth.ObjectId)"
    if ($oid -notmatch $script:SitGuidRx) { throw 'the identity that runs the internal run has no object id - nothing is opened' }
    $f = Read-SitInstallFacts $Profile
    $rgId = "/subscriptions/$($Profile.SubscriptionId)/resourceGroups/$($Profile.ResourceGroup)"
    if (-not $RightsFile) { $RightsFile = Join-Path (Join-Path $Profile.Repo 'deploy') 'sit-identity-rights.json' }
    # the deploy role exactly as the base deploy grants it at this install (Get-SitInstallRights -DeployPrincipalId)
    $ri = Get-SitInstallRights -Profile $Profile -Rights (Get-Content -LiteralPath $RightsFile -Raw | ConvertFrom-Json) -DeployPrincipalId $oid
    $deployRows = @(@($ri.roles | Where-Object role -eq 'deploy')[0].rights.azure | ForEach-Object { ("$_" -replace '\s*\[[^\]]*\]\s*$', '').Trim() })
    $keys = @($Rights | ForEach-Object { "$($_.Key)" })
    foreach ($r in @($Rights | Where-Object { $_.Key -in 'releases', 'vault' })) {
        if ("$($r.Right)@$($r.Scope)" -notin $deployRows) { throw "$($r.Right) on $($r.Scope) is not a deploy-role right of this install - refused (no new right)" }
        $scope = if ($r.Key -eq 'releases') { "$rgId/providers/Microsoft.Storage/storageAccounts/$($f.storageAccount)/blobServices/default/containers/releases" } else { "$rgId/providers/Microsoft.KeyVault/vaults/$($f.keyVault)" }
        $null = Open-SitRunRoleGrant -Profile $Profile -Auth $auth -Scope $scope -PrincipalId $oid -Role $r.Right
    }
    if ('sql-admin' -in $keys) {
        $g = Resolve-SitSqlAdminGroup -Auth $auth -GroupId "$($f.PSObject.Properties['sqlAdminGroupId'] ? $f.sqlAdminGroupId : '')"
        Add-SitOpenGrantRecord -Profile $Profile -Entry "group:$($g.Id):$oid|the Invardia Support app's membership of $($g.DisplayName) (SQL admin for this install run)"
        $added = Add-SitGroupMember -Auth $auth -GroupId $g.Id -MemberId $oid
        Write-SitLog "the Invardia Support app is a member of $($g.DisplayName) for this run only$(if (-not $added) { ' (it was a member already)' }) - removed at the end (deploy\Close-SitInstallGrants.ps1)" WARN
    }
    # a grant still spreading in Azure is waited for, as the installer does
    if ('releases' -in $keys) { Invoke-SitStorageRightWait -What 'releases/ (this run''s Blob Data Contributor)' -Action { $null = Get-SitBlob -Account $f.storageAccount -Container releases -Name 'cloud-latest.json' -Auth $auth } }
    if ('vault' -in $keys) { Wait-SitKeyVaultRight -Auth $auth -VaultName $f.keyVault }
    if ('sql-admin' -in $keys) {
        $prevSql = $env:SIT_SQL; $prevConn = $env:SIT_SQL_CONNECTION
        try {
            $env:SIT_SQL = "$($f.sqlServer)/$($f.sqlDatabase)"; $env:SIT_SQL_CONNECTION = $null
            $null = Invoke-SitSqlLoginWait -Refresh $(if ($auth['RefreshSql']) { $auth['RefreshSql'] } else { {} }) -Probe { Assert-SitSqlAdminNow -Auth $auth }
        } finally { $env:SIT_SQL = $prevSql; $env:SIT_SQL_CONNECTION = $prevConn }
    }
    Write-SitLog "the run's grants are open: $(@($Rights | ForEach-Object { "$($_.Right) on $($_.Scope)" }) -join '; ')" WARN
}
function Invoke-SitInternalRun {
    <# A Support-app run of the internal install (INTERNAL-RUN-1, lane l36d): marks the run (internal\internal.run.json +
       SIT_INTERNAL_RUN), opens the run-time grants -Operation needs (& $Open $profile $rights - only customer run-time rows,
       checked here against Get-SitSupportAppRights), runs each operation (& $Run[<operation>]) and ALWAYS - in a finally,
       also when the open or a step throws - closes the grants (& $Close $profile: deploy\Close-SitInstallGrants.ps1) and
       reads the close back (the grant record holds nothing open). A close that does not read back throws (the operation's
       own error said with it); otherwise an operation's error is thrown as it was. Returns { RunId; Operations; Done;
       Results; Rights; Closed }. #>
    param([Parameter(Mandatory)][ValidateSet('AgentRollout', 'CloudCode', 'PullNow', 'CopyStorageToSql', 'Deploy')][string[]]$Operation,
          [Parameter(Mandatory)][ValidateLength(10, 500)][string]$Reason,
          [Parameter(Mandatory)][scriptblock]$Open, [Parameter(Mandatory)][scriptblock]$Close,
          [Parameter(Mandatory)][System.Collections.IDictionary]$Run,
          [string]$Repo = $script:SitRepo, [datetime]$NowUtc = [datetime]::UtcNow, [int]$StaleHours = 6)
    $ops = @($Operation | Select-Object -Unique)
    foreach ($o in $ops) { if (-not ($Run[$o] -is [scriptblock])) { throw "no step given for operation $o" } }
    $inst = Get-SitInstallProfile -Install 'internal' -Repo $Repo
    $rights = @(Get-SitInternalRunRights -Operation $ops)
    # the guard: this run opens only rights the Support app holds at a CUSTOMER install for its install run - never more
    $cust = @(Get-SitSupportAppRights -Kind customer | Where-Object Held -eq 'run' | ForEach-Object { "$($_.Right)|$($_.Scope)" })
    foreach ($r in $rights) { if ("$($r.Right)|$($r.Scope)" -notin $cust) { throw "$($r.Right) on $($r.Scope) is not a run-time right of the Support app at a customer install - refused (no new right)" } }
    $marker = Get-SitInternalRunPath $inst
    if (Test-Path -LiteralPath $marker) {
        $old = try { Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json } catch { $null }
        $at = if ($old -and $old.startedUtc -is [datetime]) { $old.startedUtc.ToUniversalTime() }   # ConvertFrom-Json reads an ISO time as a date
            elseif ($old -and "$($old.startedUtc)") { try { ([datetime]::Parse("$($old.startedUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)) } catch { $null } } else { $null }
        if ($at -and $at -gt $NowUtc.AddHours(-$StaleHours)) { throw "another Support-app run of the internal install is open (run $($old.runId): $(@($old.operations) -join ', '), since $($old.startedUtc)) - wait for it to end (its close would close this run's grants too). A run that stopped hard leaves $marker behind: run deploy\Close-SitInstallGrants.ps1 -Install internal, then delete it" }
        Write-SitLog "a stale run marker ($marker, $(if ($old) { "run $($old.runId)" } else { 'unreadable' })) is replaced - its grants, if any, are closed at the end of this run" WARN
    }
    $runId = [guid]::NewGuid().ToString()
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $marker) | Out-Null
    [ordered]@{ runId = $runId; operations = $ops; uses = @($ops | ForEach-Object { $script:SitInternalRunOps[$_].Use }); reason = $Reason.Trim(); startedUtc = $NowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ'); rights = @($rights | ForEach-Object { "$($_.Right) on $($_.Scope)" }) } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $marker -Encoding utf8
    $prevEnv = $env:SIT_INTERNAL_RUN; $env:SIT_INTERNAL_RUN = $runId
    $results = [ordered]@{}; $done = [System.Collections.Generic.List[string]]::new(); $failure = $null; $closeError = $null; $left = @()
    Write-SitLog "Support-app run $runId of the internal install ($($ops -join ', ')): $Reason" WARN
    try {
        # Deploy alone opens nothing before its steps (its scripts open their own grants); the close below still runs
        if ($rights.Count) { & $Open $inst $rights }
        foreach ($o in $ops) {
            Write-SitLog "run $runId`: $o ($($script:SitInternalRunOps[$o].Script))" INFO
            $step = $Run[$o]; $results[$o] = & $step
            $done.Add($o)
        }
    } catch { $failure = $_ }
    finally {
        # ALWAYS: the close, then its read-back - also when the open or a step threw
        try { & $Close $inst } catch { $closeError = $_ }
        $left = @(try { @((Read-SitOpenGrants $inst).open) } catch { "the grant record could not be read: $($_.Exception.Message)" })
        $env:SIT_INTERNAL_RUN = $prevEnv
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
    }
    if ($closeError -or $left.Count) {
        $m = "run $runId`: the run's grants are NOT all closed$(if ($closeError) { " - the close stopped: $(("$($closeError.Exception.Message)" -split "`n")[0])" })$(if ($left.Count) { " - still open: $($left -join '; ')" }) - run deploy\Close-SitInstallGrants.ps1 -Install internal again"
        if ($failure) { $m += " (the run itself stopped: $(("$($failure.Exception.Message)" -split "`n")[0]))" }
        throw $m
    }
    Write-SitLog "run $runId`: the run's grants are closed and read back" OK
    if ($failure) { throw $failure }
    [pscustomobject]@{ RunId = $runId; Operations = $ops; Done = @($done); Results = $results; Rights = $rights; Closed = $true }
}

function ConvertTo-SitSqlBatch {
    <# Pure. A parameterised statement -> ONE batch with its parameters declared as literals first, for a SQL call that
       takes text only (the Support app's audited SQL). Strings N'..' with every ' doubled; whole numbers BIGINT; times
       DATETIME2 (UTC); bytes 0x..; $null NULL. A parameter name is letters, digits and _ only. #>
    param([Parameter(Mandatory)][string]$Query, [System.Collections.IDictionary]$Parameters = @{})
    $sb = [Text.StringBuilder]::new()
    foreach ($k in @($Parameters.Keys | Sort-Object)) {
        if ("$k" -cnotmatch '^[A-Za-z_][A-Za-z0-9_]{0,63}$') { throw "SQL parameter name '$k' is not letters, digits and _" }
        $v = $Parameters[$k]
        $decl = if ($null -eq $v) { "NVARCHAR(MAX) = NULL" }
            elseif ($v -is [long] -or $v -is [int]) { "BIGINT = $([long]$v)" }
            elseif ($v -is [datetime]) { "DATETIME2 = '$($v.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffffff', [Globalization.CultureInfo]::InvariantCulture))'" }
            elseif ($v -is [byte[]]) { "VARBINARY(MAX) = 0x$([Convert]::ToHexString($v))" }
            else { "NVARCHAR(MAX) = N'$("$v".Replace("'", "''"))'" }
        [void]$sb.AppendLine("DECLARE @$k $decl;")
    }
    [void]$sb.Append($Query)
    $sb.ToString()
}

function New-SitSupportProxy {
    <# The Support app as a ScheduleIT.Common 'Proxy' sign-in (a customer install). EVERY call is recorded in the customer's
       audit log: ARM / Graph / Storage through Invoke-InvardiaSupportRequest; T-SQL ONLY through Invoke-InvardiaSupportSql;
       Key Vault ONLY through Invoke-InvardiaSupportKeyVault (Invardia 2026-12-04: no raw Support token for SQL or Key
       Vault). The raw token (Token) serves only ARM-audience exchanges the wrapper cannot carry (the registry's token
       exchange); ScheduleIT.Common refuses it for SQL and Key Vault. #>
    param([Parameter(Mandatory)][string]$TenantId, [Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)][string]$Reason)
    $why = $Reason; $batch = ${function:ConvertTo-SitSqlBatch}
    $send = {
        param($Method, $Uri, $Body, $ContentType, $Headers, $TokenResource)
        $a = @{ Method = $Method; Uri = $Uri; Reason = $why }
        if ($null -ne $Body) { $a.Body = $Body }
        if ($ContentType) { $a.ContentType = $ContentType }
        if ($Headers -and $Headers.Count) { $a.Headers = $Headers }
        if ($TokenResource) { $a.TokenResource = $TokenResource }
        Invoke-InvardiaSupportRequest @a
    }.GetNewClosure()
    $token = {
        param($Resource)
        if ("$Resource" -match 'database\.windows\.net|vault\.azure\.net') { throw "no raw Support token for $Resource - SQL and Key Vault go through the recorded Support calls" }
        Get-InvardiaSupportToken -Resource $Resource -Reason $why
    }.GetNewClosure()
    $sql = {
        param($Server, $Database, $Query, $Parameters, $NonQuery)
        $srv = if ("$Server" -match '\.database\.windows\.net$') { "$Server" } else { "$Server.database.windows.net" }
        # a read is recorded as a read (install review L3): only a plain SELECT that is not -NonQuery
        $ro = (-not $NonQuery) -and "$Query" -match '^\s*SELECT\b' -and "$Query" -notmatch '(?i)\b(INSERT|UPDATE|DELETE|MERGE|EXEC|EXECUTE|DROP|ALTER|CREATE|GRANT|INTO)\b'
        $r = Invoke-InvardiaSupportSql -Server $srv -Database $Database -Query (& $batch -Query $Query -Parameters $(if ($Parameters) { $Parameters } else { @{} })) -Reason $why -ReadOnly:$ro
        if ($NonQuery) { return [int]$r.RowsAffected }
        @(foreach ($row in @($r.Rows)) { $o = [ordered]@{}; foreach ($c in $row.Table.Columns) { $v = $row[$c.ColumnName]; $o[$c.ColumnName] = if ($v -is [DBNull]) { $null } else { $v } }; $o })
    }.GetNewClosure()
    $kv = {
        param($Method, $Uri, $Body)
        $u = [uri]$Uri
        $a = @{ Vault = $u.Host.Split('.')[0]; Method = $Method; Path = $u.AbsolutePath.TrimStart('/'); Reason = $why }
        $api = [regex]::Match($u.Query, 'api-version=([^&]+)').Groups[1].Value; if ($api) { $a.ApiVersion = $api }
        if ($null -ne $Body -and "$Body") { $a.Payload = $Body }
        Invoke-InvardiaSupportKeyVault @a
    }.GetNewClosure()
    # RefreshSql (install review MEDIUM): the Support app's SQL token is fetched again (-ForceRefresh), so the next audited
    # SQL call signs in with a token that carries a new admin group membership; the token itself never leaves Invardia's code
    $refresh = { $null = Get-InvardiaSupportToken -Resource 'https://database.windows.net' -ForceRefresh -Reason "$why (a fresh SQL sign-in)" }.GetNewClosure()
    # Download (INTERNAL-VIA-SUPPORT, 1.2.36): a binary read (a release zip in releases/) through the same recorded wrapper,
    # its bytes in ContentBytes (Invoke-InvardiaSupportRequest -AsBytes) - ScheduleIT.Common Save-SitBlobFile uses it
    $download = {
        param($Uri, $Headers, $TokenResource)
        $a = @{ Method = 'GET'; Uri = $Uri; Reason = $why; AsBytes = $true }
        if ($Headers -and $Headers.Count) { $a.Headers = $Headers }
        if ($TokenResource) { $a.TokenResource = $TokenResource }
        Invoke-InvardiaSupportRequest @a
    }.GetNewClosure()
    @{ Kind = 'Proxy'; TenantId = $TenantId; ClientId = $AppId; Send = $send; Token = $token; Sql = $sql; KeyVault = $kv; RefreshSql = $refresh; Download = $download }
}

function New-SitBrowserInstallAuth {
    <# A customer admin's OWN sign-in (the installer, by browser - never device code): $global:SitInstallBrowserSession =
       @{ TenantId; ObjectId; UserName; GetToken = { param($Resource) <bearer token> } }, set by support/Install-ScheduleIT.ps1.
       Its tenant must be the profile's. The calls are the admin's own, made with the admin's own tokens. #>
    param([Parameter(Mandatory)]$Profile, [switch]$ResolveObjectId)
    $b = Get-Variable -Scope Global -Name SitInstallBrowserSession -ValueOnly -ErrorAction SilentlyContinue
    if (-not ($b -is [System.Collections.IDictionary]) -or -not ($b['GetToken'] -is [scriptblock])) { throw "install '$($Profile.Name)' signs in by browser: run it through support\Install-ScheduleIT.ps1 (it signs you in)" }
    if ("$($b['TenantId'])".ToLowerInvariant() -ne $Profile.TenantId) { throw "the browser sign-in is for tenant $($b['TenantId']), install '$($Profile.Name)' is tenant $($Profile.TenantId) - refused" }
    $get = $b['GetToken']
    $send = {
        param($Method, $Uri, $Body, $ContentType, $Headers, $TokenResource)
        $h = @{}; if ($Headers) { foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] } }
        $h.Authorization = "Bearer $(& $get $TokenResource)"
        $p = @{ Method = $Method; Uri = $Uri; Headers = $h; SkipHttpErrorCheck = $true; ErrorAction = 'Stop' }
        if ($null -ne $Body) { $p.Body = $Body; $p.ContentType = $(if ($ContentType) { $ContentType } else { 'application/json' }) }
        $r = Invoke-WebRequest @p
        [pscustomobject]@{ StatusCode = [int]$r.StatusCode; Content = $(if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }); Headers = $r.Headers }
    }.GetNewClosure()
    $kv = { param($Method, $Uri, $Body) & $send $Method $Uri $Body 'application/json' @{} 'https://vault.azure.net' }.GetNewClosure()
    $sql = {
        param($Server, $Database, $Query, $Parameters, $NonQuery)
        $srv = if ("$Server" -match '\.database\.windows\.net$') { "$Server" } else { "$Server.database.windows.net" }
        $c = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$srv,1433;Database=$Database;Encrypt=True;TrustServerCertificate=False;Connection Timeout=30")
        try {
            $c.AccessToken = & $get 'https://database.windows.net'; $c.Open()
            $cmd = $c.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 300
            foreach ($k in @($Parameters.Keys)) { $v = $Parameters[$k]; [void]$cmd.Parameters.AddWithValue("@$k", $(if ($null -eq $v) { [DBNull]::Value } else { $v })) }
            if ($NonQuery) { return $cmd.ExecuteNonQuery() }
            $rd = $cmd.ExecuteReader()
            @(while ($rd.Read()) { $o = [ordered]@{}; for ($i = 0; $i -lt $rd.FieldCount; $i++) { $o[$rd.GetName($i)] = if ($rd.IsDBNull($i)) { $null } else { $rd.GetValue($i) } }; $o })
        } finally { $c.Dispose() }
    }.GetNewClosure()
    # RefreshSql: a NEW SQL token from the same sign-in (a new admin group membership is in a fresh token only)
    $refresh = { $null = & $get 'https://database.windows.net' -Fresh }.GetNewClosure()
    $auth = @{ Kind = 'Proxy'; TenantId = $Profile.TenantId; ClientId = 'browser'; Send = $send; Token = { param($Resource) & $get $Resource }.GetNewClosure(); Sql = $sql; KeyVault = $kv; RefreshSql = $refresh }
    [pscustomobject]@{ Kind = 'browser'; Auth = $auth; AppId = $null; TenantId = $Profile.TenantId; ObjectId = "$($b['ObjectId'])"; PrincipalType = 'User'; UserName = "$($b['UserName'])" }
}

function Set-SitInstallSeam {
    # tests only: fakes for the sign-ins (-Session { }, -Connect { param($Profile, $Reason) }); -Reset clears them. -Mfn is kept
    # so older tests still load, but since 1.2.36 (INTERNAL-VIA-SUPPORT) nothing calls it: no install signs in as Tier 0
    param([scriptblock]$Mfn, [scriptblock]$Session, [scriptblock]$Connect, [switch]$Reset)
    if ($Reset) { $script:SitInstallSeam.Mfn = $null; $script:SitInstallSeam.Session = $null; $script:SitInstallSeam.Connect = $null }
    if ($Mfn) { $script:SitInstallSeam.Mfn = $Mfn }
    if ($Session) { $script:SitInstallSeam.Session = $Session }
    if ($Connect) { $script:SitInstallSeam.Connect = $Connect }
}
