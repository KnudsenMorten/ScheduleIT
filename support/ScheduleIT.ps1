# ScheduleIT.ps1 - ScheduleIT admin cmdlets
# Version: 1.1.2 (2026-12-06)
# Latest:  https://invardia.com/support/sit/ScheduleIT.ps1
#Requires -Version 7.5
<#
.SYNOPSIS
  ScheduleIT admin cmdlets - manage ScheduleIT jobs from any PowerShell 7 session.

.DESCRIPTION
  One self-contained file: no modules, REST only, BROWSER sign-in (authorization code + PKCE on http://localhost; never
  device code). It calls the ScheduleIT portal's API with YOUR token, so you get exactly your ScheduleIT role
  (Reader / Operator / SuperAdmin), every change is validated by the ScheduleIT agent with the same rules as the portal
  (quiet window, one job per 15-minute slot, billing only later on the same date, scripts only from allowed folders,
  pinned SHA-256) and is audited under your name.

  Latest version: https://invardia.com/support/sit/ScheduleIT.ps1

.EXAMPLE
  . .\ScheduleIT.ps1                                          # load the cmdlets (dot-source)
  Connect-ScheduleIT -Portal https://<your ScheduleIT portal>   # browser sign-in (remembered for next time)
  Get-SitJob -Group BACKUP | Format-Table Id, Name, Enabled, Schedule, LastStatus
  Export-SitJobList -Path .\jobs.json                         # download the latest job list
  New-SitJob -Id nightly-export -Name 'Nightly export' -Group EXPORTS -Server srv01 -Script C:\ScheduleIT\Jobs\export.ps1 -Daily 22:15
  Set-SitJob -Id nightly-export -Daily 22:30 -Reason 'after the load'
  Set-SitJob -Id nightly-export -Enabled $true
  Set-SitJob -Id nightly-export -Arguments '-Mode Full'
  Start-SitJob -Id nightly-export ; Get-SitRun -Id nightly-export -Days 1
  Remove-SitJob -Id nightly-export -Reason 'no longer needed'
#>
[CmdletBinding()]
param()

# nothing tenant-specific in this file: Connect-ScheduleIT -Portal learns the tenant and app id from the portal's own
# sign-in redirect, and remembers the portal in %APPDATA%\ScheduleIT\connection.json (no token is ever stored)
$script:Sit = @{ Portal = $null; TenantId = $null; ClientId = $null; Token = $null; Refresh = $null; Expires = [datetime]::MinValue }
$script:SitConnFile = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'ScheduleIT\connection.json'
if (Test-Path $script:SitConnFile) { try { $c = Get-Content $script:SitConnFile -Raw | ConvertFrom-Json; $script:Sit.Portal = $c.portal; $script:Sit.TenantId = $c.tenantId; $script:Sit.ClientId = $c.clientId } catch { } }

