#Requires -Version 7.2
<#
  Invoke-SitSupportQuery.ps1 -- caj-sit-support-query (framework PRIVATE-SUPPORT-READ-1 v2; lane l44a). The image's OWN
  command (/app/runner/Invoke-SitSupportQuery.ps1): never released code, never an argument from outside.
  Trigger: an azure-queue scale rule on the job's OWN queue sit-support-query (EPS finding S4: no ARM start, so no start
  override can replace this script); the Invardia Support app holds only Message Sender on that queue.
  One run = ONE request message, taken and deleted first, its body { envelopeB64, signature, keyId } handed to the SHARED
  helper (src/ScheduleIT.Common/vendor/support-query/SupportQuery.ps1, 1.0.0, byte for byte) - this script verifies NOTHING
  itself: the helper checks the signature (its pinned support-request key; 1.0.0 pins none, so it refuses every request
  'keyId' until 1.0.x), schema, scope, expiry, the query in the signed pack, the params, the consent, the nonce (the
  journal), the job-start re-check and the view hashes, runs the one query and returns the outcome; Send-SupportQueryOutcome
  posts it to Invardia with this job's managed-identity token. No secret, no install key, no SAS.
  What this job trusts (point 10): the pack's SHA-256 is the BUILD-TIME literal below (tools/Update-SitSupportQueryPack.ps1
  writes it; tests/ScheduleIT.SupportQuery.Tests.ps1 recomputes it), never computed here; the install values (product,
  environment, install, job name, reader), the Support app's audience and the read identity's client id come from the
  install's OWN stored state (sitsupportread.SupportQueryInstall, written by deploy/Deploy-SitSql.ps1), the consent level
  from the customer's recorded support level (sitsupport.usp_SupportLevel); the result address is the literal below.
  Hard stop: 120 s from the start (inline); an export query (none in pack 1) gets 880 s, inside the job's 900 s limit.
  Environment (the deploy's, no override path): SIT_STORAGE, SIT_SUPPORT_QUERY_QUEUE, SIT_SQL, AZURE_CLIENT_ID.
#>
param([switch]$Library)

# ---- the build-time literals (tools/Update-SitSupportQueryPack.ps1) ------------------------------------------------------
$script:SitSupportQueryPackSha256 = '1d36e0e8fefcaf61e35422d03391b7326c1edcde0cb13e56b1959f9bd565c397'
$script:SitSupportQueryBaseUrl = 'https://invardia.com'
$script:SitSupportQueryQueueName = 'sit-support-query'
$script:SitSupportQueryInlineSec = 120
$script:SitSupportQueryExportSec = 880
$script:SitSupportQueryMaxMessage = 65536   # an Azure queue message is at most 64 KB

function ConvertTo-SitSupportQueryConsent {
    <# Pure. The customer's recorded support level (SUPPORT-ACCESS-1, sitsupport.support_consent: none / read / troubleshoot /
       setup) -> the helper's consent level (off / metadata / troubleshoot). Anything else, or not read = $null (the helper
       then refuses 'consent'). #>
    param([AllowNull()][AllowEmptyString()][string]$Level)
    switch -CaseSensitive ("$Level".Trim()) { 'none' { 'off' } 'read' { 'metadata' } 'troubleshoot' { 'troubleshoot' } 'setup' { 'troubleshoot' } default { $null } }
}

function Get-SitSupportQueryRequestText {
    <# Pure. The queue message's body -> the request JSON text, or $null: plain JSON, or base64 of it (a queue client's
       encoding); over 64 KB, or neither = $null (the helper then refuses it; nothing is read). #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $t = "$Text".Trim()
    if (-not $t -or $t.Length -gt $script:SitSupportQueryMaxMessage) { return $null }
    if ($t.StartsWith('{')) { return $t }
    try { $d = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($t)).Trim() } catch { return $null }
    if ($d.StartsWith('{') -and $d.Length -le $script:SitSupportQueryMaxMessage) { return $d }
    $null
}

