#Requires -Version 7.2
<#
  ScheduleIT.PackageCli.ps1 -- the `scheduleit package ...` verbs (ADMIN-UX-1 phase 4, owner-approved 2026-12-01: "from a
  script to a schedule; developer features"). Dot-sourced by src/cli/scheduleit.ps1; functions only, nothing runs on load.

  A developer tool for THEIR OWN workstation: none of these verbs needs the storage account or the job list.
    package new <id> [-Template job|library|graph-report|ad-read] [-Out <folder>]   a new package folder from a template
    package check <folder> [-Prefix Ctso]          rehash the files into sit-package.json, then the package check (pure)
    package run <folder> -Values values.json [-Param k=v] [-DryRun] [-Library <folder>]
                                                   run it exactly like the runner's bootstrap (ConstrainedLanguage, the
                                                   run's values file, the dry-run switch) with YOUR identity
    package push <folder> -Portal https://<portal> browser sign-in, then save it as a new version (Pending, checked,
                                                   approved by a second person like any other version)
    package convert <files> -Out <folder> [-Library <folder>]   a draft package from a legacy script (CONVERT.md)
#>

function Get-SitCliTemplates { @('job', 'library', 'graph-report', 'ad-read') }
function Get-SitCliList($Value) { @($Value | Where-Object { $null -ne $_ }) }   # an absent list is empty, never one $null
function ConvertFrom-SitCliJson([string]$Text) {
    # dates stay strings (ConvertFrom-Json would turn an ISO date into a DateTime and write it back by the machine's zone)
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { ConvertFrom-Json -InputObject $Text -AsHashtable -DateKind String } else { ConvertFrom-Json -InputObject $Text -AsHashtable }
}

function Resolve-SitPackageCliArgs {
    <#
    .SYNOPSIS
    Checks a `scheduleit package` command line (pure): returns @{ Verb; Target[]; ... } or throws with the usage.
    .EXAMPLE
    Resolve-SitPackageCliArgs -Verb new -Target my-report -Template graph-report
    #>
    param([string]$Verb, [string[]]$Target = @(), [string]$Template = 'job', [string]$Values, [string[]]$Param = @(), [string]$Out, [string]$Portal)
    $t = @($Target | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $Template) { $Template = 'job' }
    $usage = @{
        new     = 'scheduleit package new <id> [-Template job|library|graph-report|ad-read] [-Out <folder>]'
        check   = 'scheduleit package check <folder> [-Prefix <your function prefix>]'
        run     = 'scheduleit package run <folder> -Values values.json [-Param name=value] [-DryRun] [-Library <folder>]'
        push    = 'scheduleit package push <folder> -Portal https://<your ScheduleIT portal>'
        convert = 'scheduleit package convert <script.ps1[,functions.ps1] | job.zip> -Out <folder> [-Library <folder>]'
    }
    if ($Verb -notin $usage.Keys) { throw "package verbs: new, check, run, push, convert`n  $(($usage.Values | Sort-Object) -join "`n  ")" }
    $u = $usage[$Verb]
    switch ($Verb) {
        'new' {
            if ($t.Count -ne 1 -or $t[0] -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw "the package id: 2-63 lower-case letters, digits or dashes`n  $u" }
            if ($Template -notin (Get-SitCliTemplates)) { throw "-Template is one of $((Get-SitCliTemplates) -join ', ')`n  $u" }
        }
        { $_ -in 'check', 'run', 'push' } { if ($t.Count -ne 1) { throw "name ONE package folder`n  $u" } }
        'run' {
            if (-not $Values) { throw "-Values <values.json> is required (the variables' values; {} when it declares none)`n  $u" }
            foreach ($p in $Param) { if ("$p" -notmatch '^[A-Za-z][A-Za-z0-9_]{0,31}=') { throw "-Param is name=value (got '$p')`n  $u" } }
        }
        'push' { if (-not $Portal -or $Portal -notmatch '^https://[A-Za-z0-9.-]+(:\d+)?/?$') { throw "-Portal https://<your ScheduleIT portal> is required`n  $u" } }
        'convert' {
            if (-not $t.Count) { throw "name the script(s) to convert`n  $u" }
            if (-not $Out) { throw "-Out <an empty folder for the draft> is required`n  $u" }
            if (@($t | Where-Object { $_ -match '\.zip$' }).Count -and $t.Count -gt 1) { throw "a .zip is converted on its own`n  $u" }
            foreach ($f in $t) { if ($f -notmatch '\.(ps1|psm1|zip)$') { throw "only .ps1 / .psm1 files or one .zip (got '$f')`n  $u" } }
        }
    }
    [pscustomobject]@{ Verb = $Verb; Target = @($t); Template = $Template; Values = $Values; Param = @($Param); Out = $Out; Portal = "$Portal".TrimEnd('/') }
}