function ConvertTo-SitB64Url([byte[]]$b) { [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }

function Resolve-SitPortal([string]$Portal) {
    # the portal sits behind Microsoft's sign-in: an anonymous request is redirected to Entra with the tenant and the
    # app's client id in the URL - read them from there (no extra endpoint, nothing hard-coded)
    $r = Invoke-WebRequest -Uri "$Portal/" -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction SilentlyContinue
    $loc = "$($r.Headers.Location)"
    if ($loc -notmatch 'login\.microsoftonline\.com/([0-9a-fA-F-]{36})/oauth2/v2\.0/authorize' ) { throw "$Portal does not look like a ScheduleIT portal (no Entra sign-in redirect; HTTP $([int]$r.StatusCode))" }
    $tenant = $Matches[1]
    if ($loc -notmatch '[?&]client_id=([0-9a-fA-F-]{36})') { throw 'no client id in the sign-in redirect' }
    @{ TenantId = $tenant; ClientId = $Matches[1] }
}

function Connect-ScheduleIT {
    <# Browser sign-in (authorization code + PKCE). Opens your default browser; Conditional Access applies. #>
    [CmdletBinding()]
    param([string]$Portal = $script:Sit.Portal)
    if (-not $Portal) { throw 'give -Portal https://<your ScheduleIT portal> (remembered after the first sign-in)' }
    $Portal = $Portal.TrimEnd('/')
    for ($i = 1; $i -le 4; $i++) { try { $ids = Resolve-SitPortal $Portal; break } catch { if ($i -eq 4) { throw }; Start-Sleep 5 } }   # the portal scales to zero
    $script:Sit.Portal = $Portal; $script:Sit.TenantId = $ids.TenantId; $script:Sit.ClientId = $ids.ClientId
    $TenantId = $ids.TenantId; $ClientId = $ids.ClientId
    $verifier = ConvertTo-SitB64Url ([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $challenge = ConvertTo-SitB64Url ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($verifier)))
    $state = [guid]::NewGuid().ToString('N')
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    $redirect = "http://localhost:$port"   # matches the registered public-client redirect http://localhost (Entra ignores the port for localhost)
    $listener = [Net.HttpListener]::new(); $listener.Prefixes.Add("$redirect/"); $listener.Start()
    $scope = "api://$ClientId/user_impersonation offline_access openid"
    $authUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/authorize?client_id=$ClientId&response_type=code&redirect_uri=$([uri]::EscapeDataString($redirect))" +
        "&scope=$([uri]::EscapeDataString($scope))&state=$state&code_challenge=$challenge&code_challenge_method=S256&prompt=select_account"
    Write-Host 'Opening your browser to sign in to ScheduleIT...'
    Start-Process $authUrl
    try {
        $task = $listener.GetContextAsync()
        if (-not $task.Wait([TimeSpan]::FromMinutes(5))) { throw 'sign-in timed out (5 min)' }
        $ctx = $task.Result; $q = [Web.HttpUtility]::ParseQueryString($ctx.Request.Url.Query)
        $html = if ($q['code']) { '<h3>Signed in to ScheduleIT - you can close this tab.</h3>' } else { "<h3>Sign-in failed: $([Net.WebUtility]::HtmlEncode($q['error_description']))</h3>" }
        $bytes = [Text.Encoding]::UTF8.GetBytes("<html><body style='font-family:Segoe UI'>$html</body></html>")
        $ctx.Response.ContentType = 'text/html'; $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close()
        if ($q['state'] -ne $state) { throw 'sign-in state mismatch' }
        if (-not $q['code']) { throw "sign-in failed: $($q['error']) $($q['error_description'])" }
        $t = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -ContentType 'application/x-www-form-urlencoded' -Body @{
            client_id = $ClientId; grant_type = 'authorization_code'; code = $q['code']; redirect_uri = $redirect; code_verifier = $verifier; scope = $scope }
        Set-SitToken $t
    } finally { $listener.Stop() }
    $me = Invoke-SitApi '/api/me'
    New-Item -ItemType Directory -Force (Split-Path $script:SitConnFile) | Out-Null
    @{ portal = $Portal; tenantId = $TenantId; clientId = $ClientId } | ConvertTo-Json | Set-Content $script:SitConnFile -Encoding utf8
    Write-Host "Connected to ScheduleIT as $($me.upn) ($($me.role)) - portal version $($me.release.version)" -ForegroundColor Green
    if (-not $me.role) { Write-Warning 'You have no ScheduleIT role yet - ask a SuperAdmin to add you under Users.' }
}

function Set-SitToken($t) { $script:Sit.Token = $t.access_token; $script:Sit.Refresh = $t.refresh_token; $script:Sit.Expires = (Get-Date).AddSeconds([int]$t.expires_in - 120) }

function Invoke-SitApi {
    param([string]$Path, [string]$Method = 'GET', $Body)
    if (-not $script:Sit.Token) { Connect-ScheduleIT }
    if ((Get-Date) -gt $script:Sit.Expires -and $script:Sit.Refresh) {
        $t = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($script:Sit.TenantId)/oauth2/v2.0/token" -ContentType 'application/x-www-form-urlencoded' -Body @{
            client_id = $script:Sit.ClientId; grant_type = 'refresh_token'; refresh_token = $script:Sit.Refresh; scope = "api://$($script:Sit.ClientId)/user_impersonation offline_access" }
        Set-SitToken $t
    }
    $p = @{ Uri = "$($script:Sit.Portal)$Path"; Method = $Method; Headers = @{ Authorization = "Bearer $($script:Sit.Token)"; 'X-Requested-With' = 'XMLHttpRequest' }; SkipHttpErrorCheck = $true }
    if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Depth 10 -Compress); $p.ContentType = 'application/json' }
    for ($i = 1; $i -le 6; $i++) {
        $r = Invoke-WebRequest @p
        if ([int]$r.StatusCode -in 502, 503, 504) { Start-Sleep 5; continue }   # the portal scales to zero: first call may be slow
        break
    }
    $code = [int]$r.StatusCode
    $data = if ($r.Content) { try { $r.Content | ConvertFrom-Json -DateKind String } catch { $r.Content } }
    if ($code -ge 400) { throw "ScheduleIT API $Method $Path -> HTTP $code $(if ($data.error) { $data.error } else { $data })" }
    return $data
}

