#Requires -Version 7.2
<#
  ScheduleIT.BaseImages.ps1 -- the base images of ScheduleIT's parts: the Security page's "Base images" state (REQUIREMENTS
  ADMIN-UX-1 point 7, owner 2026-12-01: the page said "no security updates" while ScheduleIT was up to date) and the
  heartbeat's Update.runningImages (1.2.31 (n), owner 2026-12-07: "all solutions and all customers running the latest secure
  image, if not fix it") - since the 1.2.31 review (M1) from the image RECORDS the writers of the images leave
  (releases/running-images.json, below), never from the shipped Dockerfiles' pins.

  Dot-sourced by ScheduleIT.Common.psm1, so it SHIPS with every release part (1.2.31 (g): it lived in tools/, which a release
  package never carries, so a customer install's deploy said "base images not checked: Get-SitBaseImages is not
  recognized"). tools/Get-SitBaseImages.ps1 dot-sources this file for the vendor's own tools.
  deploy/Deploy-SitWeb.ps1 calls Get-SitBaseImages at deploy time and hands the result to the portal as one compact JSON
  setting (SIT_BASE_IMAGES), so the portal itself never calls out and needs no new right.

  For every FROM line of the shipped Dockerfiles: the pinned image (tag + digest), the .NET versions and Microsoft's publish
  time of that image (the amd64 config blob's `created`), and the tag's CURRENT digest at Microsoft's registry. Pinned =
  current -> "current"; otherwise "behind" since the current image's publish time; a read that fails -> "unknown" with
  the reason (never a guess, never a failed deploy).

  REST only (anonymous registry reads), no modules. -Fetch replaces the registry for tests:
    & $Fetch '/v2/<repo>/manifests/<ref>' '<accept>'  ->  @{ digest = '<Docker-Content-Digest>'; content = '<json text>' }
#>

# the parts of ScheduleIT, the Dockerfile each is built from (repo-relative) and the image repository it is pushed to in the
# install's own registry (Deploy-SitWeb / Deploy-SitCloudJobs / Deploy-SitImagePatchJob: <registry>/<repo>:<commit>)
$script:SitBaseImageParts = @(
    [ordered]@{ part = 'portal'; label = 'Portal'; file = 'web/Dockerfile'; repo = 'sit-web' }
    [ordered]@{ part = 'jobs'; label = 'Cloud jobs'; file = 'cloud/Dockerfile'; repo = 'sit-jobs' }
    [ordered]@{ part = 'pkgrun'; label = 'Package runner'; file = 'cloud/Dockerfile.pkgrun'; repo = 'sit-pkgrun' }
    [ordered]@{ part = 'imagepatch'; label = 'Image-patch job'; file = 'deploy/image-patch/Dockerfile'; repo = 'sit-imagepatch' }
)
# THE ONE TABLE digest -> Microsoft's versions of that image (linux/amd64 config: DOTNET_VERSION / DOTNET_SDK_VERSION), for
# the heartbeat's Update.runningImages (1.2.31 (n): the .NET version of a recorded base). Every digest a shipped Dockerfile pins MUST be here (a test holds it):
# an image patch that bumps a FROM digest adds its line in the same commit. Read from mcr.microsoft.com 2026-12-07; the
# 10.0.16 lines (image patch 1.2.36.1, merged forward to 1.2.37) read 2026-12-08. Older lines stay: installs on an older
# base still report their version from here.
$script:SitBaseImageVersions = @{
    'sha256:aff8e56307cc2389d1b07d60a2d9512402361d445be6e24630e1edf89ae50bcd' = @{ image = 'dotnet/sdk:10.0-noble'; dotnet = '10.0.16'; sdk = '10.0.405'; published = '2026-12-08' }
    'sha256:ec3eec864c197dc642d95cb0c5439cf4c8b8b2d12a1de3d93438580f3dace63e' = @{ image = 'dotnet/aspnet:10.0-noble-chiseled-extra'; dotnet = '10.0.16'; sdk = ''; published = '2026-12-08' }
    'sha256:cf3f65c82e25016f002204a1940137934f5a368b4fa7084b6b744b08a4832eff' = @{ image = 'dotnet/sdk:10.0-noble'; dotnet = '10.0.15'; sdk = '10.0.404'; published = '2026-12-03' }
    'sha256:34effe1dcde0312696c4d45bcb8782f8b3f8dbc7b05510e4c80b3d7ba23252b6' = @{ image = 'dotnet/aspnet:10.0-noble-chiseled-extra'; dotnet = '10.0.15'; sdk = ''; published = '2026-12-02' }
}
function Get-SitBaseImageParts { <# the parts and their Dockerfiles (a copy) #> @($script:SitBaseImageParts | ForEach-Object { $o = [ordered]@{}; foreach ($k in $_.Keys) { $o[$k] = $_[$k] }; $o }) }
function Get-SitBaseImageVersions { <# the digest -> versions table (a copy) #> $h = @{}; foreach ($k in $script:SitBaseImageVersions.Keys) { $h[$k] = $script:SitBaseImageVersions[$k].Clone() }; $h }

# 1.2.33 (l33e, proof by layers): the bases EARLIER releases pinned (git history of the four Dockerfiles), in the same one
# table, so an install whose images were built before the image records (1.2.31) can be proven by its layers
# (Find-SitLayerBase). Read from mcr.microsoft.com 2026-12-08 (linux/amd64 config: DOTNET_VERSION / DOTNET_SDK_VERSION /
# created). A candidate only - nothing is recorded from this table without a full layer match.
foreach ($sitHist in @(
        @{ d = 'sha256:8c6edfb26c85153f236d26efebd9ad349aec403583f343f201ee67838b23658d'; image = 'dotnet/sdk:10.0-noble'; dotnet = '10.0.15'; sdk = '10.0.404'; published = '2026-11-23' }
        @{ d = 'sha256:2b1e13a22e46b55117f9cdb4b38e73172de08a30370166c8227d06cdaff82473'; image = 'dotnet/sdk:10.0-noble'; dotnet = '10.0.15'; sdk = '10.0.404'; published = '2026-11-23' }
        @{ d = 'sha256:bef136a371963aaa46ec97882845ef6f54dec15728bb4b128b1c2a400ffbc9b4'; image = 'dotnet/sdk:10.0-noble'; dotnet = '10.0.15'; sdk = '10.0.404'; published = '2026-11-18' }
        @{ d = 'sha256:c8dd08a50d8ffd19bd8da72edee05a7ac15b486a5b1869cf46fdb370bf1fbc76'; image = 'dotnet/aspnet:10.0-noble-chiseled-extra'; dotnet = '10.0.15'; sdk = ''; published = '2026-11-24' }
        @{ d = 'sha256:cae5b962bfb786606def03d250c6a645cc98839095c89e806e4bd8978a68115b'; image = 'dotnet/aspnet:10.0-noble-chiseled-extra'; dotnet = '10.0.15'; sdk = ''; published = '2026-11-10' })) {
    if (-not $script:SitBaseImageVersions.ContainsKey($sitHist.d)) { $script:SitBaseImageVersions[$sitHist.d] = @{ image = $sitHist.image; dotnet = $sitHist.dotnet; sdk = $sitHist.sdk; published = $sitHist.published } }
}
Remove-Variable sitHist

# ---- how a person reads an IMAGE update (1.2.37, SEC-LANGUAGE-1 part 1; owner 2026-12-08: "img sec img must never be
# referenced to an int solution number") - Microsoft's image + version + Microsoft's release time, NEVER the four-part
# <base>.N, which stays a machine field (version keys, tags, task ids) -----------------------------------------------------
$script:SitFourPartRx = '(?<![\d.])\d+\.\d+\.\d+\.\d+(?!\.?\d)'   # a sentence's full stop may follow it
function Find-SitFourPartNumber {
    <# Pure. The four-part numbers (like 1.2.36.1) in -Text: what a person-read text about an image update must never carry. #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    @([regex]::Matches("$Text", $script:SitFourPartRx) | ForEach-Object { $_.Value })
}
function Get-SitImageDiffDigests {
    <# Pure. The base digests an image-only release moves TO: the FROM lines its imageDiff adds (image-only.json, New-SitImageDiff:
       { files: [{ path, removed, added }] }), in order, unique. #>
    param($ImageDiff)
    $seen = [System.Collections.Generic.List[string]]::new()
    $get = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { $o[$k] } } elseif ($o -and $o.PSObject.Properties[$k]) { $o.$k } }   # strict-mode safe
    foreach ($f in @(& $get $ImageDiff 'files')) {
        if (-not $f) { continue }
        foreach ($l in @(& $get $f 'added')) { if ("$l" -match '^\s*FROM\s+\S+@(sha256:[0-9a-f]{64})' -and -not $seen.Contains($Matches[1])) { $seen.Add($Matches[1]) } }
    }
    @($seen)
}
function Get-SitImageUpdateName {
    <# Pure. The name of an image update as a person reads it, from the Microsoft base digests it moves to (-Digests) and the
       one digest table (-Versions): "Microsoft's .NET 10.0.16 images dotnet/sdk:10.0-noble and
       dotnet/aspnet:10.0-noble-chiseled-extra (released by Microsoft 2026-12-08)". A digest not in the table is named by its
       image (-Names: digest -> 'repo:tag', when known) and the first 12 hex of the digest - never a guessed version. '' when
       no digest is given. Never a ScheduleIT version. #>
    param([AllowEmptyCollection()][string[]]$Digests = @(), [hashtable]$Names = @{}, [hashtable]$Versions = $script:SitBaseImageVersions)
    $ds = @($Digests | Where-Object { "$_" -match '^sha256:[0-9a-f]{64}$' } | Select-Object -Unique)
    if (-not $ds) { return '' }
    $known = @($ds | Where-Object { $Versions.ContainsKey($_) } | ForEach-Object { $Versions[$_] })
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($g in @($known | Group-Object { "$($_.dotnet)" })) {
        $imgs = @($g.Group | ForEach-Object { "$($_.image)" } | Select-Object -Unique)
        $when = @($g.Group | ForEach-Object { "$($_.published)" } | Where-Object { $_ } | Sort-Object -Unique)
        $parts.Add("Microsoft's .NET $($g.Name) image$(if ($imgs.Count -gt 1) { 's' }) $($imgs -join ' and ')$(if ($when) { " (released by Microsoft $($when -join ' and '))" })")
    }
    foreach ($d in @($ds | Where-Object { -not $Versions.ContainsKey($_) })) {
        $n = if ($Names.ContainsKey($d)) { "$($Names[$d])" -replace '^mcr\.microsoft\.com/', '' } else { 'base image' }
        $parts.Add("Microsoft's $n ($($d.Substring(7, 12)))")
    }
    $parts -join '; '
}
function Get-SitImageUpdateLabel {
    <# Pure. "the image update to <Get-SitImageUpdateName>" - or "the image update" when the name is not known (an older
       record). For the lines, audits and records a person reads about an image-only release. #>
    param([AllowEmptyString()][AllowNull()][string]$Name)
    if ("$Name".Trim()) { "the image update to $("$Name".Trim())" } else { 'the image update' }
}