function ConvertFrom-SitCliParam {
    <#
    .SYNOPSIS
    -Param name=value pairs as an ordered table, each checked against the manifest's run parameters (pure).
    .EXAMPLE
    ConvertFrom-SitCliParam -Param 'UserType=Guests' -Manifest $m
    #>
    param([string[]]$Param = @(), [Parameter(Mandatory)]$Manifest)
    $decl = @(Get-SitCliList ([pscustomobject]$Manifest).parameters)
    $out = [ordered]@{}
    foreach ($p in $Param) {
        $k, $v = "$p" -split '=', 2
        $d = $decl | Where-Object { "$($_.name)" -eq $k } | Select-Object -First 1
        if (-not $d) { throw "the package declares no run parameter '$k' (declared: $(if ($decl) { ($decl.name) -join ', ' } else { 'none' }))" }
        if ($v -match '[\r\n\x00`"'']') { throw "the value of $k has quotes or line breaks" }
        $vals = @(Get-SitCliList $d.values)
        if ($vals.Count -and $v -cnotin $vals) { throw "$k is one of $($vals -join ', ') (got '$v')" }
        if ($d.pattern -and $v -notmatch "^(?:$($d.pattern))$") { throw "$k does not match its pattern $($d.pattern)" }
        $out[$k] = $v
    }
    $out
}

function Update-SitPackageFileList {
    <#
    .SYNOPSIS
    Rewrites sit-package.json's files list from the folder: every file (but sit-package.json) with its SHA-256.
    .EXAMPLE
    Update-SitPackageFileList -Path .\my-package
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    $root = (Resolve-Path -LiteralPath $Path).Path
    $mf = Join-Path $root 'sit-package.json'
    if (-not (Test-Path -LiteralPath $mf)) { throw "no sit-package.json in $root" }
    $m = ConvertFrom-SitCliJson (Get-Content -LiteralPath $mf -Raw)
    # every file but the manifest, a values.json at the root (YOUR values: never part of the package) and dot folders (.git)
    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/' } |
        Where-Object { $_ -cne 'sit-package.json' -and $_ -notmatch '^values[^/]*\.json$' -and $_ -notmatch '(^|/)\.(git|vs|vscode|idea)(/|$)' } | Sort-Object -CaseSensitive)
    $m['files'] = @(foreach ($f in $files) { [ordered]@{ path = $f; sha256 = (Get-SitFileSha256 ([IO.File]::ReadAllBytes((Join-Path $root $f)))) } })
    if ($PSCmdlet.ShouldProcess($mf, 'rewrite the files list')) { [IO.File]::WriteAllText($mf, ($m | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false)) }
    $m
}

