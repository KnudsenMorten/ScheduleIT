# ScheduleIT.Ship.ps1 -- dot-sourced by ScheduleIT.Common.psm1 and by deploy/SitBuild.ps1. The ONE definition of what a
# release package part ships and how it is staged (security review H1, 2026-12-04; l31 2026-12-07):
#   * the Pro release build (deploy/SitBuild.ps1 New-SitCloudCodeZip / New-SitAgentZip) stages the parts from `git archive`
#     of the commit;
#   * a Community release IS the public source tree (framework PUB-6: the publish robot's release zip of the public repo).
#     The installer, the updater's pull, the cloud runner and the agent build the SAME parts from its files
#     (ConvertFrom-SitPublicTree) - only after the archive's signature, SHA-256 and size were checked.
# Plain PowerShell and .NET (no robocopy): it runs in the Linux cloud jobs too.

# ---- what a release package ships (security review H1, 2026-12-04) -----------------------------------------------------
# The cloud part reaches EVERY install, customers included (their installer deploys from it, their storage keeps it), so
# its repo/ folder holds only what the deploy, the jobs and the portal build need - an ALLOW-list, never the whole tree.
# Never: the internal docs (REQUIREMENTS, DESIGN, TESTS, HANDOFF, CLAUDE, README), tools, tests, internal facts, inventory, CI, the
# vendor's own install values (deploy/internal), the vendor-only publish / server scripts, the server job scripts (jobs/).
$script:SitShipAllow = @(
    '^VERSION$', '^RELEASENOTES\.md$', '^docs/FEATURES\.md$', '^whats-new/[^/]+\.json$'
    '^src/ScheduleIT/', '^src/ScheduleIT\.Common/', '^cloud/'
    '^web/Dockerfile$', '^web/src/'
    '^deploy/(Deploy-ScheduleITBase|Deploy-SitSql|Deploy-SitCloudJobs|Deploy-SitWeb|Deploy-SitImagePatchJob|Grant-SitGraphRoles|Test-SitMailSendScope|Test-SitPatchScope|Get-SitSqlServerName|Get-SitSqlAuditSetting|Get-SitReleaseVersion|SitInstall|Set-SitInstallRelease|Close-SitInstallGrants|Write-SitDeployReport|SitImagePrune)\.ps1$'
    # every install's own image patch job (1.2.23, Invardia ruling 2026-12-05): its image's build inputs
    '^deploy/image-patch/(Dockerfile|Invoke-SitImagePatch\.ps1)$'
    '^deploy/sit-identity-rights\.json$', '^deploy/sql/[^/]+$'
    '^support/Install-SitAgent\.ps1$'
)
# ... and the vendor's own cloud job scripts in the deploy tree (security review M-A): the risky-user and Intune jobs and
# the API watch. Only the vendor's install runs them; its runtime copy is the cloud part's jobs/ folder (scanned by the build).
$script:SitShipDeny = '^(docs/(REQUIREMENTS|DESIGN|TESTS)\.md|HANDOFF\.md|CLAUDE\.md|README\.md|tools/|internal/|tests/|inventory/|\.github/|\.claude/|deploy/internal/|web/tests/|jobs/|cloud/jobs/(entra|intune)/|cloud/jobs/sit/Invoke-SitWatchApis\.ps1$)'
# rights-file roles of the vendor's own install only (= deploy\SitInstall.ps1 $SitInternalOnlyRoles; a test keeps them equal)
$script:SitShipInternalRoles = @('watch-apis', 'dismiss-riskyuser', 'intune-check', 'pkgsync', 'events', 'invardia-security-scan')
function Get-SitShipInternalRoles {
    # the vendor-only rights-file roles a release never ships (pure; 1.2.35 LIVE-RIGHTS-VENDOR-FILE: the updater's rights
    # check tells the FULL file from the shipped copy by them - Test-SitFullRights)
    @($script:SitShipInternalRoles)
}
# what each part holds: <folder in the source tree> -> <folder in the part>
$script:SitPartFolders = @{
    cloud = @(@('cloud/jobs', 'jobs'), @('src/ScheduleIT.Common', 'ScheduleIT.Common'), @('src/ScheduleIT', 'ScheduleIT'))
    agent = @(@('src/ScheduleIT.Common', 'ScheduleIT.Common'), @('src/ScheduleIT', 'ScheduleIT'), @('src/runner', 'runner'), @('src/cli', 'cli'), @('jobs/scripts', 'jobs'))
}

