# Install-SitAgent.ps1 - installs the ScheduleIT agent on a server and enrolls it
# Version: 1.1.9 (2026-12-11)
# Latest:  https://invardia.com/support/sit/Install-SitAgent.ps1
#Requires -Version 7.5
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Installs the ScheduleIT agent on this server and enrolls it (Azure VM or Azure Arc-enabled server).

.DESCRIPTION
  1. Get a one-time code: ScheduleIT portal > Agents > Add server (SuperAdmin). It shows this command with the code.
  2. Run it here, in an elevated PowerShell 7.5+:
       pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-SitAgent.ps1 -Portal https://<portal> -Name <server> -Code <code>
  What it does - no secret is created or stored anywhere:
    * finds THIS server's own managed identity (Azure VM system-assigned, or Azure Arc) and proves it with a token
    * signs YOU in through the browser (a SuperAdmin; Conditional Access applies) and enrolls the server with the code
    * downloads the agent package to C:\Program Files\ScheduleIT: the Invardia-signed release (the signature checked with
      Invardia's update key built into this script, then the archive's SHA-256; the agent from inside the archive).
      An unsigned package is refused unless -AllowUnsigned (an install from before the signed channel). A Community
      release is the public source tree: the agent is built from its files by the tree's own code, after those checks.
    * creates C:\ProgramData\ScheduleIT (SYSTEM + Administrators only) and the job folder(s) jobs may run from
    * waits until ScheduleIT has granted this server its access (caj-sit-updater), then starts the agent task
  -Channel canary (Invardia's internal test server only): this server takes every agent release FIRST, from its own
  release pointer; the other servers get it once the canary has checked in on it. Default: stable.
  Self-contained: no PowerShell modules, REST only. Latest: https://invardia.com/support/sit/Install-SitAgent.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Portal,
    [Parameter(Mandatory)][string]$Code,
    [string]$Name = $env:COMPUTERNAME.ToLowerInvariant(),
    [string[]]$AllowedRoots = @('C:\ScheduleIT\Jobs'),
    [string]$InstallRoot = (Join-Path $env:ProgramFiles 'ScheduleIT'),
    # 'canary': an internal test server that takes every agent release FIRST (releases/latest-canary.json); a normal
    # release goes to the other servers only after the canary checked in on it (owner 2026-11-29)
    [ValidateSet('stable', 'canary')][string]$Channel = 'stable',
    # take an UNSIGNED agent package (an install from before Invardia's signed channel only); otherwise refused
    [switch]$AllowUnsigned
)
$ErrorActionPreference = 'Stop'
$Portal = $Portal.TrimEnd('/'); $Name = $Name.ToLowerInvariant()
# the portal's command passes the script folders as ONE comma-separated value (pwsh -File cannot pass a list)
$AllowedRoots = @($AllowedRoots | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().TrimEnd('\') } | Where-Object { $_ })
if (-not $AllowedRoots) { $AllowedRoots = @('C:\ScheduleIT\Jobs') }
# nothing tenant-specific in this file: the portal sits behind Microsoft's sign-in, whose redirect names the tenant and
# the ScheduleIT app's client id - read them from there
$TenantId = $null; $ClientId = $null
for ($i = 1; $i -le 4 -and -not $ClientId; $i++) {
    $rr = Invoke-WebRequest -Uri "$Portal/" -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction SilentlyContinue
    $loc = "$($rr.Headers.Location)"
    if ($loc -match 'login\.microsoftonline\.com/([0-9a-fA-F-]{36})/oauth2/v2\.0/authorize' ) { $TenantId = $Matches[1]; if ($loc -match '[?&]client_id=([0-9a-fA-F-]{36})') { $ClientId = $Matches[1] } }
    if (-not $ClientId) { Start-Sleep 5 }   # the portal scales to zero
}
if (-not $ClientId) { throw "$Portal does not look like a ScheduleIT portal (no Entra sign-in redirect)" }
if ($Name -ne $env:COMPUTERNAME.ToLowerInvariant()) { throw "-Name '$Name' must be this server's computer name ($($env:COMPUTERNAME.ToLowerInvariant())) - the agent reports under that name" }
function Step([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function B64Url([byte[]]$b) { [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }

# ---- a Community release is the public source tree (1.1.7, l31 2026-12-07) -------------------------------------------
# The signed archive the portal serves is Invardia's package (agent-<v>.zip inside) - or, a Community release, the public
# source tree. Then the agent part is built from the tree's files by the VERIFIED tree's own
# ScheduleIT.Common (ConvertFrom-SitPublicTree, 1.2.31+), after the signature, SHA-256 and size checks. Still one file
# without modules.
function Get-SitAgentTreeRoot {
    # the folder of the expanded archive that holds the tree: its root, or its one top folder; $null when neither has VERSION
    param([Parameter(Mandatory)][string]$Dir)
    if (Test-Path -LiteralPath (Join-Path $Dir 'VERSION') -PathType Leaf) { return $Dir }
    $top = @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)
    if ($top.Count -eq 1 -and $top[0].PSIsContainer -and (Test-Path -LiteralPath (Join-Path $top[0].FullName 'VERSION') -PathType Leaf)) { return $top[0].FullName }
    $null
}
function Get-SitAgentTreeRefusal {
    # is -Root ScheduleIT's public source tree of the SIGNED -Version (reads files only)? -> $null, or why not in plain words
    # (the same rule as the installer's Get-SitInstallTreeRefusal and the release's Get-SitPublicTreeRefusal)
    param([AllowEmptyString()][AllowNull()][string]$Root, [Parameter(Mandatory)][string]$Version)
    if (-not $Root -or -not (Test-Path -LiteralPath (Join-Path $Root 'VERSION') -PathType Leaf)) { return 'it has no VERSION file at its root' }
    $v = "$(Get-Content -LiteralPath (Join-Path $Root 'VERSION') -TotalCount 1)".Trim()
    if ($v -ne $Version) { return "its VERSION says '$v', not the signed $Version" }
    $cf = Join-Path $Root 'COMMIT'
    $c = if (Test-Path -LiteralPath $cf -PathType Leaf) { "$(Get-Content -LiteralPath $cf -TotalCount 1)".Trim() } else { '' }
    if ($c -notmatch '^[0-9a-f]{40}$') { return 'it names no source commit (COMMIT) - this Community release is older than the installer; it needs 1.2.31 or later' }
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'LICENSE') -PathType Leaf)) { return 'it has no LICENSE' }
    foreach ($d in 'src', 'cloud', 'deploy') { if (-not (Test-Path -LiteralPath (Join-Path $Root $d) -PathType Container)) { return "it has no $d folder" } }
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'src/ScheduleIT.Common/ScheduleIT.Common.psm1') -PathType Leaf)) { return 'it has no src/ScheduleIT.Common' }
    $null
}
# ---- the release archive's two layouts (1.1.8, ARCHIVE-READERS-BOTH; the same rules as ScheduleIT.Common's
# Get-SitZipEntryRefusal / Expand-SitZipSafe / Get-SitReleaseLayout - a test keeps them equal; this script stays one file) ----
function Get-SitAgentZipRefusal {
    # one zip entry name -> $null, or why it is refused: no name, a control character, a colon, rooted, or a '..' segment
    param([AllowEmptyString()][AllowNull()][string]$Name)
    if (-not $Name) { return 'an entry has no name' }
    $show = ($Name -replace '[\x00-\x1f]', '?')
    if ($Name -match '[\x00-\x1f]') { return "the entry '$show' has a control character" }
    if ($Name.Contains(':')) { return "the entry '$show' has a colon (a drive or a stream)" }
    if ($Name -match '^[\\/]') { return "the entry '$show' is an absolute path" }
    if (@($Name -split '[\\/]') -contains '..') { return "the entry '$show' climbs out of its folder ('..')" }
    $null
}
function Expand-SitAgentZip {
    <# Unpacks the zip -Path into -DestinationPath only when EVERY entry is a plain relative path and no name comes twice;
       each entry's full path is checked again to lie under the destination ('\' is a folder separator) #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$DestinationPath)
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.ZipFile
    $leaf = Split-Path -Leaf $Path
    $z = try { [IO.Compression.ZipFile]::OpenRead($Path) } catch { throw "$leaf is not a zip ($($_.Exception.InnerException.Message ?? $_.Exception.Message))" }
    try {
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($e in $z.Entries) {
            $why = Get-SitAgentZipRefusal $e.FullName
            if ($why) { throw "$leaf is refused: $why" }
            if (-not $seen.Add(($e.FullName -replace '\\', '/').TrimEnd('/'))) { throw "$leaf is refused: it names '$($e.FullName)' twice" }
        }
        New-Item -ItemType Directory -Force -Path $DestinationPath | Out-Null
        $sep = [IO.Path]::DirectorySeparatorChar
        $dest = [IO.Path]::GetFullPath($DestinationPath).TrimEnd('\', '/') + $sep
        $cmp = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        foreach ($e in $z.Entries) {
            $rel = $e.FullName -replace '\\', '/'
            $full = [IO.Path]::GetFullPath([IO.Path]::Combine($dest, ($rel -replace '/', $sep)))
            if (-not $full.StartsWith($dest, $cmp)) { throw "$leaf is refused: the entry '$($e.FullName)' lands outside $DestinationPath" }
            if ($rel.EndsWith('/')) { New-Item -ItemType Directory -Force -Path $full | Out-Null; continue }
            New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($full)) | Out-Null
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $full, $true)
        }
    } finally { $z.Dispose() }
}
function Get-SitAgentLayout {
    <# The layout of the expanded, VERIFIED archive (-Dir) of -Version, never a guess: 'nested' (cloud-<v>.zip AND
       agent-<v>.zip at the root, no release tree folder) or 'flat' (VERSION with src/, cloud/ or deploy/ at the root or in the
       one top folder, no part zip). Mixed, broken (one part, or a part of another version) and neither are refused in plain
       words. -> { Layout; Root } #>
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Version, [string]$Name = 'the release archive')
    $want = @("cloud-$Version.zip", "agent-$Version.zip")
    $parts = @(Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(cloud|agent)-.+\.zip$' } | ForEach-Object Name)
    $root = Get-SitAgentTreeRoot -Dir $Dir
    $treeAt = { param($d) $d -and @('src', 'cloud', 'deploy' | Where-Object { Test-Path -LiteralPath (Join-Path $d $_) -PathType Container }).Count -gt 0 }
    $tree = & $treeAt $root
    if ($parts.Count -and ($tree -or (& $treeAt $Dir))) { throw "$Name holds BOTH layouts ($($parts -join ', ') and a release tree) - a mixed archive is refused" }
    if ($tree) { return [pscustomobject]@{ Layout = 'flat'; Root = $root } }
    if (-not $parts.Count) { throw "$Name is neither layout: it has no cloud-$Version.zip and agent-$Version.zip (the zip of zips) and no release tree (VERSION with src/, cloud/, deploy/) - refused" }
    $other = @($parts | Where-Object { $_ -notin $want })
    if ($other.Count) { throw "$Name is a broken zip of zips: $($other -join ', ') is not a part of $Version - refused" }
    foreach ($w in $want) { if ($w -notin $parts) { throw "$Name is a broken zip of zips: it has no $w - refused" } }
    [pscustomobject]@{ Layout = 'nested'; Root = $Dir }
}
function Get-SitAgentPartZip {
    <# The agent part of the VERIFIED archive (-Expanded, unpacked), by its layout (1.1.8, ARCHIVE-READERS-BOTH; never a
       guess): agent-<v>.zip inside the zip of zips; a FLAT release tree (a Community release is the public source tree; a
       Pro release may be flat from the release after 1.2.37) gets ONLY its agent part built into <-WorkDir>\parts by the
       tree's own ScheduleIT.Common. Mixed, broken and neither stop, in plain words. -> the zip's path #>
    param([Parameter(Mandatory)][string]$Expanded, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$WorkDir)
    $lay = try { Get-SitAgentLayout -Dir $Expanded -Version $Version -Name 'the signed archive' } catch { throw "$($_.Exception.Message) - not installing" }
    if ($lay.Layout -eq 'nested') { return (Join-Path $Expanded "agent-$Version.zip") }
    $tree = $lay.Root
    $why = Get-SitAgentTreeRefusal -Root $tree -Version $Version
    if ($why) { throw "the signed $Kind archive is a flat release tree but not ScheduleIT's complete tree of $Version ($why) - not installing" }
    $Package = $tree; $out = Join-Path $WorkDir 'parts'
    & {
        Import-Module (Join-Path $Package 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
        $mod = @(Get-Module -Name ScheduleIT.Common) | Select-Object -Last 1
        if (-not ($mod -and $mod.ExportedCommands.ContainsKey('ConvertFrom-SitPublicTree'))) { throw "ScheduleIT Community $Version is a source tree its own code cannot build the agent from - this Community release is older than the installer; it needs 1.2.31 or later" }
        $null = ScheduleIT.Common\ConvertFrom-SitPublicTree -TreeDir $Package -OutDir $out -Version $Version -Part agent   # the release's own, by its module
    }
    Join-Path $out "agent-$Version.zip"
}
# ---- 1. this server's managed identity ----------------------------------------------------------------------------
Step 'Finding this server''s managed identity'
$kind = $null
try { $null = Invoke-RestMethod -Uri 'http://169.254.169.254/metadata/instance?api-version=2021-02-01' -Headers @{ Metadata = 'true' } -TimeoutSec 4; $kind = 'vm' } catch { }
if (-not $kind -and (Get-Service himds -ErrorAction SilentlyContinue)) { $kind = 'arc' }
if (-not $kind) { throw 'This server is neither an Azure VM nor Azure Arc-enabled. Onboard it to Azure Arc first (or enable the VM''s system-assigned identity), then run this again.' }
function Get-MiToken([string]$Resource) {
    if ($kind -eq 'vm') {
        return (Invoke-RestMethod -Uri "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$([uri]::EscapeDataString($Resource))" -Headers @{ Metadata = 'true' }).access_token
    }
    $ep = [Environment]::GetEnvironmentVariable('IDENTITY_ENDPOINT', 'Machine'); if (-not $ep) { $ep = 'http://localhost:40342/metadata/identity/oauth2/token' }
    $u = "$($ep)?api-version=2020-06-01&resource=$([uri]::EscapeDataString($Resource))"
    $first = Invoke-WebRequest -Uri $u -Headers @{ Metadata = 'true' } -SkipHttpErrorCheck
    if ("$($first.Headers['WWW-Authenticate'])" -notmatch 'realm=(.+)$') { throw 'Azure Arc identity endpoint did not answer as expected - is the Connected Machine agent healthy (azcmagent show)?' }
    $key = Get-Content -LiteralPath $Matches[1].Trim() -Raw
    (Invoke-RestMethod -Uri $u -Headers @{ Metadata = 'true'; Authorization = "Basic $key" }).access_token
}
$miToken = Get-MiToken 'https://management.azure.com/'
if (-not $miToken) { throw "The $kind managed identity gave no token - is a system-assigned identity enabled on this server?" }
Write-Host "    $kind managed identity found"