function Get-SitPackageTemplate([string]$Id, [string]$Template) {
    # the files and the manifest of a template (pure). Every template passes the package check as it is.
    $help = { param($what) "<#`n.SYNOPSIS`n$Id - $what`n.DESCRIPTION`nMade from the ScheduleIT template '$Template'. Read values with Get-SitVariable, log with Write-SitLog,`ncall APIs with Invoke-SitGraph / Invoke-SitRest (a dry run records their changes).`n.EXAMPLE`nRun by ScheduleIT as a package task.`n#>" }
    $readme = "# $Id`n`nMade from the ScheduleIT template '$Template'. Check it with ``scheduleit package check .``, try it with`n``scheduleit package run . -Values values.json``, save it with ``scheduleit package push . -Portal https://<portal>``.`n"
    switch ($Template) {
        'job' {
            @{ files = [ordered]@{ 'Main.ps1' = "#Requires -Version 7.2`n$(& $help 'what this job does')`n[CmdletBinding()]`nparam()`n`$greeting = Get-SitVariable -Name Job.Greeting`nWrite-SitLog ""`$greeting from $Id"" OK`n"; 'README.md' = $readme }
               manifest = [ordered]@{ id = $Id; version = '1.0.0'; kind = 'job'; entry = 'Main.ps1'; runsOn = @('server', 'container'); profile = 'none'; supportsDryRun = $true
                   limits = [ordered]@{ timeoutMinutes = 15; concurrency = 'skip' }; variables = @([ordered]@{ name = 'Job.Greeting'; type = 'string'; default = 'hello'; description = 'The word the job logs (replace it with your own variables)' }) } }
        }
        'library' {
            @{ files = [ordered]@{ 'Functions.ps1' = "function Get-MyGreeting {`n    <#`n    .SYNOPSIS`n    Returns a greeting.`n    .EXAMPLE`n    Get-MyGreeting -Name 'World'`n    #>`n    [CmdletBinding()]`n    param([Parameter(Mandatory)][string]`$Name)`n    ""Hello `$Name""`n}`n"; 'README.md' = $readme }
               manifest = [ordered]@{ id = $Id; version = '1.0.0'; kind = 'library'; exports = @('Get-MyGreeting'); runsOn = @('server', 'container') } }
        }
        'graph-report' {
            @{ files = [ordered]@{ 'Main.ps1' = "#Requires -Version 7.2`n$(& $help 'reports disabled accounts from Microsoft Graph (read-only)')`n[CmdletBinding()]`nparam([ValidateSet('Members', 'Guests')][string]`$UserType = 'Members')`n`$users = @(Invoke-SitGraph -Path '/users?`$select=id,userPrincipalName,accountEnabled,userType' -All)`n`$mine = @(`$users | Where-Object { (`$UserType -eq 'Guests') -eq (`$_.userType -eq 'Guest') })`n`$off = @(`$mine | Where-Object { -not `$_.accountEnabled })`nWrite-SitLog ""`$(`$mine.Count) `$UserType, `$(`$off.Count) disabled"" OK`nif (`$off.Count -gt (Get-SitVariable -Name Report.MaxDisabled)) { Write-SitLog ""ACTION REQ: `$(`$off.Count) disabled `$UserType accounts - review them"" WARN }`n"; 'README.md' = $readme }
               manifest = [ordered]@{ id = $Id; version = '1.0.0'; kind = 'job'; entry = 'Main.ps1'; runsOn = @('container'); profile = 'graph-read'; egress = @('graph.microsoft.com'); supportsDryRun = $true
                   limits = [ordered]@{ timeoutMinutes = 30; concurrency = 'skip' }
                   variables = @([ordered]@{ name = 'Report.MaxDisabled'; type = 'int'; default = 10; description = 'More disabled accounts than this is a finding (ACTION REQ)' })
                   parameters = @([ordered]@{ name = 'UserType'; values = @('Members', 'Guests'); description = 'Which accounts to report' }) } }
        }
        'ad-read' {
            @{ files = [ordered]@{ 'Main.ps1' = "#Requires -Version 7.2`n$(& $help 'counts the Active Directory accounts an LDAP filter finds (read-only; a domain-joined server, run as a gMSA)')`n[CmdletBinding()]`nparam()`n`$s = [adsisearcher](Get-SitVariable -Name Ad.Filter)`n`$s.PageSize = 500`n`$n = 0`nforeach (`$r in `$s.FindAll()) { `$n++ }`nWrite-SitLog ""`$n account(s) match the filter"" OK`n"; 'README.md' = $readme }
               manifest = [ordered]@{ id = $Id; version = '1.0.0'; kind = 'job'; entry = 'Main.ps1'; runsOn = @('server'); hostRequires = @('domain-joined'); supportsDryRun = $true
                   limits = [ordered]@{ timeoutMinutes = 30; concurrency = 'skip' }
                   variables = @([ordered]@{ name = 'Ad.Filter'; type = 'string'; default = '(&(objectCategory=person)(objectClass=user))'; description = 'The LDAP filter' }) } }
        }
        default { throw "unknown template '$Template'" }
    }
}