function Send-SitCommand {
    # queue a command and wait for the agent's verdict (validated with the same rules as the portal/CLI)
    param([string]$Action, [string[]]$JobIds, [hashtable]$Edit, [string]$Reason = '')
    $b = @{ action = $Action; jobIds = @($JobIds); reason = $Reason }; if ($Edit) { $b.edit = $Edit }
    $q = Invoke-SitApi '/api/commands' -Method POST -Body $b
    $keys = @($q.queued)
    if (-not $keys) { Write-Warning 'Nothing queued (cloud jobs are started from Azure).'; return }
    $deadline = (Get-Date).AddMinutes(2)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep 3
        $rows = @(Invoke-SitApi "/api/commands?keys=$([uri]::EscapeDataString($keys -join ','))")
        if (@($rows | Where-Object Status -eq 'Queued').Count -eq 0 -and $rows.Count -eq $keys.Count) {
            foreach ($c in $rows) {
                $col = if ($c.Status -eq 'Done') { 'Green' } else { 'Red' }
                Write-Host ("{0,-9} {1}: {2}" -f $c.Status, $c.JobId, $c.Result) -ForegroundColor $col
            }
            if ($rows | Where-Object Status -ne 'Done') { throw 'ScheduleIT rejected the change (see above).' }
            return
        }
    }
    Write-Warning 'The ScheduleIT agent has not answered within 2 minutes - check Get-SitAgent.'
}

function Get-SitState { Invoke-SitApi '/api/state' }

function Format-SitSchedule($s) {
    switch ($s.type) { 'daily' { "Daily $($s.at)" } 'weekly' { "$($s.days -join ',') $($s.at)" } 'interval' { "Every $($s.everyMinutes) min" }
        'monthDays' { "Days $($s.days -join ',') $($s.at)" } 'firstWorkday' { "1st workday $($s.at)" } 'manual' { 'Manual' } default { $s.type } }
}

function Get-SitJob {
    <# List jobs (wildcards in -Id / -Name). #>
    [CmdletBinding()]
    param([string]$Id = '*', [string]$Name = '*', [string]$Group = '*')
    $st = Get-SitState
    foreach ($j in ($st.list.jobs | Where-Object { $_.id -like $Id -and $_.name -like $Name -and $_.group -like $Group } | Sort-Object group, name)) {
        $last = $st.runs | Where-Object JobId -eq $j.id | Sort-Object StartUtc -Descending | Select-Object -First 1
        [pscustomobject]@{ PSTypeName = 'ScheduleIT.Job'; Id = $j.id; Name = $j.name; Group = $j.group; Enabled = [bool]$j.enabled; Schedule = (Format-SitSchedule $j.schedule)
            Runner = $j.runner; RunAs = $j.runAs; TimeoutMinutes = $j.timeoutMinutes; LastStatus = $last.Status; LastStart = $last.StartUtc; Tasks = $j.tasks; Raw = $j }
    }
}

function Export-SitJobList {
    <# Download the latest job list (jobs.json) as ScheduleIT runs it. #>
    param([Parameter(Mandatory)][string]$Path)
    (Get-SitState).list | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding utf8
    Write-Host "job list saved to $Path"
}

