<#
  ScheduleIT.Common -- the ONE standard way a ScheduleIT job connects, logs and reports.

  * No module dependencies: REST + .NET only. PowerShell 7.2+ ONLY (owner 2026-11-19: "skip ps 5.1"; containers
    run pwsh 7) -- the same code runs on a Windows server and in Container Apps (Linux).
  * No secrets in scripts. Identity, in order of preference (Get-SitAccessToken -Auth Auto):
        1. Workload managed identity (Azure Container Apps / App Service: IDENTITY_ENDPOINT + IDENTITY_HEADER)
        2. VM managed identity (IMDS 169.254.169.254)            -- server jobs
        3. Service principal + certificate (client assertion, cert in LocalMachine\My or CurrentUser\My)
     A gMSA (Windows-integrated: WinRM, LDAP, SMB) needs no code at all -- the job's Windows identity IS the credential.
  * One log-line format: "[yyyy-MM-dd HH:mm:ss] [LEVEL] message" -- the ScheduleIT viewer colours by LEVEL.

  Public functions:
    New-SitAuth                 build an auth descriptor (MI / user-assigned MI / SPN+cert)
    Get-SitAccessToken          bearer token for a resource, cached until 5 min before expiry
    Invoke-SitRest              REST call with bearer token, retry on 429/5xx (Retry-After), optional paging
    Get-SitKeyVaultSecret       read a Key Vault secret over REST
    Invoke-SitGraph             Microsoft Graph shortcut (v1.0 / beta)
    Write-SitLog                standard log line (stdout; ERROR also to stderr)
    Send-SitMail                mail via Graph sendMail (app-only)
#>

#Requires -Version 7.2
Set-StrictMode -Version 3.0
$script:TokenCache = @{}
$script:Resources = @{
    Graph    = 'https://graph.microsoft.com'
    Arm      = 'https://management.azure.com'
    KeyVault = 'https://vault.azure.net'
    Storage  = 'https://storage.azure.com'
}

function Write-SitLog {
    <#
    .SYNOPSIS
    Writes one standard log line: [yyyy-MM-dd HH:mm:ss] [LEVEL] message.
    .DESCRIPTION
    The run viewer colours each line by its level. ERROR also goes to stderr. A line containing "ACTION REQ: <text>" is
    a finding: the run stays green and the finding is mailed once a day.
    .PARAMETER Message
    The text of the line.
    .PARAMETER Level
    DEBUG, INFO (the default), OK, WARN or ERROR.
    .EXAMPLE
    Write-SitLog "3 users checked" OK
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][ValidateSet('DEBUG', 'INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '[{0}] [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    # RS-12 (RELEASE-RUN-OBSERVABLE (a), lane l39c): inside a run that keeps its own log (SIT_RUN_LOG = the file,
    # SIT_RUN_LOG_PID = the process that owns it - deploy/SitBuild.ps1 Start-SitRunLog) the line goes to PowerShell's
    # information stream, so an in-process `*>&1 | Tee-Object` captures it (the console handle below bypasses every stream),
    # and is appended to the run log. A child process inherits the variables but not the PID: it writes to its stdout as
    # always, which the parent reads and logs itself.
    $runLog = "$env:SIT_RUN_LOG"
    if ($runLog -and "$env:SIT_RUN_LOG_PID" -eq "$PID") {
        try { [IO.File]::AppendAllText($runLog, "$line`n", [Text.UTF8Encoding]::new($false)) } catch { }
        Write-Information -MessageData $line -Tags 'SitLog' -InformationAction Continue
        return
    }
    if ($Level -eq 'ERROR') { [Console]::Error.WriteLine($line) } else { [Console]::Out.WriteLine($line) }
}

function New-SitAuth {
    <#
    .SYNOPSIS
    Describes which identity to sign in with; pass the result as -Auth to the other functions.
    .DESCRIPTION
    -ManagedIdentity: the system-assigned managed identity (server or container). -ManagedIdentity -ClientId <guid>: a
    user-assigned managed identity. -TenantId -ClientId -CertificateThumbprint: an app with a certificate. Nothing: Auto
    (the workload managed identity, then the server's). No secrets are ever passed.
    .PARAMETER ManagedIdentity
    Use a managed identity.
    .PARAMETER ClientId
    The client id of a user-assigned managed identity, or of the app.
    .PARAMETER TenantId
    The tenant of the app (certificate sign-in).
    .PARAMETER CertificateThumbprint
    The thumbprint of the app's certificate in LocalMachine\My or CurrentUser\My.
    .EXAMPLE
    $auth = New-SitAuth -ManagedIdentity
    #>
    [CmdletBinding(DefaultParameterSetName = 'Auto')]
    param(
        [Parameter(ParameterSetName = 'MI', Mandatory)][switch]$ManagedIdentity,
        [Parameter(ParameterSetName = 'MI')][Parameter(ParameterSetName = 'Cert', Mandatory)][string]$ClientId,
        [Parameter(ParameterSetName = 'Cert', Mandatory)][string]$TenantId,
        [Parameter(ParameterSetName = 'Cert', Mandatory)][string]$CertificateThumbprint
    )
    switch ($PSCmdlet.ParameterSetName) {
        'MI'   { return @{ Kind = 'MI'; ClientId = $ClientId } }
        'Cert' { return @{ Kind = 'Cert'; TenantId = $TenantId; ClientId = $ClientId; Thumbprint = ($CertificateThumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant() } }
        default { return @{ Kind = 'Auto' } }
    }
}

function ConvertTo-SitBase64Url([byte[]]$Bytes) {
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-SitCertificate([string]$Thumbprint) {
    foreach ($store in 'Cert:\LocalMachine\My', 'Cert:\CurrentUser\My') {
        $c = Get-ChildItem -Path $store -ErrorAction SilentlyContinue | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
        if ($c) { return $c }
    }
    throw "Certificate $Thumbprint not found in LocalMachine\My or CurrentUser\My."
}

function New-SitClientAssertion([hashtable]$Auth) {
    $cert = Get-SitCertificate $Auth.Thumbprint
    $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
    if (-not $rsa) { throw "Certificate $($Auth.Thumbprint) has no usable RSA private key for this identity ($([Environment]::UserName))." }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $header = @{ alg = 'RS256'; typ = 'JWT'; x5t = (ConvertTo-SitBase64Url $cert.GetCertHash()) } | ConvertTo-Json -Compress
    $claims = @{
        aud = "https://login.microsoftonline.com/$($Auth.TenantId)/oauth2/v2.0/token"
        iss = $Auth.ClientId; sub = $Auth.ClientId; jti = [guid]::NewGuid().ToString()
        nbf = $now - 60; exp = $now + 600
    } | ConvertTo-Json -Compress
    $unsigned = (ConvertTo-SitBase64Url ([Text.Encoding]::UTF8.GetBytes($header))) + '.' + (ConvertTo-SitBase64Url ([Text.Encoding]::UTF8.GetBytes($claims)))
    $sig = $rsa.SignData([Text.Encoding]::UTF8.GetBytes($unsigned), [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    return $unsigned + '.' + (ConvertTo-SitBase64Url $sig)
}

function Get-SitAccessToken {
    <#
    .SYNOPSIS
    A bearer token for a resource, cached until 5 minutes before it expires.
    .DESCRIPTION
    Invoke-SitRest and Invoke-SitGraph get their token here; call it yourself only for an API they do not cover.
    .PARAMETER Resource
    Graph, Arm, KeyVault, Storage, or a full resource URI.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .PARAMETER Purpose
    With a Proxy sign-in only: the ONE named raw-token use, 'acr-token-exchange' (the registry's token exchange). Every
    other raw token is refused there.
    .EXAMPLE
    $token = Get-SitAccessToken -Resource Arm
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Resource,     # 'Graph' | 'Arm' | 'KeyVault' | 'Storage' | full resource URI
        [hashtable]$Auth = @{ Kind = 'Auto' },
        [ValidateSet('', 'acr-token-exchange')][string]$Purpose = ''
    )
    if ($script:Resources.ContainsKey($Resource)) { $Resource = $script:Resources[$Resource] }
    # Proxy: a sign-in another tool holds (a deploy for a customer install, through its support session); that tool issues
    # and caches the token
    # SQL and Key Vault never take a raw proxy token: they go through the proxy's own SQL / Key Vault calls (each one recorded)
    # RAW-TOKEN-1 (Invardia 2026-12-04): with a Proxy the ONE raw token is the registry's token exchange (ARM audience, its
    # form body carries the token, which the recording wrapper cannot); every other raw token is refused
    if ($Auth.Kind -eq 'Proxy') {
        if ($Resource -match 'database\.windows\.net|vault\.azure\.net') { throw "Get-SitAccessToken: no raw token for $Resource with this sign-in - SQL and Key Vault go through its own recorded calls" }
        if ($Purpose -ne 'acr-token-exchange' -or $Resource -ne $script:Resources.Arm) { throw "Get-SitAccessToken: no raw token for $Resource with this sign-in - the only one is the registry's token exchange (RAW-TOKEN-1); every other call goes through its recorded calls" }
        return [string](& $Auth.Token $Resource)
    }
    $key ='{0}|{1}|{2}|{3}' -f $Auth.Kind, $Auth['TenantId'], $Auth['ClientId'], $Resource
    $hit = $script:TokenCache[$key]
    if ($hit -and $hit.ExpiresOn -gt [DateTimeOffset]::UtcNow.AddMinutes(5)) { return $hit.Token }

    $kind = $Auth.Kind
    if ($kind -eq 'Auto') { $kind = 'MI' }
    $resp = $null; $last = $null
    for ($i = 1; $i -le 5; $i++) {
        try {
            if ($kind -eq 'Cert') {
                $body = @{
                    client_id = $Auth.ClientId; scope = "$Resource/.default"; grant_type = 'client_credentials'
                    client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
                    client_assertion = (New-SitClientAssertion $Auth)
                }
                $resp = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($Auth.TenantId)/oauth2/v2.0/token" -Body $body -ContentType 'application/x-www-form-urlencoded' -ErrorAction Stop
            }
            elseif ($env:IDENTITY_ENDPOINT -and -not $env:IDENTITY_HEADER -and ($env:IMDS_ENDPOINT -or $env:IDENTITY_ENDPOINT -like '*:40342*')) {
                # Azure Arc-enabled server: a 401 challenge names a key file only local admins (and the
                # 'Hybrid agent extension applications' group) can read; its content is the Basic credential
                $u = "$($env:IDENTITY_ENDPOINT)?api-version=2020-06-01&resource=$([uri]::EscapeDataString($Resource))"
                $first = Invoke-WebRequest -Uri $u -Headers @{ Metadata = 'true' } -SkipHttpErrorCheck -TimeoutSec 15
                $wa = "$($first.Headers['WWW-Authenticate'])"
                if ([int]$first.StatusCode -ne 401 -or $wa -notmatch 'realm=(.+)$') { throw "Arc identity endpoint did not challenge (HTTP $([int]$first.StatusCode))" }
                $key = Get-Content -LiteralPath $Matches[1].Trim() -Raw
                $resp = Invoke-RestMethod -Uri $u -Headers @{ Metadata = 'true'; Authorization = "Basic $key" } -ErrorAction Stop
            }
            elseif ($env:IDENTITY_ENDPOINT -and $env:IDENTITY_HEADER) {
                $u = "$($env:IDENTITY_ENDPOINT)?api-version=2019-08-01&resource=$([uri]::EscapeDataString($Resource))"
                if ($Auth['ClientId']) { $u += "&client_id=$($Auth.ClientId)" }
                $resp = Invoke-RestMethod -Uri $u -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER } -ErrorAction Stop
            }
            else {
                $u = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$([uri]::EscapeDataString($Resource))"
                if ($Auth['ClientId']) { $u += "&client_id=$($Auth.ClientId)" }
                $resp = Invoke-RestMethod -Uri $u -Headers @{ Metadata = 'true' } -TimeoutSec 15 -ErrorAction Stop
            }
            break
        }
        catch {
            $last = $_
            if ($i -lt 5) { Start-Sleep -Seconds ([math]::Pow(2, $i)) }
        }
    }
    if (-not $resp) { throw "Get-SitAccessToken: no token for '$Resource' via $kind after 5 attempts: $($last.Exception.Message)" }

    $exp = if ($resp.PSObject.Properties['expires_on'] -and $resp.expires_on) { [DateTimeOffset]::FromUnixTimeSeconds([long]$resp.expires_on) }
           else { [DateTimeOffset]::UtcNow.AddSeconds([int]$resp.expires_in) }
    $script:TokenCache[$key] = @{ Token = $resp.access_token; ExpiresOn = $exp }
    return $resp.access_token
}

# framework ACA-WRITE-API-1 (owner 2026-12-06): every PUT / PATCH of a Container Apps job or app uses api-version
# 2025-01-01 or newer - 2024-03-01 and older neither return nor keep a KEDA scale rule's identity, so a read -> change ->
# write silently drops it and the queue trigger stops starting executions, with no error anywhere.
$script:SitAcaMinWriteApi = '2025-01-01'

function Test-SitAcaWriteApi {
    <# Pure (ACA-WRITE-API-1). $null when the call may go; otherwise the refusal text. Refused: a PUT or PATCH of a
       Microsoft.App/jobs/<name> or Microsoft.App/containerApps/<name> resource itself whose api-version is below 2025-01-01
       (or missing). Reads, POST actions (start, stop, listSecrets), DELETE and child resources (executions, revisions,
       authConfigs) pass: they neither send nor drop a scale rule. #>
    param([string]$Method, [string]$Uri)
    if ("$Method".ToUpperInvariant() -notin 'PUT', 'PATCH') { return $null }
    $u = $null; if (-not [uri]::TryCreate("$Uri", [UriKind]::Absolute, [ref]$u)) { return $null }
    $path = [uri]::UnescapeDataString($u.AbsolutePath)
    if ($path -notmatch '(?i)/providers/Microsoft\.App/(jobs|containerApps)/([^/]+)/?$') { return $null }
    $kind = if ($Matches[1] -ieq 'jobs') { 'jobs' } else { 'containerApps' }; $name = $Matches[2]
    $ver = ''
    foreach ($kv in ($u.Query.TrimStart('?') -split '&')) { $p = $kv -split '=', 2; if ($p.Count -eq 2 -and $p[0] -ieq 'api-version') { $ver = [uri]::UnescapeDataString($p[1]) } }
    $date = if ($ver -match '^(\d{4}-\d{2}-\d{2})(-preview)?$') { $Matches[1] } else { '' }
    if ($date -and [string]::CompareOrdinal($date, $script:SitAcaMinWriteApi) -ge 0) { return $null }
    "refused: $Method of Microsoft.App/$kind/$name at api-version '$ver' - framework ACA-WRITE-API-1 needs api-version $($script:SitAcaMinWriteApi) or newer for a write of a Container Apps job or app (older versions neither return nor keep a KEDA scale rule's identity, so the write would silently drop it and the trigger would stop starting executions)"
}

function Get-SitScaleRuleIdentity {
    <# Pure (ACA-WRITE-API-1 pt 3). The KEDA scale rules of a Container Apps job (properties.configuration.eventTriggerConfig.
       scale.rules) or app (properties.template.scale.rules) as read (ARM shape): @({ Rule; Type; Identity }), Identity '' when
       the rule has none. Empty when the resource has no scale rule. #>
    param($Resource)
    # StrictMode-safe: a property that is not there is $null (an object as read, or a hashtable)
    $get = { param($o, $n) if ($null -eq $o) { return $null }; if ($o -is [System.Collections.IDictionary]) { return $o[$n] }; $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } else { $null } }
    $pr = & $get $Resource 'properties'
    if (-not $pr) { return @() }
    $rules = @(@(& $get (& $get (& $get (& $get $pr 'configuration') 'eventTriggerConfig') 'scale') 'rules') + @(& $get (& $get (& $get $pr 'template') 'scale') 'rules') | Where-Object { $_ })
    @(foreach ($r in $rules) { [pscustomobject]@{ Rule = "$(& $get $r 'name')"; Type = "$(& $get $r 'type')"; Identity = "$(& $get $r 'identity')" } })
}

function Test-SitScaleRuleIdentity {
    <# Pure (ACA-WRITE-API-1 pt 3). The read-back after a trigger / scale-rule write: what of -Expected (@{ <rule name> =
       <identity resource id> }) the resource as read (-Resource, GET at 2025-01-01 or newer) does NOT show. Empty = every
       rule reads back with its identity (resource ids compared case-insensitively). #>
    param($Resource, [Parameter(Mandatory)][hashtable]$Expected)
    $have = @(Get-SitScaleRuleIdentity $Resource)
    @(foreach ($k in $Expected.Keys) {
        $r = $have | Where-Object { $_.Rule -eq $k } | Select-Object -First 1   # StrictMode: no [0] on an empty list
        if (-not $r) { "scale rule '$k' did not read back" }
        elseif (-not $r.Identity) { "scale rule '$k' read back WITHOUT its identity (expected $($Expected[$k]))" }
        elseif ($r.Identity -ine "$($Expected[$k])") { "scale rule '$k' reads back identity $($r.Identity), expected $($Expected[$k])" }
    })
}

# JOB-RUN-LIMIT (framework 12.24): Azure's maximum run limit for a Container Apps job, 7 days. The pure patch / read-back
# below is shared by the updater (ScheduleIT.RunLimit.ps1 Invoke-SitJobRunLimit, its own four jobs every run) and the image
# patch job (Set-Image: every job it patches, in the same PATCH as the image; 1.2.37) - moved here from ScheduleIT.RunLimit.ps1.
$script:SitJobRunLimitSec = 604800
# The declared exception list (framework JOB-RUN-LIMIT, clarified 2026-12-12, PIM asked: "a hard timeout another rule REQUIRES
# is kept, declared in the product's exception list as kind framework-required with the rule cited"; kind + scope + reason,
# in code). The deploy, the updater and the image patch read it through Get-SitJobRunLimitSec, so none of them raises an
# exception job to 604800, and each read-back requires EXACTLY its declared limit. caj-sit-support-query keeps 900 s
# (PRIVATE-SUPPORT-READ-1 point 3: 120 s inline / 15 min export); its own self-stop (cloud/runner/Invoke-SitSupportQuery.ps1,
# exit 124 with the reported line) stays as well. The timer-job exception is not taken (no timer job is named).
$script:SitJobRunLimitExceptions = @(
    [pscustomobject]@{ Kind = 'framework-required'; Scope = 'caj-sit-support-query'; ReplicaTimeout = 900
        Reason = 'PRIVATE-SUPPORT-READ-1 point 3: a support read ends at 120 s inline / 15 min for an export' }
)

function Get-SitJobRunLimitExceptions {
    <# Pure. The declared run-limit exceptions: @({ Kind; Scope (the container job); ReplicaTimeout; Reason }). #>
    @($script:SitJobRunLimitExceptions)
}

function Get-SitJobRunLimitSec {
    <# Pure. The run limit a container job (-Name) must carry: its declared exception's ReplicaTimeout, else 604800. #>
    param([AllowEmptyString()][AllowNull()][string]$Name)
    $x = @($script:SitJobRunLimitExceptions | Where-Object { $_.Scope -ceq "$Name" })
    if ($x.Count) { [int]$x[0].ReplicaTimeout } else { $script:SitJobRunLimitSec }
}

function Get-SitRunLimitConfig {
    # replicaTimeout / replicaRetryLimit / triggerType of a job as read (ARM shape), and its name; $null values when absent.
    # StrictMode-safe (this module runs Set-StrictMode 3.0): a property that is not there is $null (an object as read, or a hashtable)
    param($Job)
    $get = { param($o, $n) if ($null -eq $o) { return $null }; if ($o -is [System.Collections.IDictionary]) { return $o[$n] }; $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } else { $null } }
    $c = & $get (& $get $Job 'properties') 'configuration'
    $to = & $get $c 'replicaTimeout'; $re = & $get $c 'replicaRetryLimit'
    [pscustomobject]@{
        Name = "$(& $get $Job 'name')"
        Timeout = $(if ($null -ne $to -and "$to" -match '^\d+$') { [int]$to } else { $null })
        Retry = $(if ($null -ne $re -and "$re" -match '^\d+$') { [int]$re } else { $null })
        Trigger = $(if ($c) { "$(& $get $c 'triggerType')" } else { '' })
    }
}

function Test-SitRunLimitTimeoutWrong {
    # Pure. Whether a timeout as read misses the job's limit: a declared exception must be EXACTLY its limit; every other
    # job at least 604800 (only ever raised)
    param($Have)
    $limit = Get-SitJobRunLimitSec $Have.Name
    if ($null -eq $Have.Timeout) { return $true }
    if ($limit -ne $script:SitJobRunLimitSec) { return $Have.Timeout -ne $limit }
    $Have.Timeout -lt $limit
}

function New-SitRunLimitPatch {
    <# Pure. The ONE PATCH body that brings a job as read (-Job, ARM shape) to the run limit, or $null when it already has
       it: configuration.replicaTimeout 604800 (only RAISED - a lower value, or none; a job in the declared exception list
       gets exactly its ReplicaTimeout, Get-SitJobRunLimitSec) and replicaRetryLimit 0, with the job's own triggerType (a
       configuration PATCH keeps everything else). Returns { Body; Changes; Before; After }. #>
    param([Parameter(Mandatory)]$Job)
    $have = Get-SitRunLimitConfig $Job
    $limit = Get-SitJobRunLimitSec $have.Name
    $cfg = [ordered]@{}; $changes = [System.Collections.Generic.List[string]]::new()
    if (Test-SitRunLimitTimeoutWrong $have) { $cfg.replicaTimeout = $limit; $changes.Add("replicaTimeout $(if ($null -eq $have.Timeout) { 'none' } else { $have.Timeout }) -> $limit") }
    if ($have.Retry -ne 0) { $cfg.replicaRetryLimit = 0; $changes.Add("replicaRetryLimit $(if ($null -eq $have.Retry) { 'none' } else { $have.Retry }) -> 0") }
    if (-not $cfg.Count) { return $null }
    if ($have.Trigger) { $cfg.triggerType = $have.Trigger }
    [pscustomobject]@{ Body = @{ properties = @{ configuration = $cfg } }; Changes = $changes.ToArray()
        Before = [ordered]@{ replicaTimeout = $have.Timeout; replicaRetryLimit = $have.Retry }
        After = [ordered]@{ replicaTimeout = $(if ($cfg.Contains('replicaTimeout')) { $limit } else { $have.Timeout }); replicaRetryLimit = 0 } }
}