# ---- 2. you: browser sign-in (authorization code + PKCE on localhost) -----------------------------------------------
Step 'Signing you in (browser)'
$verifier = B64Url ([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
$challenge = B64Url ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($verifier)))
$state = [guid]::NewGuid().ToString('N')
$l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
$redirect = "http://localhost:$port"
$listener = [Net.HttpListener]::new(); $listener.Prefixes.Add("$redirect/"); $listener.Start()
$scope = "api://$ClientId/user_impersonation offline_access openid"
Start-Process ("https://login.microsoftonline.com/$TenantId/oauth2/v2.0/authorize?client_id=$ClientId&response_type=code&redirect_uri=$([uri]::EscapeDataString($redirect))&scope=$([uri]::EscapeDataString($scope))&state=$state&code_challenge=$challenge&code_challenge_method=S256&prompt=select_account")
try {
    $task = $listener.GetContextAsync(); if (-not $task.Wait([TimeSpan]::FromMinutes(5))) { throw 'sign-in timed out' }
    $ctx = $task.Result; $q = [Web.HttpUtility]::ParseQueryString($ctx.Request.Url.Query)
    $bytes = [Text.Encoding]::UTF8.GetBytes("<html><body style='font-family:Segoe UI'><h3>$(if ($q['code']) { 'Signed in - return to the installer.' } else { 'Sign-in failed.' })</h3></body></html>")
    $ctx.Response.ContentType = 'text/html'; $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close()
    if ($q['state'] -ne $state -or -not $q['code']) { throw "sign-in failed: $($q['error_description'])" }
    $tok = (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -ContentType 'application/x-www-form-urlencoded' -Body @{
        client_id = $ClientId; grant_type = 'authorization_code'; code = $q['code']; redirect_uri = $redirect; code_verifier = $verifier; scope = $scope }).access_token
} finally { $listener.Stop() }
$api = @{ Authorization = "Bearer $tok"; 'X-Requested-With' = 'XMLHttpRequest' }
function Call([string]$Path, [string]$Method = 'GET', $Body) {
    for ($i = 1; $i -le 6; $i++) {
        $p = @{ Uri = "$Portal$Path"; Method = $Method; Headers = $api; SkipHttpErrorCheck = $true }
        if ($Body) { $p.Body = ($Body | ConvertTo-Json -Compress); $p.ContentType = 'application/json' }
        $r = Invoke-WebRequest @p
        if ([int]$r.StatusCode -in 502, 503, 504) { Start-Sleep 5; continue }   # the portal scales to zero
        $d = try { $r.Content | ConvertFrom-Json } catch { $r.Content }
        if ([int]$r.StatusCode -ge 400) { throw "ScheduleIT: $(if ($d.error) { $d.error } else { "HTTP $([int]$r.StatusCode)" })" }
        return $d
    }
    throw 'the ScheduleIT portal did not answer'
}

