#Requires -Version 7.2
<#
  ScheduleIT.ImageBuild.ps1 -- the ONE definition of two image rules every ScheduleIT image follows (1.2.33, lane l33d;
  Invardia rulings 2026-12-08). Pure: no call leaves the process.

  1. The CANONICAL OS-update layer (Invardia rule 2026-12-08, all products: "OS security updates at build"). Every image built
     on the sdk base (cloud/Dockerfile, cloud/Dockerfile.pkgrun, deploy/image-patch/Dockerfile, and the image patch job's
     rebuild without source, New-SitPatchDockerfile) carries EXACTLY this block right after its FROM: the two rule lines,
     the guard's reason lines (comments), one RUN that takes Ubuntu's pending updates (apt-get upgrade only, no package is
     added), an optional version GUARD on a package family, and the pwsh start check. web/Dockerfile (chiseled, no apt) has
     none. Get-SitOsUpdateLayer writes it; Remove-SitOsUpdateLayer finds it (tools/Get-SitChangeLabel.ps1: a Dockerfile diff
     whose only change, digests aside, is this block - added, removed, or only its guarded version / package list or its
     reason lines changed - is still an IMAGE change). Any other text is not the block.
  2. IMAGE-PRUNE's keep rule (framework IMAGE-PRUNE, owner FINAL 2026-11-16: "we agreed NOT to keep 1 previous, only the
     current"; rollback = roll forward): a repository keeps what RUNS plus a PENDING image (a new build not yet running, a
     self-update image built but not yet live) and what those need (an index's children, the referrers - signatures,
     attestations - of a kept manifest). Get-SitImageKeepPlan is that rule; Get-SitImagePruneCommand turns it into the one
     acr purge command an ACR run executes (the registry's own run token: no delete right on any identity).
     IMAGE-PRUNE amended 2026-12-08 (points 3 + 4, lane l38d): a LOCKED tag or manifest (writeEnabled / deleteEnabled =
     false) the rule may delete is unlocked, then deleted - acr purge --include-locked, added ONLY when the plan has such an
     item (Get-SitLockedDeletes; Test-SitAcrLocked), by the same ACR run and its run token (no new right on any identity).
     A kept item is never in the purge's filter, so it is never unlocked. The read-back says deleted / kept / unlocked /
     failed per repository (Format-SitPruneCounts, one text for both builders).

  Dot-sourced by ScheduleIT.Common.psm1 (it ships with every release part), by tools/Get-SitChangeLabel.ps1 and by
  deploy/image-patch/Invoke-SitImagePatch.ps1 (its -Library mode too).
#>

# ---- 1. the canonical OS-update layer -----------------------------------------------------------------------------------
# The rule's two lines: fixed.
$script:SitOsUpdateRule = @(
    '# OS security updates at build (Invardia rule 2026-12-08, all products): every build takes Ubuntu''s pending updates'
    '# (apt-get upgrade only, no package is added), so the image carries noble-security''s fixes before Microsoft''s base does.'
)
# The RUN: its head (the upgrade), the optional guard (<PACKAGES> / <VERSION>) and the start check. Line breaks are LF.
$script:SitOsUpdateRunHead = @(
    'RUN set -eu \'
    ' && apt-get update \'
    ' && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends -o Dpkg::Options::=--force-confold \'
    ' && apt-get clean \'
    ' && rm -rf /var/lib/apt/lists/* \'
    # CVE-2026-128145 (1.2.46): the SDK's unused developer tools carry Microsoft.Bcl.Cryptography 10.0.2 - removed, and the
    # build fails on any copy of the DLL left in the image (a rebuild by caj-sit-imagepatch carries the same two lines)
    ' && rm -rf /usr/share/dotnet/sdk/*/DotnetTools \'
    ' && if [ -n "$(find / -xdev -name ''Microsoft.Bcl.Cryptography*.dll'' -print -quit)" ]; then find / -xdev -name ''Microsoft.Bcl.Cryptography*.dll'' >&2; echo ''Microsoft.Bcl.Cryptography is still in the image (CVE-2026-128145)'' >&2; exit 1; fi \'
)
$script:SitOsUpdateGuard = @(
    ' && for p in <PACKAGES>; do \'
    '      v="$(dpkg-query -W -f=''${Version}'' "$p" 2>/dev/null || true)"; \'
    '      if [ -n "$v" ] && ! dpkg --compare-versions "$v" ge <VERSION>; then echo "$p $v is below <VERSION>" >&2; exit 1; fi; \'
    '    done \'
)
$script:SitOsUpdateStartCheck = ' && pwsh -NoProfile -NonInteractive -Command ''if ($PSVersionTable.PSVersion.Major -lt 7) { exit 1 }; "pwsh $($PSVersionTable.PSVersion)"'''
# The guard in force (1.2.32.1's finding, carried by 1.2.33): Defender High on the util-linux family, fixed in noble-security.
$script:SitOsUpdateGuardNow = [ordered]@{
    Packages   = @('bsdutils', 'libblkid1', 'libmount1', 'libsmartcols1', 'libuuid1', 'mount', 'util-linux')
    MinVersion = '2.39.3-9ubuntu6.7'
    Why        = @(
        '# 1.2.32.1: Defender High on the util-linux family (bsdutils libblkid1 libmount1 libsmartcols1 libuuid1 mount util-linux),'
        '# CVE-2026-76642, fixed in 2.39.3-9ubuntu6.7 (noble-security): the guard fails the build below that version. The build'
        '# then proves pwsh starts. The guard can go when Microsoft''s base ships the fix; the upgrade stays (the rule).'
        '# CVE-2026-128145 (1.2.46, Invardia 2026-12-10 from EPS''s fix): Microsoft.Bcl.Cryptography 10.0.2 ships only in the SDK''s'
        '# unused developer tools (DotnetTools: dotnet-user-jwts ...) - removed in this RUN, and the build fails if any copy of'
        '# the DLL is left in the merged filesystem (the base layer keeps its bytes; a per-layer scan would need a flattened image).'
    )
}

function Get-SitOsUpdateLayer {
    <# The canonical block as Dockerfile text (LF, no trailing line break). Default: the guard in force. -NoGuard: the rule
       lines, the upgrade and the start check only (when Microsoft's base ships the guarded fix). #>
    [CmdletBinding(DefaultParameterSetName = 'guard')]
    param([Parameter(ParameterSetName = 'guard')][string[]]$Packages = $script:SitOsUpdateGuardNow.Packages,
          [Parameter(ParameterSetName = 'guard')][string]$MinVersion = $script:SitOsUpdateGuardNow.MinVersion,
          [Parameter(ParameterSetName = 'guard')][string[]]$Why = $script:SitOsUpdateGuardNow.Why,
          [Parameter(ParameterSetName = 'none')][switch]$NoGuard)
    $l = [System.Collections.Generic.List[string]]::new()
    foreach ($x in $script:SitOsUpdateRule) { $l.Add($x) }
    if (-not $NoGuard) {
        foreach ($p in $Packages) { if ($p -cnotmatch '^[a-z0-9][a-z0-9.+-]*$') { throw "'$p' is not a Debian package name" } }
        if ($MinVersion -cnotmatch '^[0-9A-Za-z.:~+-]+$') { throw "'$MinVersion' is not a Debian version" }
        foreach ($w in $Why) { if ($w -notmatch '^#') { throw "a reason line must be a comment ('$w')" }; $l.Add($w) }
    }
    foreach ($x in $script:SitOsUpdateRunHead) { $l.Add($x) }
    if (-not $NoGuard) { foreach ($x in $script:SitOsUpdateGuard) { $l.Add($x.Replace('<PACKAGES>', ($Packages -join ' ')).Replace('<VERSION>', $MinVersion)) } }
    $l.Add($script:SitOsUpdateStartCheck)
    $l -join "`n"
}

function Get-SitOsUpdateLayerPattern {
    # the regex that matches ONE canonical block (multi-line; LF): the rule lines, any comment lines (the guard's reason),
    # the RUN head, the guard (optional; any package list, the SAME version in both places) and the start check, with its
    # line break. Nothing else matches: one changed character in the RUN is not the block.
    $esc = { param([string[]]$Lines) [regex]::Escape(($Lines -join "`n") + "`n") }
    $g = (& $esc $script:SitOsUpdateGuard).Replace('<PACKAGES>', '[a-z0-9][a-z0-9.+-]*(?:\ [a-z0-9][a-z0-9.+-]*)*')
    $i = $g.IndexOf('<VERSION>'); $g = $g.Substring(0, $i) + '(?<v>[0-9A-Za-z.:~+-]+)' + $g.Substring($i + 9).Replace('<VERSION>', '\k<v>')
    '(?m)^' + (& $esc $script:SitOsUpdateRule) + '(?:\#[^\n]*\n)*' + (& $esc $script:SitOsUpdateRunHead) + "(?:$g)?" + [regex]::Escape($script:SitOsUpdateStartCheck) + '(?:\n|\z)'
}

function Remove-SitOsUpdateLayer([AllowNull()][AllowEmptyString()][string]$Text) {
    # the text without its canonical OS-update block; line breaks normalised to LF. 1.2.33 release review round 1 (m4): the
    # block counts ONLY where the rule puts it - ONCE, DIRECTLY after the final FROM line (the guard's reason comment lines
    # are part of the block). Anywhere else, or twice, the text is returned unchanged (so such a diff is not an image change).
    $t = "$Text" -replace "`r`n", "`n"
    $hits = [regex]::Matches($t, (Get-SitOsUpdateLayerPattern))
    if ($hits.Count -ne 1) { return $t }
    $froms = [regex]::Matches($t, '(?im)^FROM[ \t][^\n]*(?:\n|\z)')
    if (-not $froms.Count) { return $t }
    $last = $froms[$froms.Count - 1]
    if ($hits[0].Index -ne ($last.Index + $last.Length)) { return $t }
    $t.Remove($hits[0].Index, $hits[0].Length)
}

# ---- 2. IMAGE-PRUNE's keep rule -----------------------------------------------------------------------------------------
function Get-SitImageKeepPlan {
    <# ONE repository (pure). -Manifests: @{ digest; tags[]; subject (the digest a referrer points at, '' for an image);
       children[] (an index's manifests) }. -Running: what runs now - a tag, or 'sha256:<hex>' when an image is referenced by
       digest. -Pending: an image built but not yet running (the deploy's new build, a self-update image before its PUT).
       Kept = the running + pending manifests and, transitively, their children and referrers. A RUNNING reference that is
       not in the list keeps EVERYTHING (what runs is not known: nothing is deleted); a pending one that is not there is only
       said. A running digest absent from a tag-only list (the deploy reads tags, not untagged manifests) is an untagged
       kept image: then no untagged manifest may go (UntaggedSafe = false).
       -> Repo, Keep (digests), Delete (digests), DeleteTags, Missing, UntaggedSafe, Line #>
    param([Parameter(Mandatory)][string]$Repo, [AllowEmptyCollection()][object[]]$Manifests = @(), [AllowEmptyCollection()][string[]]$Running = @(),
          [AllowEmptyCollection()][string[]]$Pending = @(), [switch]$TaggedOnly, [datetime]$NowUtc = [datetime]::UtcNow)
    # every field is read through $get (l35a): under ScheduleIT.Common's Set-StrictMode -Version 3.0 a missing key / property
    # throws, and the shapes differ (the deploy's view has no createdTime, a test or ACR list may have no subject / children)
    $get = { param($o, [string]$n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $all = @($Manifests | Where-Object { $_ -and "$(& $get $_ 'digest')" })
    $byD = @{}; foreach ($m in $all) { $byD["$(& $get $m 'digest')"] = $m }
    $byTag = @{}; foreach ($m in $all) { foreach ($t in @(& $get $m 'tags' | Where-Object { $_ })) { $byTag["$t"] = "$(& $get $m 'digest')" } }
    $seed = [System.Collections.Generic.List[string]]::new(); $missing = [System.Collections.Generic.List[string]]::new(); $unseen = [System.Collections.Generic.List[string]]::new()
    foreach ($r in @(@($Running | ForEach-Object { @{ ref = "$_"; run = $true } }) + @($Pending | ForEach-Object { @{ ref = "$_"; run = $false } }))) {
        if (-not $r.ref) { continue }
        $d = if ($r.ref -match '^sha256:[0-9a-f]{64}$') { $r.ref } elseif ($byTag.ContainsKey($r.ref)) { $byTag[$r.ref] } else { $null }
        if ($d -and $byD.ContainsKey($d)) { $seed.Add($d); continue }
        if ($d -and $TaggedOnly) { $unseen.Add($d); continue }   # an untagged image a tag list cannot show: kept, never --untagged
        if ($r.run) { $missing.Add($r.ref) } else { $unseen.Add($r.ref) }
    }
    # 1.2.33 release review round 1 (m5 / IMAGE-PRUNE): a manifest created in the last 24 h is KEPT, running or not - another
    # builder's fresh image that no job runs yet (a deploy before its PUT, a patch before its proof) is never deleted
    # 1.2.34 hotfix (gp185): the deploy's registry read (tags + manifests, pull only) has NO createdTime - read it without a
    # strict-mode throw; an unknown age is not "fresh" here, and acr purge --ago 1d still keeps a fresh one at the delete
    foreach ($m in $all) {
        if (Test-SitImageFresh -Created (& $get $m 'createdTime') -NowUtc $NowUtc) { $seed.Add("$(& $get $m 'digest')") }
    }
    $keep = [System.Collections.Generic.HashSet[string]]::new(); $q = [System.Collections.Generic.Queue[string]]::new()
    foreach ($d in $seed) { if ($keep.Add($d)) { $q.Enqueue($d) } }
    while ($q.Count) {
        $d = $q.Dequeue()
        $next = @(@(& $get $byD[$d] 'children' | Where-Object { $_ }) + @($all | Where-Object { "$(& $get $_ 'subject')" -eq $d } | ForEach-Object { "$(& $get $_ 'digest')" }))
        foreach ($n in $next) { if ($keep.Add("$n")) { $q.Enqueue("$n") } }
    }
    # always an array (1.2.35, l35a): an `if` that yields ONE digest unrolls to a plain string, and its .Count throws under the
    # module's Set-StrictMode -Version 3.0 - the deploy prune of a repository with exactly one image to delete stopped there
    $del = @(if (-not $missing.Count) { $all | Where-Object { -not $keep.Contains("$(& $get $_ 'digest')") } | ForEach-Object { "$(& $get $_ 'digest')" } })
    $delTags = @($all | Where-Object { "$(& $get $_ 'digest')" -in $del } | ForEach-Object { @(& $get $_ 'tags') } | Where-Object { $_ } | Sort-Object -Unique)
    $untaggedKept = @(@($keep | Where-Object { -not @(& $get $byD[$_] 'tags' | Where-Object { $_ }).Count }) + @($unseen | Where-Object { $_ -match '^sha256:' }))
    $line = if ($missing.Count) { "$Repo`: $($all.Count) images, a running image is not in the registry ($($missing -join ', ')) - nothing deleted" }
            else { "$Repo`: $($all.Count) images, $($keep.Count) kept (what runs + pending + their children / referrers), $($del.Count) to delete$(if ($unseen.Count) { "; not in the list: $($unseen -join ', ')" })" }
    [pscustomobject]@{ Repo = $Repo; Keep = @($keep); Delete = $del; DeleteTags = $delTags; Missing = @($missing); UntaggedSafe = -not $untaggedKept.Count; Line = $line }
}

function Test-SitImageFresh {
    <# Pure. Was a manifest created in the last 24 h (IMAGE-PRUNE: a fresh image is never deleted)? -Created: ACR's createdTime
       (a string or a datetime); none / unreadable = $false (acr purge's --ago 1d still protects it at the delete). #>
    param($Created, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $Created) { return $false }
    $c = if ($Created -is [datetime]) { $Created.ToUniversalTime() } else { try { [datetime]::Parse("$Created", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) } catch { return $false } }
    ($NowUtc.ToUniversalTime() - $c).TotalHours -lt 24
}

function Get-SitImagePruneCommand {
    <# The acr purge command for one plan (pure; run as an ACR task). Tags to delete by EXACT name; --untagged only when no
       kept manifest is untagged (else acr purge --untagged would delete a kept referrer, child or digest-referenced image).
       $null = nothing to run. Tags are plain ([A-Za-z0-9._-]); anything else is refused, never put into a regex.
       --ago 1d (1.2.33 release review round 1, m5 / IMAGE-PRUNE): acr purge itself never deletes a tag or manifest changed in
       the last 24 h, so a fresh image another builder pushed and has not put into a job yet is never deleted.
       -IncludeLocked (IMAGE-PRUNE amended 2026-12-08 point 3): the plan has a LOCKED tag / manifest it may delete
       (Get-SitLockedDeletes) - acr purge --include-locked unlocks it, then deletes it. Only then: a plan without one runs
       exactly as before. The filter still names only the tags the rule deletes, so a kept item is never unlocked. #>
    param([Parameter(Mandatory)]$Plan, [switch]$IncludeLocked)
    if (@($Plan.Missing).Count) { return $null }
    foreach ($t in @($Plan.DeleteTags)) { if ("$t" -notmatch '^[A-Za-z0-9._-]{1,128}$') { throw "tag '$t' is not a plain tag" } }
    if ("$($Plan.Repo)" -notmatch '^[a-z0-9._/-]{1,256}$') { throw "repository '$($Plan.Repo)' is not a plain name" }
    $r = [regex]::Escape("$($Plan.Repo)")
    $f = if (@($Plan.DeleteTags).Count) { "^$r`$:^($(@($Plan.DeleteTags | ForEach-Object { [regex]::Escape("$_") }) -join '|'))$" } else { $null }
    $lk = if ($IncludeLocked) { ' --include-locked' } else { '' }
    if ($Plan.UntaggedSafe) { if (-not $f) { $f = "^$r`$:^$" }; return "acr purge --filter '$f' --ago 1d --untagged$lk" }
    if ($f) { return "acr purge --filter '$f' --ago 1d$lk" }
    $null
}

function Test-SitAcrLocked {
    <# Pure (IMAGE-PRUNE amended 2026-12-08 point 3). Is an ACR tag or manifest LOCKED: its changeableAttributes say
       writeEnabled = false or deleteEnabled = false (acr purge skips such an item unless --include-locked)? -Attributes: the
       changeableAttributes object or hashtable; none / unreadable = not locked. #>
    param($Attributes)
    if ($null -eq $Attributes) { return $false }
    foreach ($n in 'deleteEnabled', 'writeEnabled') {
        $v = if ($Attributes -is [System.Collections.IDictionary]) { $Attributes[$n] } elseif ($Attributes.PSObject.Properties[$n]) { $Attributes.$n } else { $null }
        if ($null -ne $v -and "$v" -eq 'false') { return $true }   # [bool]$false and the JSON text 'false' alike
    }
    $false
}

function Get-SitLockedDeletes {
    <# Pure (IMAGE-PRUNE amended 2026-12-08 point 3). The LOCKED items one repository's plan may delete. -Plan:
       Get-SitImageKeepPlan's plan (Keep, Delete, DeleteTags, UntaggedSafe, Missing). -Tags: ACR's tag list (/acr/v1/<repo>/_tags:
       name, changeableAttributes); -Manifests: ACR's manifest list (/acr/v1/<repo>/_manifests: digest, tags,
       changeableAttributes). Counted: a locked tag in DeleteTags; a locked TAGGED manifest in Delete; and - only when the purge
       runs --untagged (UntaggedSafe) - a locked UNTAGGED manifest outside the keep set. A kept manifest is never counted, nor
       one changed in the last 24 h (acr purge --ago 1d keeps it: lastUpdateTime, else createdTime), and a plan with a
       missing running image deletes nothing, so it counts nothing. -> { Tags; Digests; Count } #>
    param([Parameter(Mandatory)]$Plan, [AllowEmptyCollection()][object[]]$Tags = @(), [AllowEmptyCollection()][object[]]$Manifests = @(),
          [datetime]$NowUtc = [datetime]::UtcNow)
    $get = { param($o, [string]$n) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $none = [pscustomobject]@{ Tags = @(); Digests = @(); Count = 0 }
    if (@(& $get $Plan 'Missing' | Where-Object { $_ }).Count) { return $none }
    $keep = @(& $get $Plan 'Keep' | Where-Object { $_ } | ForEach-Object { "$_" })
    $del = @(& $get $Plan 'Delete' | Where-Object { $_ } | ForEach-Object { "$_" })
    $delTags = @(& $get $Plan 'DeleteTags' | Where-Object { $_ } | ForEach-Object { "$_" })
    $untagged = [bool](& $get $Plan 'UntaggedSafe')
    $fresh = { param($o) $t = & $get $o 'lastUpdateTime'; if (-not $t) { $t = & $get $o 'createdTime' }; Test-SitImageFresh -Created $t -NowUtc $NowUtc }
    $lt = @($Tags | Where-Object { $_ -and "$(& $get $_ 'name')" -in $delTags -and (Test-SitAcrLocked (& $get $_ 'changeableAttributes')) -and -not (& $fresh $_) } | ForEach-Object { "$(& $get $_ 'name')" } | Sort-Object -Unique)
    $ld = @($Manifests | Where-Object {
            $d = "$(& $get $_ 'digest')"; $tagged = [bool]@(& $get $_ 'tags' | Where-Object { $_ }).Count
            $_ -and $d -and $d -notin $keep -and (Test-SitAcrLocked (& $get $_ 'changeableAttributes')) -and -not (& $fresh $_) -and
                (($tagged -and $d -in $del) -or ($untagged -and -not $tagged)) } | ForEach-Object { "$(& $get $_ 'digest')" } | Sort-Object -Unique)
    [pscustomobject]@{ Tags = $lt; Digests = $ld; Count = $lt.Count + $ld.Count }
}

function Format-SitPruneCounts {
    <# Pure (IMAGE-PRUNE amended 2026-12-08 point 4). The per-repository counts of a prune's read-back as ONE text, the same in
       both builders (the deploys and the image patch job): "counts: deleted D, kept K, unlocked U, failed F". #>
    param([int]$Deleted = 0, [int]$Kept = 0, [int]$Unlocked = 0, [int]$Failed = 0)
    "counts: deleted $Deleted, kept $Kept, unlocked $Unlocked, failed $Failed"
}