function Test-SitRunLimitApplied {
    <# Pure. The read-back: what of the run limit the job as read (-Job) does NOT show. Empty = applied. With -Before (the
       job as read before the PATCH): every scale rule that had an identity must still read back with it (framework
       ACA-WRITE-API-1 pt 3 - caj-sit-events' queue rule). #>
    param($Job, $Before)
    $props = if ($null -eq $Job) { $null } elseif ($Job -is [System.Collections.IDictionary]) { $Job['properties'] } else { $p = $Job.PSObject.Properties['properties']; if ($p) { $p.Value } else { $null } }
    if (-not $Job -or -not $props) { return @('the job could not be read back') }
    $have = Get-SitRunLimitConfig $Job
    $d = [System.Collections.Generic.List[string]]::new()
    if (Test-SitRunLimitTimeoutWrong $have) { $d.Add("replicaTimeout $($have.Timeout), not $(Get-SitJobRunLimitSec $have.Name)") }
    if ($have.Retry -ne 0) { $d.Add("replicaRetryLimit $($have.Retry), not 0") }
    if ($Before) {
        $exp = @{}; foreach ($r in @(Get-SitScaleRuleIdentity $Before | Where-Object { $_.Identity })) { $exp[$r.Rule] = $r.Identity }
        if ($exp.Count) { foreach ($x in @(Test-SitScaleRuleIdentity -Resource $Job -Expected $exp)) { $d.Add($x) } }
    }
    $d.ToArray()
}

function Invoke-SitRest {
    <#
    .SYNOPSIS
    Calls a REST API with a bearer token; retries on 429 and 5xx (honouring Retry-After) and can follow paging.
    .DESCRIPTION
    The token resource is derived from the host (Graph, Azure Resource Manager, Key Vault, Storage) unless -Resource is
    given. A hashtable or object -Body is sent as JSON. With -All it follows nextLink and returns every .value item.
    .PARAMETER Uri
    The full URL.
    .PARAMETER Method
    GET (the default), POST, PUT, PATCH, DELETE or HEAD.
    .PARAMETER Resource
    The token resource; derived from the URL's host when omitted.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .PARAMETER Body
    The request body: an object (sent as JSON) or a string.
    .PARAMETER Headers
    Extra request headers.
    .PARAMETER ContentType
    The body's content type. Default: application/json.
    .PARAMETER All
    Follow @odata.nextLink / nextLink and return all .value items.
    .PARAMETER MaxRetries
    How often a 429 or 5xx is retried. Default: 6.
    .EXAMPLE
    $rgs = @(Invoke-SitRest -Uri 'https://management.azure.com/subscriptions/<id>/resourcegroups?api-version=2021-04-01' -All)
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD')][string]$Method = 'GET',
        [string]$Resource,                  # token resource; derived from the URI host when omitted
        [hashtable]$Auth = @{ Kind = 'Auto' },
        $Body,
        [hashtable]$Headers = @{},
        [string]$ContentType = 'application/json',
        [switch]$All,                        # follow @odata.nextLink / nextLink and return all .value items
        [int]$MaxRetries = 6
    )
    # ACA-WRITE-API-1: a write of a Container Apps job or app below 2025-01-01 is refused BEFORE the call (also in a dry run)
    $acaRefusal = Test-SitAcaWriteApi -Method $Method -Uri $Uri
    if ($acaRefusal) { throw "Invoke-SitRest: $acaRefusal" }
    if (-not $Resource) {
        $h = ([uri]$Uri).Host
        $Resource = if ($h -eq 'graph.microsoft.com') { 'Graph' }
                    elseif ($h -eq 'management.azure.com') { 'Arm' }
                    elseif ($h -like '*.vault.azure.net') { 'KeyVault' }
                    elseif ($h -like '*.core.windows.net') { 'Storage' }
                    else { throw "Invoke-SitRest: cannot derive token resource for host '$h'; pass -Resource." }
    }
    if ($null -ne $Body -and -not ($Body -is [string]) -and -not ($Body -is [byte[]])) { $Body = $Body | ConvertTo-Json -Depth 20 -Compress }
    # a dry run (ADMIN-UX-1 phase 4): reads run, a change is only recorded ("PLANNED CHANGE: would PATCH ...") and returns nothing
    if ($Method -notin 'GET', 'HEAD' -and (Test-SitDryRun)) { Add-SitDryRunChange -Method $Method -Uri $Uri -Body $Body; return $null }
    # MAIL-UTF8-1: a JSON body goes out as UTF-8 BYTES with charset=utf-8 (never a string body without a charset)
    if ($ContentType -match '^application/json' -and $ContentType -notmatch 'charset') { $ContentType = "$ContentType; charset=utf-8" }
    $wire = $Body; if ($Body -is [string]) { $wire = [Text.Encoding]::UTF8.GetBytes($Body) }   # an assignment, not an if-expression: that would unroll the bytes into object[]

    $items = New-Object System.Collections.ArrayList
    $next = $Uri
    while ($next) {
        $resp = $null
        for ($attempt = 1; ; $attempt++) {
            if ($Auth.Kind -eq 'Proxy') {
                # the call itself goes through the proxy (it records each change where its owner needs it); same contract
                $tr = if ($script:Resources.ContainsKey($Resource)) { $script:Resources[$Resource] } else { $Resource }
                if ($tr -eq $script:Resources.KeyVault -or ([uri]$next).Host -like '*.vault.azure.net') {
                    # Key Vault: through the proxy's own Key Vault call (each read / write recorded), never Send with a token
                    if (-not $Auth['KeyVault']) { throw 'Invoke-SitRest: this sign-in reaches Key Vault only through its own Key Vault call, and it has none' }
                    $pr = & $Auth.KeyVault $Method $next $(if ($Method -ne 'GET') { $Body })
                } else {
                $pr = & $Auth.Send $Method $next $(if ($Method -ne 'GET') { $Body }) $(if ($null -ne $Body -and $Method -ne 'GET') { $ContentType }) $Headers $tr
                }
                $code = [int]$pr.StatusCode
                if ($code -ge 200 -and $code -lt 300) { $resp = if ("$($pr.Content)".Trim()) { try { "$($pr.Content)" | ConvertFrom-Json } catch { "$($pr.Content)" } } else { $null }; break }
                if ($attempt -ge $MaxRetries -or ($code -ne 429 -and $code -lt 500 -and $code -ne 0)) { throw "Invoke-SitRest $Method $next -> HTTP $code $($pr.Content)" }
                Start-Sleep -Seconds ([math]::Min(60, [math]::Pow(2, $attempt))); continue
            }
            $hdr = @{ Authorization = 'Bearer ' + (Get-SitAccessToken -Resource $Resource -Auth $Auth) }
            foreach ($k in $Headers.Keys) { $hdr[$k] = $Headers[$k] }
            try {
                $p = @{ Uri = $next; Method = $Method; Headers = $hdr; ErrorAction = 'Stop' }
                if ($null -ne $Body -and $Method -ne 'GET') { $p.Body = $wire; $p.ContentType = $ContentType }
                $resp = Invoke-RestMethod @p
                break
            }
            catch {
                $err = $_   # the nested catches below would replace $_
                $code = 0
                try { $code = [int]$err.Exception.Response.StatusCode } catch { }
                if ($attempt -ge $MaxRetries -or ($code -ne 429 -and $code -lt 500 -and $code -ne 0)) {
                    $detail = if ($err.ErrorDetails) { $err.ErrorDetails.Message } else { '' }   # no body = no ErrorDetails (StrictMode)
                    throw "Invoke-SitRest $Method $next -> HTTP $code $($err.Exception.Message) $detail"
                }
                $wait = [math]::Min(60, [math]::Pow(2, $attempt))
                try { $ra = $err.Exception.Response.Headers.RetryAfter.Delta.TotalSeconds; if ($ra) { $wait = [int]$ra } } catch { }
                Start-Sleep -Seconds $wait
            }
        }
        if (-not $All) { return $resp }
        if ($resp -and $resp.PSObject.Properties['value']) { foreach ($v in $resp.value) { [void]$items.Add($v) } }
        $next = $null
        if ($resp) {
            if ($resp.PSObject.Properties['@odata.nextLink']) { $next = $resp.'@odata.nextLink' }
            elseif ($resp.PSObject.Properties['nextLink']) { $next = $resp.nextLink }
        }
    }
    return $items.ToArray()   # unrolled: callers write @(Invoke-SitRest -All ...)
}