function New-SitPackageFromTemplate {
    <#
    .SYNOPSIS
    `scheduleit package new`: a new package folder from a template, its sit-package.json with every file's hash.
    .EXAMPLE
    New-SitPackageFromTemplate -Id my-report -Template graph-report -Out .\my-report
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Id, [string]$Template = 'job', [string]$Out)
    if (-not $Out) { $Out = Join-Path (Get-Location).Path $Id }
    if ((Test-Path -LiteralPath $Out) -and @(Get-ChildItem -LiteralPath $Out -Force).Count) { throw "$Out is not empty" }
    $t = Get-SitPackageTemplate -Id $Id -Template $Template
    if (-not $PSCmdlet.ShouldProcess($Out, "new package $Id ($Template)")) { return }
    New-Item -ItemType Directory -Path $Out -Force | Out-Null
    foreach ($k in $t.files.Keys) { [IO.File]::WriteAllText((Join-Path $Out $k), $t.files[$k], [Text.UTF8Encoding]::new($false)) }
    [IO.File]::WriteAllText((Join-Path $Out 'sit-package.json'), ($t.manifest | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    Update-SitPackageFileList -Path $Out | Out-Null
    Get-Item -LiteralPath $Out
}

function Read-SitCliValues {
    <#
    .SYNOPSIS
    values.json ({ "Area.Name": value, "Customer.X": value, "Enum.X": [..] }) as the store's value table ('scope|name').
    .EXAMPLE
    Read-SitCliValues -Text (Get-Content .\values.json -Raw) -Sets @(@{ id = 'my-report'; manifest = $m })
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Sets)
    $raw = if ($Text.Trim()) { ConvertFrom-Json -InputObject $Text -AsHashtable -NoEnumerate } else { @{} }
    if ($raw -isnot [System.Collections.IDictionary]) { throw 'values.json is one JSON object: { "Area.Name": value, ... }' }
    $h = @{}
    foreach ($k in $raw.Keys) {
        if ($k -cnotmatch '^[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)*$') { throw "values.json: '$k' is not a variable name (Area.Name)" }
        if ($k -like 'Enum.*') { $h["#enum|$k"] = @{ Type = 'enumList'; Value = $raw[$k] }; continue }
        foreach ($s in $Sets) {
            foreach ($v in (Get-SitCliList $s.manifest.variables)) {
                if ("$($v.name)" -cne $k) { continue }
                $scope = if ($v.shared -or $k -like 'Customer.*') { '#customer' } else { [string]$s.id }
                $h["$scope|$k"] = @{ Type = $(if ($v.type) { [string]$v.type } else { 'string' }); Value = $raw[$k] }
            }
        }
        if ($k -like 'Customer.*' -and -not $h.ContainsKey("#customer|$k")) { $h["#customer|$k"] = @{ Type = 'string'; Value = $raw[$k] } }
    }
    $h
}