function Get-SitBaseImagePins {
    <# Pure. The base image each part is BUILT on by these Dockerfiles (-Dockerfiles @{ 'cloud/Dockerfile' =
       '<text>'; ... }): the LAST FROM line on mcr.microsoft.com (a multi-stage build runs on its final stage - the portal's
       aspnet image, not its sdk build stage), with its Microsoft versions from -Versions (default: the one table).
       -> @{ <part> = [ordered]@{ part; repo (the install's image repository); image (mcr repo:tag); digest; dotnet; sdk } };
       a part whose Dockerfile is missing or pins no digest is left out (never guessed). #>
    param([Parameter(Mandatory)][hashtable]$Dockerfiles, [hashtable]$Versions = $script:SitBaseImageVersions)
    $out = @{}
    foreach ($p in $script:SitBaseImageParts) {
        $t = $Dockerfiles[$p.file]
        if (-not $t) { continue }
        $f = @(ConvertFrom-SitDockerfileFrom -Text $t)
        if (-not $f) { continue }
        $last = $f[-1]
        if ($last.digest -notmatch '^sha256:[0-9a-f]{64}$') { continue }
        $v = $Versions[$last.digest]
        $out[$p.part] = [ordered]@{ part = $p.part; repo = $p.repo; image = "$($last.repo)$(if ($last.tag) { ":$($last.tag)" })"; digest = $last.digest
            dotnet = $(if ($v) { "$($v.dotnet)" } else { '' }); sdk = $(if ($v) { "$($v.sdk)" } else { '' }) }
    }
    $out
}
function Get-SitComponentPart {
    <# Pure. Which part's image a deployed component runs: ca-sit-web = the portal; caj-sit-imagepatch = the image-patch job;
       a script-package job (named in -PkgJobs, or caj-sit-pkg-*) = the package runner; any other caj-sit-* = the cloud
       jobs image. '' = not a ScheduleIT component. #>
    param([Parameter(Mandatory)][string]$Name, [string[]]$PkgJobs = @())
    $n = $Name.ToLowerInvariant()
    if ($n -eq 'ca-sit-web') { return 'portal' }
    if ($n -eq 'caj-sit-imagepatch') { return 'imagepatch' }
    if ($n -in @($PkgJobs | ForEach-Object { "$_".ToLowerInvariant() }) -or $n -like 'caj-sit-pkg-*') { return 'pkgrun' }
    if ($n -like 'caj-sit-*') { return 'jobs' }
    ''
}
function New-SitRunningImages {
    <# Pure. The heartbeat's Update.runningImages (1.2.31 (n)) in EXACTLY the shape Invardia's validator takes (heartbeatstate.ts
       SEC-LANE-1 + IMAGE-NO-VERSION-1, a closed object - an unknown key would drop the whole field): per component
       { component (the job / app name), repo (the install's image repository, e.g. sit-jobs - the field allows no ':' so
       the tag is not in it), digest (the RUNNING image's own manifest digest in the install's registry), dotnet (the base
       image's .NET runtime version, from the one table), readUtc (the time the record was written), baseRepo
       ('mcr.microsoft.com/<repo>:<tag>' of the Microsoft base, from the one table), baseDigest (the Microsoft BASE image's
       digest the component's image was BUILT from) }.
       RING0-REAL-IMAGES-1 (b) (1.2.47, lane l47d; Invardia 2026-12-10): `digest` was the BASE digest until 1.2.46 - wrong;
       it is now the running image's manifest digest (the record's `digest`, resolved by caj-sit-updater from the install's
       own registry for the record's tag: Set-SitRunningDigests), sent ONLY while it belongs to the record's current tag
       (digestTag = tag); the base moved to baseRepo / baseDigest. The tag itself has no key in Invardia's closed item.
       1.2.31 review M1: ONLY from what the writers of the images RECORDED (-Records = releases/running-images.json
       .components: name -> { repo; tag; base; recordedUtc; by [; digest; digestTag] } - Merge-SitImageRecords keeps the
       newest per component), never from the release's Dockerfile pins: at a customer the images change only at a deploy
       and by caj-sit-imagepatch. A component whose record names neither a base nor a running digest is LEFT OUT.
       -Components: the components to report (the watcher's list); empty = every recorded one. Unique, sorted, at most 40. #>
    param([string[]]$Components = @(), $Records = @{}, [hashtable]$Versions = $script:SitBaseImageVersions)
    $rec = @{}
    if ($Records -is [System.Collections.IDictionary]) { foreach ($k in $Records.Keys) { $rec["$k".ToLowerInvariant()] = $Records[$k] } }
    elseif ($Records) { foreach ($p in $Records.PSObject.Properties) { $rec["$($p.Name)".ToLowerInvariant()] = $p.Value } }
    $want = @($Components | Where-Object { $_ } | ForEach-Object { "$_".Trim().ToLowerInvariant() })
    if (-not $want.Count) { $want = @($rec.Keys) }
    $names = [string[]]@([Linq.Enumerable]::Distinct([string[]]@($want)))
    [Array]::Sort($names, [StringComparer]::Ordinal)   # ordinal: the same order on every machine and culture
    $items = foreach ($c in $names) {
        if ($c -notmatch '^[a-z0-9][a-z0-9._-]{0,79}$' -or -not $rec.ContainsKey($c)) { continue }
        $r = $rec[$c]
        $g = { param($k) if ($r -is [System.Collections.IDictionary]) { "$($r[$k])" } elseif ($r.PSObject.Properties[$k]) { "$($r.$k)" } else { '' } }
        $base = & $g 'base'; $repo = & $g 'repo'
        $baseOk = $base -cmatch '^sha256:[0-9a-f]{64}$'
        # the running digest counts only while it was read for the record's CURRENT tag (a newer record = read again)
        $run = & $g 'digest'
        $runOk = $run -cmatch '^sha256:[0-9a-f]{64}$' -and "$(& $g 'tag')" -and [string]::Equals((& $g 'digestTag'), (& $g 'tag'), [StringComparison]::Ordinal)
        if ((-not $baseOk -and -not $runOk) -or $repo -notmatch '^[a-z0-9][a-z0-9._/-]{0,79}$') { continue }
        $t = ConvertTo-SitRecordTime (& $g 'recordedUtc')
        if (-not $t) { continue }
        $i = [ordered]@{ component = $c; repo = $repo }
        if ($runOk) { $i.digest = $run }
        $v = if ($baseOk) { $Versions[$base] } else { $null }
        if ($v -and "$($v.dotnet)" -match '^[0-9A-Za-z.+-]{1,50}$') { $i.dotnet = "$($v.dotnet)" }
        $i.readUtc = $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        if ($v -and "$($v.image)" -match '^[a-z0-9][a-z0-9._/-]{0,150}(:[A-Za-z0-9._-]{1,128})?$') { $i.baseRepo = "mcr.microsoft.com/$($v.image)" }
        if ($baseOk) { $i.baseDigest = $base }
        # RING0-REAL-IMAGES-1 (c) (1.2.48; Invardia 1.0.1765: runningImages[].commit, 7-40 lower-case hex, soft): the commit the
        # running image was BUILT from = its tag's commit (an image patch's '-p<yyyyMMddHHmm>' keeps it; a '-dirty' / timestamp
        # tag names none and the key is left out, never guessed)
        $tc = ("$(& $g 'tag')" -split '-p\d{12}$')[0]
        if ($tc -cmatch '^[0-9a-f]{7,40}$') { $i.commit = $tc }
        $i
    }
    @($items | Select-Object -First 40)
}

# ---------------------------------------------------------------- the image records (1.2.31 review M1)
# What each component RUNS, recorded by the writer that set its image, after it read the image back: the deploys (install /
# Deploy-SitCloudJobs / Deploy-SitWeb / Deploy-SitImagePatchJob) and caj-sit-imagepatch (a proven patch, a self-update).
# ONE place the watcher reads with the rights it holds: the blob releases/running-images.json (the watcher: Blob Data Reader on
# releases). The deploy identity writes it directly. caj-sit-imagepatch holds no storage and (at a customer) no SQL right, so
# it records on caj-sit-updater's tags (where its release record already lives: sit-img-<repo> + sit-img-<repo>-on) and the
# updater copies them into the blob on its next run (its Blob Data Contributor on releases; never latest.json) - the same
# path as the self-update record (releases/imagepatch-self.json). No new right anywhere.
$script:SitImageRecordBlob = 'running-images.json'
function ConvertTo-SitRecordTime($Value) {
    # a record's time -> UTC [datetime], or $null (pure)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $p = [datetime]::MinValue
    if ("$Value" -and [datetime]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal', [ref]$p) -and $p.Year -ge 2020) { return $p }
    $null
}
function Get-SitDockerfileBase {
    <# Pure. The base a Dockerfile BUILDS its image on: the LAST FROM on mcr.microsoft.com (the runtime stage), pinned by
       digest -> 'sha256:<64 hex>'; '' when it names none or pins no digest (the record then names no base: never guessed). #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if (-not $Text) { return '' }
    $f = @(ConvertFrom-SitDockerfileFrom -Text $Text)
    if (-not $f -or $f[-1].digest -notmatch '^sha256:[0-9a-f]{64}$') { return '' }
    $f[-1].digest
}
function New-SitImageRecord {
    <# Pure. One record: the image -Repo:-Tag set on -Components, built FROM -Base ('' = not known: the components are then
       left out of the heartbeat, never reported on an older record), by -By at -NowUtc. -Source 'layers' (1.2.33 l33e):
       proven by the image's layers (Find-SitLayerBase), not set by a writer - Merge-SitImageRecords never lets it replace
       an existing record. #>
    param([Parameter(Mandatory)][string]$Repo, [AllowEmptyString()][string]$Tag = '', [AllowEmptyString()][string]$Base = '', [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Components,
          [Parameter(Mandatory)][string]$By, [datetime]$NowUtc = [datetime]::UtcNow, [switch]$Partial, [ValidateSet('', 'layers')][string]$Source = '')
    if ($Repo -notmatch '^[a-z0-9][a-z0-9._/-]{0,79}$') { throw "image record: '$Repo' is not an image repository" }
    $o = [ordered]@{ repo = $Repo; tag = "$Tag"; base = $(if ($Base -match '^sha256:[0-9a-f]{64}$') { $Base } else { '' })
        components = @($Components | Where-Object { $_ } | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Select-Object -Unique)
        recordedUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); by = $By; partial = [bool]$Partial }
    if ($Source) { $o.source = $Source }
    $o
}
function ConvertTo-SitImageRecordTags {
    <# Pure. A record as caj-sit-updater's tags (each value <= 256): sit-img-<repo> = '<tag>;<base hex or ->;<yyyyMMddTHHmmssZ>;<by>'
       and sit-img-<repo>-on = the components, comma-separated (caj-sit-X -> X, ca-sit-X -> @X); a list that does not fit
       ends in '+' (partial: the copy then drops the repository's other, older components - never left on an old record). #>
    param([Parameter(Mandatory)]$Record)
    $hex = if ("$($Record.base)" -match '^sha256:([0-9a-f]{64})$') { $Matches[1] } else { '-' }
    $t = ConvertTo-SitRecordTime $Record.recordedUtc
    $by = ("$($Record.by)" -replace '[^A-Za-z0-9._-]', '')
    $v = "$($Record.tag -replace '[^A-Za-z0-9._-]', '');$hex;$($t.ToString("yyyyMMdd'T'HHmmss'Z'"));$by"
    if ($v.Length -gt 256) { $v = $v.Substring(0, 256) }
    $short = @($Record.components | ForEach-Object { $n = "$_"; if ($n -like 'caj-sit-*') { $n.Substring(8) } elseif ($n -like 'ca-sit-*') { '@' + $n.Substring(7) } else { $n } })
    $on = ''; $partial = [bool]$Record.partial
    foreach ($s in $short) { $next = if ($on) { "$on,$s" } else { $s }; if ($next.Length -gt 254) { $partial = $true; break }; $on = $next }
    if ($partial) { $on += '+' }
    @{ "sit-img-$($Record.repo)" = $v; "sit-img-$($Record.repo)-on" = $on }
}
function ConvertFrom-SitImageRecordTags {
    <# Pure. caj-sit-updater's tags -> the image records on them (ConvertTo-SitImageRecordTags), malformed ones left out. #>
    param($Tags)
    $all = @{}
    if ($Tags -is [System.Collections.IDictionary]) { foreach ($k in $Tags.Keys) { $all["$k"] = "$($Tags[$k])" } }
    elseif ($Tags) { foreach ($p in $Tags.PSObject.Properties) { $all[$p.Name] = "$($p.Value)" } }
    foreach ($k in @($all.Keys | Where-Object { $_ -match '^sit-img-([a-z0-9][a-z0-9._-]{0,60})$' -and $_ -notlike '*-on' } | Sort-Object)) {
        $repo = $k.Substring(8)
        if ($all[$k] -notmatch '^([A-Za-z0-9._-]{0,128});([0-9a-f]{64}|-);(\d{8}T\d{6}Z);([A-Za-z0-9._-]{0,60})$') { continue }
        $tag = $Matches[1]; $hex = $Matches[2]; $at = [datetime]::ParseExact($Matches[3], "yyyyMMdd'T'HHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal'); $by = $Matches[4]
        $on = "$($all["$k-on"])"; $partial = $on.EndsWith('+'); $on = $on.TrimEnd('+')
        $comps = @($on -split ',' | Where-Object { $_ } | ForEach-Object { if ($_.StartsWith('@')) { 'ca-sit-' + $_.Substring(1) } elseif ($_ -like 'caj-*' -or $_ -like 'ca-*') { $_ } else { "caj-sit-$_" } })
        if (-not $comps -and -not $partial) { continue }
        New-SitImageRecord -Repo $repo -Tag $tag -Base $(if ($hex -ne '-') { "sha256:$hex" } else { '' }) -Components $comps -By $(if ($by) { $by } else { 'tags' }) -NowUtc $at -Partial:$partial
    }
}
function Merge-SitImageRecords {
    <# Pure. The running-images state (@{ components = @{ name = { repo; tag; base; recordedUtc; by } } }) with -Records merged:
       per component the NEWEST record wins (an older or equal one changes nothing, so a copy taken again is harmless); a
       partial record also drops the repository's older components it does not name. A record's time is capped at -NowUtc +
       5 min (review round 2: a record dated in the future would otherwise win over every real one until that time).
       -> @{ State; Changed } #>
    param($State, [object[]]$Records = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $cap = $NowUtc.ToUniversalTime().AddMinutes(5)
    $comps = [ordered]@{}
    $src = if ($State -is [System.Collections.IDictionary]) { $State['components'] } elseif ($State) { $State.components } else { $null }
    if ($src -is [System.Collections.IDictionary]) { foreach ($k in $src.Keys) { $comps["$k"] = $src[$k] } } elseif ($src) { foreach ($p in $src.PSObject.Properties) { $comps[$p.Name] = $p.Value } }
    $get = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { $o[$k] } elseif ($o -and $o.PSObject.Properties[$k]) { $o.$k } else { $null } }
    $changed = $false
    foreach ($r in @($Records | Where-Object { $_ })) {
        $t = ConvertTo-SitRecordTime $r.recordedUtc
        if (-not $t) { continue }
        if ($t -gt $cap) { $t = $cap }
        $byLayers = "$(& $get $r 'source')" -eq 'layers'
        foreach ($c in @($r.components)) {
            # 1.2.33 (l33e): a record proven by layers only fills a component that has NO record - never replaces one
            if ($byLayers -and $comps.Contains("$c")) { continue }
            $old = $comps[$c]; $ot = if ($old) { ConvertTo-SitRecordTime (& $get $old 'recordedUtc') } else { $null }
            if ($ot -and $ot -gt $cap) { $ot = $null }   # a stored time in the future is not believed: the new record wins
            # 1.2.33 release review round 1 (minor 3): a real record (a deploy's or a patch's read-back) ALWAYS replaces one
            # proven by layers, whatever the times - the layer proof only stands in until an image is really recorded
            $oldByLayers = $old -and "$(& $get $old 'source')" -eq 'layers'
            if ($ot -and $ot -ge $t -and -not (-not $byLayers -and $oldByLayers)) { continue }
            $comps[$c] = [ordered]@{ repo = "$($r.repo)"; tag = "$($r.tag)"; base = "$($r.base)"; recordedUtc = $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); by = "$($r.by)" }
            if ($byLayers) { $comps[$c].source = 'layers' }
            $changed = $true
        }
        if ($r.partial) {
            foreach ($k in @($comps.Keys)) {
                if ($k -in @($r.components) -or "$(& $get $comps[$k] 'repo')" -ne "$($r.repo)") { continue }
                $ot = ConvertTo-SitRecordTime (& $get $comps[$k] 'recordedUtc')
                if (-not $ot -or $ot -lt $t) { $comps.Remove($k); $changed = $true }
            }
        }
    }
    @{ State = [ordered]@{ components = $comps }; Changed = $changed }
}
function Update-SitImageRecordBlob {
    <# Read releases/running-images.json, merge -Records (Merge-SitImageRecords), write it back only when it changed, with the
       read ETag (a concurrent writer -> read again, at most 3 tries). Seams: -Read (-> @{ Content; ETag } or $null), -Write
       (param($Text, $ETag) -> throws on a lost race). -> @{ Changed; State } #>
    param([string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [object[]]$Records = @(), [scriptblock]$Read, [scriptblock]$Write)
    if (-not $Read) { $Read = { Get-SitBlob -Account $Account -Container releases -Name $script:SitImageRecordBlob -Auth $Auth } }
    if (-not $Write) { $Write = { param($Text, $ETag) if ($ETag) { Set-SitBlob -Account $Account -Container releases -Name $script:SitImageRecordBlob -Content $Text -IfMatch $ETag -Auth $Auth | Out-Null } else { Set-SitBlob -Account $Account -Container releases -Name $script:SitImageRecordBlob -Content $Text -IfNoneMatch '*' -Auth $Auth | Out-Null } } }
    for ($i = 1; ; $i++) {
        $b = & $Read
        $cur = if ($b -and $b.Content) { try { $b.Content | ConvertFrom-Json -AsHashtable } catch { $null } } else { $null }
        $m = Merge-SitImageRecords -State $cur -Records $Records
        if (-not $m.Changed) { return @{ Changed = $false; State = $m.State } }
        try { & $Write ($m.State | ConvertTo-Json -Depth 6 -Compress) $(if ($b) { $b.ETag } else { '' }); return @{ Changed = $true; State = $m.State } }
        catch { if ($i -ge 3) { throw } }
    }
}
# ---- RING0-REAL-IMAGES-1 (b) (1.2.47, lane l47d; Invardia 2026-12-10): the RUNNING image's own digest per component. The
# writers record repo + tag (+ the base); caj-sit-updater reads the manifest digest of <repo>:<tag> from the install's OWN
# registry (Invoke-SitAcrRead, its AcrPull - no new right) and keeps it on the record as digest + digestTag, so the
# heartbeat's runningImages.digest is what RUNS (until 1.2.46 it was the base digest). A record replaced by a newer tag
# carries no digest (Merge-SitImageRecords writes the writer's fields only) and is read again.
function Select-SitRunningDigestDue {
    <# Pure. The components of -State (running-images.json: @{ components = @{ name = record } }) whose running digest is
       not known for their CURRENT tag -> @( @{ Component; Repo; Tag } ), sorted by name. A record without a usable tag (an
       image set by -SkipBuild, or a digest reference) is left out. #>
    param($State)
    $get = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { $o[$k] } elseif ($o -and $o.PSObject.Properties[$k]) { $o.$k } else { $null } }
    $src = & $get $State 'components'
    $names = [string[]]@(if ($src -is [System.Collections.IDictionary]) { @($src.Keys) } elseif ($src) { @($src.PSObject.Properties.Name) })
    [Array]::Sort($names, [StringComparer]::Ordinal)   # ordinal: the same order on every machine and culture
    @(foreach ($n in $names) {
            $r = & $get $src $n
            $repo = "$(& $get $r 'repo')"; $tag = "$(& $get $r 'tag')"
            if ($repo -cnotmatch '^[a-z0-9][a-z0-9._/-]{0,79}$' -or $tag -cnotmatch '^[A-Za-z0-9._-]{1,128}$') { continue }
            if ("$(& $get $r 'digest')" -cmatch '^sha256:[0-9a-f]{64}$' -and "$(& $get $r 'digestTag')" -ceq $tag) { continue }
            [pscustomobject]@{ Component = "$n"; Repo = $repo; Tag = $tag }
        })
}
function Set-SitRunningDigests {
    <# The running digests of -State's due components (Select-SitRunningDigestDue) through -Resolve (param($Repo, $Tag) ->
       'sha256:<64 hex>', the install's own registry; tests pass a fake), ONE read per repo:tag. A read that fails or answers
       no digest leaves that component as it was (a WARN line; the next run reads again) - never a guessed digest.
       -> @{ State; Changed; Lines (@{ Text; Level }) } #>
    param($State, [Parameter(Mandatory)][scriptblock]$Resolve)
    $get = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { $o[$k] } elseif ($o -and $o.PSObject.Properties[$k]) { $o.$k } else { $null } }
    $comps = [ordered]@{}
    $src = & $get $State 'components'
    if ($src -is [System.Collections.IDictionary]) { foreach ($k in $src.Keys) { $comps["$k"] = $src[$k] } } elseif ($src) { foreach ($p in $src.PSObject.Properties) { $comps[$p.Name] = $p.Value } }
    $due = @(Select-SitRunningDigestDue -State @{ components = $comps })
    $cache = @{}; $lines = [System.Collections.Generic.List[object]]::new(); $changed = $false
    foreach ($d in $due) {
        $key = "$($d.Repo):$($d.Tag)"
        if (-not $cache.ContainsKey($key)) {
            $cache[$key] = try { "$(& $Resolve $d.Repo $d.Tag)".Trim() } catch { $lines.Add(@{ Text = "running image digest: $key could not be read ($((("$($_.Exception.Message)" -split "`n")[0]))) - the next run reads again"; Level = 'WARN' }); '' }
        }
        $dig = $cache[$key]
        if ($dig -cnotmatch '^sha256:[0-9a-f]{64}$') { continue }
        $old = $comps[$d.Component]; $n = [ordered]@{}
        if ($old -is [System.Collections.IDictionary]) { foreach ($k in $old.Keys) { $n["$k"] = $old[$k] } } else { foreach ($p in $old.PSObject.Properties) { $n[$p.Name] = $p.Value } }
        $n.digest = $dig; $n.digestTag = $d.Tag
        $comps[$d.Component] = $n; $changed = $true
    }
    if ($changed) { $lines.Add(@{ Text = "running image digests read: $(@($due | Where-Object { "$($cache["$($_.Repo):$($_.Tag)"])" -cmatch '^sha256:' } | ForEach-Object { "$($_.Component) $($_.Repo):$($_.Tag) $($cache["$($_.Repo):$($_.Tag)"].Substring(0, 19))" }) -join '; ')"; Level = 'OK' }) }
    @{ State = [ordered]@{ components = $comps }; Changed = $changed; Lines = @($lines) }
}
function Update-SitRunningDigestBlob {
    <# Read releases/running-images.json, add the running digests (Set-SitRunningDigests), write it back only when it changed,
       with the read ETag (a concurrent writer -> read again, at most 3 tries) - the pattern of Update-SitImageRecordBlob.
       Seams: -Read (-> @{ Content; ETag } or $null), -Write (param($Text, $ETag) -> throws on a lost race). -> @{ Changed;
       State; Lines } #>
    param([string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' }, [Parameter(Mandatory)][scriptblock]$Resolve, [scriptblock]$Read, [scriptblock]$Write)
    if (-not $Read) { $Read = { Get-SitBlob -Account $Account -Container releases -Name $script:SitImageRecordBlob -Auth $Auth } }
    if (-not $Write) { $Write = { param($Text, $ETag) Set-SitBlob -Account $Account -Container releases -Name $script:SitImageRecordBlob -Content $Text -IfMatch $ETag -Auth $Auth | Out-Null } }
    for ($i = 1; ; $i++) {
        $b = & $Read
        if (-not $b -or -not $b.Content) { return @{ Changed = $false; State = $null; Lines = @() } }   # no record yet: nothing to read
        $cur = try { $b.Content | ConvertFrom-Json -AsHashtable } catch { $null }
        $m = Set-SitRunningDigests -State $cur -Resolve $Resolve
        if (-not $m.Changed) { return @{ Changed = $false; State = $m.State; Lines = $m.Lines } }
        try { & $Write ($m.State | ConvertTo-Json -Depth 6 -Compress) "$($b.ETag)"; return @{ Changed = $true; State = $m.State; Lines = $m.Lines } }
        catch { if ($i -ge 3) { throw } }
    }
}
$script:SitMcrAccept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

function ConvertFrom-SitDockerfileFrom {
    <# A Dockerfile's text -> one object per FROM line on mcr.microsoft.com: registry repo, tag, digest, stage name. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    foreach ($m in [regex]::Matches($Text, '(?im)^[ \t]*FROM[ \t]+(?:--platform=\S+[ \t]+)?(\S+)(?:[ \t]+AS[ \t]+(\S+))?[ \t]*$')) {
        $ref = $m.Groups[1].Value
        $r = [regex]::Match($ref, '^mcr\.microsoft\.com/([^:@]+)(?::([^@]+))?(?:@(sha256:[0-9a-f]{64}))?$')
        if (-not $r.Success) { continue }   # another registry is not a Microsoft base image
        [pscustomobject]@{ repo = $r.Groups[1].Value; tag = $r.Groups[2].Value; digest = $r.Groups[3].Value; stage = $m.Groups[2].Value }
    }
}

function New-SitMcrFetch {
    <# The real registry read: anonymous GET on mcr.microsoft.com, the digest header + the body as text. #>
    return {
        param([string]$Path, [string]$Accept)
        $r = Invoke-WebRequest -Uri "https://mcr.microsoft.com$Path" -Headers @{ Accept = $Accept } -TimeoutSec 30 -MaximumRedirection 5
        $ms = [IO.MemoryStream]::new(); $r.RawContentStream.Position = 0; $r.RawContentStream.CopyTo($ms)
        [pscustomobject]@{ digest = "$(@($r.Headers['Docker-Content-Digest'])[0])"; content = [Text.Encoding]::UTF8.GetString($ms.ToArray()) }
    }
}

function Get-SitImageDetail {
    <#
      One image reference (repo + tag or digest) -> its index digest, Microsoft's publish time and the .NET versions of the
      linux/amd64 image. $Cache (hashtable) keeps repeated reads of the same reference to one call.
    #>
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Reference, [Parameter(Mandatory)][scriptblock]$Fetch, [hashtable]$Cache = @{})
    $key = "$Repo@$Reference"
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    $top = & $Fetch "/v2/$Repo/manifests/$Reference" $script:SitMcrAccept
    $doc = $top.content | ConvertFrom-Json
    $digest = if ($top.digest) { "$($top.digest)" } elseif ($Reference -match '^sha256:') { $Reference } else { '' }
    $manifest = $doc
    if ($doc.PSObject.Properties['manifests']) {
        # a multi-platform index: the linux/amd64 image (what Azure Container Apps runs)
        $one = @($doc.manifests | Where-Object { $_.platform.os -eq 'linux' -and $_.platform.architecture -eq 'amd64' })[0]
        if (-not $one) { throw "$Repo@$Reference has no linux/amd64 image" }
        $manifest = (& $Fetch "/v2/$Repo/manifests/$($one.digest)" $script:SitMcrAccept).content | ConvertFrom-Json
    }
    if (-not $manifest.config.digest) { throw "$Repo@$Reference has no image config" }
    $raw = (& $Fetch "/v2/$Repo/blobs/$($manifest.config.digest)" 'application/octet-stream').content
    $cfg = $raw | ConvertFrom-Json
    # `created` in UTC (ConvertFrom-Json may have turned the ISO text into a DateTime)
    $c = $cfg.created
    $created = if ($c -is [datetime]) { $c.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } elseif ($c) { "$c" } else { '' }
    $envs = @{}; foreach ($e in @($cfg.config.Env)) { if ("$e" -match '^([A-Z_]+)=(.*)$') { $envs[$Matches[1]] = $Matches[2] } }
    $r = [pscustomobject]@{ digest = $digest; created = $created; dotnet = "$($envs['DOTNET_VERSION'])"; aspnet = "$($envs['ASPNET_VERSION'])"; sdk = "$($envs['DOTNET_SDK_VERSION'])" }
    $Cache[$key] = $r
    $r
}

function Get-SitBaseImages {
    <#
      The base-image state of every part: -Dockerfiles @{ 'web/Dockerfile' = '<text>'; ... } (a missing file -> that part
      is "unknown"). Returns @{ checkedUtc; parts = @(...) }; ConvertTo-Json -Compress it for SIT_BASE_IMAGES.
    #>
    param([Parameter(Mandatory)][hashtable]$Dockerfiles, [scriptblock]$Fetch = (New-SitMcrFetch), [datetime]$Now = [datetime]::UtcNow)
    $cache = @{}
    $rows = foreach ($p in $script:SitBaseImageParts) {
        $text = $Dockerfiles[$p.file]
        $froms = if ($text) { @(ConvertFrom-SitDockerfileFrom -Text $text) } else { @() }
        if (-not $froms) { [pscustomobject]@{ part = $p.part; label = $p.label; image = ''; state = 'unknown'; error = 'no Microsoft base image found in its Dockerfile' }; continue }
        foreach ($f in $froms) {
            $label = if ($froms.Count -gt 1) { "$($p.label) ($(if ($f.stage -match 'build') { 'build' } else { 'runtime' }))" } else { $p.label }
            $row = [ordered]@{ part = $p.part; label = $label; image = "$($f.repo):$($f.tag)"; digest = $f.digest; dotnet = ''; aspnet = ''; sdk = ''; published = ''; state = 'unknown'; newestDigest = ''; newestPublished = ''; error = '' }
            try {
                if (-not $f.digest) { throw 'not pinned by digest' }
                $pin = Get-SitImageDetail -Repo $f.repo -Reference $f.digest -Fetch $Fetch -Cache $cache
                $row.dotnet = $pin.dotnet; $row.aspnet = $pin.aspnet; $row.sdk = $pin.sdk; $row.published = $pin.created
                if (-not $f.tag) { throw 'no tag to compare with' }
                $cur = Get-SitImageDetail -Repo $f.repo -Reference $f.tag -Fetch $Fetch -Cache $cache
                if (-not $cur.digest) { throw "the registry did not name the current digest of $($f.tag)" }
                $row.newestDigest = $cur.digest; $row.newestPublished = $cur.created
                $row.state = if ($cur.digest -eq $f.digest) { 'current' } else { 'behind' }
            } catch { $row.error = "$($_.Exception.Message)".Substring(0, [math]::Min(160, "$($_.Exception.Message)".Length)) }
            [pscustomobject]$row
        }
    }
    [ordered]@{ checkedUtc = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); parts = @($rows) }
}

function ConvertTo-SitBaseImagesSetting {
    <# The compact form the portal reads (SIT_BASE_IMAGES): short digests, empty fields left out. #>
    param([Parameter(Mandatory)]$State)
    $short = { param($d) if ($d -match '^sha256:([0-9a-f]{12})') { "sha256:$($Matches[1])" } else { "$d" } }
    $parts = foreach ($r in $State.parts) {
        $o = [ordered]@{}
        foreach ($pp in $r.PSObject.Properties) {
            $k = $pp.Name; $v = if ($k -in 'digest', 'newestDigest') { & $short $pp.Value } else { $pp.Value }
            if ("$v") { $o[$k] = "$v" }
        }
        $o
    }
    ConvertTo-Json -InputObject ([ordered]@{ checkedUtc = $State.checkedUtc; parts = @($parts) }) -Depth 5 -Compress
}

# ---------------------------------------------------------------- proof by layers (1.2.33 lane l33e)
# The images of an install built BEFORE the image records (1.2.31) were never rebuilt, so no record names their base and the
# heartbeat left them out (Invardia's Security images page: "Not known"). Their base is PROVEN - never guessed - when a
# candidate Microsoft base's full, ordered layer list (linux/amd64) equals the first N layers of the image that runs, read
# from the install's OWN registry. Candidates: the release's Dockerfile pin for the component's part, every digest of the one
# table above, and the digest an older image patch named on the resource (sit-patch-base). The layers compare as the
# manifest's (compressed) digests, else as the config's rootfs.diff_ids (uncompressed): an ACR build re-pushes the base
# layers with other compressed digests (caj-sit-imagepatch's first live run, 2026-11-27), so the uncompressed ids are what
# match there. A full match -> ONE record like a deploy's, source 'layers'; a partial match, no match or two different
# bases that match equally -> no record. caj-sit-updater runs it (its AcrPull on the install's registry for the image, its
# existing ARM reads for which image a component runs, its Blob Data Contributor on releases for the record) once a day per
# component, only while that component has no record (Invoke-SitLayerProof).
$script:SitLayerProofBlob = 'image-layer-proof.json'
function Test-SitLayerPrefix {
    <# Pure. $true when -Base (a base image's ordered layers) is EXACTLY the first N layers of -Image (each sha256:<64 hex>);
       an empty base, a malformed id or an image with fewer layers = $false. #>
    param([AllowEmptyCollection()][AllowNull()][string[]]$Base = @(), [AllowEmptyCollection()][AllowNull()][string[]]$Image = @())
    $b = @($Base | Where-Object { $null -ne $_ }); $i = @($Image | Where-Object { $null -ne $_ })
    if (-not $b.Count -or $i.Count -lt $b.Count) { return $false }
    for ($n = 0; $n -lt $b.Count; $n++) {
        if ("$($b[$n])" -cnotmatch '^sha256:[0-9a-f]{64}$' -or -not [string]::Equals("$($b[$n])", "$($i[$n])", [StringComparison]::Ordinal)) { return $false }
    }
    $true
}
function Select-SitPlatformManifest {
    <# Pure. A manifest document (parsed): an index (multi-arch) -> the digest of its linux/amd64 image manifest (what Azure
       Container Apps runs); an image manifest -> ''. An index without linux/amd64 throws. #>
    param([Parameter(Mandatory)]$Manifest)
    $isIndex = if ($Manifest -is [System.Collections.IDictionary]) { $Manifest.Contains('manifests') } else { [bool]$Manifest.PSObject.Properties['manifests'] }
    if (-not $isIndex) { return '' }
    $one = @(@($Manifest.manifests) | Where-Object { $_ -and "$($_.platform.os)" -eq 'linux' -and "$($_.platform.architecture)" -eq 'amd64' })
    if (-not $one -or "$($one[0].digest)" -notmatch '^sha256:[0-9a-f]{64}$') { throw 'the index has no linux/amd64 image' }
    "$($one[0].digest)"
}
function Read-SitImageLayers {
    <# One image (-Repo + -Reference = tag or digest) through -Fetch (param($Path, $Accept) -> @{ digest; content }, the shape of
       New-SitMcrFetch) -> @{ Digest (the reference's own digest); Platform (the linux/amd64 manifest's digest); Layers (the
       manifest's ordered layer digests); DiffIds (the config's rootfs.diff_ids; empty when the config cannot be read) }. #>
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Reference, [Parameter(Mandatory)][scriptblock]$Fetch)
    $top = & $Fetch "/v2/$Repo/manifests/$Reference" $script:SitMcrAccept
    $doc = "$($top.content)" | ConvertFrom-Json
    $digest = if ("$($top.digest)" -match '^sha256:[0-9a-f]{64}$') { "$($top.digest)" } elseif ($Reference -match '^sha256:[0-9a-f]{64}$') { $Reference } else { '' }
    $platform = $digest
    $amd = Select-SitPlatformManifest -Manifest $doc
    if ($amd) { $doc = "$((& $Fetch "/v2/$Repo/manifests/$amd" $script:SitMcrAccept).content)" | ConvertFrom-Json; $platform = $amd }
    $layers = @(@($doc.layers) | Where-Object { $_ } | ForEach-Object { "$($_.digest)" })
    $diff = @()
    if ("$($doc.config.digest)" -match '^sha256:[0-9a-f]{64}$') {
        try { $diff = @(("$((& $Fetch "/v2/$Repo/blobs/$($doc.config.digest)" 'application/octet-stream').content)" | ConvertFrom-Json).rootfs.diff_ids | ForEach-Object { "$_" }) } catch { $diff = @() }
    }
    [pscustomobject]@{ Digest = $digest; Platform = $platform; Layers = $layers; DiffIds = $diff }
}
function Get-SitLayerProofCandidates {
    <# Pure. The candidate Microsoft bases of a component of -Part: the release's Dockerfile pin of that part (-Dockerfiles,
       the last FROM), -Extra ('[mcr.microsoft.com/]dotnet/<repo>[:tag]@sha256:<64 hex>', e.g. an older image patch's
       sit-patch-base tag) and every digest of -Versions (the one table) -> @( @{ repo (mcr repository); digest } ), unique,
       the pin first. #>
    param([AllowEmptyString()][string]$Part = '', [hashtable]$Dockerfiles = @{}, [hashtable]$Versions = $script:SitBaseImageVersions, [string[]]$Extra = @())
    $out = [System.Collections.Generic.List[object]]::new(); $seen = @{}
    $add = { param($r, $d) if ("$r" -match '^dotnet/[a-z0-9][a-z0-9._-]{0,60}$' -and "$d" -match '^sha256:[0-9a-f]{64}$' -and -not $seen.ContainsKey("$d")) { $seen["$d"] = $true; $out.Add([ordered]@{ repo = "$r"; digest = "$d" }) } }
    if ($Part -and $Dockerfiles.Count) {
        $pins = Get-SitBaseImagePins -Dockerfiles $Dockerfiles -Versions $Versions
        if ($pins[$Part]) { & $add ("$($pins[$Part].image)" -replace ':.*$', '') $pins[$Part].digest }
    }
    foreach ($e in @($Extra | Where-Object { $_ })) { if ("$e" -match '^(?:mcr\.microsoft\.com/)?([a-z0-9][a-z0-9._/-]{0,80}?)(?::[A-Za-z0-9._-]+)?@(sha256:[0-9a-f]{64})$') { & $add $Matches[1] $Matches[2] } }
    foreach ($k in @($Versions.Keys | Sort-Object)) { & $add ("$($Versions[$k].image)" -replace ':.*$', '') $k }
    $out.ToArray()
}
function Find-SitLayerBase {
    <# Which candidate Microsoft base -Image (Read-SitImageLayers of the running image) is built on: each -Candidates entry
       (@{ repo; digest }) read anonymously through -McrFetch (-Cache keeps one read per digest across components). PROVEN =
       the candidate's FULL ordered layer list is the image's first N layers (manifest digests, else rootfs.diff_ids). The
       longest proven base wins; two DIFFERENT bases proven with the same length = ambiguous = none. -> @{ Base ('' = not
       proven); By ('layers' | 'diff_ids' | ''); Why } - never a partial match. #>
    param([Parameter(Mandatory)]$Image, [object[]]$Candidates = @(), [Parameter(Mandatory)][scriptblock]$McrFetch, [hashtable]$Cache = @{})
    $hits = [System.Collections.Generic.List[object]]::new(); $errs = 0
    foreach ($c in @($Candidates | Where-Object { $_ })) {
        $key = "$($c.repo)@$($c.digest)"
        if (-not $Cache.ContainsKey($key)) { $Cache[$key] = try { Read-SitImageLayers -Repo "$($c.repo)" -Reference "$($c.digest)" -Fetch $McrFetch } catch { $null } }
        $b = $Cache[$key]
        if (-not $b) { $errs++; continue }
        if (Test-SitLayerPrefix -Base $b.Layers -Image $Image.Layers) { $hits.Add([pscustomobject]@{ Base = "$($c.digest)"; By = 'layers'; N = @($b.Layers).Count }); continue }
        if (@($b.DiffIds).Count -and (Test-SitLayerPrefix -Base $b.DiffIds -Image $Image.DiffIds)) { $hits.Add([pscustomobject]@{ Base = "$($c.digest)"; By = 'diff_ids'; N = @($b.DiffIds).Count }) }
    }
    if (-not $hits.Count) { return [pscustomobject]@{ Base = ''; By = ''; Why = "no candidate's full layer list starts the image ($(@($Candidates).Count) candidates$(if ($errs) { ", $errs not readable" }))" } }
    $max = ($hits | Measure-Object -Property N -Maximum).Maximum
    $top = @($hits | Where-Object { $_.N -eq $max } | Select-Object -ExpandProperty Base -Unique)
    if ($top.Count -gt 1) { return [pscustomobject]@{ Base = ''; By = ''; Why = "ambiguous: $($top.Count) different bases match $max layers" } }
    $w = @($hits | Where-Object { $_.Base -eq $top[0] })[0]
    [pscustomobject]@{ Base = $w.Base; By = $w.By; Why = "the base's $max layers start the image ($($w.By))" }
}
function Select-SitLayerProofDue {
    <# Pure. The components to prove this run: those of -Components with NO record in -Records (running-images.json
       .components) and not tried in the 24 h before -NowUtc (-State = image-layer-proof.json: components.<name>.triedUtc).
       Unique, lower-case, ScheduleIT components only (Get-SitComponentPart). #>
    param([string[]]$Components = @(), $Records = @{}, $State = $null, [datetime]$NowUtc = [datetime]::UtcNow)
    $has = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { $o.Contains($k) } elseif ($o) { [bool]$o.PSObject.Properties[$k] } else { $false } }
    $val = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { $o[$k] } elseif ($o -and $o.PSObject.Properties[$k]) { $o.$k } else { $null } }
    $rec = @{}
    if ($Records -is [System.Collections.IDictionary]) { foreach ($k in $Records.Keys) { $rec["$k".ToLowerInvariant()] = $true } } elseif ($Records) { foreach ($p in $Records.PSObject.Properties) { $rec["$($p.Name)".ToLowerInvariant()] = $true } }
    $tried = & $val $State 'components'
    $nowU = $NowUtc.ToUniversalTime()
    $names = @($Components | Where-Object { $_ } | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Where-Object { $_ -match '^[a-z0-9][a-z0-9._-]{0,79}$' -and (Get-SitComponentPart -Name $_) } | Select-Object -Unique)
    @(foreach ($n in $names) {
            if ($rec.ContainsKey($n)) { continue }
            $t = if (& $has $tried $n) { ConvertTo-SitRecordTime (& $val (& $val $tried $n) 'triedUtc') } else { $null }
            # a time in the future is not believed (it would hold the component off for ever)
            if ($t -and $t -le $nowU.AddMinutes(5) -and ($nowU - $t).TotalHours -lt 24) { continue }
            $n
        })
}
function Test-SitOwnRegistry {
    <# Pure. The registry a component's image names may get this identity's token only when it is a ScheduleIT registry
       (acrsit<token>.azurecr.io), the SAME host as the updater's own image, and - when the storage account is stsit<token> -
       the same token (RAW-TOKEN-1: never a token to another host). #>
    param([AllowEmptyString()][string]$Registry, [AllowEmptyString()][string]$OwnRegistry, [AllowEmptyString()][string]$StorageAccount = '')
    if ("$Registry" -cnotmatch '^acrsit([0-9a-f]{6}|[0-9a-f]{12})\.azurecr\.io$') { return $false }
    $tok = $Matches[1]
    if (-not [string]::Equals("$Registry", "$OwnRegistry", [StringComparison]::Ordinal)) { return $false }
    if ("$StorageAccount" -cmatch '^stsit([0-9a-f]{6}|[0-9a-f]{12})$' -and $Matches[1] -cne $tok) { return $false }
    $true
}
function Split-SitImageRef {
    <# Pure. '<registry>/<repo>:<tag>' or '<registry>/<repo>[:<tag>]@sha256:<64 hex>' -> @{ Registry; Repo; Reference (the
       digest when named, else the tag); Tag }; $null when it is neither. #>
    param([AllowEmptyString()][string]$Image)
    if ("$Image" -cmatch '^(?<reg>[a-z0-9.-]+)/(?<repo>[a-z0-9][a-z0-9._/-]{0,79}?)(?::(?<tag>[A-Za-z0-9._-]{1,128}))?(?:@(?<dig>sha256:[0-9a-f]{64}))?$' -and ($Matches['tag'] -or $Matches['dig'])) {
        return [pscustomobject]@{ Registry = $Matches.reg; Repo = $Matches.repo; Reference = $(if ($Matches['dig']) { $Matches['dig'] } else { $Matches['tag'] }); Tag = "$($Matches['tag'])" }
    }
    $null
}
function Invoke-SitLayerProof {
    <# The proof by layers for the -Components without a record (Select-SitLayerProofDue). Seams (tests use fixtures):
       -ReadResource param($Name) -> @{ image; tags } (the job's / app's ARM read; throws on 403 / 404); -RegistryFetch
       param($Path, $Accept) -> @{ digest; content } (the install's own registry, -OwnRegistry); -McrFetch (anonymous MCR).
       -> @{ Records (new records, source 'layers'); State (image-layer-proof.json: every tried component's triedUtc +
       result); Lines (@{ Text; Level }); Due }. A component is never given a record without a full layer match. #>
    param([string[]]$Components = @(), $Records = @{}, $State = $null, [hashtable]$Dockerfiles = @{}, [hashtable]$Versions = $script:SitBaseImageVersions,
          [Parameter(Mandatory)][scriptblock]$ReadResource, [Parameter(Mandatory)][scriptblock]$RegistryFetch, [Parameter(Mandatory)][scriptblock]$McrFetch,
          [AllowEmptyString()][string]$OwnRegistry = '', [AllowEmptyString()][string]$StorageAccount = '', [string[]]$PkgJobs = @(),
          [datetime]$NowUtc = [datetime]::UtcNow, [int]$MaxSeconds = 180, [string]$By = 'caj-sit-updater')
    $now = $NowUtc.ToUniversalTime(); $stamp = $now.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $st = [ordered]@{}
    $prev = if ($State -is [System.Collections.IDictionary]) { $State['components'] } elseif ($State) { $State.components } else { $null }
    if ($prev -is [System.Collections.IDictionary]) { foreach ($k in $prev.Keys) { $st["$k"] = $prev[$k] } } elseif ($prev) { foreach ($p in $prev.PSObject.Properties) { $st[$p.Name] = $p.Value } }
    $due = @(Select-SitLayerProofDue -Components $Components -Records $Records -State $State -NowUtc $now)
    $recs = [System.Collections.Generic.List[object]]::new(); $lines = [System.Collections.Generic.List[object]]::new()
    $imgCache = @{}; $mcrCache = @{}; $clock = [Diagnostics.Stopwatch]::StartNew()
    $cut = { param($m) $x = ("$m" -split "`n")[0]; if ($x.Length -gt 160) { $x.Substring(0, 160) } else { $x } }
    foreach ($n in $due) {
        if ($clock.Elapsed.TotalSeconds -gt $MaxSeconds) { $lines.Add(@{ Text = "proof by layers: out of time - $n and the rest the next run"; Level = 'WARN' }); break }
        $res = $null; $result = ''; $why = ''; $base = ''
        try { $res = & $ReadResource $n }
        catch {
            $m = "$($_.Exception.Message)"
            $result = if ($m -match '403|AuthorizationFailed|Forbidden') { 'no-read' } elseif ($m -match '404|NotFound') { 'not-deployed' } else { 'error' }
            $why = & $cut $m
        }
        if ($res) {
            $ref = Split-SitImageRef "$($res.image)"
            if (-not $ref) { $result = 'error'; $why = "the image '$($res.image)' is not <registry>/<repo>:<tag>" }
            elseif (-not (Test-SitOwnRegistry -Registry $ref.Registry -OwnRegistry $OwnRegistry -StorageAccount $StorageAccount)) { $result = 'not-own-registry'; $why = "$($ref.Registry) is not this install's own registry - no token sent" }
            else {
                $ik = "$($ref.Repo)@$($ref.Reference)"
                try {
                    if (-not $imgCache.ContainsKey($ik)) { $imgCache[$ik] = Read-SitImageLayers -Repo $ref.Repo -Reference $ref.Reference -Fetch $RegistryFetch }
                    $tags = $res.tags
                    $pb = if ($tags -is [System.Collections.IDictionary]) { "$($tags['sit-patch-base'])" } elseif ($tags -and $tags.PSObject.Properties['sit-patch-base']) { "$($tags.'sit-patch-base')" } else { '' }
                    $cand = @(Get-SitLayerProofCandidates -Part (Get-SitComponentPart -Name $n -PkgJobs $PkgJobs) -Dockerfiles $Dockerfiles -Versions $Versions -Extra @($pb))
                    $f = Find-SitLayerBase -Image $imgCache[$ik] -Candidates $cand -McrFetch $McrFetch -Cache $mcrCache
                    if ($f.Base) {
                        $base = $f.Base; $result = 'proven'; $why = $f.Why
                        $recs.Add((New-SitImageRecord -Repo $ref.Repo -Tag $ref.Tag -Base $f.Base -Components @($n) -By $By -NowUtc $now -Source layers))
                    } else { $result = 'no-match'; $why = $f.Why }
                } catch { $result = 'error'; $why = & $cut $_.Exception.Message }
            }
        }
        $st[$n] = [ordered]@{ triedUtc = $stamp; result = $result; base = $base; why = $why }
        $lines.Add(@{ Text = "proof by layers: $n $(if ($base) { "runs base $($base.Substring(0, 19)) ($why) - recorded" } else { "$result - no record ($why)" })"; Level = $(if ($result -eq 'proven') { 'OK' } elseif ($result -in 'no-read', 'not-deployed', 'no-match') { 'INFO' } else { 'WARN' }) })
    }
    @{ Records = @($recs); State = [ordered]@{ checkedUtc = $stamp; components = $st }; Lines = @($lines); Due = $due }
}
function Invoke-SitAcrRead {
    <# The install's OWN registry, read with this identity's AcrPull (data plane, an existing right): its ARM token exchanged at
       <registry>/oauth2/exchange for a refresh token, then a pull-scoped token per repository (-Cache keeps both for the
       run). Only a ScheduleIT registry (acrsit<token>.azurecr.io; the caller checks it is the install's own,
       Test-SitOwnRegistry). -> @{ digest (Docker-Content-Digest); content (the body as text) } - the shape of New-SitMcrFetch. #>
    param([Parameter(Mandatory)][string]$Registry, [Parameter(Mandatory)][string]$Path, [string]$Accept = $script:SitMcrAccept, [hashtable]$Auth = @{ Kind = 'Auto' }, [hashtable]$Cache = @{})
    if ("$Registry" -cnotmatch '^acrsit([0-9a-f]{6}|[0-9a-f]{12})\.azurecr\.io$') { throw "the registry '$Registry' is not a ScheduleIT registry - no token is sent to it" }
    if ($Path -cnotmatch '^/v2/([a-z0-9][a-z0-9._/-]{0,79})/(manifests|blobs)/[A-Za-z0-9._:-]{1,140}$') { throw "not a registry read: $Path" }
    $repo = $Matches[1]
    if (-not $Cache['refresh']) {
        $arm = Get-SitAccessToken -Resource Arm -Auth $Auth -Purpose $(if ($Auth.Kind -eq 'Proxy') { 'acr-token-exchange' } else { '' })
        $p = $arm.Split('.')[1].Replace('-', '+').Replace('_', '/'); $p += '=' * ((4 - $p.Length % 4) % 4)
        $tid = "$(([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json).tid)"
        $Cache['refresh'] = (Invoke-RestMethod -Method POST -Uri "https://$Registry/oauth2/exchange" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30 -Body @{ grant_type = 'access_token'; service = $Registry; tenant = $tid; access_token = $arm }).refresh_token
    }
    $tk = "repo:$repo"
    if (-not $Cache[$tk]) { $Cache[$tk] = (Invoke-RestMethod -Method POST -Uri "https://$Registry/oauth2/token" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30 -Body @{ grant_type = 'refresh_token'; service = $Registry; scope = "repository:${repo}:pull"; refresh_token = $Cache['refresh'] }).access_token }
    $r = Invoke-WebRequest -Uri "https://$Registry$Path" -Headers @{ Accept = $Accept; Authorization = "Bearer $($Cache[$tk])" } -TimeoutSec 30 -MaximumRedirection 5
    $ms = [IO.MemoryStream]::new(); $r.RawContentStream.Position = 0; $r.RawContentStream.CopyTo($ms)
    [pscustomobject]@{ digest = "$(@($r.Headers['Docker-Content-Digest'])[0])"; content = [Text.Encoding]::UTF8.GetString($ms.ToArray()) }
}