function Get-SitSupportQueryTimeoutSec {
    <# Pure. The hard stop of this run: 120 s, or 880 s when the (not yet verified) request names a pack query marked
       export - a forged request is refused at once anyway, so it can only ever lengthen a refusal. #>
    param([AllowNull()][AllowEmptyString()][string]$RequestText, [AllowNull()]$Pack)
    try {
        $envl = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String("$(($RequestText | ConvertFrom-Json).envelopeB64)")) | ConvertFrom-Json
        $q = @(@($Pack.queries) | Where-Object { "$($_.name)" -ceq "$($envl.query)" })[0]
        if ($q -and $q.export -eq $true) { return $script:SitSupportQueryExportSec }
    } catch { }
    $script:SitSupportQueryInlineSec
}

function Get-SitSupportQuerySqlTarget {
    <# Pure. SIT_SQL ('<server>.database.windows.net/sqldb-sit') -> @{ Server; Database }; anything else is refused. #>
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ("$Value" -cnotmatch '^([a-z0-9][a-z0-9-]{0,62}\.database\.windows\.net)/(sqldb-sit)$') { throw "support-query: SIT_SQL is not '<server>.database.windows.net/sqldb-sit'" }
    @{ Server = $Matches[1]; Database = $Matches[2] }
}

function Start-SitSupportQueryHardStop {
    <# The run's own hard stop (PRIVATE-SUPPORT-READ-1 point 1): a .NET timer whose callback is compiled C# - it ends the
       process with exit 124 at -Seconds, also while a SQL read or an HTTP call waits. Returns the timer (Dispose cancels). #>
    param([Parameter(Mandatory)][int]$Seconds)
    if (-not ('SitSupportQueryHardStop' -as [type])) {
        Add-Type -TypeDefinition @"
public static class SitSupportQueryHardStop {
    public static System.Threading.Timer Arm(long dueMs) {
        return new System.Threading.Timer(_ => {
            System.Console.Out.WriteLine("[" + System.DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss") + "] [ERROR] HARD STOP: the support query outlasted its time - the process ends now (exit 124)");
            System.Console.Out.Flush();
            System.Environment.Exit(124);
        }, null, dueMs, System.Threading.Timeout.Infinite);
    }
}
"@
    }
    [SitSupportQueryHardStop]::Arm([long]$Seconds * 1000)
}

function Find-SitSupportQueryPath {
    # the image's layout (/app/runner + /app/ScheduleIT.Common) or the repo's (cloud/runner + src/ScheduleIT.Common)
    param([Parameter(Mandatory)][string[]]$Candidates)
    foreach ($c in $Candidates) { if (Test-Path -LiteralPath $c) { return (Resolve-Path -LiteralPath $c).Path } }
    throw "support-query: none of $($Candidates -join ', ') exists"
}

$script:SitSupportQueryRoot = Split-Path -Parent $PSScriptRoot
$script:SitSupportQueryHelper = Find-SitSupportQueryPath @((Join-Path $script:SitSupportQueryRoot 'ScheduleIT.Common/vendor/support-query/SupportQuery.ps1'), (Join-Path $script:SitSupportQueryRoot '../src/ScheduleIT.Common/vendor/support-query/SupportQuery.ps1'))
$script:SitSupportQueryPackPath = Join-Path $PSScriptRoot 'support-query/sit-support-query-pack.json'
. $script:SitSupportQueryHelper
if ($Library) { return }

