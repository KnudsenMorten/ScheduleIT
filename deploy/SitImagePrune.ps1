#Requires -Version 7.2
<#
  SitImagePrune.ps1 -- IMAGE-PRUNE right after a deploy's build (1.2.33, lane l33d; framework IMAGE-PRUNE, owner FINAL
  2026-11-16: "we agreed NOT to keep 1 previous, only the current"; rollback = roll forward). Dot-sourced by
  deploy/Deploy-SitCloudJobs.ps1 (sit-jobs, sit-pkgrun), deploy/Deploy-SitWeb.ps1 (sit-web) and
  deploy/Deploy-SitImagePatchJob.ps1 (sit-imagepatch), after deploy/SitInstall.ps1 (Assert-SitOwnRegistry) and with
  ScheduleIT.Common imported (Get-SitImageKeepPlan / Get-SitImagePruneCommand: the ONE keep rule, shared with the image
  patch job).

  Each repository the deploy BUILT keeps what RUNS (every caj-sit-* job and container app of the install, read fresh) plus
  the image the deploy just built (and a pending self-update image of sit-imagepatch), with their children and referrers;
  every other tag goes, and the untagged manifests only when no kept manifest is untagged. The plan line is said BEFORE
  any delete, the registry is read back after it. Nothing is deleted while a security patch is in proof (its way back), when
  what runs cannot be read, or when a running image is not in the registry. Never fails the deploy: it says what it did.

  Rights: NONE new. The deletes run as an ACR run (scheduleRun - the right every deploy already builds with; the run uses
  the registry's own run token), and the reads use pull only (the tag list, the manifests, the referrers API) through the
  registry's token exchange. The UNLOCK of a locked tag / manifest the rule may delete (IMAGE-PRUNE amended 2026-12-08,
  lane l38d) is done by that same ACR run (acr purge --include-locked, the run token), and the lock attributes are read with
  pull + metadata_read like the tag times: no new right either. RAW-TOKEN-1 (Invardia 2026-12-04): at a customer the ONE raw token is that exchange, made in
  ONE place - Get-SitAcrRefreshToken below - for THIS install's own registry only (Assert-SitOwnRegistry first).
#>

$script:SitAcrAccept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

