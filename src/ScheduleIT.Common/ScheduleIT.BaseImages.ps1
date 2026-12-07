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
# an image patch that bumps a FROM digest adds its line in the same commit. Read from mcr.microsoft.com 2026-12-07.
$script:SitBaseImageVersions = @{
    'sha256:cf3f65c82e25016f002204a1940137934f5a368b4fa7084b6b744b08a4832eff' = @{ image = 'dotnet/sdk:10.0-noble'; dotnet = '10.0.15'; sdk = '10.0.404'; published = '2026-12-03' }
    'sha256:34effe1dcde0312696c4d45bcb8782f8b3f8dbc7b05510e4c80b3d7ba23252b6' = @{ image = 'dotnet/aspnet:10.0-noble-chiseled-extra'; dotnet = '10.0.15'; sdk = ''; published = '2026-12-02' }
}
function Get-SitBaseImageParts { <# the parts and their Dockerfiles (a copy) #> @($script:SitBaseImageParts | ForEach-Object { $o = [ordered]@{}; foreach ($k in $_.Keys) { $o[$k] = $_[$k] }; $o }) }
function Get-SitBaseImageVersions { <# the digest -> versions table (a copy) #> $h = @{}; foreach ($k in $script:SitBaseImageVersions.Keys) { $h[$k] = $script:SitBaseImageVersions[$k].Clone() }; $h }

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
       SEC-LANE-1, a closed object - an unknown key would drop the whole field): per component { component (the job / app
       name), repo (the install's image repository, e.g. sit-jobs - the field allows no ':' so the tag is not in it), digest
       (the Microsoft BASE image's digest the component's image was BUILT from), dotnet (that base image's .NET runtime
       version, from the one table), readUtc (the time the record was written) }.
       1.2.31 review M1: ONLY from what the writers of the images RECORDED (-Records = releases/running-images.json
       .components: name -> { repo; tag; base; recordedUtc; by } - Merge-SitImageRecords keeps the newest per component),
       never from the release's Dockerfile pins: at a customer the images change only at a deploy and by caj-sit-imagepatch.
       A component with no record, or whose record names no base digest (an image set without a known build), is LEFT OUT.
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
        if ($base -notmatch '^sha256:[0-9a-f]{64}$' -or $repo -notmatch '^[a-z0-9][a-z0-9._/-]{0,79}$') { continue }
        $t = ConvertTo-SitRecordTime (& $g 'recordedUtc')
        if (-not $t) { continue }
        $i = [ordered]@{ component = $c; repo = $repo; digest = $base }
        $v = $Versions[$base]
        if ($v -and "$($v.dotnet)" -match '^[0-9A-Za-z.+-]{1,50}$') { $i.dotnet = "$($v.dotnet)" }
        $i.readUtc = $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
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
       left out of the heartbeat, never reported on an older record), by -By at -NowUtc. #>
    param([Parameter(Mandatory)][string]$Repo, [AllowEmptyString()][string]$Tag = '', [AllowEmptyString()][string]$Base = '', [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Components,
          [Parameter(Mandatory)][string]$By, [datetime]$NowUtc = [datetime]::UtcNow, [switch]$Partial)
    if ($Repo -notmatch '^[a-z0-9][a-z0-9._/-]{0,79}$') { throw "image record: '$Repo' is not an image repository" }
    [ordered]@{ repo = $Repo; tag = "$Tag"; base = $(if ($Base -match '^sha256:[0-9a-f]{64}$') { $Base } else { '' })
        components = @($Components | Where-Object { $_ } | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Select-Object -Unique)
        recordedUtc = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); by = $By; partial = [bool]$Partial }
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
        foreach ($c in @($r.components)) {
            $old = $comps[$c]; $ot = if ($old) { ConvertTo-SitRecordTime (& $get $old 'recordedUtc') } else { $null }
            if ($ot -and $ot -gt $cap) { $ot = $null }   # a stored time in the future is not believed: the new record wins
            if ($ot -and $ot -ge $t) { continue }
            $comps[$c] = [ordered]@{ repo = "$($r.repo)"; tag = "$($r.tag)"; base = "$($r.base)"; recordedUtc = $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); by = "$($r.by)" }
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