function Invoke-SitGraph {
    <#
    .SYNOPSIS
    Calls Microsoft Graph (v1.0, or beta with -Beta) with the job's identity.
    .PARAMETER Path
    The Graph path, e.g. /users/x@y or identityProtection/riskyUsers.
    .PARAMETER Method
    GET (the default), POST, PATCH, PUT or DELETE.
    .PARAMETER Body
    The request body (sent as JSON).
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .PARAMETER Beta
    Call the beta endpoint instead of v1.0.
    .PARAMETER All
    Follow @odata.nextLink and return all items.
    .PARAMETER Headers
    Extra request headers (e.g. ConsistencyLevel = eventual).
    .EXAMPLE
    $users = @(Invoke-SitGraph -Path '/users?$select=id,userPrincipalName' -All)
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,         # e.g. '/users/x@y' or 'identityProtection/riskyUsers'
        [string]$Method = 'GET', $Body, [hashtable]$Auth = @{ Kind = 'Auto' },
        [switch]$Beta, [switch]$All, [hashtable]$Headers = @{}
    )
    $ver = if ($Beta) { 'beta' } else { 'v1.0' }
    $uri = "https://graph.microsoft.com/$ver/" + $Path.TrimStart('/')
    Invoke-SitRest -Uri $uri -Method $Method -Body $Body -Auth $Auth -Resource Graph -All:$All -Headers $Headers
}

function Get-SitKeyVaultSecret {
    <#
    .SYNOPSIS
    Reads a Key Vault secret over REST with the job's identity.
    .DESCRIPTION
    In a package, prefer a secretRef variable read with Get-SitVariable: the vault and name then live in the package's
    values, not in the script.
    .PARAMETER VaultName
    The vault's name (without .vault.azure.net).
    .PARAMETER Name
    The secret's name.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    $value = Get-SitKeyVaultSecret -VaultName $vault -Name 'my-secret'
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VaultName, [Parameter(Mandatory)][string]$Name, [hashtable]$Auth = @{ Kind = 'Auto' })
    $r = Invoke-SitRest -Uri "https://$VaultName.vault.azure.net/secrets/$Name`?api-version=7.4" -Resource KeyVault -Auth $Auth
    return $r.value
}

function Send-SitMail {
    <#
    .SYNOPSIS
    Sends a mail through Microsoft Graph (sendMail, app-only), not saved to Sent Items.
    .PARAMETER From
    The sending mailbox.
    .PARAMETER To
    One or more recipients.
    .PARAMETER Subject
    The subject.
    .PARAMETER Body
    The body text or HTML.
    .PARAMETER BodyType
    Text (the default) or HTML.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    Send-SitMail -From (Get-SitVariable -Name Mail.Sender) -To (Get-SitVariable -Name Mail.Support) -Subject 'Report' -Body $text
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string[]]$To,
        [Parameter(Mandatory)][string]$Subject, [Parameter(Mandatory)][string]$Body,
        [ValidateSet('Text', 'HTML')][string]$BodyType = 'Text', [hashtable]$Auth = @{ Kind = 'Auto' }
    )
    $msg = @{
        message = @{
            subject = $Subject; body = @{ contentType = $BodyType; content = $Body }
            toRecipients = @($To | ForEach-Object { @{ emailAddress = @{ address = $_ } } })
        }
        saveToSentItems = $false
    }
    # the mailbox is one path segment, encoded (security review of 858ff23, L1): a "/" or "?" can never reach another endpoint
    Invoke-SitGraph -Path "/users/$([uri]::EscapeDataString($From))/sendMail" -Method POST -Body $msg -Auth $Auth | Out-Null
}

# ---- dry run (ADMIN-UX-1 phase 4) ------------------------------------------------------------------------------------
# A package whose manifest says "supportsDryRun": true can be started as a DRY RUN. The runner sets SIT_DRYRUN=1 on the
# package's own process only, and the bootstrap fixes it as the constant $global:SitRunDryRun before any package code
# loads. Then Invoke-SitRest / Invoke-SitGraph (and the storage calls) run every GET, and only RECORD a POST / PATCH /
# PUT / DELETE: one log line "PLANNED CHANGE: would <METHOD> <host/path> (body: <keys>)" each - never a value, never a
# query string - that the run viewer lists under "Planned changes". The switch is latched when this module loads, so
# clearing the variable later cannot end a dry run.
$script:SitDryRun = ($env:SIT_DRYRUN -eq '1')
$script:SitDryRunChanges = [System.Collections.Generic.List[object]]::new()
function Test-SitDryRun {
    <#
    .SYNOPSIS
    True when this run is a dry run: changes through ScheduleIT.Common are recorded, not made.
    .DESCRIPTION
    Guard every change a package makes in another way (a file on a share, a program it starts) with
    if (-not (Test-SitDryRun)) { ... }. A web change through Invoke-SitRest / Invoke-SitGraph needs no guard: a dry run
    records it as a planned change and returns nothing.
    .EXAMPLE
    if (Test-SitDryRun) { Write-SitLog "would remove $path" } else { Remove-Item -LiteralPath $path }
    #>
    [CmdletBinding()]
    param()
    $g = Get-Variable -Name SitRunDryRun -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    [bool]($script:SitDryRun -or $env:SIT_DRYRUN -eq '1' -or $g -eq $true)
}
function Format-SitDryRunChange([string]$Method, [string]$Uri, $Body) {
    # one planned change as text: the method, host and path (no query string: it can carry a filter value or a SAS),
    # and the TOP-LEVEL keys of a JSON body - never a value
    $u = try { [uri]$Uri } catch { $null }
    $where = if ($u -and $u.IsAbsoluteUri) { $u.Host + $u.AbsolutePath + $(if ($u.Query) { '?...' }) } else { ($Uri -split '\?')[0] }
    if ($where.Length -gt 200) { $where = $where.Substring(0, 197) + '...' }
    $keys = @()
    if ($Body -is [string] -and $Body.TrimStart().StartsWith('{')) { try { $keys = @((ConvertFrom-Json -InputObject $Body -AsHashtable).Keys | Sort-Object) } catch { } }
    $b = if ($keys.Count) { " (body: $((@($keys | Select-Object -First 12) -join ', '))$(if ($keys.Count -gt 12) { ', ...' }))" } elseif ($null -ne $Body -and "$Body" -ne '') { ' (with a body)' } else { '' }
    "would $($Method.ToUpperInvariant()) $where$b"
}
function Add-SitDryRunChange([string]$Method, [string]$Uri, $Body) {
    $t = Format-SitDryRunChange -Method $Method -Uri $Uri -Body $Body
    $script:SitDryRunChanges.Add([pscustomobject]@{ Method = $Method.ToUpperInvariant(); Change = $t; AtUtc = [datetime]::UtcNow })
    Write-SitLog "PLANNED CHANGE: $t"
}
function Get-SitDryRunChanges {
    <#
    .SYNOPSIS
    The changes this dry run recorded so far (Method, Change, AtUtc), oldest first.
    .EXAMPLE
    Get-SitDryRunChanges | ForEach-Object Change
    #>
    [CmdletBinding()]
    param()
    @($script:SitDryRunChanges)
}

# ---- Azure Storage (OAuth only; the accounts have shared-key access OFF) -----------------------------------------

function Invoke-SitStorage {
    # Low-level storage call. Returns @{ Status; Headers; Content (string) }. Throws on non-2xx unless -AllowStatus.
    param(
        [Parameter(Mandatory)][string]$Uri, [string]$Method = 'GET', [hashtable]$Headers = @{},
        $Body, [string]$ContentType, [hashtable]$Auth = @{ Kind = 'Auto' }, [int[]]$AllowStatus = @(), [int]$MaxRetries = 5
    )
    # a dry run (phase 4): a storage write is recorded, never made (the runner's own process never has SIT_DRYRUN)
    if ($Method -notin 'GET', 'HEAD' -and (Test-SitDryRun)) { Add-SitDryRunChange -Method $Method -Uri $Uri -Body $null; return @{ Status = 202; Headers = @{}; Content = '' } }
    for ($attempt = 1; ; $attempt++) {
        $proxy = $Auth.Kind -eq 'Proxy'   # the call goes through the proxy's own sign-in (see Get-SitAccessToken)
        $h = @{ 'x-ms-version' = '2021-12-02'; 'x-ms-date' = [DateTime]::UtcNow.ToString('R') }
        if (-not $proxy) { $h.Authorization = 'Bearer ' + (Get-SitAccessToken -Resource Storage -Auth $Auth) }
        foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
        $p = @{ Uri = $Uri; Method = $Method; Headers = $h; SkipHttpErrorCheck = $true; ErrorAction = 'Stop' }
        if ($null -ne $Body) { $p.Body = $Body }
        if ($ContentType) { $p.ContentType = $ContentType }
        try { $r = if ($proxy) { & $Auth.Send $Method $Uri $Body $ContentType $h $script:Resources.Storage } else { Invoke-WebRequest @p } } catch {
            if ($attempt -ge $MaxRetries) { throw "Storage $Method $Uri failed: $($_.Exception.Message)" }
            Start-Sleep -Seconds ([math]::Pow(2, $attempt)); continue
        }
        $code = [int]$r.StatusCode
        $content = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
        if (($code -ge 200 -and $code -lt 300) -or $code -in $AllowStatus) { return @{ Status = $code; Headers = $r.Headers; Content = $content } }
        if (($code -eq 429 -or $code -ge 500) -and $attempt -lt $MaxRetries) { Start-Sleep -Seconds ([math]::Pow(2, $attempt)); continue }
        throw "Storage $Method $Uri -> HTTP $code $content"
    }
}