function Select-SitShippedPaths {
    # the repository paths (forward slashes) a release package ships: on the allow-list and not on the deny list (pure)
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Paths)
    @($Paths | ForEach-Object { $_ -replace '\\', '/' } | Where-Object { $p = $_; $p -notmatch $script:SitShipDeny -and @($script:SitShipAllow | Where-Object { $p -match $_ }).Count } | Sort-Object -Unique)
}
function ConvertTo-SitShippedRights {
    <# The rights file as a release package carries it (pure): the roles a customer or a runner needs, the machine fields
       only - no prose (the reasons name the vendor's hosts, vaults and mailboxes), no fixed principal or app ids of the
       vendor's server or identities, and none of the vendor-only roles. Returns JSON text. Applied to its own output it
       returns the same text (the public tree carries the shipped file). #>
    param([Parameter(Mandatory)]$Rights)
    $mail = '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
    $roles = @(foreach ($r in @($Rights.roles | Where-Object { $_.role -notin $script:SitShipInternalRoles })) {
        $o = [ordered]@{ role = "$($r.role)" }
        $o.identity = if ("$($r.identity)" -match '^id-sit-[a-z0-9-]+$') { "$($r.identity)" } else { '' }
        $o.job = if ("$($r.job)" -match '^((caj|ca)-sit-[a-z0-9-]+)') { $Matches[1] } else { '' }
        if ($r.PSObject.Properties['internetFacing']) { $o.internetFacing = $r.internetFacing }
        if ($r.PSObject.Properties['customerOnly'] -and $r.customerOnly) { $o.customerOnly = $true }   # the support roles (SECAUDIT-1a 4b)
        $o.principalId = ''; $o.appId = ''
        $rr = [ordered]@{}
        # 1.2.31 review R7: a right's bracketed REASON (' [owner decision ... by mail]', ' [Invardia ruling ...]') is prose and
        # never ships; only the machine markers the deploy reads stay: [condition: ...] (Deploy-ScheduleITBase's ABAC
        # conditions) and [when: ...]
        foreach ($k in 'azure', 'graph', 'exchange') { $rr[$k] = @(@($r.rights.$k) | Where-Object { $_ } | ForEach-Object { ("$_" -replace '\s*\[(?!(?:condition|when):)[^\]]*\]', '').Trim() -replace $mail, '<mailbox>' }) }
        $o.rights = $rr
        if ($r.PSObject.Properties['sharedRunner'] -and $r.sharedRunner) { $o.sharedRunner = $r.sharedRunner }
        [pscustomobject]$o
    })
    [ordered]@{ version = $Rights.version; product = $Rights.product; code = $Rights.code; roles = $roles } | ConvertTo-Json -Depth 30
}
function Copy-SitShipFolder {
    # every file under -From (hidden ones too, as robocopy /E did), at the same relative paths under -To
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    New-Item -ItemType Directory -Force -Path $To | Out-Null
    foreach ($f in @(Get-ChildItem -LiteralPath $From -Recurse -File -Force)) {
        $t = Join-Path $To ([IO.Path]::GetRelativePath($From, $f.FullName))
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $t) | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $t
    }
}
function New-SitPartStage {
    <# Stages ONE release package part into -StageDir - the one definition of what a part holds, for the git build and the
       public tree alike. -SourceDir: a `git archive` of the commit (the Pro build) or an expanded public tree (a Community
       release).
         cloud: cloud/jobs -> jobs, the two ScheduleIT modules, the rights file as shipped (-RightsJson) and repo/ = the
                allow-listed files of the source (Select-SitShippedPaths; the installer deploys from it)
         agent: the two modules, the runner, the CLI, the server job scripts (jobs/scripts -> jobs), VERSION, COMMIT and the
                CLI launcher
       -AllowMissing: a folder the source does not hold is left out instead of stopping (the public tree has no server job
       scripts: the vendor's own). -> the source folders left out. #>
    param([Parameter(Mandatory)][ValidateSet('cloud', 'agent')][string]$Part, [Parameter(Mandatory)][string]$SourceDir,
          [Parameter(Mandatory)][string]$StageDir, [string]$RightsJson = '', [string]$Version = '', [string]$Commit = '', [switch]$AllowMissing)
    New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
    $left = @()
    foreach ($pair in $script:SitPartFolders[$Part]) {
        $from = Join-Path $SourceDir $pair[0]
        if (-not (Test-Path -LiteralPath $from -PathType Container)) {
            if ($AllowMissing) { $left += $pair[0]; continue }
            throw "the source has no $($pair[0]) - the $Part part cannot be built"
        }
        Copy-SitShipFolder -From $from -To (Join-Path $StageDir $pair[1])
    }
    if ($Part -eq 'cloud') {
        if (-not $RightsJson) { throw 'the cloud part needs the rights file as shipped (-RightsJson)' }
        # the rights file as shipped: machine fields only (ConvertTo-SitShippedRights)
        Set-Content -LiteralPath (Join-Path $StageDir 'sit-identity-rights.json') -Value $RightsJson -Encoding utf8NoBOM
        $all = @(Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($SourceDir, $_.FullName) -replace '\\', '/' })
        foreach ($p in (Select-SitShippedPaths $all)) {
            $to = Join-Path (Join-Path $StageDir 'repo') $p
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
            if ($p -eq 'deploy/sit-identity-rights.json') { Set-Content -LiteralPath $to -Value $RightsJson -Encoding utf8NoBOM }
            else { Copy-Item -LiteralPath (Join-Path $SourceDir $p) -Destination $to }
        }
    } else {
        Set-Content -LiteralPath (Join-Path $StageDir 'VERSION') -Value $Version; Set-Content -LiteralPath (Join-Path $StageDir 'COMMIT') -Value $Commit
        Set-Content -LiteralPath (Join-Path $StageDir 'scheduleit.cmd') -Value "@`"%ProgramFiles%\PowerShell\7\pwsh.exe`" -NoProfile -File `"%~dp0cli\scheduleit.ps1`" %*" -Encoding ascii
    }
    @($left)
}