function New-SitSchedule {
    <# Build a schedule: -Daily 08:15 | -EveryMinutes 10 [-From -To] | -MonthDays 3..20 -At 05:45 | -FirstWorkday -At 10:46 | -Weekly Mon,Thu -At 07:00 | -Manual #>
    param([string]$Daily, [int]$EveryMinutes, [string]$From, [string]$To, [int[]]$MonthDays, [switch]$FirstWorkday, [string[]]$Weekly, [string]$At, [switch]$Manual)
    if ($Manual) { return @{ type = 'manual' } }
    if ($Daily) { return @{ type = 'daily'; at = $Daily } }
    if ($EveryMinutes) { $s = @{ type = 'interval'; everyMinutes = $EveryMinutes }; if ($From) { $s.from = $From; $s.to = $To }; return $s }
    if ($MonthDays) { return @{ type = 'monthDays'; days = @($MonthDays); at = $At } }
    if ($FirstWorkday) { return @{ type = 'firstWorkday'; at = $At } }
    if ($Weekly) { return @{ type = 'weekly'; days = @($Weekly); at = $At } }
    return $null
}

function New-SitJob {
    <# Add a job (SuperAdmin). The script must already exist on the host under an allowed folder; the job starts DEACTIVATED. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string]$Script,
          [string]$Arguments = '', [string]$RunAs = 'SYSTEM', [int]$TimeoutMinutes = 120, [string]$Description = '', [string]$Reason = '',
          [Parameter(Mandatory)][string]$Server, [ValidateSet('pwsh', 'powershell', 'python', 'azcli', 'cmd', 'exe')][string]$Type = 'pwsh',
          [string]$Daily, [int]$EveryMinutes, [string]$From, [string]$To, [int[]]$MonthDays, [switch]$FirstWorkday, [string[]]$Weekly, [string]$At, [switch]$Manual)
    $s = New-SitSchedule -Daily $Daily -EveryMinutes $EveryMinutes -From $From -To $To -MonthDays $MonthDays -FirstWorkday:$FirstWorkday -Weekly $Weekly -At $At -Manual:$Manual
    if (-not $s) { $s = @{ type = 'manual' } }
    Send-SitCommand edit @($Id) @{ op = 'add'; host = $Server.ToLowerInvariant(); type = $Type; name = $Name; group = $Group; script = $Script; arguments = $Arguments; runAs = $RunAs; timeoutMinutes = $TimeoutMinutes; description = $Description; schedule = $s } $Reason
}

function Set-SitJob {
    <# Change a job: properties, schedule, a task's arguments/script, activation. One call may do several. #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipelineByPropertyName)][string[]]$Id, [string]$Name, [string]$Group, [string]$Description, [int]$TimeoutMinutes,
          [Nullable[bool]]$Enabled, [string]$TaskName = 'main', [string]$Arguments, [string]$Script, [string]$Reason = '',
          [string]$Daily, [int]$EveryMinutes, [string]$From, [string]$To, [int[]]$MonthDays, [switch]$FirstWorkday, [string[]]$Weekly, [string]$At, [switch]$Manual)
    process {
        $props = @{ op = 'set-props' }
        if ($Name) { $props.name = $Name }; if ($Group) { $props.group = $Group }; if ($Description) { $props.description = $Description }; if ($TimeoutMinutes) { $props.timeoutMinutes = $TimeoutMinutes }
        if ($props.Count -gt 1) { foreach ($i in $Id) { Send-SitCommand edit @($i) $props $Reason } }
        $s = New-SitSchedule -Daily $Daily -EveryMinutes $EveryMinutes -From $From -To $To -MonthDays $MonthDays -FirstWorkday:$FirstWorkday -Weekly $Weekly -At $At -Manual:$Manual
        if ($s) { Send-SitCommand edit $Id @{ op = 'set-schedule'; schedule = $s } $Reason }
        if ($PSBoundParameters.ContainsKey('Arguments') -or $Script) {
            $t = @{ op = 'task-set'; taskName = $TaskName }; if ($PSBoundParameters.ContainsKey('Arguments')) { $t.arguments = $Arguments }; if ($Script) { $t.script = $Script }
            foreach ($i in $Id) { Send-SitCommand edit @($i) $t $Reason }
        }
        if ($null -ne $Enabled) { Send-SitCommand edit $Id @{ op = $(if ($Enabled) { 'enable' } else { 'disable' }) } $Reason }
    }
}