function Test-SitPlatform5xx {
    <# Pure (UPLINK-CAUSES-1238, lane l38f; framework §8.16 CauseClass platform-5xx). Did the PLATFORM answer 5xx? Decided
       from the error text ScheduleIT's own REST helpers throw once their retries are spent - never guessed:
       'Invoke-SitRest <METHOD> https://<host>/... -> HTTP 5nn' (Invoke-SitRest, Invoke-SitGraph) or
       'Storage <METHOD> https://<host>/... -> HTTP 5nn' (Invoke-SitStorage), where <host> is Azure's own:
       management.azure.com (ARM, a job execution Azure refused to start included), graph.microsoft.com, <vault>.vault.azure.net,
       <account>.(blob|queue|table|file).core.windows.net. -> the HTTP status (500-599), or $null for anything else (a 4xx,
       a network error without an answer, ScheduleIT's own exception, another host). #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if (-not $Text) { return $null }
    if ($Text.Length -gt 4096) { $Text = $Text.Substring(0, 4096) }
    $m = [regex]::Match($Text, '(?:Invoke-SitRest|Storage) (?:GET|HEAD|POST|PUT|PATCH|MERGE|DELETE) https://(?<h>[A-Za-z0-9.-]{1,253})(?:[/?:#]\S*)? -> HTTP (?<c>5[0-9]{2})\b')
    if (-not $m.Success) { return $null }
    $h = $m.Groups['h'].Value.ToLowerInvariant()
    if ($h -notin 'management.azure.com', 'graph.microsoft.com' -and $h -notmatch '^[a-z0-9-]{1,63}\.(vault\.azure\.net|(blob|queue|table|file)\.core\.windows\.net)$') { return $null }
    [int]$m.Groups['c'].Value
}
function Select-SitRunErrorLine {
    <# Pure (UPLINK-CAUSES-1238). Is this output line of a run an ERROR line the run record keeps as its deciding error
       (ErrorDetail: the last one wins)? A line on the error stream ([stderr]) or a log line at level ERROR. -> the line
       (trimmed, at most 1000 characters - the uplink cuts it to 500 after the redaction) or $null. #>
    param([AllowNull()][AllowEmptyString()][string]$Line)
    if (-not "$Line".Trim()) { return $null }
    if ($Line -notmatch '^\[stderr\]|\[ERROR\]') { return $null }
    $t = ($Line -replace '^\[stderr\]\s*', '').Trim()
    if (-not $t) { return $null }
    $t.Substring(0, [math]::Min(1000, $t.Length))
}

function ConvertTo-SitODataKey([string]$Value){ $Value.Replace("'", "''") }

# ---- Azure SQL store (owner 2026-11-19: "should we not consider a db to make it more secure and reliable" / "sql now") --
# ONE switch: $env:SIT_SQL = '<server>.database.windows.net/<database>' (Entra-only, the caller's managed identity) moves
# the tables AND the 'config' container (the job list, every version kept) to SQL; the same functions below keep their
# contract, so no caller changes. Logs (append blobs) and releases stay in Storage. Tests only: SIT_SQL_CONNECTION (a
# full connection string to the test runner's throwaway SQL Server). No module: System.Data.SqlClient ships with pwsh 7.
$script:SitSqlTables = @('runs', 'commands', 'audit', 'agents', 'alerts', 'roles', 'hosts')
# On a server the switch is a FILE, read once at import: Task Scheduler hands its tasks the environment it started with,
# so a new machine variable would reach them only after a reboot. ProgramData\ScheduleIT\store.json = { "sql": "<srv>/<db>" }
# (no secret in it - readable by everyone, writable by admins). Containers / the web use the SIT_SQL variable.
if (-not $env:SIT_SQL -and $env:ProgramData) {
    $sf = Join-Path $env:ProgramData 'ScheduleIT\store.json'
    if (Test-Path -LiteralPath $sf) { try { $s = (Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json).sql; if ($s) { $env:SIT_SQL = $s } } catch { } }
}
function Test-SitSqlStore { [bool]($env:SIT_SQL -or $env:SIT_SQL_CONNECTION) }
function Get-SitSqlConnection([hashtable]$Auth = @{ Kind = 'Auto' }) {
    if ($env:SIT_SQL_CONNECTION) { $c = [System.Data.SqlClient.SqlConnection]::new($env:SIT_SQL_CONNECTION) }
    else {
        $srv, $db = $env:SIT_SQL -split '/', 2
        $c = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$srv,1433;Database=$db;Encrypt=True;TrustServerCertificate=False;Connection Timeout=30")
        $c.AccessToken = Get-SitAccessToken -Resource 'https://database.windows.net' -Auth $Auth
    }
    $c.Open(); $c
}
function Invoke-SitSql {
    # Parameterised SQL; returns rows as ordered hashtables (DBNull -> $null), or the row count with -NonQuery.
    # Retries Azure SQL's transient errors (failover, throttling, the serverless resume, timeouts).
    param([Parameter(Mandatory)][string]$Query, [hashtable]$Parameters = @{}, [hashtable]$Auth = @{ Kind = 'Auto' }, [switch]$NonQuery, [int]$Retries = 5)
    # a dry run changes nothing: a statement that writes (-NonQuery) is refused, never run (review 1.2.16 L)
    if ($NonQuery -and (Test-SitDryRun)) { throw 'dry run: Invoke-SitSql -NonQuery would change data and is refused - guard it with if (-not (Test-SitDryRun)) { ... }' }
    # Proxy: every statement goes through the proxy's own SQL call (a customer install: the Support app's audited SQL),
    # never over a connection opened with a raw token here; same contract (rows as ordered hashtables, or the count)
    if ($Auth.Kind -eq 'Proxy') {
        if (-not $Auth['Sql']) { throw 'Invoke-SitSql: this sign-in sends SQL only through its own SQL call, and it has none' }
        if (-not $env:SIT_SQL) { throw 'Invoke-SitSql: no SIT_SQL (<server>/<database>) for the proxy' }
        $srv, $db = $env:SIT_SQL -split '/', 2
        return (& $Auth.Sql $srv $db $Query $Parameters ([bool]$NonQuery))
    }
    $transient =@(-2, 53, 233, 4060, 4221, 10053, 10054, 10060, 10928, 10929, 40143, 40197, 40501, 40613, 42108, 42109, 49918, 49919, 49920)
    for ($attempt = 1; ; $attempt++) {
        $c = $null
        try {
            $c = Get-SitSqlConnection $Auth
            $cmd = $c.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 120
            foreach ($k in $Parameters.Keys) {
                $v = $Parameters[$k]
                $p = $cmd.Parameters.Add("@$k", $(if ($v -is [long] -or $v -is [int]) { [Data.SqlDbType]::BigInt } elseif ($v -is [datetime]) { [Data.SqlDbType]::DateTime2 } elseif ($v -is [byte[]]) { [Data.SqlDbType]::VarBinary } else { [Data.SqlDbType]::NVarChar }))
                if ($p.SqlDbType -in [Data.SqlDbType]::NVarChar, [Data.SqlDbType]::VarBinary) { $p.Size = -1 }
                if ($v -is [byte[]]) { $p.Value = $v }   # never through an if-expression: its output would unroll the array into object[]
                else { $p.Value = if ($null -eq $v) { [DBNull]::Value } elseif ($v -is [datetime]) { $v.ToUniversalTime() } else { $v } }
            }
            if ($NonQuery) { return $cmd.ExecuteNonQuery() }
            $rd = $cmd.ExecuteReader(); $rows = [System.Collections.Generic.List[object]]::new()
            while ($rd.Read()) { $o = [ordered]@{}; for ($i = 0; $i -lt $rd.FieldCount; $i++) { $o[$rd.GetName($i)] = if ($rd.IsDBNull($i)) { $null } else { $rd.GetValue($i) } }; $rows.Add($o) }
            $rd.Dispose()
            return $rows.ToArray()
        } catch {
            $num = 0; $ex = $_.Exception; while ($ex -and -not ($ex -is [System.Data.SqlClient.SqlException])) { $ex = $ex.InnerException }
            if ($ex) { $num = $ex.Number }
            if ($attempt -ge $Retries -or ($ex -and $num -notin $transient)) { throw }
            Start-Sleep -Seconds ([math]::Min(30, [math]::Pow(2, $attempt)))
        } finally { if ($c) { $c.Dispose() } }
    }
}
function Assert-SitSqlTable([string]$Table) { if ($Table -notin $script:SitSqlTables) { throw "unknown ScheduleIT table '$Table'" }; $Table }
function ConvertTo-SitSqlWhere {
    # The OData filter subset ScheduleIT uses -> a parameterised T-SQL predicate:
    #   <prop> eq|ne|gt|ge|lt|le <'string' | datetime'iso' | number | true | false>, and / or / not, ( )
    # PartitionKey / RowKey / Timestamp are columns; any other property is JSON_VALUE(Doc, '$."<prop>"').
    param([string]$Filter)
    $params = @{}; if (-not $Filter) { return @{ Sql = '1=1'; Params = $params } }
    $rx = [regex]"\s*(?:(?<lp>\()|(?<rp>\))|(?<dt>datetime'(?<dtv>[^']*)')|(?<str>'(?<strv>(?:[^']|'')*)')|(?<num>-?\d+(?:\.\d+)?)(?![\w'])|(?<word>[A-Za-z_][A-Za-z0-9_]*))"
    $tokens = [System.Collections.Generic.List[object]]::new(); $pos = 0
    while ($pos -lt $Filter.Length) {
        $m = $rx.Match($Filter, $pos)
        if (-not $m.Success -or $m.Index -ne $pos) { if ($Filter.Substring($pos).Trim() -eq '') { break }; throw "filter not understood at: $($Filter.Substring($pos))" }
        $pos += $m.Length
        $t = if ($m.Groups['lp'].Success) { @{ k = '(' } } elseif ($m.Groups['rp'].Success) { @{ k = ')' } }
             elseif ($m.Groups['dt'].Success) { @{ k = 'dt'; v = $m.Groups['dtv'].Value } } elseif ($m.Groups['str'].Success) { @{ k = 'str'; v = $m.Groups['strv'].Value.Replace("''", "'") } }
             elseif ($m.Groups['num'].Success) { @{ k = 'num'; v = $m.Groups['num'].Value } } else { @{ k = 'word'; v = $m.Groups['word'].Value } }
        $tokens.Add($t)
    }
    $ops = @{ eq = '='; ne = '<>'; gt = '>'; ge = '>='; lt = '<'; le = '<=' }
    $sb = [Text.StringBuilder]::new(); $n = 0
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $t = $tokens[$i]
        if ($t.k -in '(', ')') { [void]$sb.Append(" $($t.k) "); continue }
        if ($t.k -eq 'word' -and $t.v -in 'and', 'or', 'not') { [void]$sb.Append(" $($t.v.ToUpperInvariant()) "); continue }
        if ($t.k -ne 'word' -or $i + 2 -ge $tokens.Count -or $tokens[$i + 1].k -ne 'word' -or -not $ops.ContainsKey($tokens[$i + 1].v)) { throw "filter not understood near '$($t.v)'" }
        $prop = $t.v; $op = $ops[$tokens[$i + 1].v]; $lit = $tokens[$i + 2]; $i += 2
        if ($prop -notmatch '^[A-Za-z_][A-Za-z0-9_]{0,63}$') { throw "bad property '$prop'" }
        $col = if ($prop -in 'PartitionKey', 'RowKey') { "[$prop]" } elseif ($prop -eq 'Timestamp') { '[Timestamp]' } else { "JSON_VALUE(Doc, '$.""$prop""')" }
        $pn = "f$n"; $n++
        switch ($lit.k) {
            'dt'   { $params[$pn] = ([datetime]::Parse($lit.v, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal))
                     $lhs = if ($col -eq '[Timestamp]') { $col } else { "TRY_CONVERT(datetime2, $col, 127)" }; [void]$sb.Append("$lhs $op @$pn") }
            'str'  { $params[$pn] = $lit.v; [void]$sb.Append("$col $op @$pn") }
            'num'  { $params[$pn] = [string]$lit.v; [void]$sb.Append("TRY_CONVERT(float, $col) $op TRY_CONVERT(float, @$pn)") }
            'word' { if ($lit.v -notin 'true', 'false') { throw "bad literal '$($lit.v)'" }; $params[$pn] = $lit.v; [void]$sb.Append("$col $op @$pn") }
            default { throw "bad literal in filter" }
        }
    }
    @{ Sql = $sb.ToString().Trim(); Params = $params }
}
function ConvertTo-SitSqlDoc([hashtable]$Entity) {
    # the entity as JSON: dates as ISO-8601 UTC (read back as UTC DateTimes, like the table path), $null values left out
    $o = [ordered]@{}
    foreach ($k in $Entity.Keys) { $v = $Entity[$k]; if ($null -eq $v) { continue }; $o[$k] = if ($v -is [datetime]) { $v.ToUniversalTime().ToString('o') } else { $v } }
    $o | ConvertTo-Json -Depth 6 -Compress
}
function ConvertFrom-SitSqlRow($Row) {
    $e = $Row.Doc | ConvertFrom-Json -DateKind Utc
    $e | Add-Member -NotePropertyName Timestamp -NotePropertyValue ([datetime]::SpecifyKind($Row.Timestamp, 'Utc')) -Force
    $e
}

function Set-SitTableEntity {
    # Insert-or-replace (upsert). $Entity must hold PartitionKey and RowKey; other values: string/int/long/bool/double/datetime.
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Table, [Parameter(Mandatory)][hashtable]$Entity, [hashtable]$Auth = @{ Kind = 'Auto' })
    if (Test-SitSqlStore) {
        $t = Assert-SitSqlTable $Table
        # the audit trail is append-only (AUDIT-1.3): an INSERT, never the update path below
        if ($t -eq 'audit') { Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ pk = [string]$Entity.PartitionKey; rk = [string]$Entity.RowKey; doc = (ConvertTo-SitSqlDoc $Entity) } -Query 'INSERT sit.audit (PartitionKey, RowKey, Doc) VALUES (@pk, @rk, @doc)' | Out-Null; return }
        Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ pk = [string]$Entity.PartitionKey; rk = [string]$Entity.RowKey; doc = (ConvertTo-SitSqlDoc $Entity) } -Query @"
-- INSERT first: append-only tables (audit) hold INSERT but no UPDATE right; the UPDATE runs (and is checked) only when the row exists
BEGIN TRY INSERT sit.[$t] (PartitionKey, RowKey, Doc) VALUES (@pk, @rk, @doc); END TRY
BEGIN CATCH
    IF ERROR_NUMBER() NOT IN (2627, 2601) THROW;
    UPDATE sit.[$t] SET Doc = @doc, [Timestamp] = SYSUTCDATETIME() WHERE PartitionKey = @pk AND RowKey = @rk;
END CATCH
"@ | Out-Null
        return
    }
    $pk = [uri]::EscapeDataString((ConvertTo-SitODataKey $Entity.PartitionKey)); $rk = [uri]::EscapeDataString((ConvertTo-SitODataKey $Entity.RowKey))
    $body = @{}
    foreach ($k in $Entity.Keys) {
        $v = $Entity[$k]
        if ($v -is [datetime]) { $body[$k] = $v.ToUniversalTime().ToString('o'); $body["$k@odata.type"] = 'Edm.DateTime' }
        elseif ($v -is [long]) { $body[$k] = "$v"; $body["$k@odata.type"] = 'Edm.Int64' }
        elseif ($null -ne $v) { $body[$k] = $v }
    }
    $json = $body | ConvertTo-Json -Depth 4 -Compress
    Invoke-SitStorage -Uri "https://$Account.table.core.windows.net/$Table(PartitionKey='$pk',RowKey='$rk')" -Method PUT -Body ([Text.Encoding]::UTF8.GetBytes($json)) `
        -ContentType 'application/json' -Headers @{ Accept = 'application/json;odata=nometadata' } -Auth $Auth | Out-Null
}

function Get-SitTableEntity {
    # Query. -Filter is an OData filter (e.g. "PartitionKey eq '20261119'"). Follows continuation tokens.
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Table, [string]$Filter, [int]$Top = 0, [hashtable]$Auth = @{ Kind = 'Auto' })
    if (Test-SitSqlStore) {
        $t = Assert-SitSqlTable $Table; $w = ConvertTo-SitSqlWhere $Filter
        $topSql = if ($Top -gt 0) { "TOP ($Top) " } else { '' }
        $rows = Invoke-SitSql -Auth $Auth -Parameters $w.Params -Query "SELECT $topSql PartitionKey, RowKey, [Timestamp], Doc FROM sit.[$t] WHERE $($w.Sql) ORDER BY PartitionKey, RowKey"
        return @($rows | ForEach-Object { ConvertFrom-SitSqlRow $_ })
    }
    $all = New-Object System.Collections.Generic.List[object]
    $np = $null; $nr = $null
    do {
        $q = @()
        if ($Filter) { $q += '$filter=' + [uri]::EscapeDataString($Filter) }
        if ($Top -gt 0) { $q += "`$top=$Top" }
        if ($np) { $q += "NextPartitionKey=$([uri]::EscapeDataString($np))" }
        if ($nr) { $q += "NextRowKey=$([uri]::EscapeDataString($nr))" }
        $uri = "https://$Account.table.core.windows.net/$Table()" + $(if ($q) { '?' + ($q -join '&') } else { '' })
        $r = Invoke-SitStorage -Uri $uri -Headers @{ Accept = 'application/json;odata=nometadata' } -Auth $Auth
        # -DateKind Utc: every date-like value comes back as a UTC DateTime (pwsh's default turns them into LOCAL times,
        # which silently breaks 'now - heartbeat' arithmetic). Compare identifiers that look like dates as ETags, not strings.
        $data = $r.Content | ConvertFrom-Json -DateKind Utc
        foreach ($e in $data.value) { $all.Add($e) }
        $np = $null; $nr = $null
        if ($r.Headers['x-ms-continuation-NextPartitionKey']) { $np = @($r.Headers['x-ms-continuation-NextPartitionKey'])[0]; $nr = @($r.Headers['x-ms-continuation-NextRowKey'])[0] }
        if ($Top -gt 0 -and $all.Count -ge $Top) { break }
    } while ($np)
    # unrolled on purpose: callers write @(Get-SitTableEntity ...) and must get a flat list of entities
    return $all.ToArray()
}

function Request-SitCommandClaim {
    # Claims ONE queued command for this caller: Status Queued -> Handling in a single conditional write. $true = claimed
    # (act on it); $false = another worker claimed or handled it first (skip it). Overlapping workers (the event-triggered
    # caj-sit-commands and the */15 updater) can therefore never act on the same command twice. Owner/Invardia 2026-11-24.
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$PartitionKey, [Parameter(Mandatory)][string]$RowKey,
          [string]$By = '', [hashtable]$Auth = @{ Kind = 'Auto' })
    if (Test-SitSqlStore) {
        $n = Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ pk = $PartitionKey; rk = $RowKey; by = $By; at = [datetime]::UtcNow.ToString('o') } -Query @"