# ---- 3. enroll ------------------------------------------------------------------------------------------------------
Step "Enrolling $Name"
$en = Call '/api/hosts/enroll' POST @{ name = $Name; code = $Code; kind = $kind; identityToken = $miToken }
Write-Host "    enrolled (identity $($en.principalId)); ScheduleIT is granting access..."

# ---- 4. agent package -----------------------------------------------------------------------------------------------
Step 'Downloading the agent package'
$tmp = Join-Path ([IO.Path]::GetTempPath()) "sit-install-$PID"
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue   # never a folder left by an earlier run with the same PID (1.1.7)
New-Item -ItemType Directory -Force $tmp | Out-Null
$zip = Join-Path $tmp 'agent.zip'
$r = Invoke-WebRequest -Uri "$Portal/api/agent/package$(if ($Channel -eq 'canary') { '?channel=canary' })" -Headers $api -OutFile $zip -PassThru
$ver = "$($r.Headers['X-Sit-Version'])"; $seq = $null
# a launcher says WHAT it downloaded and FROM WHERE (1.1.9): the address, the version and the archive's SHA-256 - printed
# once the hash is checked against a value NOT taken from the download (the signed manifest, or the published hash)
$dlFrom = "$Portal/api/agent/package$(if ($Channel -eq 'canary') { '?channel=canary' })"; $dlHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
if ("$($r.Headers['X-Sit-Format'])" -eq 'signed') {
    # an Invardia-signed release (1.1.4): the archive's manifest is checked with Invardia's update key PINNED here, then the
    # archive's SHA-256 and size, and the agent comes from INSIDE the archive - never from an unsigned file
    $pinned = @{ 'https://kv-invardia-gml64wkoe7np.vault.azure.net/keys/invardia-updates' = 'tLDrlMq1et3H3vIomcjokhFXfkkyaYVT2F-BByLGk8Pa7lrN7xd-53AbJ3keqv0ZZSQG_V0rKFxbt5b0m7YTNKbBUXvsgLLFQQbouDu-Am-8blzNBjIyDKoQKYKYaYfCbL3Tjdil7RD5pFNV6Qt3wW54jzhPEmyArr2xRjVUOg2WYQe9CpD_pd6-ww9dFlGQwtT_VJvLs0xcXsJkitfxe5tJ7PV8BUKoDpXJQNl6j2M6iqILxAujBxFB3_fGHEfooDJGWu1jkqp2mW2yXots_3ZtKUlnAmwANQNAsVWAxLq-8bLy6b3VTIvMMWw9JyZubBhU8OriW3OBKK6O2k5CV_-O5b0zf_TaQSr64Mq2VPtKkzY1weiFRlwDzEfq-aiLzr-HWx1tB43QEISNoBkrdhC-G9wjCQRgWSoINWbnL--2HOnwdivT9GRaJ38Mng9gqPdrPFfrv6t2ZIn6g5X9GOz_ua1Fi0WyfRJ1ICzzQgiivB0bBdlUtxfV89b0TXwIT9JynV7VYS9uv5H56IXpcuDaWzIueq6bVlWqk6p-cEMviDKMdaME3JW_Q-qNBCF1Q-cCAGl269KtFWQt2aLU2f50JkwW8h5slY1I05PXbJaX26n-Zu9pdrq-us3la8D1v_V9ehsR2s6Xj4cKZRZAURd5ut42R8h7EIe7K17KeZE' }
    $u64 = { param($t) $t = $t.Replace('-', '+').Replace('_', '/'); switch ($t.Length % 4) { 2 { $t += '==' } 3 { $t += '=' } }; [Convert]::FromBase64String($t) }
    $kid = "$($r.Headers['X-Sit-Key-Id'])"
    if (-not $pinned.ContainsKey($kid)) { throw "the package is signed with key '$kid', which is not Invardia's update key - not installing" }
    $mBytes = [Convert]::FromBase64String("$($r.Headers['X-Sit-Manifest'])")
    $rsa = [Security.Cryptography.RSA]::Create(); $pp = [Security.Cryptography.RSAParameters]::new(); $pp.Modulus = & $u64 $pinned[$kid]; $pp.Exponent = & $u64 'AQAB'; $rsa.ImportParameters($pp)
    if (-not $rsa.VerifyData($mBytes, [Convert]::FromBase64String("$($r.Headers['X-Sit-Signature'])"), [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)) { throw 'the package signature does not verify - not installing' }
    $m = [Text.Encoding]::UTF8.GetString($mBytes) | ConvertFrom-Json
    if ("$($m.product)" -ne 'scheduleit' -or "$($m.kind)" -notin 'code', 'community' -or "$($m.version)" -ne $ver) { throw "the signed manifest is $($m.product)/$($m.kind) $($m.version), not ScheduleIT $ver - not installing" }
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne "$($m.sha256)".ToUpperInvariant() -or ($m.size -and (Get-Item $zip).Length -ne [long]$m.size)) { throw 'the package is not the signed archive - not installing' }
    Expand-SitAgentZip -Path $zip -DestinationPath (Join-Path $tmp 'a')
    # the zip of zips carries agent-<v>.zip; a flat release tree gets it built (1.1.7 Community; 1.1.8 either kind)
    $zip = Get-SitAgentPartZip -Expanded (Join-Path $tmp 'a') -Version $ver -Kind "$($m.kind)" -WorkDir $tmp
    $want = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash; $seq = [long]$m.sequence
} else {
    # a release from before the signed channel: only with -AllowUnsigned (an install that has no signed release yet)
    if (-not $AllowUnsigned) { throw 'the portal offers an unsigned agent package - not installing. ScheduleIT releases are Invardia-signed; run with -AllowUnsigned only for an install that has no signed release yet' }
    $want = "$($r.Headers['X-Sit-Sha256'])".ToUpperInvariant()
    $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if (-not $want -or $got -ne $want) { throw "package hash $got is not the published $want - not installing" }
}
Write-Host "    downloaded the agent package $ver from $dlFrom - SHA-256 $dlHash $(if ($null -ne $seq) { '(the hash in Invardia''s signed manifest, checked with the update key built into this script)' } else { '(UNSIGNED, -AllowUnsigned: only the hash the portal published)' })"
Expand-SitAgentZip -Path $zip -DestinationPath $InstallRoot   # no entry outside the install folder (1.1.8)
Set-Content -LiteralPath (Join-Path $InstallRoot 'VERSION') -Value $ver
Set-Content -LiteralPath (Join-Path $InstallRoot 'PACKAGE.sha256') -Value $want   # the installed package, in the heartbeat (the canary gate compares it)
if ($null -ne $seq) { Set-Content -LiteralPath (Join-Path $InstallRoot 'SEQUENCE') -Value $seq; Set-Content -LiteralPath (Join-Path $InstallRoot 'RING') -Value "$($m.ring)" }   # the agent's sequence rule within this ring
Remove-Item $tmp -Recurse -Force
Write-Host "    agent $ver installed to $InstallRoot"

