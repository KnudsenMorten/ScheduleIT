# ScheduleIT.ImagePatch.ps1 -- dot-sourced by ScheduleIT.psm1. The UPDATER's half of a customer install's image-only
# security release (1.2.23; framework SEC-PATCH-PIPELINE-1 points 2-3, SEC-LANE-1 G3 / G5, IMAGE-30MIN-1, SEC-AUTO-UPDATE-1,
# IMAGE-PRUNE point 5, AUDIT-1, NO-SILENT-ACTION-1; Invardia ruling 2026-12-05).
#
# The updater's 15-minute pull (Invoke-SitProPull) applies the ring's release as always. When that release is an IMAGE-ONLY
# release (<base>.N, image-only.json inside the signed archive, fromVersion = the version this install ran), the updater
# does NOT rebuild anything itself - it holds none of the rights for it, and none on caj-sit-imagepatch. It WAKES the
# install's own image patch job: ONE message on the install's queue sit-imagepatch that carries the signed manifest (and
# the release's 15-minute download link). The job verifies Invardia's signature itself before it touches anything.
#
# The job's outcome comes back on caj-sit-updater's OWN tags (the release record: sit-patch-release = rel-<v>;<state>,
# sit-patch-release-why, sit-patch-prune), which this job may read: each outcome is audited ONCE, a rollback or a failure
# fails this run ONCE (never silent), and the imagePrune totals go into releases/imagepatch-state.json (the update record
# the portal and the heartbeat read). A release the job does not take is woken again every run, at most 4 times, then said.
#
# Pure parts are tested (tests/ScheduleIT.ImagePatchRelease.Tests.ps1); Invoke-SitImagePatchStep takes seams for its calls.

$script:SitPatchStateBlob = 'imagepatch-state.json'
$script:SitPatchQueue = 'sit-imagepatch'
$script:SitPatchMaxWakes = 4