UPDATE sit.commands SET Doc = JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(Doc, '$.Status', 'Handling'), '$.ClaimedBy', @by), '$.ClaimedUtc', @at), [Timestamp] = SYSUTCDATETIME()
WHERE PartitionKey = @pk AND RowKey = @rk AND JSON_VALUE(Doc, '$.Status') = 'Queued'
"@
        return ([int]$n -eq 1)
    }
    # Storage (the rollback store): read the entity WITH its ETag and type annotations, replace it only If-Match
    $pk = [uri]::EscapeDataString((ConvertTo-SitODataKey $PartitionKey)); $rk = [uri]::EscapeDataString((ConvertTo-SitODataKey $RowKey))
    $uri = "https://$Account.table.core.windows.net/commands(PartitionKey='$pk',RowKey='$rk')"
    $r = Invoke-SitStorage -Uri $uri -Headers @{ Accept = 'application/json;odata=minimalmetadata' } -AllowStatus 404 -Auth $Auth
    if ($r.Status -eq 404) { return $false }
    $e = $r.Content | ConvertFrom-Json -AsHashtable
    if ($e.Status -ne 'Queued') { return $false }
    $etag = $e['odata.etag']; foreach ($k in @($e.Keys)) { if ($k -like 'odata.*') { $e.Remove($k) } }
    $e.Status = 'Handling'; $e.ClaimedBy = $By; $e.ClaimedUtc = [datetime]::UtcNow.ToString('o'); $e['ClaimedUtc@odata.type'] = 'Edm.DateTime'
    $w = Invoke-SitStorage -Uri $uri -Method PUT -Body ([Text.Encoding]::UTF8.GetBytes(($e | ConvertTo-Json -Depth 4 -Compress))) -ContentType 'application/json' `
        -Headers @{ 'If-Match' = $etag; Accept = 'application/json;odata=nometadata' } -AllowStatus 412 -Auth $Auth
    return ($w.Status -ne 412)
}

function Remove-SitTableEntity {
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Table, [Parameter(Mandatory)][string]$PartitionKey, [Parameter(Mandatory)][string]$RowKey, [hashtable]$Auth = @{ Kind = 'Auto' })
    # the audit trail is append-only (framework AUDIT-1.3): no delete path in the product; rows leave only through the
    # retention purge in the database (sit.usp_AuditPurge)
    if ($Table -eq 'audit') { throw 'the audit trail is append-only: a row is never removed (only sit.usp_AuditPurge ages rows out after 13 months)' }
    if (Test-SitSqlStore) { $t = Assert-SitSqlTable $Table; Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ pk = $PartitionKey; rk = $RowKey } -Query "DELETE sit.[$t] WHERE PartitionKey = @pk AND RowKey = @rk" | Out-Null; return }
    $pk = [uri]::EscapeDataString((ConvertTo-SitODataKey $PartitionKey)); $rk = [uri]::EscapeDataString((ConvertTo-SitODataKey $RowKey))
    Invoke-SitStorage -Uri "https://$Account.table.core.windows.net/$Table(PartitionKey='$pk',RowKey='$rk')" -Method DELETE -Headers @{ 'If-Match' = '*'; Accept = 'application/json;odata=nometadata'; DataServiceVersion = '3.0;NetFx' } -AllowStatus 404 -Auth $Auth | Out-Null
}

# ---- the audit trail (framework AUDIT-1, 1.2.21) ------------------------------------------------------------------------
# ONE writer for every PowerShell component (agent, CLI, cloud jobs, deploy / setup tools); the portal has its twin in
# web/src/AuditLog.cs and the database checks every new row against the SAME closed lists (deploy/sql/001-schema.sql,
# sit.TR_audit_insert). The three copies are compared by tests/ScheduleIT.Audit.Tests.ps1 - change all three together.
$script:SitAuditActions = @(
    'audit.export', 'audit.retention',
    'command.queue',
    'host.add', 'host.pause', 'host.resume', 'host.remove', 'host.forceremove', 'host.ondemand', 'host.alwayson', 'host.enroll', 'host.grant', 'host.revoke',
    'job.trigger', 'job.edit', 'job.cloudtrigger', 'job.seed', 'job.rehash', 'job.runlimit',
    'runas.add', 'runas.verify', 'runas.remove',
    'package.save', 'package.approve', 'package.reject', 'package.revoke', 'package.withdraw', 'package.testrun', 'package.value.set', 'package.value.clear',
    'package.inbox.save', 'package.inbox.refuse',
    'role.assign', 'role.remove',
    'setting.update', 'setting.seed', 'webapp.apply', 'sqlaudit.apply',
    'release.apply', 'release.hold', 'release.force.start', 'release.force.end',
    'imagepatch.request', 'imagepatch.released', 'imagepatch.rolledback', 'imagepatch.failed', 'imagepatch.gaveup', 'imagepatch.skip', 'imagepatch.notinstalled', 'image.prune', 'imageprune.switch',
    'licence.request', 'licence.reject', 'licence.install', 'installkey.claim',
    'support.open', 'support.close', 'support.close.unrecorded', 'support.close.sessions', 'support.refused', 'support.request.open', 'support.request.close', 'support.setting',
    'run.interrupted',
    'legacy.event'
)
# where the actor came from: the framework's web / api / job / engine / setup, plus cli (ScheduleIT's admin command line,
# which PIM does not have). engine = the server agent applying a change a person asked for.
$script:SitAuditSources = @('web', 'api', 'job', 'engine', 'setup', 'cli')
$script:SitAuditOutcomes = @('ok', 'error', 'refused', 'held')
function Get-SitAuditActions { <# .SYNOPSIS The closed audit lists (Actions, Sources, Outcomes) - one copy for PowerShell. #> [ordered]@{ Actions = @($script:SitAuditActions); Sources = @($script:SitAuditSources); Outcomes = @($script:SitAuditOutcomes) } }
function Hide-SitAuditSecret {
    <# .SYNOPSIS Removes what must never reach the audit: bearer tokens, JWTs, SAS signatures, and the value of any field named like a secret. #>
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) {
        $s = $Value -replace '(?i)bearer\s+[A-Za-z0-9._~+/=-]+', 'Bearer (removed)' -replace 'eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*', '(token removed)' -replace '(?i)\b(sig|code|client_secret|password)=[^&\s"]+', '$1=(removed)'
        return $s
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $o = [ordered]@{}
        foreach ($k in @($Value.Keys)) { $o["$k"] = if ("$k" -match '(?i)(secret|token|password|passwd|credential|codehash|^code$|apikey|privatekey|installkey)') { '(removed)' } else { Hide-SitAuditSecret $Value[$k] } }
        return $o
    }
    if ($Value -is [System.Collections.IEnumerable]) { return , @($Value | ForEach-Object { Hide-SitAuditSecret $_ }) }
    if ($Value -is [System.Management.Automation.PSCustomObject]) { $h = [ordered]@{}; foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = $p.Value }; return (Hide-SitAuditSecret $h) }
    $Value
}
function New-SitAuditEntity {
    <#
    .SYNOPSIS
    Builds one audit row in the AUDIT-1 shape (pure; Write-SitAudit stores it). Throws on a value outside the closed lists.
    .DESCRIPTION
    The row: Action (closed list), Actor, ActorSource, Target, Details (the readable sentence), Reason, Outcome (+ Error),
    BeforeJson / AfterJson (JSON text, secrets removed), CorrelationId, RunId, WhatIf, AtUtc (the writer's clock; the time
    that counts, TsUtc, is set by the database). PartitionKey yyyyMM, RowKey newest-first + a random suffix.
    #>
    param([Parameter(Mandatory)][string]$Action, [Parameter(Mandatory)][AllowEmptyString()][string]$Actor, [Parameter(Mandatory)][string]$ActorSource,
          [Parameter(Mandatory)][AllowEmptyString()][string]$Target, [string]$Details = '', [string]$Reason = '', [string]$Outcome = 'ok', [string]$ErrorText = '',
          $Before = $null, $After = $null, [string]$CorrelationId = '', [string]$RunId = '', [switch]$IsWhatIf, [datetime]$NowUtc = [datetime]::UtcNow)
    if ($Action -cnotin $script:SitAuditActions) { throw "audit: '$Action' is not in ScheduleIT's closed audit action list" }
    if ($ActorSource -cnotin $script:SitAuditSources) { throw "audit: actor source '$ActorSource' is not one of $($script:SitAuditSources -join ', ')" }
    if ($Outcome -cnotin $script:SitAuditOutcomes) { throw "audit: outcome '$Outcome' is not one of $($script:SitAuditOutcomes -join ', ')" }
    if (-not $Actor.Trim()) { throw 'audit: every row names its actor' }
    if (-not $Target.Trim()) { throw 'audit: every row names its target' }
    $json = { param($v) if ($null -eq $v) { return $null }; if ($v -is [string]) { try { $null = $v | ConvertFrom-Json -ErrorAction Stop; $v = $v | ConvertFrom-Json -AsHashtable } catch { $v = @{ value = $v } } }; (Hide-SitAuditSecret $v) | ConvertTo-Json -Depth 8 -Compress }
    $cut = { param([string]$s, [int]$n) if ($s.Length -gt $n) { $s.Substring(0, $n) } else { $s } }
    $e = [ordered]@{
        PartitionKey = $NowUtc.ToString('yyyyMM'); RowKey = ([long]::MaxValue - $NowUtc.Ticks).ToString('d19') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        Action = $Action; Actor = (& $cut $Actor.Trim() 200); ActorSource = $ActorSource; Target = (& $cut (Hide-SitAuditSecret $Target.Trim()) 400)
        Outcome = $Outcome; WhatIf = [bool]$IsWhatIf; AtUtc = $NowUtc
    }
    if ($Details) { $e.Details = & $cut (Hide-SitAuditSecret $Details) 2000 }
    if ($Reason) { $e.Reason = & $cut (Hide-SitAuditSecret $Reason) 400 }
    if ($ErrorText) { $e.Error = & $cut (Hide-SitAuditSecret $ErrorText) 2000 }
    $b = & $json $Before; if ($b) { $e.BeforeJson = $b }
    $a = & $json $After; if ($a) { $e.AfterJson = $a }
    if ($CorrelationId) { $e.CorrelationId = & $cut $CorrelationId 100 }
    if ($RunId) { $e.RunId = & $cut $RunId 100 }
    $h = @{}; foreach ($k in $e.Keys) { $h[$k] = $e[$k] }
    $h
}
function Write-SitAudit {
    <#
    .SYNOPSIS
    Writes ONE audit row (framework AUDIT-1) - the only way PowerShell code writes the audit trail.
    .DESCRIPTION
    A failed write never fails the action it records (the change already happened): it returns $false and logs an
    "ACTION REQ:" line, which makes the run a finding that is mailed (the health signal), never a silent loss. -Throw is
    for the one caller that must not go on without the row (the package inbox keeps the item for the next run).
    .PARAMETER Action
    The action, from the closed list (Get-SitAuditActions).
    .PARAMETER Actor
    Who: a person's UPN, a job's name, an identity's object id - the person who asked when a job carries out their change.
    .PARAMETER ActorSource
    web, api, job, engine (the server agent), setup or cli.
    .PARAMETER Target
    What it was done to: <entity>|<key> or a short sentence.
    .PARAMETER Details
    The readable sentence shown in the Audit view.
    .PARAMETER Reason
    The reason the person typed, when the action asks for one.
    .PARAMETER Outcome
    ok (default), error, refused or held.
    .PARAMETER ErrorText
    The error or the refusal, secrets removed.
    .PARAMETER Before
    The state before (a hashtable or JSON text); secrets are removed.
    .PARAMETER After
    The state after, or the request.
    .PARAMETER CorrelationId
    Ties the request and every change made for it together (the command id of a portal change).
    .PARAMETER RunId
    The run that made the change, when a job did.
    .PARAMETER IsWhatIf
    A plan / dry run, never read as a change.
    .PARAMETER Account
    The storage account (the table store; ignored by the SQL store).
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .PARAMETER Throw
    Throw instead of returning $false when the row could not be written.
    .EXAMPLE
    Write-SitAudit -Action job.edit -Actor 'ann@contoso.com' -ActorSource engine -Target 'job|backup-db' -Details 'set-schedule' -Account $acct
    #>
    param([Parameter(Mandatory)][string]$Action, [Parameter(Mandatory)][AllowEmptyString()][string]$Actor, [Parameter(Mandatory)][string]$ActorSource,
          [Parameter(Mandatory)][AllowEmptyString()][string]$Target, [string]$Details = '', [string]$Reason = '', [string]$Outcome = 'ok', [string]$ErrorText = '',
          $Before = $null, $After = $null, [string]$CorrelationId = '', [string]$RunId = '', [switch]$IsWhatIf,
          [string]$Account = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [switch]$Throw)
    # a dry run changes nothing and is not recorded as a change (AUDIT-1.2 point 6: WhatIf = 1, or not at all)
    if (Test-SitDryRun) { Write-SitLog "dry run: the audit row for $Action ($Target) is not written - a plan is not a change"; return $true }
    try {
        $e = New-SitAuditEntity -Action $Action -Actor $Actor -ActorSource $ActorSource -Target $Target -Details $Details -Reason $Reason -Outcome $Outcome -ErrorText $ErrorText `
            -Before $Before -After $After -CorrelationId $CorrelationId -RunId $RunId -IsWhatIf:$IsWhatIf
        Set-SitTableEntity -Account $Account -Table audit -Entity $e -Auth $Auth
        return $true
    } catch {
        $m = ($_.Exception.Message -split "`n")[0]
        Write-SitLog "ACTION REQ: the audit row for $Action ($Target) was not written: $m" WARN
        if ($Throw) { throw }
        return $false
    }
}
function Invoke-SitAuditRetention {
    <#
    .SYNOPSIS
    The audit trail's 13-month retention (AUDIT-1.3): caj-sit-updater calls it on every run; the database does the rest.
    .DESCRIPTION
    Runs sit.usp_AuditPurge, the ONLY path a row leaves sit.audit by: whole calendar months older than 13 full months, at
    most 50,000 rows a call, and the purge writes its own audit.retention row in the same transaction. No identity holds
    DELETE on sit.audit (the procedure reaches it through ownership), and the append-only trigger refuses any other delete
    and every update. The table store (no SQL) keeps every row. Returns a short line for the run log.
    .PARAMETER By
    The actor recorded on the retention row (the job that runs it).
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    #>
    param([string]$By = 'caj-sit-updater', [hashtable]$Auth = @{ Kind = 'Auto' })
    if (-not (Test-SitSqlStore)) { return 'audit retention: the table store keeps every row (the purge runs on the SQL store only)' }
    if (Test-SitDryRun) { return 'audit retention: dry run - nothing purged' }
    $r = @(Invoke-SitSql -Auth $Auth -Parameters @{ by = $By } -Query 'EXEC sit.usp_AuditPurge @by = @by')[0]
    $cut = if ($r.cutoffUtc -is [datetime]) { $r.cutoffUtc.ToString('yyyy-MM-dd') } else { "$($r.cutoffUtc)" }
    if (-not [long]$r.deleted) { return "audit retention: nothing older than $cut (13 full months kept)" }
    "audit retention: $([long]$r.deleted) row(s) from before $cut removed and audited$(if ([long]$r.remaining) { "; $([long]$r.remaining) left for the next run" })"
}