# ---- 5. data folders + config ---------------------------------------------------------------------------------------
Step 'Creating data folders and configuration'
$data = Join-Path $env:ProgramData 'ScheduleIT'
foreach ($d in 'config', 'runs', 'logs', 'queue', 'pending', 'state') { New-Item -ItemType Directory -Force -Path (Join-Path $data $d) | Out-Null }
& icacls.exe $data /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /Q | Out-Null
foreach ($r2 in $AllowedRoots) { if (-not (Test-Path $r2)) { New-Item -ItemType Directory -Force -Path $r2 | Out-Null; & icacls.exe $r2 /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null } }
@{ storageAccount = $en.storageAccount; allowedRoots = @($AllowedRoots + (Join-Path $InstallRoot 'jobs')); retentionDays = 90; installRoot = $InstallRoot; channel = $Channel } |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $data 'config\agent.json') -Encoding utf8
# the data store (Azure SQL since 2026-11-20): the same switch file every enrolled server has - no secret in it, readable by everyone
if ($en.PSObject.Properties['sql'] -and $en.sql) {
    $sf = Join-Path $data 'store.json'
    @{ sql = $en.sql; since = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath $sf -Encoding utf8
    & icacls.exe $sf /grant '*S-1-5-32-545:R' /Q | Out-Null
    Write-Host "    data store: $($en.sql)"
}
Write-Host "    jobs may run scripts from: $($AllowedRoots -join '; ')"

# ---- 6. wait for access, then start the agent -----------------------------------------------------------------------
Step 'Waiting for ScheduleIT to grant this server access (up to 5 minutes)'
$deadline = (Get-Date).AddMinutes(6); $st = ''
while ((Get-Date) -lt $deadline) { $h = @(Call '/api/hosts') | Where-Object RowKey -eq $Name; $st = "$($h.State)"; if ($st -eq 'Active') { break }; Start-Sleep 15 }
if ($st -ne 'Active') { Write-Warning "still '$st' - the agent starts anyway and connects once access is granted (role assignments can take a few minutes)" }
$pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
$agent = Join-Path $InstallRoot 'runner\Start-SitAgent.ps1'
$xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Author>ScheduleIT</Author><Description>ScheduleIT agent - outbound only; pulls the job list, runs commands, sends heartbeats, updates itself</Description></RegistrationInfo>
  <Triggers><BootTrigger><Enabled>true</Enabled><Delay>PT1M</Delay></BootTrigger>
    <CalendarTrigger><Repetition><Interval>PT5M</Interval><Duration>P1D</Duration><StopAtDurationEnd>false</StopAtDurationEnd></Repetition><StartBoundary>2026-01-01T00:00:00</StartBoundary><Enabled>true</Enabled><ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay></CalendarTrigger></Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable><AllowStartOnDemand>true</AllowStartOnDemand><Enabled>true</Enabled><ExecutionTimeLimit>PT0S</ExecutionTimeLimit><Priority>7</Priority>
    <RestartOnFailure><Interval>PT1M</Interval><Count>999</Count></RestartOnFailure></Settings>
  <Actions Context="Author"><Exec><Command>$pwsh</Command><Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$agent"</Arguments></Exec></Actions>
</Task>
"@
Register-ScheduledTask -TaskPath '\ScheduleIT\System\' -TaskName 'Agent' -Xml $xml -Force | Out-Null
Start-ScheduledTask -TaskPath '\ScheduleIT\System\' -TaskName 'Agent'
Step "Done. $Name appears under Agents in the portal within a minute."
if ($kind -eq 'arc') { Write-Host '    Arc note: a job that runs as a gMSA needs that gMSA in the local group "Hybrid agent extension applications" to report live logs.' -ForegroundColor Yellow }
