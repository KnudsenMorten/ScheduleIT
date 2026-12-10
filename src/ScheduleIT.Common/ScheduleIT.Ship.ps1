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
    '^deploy/(Deploy-ScheduleITBase|Deploy-SitSql|Deploy-SitCloudJobs|Deploy-SitWeb|Deploy-SitImagePatchJob|Grant-SitGraphRoles|Test-SitMailSendScope|Test-SitPatchScope|Get-SitSqlServerName|Get-SitSqlAuditSetting|Get-SitReleaseVersion|SitInstall|Set-SitInstallRelease|Close-SitInstallGrants|Write-SitDeployReport|SitImagePrune|SitSupportQuery)\.ps1$'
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
        # RIGHTS-LIVE-1 (1.2.37): the optional component a right belongs to travels with the list handed over (machine fields)
        if ($r.PSObject.Properties['featureKey'] -and "$($r.featureKey)" -match '^[a-zA-Z][a-zA-Z0-9._-]{0,39}$') { $o.featureKey = "$($r.featureKey)" }
        if ($r.PSObject.Properties['featureKeys'] -and $r.featureKeys) {
            $fk = [ordered]@{}; foreach ($p in @($r.featureKeys.PSObject.Properties)) { if ("$($p.Value)" -match '^[a-zA-Z][a-zA-Z0-9._-]{0,39}$') { $fk[$p.Name] = "$($p.Value)" } }
            if ($fk.Count) { $o.featureKeys = $fk }
        }
        if ($r.PSObject.Properties['sharedRunner'] -and $r.sharedRunner) { $o.sharedRunner = $r.sharedRunner }
        [pscustomobject]$o
    })
    [ordered]@{ version = $Rights.version; product = $Rights.product; code = $Rights.code; roles = $roles } | ConvertTo-Json -Depth 30
}
function Get-SitRightFeatureKey {
    <# Pure (1.2.37, framework RIGHTS-1.7 / RIGHTS-LIVE-1 point 2). The optional component (featureKey) ONE right row of a
       role in deploy/sit-identity-rights.json belongs to, '' = none (an 'always' row). A row named in the role's featureKeys
       (by the row without its trailing [notes]) wins; else the role's own featureKey (every right of that identity). The
       normalised hand-over shape (invardia-rights/1) writes such a row as when 'feature' + featureKey. #>
    param([Parameter(Mandatory)]$Role, [Parameter(Mandatory)][AllowEmptyString()][string]$Row)
    $bare = ("$Row" -replace '\s*\[[^\]]*\]', '').Trim()
    if ($Role.PSObject.Properties['featureKeys'] -and $Role.featureKeys) {
        $hit = @($Role.featureKeys.PSObject.Properties | Where-Object { $_.Name -eq $bare })
        if ($hit) { return "$($hit[0].Value)" }
    }
    if ($Role.PSObject.Properties['featureKey'] -and "$($Role.featureKey)") { return "$($Role.featureKey)" }
    ''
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

# ---- the release archive's two layouts (ARCHIVE-READERS-BOTH, 1.2.37; framework SEC-LANE-1 / SEC-PATCH-PIPELINE-1) --------
# Every reader of a release archive takes BOTH layouts, decided by what the VERIFIED archive holds - never a guess:
#   nested - the zip of zips the release tool writes today: cloud-<v>.zip + agent-<v>.zip (+ VERSION, COMMIT, whats-new.json,
#            image-only.json) at the root;
#   flat   - the release tree at the root (or under one top folder): VERSION, COMMIT, src/, cloud/, deploy/ ... - the layout
#            Invardia's file-by-file image-only check (IMAGEONLY-VERIFY-1) can compare; a Community release (the public
#            source tree) is one. Its parts are built from its files by ConvertFrom-SitPublicTree (the same staging).
# Both: the signature, SHA-256 and size checks first (unchanged), and every zip - the archive and each part - is unpacked only
# through Expand-SitZipSafe: no entry with '..', a rooted path, a drive or stream colon, a control character, or a name twice.
# The release tool keeps writing nested until 1.2.37's readers run on every install (DESIGN "The archive's two layouts").
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.ZipFile
function Get-SitZipEntryRefusal {
    <# Pure. One zip entry name -> $null, or why it is refused: no name, a control character, a colon (a drive or an NTFS
       stream), rooted ('/' or '\' first), or a '..' segment (either slash is a separator). #>
    param([AllowEmptyString()][AllowNull()][string]$Name)
    if (-not $Name) { return 'an entry has no name' }
    $show = ($Name -replace '[\x00-\x1f]', '?')
    if ($Name -match '[\x00-\x1f]') { return "the entry '$show' has a control character" }
    if ($Name.Contains(':')) { return "the entry '$show' has a colon (a drive or a stream)" }
    if ($Name -match '^[\\/]') { return "the entry '$show' is an absolute path" }
    if (@($Name -split '[\\/]') -contains '..') { return "the entry '$show' climbs out of its folder ('..')" }
    $null
}
function Assert-SitZipEntries {
    <# Every entry of the zip -Path is a plain relative path (Get-SitZipEntryRefusal) and no two entries name the same file
       (case-insensitive, either slash). Throws in plain words otherwise - nothing is unpacked. -> the entry count #>
    param([Parameter(Mandatory)][string]$Path)
    $leaf = Split-Path -Leaf $Path
    $z = try { [IO.Compression.ZipFile]::OpenRead($Path) } catch { throw "$leaf is not a zip ($($_.Exception.InnerException.Message ?? $_.Exception.Message))" }
    try {
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($e in $z.Entries) {
            $why = Get-SitZipEntryRefusal $e.FullName
            if ($why) { throw "$leaf is refused: $why" }
            if (-not $seen.Add(($e.FullName -replace '\\', '/').TrimEnd('/'))) { throw "$leaf is refused: it names '$($e.FullName)' twice" }
        }
        $z.Entries.Count
    } finally { $z.Dispose() }
}
function Expand-SitZipSafe {
    <# Unpacks the zip -Path into -DestinationPath (created; a file there is overwritten, as Expand-Archive -Force did) - after
       Assert-SitZipEntries, and each entry's full path is checked again to lie under the destination before it is written.
       A '\' in an entry name is a folder separator on every OS (a zip written on Windows reads the same on Linux). #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$DestinationPath)
    $null = Assert-SitZipEntries -Path $Path
    New-Item -ItemType Directory -Force -Path $DestinationPath | Out-Null
    $sep = [IO.Path]::DirectorySeparatorChar
    $dest = [IO.Path]::GetFullPath($DestinationPath).TrimEnd('\', '/') + $sep
    $cmp = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $z = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($e in $z.Entries) {
            $rel = $e.FullName -replace '\\', '/'
            $full = [IO.Path]::GetFullPath([IO.Path]::Combine($dest, ($rel -replace '/', $sep)))
            if (-not $full.StartsWith($dest, $cmp)) { throw "$(Split-Path -Leaf $Path) is refused: the entry '$($e.FullName)' lands outside $DestinationPath" }
            if ($rel.EndsWith('/')) { New-Item -ItemType Directory -Force -Path $full | Out-Null; continue }
            New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($full)) | Out-Null
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $full, $true)
        }
    } finally { $z.Dispose() }
}
function Get-SitReleaseLayout {
    <# The layout of an expanded, VERIFIED release archive (-Dir) of -Version (reads names only). Never a guess:
         nested - cloud-<v>.zip AND agent-<v>.zip at the root, no other part zip, and no release tree folder (src/, cloud/,
                  deploy/) at the root;
         flat   - a release tree: VERSION at the root (or in the one top folder) with src/, cloud/ or deploy/ beside it, and
                  no part zip at the root (its completeness is ConvertFrom-SitPublicTree's check).
       Throws in plain words otherwise: both at once (mixed), one part without the other or a part of another version
       (broken), neither. -Name: the archive's name for the words. -> { Layout = 'nested' | 'flat'; Root = the folder that
       holds the release's own files (VERSION, COMMIT, image-only.json) } #>
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$Version, [string]$Name = 'the release archive')
    $want = @("cloud-$Version.zip", "agent-$Version.zip")
    $parts = @(Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(cloud|agent)-.+\.zip$' } | ForEach-Object Name)
    $root = Get-SitPublicTreeRoot -Dir $Dir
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
function New-SitFlatReleaseStage {
    <# The FLAT release tree (ARCHIVE-READERS-BOTH; the build's internal layout option, off by default): from -SourceDir (a
       `git archive` of the commit) into -StageDir, every file the two parts are built from - the release allow-list
       (Select-SitShippedPaths; the rights file as shipped) and the part folders (cloud/jobs, the modules, the runner, the
       CLI, jobs/scripts) - plus LICENSE and COMMIT. ConvertFrom-SitPublicTree builds the SAME cloud-<v>.zip / agent-<v>.zip
       from it as the nested build. The caller adds whats-new.json / image-only.json. -> the staged relative paths #>
    param([Parameter(Mandatory)][string]$SourceDir, [Parameter(Mandatory)][string]$StageDir,
          [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+(\.\d+)?$')][string]$Version, [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Commit)
    $vf = Join-Path $SourceDir 'VERSION'
    $sv = if (Test-Path -LiteralPath $vf -PathType Leaf) { "$(Get-Content -LiteralPath $vf -TotalCount 1)".Trim() } else { '' }
    if ($sv -ne $Version) { throw "the source's VERSION is '$sv', not $Version - the flat tree's VERSION is the signed version" }
    if ((Test-Path -LiteralPath $StageDir) -and @(Get-ChildItem -LiteralPath $StageDir -Force).Count) { throw "-StageDir $StageDir is not empty" }
    $all = @(Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($SourceDir, $_.FullName) -replace '\\', '/' })
    $folders = @(foreach ($pt in 'cloud', 'agent') { foreach ($pair in $script:SitPartFolders[$pt]) { $pair[0] } }) | Select-Object -Unique
    $take = @(@(Select-SitShippedPaths $all) + @($all | Where-Object { $p = $_; $p -eq 'LICENSE' -or @($folders | Where-Object { $p.StartsWith("$_/") }).Count }) | Sort-Object -Unique)
    $rights = ConvertTo-SitShippedRights (Get-Content -LiteralPath (Join-Path $SourceDir 'deploy/sit-identity-rights.json') -Raw | ConvertFrom-Json)
    New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
    foreach ($p in $take) {
        $to = Join-Path $StageDir $p
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
        if ($p -eq 'deploy/sit-identity-rights.json') { Set-Content -LiteralPath $to -Value $rights -Encoding utf8NoBOM }
        else { Copy-Item -LiteralPath (Join-Path $SourceDir $p) -Destination $to }
    }
    Set-Content -LiteralPath (Join-Path $StageDir 'COMMIT') -Value $Commit
    @($take + 'COMMIT')
}