function Get-SitImageOnlyMarker {
    <# image-only.json of a VERIFIED archive (its SHA-256 is the signed one), or $null: { imageOnly, version, fromVersion,
       imageDiff } (EPS's marker shape). A four-part version without the marker is a normal release. Pure over the text. #>
    param([AllowEmptyString()][AllowNull()][string]$Text, [Parameter(Mandatory)][string]$Version)
    if (-not "$Text".Trim()) { return $null }
    $d = try { $Text | ConvertFrom-Json } catch { return $null }
    if ($d.imageOnly -ne $true -or "$($d.version)" -ne $Version -or $Version -notmatch '^\d+\.\d+\.\d+\.\d+$') { return $null }
    $base = ($Version -split '\.')[0..2] -join '.'
    if ("$($d.fromVersion)" -ne $base) { return $null }
    [pscustomobject]@{ Version = $Version; FromVersion = $base; ImageDiff = $d.imageDiff }
}
function New-SitPatchState {
    <# The record of an image-only release this install applied (pure): eligible only when its fromVersion is the version the
       install RAN before it (SEC-LANE-1 "same code": the short path only from the version the install runs). #>
    param([Parameter(Mandatory)]$Marker, [Parameter(Mandatory)][long]$Sequence, [AllowEmptyString()][string]$RanBefore, [datetime]$NowUtc = [datetime]::UtcNow)
    $ran = "$RanBefore" -replace '-dirty$', ''
    # 1.2.23 reviews of 75e54db: <from> itself or an earlier patch of it, and LOWER than this release (1.2.23.2 after 1.2.23.1)
    $ok = Test-SitImagePatchFrom -Ran $ran -From $Marker.FromVersion -Target $Marker.Version
    [ordered]@{ version = $Marker.Version; fromVersion = $Marker.FromVersion; sequence = $Sequence; ranBefore = $ran
        taskId = 'rel-' + ($Marker.Version -replace '\.', '-'); eligible = $ok; outcome = $(if ($ok) { 'pending' } else { 'skipped' })
        # person-read (lines, audits): never the four-part number (SEC-LANGUAGE-1, owner 2026-12-08) - the versions stay in
        # the machine fields above
        why = $(if ($ok) { '' } else { "it is not for the release this install ran ($(if ($ran -match '^\d+\.\d+\.\d+$') { $ran } elseif ($ran) { 'an earlier image update' } else { 'unknown' })) - its images move with the next deploy" })
        wakes = 0; lastWakeUtc = ''; firstSeenUtc = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); audited = @(); imagePrune = $null
        # 1.2.37 (SEC-LANGUAGE-1 part 1): Microsoft's image + version + release time it moves to (image-only.json's imageDiff)
        image = (Get-SitImageUpdateName -Digests @(Get-SitImageDiffDigests $Marker.ImageDiff)) }
}
function ConvertFrom-SitReleaseRecord {
    # caj-sit-updater's tags (the job's release record) -> { TaskId; State; Why; At; Prune } or $null (pure)
    param($Tags)
    $get = { param($k) if ($Tags -is [System.Collections.IDictionary]) { if ($Tags.Contains($k)) { "$($Tags[$k])" } } elseif ($Tags -and $Tags.PSObject.Properties[$k]) { "$($Tags.$k)" } }
    $r = "$(& $get 'sit-patch-release')"
    if ($r -notmatch '^(rel-[0-9-]{7,40}|code-[0-9-]{5,40});(running|released|rolledback|failed)$') { return $null }
    [pscustomobject]@{ TaskId = $Matches[1]; State = $Matches[2]; Why = "$(& $get 'sit-patch-release-why')"; At = "$(& $get 'sit-patch-release-at')"; Prune = (ConvertFrom-SitPruneTag "$(& $get 'sit-patch-prune')" -Counts "$(& $get 'sit-patch-prune-counts')") }
}
function ConvertFrom-SitPruneTag {
    <# the job's sit-patch-prune tag -> the imagePrune key of the update report (IMAGE-PRUNE point 5; the wire shape Invardia
       reads from PIM and SI): { done, deleted, repos: [ { repo, before, kept, children, deleted, left, failed } ] }; $null when
       there is none (pure). 'd=1;x=7;sit-jobs=5/1/0/4/1;sit-web=3/1/1/2/1!' ('!' = a kept image missing in the read-back)
       -Counts (1.2.38 review B-L3, lane l39d): the job's sit-patch-prune-counts tag, 'v=<rel-id>;<repo>=<unlocked>/<failedCount>;...'
       - the amended rule's two counts on their own tag, because a 1.2.37 updater's regex drops a repository entry that carries
       them; read only when it names the same release as -Tag (or -Tag names none). The 1.2.38 job's form (the counts inside
       -Tag after <left>) is still read. #>
    param([AllowEmptyString()][AllowNull()][string]$Tag, [AllowEmptyString()][AllowNull()][string]$Counts = '')
    if (-not "$Tag".Trim()) { return $null }
    # 'v=<rel-id>;' = the release these totals belong to; 'pending' = its clean-up has no totals yet (product review round 2, F1)
    $o = [ordered]@{ done = $false; deleted = 0; repos = @(); for = ''; pending = $false }
    foreach ($p in ("$Tag" -split ';')) {
        if ($p -match '^v=(rel-[0-9-]{7,40}|code-[0-9-]{5,40})$') { $o.for = $Matches[1] }
        elseif ($p -eq 'pending') { $o.pending = $true }
        elseif ($p -match '^d=([01])$') { $o.done = $Matches[1] -eq '1' }
        elseif ($p -match '^x=(\d+)$') { $o.deleted = [int]$Matches[1] }
        # lane l38d (IMAGE-PRUNE amended 2026-12-08 point 4): '/<unlocked>/<failedCount>' after <left> when one is not 0
        elseif ($p -match '^(sit-[a-z0-9-]+)=(\d+)/(\d+)/(\d+)/(\d+)/(\d+)(?:/(\d+)/(\d+))?(!?)$') {
            $o.repos += [ordered]@{ repo = $Matches[1]; before = [int]$Matches[2]; kept = [int]$Matches[3]; children = [int]$Matches[4]; deleted = [int]$Matches[5]; left = [int]$Matches[6]; failed = $Matches[9] -eq '!'
                unlocked = $(if ($Matches[7]) { [int]$Matches[7] } else { 0 }); failedCount = $(if ($Matches[8]) { [int]$Matches[8] } else { 0 }) }
        }
    }
    if ("$Counts".Trim()) {
        $cFor = ''; $cnt = @{}
        foreach ($p in ("$Counts" -split ';')) {
            if ($p -match '^v=(rel-[0-9-]{7,40}|code-[0-9-]{5,40})$') { $cFor = $Matches[1] }
            elseif ($p -match '^(sit-[a-z0-9-]+)=(\d+)/(\d+)$') { $cnt[$Matches[1]] = @([int]$Matches[2], [int]$Matches[3]) }
        }
        if (-not $o.for -or $cFor -eq $o.for) {
            foreach ($r in $o.repos) { if ($cnt.ContainsKey($r.repo)) { $r.unlocked = $cnt[$r.repo][0]; $r.failedCount = $cnt[$r.repo][1] } }
        }
    }
    $o
}
function ConvertTo-SitImagePruneKey {
    <# Pure (lane l38d; SENT since 1.2.47, TELEMETRY-SAME-1 lane l47d: Invardia confirmed the key live in the wire contract,
       heartbeatstate.ts Update.imagePrune). The heartbeat's Update.imagePrune in EXACTLY Invardia's shape (IMAGE-PRUNE point
       5): { done (bool), deleted (int), atUtc (ISO), version, repos: [ { repo, before, kept, children, deleted, left, failed } ] }
       - failed = the amended rule's failedCount (2026-12-08 point 4, an int); repos: at most 20, each repo lower-case,
       matching ^[a-z0-9][a-z0-9._/-]{0,79}$ (any other left out), unique (the first wins). atUtc / version only when given
       and valid (the field is SOFT: a bad value drops it - so it is sent clean). -Report: ConvertFrom-SitPruneTag's object;
       $null = $null. #>
    param($Report, [AllowEmptyString()][AllowNull()][string]$Version = '', $AtUtc = $null)
    if ($null -eq $Report) { return $null }
    $get = { param($o, [string]$n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $nn = { param($v) $x = 0; if ($null -ne $v -and [int]::TryParse("$v", [ref]$x) -and $x -ge 0) { $x } else { 0 } }   # a whole number >= 0
    $repos = [System.Collections.Generic.List[object]]::new(); $seen = @{}
    foreach ($r in @(& $get $Report 'repos' | Where-Object { $_ })) {
        if ($repos.Count -ge 20) { break }
        $name = "$(& $get $r 'repo')".Trim().ToLowerInvariant()
        if ($name -cnotmatch '^[a-z0-9][a-z0-9._/-]{0,79}$' -or $seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        $repos.Add([ordered]@{ repo = $name; before = (& $nn (& $get $r 'before')); kept = (& $nn (& $get $r 'kept')); children = (& $nn (& $get $r 'children'))
                deleted = (& $nn (& $get $r 'deleted')); left = (& $nn (& $get $r 'left')); failed = (& $nn (& $get $r 'failedCount')) })
    }
    $o = [ordered]@{ done = [bool](& $get $Report 'done'); deleted = (& $nn (& $get $Report 'deleted')) }
    $t = if ($AtUtc) { ConvertTo-SitRecordTime $AtUtc } else { $null }
    if ($t) { $o.atUtc = $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    if ("$Version" -match '^[0-9A-Za-z.+-]{1,50}$') { $o.version = "$Version" }
    $o.repos = @($repos)
    $o
}
function Get-SitHeartbeatImagePrune {
    <# Pure (TELEMETRY-SAME-1, lane l47d). The heartbeat's Update.imagePrune from the updater's image-patch state
       (releases/imagepatch-state.json: imagePrune = the release's totals, version, imagePruneAtUtc) - $null (nothing is sent)
       when the state or its imagePrune is absent / null. #>
    <# IMAGEPRUNE-FRESH (1.2.48, task 6b621839): -RunningVersion (the watcher passes the version it reports) = sent ONLY when it
       is THIS version's clean-up - the state's imagePruneVersion is the running version (or the image-only release of it,
       <running>.N) AND imagePruneAtUtc is set; the key's version is then the running version. Anything else = $null (never
       a stale value: the three customers sent the 1.2.35.2 totals while running 1.2.47). #>
    param($State, [string]$RunningVersion)
    if ($null -eq $State) { return $null }
    $get = { param($k) if ($State -is [System.Collections.IDictionary]) { $State[$k] } elseif ($State.PSObject.Properties[$k]) { $State.$k } else { $null } }
    $p = & $get 'imagePrune'
    if ($null -eq $p) { return $null }
    if ($PSBoundParameters.ContainsKey('RunningVersion')) {
        $at = & $get 'imagePruneAtUtc'
        if (-not "$at".Trim() -or -not (Test-SitPruneVersionCurrent -PruneVersion "$(& $get 'imagePruneVersion')" -RunningVersion $RunningVersion)) { return $null }
        return (ConvertTo-SitImagePruneKey -Report $p -Version $RunningVersion -AtUtc $at)
    }
    ConvertTo-SitImagePruneKey -Report $p -Version "$(& $get 'version')" -AtUtc (& $get 'imagePruneAtUtc')
}
function Test-SitPruneVersionCurrent {
    <# Pure (IMAGEPRUNE-FRESH (2)): is a clean-up recorded for -PruneVersion THIS version's? Equal (a '-dirty' suffix ignored on
       both), or an image-only release of it (<running>.N: its images were cleaned on the running code). Empty = no. #>
    param([AllowEmptyString()][AllowNull()][string]$PruneVersion, [AllowEmptyString()][AllowNull()][string]$RunningVersion)
    $pv = "$PruneVersion".Trim() -replace '-dirty$', ''; $rv = "$RunningVersion".Trim() -replace '-dirty$', ''
    if (-not $pv -or -not $rv) { return $false }
    if ($pv -eq $rv) { return $true }
    $pv -match '^(\d+\.\d+\.\d+)\.\d+$' -and $Matches[1] -eq $rv
}
function ConvertTo-SitDeployPruneReport {
    <# Pure (IMAGEPRUNE-FRESH (1), 1.2.48): a deploy's clean-up results (deploy/SitImagePrune.ps1 Invoke-SitDeployImagePrune: one
       per repository { Repo; Ok; Skipped; Counts { deleted, kept, unlocked, failed } }) -> the imagePrune report in the image
       patch job's shape { done, deleted, repos: [ { repo, before, kept, children, deleted, left, failed, unlocked,
       failedCount } ] }. done = every repository read back clean (a skipped one = not done); before = deleted + kept +
       failed, left = kept + failed (the deploy's read-back counts). No result = $null. #>
    param([AllowNull()][AllowEmptyCollection()][object[]]$Results)
    $rs = @($Results | Where-Object { $_ })
    if (-not $rs.Count) { return $null }
    $get = { param($o, [string]$n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $num = { param($v) $x = 0; if ($null -ne $v -and [int]::TryParse("$v", [ref]$x) -and $x -ge 0) { $x } else { 0 } }
    $repos = @(foreach ($r in $rs) {
            $c = & $get $r 'Counts'
            $del = & $num (& $get $c 'deleted'); $kept = & $num (& $get $c 'kept'); $fc = & $num (& $get $c 'failed')
            [ordered]@{ repo = "$(& $get $r 'Repo')"; before = $del + $kept + $fc; kept = $kept; children = 0; deleted = $del; left = $kept + $fc; failed = $false
                unlocked = (& $num (& $get $c 'unlocked')); failedCount = $fc }
        })
    $done = -not @($rs | Where-Object { -not (& $get $_ 'Ok') -or (& $get $_ 'Skipped') }).Count
    [ordered]@{ done = [bool]$done; deleted = [int](@($repos | ForEach-Object { $_.deleted }) | Measure-Object -Sum).Sum; repos = $repos }
}
function Set-SitImagePruneRecord {
    <# Pure (IMAGEPRUNE-FRESH (1)): the image-patch state (releases/imagepatch-state.json as read, or $null) with THIS clean-up
       recorded - imagePrune = -Report, imagePruneAtUtc, imagePruneVersion = the product version that ran it. Every other key
       stays (the updater's image-only record). -Merge: a clean-up of some repositories only (Deploy-SitWeb: sit-web;
       Deploy-SitCloudJobs: sit-jobs + sit-pkgrun) - when the state already holds a clean-up of the SAME version, its other
       repositories stay and done / deleted cover both. -> the state (ordered) #>
    param([AllowNull()]$State, [Parameter(Mandatory)]$Report, [Parameter(Mandatory)][string]$ProductVersion, [datetime]$AtUtc = [datetime]::UtcNow, [switch]$Merge)
    $get = { param($o, [string]$n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $s = [ordered]@{}
    if ($State -is [System.Collections.IDictionary]) { foreach ($k in @($State.Keys)) { $s[$k] = $State[$k] } }
    elseif ($null -ne $State) { foreach ($p in $State.PSObject.Properties) { $s[$p.Name] = $p.Value } }
    $repos = @(& $get $Report 'repos' | Where-Object { $_ })
    $rep = [ordered]@{ done = [bool](& $get $Report 'done'); deleted = 0; repos = $repos }
    $old = if ($s.Contains('imagePrune')) { $s['imagePrune'] } else { $null }
    if ($Merge -and $old -and "$(if ($s.Contains('imagePruneVersion')) { $s['imagePruneVersion'] })" -eq $ProductVersion) {
        $mine = @($repos | ForEach-Object { "$(& $get $_ 'repo')" })
        $rep.repos = @(@(& $get $old 'repos' | Where-Object { $_ -and "$(& $get $_ 'repo')" -notin $mine }) + $repos)
        $rep.done = $rep.done -and [bool](& $get $old 'done')
    }
    $rep.deleted = [int](@($rep.repos | ForEach-Object { $d = 0; [void][int]::TryParse("$(& $get $_ 'deleted')", [ref]$d); $d }) | Measure-Object -Sum).Sum
    $s['imagePrune'] = $rep
    $s['imagePruneAtUtc'] = $AtUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $s['imagePruneVersion'] = $ProductVersion
    $s
}
function Save-SitImagePruneState {
    <# IMAGEPRUNE-FRESH (1): records a clean-up in releases/imagepatch-state.json (read, Set-SitImagePruneRecord, written) - the
       deploy's prune (internal and the installer) calls it. Never fails the caller: -> '' when written, else why not.
       Seams: -ReadState / -WriteState. #>
    param([string]$Account, $Auth, $Report, [string]$ProductVersion, [switch]$Merge, [scriptblock]$ReadState, [scriptblock]$WriteState, [datetime]$NowUtc = [datetime]::UtcNow)
    if ($null -eq $Report) { return 'no clean-up result' }
    if (-not "$ProductVersion".Trim()) { return 'the product version is not known' }
    if (-not $ReadState) { $ReadState = { $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitPatchStateBlob -Auth $Auth; if ($b -and "$($b.Content)".Trim()) { $b.Content | ConvertFrom-Json -AsHashtable } } }
    if (-not $WriteState) { $WriteState = { param($S) Set-SitBlob -Account $Account -Container releases -Name $script:SitPatchStateBlob -Content ($S | ConvertTo-Json -Depth 8 -Compress) -Auth $Auth | Out-Null } }
    try {
        $st = & $ReadState
        & $WriteState (Set-SitImagePruneRecord -State $st -Report $Report -ProductVersion $ProductVersion -AtUtc $NowUtc -Merge:$Merge)
        ''
    } catch { "$((("$($_.Exception.Message)") -split "`n")[0])" }
}
function New-SitPatchWakeMessage {
    <# The wake for caj-sit-imagepatch (pure): base64 JSON { kind: 'image-patch-release', manifestB64, signature, keyId,
       downloadUrl, version, prune, at }. The signed manifest is Invardia's own bytes; the job trusts nothing else in it. -Kind code-release (RING0-REAL-IMAGES-1 (c), 1.2.48): the same wake for a CODE release, whose images the job builds from source. #>
    param([Parameter(Mandatory)]$Answer, [Parameter(Mandatory)][string]$Version, [AllowEmptyString()][string]$Prune = '', [ValidateSet('image-patch-release', 'code-release')][string]$Kind = 'image-patch-release', [string]$BaseUrl = 'https://invardia.com', [datetime]$NowUtc = [datetime]::UtcNow)
    foreach ($k in 'manifestB64', 'signature', 'keyId', 'downloadUrl') { if (-not "$($Answer.$k)") { throw "the pull answer has no $k" } }
    $url = "$($Answer.downloadUrl)"; if ($url.StartsWith('/')) { $url = "$BaseUrl$url" }
    if ($url -notmatch '^https://') { throw 'the download link is not https' }
    $m = [ordered]@{ kind = $Kind; manifestB64 = "$($Answer.manifestB64)"; signature = "$($Answer.signature)"; keyId = "$($Answer.keyId)"
        downloadUrl = $url; version = $Version; prune = $(if ("$Prune".Trim().ToLowerInvariant() -in 'off', 'false', '0', 'no') { 'off' } else { 'on' }); at = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($m | ConvertTo-Json -Compress)))
}
function Get-SitPatchWakeDecision {
    <# What this run does for the recorded image-only release (pure):
         none      no image-only release waits (or it was skipped / superseded / finished before)
         released  the job's record says released -> audit once (imagepatch.released + image.prune), done
         rolledback / failed -> audit once, fail this run once; a 'failed' is woken again until 4 wakes, a rollback never
         wake      no record yet: wake the job (at most every 14 min, at most 4 times)
         wait      a wake went out less than 14 min ago, or the job says it is RUNNING this release (its record, written in
                   the last 65 min): no wake is spent while it runs (product review of 75e54db)
         gaveup    4 wakes and no record: said once, fails the run once (never silent)
       -> @{ Action; Audit (an action name to write once, or ''); Fail (bool); Line } #>
    param([AllowNull()]$State, $Record, [datetime]$NowUtc = [datetime]::UtcNow, [int]$MaxWakes = $script:SitPatchMaxWakes)
    if (-not $State -or "$($State.outcome)" -in 'skipped', 'superseded', 'released', 'rolledback', 'gaveup', 'not-installed', '') { return @{ Action = 'none'; Audit = ''; Fail = $false; Line = '' } }   # not-installed: the next deploy builds the images on the release's bases
    $tid = "$($State.taskId)"; $aud = @($State.audited)
    $lbl = Get-SitImageUpdateLabel "$($State.image)"   # SEC-LANGUAGE-1: Microsoft's image, never the four-part number
    $mine = $Record -and "$($Record.TaskId)" -eq $tid
    if ($mine -and $Record.State -eq 'released') {
        # closed only on the clean-up totals of THIS release (product review round 2, F1): while they are pending, or the tag
        # still carries another release's totals, the clean-up is in progress - no audit, no close (65 min, then closed
        # without totals, said)
        $pr = $Record.Prune
        $ours = $pr -and -not $pr.pending -and "$($pr.for)" -eq $tid
        $relAt = try { [datetime]::Parse("$($Record.At)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal') } catch { $null }
        if (-not $ours -and $relAt -and ($NowUtc - $relAt).TotalMinutes -lt 65) { return @{ Action = 'wait'; Audit = ''; Fail = $false; Line = "$lbl`: released, its clean-up is still running" } }
        return @{ Action = 'released'; Audit = $(if ('released' -notin $aud) { 'imagepatch.released' } else { '' }); Fail = $false; Line = "$lbl`: the images run on its bases (proven by caj-sit-imagepatch: $($Record.Why))" }
    }
    if ($mine -and $Record.State -eq 'rolledback') {
        return @{ Action = 'rolledback'; Audit = $(if ('rolledback' -notin $aud) { 'imagepatch.rolledback' } else { '' }); Fail = 'rolledback' -notin $aud; Line = "$lbl ROLLED BACK by caj-sit-imagepatch: $($Record.Why) - the images run the previous ones; support looks at it" }
    }
    $wakes = [int]$State.wakes
    $last = if ("$($State.lastWakeUtc)") { [datetime]::Parse("$($State.lastWakeUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal') } else { $null }
    $failedNow = $mine -and $Record.State -eq 'failed' -and ("failed@$($Record.At)" -notin $aud)
    $runAt = if ($mine -and $Record.State -eq 'running' -and "$($Record.At)") { try { [datetime]::Parse("$($Record.At)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal') } catch { $null } } else { $null }
    if ($runAt -and ($NowUtc - $runAt).TotalMinutes -lt 65) { return @{ Action = 'wait'; Audit = ''; Fail = $false; Line = "$lbl`: caj-sit-imagepatch is running it (since $($runAt.ToString('HH:mm'))Z)" } }
    if ($last -and ($NowUtc - $last).TotalMinutes -lt 14 -and -not $failedNow) { return @{ Action = 'wait'; Audit = ''; Fail = $false; Line = "$lbl`: caj-sit-imagepatch was woken $([int]($NowUtc - $last).TotalMinutes) min ago" } }
    if ($wakes -ge $MaxWakes) {
        return @{ Action = 'gaveup'; Audit = 'imagepatch.gaveup'; Fail = $true; FailedAudit = $failedNow; Line = "$lbl`: caj-sit-imagepatch did not apply it after $wakes wakes$(if ($mine -and $Record.State -eq 'failed') { " (last: $($Record.Why))" }) - its images stay as they are; support looks at it" }
    }
    @{ Action = 'wake'; Audit = $(if ($failedNow) { 'imagepatch.failed' } else { '' }); Fail = $failedNow
        Line = "$lbl`: $(if ($failedNow) { "caj-sit-imagepatch failed ($($Record.Why)) - woken again" } else { 'waking caj-sit-imagepatch' }) (wake $($wakes + 1) of $MaxWakes)" }
}

$script:SitSelfStateBlob = 'imagepatch-self.json'
function ConvertFrom-SitSelfUpdateTag {
    <# caj-sit-updater's tags -> the image patch job's last SELF-UPDATE (1.2.31 (f), owner decision a5491fd1): { sequence;
       state started|ok|failed|rolledback; commit; prev; why; atUtc } or $null (pure). The job writes sit-patch-self =
       '<sequence>;<state>;<commit>' + -prev / -why / -at. Twin: deploy/image-patch/Invoke-SitImagePatch.ps1
       ConvertFrom-SitSelfTag (a test keeps them equal). #>
    param($Tags)
    $get = { param($k) if ($Tags -is [System.Collections.IDictionary]) { if ($Tags.Contains($k)) { "$($Tags[$k])" } } elseif ($Tags -and $Tags.PSObject.Properties[$k]) { "$($Tags.$k)" } }
    if ("$(& $get 'sit-patch-self')" -notmatch '^(\d{1,12});(started|ok|failed|rolledback);([0-9a-f]{7,40})$') { return $null }
    [ordered]@{ sequence = [long]$Matches[1]; state = $Matches[2]; commit = $Matches[3]; prev = "$(& $get 'sit-patch-self-prev')"; why = "$(& $get 'sit-patch-self-why')"; atUtc = "$(& $get 'sit-patch-self-at')" }
}
function Sync-SitSelfUpdateState {
    <# The updater's copy of the image patch job's self-update record (1.2.31 (f)): caj-sit-updater's own tags ->
       releases/imagepatch-self.json, which the watcher turns into the heartbeat's setupStep image-patch-self. Written only
       when it changed; a failed or rolled-back self-update is said as an ERROR line once (the job itself reports
       "self-update refused / rolled back"). Seams: -ReadTags, -ReadState, -WriteState. -> @{ Lines; State } #>
    param([Parameter(Mandatory)][scriptblock]$ReadTags, [Parameter(Mandatory)][scriptblock]$ReadState, [Parameter(Mandatory)][scriptblock]$WriteState)
    $lines = [System.Collections.Generic.List[object]]::new()
    $s = ConvertFrom-SitSelfUpdateTag (& $ReadTags)
    if (-not $s) { return @{ Lines = @(); State = $null } }
    $old = try { & $ReadState } catch { $null }
    $same = $old -and "$($old.sequence)" -eq "$($s.sequence)" -and "$($old.state)" -eq "$($s.state)" -and "$($old.atUtc)" -eq "$($s.atUtc)"
    if (-not $same) {
        & $WriteState $s
        $lines.Add(@{ Level = $(switch ($s.state) { 'ok' { 'OK' } 'started' { 'INFO' } default { 'ERROR' } })
            Text = "image patch self-update (release sequence $($s.sequence), $($s.commit)): $($s.state)$(if ($s.why -and $s.why -ne '-') { " - $($s.why)" })" })
    }
    @{ Lines = @($lines); State = $s }
}

function Invoke-SitImagePatchStep {
    <# The updater's step, every run, after the pull (customer installs: SIT_IMAGEPATCH_QUEUE is set by the deploy).
       -Pull: Get-SitLastPull (what Invoke-SitProPull saw this run). -ReadRecord / -SendWake / -ReadState / -WriteState: seams
       (default: caj-sit-updater's own tags over ARM, the install's queue, releases/imagepatch-state.json). -> @{ Lines; Failed } #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$ResourceGroupId, $Pull, [hashtable]$Auth = @{ Kind = 'Auto' },
          [scriptblock]$Audit = { param($Action, $Details, $More) }, [string]$Prune = '', [string]$Queue = $script:SitPatchQueue,
          [scriptblock]$ReadRecord, [scriptblock]$SendWake, [scriptblock]$ReadState, [scriptblock]$WriteState, [datetime]$NowUtc = [datetime]::UtcNow, [string]$BaseUrl = 'https://invardia.com')
    if (-not $ReadRecord) { $ReadRecord = { (Invoke-SitRest -Uri "https://management.azure.com$ResourceGroupId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $Auth).tags } }
    if (-not $SendWake) { $SendWake = { param($Text) Send-SitQueueMessage -Account $Account -Queue $Queue -Text $Text -TtlSec 1200 -Auth $Auth } }
    if (-not $ReadState) { $ReadState = { $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitPatchStateBlob -Auth $Auth; if ($b) { $b.Content | ConvertFrom-Json -AsHashtable } } }
    if (-not $WriteState) { $WriteState = { param($S) Set-SitBlob -Account $Account -Container releases -Name $script:SitPatchStateBlob -Content ($S | ConvertTo-Json -Depth 8 -Compress) -Auth $Auth | Out-Null } }
    $lines = [System.Collections.Generic.List[object]]::new(); $failed = $false
    $st = & $ReadState
    if ($st -and -not ($st -is [System.Collections.IDictionary])) { $st = $st | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable }
    $changed = $false
    # 1. a release this run applied: an image-only one opens a new record; a normal one ends a waiting record (superseded)
    # RING0-REAL-IMAGES-1 (c) (1.2.48): a STAGED code release (images follow) supersedes a waiting image-only record the same way
    if ($Pull -and "$($Pull.Result)" -in 'applied-new', 'staged') {
        if ($Pull.Marker -and $st -and "$($st.version)" -eq "$($Pull.Marker.Version)") { }   # the same release written again (a pointer repair): its record stays
        elseif ($Pull.Marker) {
            $st = New-SitPatchState -Marker $Pull.Marker -Sequence ([long]$Pull.Sequence) -RanBefore "$($Pull.RanBefore)" -NowUtc $NowUtc
            $changed = $true
            if ($st.outcome -eq 'skipped') {
                $lines.Add(@{ Level = 'WARN'; Text = "$(Get-SitImageUpdateLabel "$($st.image)"): not applied to the images - $($st.why)" })
                & $Audit 'imagepatch.skip' "$(Get-SitImageUpdateLabel "$($st.image)") not applied to the images: $($st.why)" @{ Target = "release|$($st.version)"; Outcome = 'held'; After = @{ version = $st.version; fromVersion = $st.fromVersion; ranBefore = $st.ranBefore } }
            } else { $lines.Add(@{ Level = 'OK'; Text = "$(Get-SitImageUpdateLabel "$($st.image)") applied (it is for the release this install ran): its images are rebuilt by caj-sit-imagepatch" }) }
        } elseif ($st -and "$($st.outcome)" -in 'pending') {
            $st.outcome = 'superseded'; $st.why = 'a newer release replaced it before its images were patched'; $changed = $true
            $lines.Add(@{ Level = 'WARN'; Text = "$(Get-SitImageUpdateLabel "$($st.image)"): superseded by a newer release before its images were patched" })
        }
    }
    # 2. what the job recorded, and what this run does
    $rec = $null
    if ($st -and "$($st.outcome)" -eq 'pending') { try { $rec = ConvertFrom-SitReleaseRecord (& $ReadRecord) } catch { $lines.Add(@{ Level = 'WARN'; Text = "$(Get-SitImageUpdateLabel "$($st.image)"): caj-sit-updater's release record could not be read ($(("$($_.Exception.Message)" -split "`n")[0]))" }) } }
    $d = Get-SitPatchWakeDecision -State $st -Record $rec -NowUtc $NowUtc
    if ($d.Line) { $lines.Add(@{ Level = $(switch ($d.Action) { 'released' { 'OK' } { $_ -in 'rolledback', 'gaveup' } { 'ERROR' } 'wake' { if ($d.Fail) { 'ERROR' } else { 'OK' } } default { 'INFO' } }); Text = $d.Line }) }
    if ($d.Fail) { $failed = $true }
    $aud = [System.Collections.Generic.List[string]]::new(); foreach ($x in @($st.audited)) { if ($x) { $aud.Add("$x") } }
    switch ($d.Action) {
        'released' {
            $ownPrune = if ($rec.Prune -and -not $rec.Prune.pending -and "$($rec.Prune.for)" -eq "$($st.taskId)") { $rec.Prune } else { $null }
            $st.outcome = 'released'; $st.imagePrune = $ownPrune; $changed = $true
            # TELEMETRY-SAME-1 (1.2.47): when the totals were recorded - the job's release time, else this run's (Update.imagePrune.atUtc)
            $st.imagePruneAtUtc = $(if ($ownPrune) { $pAt = ConvertTo-SitRecordTime "$($rec.At)"; if (-not $pAt) { $pAt = $NowUtc.ToUniversalTime() }; $pAt.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } else { '' })
            # IMAGEPRUNE-FRESH (1.2.48): whose clean-up it is - the heartbeat sends it only while that version runs
            $st.imagePruneVersion = $(if ($ownPrune) { "$($st.version)" } else { '' })
            if ($d.Audit) {
                & $Audit $d.Audit "$(Get-SitImageUpdateLabel "$($st.image)"): caj-sit-imagepatch rebuilt and swapped the images, proven ($($rec.Why))" @{ Target = "release|$($st.version)"; Outcome = 'ok'; After = @{ version = $st.version; fromVersion = $st.fromVersion; record = $rec.Why } }
                $p = $ownPrune
                $pruneLine = if ($p) { "image prune after $(Get-SitImageUpdateLabel "$($st.image)"): $(if ($p.done) { 'done' } else { 'NOT done' }), $($p.deleted) deleted - $(@($p.repos | ForEach-Object { "$($_.repo) $($_.before) -> $($_.left)$(if ($_.failed) { ' (a kept image missing!)' })" }) -join ', ')" } else { "image prune after $(Get-SitImageUpdateLabel "$($st.image)"): no totals recorded" }
                & $Audit 'image.prune' $pruneLine @{ Target = "registry|$($st.version)"; Outcome = $(if ($p -and $p.done) { 'ok' } else { 'error' }); After = $p }
                # closed WITHOUT this release's totals (65 min passed, 1.2.23 review LOW): a WARN line, never an OK one. A failed
                # run ONLY when THIS release's own totals name a kept image missing ('!'; 1.2.24 review LOW, 1.2.26): totals the
                # tag still carries from another release are not this release's result - they are named, never counted
                $bang = if ($p) { @($p.repos | Where-Object { $_.failed }).Count } else { 0 }
                if (-not $p) { $pruneLine += " for this release within 65 min$(if ($rec.Prune -and "$($rec.Prune.for)") { " (the totals on the job are another release's - not counted)" })" }
                $lines.Add(@{ Level = $(if ($bang) { 'ERROR' } elseif (-not $p) { 'WARN' } else { 'OK' }); Text = $pruneLine })
                if ($bang) { $failed = $true }
                $aud.Add('released')
            }
        }
        'rolledback' {
            $st.outcome = 'rolledback'; $st.why = "$($rec.Why)"; $changed = $true
            if ($d.Audit) { & $Audit $d.Audit "$(Get-SitImageUpdateLabel "$($st.image)") rolled back: $($rec.Why)" @{ Target = "release|$($st.version)"; Outcome = 'error'; ErrorText = "$($rec.Why)" }; $aud.Add('rolledback') }
        }
        'gaveup' {
            $st.outcome = 'gaveup'; $changed = $true
            # the final failure is its own row, apart from the give-up (product review of 75e54db)
            if ($d.FailedAudit) { & $Audit 'imagepatch.failed' "$(Get-SitImageUpdateLabel "$($st.image)"): caj-sit-imagepatch failed - $($rec.Why)" @{ Target = "release|$($st.version)"; Outcome = 'error'; ErrorText = "$($rec.Why)" } }
            & $Audit $d.Audit $d.Line @{ Target = "release|$($st.version)"; Outcome = 'error'; ErrorText = $(if ($rec) { "$($rec.Why)" } else { 'the job took no wake' }) }
        }
        'wake' {
            if ($d.Audit) { & $Audit $d.Audit "$(Get-SitImageUpdateLabel "$($st.image)"): caj-sit-imagepatch failed - $($rec.Why)" @{ Target = "release|$($st.version)"; Outcome = 'error'; ErrorText = "$($rec.Why)" }; $aud.Add("failed@$($rec.At)"); $changed = $true }
            # the wake needs the signed answer of THIS release with a fresh link: Invardia answers every pull with the ring's release
            if (-not $Pull -or -not $Pull.Answer -or "$($Pull.Version)" -ne "$($st.version)") {
                $lines.Add(@{ Level = 'WARN'; Text = "$(Get-SitImageUpdateLabel "$($st.image)"): this run's pull did not bring its signed answer ($(if ($Pull) { 'the ring answered another release' } else { 'no answer' })) - woken next run" })
            } else {
                try {
                    & $SendWake (New-SitPatchWakeMessage -Answer $Pull.Answer -Version $st.version -Prune $Prune -BaseUrl $BaseUrl -NowUtc $NowUtc)
                    $st.wakes = [int]$st.wakes + 1; $st.lastWakeUtc = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); $changed = $true
                    & $Audit 'imagepatch.request' "caj-sit-imagepatch woken for $(Get-SitImageUpdateLabel "$($st.image)") signed by Invardia (wake $($st.wakes); image prune $(if ("$Prune".Trim().ToLowerInvariant() -in 'off', 'false', '0', 'no') { 'off' } else { 'on' }))" @{ Target = "release|$($st.version)"; Outcome = 'ok'; After = @{ version = $st.version; fromVersion = $st.fromVersion; wake = $st.wakes } }
                } catch {
                    $m = ("$($_.Exception.Message)" -split "`n")[0]
                    # the updater's Sender on sit-imagepatch is part of every customer install (Invardia ruling 2026-12-05):
                    # missing = a failed run with the way out, never a silent wait; the wake is not counted
                    $failed = $true
                    if ($m -match 'HTTP 403|AuthorizationPermissionMismatch|AuthorizationFailure') { $lines.Add(@{ Level = 'ERROR'; Text = "$(Get-SitImageUpdateLabel "$($st.image)"): this install's updater may not send to sit-imagepatch (its right is missing) - run the installer again; the next run wakes the image patch job" }) }
                    else { $lines.Add(@{ Level = 'ERROR'; Text = "$(Get-SitImageUpdateLabel "$($st.image)"): the wake could not be sent ($m) - the next run tries again" }) }
                }
            }
        }
    }
    if ($st) { $st.audited = @($aud) }
    if ($changed -and $st) { try { & $WriteState $st } catch { $lines.Add(@{ Level = 'WARN'; Text = "imagepatch-state.json not written: $(("$($_.Exception.Message)" -split "`n")[0])" }) } }
    @{ Lines = @($lines); Failed = $failed; State = $st }
}