function Invoke-SitPackageLocalRun {
    <#
    .SYNOPSIS
    `scheduleit package run`: runs a package folder the way the runner does - checked first, the run's values file, the
    bootstrap (ScheduleIT.Common and ScheduleIT's own libraries first, then ConstrainedLanguage for good, then your
    libraries and the entry), run parameters as named parameters, SIT_DRYRUN=1 for a dry run. Returns the exit code.
    .DESCRIPTION
    A developer tool: it runs on YOUR workstation with YOUR identity (ScheduleIT.Common's Auto sign-in: a managed identity,
    or a service principal with a certificate). A secretRef value is read from Key Vault with that identity.
    .EXAMPLE
    Invoke-SitPackageLocalRun -Path .\my-report -ValuesFile .\values.json -Param 'UserType=Guests' -DryRun
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$ValuesFile, [string[]]$Param = @(), [switch]$DryRun, [string[]]$Library = @(),
        [string]$Prefix = $env:SIT_PACKAGE_PREFIX, [string]$CommonPath)
    $root = (Resolve-Path -LiteralPath $Path).Path
    $a = @{ Path = $root }; if ($Prefix) { $a.Prefix = $Prefix }
    $chk = Test-SitPackage @a
    if (-not $chk.Ok) { $b = @($chk.Findings | Where-Object Level -eq 'block'); throw "the package does not pass its check ($($b.Count) block(s)): $(($b | Select-Object -First 3 | ForEach-Object { "$($_.Rule) $($_.File):$($_.Line) $($_.Message)" }) -join '; ') - run: scheduleit package check $Path" }
    $m = Get-Content -LiteralPath (Join-Path $root 'sit-package.json') -Raw | ConvertFrom-Json
    if ("$($m.kind)" -ne 'job') { throw "$($m.id) is a $($m.kind): only a job package runs" }
    if ($DryRun -and $m.supportsDryRun -ne $true) { throw "dry run refused: $($m.id) does not declare ""supportsDryRun"": true" }
    $libs = @(foreach ($l in $Library) {
        $lr = (Resolve-Path -LiteralPath $l).Path
        $la = @{ Path = $lr }; if ($Prefix) { $la.Prefix = $Prefix }
        $c = Test-SitPackage @la; if (-not $c.Ok) { throw "library $l does not pass its check - run: scheduleit package check $l" }
        $lm = Get-Content -LiteralPath (Join-Path $lr 'sit-package.json') -Raw | ConvertFrom-Json
        if ("$($lm.kind)" -ne 'library') { throw "$l is not a library package" }
        [pscustomobject]@{ id = [string]$lm.id; manifest = $lm; path = $lr }
    })
    $sets = @(@{ id = [string]$m.id; manifest = $m }) + @($libs | ForEach-Object { @{ id = $_.id; manifest = $_.manifest } })
    $vals = Read-SitCliValues -Text (Get-Content -LiteralPath $ValuesFile -Raw) -Sets $sets
    $need = @(Get-SitPackageNeeds -PackageId $m.id -Manifest $m -Libraries @($sets | Select-Object -Skip 1) -Values $vals)
    if ($need.Count) { throw "needs input: $(($need | ForEach-Object { "$($_.Name): $($_.Reason)" }) -join '; ') - set it in $ValuesFile" }
    $runArgs = ConvertFrom-SitCliParam -Param $Param -Manifest $m
    $rv = New-SitRunValues -PackageId $m.id -Manifest $m -Libraries @($sets | Select-Object -Skip 1) -Values $vals
    if (-not $CommonPath) { $CommonPath = (Get-Module ScheduleIT.Common | Select-Object -First 1).Path }
    if (-not $CommonPath) { throw 'ScheduleIT.Common is not loaded' }
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('sit-localrun-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        # the run uses a COPY of exactly the checked files (the runner unpacks the approved zip the same way)
        $pkg = Join-Path $dir 'pkg'; New-Item -ItemType Directory -Path $pkg | Out-Null
        foreach ($f in @(Get-SitCliList $m.files)) { $to = Join-Path $pkg $f.path; New-Item -ItemType Directory -Path (Split-Path -Parent $to) -Force | Out-Null; Copy-Item -LiteralPath (Join-Path $root $f.path) -Destination $to }
        $valuesFile = Join-Path $dir 'sit-values.json'; Set-Content -LiteralPath $valuesFile -Value ($rv | ConvertTo-Json -Depth 8) -Encoding utf8NoBOM
        $boot = Join-Path $dir 'sit-bootstrap.ps1'; Set-Content -LiteralPath $boot -Value (& (Get-Module ScheduleIT) { $script:SitPackageBootstrap }) -Encoding utf8NoBOM
        $psi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($x in '-NoProfile', '-NonInteractive', '-File', $boot, '-Entry', (Join-Path $pkg ([string]$m.entry)), '-Common', $CommonPath, '-Library', '', '-CustomerLibrary', (@($libs.path) -join ';')) { $psi.ArgumentList.Add($x) }
        foreach ($k in $runArgs.Keys) { $psi.ArgumentList.Add("-$k"); $psi.ArgumentList.Add([string]$runArgs[$k]) }
        $psi.UseShellExecute = $false; $psi.WorkingDirectory = $pkg
        $psi.Environment['SIT_VARIABLES_FILE'] = $valuesFile
        if ($DryRun) { $psi.Environment['SIT_DRYRUN'] = '1' } else { [void]$psi.Environment.Remove('SIT_DRYRUN') }
        Write-Host "[scheduleit] $($m.id) $($m.version)$(if ($DryRun) { ' - DRY RUN: changes are only listed (PLANNED CHANGE)' }) - ConstrainedLanguage, as $([Environment]::UserName)" -ForegroundColor Cyan
        $p = [Diagnostics.Process]::Start($psi); $p.WaitForExit()
        Write-Host "[scheduleit] exit $($p.ExitCode)" -ForegroundColor $(if ($p.ExitCode) { 'Red' } else { 'Green' })
        $p.ExitCode
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

function New-SitPackageZip {
    <#
    .SYNOPSIS
    The package folder as the zip the portal saves (pure): sit-package.json and exactly the files it lists.
    .EXAMPLE
    [IO.File]::WriteAllBytes('p.zip', (New-SitPackageZip -Path .\my-report))
    #>
    param([Parameter(Mandatory)][string]$Path)
    $root = (Resolve-Path -LiteralPath $Path).Path
    $m = Get-Content -LiteralPath (Join-Path $root 'sit-package.json') -Raw | ConvertFrom-Json
    $ms = [IO.MemoryStream]::new()
    $zip = [IO.Compression.ZipArchive]::new($ms, [IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($name in @('sit-package.json') + @(Get-SitCliList $m.files | ForEach-Object { [string]$_.path })) {
            $e = $zip.CreateEntry($name, [IO.Compression.CompressionLevel]::Optimal); $s = $e.Open()
            try { $b = [IO.File]::ReadAllBytes((Join-Path $root $name)); $s.Write($b, 0, $b.Length) } finally { $s.Dispose() }
        }
    } finally { $zip.Dispose() }
    , $ms.ToArray()
}

function Get-SitPortalToken {
    <#
    .SYNOPSIS
    A browser sign-in to the ScheduleIT portal (authorization code + PKCE on http://localhost, never device code): the
    tenant and app id come from the portal's own sign-in redirect. Returns the access token; nothing is stored.
    .EXAMPLE
    $t = Get-SitPortalToken -Portal https://<portal>
    #>
    param([Parameter(Mandatory)][string]$Portal)
    $r = $null; for ($i = 1; $i -le 4; $i++) { $r = Invoke-WebRequest -Uri "$Portal/" -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction SilentlyContinue; if ("$($r.Headers.Location)") { break }; Start-Sleep 5 }   # the portal scales to zero
    $loc = "$($r.Headers.Location)"
    if ($loc -notmatch 'login\.microsoftonline\.com/([0-9a-fA-F-]{36})/oauth2/v2\.0/authorize') { throw "$Portal does not look like a ScheduleIT portal (no sign-in redirect)" }
    $tenant = $Matches[1]
    if ($loc -notmatch '[?&]client_id=([0-9a-fA-F-]{36})') { throw 'no client id in the sign-in redirect' }
    $client = $Matches[1]
    $b64 = { param([byte[]]$b) [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    $verifier = & $b64 ([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $challenge = & $b64 ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($verifier)))
    $state = [guid]::NewGuid().ToString('N')
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    $redirect = "http://localhost:$port"
    $listener = [Net.HttpListener]::new(); $listener.Prefixes.Add("$redirect/"); $listener.Start()
    $scope = "api://$client/user_impersonation openid"
    Start-Process ("https://login.microsoftonline.com/$tenant/oauth2/v2.0/authorize?client_id=$client&response_type=code&redirect_uri=$([uri]::EscapeDataString($redirect))&scope=$([uri]::EscapeDataString($scope))&state=$state&code_challenge=$challenge&code_challenge_method=S256&prompt=select_account")
    Write-Host 'Sign in to ScheduleIT in the browser that opened...'
    try {
        $task = $listener.GetContextAsync()
        if (-not $task.Wait([TimeSpan]::FromMinutes(5))) { throw 'sign-in timed out (5 min)' }
        $ctx = $task.Result; $q = [Web.HttpUtility]::ParseQueryString($ctx.Request.Url.Query)
        $bytes = [Text.Encoding]::UTF8.GetBytes("<html><body style='font-family:Segoe UI'><h3>$(if ($q['code']) { 'Signed in to ScheduleIT - you can close this tab.' } else { 'Sign-in failed.' })</h3></body></html>")
        $ctx.Response.ContentType = 'text/html'; $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close()
        if ($q['state'] -ne $state) { throw 'sign-in state mismatch' }
        if (-not $q['code']) { throw "sign-in failed: $($q['error'])" }
        (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$tenant/oauth2/v2.0/token" -ContentType 'application/x-www-form-urlencoded' -Body @{
            client_id = $client; grant_type = 'authorization_code'; code = $q['code']; redirect_uri = $redirect; code_verifier = $verifier; scope = $scope }).access_token
    } finally { $listener.Stop() }
}

function Send-SitPackageToPortal {
    <#
    .SYNOPSIS
    `scheduleit package push`: checks the folder, signs in (browser) and saves it as a new version (Pending -> checked ->
    approved by a second person). A Developer or a SuperAdmin may save; nobody approves their own version.
    .EXAMPLE
    Send-SitPackageToPortal -Path .\my-report -Portal https://<portal>
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Portal, [string]$Prefix = $env:SIT_PACKAGE_PREFIX)
    $a = @{ Path = $Path }; if ($Prefix) { $a.Prefix = $Prefix }
    $chk = Test-SitPackage @a
    if (-not $chk.Ok) { throw "the package does not pass its check - run: scheduleit package check $Path" }
    $zip = New-SitPackageZip -Path $Path
    $tok = Get-SitPortalToken -Portal $Portal
    $r = $null
    for ($i = 1; $i -le 6; $i++) {
        $r = Invoke-WebRequest -Method Post -Uri "$Portal/api/packages" -Headers @{ Authorization = "Bearer $tok"; 'X-Requested-With' = 'XMLHttpRequest' } -ContentType 'application/json' -Body (@{ zipBase64 = [Convert]::ToBase64String($zip) } | ConvertTo-Json -Compress) -SkipHttpErrorCheck
        if ([int]$r.StatusCode -notin 502, 503, 504) { break }; Start-Sleep 5
    }
    $d = try { $r.Content | ConvertFrom-Json } catch { $null }
    if ([int]$r.StatusCode -ne 200) { throw "the portal refused it (HTTP $([int]$r.StatusCode)): $(if ($d.error) { $d.error } else { $r.Content })" }
    Write-Host "saved $($d.id) $($d.version) (hash $("$($d.packageHash)".Substring(0, 12))) - Pending: it is checked now, then a second person approves it on the Packages page" -ForegroundColor Green
    $d
}

function Invoke-SitPackageCli {
    # the dispatcher for `scheduleit package <verb>`; returns the process exit code
    param([string]$Verb, [string[]]$Target = @(), [string]$Template = 'job', [string]$Values, [string[]]$Param = @(), [switch]$DryRun, [string]$Out,
        [string[]]$Library = @(), [string]$Portal, [string]$Prefix = $env:SIT_PACKAGE_PREFIX)
    $c = Resolve-SitPackageCliArgs -Verb $Verb -Target $Target -Template $Template -Values $Values -Param $Param -Out $Out -Portal $Portal
    switch ($c.Verb) {
        'new' { $d = New-SitPackageFromTemplate -Id $c.Target[0] -Template $c.Template -Out $c.Out; Write-Host "new package in $($d.FullName) - next: scheduleit package check $($d.FullName)" -ForegroundColor Green; return 0 }
        'check' {
            Update-SitPackageFileList -Path $c.Target[0] | Out-Null
            $a = @{ Path = $c.Target[0] }; if ($Prefix) { $a.Prefix = $Prefix }
            $r = Test-SitPackage @a
            foreach ($f in @($r.Findings | Sort-Object { $_.Level -ne 'block' }, File, Line)) { Write-Host ("  {0,-5} {1,-5} {2}{3}  {4}" -f $f.Level, $f.Rule, $f.File, $(if ($f.Line) { ":$($f.Line)" }), $f.Message) -ForegroundColor $(if ($f.Level -eq 'block') { 'Red' } else { 'Yellow' }) }
            Write-Host "$(if ($r.Ok) { 'PASSES' } else { 'BLOCKED' }) the package check (rule set $($r.RuleSet))$(if ($r.Ok) { ", hash $($r.PackageHash)" })" -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
            return $(if ($r.Ok) { 0 } else { 1 })
        }
        'run' { return (Invoke-SitPackageLocalRun -Path $c.Target[0] -ValuesFile $c.Values -Param $c.Param -DryRun:$DryRun -Library $Library -Prefix $Prefix) }
        'push' { Send-SitPackageToPortal -Path $c.Target[0] -Portal $c.Portal -Prefix $Prefix | Out-Null; return 0 }
        'convert' {
            $tool = @((Join-Path $PSScriptRoot '../../tools/ConvertTo-SitPackage.ps1'), (Join-Path $PSScriptRoot '../tools/ConvertTo-SitPackage.ps1')) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
            if (-not $tool) { throw 'tools/ConvertTo-SitPackage.ps1 is not next to the CLI' }
            & $tool -Path $c.Target -Out $c.Out -LibraryPath $Library | ForEach-Object { Write-Host $_ }
            return 0
        }
    }
}