# ======================================================================================================== the run
$ErrorActionPreference = 'Stop'
$hardStop = Start-SitSupportQueryHardStop -Seconds $script:SitSupportQueryInlineSec   # before anything else
function Say([string]$Text, [string]$Level = 'INFO') { Write-Host "[$([datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss'))] [$Level] $Text" }
$seam = $null
try {
    $modRoot = Split-Path -Parent (Split-Path -Parent $script:SitSupportQueryHelper)   # .../ScheduleIT.Common
    Import-Module (Join-Path $modRoot 'ScheduleIT.Common.psm1') -Force
    Import-Module (Join-Path (Split-Path -Parent $modRoot) 'ScheduleIT/ScheduleIT.psm1') -Force
    if ("$env:SIT_SUPPORT_QUERY_QUEUE" -cne $script:SitSupportQueryQueueName) { throw "caj-sit-support-query reads only the queue $script:SitSupportQueryQueueName" }
    $auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID

    # 1. ONE request, removed before it is handled (a request is never handled twice; the journal's nonce is the proof)
    $m = Receive-SitQueueMessage -Account $env:SIT_STORAGE -Queue $script:SitSupportQueryQueueName -VisibilitySec 900 -Auth $auth
    if (-not $m) { Say 'no support read request waiting' 'OK'; exit 0 }
    Remove-SitQueueMessage -Account $env:SIT_STORAGE -Queue $script:SitSupportQueryQueueName -Message $m -Auth $auth
    $reqText = Get-SitSupportQueryRequestText -Text $m.Text
    if ($null -eq $reqText) { Say "message $($m.MessageId): not a request (empty, over 64 KB, or not JSON) - nothing read, nothing posted (no requestId to answer)" 'ERROR'; exit 1 }

    # 2. the hard stop for this request's mode (the pack decides; pack 1 has no export query)
    $packObj = try { Get-Content -LiteralPath $script:SitSupportQueryPackPath -Raw | ConvertFrom-Json } catch { $null }
    $limit = Get-SitSupportQueryTimeoutSec -RequestText $reqText -Pack $packObj
    if ($limit -ne $script:SitSupportQueryInlineSec) { $hardStop.Dispose(); $hardStop = Start-SitSupportQueryHardStop -Seconds $limit }

    # 3. the database as the read identity (its token from the job's managed identity)
    $sqlT = Get-SitSupportQuerySqlTarget -Value $env:SIT_SQL
    $sqlTok = Get-SupportQueryManagedIdentityToken -Audience 'https://database.windows.net/' -ClientId "$env:AZURE_CLIENT_ID"
    $seam = New-SupportQuerySqlSession -ConnectionString "Server=tcp:$($sqlT.Server),1433;Database=$($sqlT.Database);Encrypt=True;TrustServerCertificate=False;Connect Timeout=30" -AccessToken $sqlTok

    # 4. the install's OWN stored values + the customer's recorded level (never from the message)
    $rows = Invoke-SupportQueryRows -Sql $seam -Kind 'Install' -Text 'SELECT Product, EnvironmentId, InstallId, JobName, ReaderPrincipal, CONVERT(nvarchar(36), ReaderClientId) AS ReaderClientId, Audience FROM sitsupportread.SupportQueryInstall;' -Parameters @()
    $row = if (@($rows).Count -eq 1) { $rows[0] } else { $null }
    $level = try { $lv = Invoke-SupportQueryRows -Sql $seam -Kind 'Level' -Text 'EXEC sitsupport.usp_SupportLevel;' -Parameters @(); if (@($lv).Count) { "$($lv[0].level)" } else { '' } } catch { '' }
    $install = @{ product = "$($row.Product)"; environmentId = "$($row.EnvironmentId)"; installId = "$($row.InstallId)"; jobName = "$($row.JobName)"
        baseSchema = 'sit'; readerPrincipal = "$($row.ReaderPrincipal)" }

    # 5. the helper does everything else - and never throws (every failure is a refusal)
    $out = Invoke-SupportQueryRequest -Request $reqText -Install $install -PackPath $script:SitSupportQueryPackPath -PackSha256 $script:SitSupportQueryPackSha256 `
        -ConsentLevel (ConvertTo-SitSupportQueryConsent $level) -Sql $seam -WorkDirectory ([IO.Path]::GetTempPath())
    Say "request $($out.RequestId): $(if ($out.Refused) { "refused '$($out.Refused)' (trusted $($out.Trusted)) - $($out.Reason)" } else { "$($out.Mode) result ready" })" $(if ($out.Refused) { 'WARN' } else { 'OK' })

    # 6. posted with the read identity's token for the Invardia Support app's audience (both from the stored values)
    if (-not $row -or "$($row.Audience)" -eq '' -or "$($row.ReaderClientId)" -notmatch '^[0-9a-fA-F-]{36}$') { Say 'the install record (sitsupportread.SupportQueryInstall) is missing - nothing can be posted; run the installer again' 'ERROR'; exit 1 }
    $tok = Get-SupportQueryManagedIdentityToken -Audience "$($row.Audience)" -ClientId "$($row.ReaderClientId)"
    $n = Send-SupportQueryOutcome -Outcome $out -Product 'sit' -Token $tok -BaseUrl $script:SitSupportQueryBaseUrl
    Say "request $($out.RequestId): $n call(s) posted to Invardia" 'OK'
    exit 0
} catch {
    # the error type only - never a message that could carry row values
    Say "support query stopped: $($_.Exception.GetType().Name)" 'ERROR'
    exit 1
} finally {
    if ($seam) { try { & $seam @{ Op = 'Close' } } catch { } }
}