function Get-SitRunningImageRefs {
    <# What the install RUNS, per repository of -Registry (pure): -Resources = the ARM list of its container app jobs and
       container apps. -> InProof (resources a security patch has in proof: their way back must stay), Refs (repo -> tags or
       'sha256:<digest>' for an image referenced by digest), PendingSelf (a self-update of the image patch job that started
       for another tag: caj-sit-updater's sit-patch-self = '<seq>;started;<commit>'). #>
    param([AllowEmptyCollection()][object[]]$Resources = @(), [Parameter(Mandatory)][string]$Registry)
    $refs = [ordered]@{}; $proof = [System.Collections.Generic.List[string]]::new(); $selfNow = ''; $selfStarted = ''
    $re = '^' + [regex]::Escape($Registry) + '/(?<repo>[a-z0-9._/-]+?)(?::(?<tag>[A-Za-z0-9._-]{1,128}))?(?:@(?<dig>sha256:[0-9a-f]{64}))?$'
    # PRUNE-READBACK-COUNT (1.2.36): every field strict-safe - an ARM resource may have no tags / no initContainers, and one
    # container comes as a single object, not a list (a caller under Set-StrictMode must never throw here)
    $get = { param($o, [string]$n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    foreach ($r in @($Resources | Where-Object { $_ })) {
        $tags = & $get $r 'tags'; $rName = "$(& $get $r 'name')"
        $tv = { param($k) "$(& $get $tags $k)" }
        if ((& $tv 'sit-patch-state') -eq 'proof') { $proof.Add($rName) }
        if ($rName -eq 'caj-sit-updater' -and (& $tv 'sit-patch-self') -match '^\d{1,12};started;([0-9a-f]{7,40})$') { $selfStarted = $Matches[1] }
        $tpl = & $get (& $get $r 'properties') 'template'
        foreach ($c in @(@(& $get $tpl 'containers') + @(& $get $tpl 'initContainers') | Where-Object { $_ })) {
            if ("$(& $get $c 'image')" -notmatch $re) { continue }
            # $Matches['x'], never $Matches.x: a group that did not match is no key, and strict mode throws on a missing member
            $repoN = "$($Matches['repo'])"
            $ref = if ($Matches['dig']) { $Matches['dig'] } elseif ($Matches['tag']) { $Matches['tag'] } else { 'latest' }
            if (-not $refs.Contains($repoN)) { $refs[$repoN] = [System.Collections.Generic.List[string]]::new() }
            if ($ref -notin $refs[$repoN]) { $refs[$repoN].Add($ref) }
            if ($rName -eq 'caj-sit-imagepatch') { $selfNow = $ref }
        }
    }
    [pscustomobject]@{ InProof = @($proof); Refs = $refs; PendingSelf = @(if ($selfStarted -and $selfStarted -ne $selfNow) { $selfStarted }) }
}

function Test-SitImagePatchRunning {
    # Pure. Does caj-sit-imagepatch have an execution that has not ended? (-Executions: ARM's executions list values)
    param([AllowEmptyCollection()][object[]]$Executions = @())
    [bool]@($Executions | Where-Object { $_ -and "$($_.properties.status)" -in 'Running', 'Processing' }).Count
}

function Get-SitAcrRefreshToken {
    # RAW-TOKEN-1: THE one raw token at a customer - the registry's token exchange, to THIS install's own registry only
    param([Parameter(Mandatory)][string]$Registry, [Parameter(Mandatory)]$Facts, [Parameter(Mandatory)]$Auth)
    Assert-SitOwnRegistry -Registry $Registry -Facts $Facts
    $tok = Get-SitAccessToken -Resource Arm -Auth $Auth -Purpose acr-token-exchange
    (Invoke-RestMethod -Method POST -Uri "https://$Registry/oauth2/exchange" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60 -Body @{ grant_type = 'access_token'; service = $Registry; tenant = "$($Facts.tenantId)"; access_token = $tok }).refresh_token
}

function Get-SitAcrPullHeaders([string]$Registry, [string]$RefreshToken, [string]$Repo) {
    $at = (Invoke-RestMethod -Method POST -Uri "https://$Registry/oauth2/token" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60 -Body @{ grant_type = 'refresh_token'; service = $Registry; scope = "repository:${Repo}:pull"; refresh_token = $RefreshToken }).access_token
    @{ Authorization = "Bearer $at" }
}

function Read-SitAcrTagTimes([string]$Registry, [string]$RefreshToken, [string]$Repo) {
    # tag -> lastUpdateTime of one repository (ACR's tag metadata, pull + metadata_read); an empty map when it cannot be read
    try {
        $at = (Invoke-RestMethod -Method POST -Uri "https://$Registry/oauth2/token" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60 -Body @{ grant_type = 'refresh_token'; service = $Registry; scope = "repository:${Repo}:pull,metadata_read"; refresh_token = $RefreshToken }).access_token
        $r = Invoke-WebRequest -Uri "https://$Registry/acr/v1/$Repo/_tags?n=1000" -Headers @{ Authorization = "Bearer $at" } -TimeoutSec 30 -SkipHttpErrorCheck
        $m = @{}; if ([int]$r.StatusCode -ne 200) { return $m }
        foreach ($x in @((ConvertFrom-SitAcrContent $r.Content | ConvertFrom-Json).tags | Where-Object { $_ })) { $m["$($x.name)"] = "$($x.lastUpdateTime)" }
        $m
    } catch { @{} }
}
function Read-SitAcrLocks([string]$Registry, [string]$RefreshToken, [string]$Repo) {
    <# IMAGE-PRUNE amended 2026-12-08 point 3 (lane l38d): ACR's tag and manifest lists of one repository WITH their lock
       attributes (changeableAttributes: writeEnabled / deleteEnabled), read with pull + metadata_read - the same token scope
       Read-SitAcrTagTimes already uses, no new right. -> { Ok; Tags (name, changeableAttributes); Manifests (digest, tags,
       changeableAttributes) }; Ok = $false when either list cannot be read (then no lock is known: acr purge skips a locked
       item as before, and the read-back says what is left). #>
    try {
        $at = (Invoke-RestMethod -Method POST -Uri "https://$Registry/oauth2/token" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 60 -Body @{ grant_type = 'refresh_token'; service = $Registry; scope = "repository:${Repo}:pull,metadata_read"; refresh_token = $RefreshToken }).access_token
        $h = @{ Authorization = "Bearer $at" }
        $read = { param($kind, $prop)
            $r = Invoke-WebRequest -Uri "https://$Registry/acr/v1/$Repo/$kind`?n=1000" -Headers $h -TimeoutSec 30 -SkipHttpErrorCheck
            if ([int]$r.StatusCode -eq 404) { return @() }
            if ([int]$r.StatusCode -ne 200) { throw "$Repo $kind -> HTTP $([int]$r.StatusCode)" }
            $j = ConvertFrom-SitAcrContent $r.Content | ConvertFrom-Json
            @($(if ($j -and $j.PSObject.Properties[$prop]) { $j.$prop }) | Where-Object { $_ }) }
        [pscustomobject]@{ Ok = $true; Tags = @(& $read '_tags' 'tags'); Manifests = @(& $read '_manifests' 'manifests') }
    } catch { [pscustomobject]@{ Ok = $false; Tags = @(); Manifests = @(); Why = (("$($_.Exception.Message)") -split "`n")[0] } }
}

function ConvertFrom-SitAcrContent($Content) { if ($Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($Content) } else { "$Content" } }

function Read-SitAcrManifest([string]$Registry, [string]$Repo, [string]$Ref, [hashtable]$Headers) {
    # one manifest (pull): { digest; children } ; $null = not there
    $r = Invoke-WebRequest -Uri "https://$Registry/v2/$Repo/manifests/$Ref" -Headers ($Headers + @{ Accept = $script:SitAcrAccept }) -TimeoutSec 30 -SkipHttpErrorCheck
    if ([int]$r.StatusCode -eq 404) { return $null }
    if ([int]$r.StatusCode -ne 200) { throw "$Repo manifest $Ref -> HTTP $([int]$r.StatusCode)" }
    $txt = ConvertFrom-SitAcrContent $r.Content
    $d = "$(@($r.Headers['Docker-Content-Digest'])[0])"
    if ($d -notmatch '^sha256:[0-9a-f]{64}$') { $d = 'sha256:' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($txt))).ToLowerInvariant() }
    # an image manifest has no 'manifests' (only an index has): read strict-safe (PRUNE-READBACK-COUNT, 1.2.36)
    $j = $txt | ConvertFrom-Json
    $kids = if ($j -and $j.PSObject.Properties['manifests']) { @($j.manifests | Where-Object { $_ } | ForEach-Object { "$($_.digest)" }) } else { @() }
    [pscustomobject]@{ digest = $d; children = @($kids) }
}

function Read-SitAcrRepoView([string]$Registry, [string]$Repo, [hashtable]$Headers, [string[]]$Seeds) {
    <# The repository as pull can see it: every TAGGED manifest (tag list + each tag's manifest) and, for the kept seeds
       (tags / digests) and what they reach, their children and REFERRERS (OCI referrers API) - at most 200 reads; more =
       throw (nothing is deleted). -> manifests @{ digest; tags; subject; children } #>
    $by = [ordered]@{}; $reads = 0
    $add = { param($d, $tag, $subject, $children)
        if (-not $by.Contains($d)) { $by[$d] = @{ digest = $d; tags = [System.Collections.Generic.List[string]]::new(); subject = ''; children = @() } }
        if ($tag -and $tag -notin $by[$d].tags) { $by[$d].tags.Add($tag) }
        if ($subject) { $by[$d].subject = $subject }
        if ($children) { $by[$d].children = @($children) } }
    $tl = Invoke-WebRequest -Uri "https://$Registry/v2/$Repo/tags/list?n=1000" -Headers $Headers -TimeoutSec 30 -SkipHttpErrorCheck
    if ([int]$tl.StatusCode -eq 404) { return @() }
    if ([int]$tl.StatusCode -ne 200) { throw "$Repo tags -> HTTP $([int]$tl.StatusCode)" }
    $tj = ConvertFrom-SitAcrContent $tl.Content | ConvertFrom-Json
    foreach ($t in @($(if ($tj -and $tj.PSObject.Properties['tags']) { $tj.tags }) | Where-Object { $_ })) {
        if (++$reads -gt 200) { throw "$Repo has more than 200 tags and referrers to read" }
        $m = Read-SitAcrManifest $Registry $Repo "$t" $Headers
        if ($m) { & $add $m.digest "$t" '' $m.children }
    }
    $todo = [System.Collections.Generic.Queue[string]]::new(); $seen = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($s in @($Seeds | Where-Object { $_ })) {
        # Select-Object -First 1, never @(...)[0]: a seed tag that is not in the registry (a running image missing) is an empty
        # list, and [0] of it throws under strict mode (lane l38d) - the plan then says "a running image is not in the registry"
        $d = if ($s -match '^sha256:[0-9a-f]{64}$') { $s } else { $by.Values | Where-Object { $s -in $_.tags } | ForEach-Object { $_.digest } | Select-Object -First 1 }
        if ($d -and $seen.Add($d)) { $todo.Enqueue($d) }
    }
    while ($todo.Count) {
        $d = $todo.Dequeue()
        if (++$reads -gt 200) { throw "$Repo has more than 200 tags and referrers to read" }
        if (-not $by.Contains($d)) { $m = Read-SitAcrManifest $Registry $Repo $d $Headers; if (-not $m) { continue }; & $add $m.digest '' '' $m.children }
        foreach ($c in @($by[$d].children)) { if ($c -and $seen.Add("$c")) { & $add "$c" '' '' @(); $todo.Enqueue("$c") } }
        $rr = Invoke-WebRequest -Uri "https://$Registry/v2/$Repo/referrers/$d" -Headers ($Headers + @{ Accept = 'application/vnd.oci.image.index.v1+json' }) -TimeoutSec 30 -SkipHttpErrorCheck
        if ([int]$rr.StatusCode -eq 404) { continue }
        if ([int]$rr.StatusCode -ne 200) { throw "$Repo referrers of $d -> HTTP $([int]$rr.StatusCode)" }
        $rj = ConvertFrom-SitAcrContent $rr.Content | ConvertFrom-Json
        foreach ($x in @($(if ($rj -and $rj.PSObject.Properties['manifests']) { $rj.manifests }) | Where-Object { $_ })) { & $add "$($x.digest)" '' $d @(); if ($seen.Add("$($x.digest)")) { $todo.Enqueue("$($x.digest)") } }
    }
    @($by.Values | ForEach-Object { [pscustomobject]@{ digest = $_.digest; tags = @($_.tags); subject = $_.subject; children = @($_.children) } })
}

function Get-SitPruneReadBack {
    <# Pure (1.2.34 release review follow-up). The read-back of one repository after its acr purge run. A planned tag that is
       still there after a SUCCEEDED run was kept by acr purge --ago 1d on purpose (it is under a day old: another builder's
       fresh tag - the purge deletes every other tag its filter names), so it is said "kept by --ago 1d" and is NOT a not-clean
       registry; the next prune takes it once it is older - only when its lastUpdateTime says under 24 h (1.2.35 review round 1, B 4;
       otherwise, or unknown, "still there", not Ok). After a run that did not succeed it is "still there" (not clean). A
       kept manifest that is gone is always a WARNING.
       IMAGE-PRUNE amended 2026-12-08 points 3 + 4 (lane l38d): -Kept = the plan's kept manifests; -LockedTags / -LockedDigests
       = the LOCKED items the run was told to unlock and delete (Get-SitLockedDeletes); -LeftDigests = the manifests left
       after the run (ACR's manifest list; $null = not read, then a locked manifest is not judged). The counts per
       repository: deleted (tags gone), kept, unlocked (locked items now gone: unlocked, then deleted), failed (a planned tag
       still there that --ago 1d did not keep on purpose + a kept manifest missing + a locked manifest still there); said at
       the end of the line (Format-SitPruneCounts). -> { Ok; Line; KeptByAgo; Stale; Counts } #>
    param([Parameter(Mandatory)][string]$Repo, [string]$RunId = '', [string]$Status = '', [AllowEmptyCollection()][string[]]$DeleteTags = @(),
          [AllowEmptyCollection()][string[]]$LeftTags = @(), [AllowEmptyCollection()][string[]]$Lost = @(),
          # 1.2.35 review round 1 (B 4): tag -> its lastUpdateTime (ACR's tag metadata); "kept by --ago 1d" ONLY for a tag
          # changed in the last 24 h - an older one (or one whose time is not known) that is still there is "still there"
          [System.Collections.IDictionary]$TagTimes = @{}, [datetime]$NowUtc = [datetime]::UtcNow,
          [int]$Kept = 0, [AllowEmptyCollection()][string[]]$LockedTags = @(), [AllowEmptyCollection()][string[]]$LockedDigests = @(),
          [AllowNull()][AllowEmptyCollection()][string[]]$LeftDigests = $null)
    $left = @($LeftTags | Where-Object { $_ })
    $planned = @($DeleteTags | Where-Object { $_ -and $_ -in $left })
    $ok = $Status -eq 'Succeeded'
    $young = { param($tg) $tg -and $TagTimes.Contains($tg) -and (Test-SitImageFresh -Created $TagTimes[$tg] -NowUtc $NowUtc) }
    $byAgo = @(if ($ok) { $planned | Where-Object { & $young $_ } }); $stale = @($planned | Where-Object { $_ -notin $byAgo })   # never $kept: -Kept is the [int] parameter (names are case-insensitive)
    $lostL = @($Lost | Where-Object { $_ })
    # PRUNE-READBACK-COUNT (1.2.36): every count through @() - one tag / one lost manifest must never be a scalar's .Count
    $gone = @($DeleteTags | Where-Object { $_ }).Count - @($planned).Count
    # the locked items: a locked tag that is gone was unlocked, then deleted; a locked manifest likewise (judged only when the
    # manifests left were read)
    $lockT = @($LockedTags | Where-Object { $_ } | Select-Object -Unique); $lockD = @($LockedDigests | Where-Object { $_ } | Select-Object -Unique)
    $unlockedT = @($lockT | Where-Object { $_ -notin $left })
    $read = $null -ne $LeftDigests; $leftD = @($LeftDigests | Where-Object { $_ })   # never `$x = if {...}`: an empty list unrolls to $null
    $unlockedD = @(if ($read) { $lockD | Where-Object { $_ -notin $leftD } })
    $lockedLeft = @(if ($read) { $lockD | Where-Object { $_ -in $leftD } })
    $counts = [ordered]@{ repo = $Repo; deleted = [math]::Max(0, $gone); kept = [math]::Max(0, $Kept); unlocked = @($unlockedT).Count + @($unlockedD).Count
        failed = @($stale).Count + @($lostL).Count + @($lockedLeft).Count }
    [pscustomobject]@{
        Ok = $ok -and -not @($lostL).Count -and -not @($stale).Count -and -not @($lockedLeft).Count; KeptByAgo = @($byAgo); Stale = @($stale); Counts = $counts
        Line = "$Repo`: ACR run $RunId $Status; $gone tag(s) deleted, $(@($left).Count) left ($($left -join ', '))$(if ($byAgo) { " - kept by --ago 1d (under a day old; the next prune takes them): $($byAgo -join ', ')" })$(if ($lostL) { " - WARNING: kept manifest(s) missing: $($lostL -join ', ')" })$(if ($stale) { " - still there: $($stale -join ', ')" })$(if ($lockedLeft) { " - locked, still there: $($lockedLeft -join ', ')" }); $(Format-SitPruneCounts -Deleted $counts.deleted -Kept $counts.kept -Unlocked $counts.unlocked -Failed $counts.failed)"
    }
}

function Invoke-SitDeployImagePrune {
    <# IMAGE-PRUNE for the repositories a deploy built. -New: repo -> the tag it built (kept as the PENDING image until a job
       runs it). -> one result per repository { Repo; Ok; Skipped; Line; Counts (deleted / kept / unlocked / failed, the
       read-back's; IMAGE-PRUNE amended 2026-12-08 point 4) }; every step is said (Write-SitLog), the counts at the end of
       each read-back line. #>
    param([Parameter(Mandatory)][string]$Registry, [Parameter(Mandatory)][string]$AcrId, [Parameter(Mandatory)][string]$RgId, [Parameter(Mandatory)]$Facts,
          [Parameter(Mandatory)]$Auth, [Parameter(Mandatory)][System.Collections.IDictionary]$New)
    $arm = 'https://management.azure.com'
    $res = @(foreach ($repo in @($New.Keys)) { [pscustomobject]@{ Repo = $repo; Ok = $false; Skipped = $true; Line = ''; Counts = $null } })
    $skip = { param($why, $lvl) foreach ($x in $res) { $x.Line = "$($x.Repo): $why - nothing deleted" }; Write-SitLog "image prune: $why - nothing deleted in $(@($New.Keys) -join ', ')" $lvl; $res }
    try {
        $all = @(Invoke-SitRest -Uri "$arm$RgId/providers/Microsoft.App/jobs?api-version=2025-01-01" -Auth $Auth -All) + @(Invoke-SitRest -Uri "$arm$RgId/providers/Microsoft.App/containerApps?api-version=2025-01-01" -Auth $Auth -All)
    } catch { return (& $skip "what runs could not be read ($((("$($_.Exception.Message)") -split "`n")[0]))" 'WARN') }
    # 1.2.33 release review round 1 (m5 / IMAGE-PRUNE): never while the image patch job runs - its fresh images are not in a
    # job yet (they are kept for 24 h by the keep rule and acr purge --ago 1d too; this is the second guard)
    if (@($all | Where-Object { $_ -and $_.PSObject.Properties['name'] -and "$($_.name)" -eq 'caj-sit-imagepatch' }).Count) {
        $ipRun = try { Test-SitImagePatchRunning -Executions @((Invoke-SitRest -Uri "$arm$RgId/providers/Microsoft.App/jobs/caj-sit-imagepatch/executions?api-version=2025-01-01" -Auth $Auth).value) } catch { $null }
        if ($null -eq $ipRun) { return (& $skip "the image patch job's executions could not be read" 'WARN') }
        if ($ipRun) { return (& $skip 'the image patch job is running (its new images are not in a job yet; the next deploy or its own clean-up prunes)' 'WARN') }
    }
    $run = Get-SitRunningImageRefs -Resources $all -Registry $Registry
    if (@($run.InProof).Count) { return (& $skip "a security patch is in proof on $(@($run.InProof) -join ', ') (its way back stays; the image patch job cleans after its proof)" 'WARN') }
    try { $rt = Get-SitAcrRefreshToken -Registry $Registry -Facts $Facts -Auth $Auth }
    catch { return (& $skip "the registry could not be read ($((("$($_.Exception.Message)") -split "`n")[0]))" 'WARN') }
    foreach ($x in $res) {
        $repo = $x.Repo
        $keptN = 0; $lk = [pscustomobject]@{ Tags = @(); Digests = @(); Count = 0 }
        try {
            $h = Get-SitAcrPullHeaders $Registry $rt $repo
            # PRUNE-READBACK-COUNT (1.2.36): every collection of the plan and the read-back is counted through @() - a repository
            # with ONE running ref, ONE manifest or ONE tag to delete must never hit a scalar's .Count (strict mode throws)
            $running = @(@($run.Refs[$repo]) | Where-Object { $_ })
            $pending = @(@($New[$repo]) + @(if ($repo -eq 'sit-imagepatch') { @($run.PendingSelf) }) | Where-Object { $_ } | Select-Object -Unique)
            $ms = @(Read-SitAcrRepoView $Registry $repo $h @($running + $pending))
            $plan = Get-SitImageKeepPlan -Repo $repo -Manifests $ms -Running $running -Pending $pending -TaggedOnly
            $planDel = @($plan.Delete | Where-Object { $_ }); $planMissing = @($plan.Missing | Where-Object { $_ }); $planDelTags = @($plan.DeleteTags | Where-Object { $_ })
            Write-SitLog "image prune: $($plan.Line)$(if (-not $plan.UntaggedSafe -and $planDel.Count) { ' (a kept manifest is untagged - a referrer, a child or an image run by digest - so only the other TAGS go; the untagged manifests stay)' })" INFO   # said BEFORE any delete
            $keptN = @($plan.Keep | Where-Object { $_ }).Count
            # IMAGE-PRUNE amended 2026-12-08 point 3 (lane l38d): a LOCKED tag / manifest the rule may delete is unlocked, then
            # deleted by the same ACR run (acr purge --include-locked - only when there is one); said BEFORE the delete. A kept
            # item is never in the filter. Locks that cannot be read: the purge runs as before (it skips a locked item) and the
            # read-back says what is left.
            if (-not $planMissing.Count -and ($planDelTags.Count -or $plan.UntaggedSafe)) {
                $locks = Read-SitAcrLocks $Registry $rt $repo
                if ($locks.Ok) { $lk = Get-SitLockedDeletes -Plan $plan -Tags @($locks.Tags) -Manifests @($locks.Manifests) }
                else { Write-SitLog "image prune: $repo`: the lock attributes could not be read ($($locks.Why)) - a locked tag or manifest stays this time (acr purge skips it); the read-back says what is left" WARN }
                if ($lk.Count) { Write-SitLog "image prune: $repo`: $($lk.Count) locked item(s) the rule may delete - unlocked, then deleted (acr purge --include-locked): $(@(@($lk.Tags) + @($lk.Digests)) -join ', ')" INFO }
            }
            $cmd = Get-SitImagePruneCommand -Plan $plan -IncludeLocked:([bool]$lk.Count)
            if (-not $cmd) { $x.Ok = -not $planMissing.Count; $x.Skipped = $false; $x.Line = "$repo`: $(if ($planMissing.Count) { 'a running image is not in the registry - nothing deleted' } else { 'nothing to delete' }); $(Format-SitPruneCounts -Kept $keptN)"; Write-SitLog "image prune (read back): $($x.Line)" $(if ($x.Ok) { 'OK' } else { 'WARN' }); continue }
            $yaml = "version: v1.1.0`nsteps:`n  - cmd: $cmd`n    disableWorkingDirectoryOverride: true`n    timeout: 600`n"
            $pr = Invoke-SitRest -Method POST -Uri "$arm$AcrId/scheduleRun?api-version=2019-06-01-preview" -Auth $Auth -Body @{
                type = 'EncodedTaskRunRequest'; encodedTaskContent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml)); platform = @{ os = 'Linux' }; timeout = 900 }
            $until = [datetime]::UtcNow.AddMinutes(12)
            do { Start-Sleep 10; $st = "$((Invoke-SitRest -Uri "$arm$AcrId/runs/$($pr.properties.runId)?api-version=2019-06-01-preview" -Auth $Auth).properties.status)" } while ($st -in 'Queued', 'Started', 'Running' -and [datetime]::UtcNow -lt $until)
            # the read-back: every kept manifest is still there, no deleted tag is left (a tag acr purge --ago 1d kept on purpose
            # is said as such, never as "not clean" - Get-SitPruneReadBack)
            $after = @(Read-SitAcrRepoView $Registry $repo $h @($running + $pending))
            $leftTags = @($after | ForEach-Object { @($_.tags) } | Where-Object { $_ })
            $afterDigests = @($after | ForEach-Object { "$($_.digest)" })   # never $after.digest: an empty read-back has no member to enumerate
            $lost = @(@($plan.Keep) | Where-Object { $_ -and $_ -notin $afterDigests -and -not (Read-SitAcrManifest $Registry $repo $_ $h) })
            $tagTimes = if (@($planDelTags | Where-Object { $_ -in $leftTags }).Count) { Read-SitAcrTagTimes $Registry $rt $repo } else { @{} }
            # a locked MANIFEST is judged against ACR's manifest list after the run (an untagged one is not in the tag view)
            $leftD = $null
            if (@($lk.Digests).Count) { $la = Read-SitAcrLocks $Registry $rt $repo; if ($la.Ok) { $leftD = @($la.Manifests | ForEach-Object { "$($_.digest)" }) } }
            $rb = Get-SitPruneReadBack -Repo $repo -RunId "$($pr.properties.runId)" -Status $st -DeleteTags @($plan.DeleteTags) -LeftTags $leftTags -Lost $lost -TagTimes $tagTimes -Kept $keptN -LockedTags @($lk.Tags) -LockedDigests @($lk.Digests) -LeftDigests $leftD
            $x.Skipped = $false; $x.Ok = $rb.Ok; $x.Line = $rb.Line; $x.Counts = $rb.Counts
        } catch { $x.Skipped = $false; $x.Ok = $false; $x.Line = "$repo`: $((("$($_.Exception.Message)") -split "`n")[0]) - what is not yet deleted is kept; $(Format-SitPruneCounts -Kept $keptN -Failed 1)" }
        Write-SitLog "image prune (read back): $($x.Line)" $(if ($x.Ok) { 'OK' } else { 'WARN' })
    }
    $res
}

function Save-SitDeployPruneState {
    <# IMAGEPRUNE-FRESH (1.2.48, task 6b621839): the deploy's clean-up (internal and the installer) recorded for the heartbeat -
       releases/imagepatch-state.json imagePrune + imagePruneAtUtc + imagePruneVersion (this checkout's VERSION), merged with
       the other deploy's repositories of the same version (src/ScheduleIT/ScheduleIT.ImagePatch.ps1 Save-SitImagePruneState;
       needs the ScheduleIT module, which Deploy-SitWeb / Deploy-SitCloudJobs import). Never fails the deploy: said. #>
    param([AllowEmptyCollection()][object[]]$Results = @(), [Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)]$Auth, [Parameter(Mandatory)][string]$Repo)
    $ver = try { "$(Get-Content -LiteralPath (Join-Path $Repo 'VERSION') -TotalCount 1)".Trim() } catch { '' }
    $why = Save-SitImagePruneState -Account $Account -Auth $Auth -Report (ConvertTo-SitDeployPruneReport -Results @($Results)) -ProductVersion $ver -Merge
    if ($why) { Write-SitLog "image prune: the clean-up is NOT recorded for the heartbeat ($why) - the next deploy records it" WARN }
    else { Write-SitLog "image prune: recorded for the heartbeat (releases/imagepatch-state.json, version $ver)" OK }
}