function Copy-SitJob { param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$NewId, [string]$NewName) Send-SitCommand edit @($Id) @{ op = 'clone'; newId = $NewId; newName = $NewName } }
function Add-SitJobTask { param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Script, [string]$TaskName, [string]$Arguments = '', [switch]$ContinueOnError, [ValidateSet('pwsh', 'powershell', 'python', 'azcli', 'cmd', 'exe')][string]$Type = 'pwsh') Send-SitCommand edit @($Id) @{ op = 'task-add'; type = $Type; script = $Script; taskName = $TaskName; arguments = $Arguments; continueOnError = [bool]$ContinueOnError } }
function Remove-SitJob { [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')] param([Parameter(Mandatory, ValueFromPipelineByPropertyName)][string[]]$Id, [Parameter(Mandatory)][string]$Reason) process { if ($PSCmdlet.ShouldProcess(($Id -join ', '), 'delete from ScheduleIT')) { Send-SitCommand edit $Id @{ op = 'remove' } $Reason } } }
function Approve-SitJobScript { param([Parameter(Mandatory, ValueFromPipelineByPropertyName)][string[]]$Id) process { Send-SitCommand edit $Id @{ op = 'rehash' } } }
function Start-SitJob { param([Parameter(Mandatory, ValueFromPipelineByPropertyName)][string[]]$Id) process { Send-SitCommand run $Id } }
function Stop-SitJob { param([Parameter(Mandatory, ValueFromPipelineByPropertyName)][string[]]$Id) process { Send-SitCommand stop $Id } }
function Get-SitRun { param([string]$Id, [int]$Days = 1, [string]$Status) Invoke-SitApi "/api/runs?days=$Days$(if ($Id) { "&job=$Id" })$(if ($Status) { "&status=$Status" })" | Sort-Object StartUtc -Descending | Select-Object JobId, Status, ExitCode, StartUtc, DurationSec, Trigger, TriggeredBy, Message, PartitionKey, RowKey }
function Get-SitRunLog { param([Parameter(Mandatory, ValueFromPipelineByPropertyName)][string]$PartitionKey, [Parameter(Mandatory, ValueFromPipelineByPropertyName)][string]$RowKey) process { (Invoke-SitApi "/api/log?pk=$PartitionKey&rk=$([uri]::EscapeDataString($RowKey))").text } }
# ---- remote trigger (unattended): the CALLER's own identity, never a person, never a secret ----------------------
function Get-SitAppToken {
    param([string]$Resource, [switch]$ManagedIdentity, [string]$ClientId, [string]$CertificateThumbprint, [string]$TenantId = $script:Sit.TenantId)
    if ($ManagedIdentity) {
        if ($env:IDENTITY_ENDPOINT -and $env:IDENTITY_HEADER) {   # Container Apps / App Service / Functions
            return (Invoke-RestMethod -Uri "$($env:IDENTITY_ENDPOINT)?api-version=2019-08-01&resource=$([uri]::EscapeDataString($Resource))$(if ($ClientId) { "&client_id=$ClientId" })" -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }).access_token
        }
        if ($env:IDENTITY_ENDPOINT -or (Get-Service himds -ErrorAction SilentlyContinue)) {   # Azure Arc
            $ep = if ($env:IDENTITY_ENDPOINT) { $env:IDENTITY_ENDPOINT } else { 'http://localhost:40342/metadata/identity/oauth2/token' }
            $u = "$($ep)?api-version=2020-06-01&resource=$([uri]::EscapeDataString($Resource))"
            $f = Invoke-WebRequest -Uri $u -Headers @{ Metadata = 'true' } -SkipHttpErrorCheck
            if ("$($f.Headers['WWW-Authenticate'])" -match 'realm=(.+)$') { return (Invoke-RestMethod -Uri $u -Headers @{ Metadata = 'true'; Authorization = "Basic $(Get-Content $Matches[1].Trim() -Raw)" }).access_token }
        }
        return (Invoke-RestMethod -Uri "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$([uri]::EscapeDataString($Resource))$(if ($ClientId) { "&client_id=$ClientId" })" -Headers @{ Metadata = 'true' }).access_token
    }
    if (-not ($ClientId -and $CertificateThumbprint)) { throw 'use -ManagedIdentity, or -ClientId + -CertificateThumbprint (an app registration with a certificate - never a secret)' }
    $cert = @(Get-ChildItem Cert:\CurrentUser\My, Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object Thumbprint -eq $CertificateThumbprint.ToUpperInvariant())[0]
    if (-not $cert) { throw "certificate $CertificateThumbprint not found in CurrentUser\My or LocalMachine\My" }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $h = ConvertTo-SitB64Url ([Text.Encoding]::UTF8.GetBytes((@{ alg = 'RS256'; typ = 'JWT'; x5t = (ConvertTo-SitB64Url $cert.GetCertHash()) } | ConvertTo-Json -Compress)))
    $c = ConvertTo-SitB64Url ([Text.Encoding]::UTF8.GetBytes((@{ aud = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"; iss = $ClientId; sub = $ClientId; jti = [guid]::NewGuid().ToString(); nbf = $now - 60; exp = $now + 600 } | ConvertTo-Json -Compress)))
    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
    $sig = ConvertTo-SitB64Url $rsa.SignData([Text.Encoding]::UTF8.GetBytes("$h.$c"), [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -ContentType 'application/x-www-form-urlencoded' -Body @{
        client_id = $ClientId; grant_type = 'client_credentials'; scope = "$Resource/.default"; client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'; client_assertion = "$h.$c.$sig" }).access_token
}

function Invoke-SitJobTrigger {
    <#
    .SYNOPSIS
      Start a ScheduleIT job from another system, unattended and securely.
    .DESCRIPTION
      Signs in as THIS caller's own identity - a managed identity (-ManagedIdentity: Azure VM, Arc, Container Apps,
      Functions...) or an app registration with a CERTIFICATE (-ClientId -CertificateThumbprint). Never a password or secret.
      ScheduleIT accepts it only when that identity (1) holds the 'ScheduleIT.Trigger' app role on the ScheduleIT app
      registration and (2) is on THIS job's allow-list (portal: job > Rules > Remote trigger, read-only while off). It can only start the
      existing job with its approved script; 1 trigger per job per minute; recorded as 'remote:<name>'.
      OFF since 1.2.23 (owner 2026-12-05): the remote trigger is off at every installation and answers 404 - this command
      then says so. A replacement based on a queue is being designed.
    .EXAMPLE
      Invoke-SitJobTrigger -Portal https://<portal> -JobId nightly-export -ManagedIdentity -Wait
      Invoke-SitJobTrigger -Portal https://<portal> -JobId nightly-export -ClientId <app id> -CertificateThumbprint <thumbprint> -Reason 'after deploy'
    #>
    [CmdletBinding(DefaultParameterSetName = 'MI')]
    param(
        [Parameter(Mandatory)][string]$JobId, [string]$Reason = '',
        [Parameter(ParameterSetName = 'MI', Mandatory)][switch]$ManagedIdentity, [Parameter(ParameterSetName = 'MI')][string]$ManagedIdentityClientId,
        [Parameter(ParameterSetName = 'Cert', Mandatory)][string]$ClientId, [Parameter(ParameterSetName = 'Cert', Mandatory)][string]$CertificateThumbprint,
        [switch]$Wait, [int]$TimeoutMinutes = 120, [string]$Portal = $script:Sit.Portal
    )
    if (-not $Portal) { throw 'give -Portal https://<your ScheduleIT portal>' }
    $ids = Resolve-SitPortal $Portal.TrimEnd('/'); $script:Sit.TenantId = $ids.TenantId
    $resource = "api://$($ids.ClientId)"
    $tok = if ($ManagedIdentity) { Get-SitAppToken -Resource $resource -ManagedIdentity -ClientId $ManagedIdentityClientId } else { Get-SitAppToken -Resource $resource -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint }
    $h = @{ Authorization = "Bearer $tok"; 'X-Requested-With' = 'XMLHttpRequest' }
    $r = $null
    for ($i = 1; $i -le 6; $i++) {
        $r = Invoke-WebRequest -Method Post -Uri "$($Portal.TrimEnd('/'))/api/trigger" -Headers $h -ContentType 'application/json' -Body (@{ jobId = $JobId; reason = $Reason } | ConvertTo-Json) -SkipHttpErrorCheck
        if ([int]$r.StatusCode -notin 502, 503, 504) { break }; Start-Sleep 5   # the portal scales to zero
    }
    $d = try { $r.Content | ConvertFrom-Json } catch { $null }
    if ([int]$r.StatusCode -eq 404) { throw 'the remote trigger is off at this installation (owner decision 2026-12-05; a queue-based replacement is being designed) - the job was not started' }
    if ([int]$r.StatusCode -ne 202) { throw "ScheduleIT refused the trigger (HTTP $([int]$r.StatusCode)): $($d.error)" }
    Write-Host "queued $JobId as $($d.triggeredBy)" -ForegroundColor Green
    if (-not $Wait) { return $d }
    $hostName, $rk = $d.queued -split '\|', 2
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep 10
        $s = Invoke-RestMethod -Uri "$($Portal.TrimEnd('/'))/api/trigger/$hostName/$rk" -Headers $h
        if ($s.command -eq 'Rejected') { throw "the ScheduleIT agent rejected it: $($s.result)" }
        if ($s.run -and $s.run.status -ne 'Running') {
            Write-Host "$JobId -> $($s.run.status) (exit $($s.run.exitCode), $($s.run.durationSec) s)" -ForegroundColor $(if ($s.run.status -eq 'Succeeded') { 'Green' } else { 'Red' })
            return $s.run
        }
    }
    throw "$JobId did not finish within $TimeoutMinutes minutes"
}

# ---- rules, maintenance --------------------------------------------------------------------------------------------
function Set-SitJobPolicy {
    <# Set one part of a job's rules: -Retry @{count=2;delayMinutes=5} | -Chain @{onSuccess=@('x')} | -Calendar @{holidays='dk'}
       | -Parameters @(@{name='Mode';values=@('full','delta')}) | -Alerts @{to=@('a@b');quietFrom='22:00';quietTo='06:00'} | -Secrets @(@{vault='kv';name='s';env='MY_SECRET'}) #>
    param([Parameter(Mandatory)][string[]]$Id, [hashtable]$Retry, [hashtable]$Chain, [hashtable]$Calendar, [object[]]$Parameters, [hashtable]$Alerts, [object[]]$Secrets, [string[]]$Clear)
    $p = @{}
    if ($Retry) { $p.retry = $Retry }; if ($Chain) { $p.chain = $Chain }; if ($Calendar) { $p.calendar = $Calendar }
    if ($Parameters) { $p.params = $Parameters }; if ($Alerts) { $p.alerts = $Alerts }; if ($Secrets) { $p.secrets = $Secrets }
    foreach ($k in $Clear) { $p[$k] = $null }
    Send-SitCommand edit $Id @{ op = 'set-policy'; policy = $p }
}
function Set-SitJobTrigger { param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Allow) Send-SitCommand edit @($Id) @{ op = 'set-triggers'; triggers = $Allow } }
function Add-SitMaintenance {
    <# e.g. Add-SitMaintenance -Scope group -Name BACKUP -From '2026-11-22 20:00' -To '2026-11-22 23:00' -Reason 'patching'  (times = this PC's local time) #>
    param([ValidateSet('all', 'group', 'host')][string]$Scope = 'all', [string]$Name = '', [Parameter(Mandatory)][datetime]$From, [Parameter(Mandatory)][datetime]$To, [string]$Reason = '')
    Send-SitCommand edit @('-') @{ op = 'set-maintenance'; window = @{ scope = $Scope; name = $Name; fromUtc = $From.ToUniversalTime().ToString('o'); toUtc = $To.ToUniversalTime().ToString('o'); reason = $Reason } }
}
function Remove-SitMaintenance { param([Parameter(Mandatory)][string]$WindowId) Send-SitCommand edit @('-') @{ op = 'set-maintenance'; removeId = $WindowId } }

# ---- servers ------------------------------------------------------------------------------------------------------
function Get-SitServer { Invoke-SitApi '/api/hosts' | Select-Object @{ n = 'Server'; e = { $_.RowKey } }, State, Kind, PrincipalId, AddedBy, ChangedBy, ChangedUtc }
function New-SitServer {
    <# Creates a one-time enrollment code (60 min) for a new server (Azure VM or Arc). Run the returned command ON that server. #>
    param([Parameter(Mandatory)][string]$Name)
    $r = Invoke-SitApi '/api/hosts' -Method POST -Body @{ name = $Name }
    Write-Host "Code for $($r.name) (valid until $($r.expiresUtc)). On $($r.name), with Install-SitAgent.ps1 from the portal or invardia.com/support/sit, run:" -ForegroundColor Green
    Write-Host "  $($r.command)"
    $r
}
function Suspend-SitServer { param([Parameter(Mandatory)][string]$Name) Invoke-SitApi "/api/hosts/$Name/pause" -Method POST -Body @{} }
function Resume-SitServer { param([Parameter(Mandatory)][string]$Name) Invoke-SitApi "/api/hosts/$Name/resume" -Method POST -Body @{} }
function Remove-SitServer { [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')] param([Parameter(Mandatory)][string]$Name, [switch]$Force) if ($PSCmdlet.ShouldProcess($Name, 'remove ScheduleIT')) { Invoke-SitApi "/api/hosts/$Name/$(if ($Force) { 'force-remove' } else { 'remove' })" -Method POST -Body @{} } }
function Get-SitAgent { (Get-SitState).agents | Select-Object @{ n = 'Host'; e = { $_.RowKey } }, HeartbeatUtc, AgentVersion, JobListVersion, LastError }
function ConvertFrom-SitAuditPage {
    # /api/audit's answer { rows, total, page, size, ... } (the Audit view's rows: TsUtc, Actor, Action, Target, Outcome,
    # Details, Reason, ...) -> the rows as the cmdlet prints them; anything else (an older portal's plain list) is read as rows
    param($Answer)
    $rows = if ($Answer -and $Answer.PSObject.Properties['rows']) { @($Answer.rows) } else { @($Answer | Where-Object { $_ }) }
    $rows | ForEach-Object {
        $p = $_.PSObject.Properties
        [pscustomobject]@{
            TsUtc = $(if ($p['TsUtc']) { $_.TsUtc } elseif ($p['AtUtc']) { $_.AtUtc } else { $null })
            Actor = $(if ($p['Actor']) { $_.Actor } elseif ($p['Who']) { $_.Who } else { '' })
            Action = $(if ($p['Action']) { $_.Action } else { '' }); Target = $(if ($p['Target']) { $_.Target } else { '' })
            Outcome = $(if ($p['Outcome']) { $_.Outcome } else { '' })
            Details = $(if ($p['Details']) { $_.Details } elseif ($p['What']) { $_.What } else { '' }); Reason = $(if ($p['Reason']) { $_.Reason } else { '' })
        }
    }
}
function Get-SitAudit {
    # the audit trail, newest first (SuperAdmin): every page of /api/audit (500 rows a page) up to -Max rows; -Search = the
    # view's free text, -Category / -Outcome its filters
    param([ValidateRange(0, 120)][int]$Months = 1, [string]$Search, [string]$Category, [ValidateSet('', 'ok', 'error', 'refused', 'held')][string]$Outcome = '', [ValidateRange(1, 100000)][int]$Max = 2000)
    $q = "months=$Months&size=500"
    if ($Search) { $q += "&q=$([uri]::EscapeDataString($Search))" }
    if ($Category) { $q += "&category=$([uri]::EscapeDataString($Category))" }
    if ($Outcome) { $q += "&outcome=$Outcome" }
    $out = [System.Collections.Generic.List[object]]::new()
    for ($page = 1; $out.Count -lt $Max; $page++) {
        $a = Invoke-SitApi "/api/audit?$q&page=$page"
        $rows = @(ConvertFrom-SitAuditPage $a)
        foreach ($r in $rows) { if ($out.Count -lt $Max) { $out.Add($r) } }
        $total = if ($a -and $a.PSObject.Properties['total']) { [int]$a.total } else { $rows.Count }
        if (-not $rows.Count -or $out.Count -ge $total -or -not ($a -and $a.PSObject.Properties['rows'])) { break }
    }
    $out | Sort-Object TsUtc -Descending
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Host 'Dot-source this file to load the ScheduleIT cmdlets:  . .\ScheduleIT.ps1   then   Connect-ScheduleIT' -ForegroundColor Yellow
}