# ---- a Community release: the public source tree (framework PUB-6; l31, 2026-12-07) ---------------------------------------
function Get-SitPublicTreeRoot {
    <# The folder of an expanded release zip that holds the public tree: the zip's root (the publish robot zips its stage's
       CONTENTS), or its one top folder (a zip of the folder itself). $null when neither holds a VERSION file. #>
    param([Parameter(Mandatory)][string]$Dir)
    if (Test-Path -LiteralPath (Join-Path $Dir 'VERSION') -PathType Leaf) { return $Dir }
    $top = @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)
    if ($top.Count -eq 1 -and $top[0].PSIsContainer -and (Test-Path -LiteralPath (Join-Path $top[0].FullName 'VERSION') -PathType Leaf)) { return $top[0].FullName }
    $null
}
function Get-SitPublicTreeRefusal {
    <# Is -Root ScheduleIT's public source tree of -Version (reads files only)? Its VERSION is the signed version, COMMIT names
       its source commit (40 hex; deploy/SitBuild.ps1 New-SitPublicTree writes it), LICENSE and the src/, cloud/ and deploy/
       folders are there. -> $null, or why not in plain words. #>
    param([AllowEmptyString()][AllowNull()][string]$Root, [Parameter(Mandatory)][string]$Version)
    if (-not $Root -or -not (Test-Path -LiteralPath (Join-Path $Root 'VERSION') -PathType Leaf)) { return 'it has no VERSION file at its root' }
    $v = "$(Get-Content -LiteralPath (Join-Path $Root 'VERSION') -TotalCount 1)".Trim()
    if ($v -ne $Version) { return "its VERSION says '$v', not the signed $Version" }
    $cf = Join-Path $Root 'COMMIT'
    $c = if (Test-Path -LiteralPath $cf -PathType Leaf) { "$(Get-Content -LiteralPath $cf -TotalCount 1)".Trim() } else { '' }
    if ($c -notmatch '^[0-9a-f]{40}$') { return 'it names no source commit (COMMIT) - this Community release is older than the installer; it needs 1.2.31 or later' }
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'LICENSE') -PathType Leaf)) { return 'it has no LICENSE' }
    foreach ($d in 'src', 'cloud', 'deploy') { if (-not (Test-Path -LiteralPath (Join-Path $Root $d) -PathType Container)) { return "it has no $d folder" } }
    $null
}
function ConvertFrom-SitPublicTree {
    <# A Community release is the public source tree. From its FILES (no git) this builds exactly what a Pro release package
       carries, into -OutDir (missing or empty): cloud-<v>.zip and agent-<v>.zip (New-SitPartStage, the same staging as the
       Pro build), VERSION, COMMIT (the tree's source commit) and whats-new.json (whats-new/<v>.json of the tree). The agent
       part has no server job scripts: the public tree never holds the vendor's own (jobs/ is on the deny list).
       -TreeDir: the expanded release zip (the tree at its root, or under one top folder). Call it only on an archive whose
       signature, SHA-256 and size were checked. Throws in plain words when it is not the public tree of -Version.
       -Part cloud | agent: build only that part (the cloud runner and the agent need one); left out: both.
       -> { Version; Commit; Dir; Cloud; Agent; LeftOut } #>
    param([Parameter(Mandatory)][string]$TreeDir, [Parameter(Mandatory)][string]$OutDir,
          [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+(\.\d+)?$')][string]$Version, [ValidateSet('', 'cloud', 'agent')][string]$Part = '')
    $root = Get-SitPublicTreeRoot -Dir $TreeDir
    $why = Get-SitPublicTreeRefusal -Root $root -Version $Version
    if ($why) { throw "the release is not ScheduleIT's public source tree of $Version`: $why" }
    if ((Test-Path -LiteralPath $OutDir) -and @(Get-ChildItem -LiteralPath $OutDir -Force).Count) { throw "-OutDir $OutDir is not empty" }
    $commit = "$(Get-Content -LiteralPath (Join-Path $root 'COMMIT') -TotalCount 1)".Trim()
    $wn = Join-Path $root "whats-new/$Version.json"
    if (-not (Test-Path -LiteralPath $wn -PathType Leaf)) { throw "the public tree of $Version has no whats-new/$Version.json - every release ships its What's new (framework WHATS-NEW-1)" }
    $rf = Join-Path $root 'deploy/sit-identity-rights.json'
    if (-not (Test-Path -LiteralPath $rf -PathType Leaf)) { throw "the public tree of $Version has no deploy/sit-identity-rights.json" }
    $rights = ConvertTo-SitShippedRights (Get-Content -LiteralPath $rf -Raw | ConvertFrom-Json)
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "sit-tree-parts-$Version-$([guid]::NewGuid().ToString('N'))"   # this build's own
    try {
        $cz = $null; $az = $null; $left = @()
        if ($Part -in '', 'cloud') {
            $sc = Join-Path $tmp 'cloud'; $null = New-SitPartStage -Part cloud -SourceDir $root -StageDir $sc -RightsJson $rights
            $cz = Join-Path $OutDir "cloud-$Version.zip"; Compress-Archive -Path (Join-Path $sc '*') -DestinationPath $cz
        }
        if ($Part -in '', 'agent') {
            $sa = Join-Path $tmp 'agent'; $left = @(New-SitPartStage -Part agent -SourceDir $root -StageDir $sa -Version $Version -Commit $commit -AllowMissing)
            $az = Join-Path $OutDir "agent-$Version.zip"; Compress-Archive -Path (Join-Path $sa '*') -DestinationPath $az
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    Set-Content -LiteralPath (Join-Path $OutDir 'VERSION') -Value $Version; Set-Content -LiteralPath (Join-Path $OutDir 'COMMIT') -Value $commit
    Set-Content -LiteralPath (Join-Path $OutDir 'whats-new.json') -Value ((Get-Content -LiteralPath $wn -Raw).TrimEnd("`r", "`n")) -Encoding utf8NoBOM
    [pscustomobject]@{ Version = $Version; Commit = $commit; Dir = (Resolve-Path -LiteralPath $OutDir).Path; Cloud = $cz; Agent = $az; LeftOut = @($left) }
}