function Get-SitBlob {
    <#
    .SYNOPSIS
    Reads a blob as text: @{ Content; ETag; VersionId }, or $null when it does not exist.
    .PARAMETER Account
    The storage account's name.
    .PARAMETER Container
    The container.
    .PARAMETER Name
    The blob's name (path inside the container).
    .PARAMETER Headers
    Extra request headers, e.g. If-None-Match = <etag> (an unchanged blob then returns $null).
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    $b = Get-SitBlob -Account $account -Container reports -Name 'daily/latest.json'
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name, [hashtable]$Headers = @{}, [hashtable]$Auth = @{ Kind = 'Auto' })
    # 304 (If-None-Match matched = not modified) and 404 both return $null
    if ($Container -eq 'config' -and (Test-SitSqlStore)) {
        $row = @(Invoke-SitSql -Auth $Auth -Parameters @{ n = $Name } -Query 'SELECT Content, Version FROM sit.config WHERE Name = @n')
        if (-not $row) { return $null }
        $etag = '"v' + $row[0].Version + '"'
        if ($Headers['If-None-Match'] -and $Headers['If-None-Match'] -eq $etag) { return $null }
        return @{ Content = $row[0].Content; ETag = $etag; VersionId = "$($row[0].Version)" }
    }
    $r = Invoke-SitStorage -Uri "https://$Account.blob.core.windows.net/$Container/$Name" -Headers $Headers -AllowStatus 304, 404, 416 -Auth $Auth
    if ($r.Status -in 304, 404) { return $null }
    if ($r.Status -eq 416) { return @{ Content = ''; ETag = $null; VersionId = $null } }
    return @{ Content = $r.Content; ETag = (@($r.Headers['ETag'])[0]); VersionId = (@($r.Headers['x-ms-version-id'])[0]) }
}

function New-SitEmptyJobList {
    <#
    .SYNOPSIS
    The empty job list (CLOUD-ONLY-1): what an install with no job yet runs on - a valid list (Test-SitJobList) with no job.
    .DESCRIPTION
    The ONE shape: the installer's seed (support/Install-ScheduleIT.ps1 uses it when the release has it; its copy for an
    older release is kept equal by a test) and Read-SitJobListBlob's answer for a list that does not exist yet.
    rules is a hashtable (the watcher reads rules.ContainsKey).
    .PARAMETER Version
    The list's version stamp (yyyyMMddHHmmss when it is written); empty for a list that was only read as missing.
    .EXAMPLE
    $list = New-SitEmptyJobList
    #>
    param([string]$Version = '')
    @{ schemaVersion = 1; version = $Version; rules = @{}; jobs = @() }
}

function Read-SitJobListBlob {
    <#
    .SYNOPSIS
    Reads the job list (config/jobs.json, Storage or the install's SQL store): the EMPTY list when it does not exist yet.
    .DESCRIPTION
    CLOUD-ONLY-1: a new install has no job list until a list is saved or a server enrols, and every cloud job must run
    then. ONLY a list that does not exist (Get-SitBlob $null: a 404, or no sit.config row) is the empty list
    (New-SitEmptyJobList). A list that exists but cannot be read - a read error, empty content, text that is not a JSON
    object - throws as before: it never becomes "no jobs", which would quietly stop the planning of every job.
    .PARAMETER Account
    The storage account's name.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .PARAMETER AsHashtable
    The list as nested hashtables (ConvertFrom-Json -AsHashtable), as the job-list functions take it; else objects.
    .PARAMETER Missing
    A [ref] that is set to $true when the list does not exist (the empty list was returned for it), else $false: the caller
    that must tell "no list yet" from "a saved empty list" (the shared runner leaves its message, the watcher warns).
    .EXAMPLE
    $list = Read-SitJobListBlob -Account $acct -Auth $auth -AsHashtable
    #>
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [switch]$AsHashtable, [ref]$Missing)
    $b = Get-SitBlob -Account $Account -Container config -Name jobs.json -Auth $Auth
    $script:SitJobListWasMissing = ($null -eq $b)   # Test-SitJobListMissing: the last read found no list
    if ($Missing) { $Missing.Value = ($null -eq $b) }
    if ($null -eq $b) {
        $e = New-SitEmptyJobList
        if ($AsHashtable) { return $e }
        return [pscustomobject]@{ schemaVersion = $e.schemaVersion; version = $e.version; rules = [pscustomobject]@{}; jobs = @() }
    }
    if ([string]::IsNullOrWhiteSpace("$($b.Content)")) { throw 'config/jobs.json exists but is empty - it cannot be read (never taken as an empty list)' }
    $l = if ($AsHashtable) { $b.Content | ConvertFrom-Json -AsHashtable } else { $b.Content | ConvertFrom-Json }
    if (-not ($l -is [System.Collections.IDictionary] -or $l -is [System.Management.Automation.PSCustomObject])) { throw 'config/jobs.json is not a JSON object - it cannot be read (never taken as an empty list)' }
    # 1.2.28 review S5: an object without its jobs and schemaVersion (e.g. {}) is not a job list - never "no jobs"
    $has = { param($n) if ($l -is [System.Collections.IDictionary]) { $l.Contains($n) } else { [bool]$l.PSObject.Properties[$n] } }
    foreach ($n in 'jobs', 'schemaVersion') { if (-not (& $has $n)) { throw "config/jobs.json has no $n - it cannot be read (never taken as an empty list)" } }
    $l
}

$script:SitJobListWasMissing = $false
function Test-SitJobListMissing {
    <#
    .SYNOPSIS
    Did the last Read-SitJobListBlob of this process find NO list (the empty list it returned stands for a missing one)?
    .DESCRIPTION
    1.2.28 review S1 / L3: the shared runner leaves its message when there is no list, the watcher warns when an install
    with runs or servers has none. A saved empty list is not missing.
    .EXAMPLE
    if (Test-SitJobListMissing) { ... }
    #>
    [bool]$script:SitJobListWasMissing
}
function Save-SitBlobFile {
    <#
    .SYNOPSIS
    Downloads a blob as bytes to a file (zips, binaries). Returns $false when it does not exist.
    .PARAMETER Account
    The storage account's name.
    .PARAMETER Container
    The container.
    .PARAMETER Name
    The blob's name (path inside the container).
    .PARAMETER OutFile
    The local file to write.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    if (Save-SitBlobFile -Account $account -Container exports -Name 'data.zip' -OutFile (Join-Path $env:TEMP 'data.zip')) { ... }
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][string]$OutFile, [hashtable]$Auth = @{ Kind = 'Auto' })
    if ($Auth.Kind -eq 'Proxy' -and $Auth['Download']) {
        # a Proxy sign-in (the Invardia Support app; INTERNAL-VIA-SUPPORT 1.2.36): through its own recorded download, never a
        # raw token. A Proxy without a Download goes on below, where Get-SitAccessToken refuses the raw token (RAW-TOKEN-1).
        $pr = & $Auth.Download "https://$Account.blob.core.windows.net/$Container/$Name" @{ 'x-ms-version' = '2021-12-02' } $script:Resources.Storage
        if ([int]$pr.StatusCode -eq 404) { Remove-Item -LiteralPath $OutFile -ErrorAction SilentlyContinue; return $false }
        if ([int]$pr.StatusCode -ge 300 -or [int]$pr.StatusCode -lt 200) { throw "download $Container/$Name -> HTTP $([int]$pr.StatusCode)" }
        [IO.File]::WriteAllBytes($OutFile, [byte[]]$pr.ContentBytes)
        return $true
    }
    $h = @{ Authorization = 'Bearer ' + (Get-SitAccessToken -Resource Storage -Auth $Auth); 'x-ms-version' = '2021-12-02' }
    $r = Invoke-WebRequest -Uri "https://$Account.blob.core.windows.net/$Container/$Name" -Headers $h -OutFile $OutFile -SkipHttpErrorCheck -PassThru
    if ([int]$r.StatusCode -eq 404) { Remove-Item -LiteralPath $OutFile -ErrorAction SilentlyContinue; return $false }
    if ([int]$r.StatusCode -ge 300) { throw "download $Container/$Name -> HTTP $([int]$r.StatusCode)" }
    return $true
}

function Send-SitBlobFile {
    <#
    .SYNOPSIS
    Uploads a local file as a block blob (bytes, up to 256 MB).
    .PARAMETER Account
    The storage account's name.
    .PARAMETER Container
    The container.
    .PARAMETER Name
    The blob's name (path inside the container).
    .PARAMETER InFile
    The local file to upload.
    .PARAMETER ContentType
    The blob's content type. Default: application/octet-stream.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    Send-SitBlobFile -Account $account -Container exports -Name 'report.csv' -InFile $csv -ContentType 'text/csv'
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][string]$InFile, [string]$ContentType = 'application/octet-stream', [hashtable]$Auth = @{ Kind = 'Auto' })
    Invoke-SitStorage -Uri "https://$Account.blob.core.windows.net/$Container/$Name" -Method PUT -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } `
        -Body ([IO.File]::ReadAllBytes($InFile)) -ContentType $ContentType -Auth $Auth | Out-Null
}

function Set-SitBlob {
    <#
    .SYNOPSIS
    Writes text to a block blob; returns @{ ETag; VersionId }.
    .DESCRIPTION
    -IfMatch <etag> for optimistic concurrency ('*' = must exist); -IfNoneMatch '*' = must not exist.
    .PARAMETER Account
    The storage account's name.
    .PARAMETER Container
    The container.
    .PARAMETER Name
    The blob's name (path inside the container).
    .PARAMETER Content
    The text to write (UTF-8).
    .PARAMETER ContentType
    The blob's content type. Default: application/json.
    .PARAMETER IfMatch
    Write only if the blob still has this ETag ('*' = it must exist).
    .PARAMETER IfNoneMatch
    '*' = write only if the blob does not exist yet.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    Set-SitBlob -Account $account -Container reports -Name 'daily/latest.json' -Content ($data | ConvertTo-Json -Depth 5)
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][string]$Content, [string]$ContentType = 'application/json', [string]$IfMatch, [string]$IfNoneMatch, [hashtable]$Auth = @{ Kind = 'Auto' })
    if ($Container -eq 'config' -and (Test-SitSqlStore)) {
        # every version is kept (sit.config_history), like blob versioning; If-Match = optimistic concurrency, same as Storage
        $want = if ($IfMatch -and $IfMatch -ne '*') { [long]($IfMatch.Trim('"').TrimStart('v')) } else { $null }
        $r = @(Invoke-SitSql -Auth $Auth -Parameters @{ n = $Name; c = $Content; want = $want; mustExist = $(if ($IfMatch) { 1 } else { 0 }); mustNot = $(if ($IfNoneMatch -eq '*') { 1 } else { 0 }) } -Query @"
SET XACT_ABORT ON; BEGIN TRAN;
DECLARE @cur bigint = (SELECT Version FROM sit.config WITH (UPDLOCK, SERIALIZABLE) WHERE Name = @n);
IF (@mustExist = 1 AND @cur IS NULL) OR (@mustNot = 1 AND @cur IS NOT NULL) OR (@want IS NOT NULL AND (@cur IS NULL OR @cur <> @want))
    BEGIN ROLLBACK; SELECT CAST(NULL AS bigint) AS Version, @cur AS Cur; RETURN; END
DECLARE @v bigint = ISNULL(@cur, 0) + 1;
IF @cur IS NULL INSERT sit.config (Name, Content, Version) VALUES (@n, @c, @v) ELSE UPDATE sit.config SET Content = @c, Version = @v, SavedUtc = SYSUTCDATETIME() WHERE Name = @n;
INSERT sit.config_history (Name, Version, Content) VALUES (@n, @v, @c);
COMMIT; SELECT @v AS Version, @cur AS Cur;
"@)
        if ($null -eq $r[0].Version) { throw "Storage PUT config/$Name -> HTTP 412 condition not met (the job list changed meanwhile: version $($r[0].Cur))" }
        return @{ ETag = '"v' + $r[0].Version + '"'; VersionId = "$($r[0].Version)" }
    }
    $h = @{ 'x-ms-blob-type' = 'BlockBlob' }
    if ($IfMatch) { $h['If-Match'] = $IfMatch }
    if ($IfNoneMatch) { $h['If-None-Match'] = $IfNoneMatch }
    $r = Invoke-SitStorage -Uri "https://$Account.blob.core.windows.net/$Container/$Name" -Method PUT -Headers $h -Body ([Text.Encoding]::UTF8.GetBytes($Content)) -ContentType $ContentType -Auth $Auth
    return @{ ETag = (@($r.Headers['ETag'])[0]); VersionId = (@($r.Headers['x-ms-version-id'])[0]) }
}

function Add-SitAppendBlob {
    <#
    .SYNOPSIS
    Appends text to an append blob (-Create makes it first); long text is sent in 4 MiB blocks.
    .PARAMETER Account
    The storage account's name.
    .PARAMETER Container
    The container.
    .PARAMETER Name
    The blob's name (path inside the container).
    .PARAMETER Text
    The text to append (UTF-8).
    .PARAMETER Create
    Create (or reset) the append blob before appending.
    .PARAMETER Auth
    The identity (New-SitAuth). Default: Auto.
    .EXAMPLE
    Add-SitAppendBlob -Account $account -Container logs -Name 'audit.log' -Text "$line`n"
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][AllowEmptyString()][string]$Text, [switch]$Create, [hashtable]$Auth = @{ Kind = 'Auto' })
    $base = "https://$Account.blob.core.windows.net/$Container/$Name"
    if ($Create) { Invoke-SitStorage -Uri $base -Method PUT -Headers @{ 'x-ms-blob-type' = 'AppendBlob'; 'x-ms-blob-content-type' = 'text/plain; charset=utf-8' } -Body ([byte[]]@()) -Auth $Auth | Out-Null }
    if (-not $Text) { return }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $max = 4MB
    for ($o = 0; $o -lt $bytes.Length; $o += $max) {
        $n = [math]::Min($max, $bytes.Length - $o)
        $chunk = New-Object byte[] $n; [Array]::Copy($bytes, $o, $chunk, 0, $n)
        Invoke-SitStorage -Uri "$base`?comp=appendblock" -Method PUT -Body $chunk -ContentType 'application/octet-stream' -Auth $Auth | Out-Null
    }
}

# ---- findings: a job that RAN but found something a person must fix (owner 2026-11-19: "from a scheduling perspective,
# job should be green" + "if i had the mail, i could fix"). A job writes a line containing "ACTION REQ: <text>" and exits
# 0; the runner counts the findings on the run record and the watcher mails them once a day per distinct set.
function Get-SitFinding {
    <#
    .SYNOPSIS
    The finding in a log line (the text after "ACTION REQ:"), or $null when the line has none.
    .PARAMETER Line
    One log line.
    .EXAMPLE
    Get-SitFinding 'ACTION REQ: renew the certificate on app X'
    #>
    param([string]$Line)
    if ($Line -match 'ACTION REQ:\s*(.+?)\s*$') { $Matches[1] } else { $null }
}
function Get-SitRunCodeVersion {
    <# Pure (1.2.25, RING0-PROOF-1 / PERF-REGRESS-1): the ScheduleIT version a CLOUD run executes, for its run record's
       SitVersion - as the server agent records its own VERSION. The released job code the runner loaded (-ReleaseVersion:
       the Invardia-signed cloud package, signature + SHA-256 checked) wins; else the image's own VERSION file
       (-ImageVersion: the package runner runs only its image's code). Never a guess: neither, or not a version = ''. #>
    param([AllowEmptyString()][AllowNull()][string]$ReleaseVersion = '', [AllowEmptyString()][AllowNull()][string]$ImageVersion = '')
    foreach ($v in "$ReleaseVersion".Trim(), "$ImageVersion".Trim()) { if ($v -match '^\d+(\.\d+){2,3}$') { return $v } }
    ''
}

function Get-SitFindingsHash([string[]]$Findings) {
    if (-not $Findings) { return '' }
    $b = [Text.Encoding]::UTF8.GetBytes((($Findings | Sort-Object -Unique) -join "`n"))
    ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($b))).Substring(0, 12).ToLowerInvariant()
}

# ---- package variables at run time (script packages part 4) ---------------------------------------------------------
# The runner writes the run's values to its own folder (SIT_VARIABLES_FILE, owner-only, removed after the run). A
# secretRef stays a reference there: it is resolved HERE, by the job's own identity, and never written anywhere.
$script:SitRunValues = $null; $script:SitRunValuesFile = $null   # strict mode: declared before the first read
function Get-SitRunValues {
    if (-not $env:SIT_VARIABLES_FILE -or -not (Test-Path -LiteralPath $env:SIT_VARIABLES_FILE)) { throw 'no package values for this run (SIT_VARIABLES_FILE) - Get-SitVariable works inside a package run' }
    if (-not $script:SitRunValues -or $script:SitRunValuesFile -ne $env:SIT_VARIABLES_FILE) {
        $script:SitRunValues = Get-Content -LiteralPath $env:SIT_VARIABLES_FILE -Raw | ConvertFrom-Json -AsHashtable
        $script:SitRunValuesFile = $env:SIT_VARIABLES_FILE
    }
    $script:SitRunValues
}
function Get-SitVariable {
    <#
    .SYNOPSIS
    The value of a variable the package declares (Area.Name, or a shared Customer.* name), typed.
    .DESCRIPTION
    int -> [long], bool -> [bool], list -> [string[]], connection -> an object (kind, target, profile), secretRef -> the
    secret's value, read now from Key Vault with this job's own identity. A variable the package does not declare, or
    one without a value, is an error ("needs input" is decided before the run starts).
    .PARAMETER Name
    The variable's name, e.g. Mail.SenderAddress.
    .PARAMETER Auth
    The identity that reads a secretRef from Key Vault (New-SitAuth). Default: Auto, the job's own.
    .EXAMPLE
    $to = Get-SitVariable -Name Mail.SupportMailbox
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)*$')][string]$Name, [hashtable]$Auth = @{ Kind = 'Auto' })
    $all = (Get-SitRunValues).values
    if (-not $all.Contains($Name)) { throw "variable '$Name' is not declared by this package" }
    $v = $all[$Name]
    if ($null -eq $v.value) { throw "variable '$Name' has no value" }
    switch ($v.type) {
        'int'        { [long]$v.value }
        'bool'       { [bool]$v.value }
        'list'       { , [string[]]@($v.value) }
        'connection' { [pscustomobject]$v.value }
        'secretRef'  { Get-SitKeyVaultSecret -VaultName ([string]$v.value.vault) -Name ([string]$v.value.name) -Auth $Auth }
        default      { [string]$v.value }
    }
}
function Get-SitEnum {
    <#
    .SYNOPSIS
    The values of a shared list (Enum.Name) that one of the package's variables uses.
    .PARAMETER Name
    The list's name, e.g. Enum.Environment.
    .EXAMPLE
    Get-SitEnum -Name Enum.Environment
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^Enum\.[A-Z][A-Za-z0-9]*$')][string]$Name)
    $e = (Get-SitRunValues).enums
    if (-not $e.Contains($Name)) { throw "list '$Name' is not used by this package's variables" }
    , [string[]]@($e[$Name])
}

# ---- Invardia's signed releases (SIT-PRO-CHANNEL; framework: "the products embed the public key(s) as a trusted LIST") ----
# The update-signing keys are PINNED here, in the code that is already installed (the runner image, the agent), never read
# from the release being checked. GET https://invardia.com/api/updates/keys only says which key signed; a key not in this
# list is refused. A new key reaches the installs in a release signed with a key they already trust.
$script:SitUpdateKeys = @{
    'https://kv-invardia-gml64wkoe7np.vault.azure.net/keys/invardia-updates' = @{
        n = 'tLDrlMq1et3H3vIomcjokhFXfkkyaYVT2F-BByLGk8Pa7lrN7xd-53AbJ3keqv0ZZSQG_V0rKFxbt5b0m7YTNKbBUXvsgLLFQQbouDu-Am-8blzNBjIyDKoQKYKYaYfCbL3Tjdil7RD5pFNV6Qt3wW54jzhPEmyArr2xRjVUOg2WYQe9CpD_pd6-ww9dFlGQwtT_VJvLs0xcXsJkitfxe5tJ7PV8BUKoDpXJQNl6j2M6iqILxAujBxFB3_fGHEfooDJGWu1jkqp2mW2yXots_3ZtKUlnAmwANQNAsVWAxLq-8bLy6b3VTIvMMWw9JyZubBhU8OriW3OBKK6O2k5CV_-O5b0zf_TaQSr64Mq2VPtKkzY1weiFRlwDzEfq-aiLzr-HWx1tB43QEISNoBkrdhC-G9wjCQRgWSoINWbnL--2HOnwdivT9GRaJ38Mng9gqPdrPFfrv6t2ZIn6g5X9GOz_ua1Fi0WyfRJ1ICzzQgiivB0bBdlUtxfV89b0TXwIT9JynV7VYS9uv5H56IXpcuDaWzIueq6bVlWqk6p-cEMviDKMdaME3JW_Q-qNBCF1Q-cCAGl269KtFWQt2aLU2f50JkwW8h5slY1I05PXbJaX26n-Zu9pdrq-us3la8D1v_V9ehsR2s6Xj4cKZRZAURd5ut42R8h7EIe7K17KeZE'
        e = 'AQAB'
    }
}
# the lowest signed release an install takes (review 2026-11-29, replay): 1.2.3 is the first signed release, and every
# release from it has no unsigned path - so no signed release older than this one is ever installed again
$script:SitMinSignedVersion = [version]'1.2.3'
# what a release part holds, and a Community release's parts built from the public source tree (l31): the ONE definition,
# shared with the Pro release build (deploy/SitBuild.ps1 dot-sources the same file)
. (Join-Path $PSScriptRoot 'ScheduleIT.Ship.ps1')
# the base images of the parts (the deploy's Security card, the heartbeat's Update.runningImages) - shipped, never tools/ (1.2.31 (g))
. (Join-Path $PSScriptRoot 'ScheduleIT.BaseImages.ps1')
# the canonical OS-update layer and IMAGE-PRUNE's keep rule (1.2.33): one definition for the Dockerfiles, the image patch job,
# the deploys and the change label
. (Join-Path $PSScriptRoot 'ScheduleIT.ImageBuild.ps1')
# the customer trust layer (CUSTOMER-TRUST-LAYER-1 v4, opt-in; lane l40a): the shared helper vendored byte for byte under
# vendor/customer-trust + ScheduleIT's glue (the deploys, the updater, the watcher, the image patch job and the agent use it)
. (Join-Path $PSScriptRoot 'ScheduleIT.CustomerTrust.ps1')
function ConvertFrom-SitBase64Url([string]$Text) {
    $t = $Text.Replace('-', '+').Replace('_', '/')
    switch ($t.Length % 4) { 2 { $t += '==' } 3 { $t += '=' } 1 { throw 'not base64url' } }
    [Convert]::FromBase64String($t)
}
function Test-SitSignedManifest {
    <#
    .SYNOPSIS
    Verifies an Invardia update manifest (RS256 over the bytes of manifestB64, a pinned key) and returns it.
    Throws when the key is not pinned, the signature does not verify, or the manifest is not a ScheduleIT code release.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ManifestB64, [Parameter(Mandatory)][string]$Signature, [Parameter(Mandatory)][string]$KeyId,
          # -Kind: the manifest kinds this caller takes - 'code' (the Pro channel), 'community' (the Community channel,
          # EDITIONS-1 / UPDATE-1.2: the same signer, the same verifier)
          [hashtable]$Keys = $script:SitUpdateKeys, [string]$Product = 'scheduleit', [string[]]$Kind = @('code'))
    if (-not $Keys.ContainsKey($KeyId)) { throw "the manifest is signed with key '$KeyId', which is not a pinned Invardia update key" }
    $bytes = [Convert]::FromBase64String($ManifestB64); $sig = [Convert]::FromBase64String($Signature)
    $rsa = [Security.Cryptography.RSA]::Create()
    try {
        $p = [Security.Cryptography.RSAParameters]::new()
        $p.Modulus = ConvertFrom-SitBase64Url $Keys[$KeyId].n; $p.Exponent = ConvertFrom-SitBase64Url $Keys[$KeyId].e
        $rsa.ImportParameters($p)
        if (-not $rsa.VerifyData($bytes, $sig, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)) { throw 'the manifest signature does not verify' }
    } finally { $rsa.Dispose() }
    $m = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    $get = { param($n) $pp = $m.PSObject.Properties[$n]; if ($pp) { $pp.Value } }
    if ("$(& $get 'product')" -ne $Product -or "$(& $get 'kind')" -notin $Kind) { throw "the manifest is for $(& $get 'product')/$(& $get 'kind'), not $Product/$($Kind -join '|')" }
    if ("$(& $get 'sha256')" -notmatch '^[0-9a-fA-F]{64}$') { throw 'the manifest has no SHA-256' }
    if ("$(& $get 'version')" -notmatch '^\d{1,6}(\.\d{1,6}){2,3}$') { throw "the manifest version '$(& $get 'version')' is not a release version" }
    if ("$(& $get 'sequence')" -notmatch '^\d{1,12}$') { throw 'the manifest has no sequence' }
    $m
}
function Test-SitImagePatchFrom {
    <#
    .SYNOPSIS
    Whether an image-only release <Target> (<From>.N) may be applied to an install that runs <Ran> (pure; 1.2.23 reviews of
    75e54db): <Ran> is <From> itself or an earlier image patch of it (^<From>(\.\d+)?$), and LOWER than <Target> - so 1.2.23.2
    after 1.2.23.1 is taken, a 1.2.23.1 after 1.2.23.2 (a downgrade) and a patch of other code are refused.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Ran, [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$Target)
    $r = "$Ran" -replace '-dirty$', ''
    if ($Target -notmatch '^\d+\.\d+\.\d+\.\d+$' -or $From -notmatch '^\d+\.\d+\.\d+$') { return $false }
    if ($r -notmatch ('^' + [regex]::Escape($From) + '(\.\d+)?$')) { return $false }
    ([version]$r) -lt ([version]$Target)
}
function Assert-SitArchive {
    # the archive's bytes are the ones the signed manifest names (SHA-256, and the size when it gives one)
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Manifest)
    $h = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    if ($h -ne "$($Manifest.sha256)".ToUpperInvariant()) { throw "the archive SHA-256 $h is not the signed $($Manifest.sha256)" }
    $sz = $Manifest.PSObject.Properties['size']
    if ($sz -and $null -ne $sz.Value -and (Get-Item -LiteralPath $Path).Length -ne [long]$sz.Value) { throw "the archive is $((Get-Item -LiteralPath $Path).Length) bytes, the signed size is $($sz.Value)" }
}
function Get-SitSignedPart {
    <#
    .SYNOPSIS
    A release pointer with Invardia's signed manifest (releases/cloud-latest.json, latest*.json) -> the verified inner zip.
    Checks the signature (pinned key), that the pointer names the signed version, the archive's SHA-256 and size, and
    takes <Part>-<version>.zip from INSIDE the signed archive - never a loose file beside it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Pointer, [Parameter(Mandatory)][ValidateSet('cloud', 'agent')][string]$Part,
          [Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$OutDir, [hashtable]$Auth = @{ Kind = 'Auto' },
          [hashtable]$Keys = $script:SitUpdateKeys,
          # a Community release (the public tree): where its built part is kept per archive SHA-256 (l31)
          [string]$CacheRoot = [IO.Path]::GetTempPath())
    $s = $Pointer.signed
    # a Pro release (code) or a Community release (community, EDITIONS-1): both signed by Invardia's pinned update key
    $m = Test-SitSignedManifest -ManifestB64 "$($s.manifestB64)" -Signature "$($s.signature)" -KeyId "$($s.keyId)" -Keys $Keys -Kind 'code', 'community'
    if ("$($m.version)" -ne "$($Pointer.version)") { throw "the pointer names $($Pointer.version), the signed manifest $($m.version)" }
    if ([version]"$($m.version)" -lt $script:SitMinSignedVersion) { throw "signed release $($m.version) is older than $script:SitMinSignedVersion, the lowest this install takes" }
    $archive = "scheduleit-$($m.version).zip"
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $a = Join-Path $OutDir $archive
    if (-not (Save-SitBlobFile -Account $Account -Container releases -Name $archive -OutFile $a -Auth $Auth)) { throw "$archive not found" }
    Assert-SitArchive -Path $a -Manifest $m
    $x = Join-Path $OutDir 'archive'; Remove-Item $x -Recurse -Force -ErrorAction SilentlyContinue
    # ARCHIVE-READERS-BOTH (1.2.37): unpacked with no entry outside its folder, then the layout decided - never guessed
    Expand-SitZipSafe -Path $a -DestinationPath $x
    $lay = Get-SitReleaseLayout -Dir $x -Version "$($m.version)" -Name $archive
    $inner = Join-Path $x "$Part-$($m.version).zip"
    if ($lay.Layout -eq 'flat') {
        # a FLAT release (a Community release is the public source tree, framework PUB-6; a Pro release may be flat from the
        # release after 1.2.37): its parts are built from the files of the signed archive just checked - never from a file
        # beside it (l31). Only the part asked for, kept per archive SHA-256 under
        # -CacheRoot: a later run on the SAME verified archive (checked again above) takes the part built from it
        $sha = "$($m.sha256)".ToLowerInvariant()
        $cache = Join-Path $CacheRoot "sit-parts-$sha"
        $inner = Join-Path $cache "$Part-$($m.version).zip"
        # the kept part counts only when its own SHA-256, written beside it at build time, still matches; else it is rebuilt
        $sumFile = "$inner.sha256"
        $kept = (Test-Path -LiteralPath $inner -PathType Leaf) -and (Test-Path -LiteralPath $sumFile -PathType Leaf) -and
                ((Get-FileHash -LiteralPath $inner -Algorithm SHA256).Hash -eq "$(Get-Content -LiteralPath $sumFile -TotalCount 1)".Trim().ToUpperInvariant())
        if (-not $kept) {
            # built in a folder of THIS run only: two jobs in one container never share a build folder
            $pd = Join-Path $OutDir "parts-$Part-$([guid]::NewGuid().ToString('N'))"
            try {
                $null = ConvertFrom-SitPublicTree -TreeDir $x -OutDir $pd -Version "$($m.version)" -Part $Part
                New-Item -ItemType Directory -Force -Path $cache | Out-Null
                # only the current archive's parts are kept: other sit-parts-* folders go, and .tmp files left by a run that
                # stopped (older than 30 minutes, so a build running now keeps its own)
                Get-ChildItem -LiteralPath $CacheRoot -Directory -Filter 'sit-parts-*' -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne (Get-Item -LiteralPath $cache).FullName } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                Get-ChildItem -LiteralPath $cache -File -Filter '*.tmp' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt [datetime]::UtcNow.AddMinutes(-30) } | Remove-Item -Force -ErrorAction SilentlyContinue
                $built = Join-Path $pd "$Part-$($m.version).zip"
                $h = (Get-FileHash -LiteralPath $built -Algorithm SHA256).Hash
                $g = [guid]::NewGuid().ToString('N')
                Copy-Item -LiteralPath $built -Destination "$inner.$g.tmp"; Set-Content -LiteralPath "$sumFile.$g.tmp" -Value $h
                Move-Item -LiteralPath "$inner.$g.tmp" -Destination $inner -Force   # whole, or not at all
                Move-Item -LiteralPath "$sumFile.$g.tmp" -Destination $sumFile -Force
            } finally { Remove-Item -LiteralPath $pd -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    if (-not (Test-Path -LiteralPath $inner -PathType Leaf)) { throw "$archive has no $Part-$($m.version).zip" }
    $null = Assert-SitZipEntries -Path $inner   # the part too: no entry outside its folder (both layouts)
    [pscustomobject]@{ Version = "$($m.version)"; Sequence = [long]$m.sequence; Ring = "$(if ($m.PSObject.Properties['ring']) { $m.ring })"; Zip = $inner; Sha256 = (Get-FileHash -LiteralPath $inner -Algorithm SHA256).Hash }
}
function Get-SitSqlModuleHash {
    <# Pure. The SHA-256 (upper-case hex, over UTF-8) of a SQL module's text after the ONLY normalisation a stored definition
       may differ by: line breaks as LF, the outer white space trimmed, and a leading CREATE OR ALTER PROCEDURE written as
       CREATE PROCEDURE (SQL Server stores CREATE OR ALTER with the OR ALTER blanked out, found in the runner 2026-12-08). Everything else - every character of the body - counts. #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $n = ("$Text" -replace "`r`n", "`n").Trim() -replace '^(?i)CREATE\s+(?:OR\s+ALTER\s+)?PROCEDURE\b', 'CREATE PROCEDURE'
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($n)))
}
function Get-SitDatabaseStatsDefinition {
    <# Pure. 1.2.33 release review round 1 (M1): the exact text of sitstats.usp_DatabaseStats as deploy/sql/005-database-stats.sql
       creates it (the EXEC string, its doubled quotes undone) and its hash (Get-SitSqlModuleHash) -> { Text; Sha256 }.
       Deploy-SitSql.ps1 reads OBJECT_DEFINITION back and compares Get-SitSqlModuleHash of it. Throws when the file has no
       such EXEC string. -Name usp_RefreshStatistics (lane l39e, owner decision 7469e135): the same for
       deploy/sql/006-refresh-statistics.sql. #>
    param([Parameter(Mandatory)][string]$SqlText, [ValidateSet('usp_DatabaseStats', 'usp_RefreshStatistics')][string]$Name = 'usp_DatabaseStats')
    $m = [regex]::Match($SqlText, "(?s)EXEC \(N'(CREATE OR ALTER PROCEDURE sitstats\.$Name\b.*?\nEND)'\);")
    if (-not $m.Success) { throw "the SQL text has no EXEC (N'CREATE OR ALTER PROCEDURE sitstats.$Name ... END') block" }
    $text = $m.Groups[1].Value.Replace("''", "'")
    [pscustomobject]@{ Text = $text; Sha256 = (Get-SitSqlModuleHash $text) }
}
function Get-SitStatsAsyncStatement {
    <# Pure. The admin's statement (deploy/Deploy-SitSql.ps1; SQL-STATS-1238, lane l38e, ScheduleIT.SqlStatsRefresh.ps1): AUTO_UPDATE_STATISTICS_ASYNC ON when it is off, then its
       read back (one row: statsAsync 1/0). Never inside a transaction; a lock not given in 10 s fails the statement - the
       deploy says so as a WARN and goes on, the next installer / deploy run tries again (as SI does; never a stopped deploy). #>
    @'
SET LOCK_TIMEOUT 10000;
IF (SELECT is_auto_update_stats_async_on FROM sys.databases WHERE database_id = DB_ID()) = 0
    ALTER DATABASE CURRENT SET AUTO_UPDATE_STATISTICS_ASYNC ON;
SET LOCK_TIMEOUT -1;
SELECT CAST(is_auto_update_stats_async_on AS int) AS statsAsync FROM sys.databases WHERE database_id = DB_ID();
'@
}
function Test-SitReleasePointer {
    <#
    .SYNOPSIS
    A release pointer in the install's storage (releases/cloud-latest.json, latest-canary.json) -> its verified signed manifest (pure).
    A pointer is a release of EITHER channel - 'code' (Pro) or 'community' (Community; EDITIONS-1), the same pinned key -
    because a Community install's pointers carry the Community channel's manifest (l32d: the gp185 Community install of
    1.2.31 stopped at the cloud jobs, "the manifest is for scheduleit/community, not scheduleit/code"). Throws when the
    pointer is not signed, its signature does not verify, it is another product or kind, or it names another version than
    its signed manifest.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()]$Pointer, [hashtable]$Keys = $script:SitUpdateKeys, [string]$Name = 'cloud-latest.json')
    if ($null -eq $Pointer -or -not $Pointer.PSObject.Properties['signed'] -or -not $Pointer.signed) { throw "$Name is not Invardia-signed" }
    $s = $Pointer.signed
    $m = Test-SitSignedManifest -ManifestB64 "$($s.manifestB64)" -Signature "$($s.signature)" -KeyId "$($s.keyId)" -Keys $Keys -Kind 'code', 'community'
    if ("$($m.version)" -ne "$($Pointer.version)") { throw "$Name names $($Pointer.version), its signed manifest $($m.version)" }
    $m
}

function New-SitTempPath {
    <# A temp path of THIS run only (1.2.29, support host 2026-12-05: two installs of one release removed each other's
       %TEMP%\sit-web-<commit>.tar.gz): <temp or -Root>\<prefix>-<yyyyMMddHHmmss>-<8 hex><extension>. Never an existing path;
       nothing is created - the caller makes it and removes it at the end (a finally). #>
    param([Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]{1,80}$')][string]$Prefix, [ValidatePattern('^$|^(\.[A-Za-z0-9]{1,8}){1,2}$')][string]$Extension = '',
          [string]$Root = [IO.Path]::GetTempPath(), [datetime]$NowUtc = [datetime]::UtcNow)
    for ($i = 0; $i -lt 5; $i++) {
        $p = Join-Path $Root ('{0}-{1}-{2}{3}' -f $Prefix, $NowUtc.ToString('yyyyMMddHHmmss'), [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(4)).ToLowerInvariant(), $Extension)
        if (-not (Test-Path -LiteralPath $p)) { return $p }
    }
    throw "no free temp name for $Prefix under $Root"
}

Export-ModuleMember -Function New-SitTempPath, Get-SitVariable, Get-SitEnum, Invoke-SitSql, Test-SitSqlStore, ConvertTo-SitSqlWhere, Get-SitFinding, Get-SitFindingsHash, Get-SitRunCodeVersion, Write-SitLog, New-SitAuth, Get-SitAccessToken, Invoke-SitRest, Test-SitAcaWriteApi, Get-SitScaleRuleIdentity, Test-SitScaleRuleIdentity, Get-SitRunLimitConfig, Get-SitJobRunLimitExceptions, Get-SitJobRunLimitSec, New-SitRunLimitPatch, Test-SitRunLimitApplied, Invoke-SitGraph, Get-SitKeyVaultSecret, Send-SitMail,
    Invoke-SitStorage, Set-SitTableEntity, Get-SitTableEntity, Remove-SitTableEntity, Request-SitCommandClaim, Get-SitBlob, Set-SitBlob, Add-SitAppendBlob, New-SitEmptyJobList, Read-SitJobListBlob, Test-SitJobListMissing,
    Save-SitBlobFile, Send-SitBlobFile, Test-SitSignedManifest, Test-SitImagePatchFrom, Assert-SitArchive, Get-SitSignedPart, Test-SitReleasePointer, Get-SitDatabaseStatsDefinition, Get-SitSqlModuleHash,
    Get-SitPublicTreeRoot, Get-SitShipInternalRoles,Get-SitPublicTreeRefusal, ConvertFrom-SitPublicTree,
    Get-SitZipEntryRefusal, Assert-SitZipEntries, Expand-SitZipSafe, Get-SitReleaseLayout, New-SitFlatReleaseStage,
    ConvertFrom-SitDockerfileFrom, New-SitMcrFetch, Get-SitImageDetail, Get-SitBaseImages, ConvertTo-SitBaseImagesSetting, Get-SitBaseImageParts, Get-SitBaseImageVersions, Get-SitBaseImagePins, Get-SitComponentPart, New-SitRunningImages,
    ConvertTo-SitRecordTime, Get-SitDockerfileBase, New-SitImageRecord, ConvertTo-SitImageRecordTags, ConvertFrom-SitImageRecordTags, Merge-SitImageRecords, Update-SitImageRecordBlob,
    Get-SitOsUpdateLayer, Get-SitOsUpdateLayerPattern, Remove-SitOsUpdateLayer, Get-SitImageKeepPlan, Get-SitImagePruneCommand, Test-SitImageFresh,
    Test-SitDryRun, Get-SitDryRunChanges, Write-SitAudit, New-SitAuditEntity, Get-SitAuditActions, Hide-SitAuditSecret, Invoke-SitAuditRetention
# 1.2.33 (l33e): the proof by layers (ScheduleIT.BaseImages.ps1) - its own statement, so the list above stays as it is
Export-ModuleMember -Function Test-SitLayerPrefix, Select-SitPlatformManifest, Read-SitImageLayers, Get-SitLayerProofCandidates, Find-SitLayerBase, Select-SitLayerProofDue,
    Test-SitOwnRegistry, Split-SitImageRef, Invoke-SitLayerProof, Invoke-SitAcrRead
# 1.2.47 (RING0-REAL-IMAGES-1 (b), lane l47d): the running image's own manifest digest per component (ScheduleIT.BaseImages.ps1)
Export-ModuleMember -Function Select-SitRunningDigestDue, Set-SitRunningDigests, Update-SitRunningDigestBlob
# 1.2.37 (SEC-LANGUAGE-1 part 1): an image update as a person reads it (ScheduleIT.BaseImages.ps1)
Export-ModuleMember -Function Find-SitFourPartNumber, Get-SitImageDiffDigests, Get-SitImageUpdateName, Get-SitImageUpdateLabel
# lane l38d (IMAGE-PRUNE amended 2026-12-08): unlock-then-delete of a locked item the rule may delete, the per-repository counts
# (ScheduleIT.ImageBuild.ps1)
Export-ModuleMember -Function Test-SitAcrLocked, Get-SitLockedDeletes, Format-SitPruneCounts
# lane l38f (UPLINK-CAUSES-1238): a platform 5xx, decided from the REST helpers' own error text (the runners use it)
Export-ModuleMember -Function Test-SitPlatform5xx, Select-SitRunErrorLine
# lane l38e (SQL-STATS-1238): the admin's AUTO_UPDATE_STATISTICS_ASYNC statement (deploy/Deploy-SitSql.ps1)
Export-ModuleMember -Function Get-SitStatsAsyncStatement
# lane l40a (CUSTOMER-TRUST-LAYER-1 v4): ScheduleIT's glue and the shared helper's own functions (ScheduleIT.CustomerTrust.ps1)
Export-ModuleMember -Function Get-SitTrustHelperVersion, Get-SitTrustStateBlobName, Get-SitTrustSecretUrl, Get-SitTrustRoute, Get-SitTrustSetting, Get-SitTrustSecretValue, ConvertTo-SitTrustProperties, Add-SitTrustLayer,
    Test-SitTrustLiveLayer, Sync-SitTrustValuePart, Get-SitTrustText, Get-SitTrustUnreadableReason, Get-SitTrustResourceNames, New-SitTrustState, Invoke-SitTrustCheck, Get-SitTrustStage, Get-SitTrustAlerts, Test-SitTrustAlertKeep, ConvertTo-SitTrustUtc, Format-SitTrustUtc, Test-SitTrustRecordFresh, ConvertTo-SitHeartbeatTrustLayer, Get-SitTrustOptionalState,
    Get-SitTrustNoDecryptList, Test-SitHostCustomerTrust, Get-SitTrustPassEnv,
    ConvertFrom-SitTrustRestError, Get-SitTrustReadState, Test-SitTrustPropsCarry, Remove-SitTrustPartLayer, Get-SitTrustRemovalMarker, Get-SitTrustItemRights,
    Test-CustomerTrustPem, Update-CustomerTrustTemplate, Test-CustomerTrustMounted, Get-CustomerTrustValueHash, Get-CustomerTrustHeartbeat, Get-CustomerTrustConstant, Get-CustomerTrustThumbprint,
    Get-CustomerTrustReadState, Get-CustomerTrustRemovalTagName, Update-CustomerTrustRemovalTag, Test-CustomerTrustRemovalTag, Get-CustomerTrustUpdaterDecision
