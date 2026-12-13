# ScheduleIT.CodeRelease.ps1 -- dot-sourced by ScheduleIT.psm1. RING0-REAL-IMAGES-1 (c) (design agreed with Invardia 2026-12-10;
# lane l48h, 1.2.48): a customer install's IMAGES follow a CODE release, through the install's own caj-sit-imagepatch - as SI /
# PIM / EPS: each install builds its own images from the signed release.
#
# The order (code and images move together; any doubt = the old images AND the old code stay, said):
#   1. the updater's pull verifies the signed code release (signature, sequence, SHA-256, size) as always, and STAGES it: the
#      archive and its two parts go to 'releases' under their sequence names, the job-code POINTERS do NOT move
#      (Invoke-SitProPull -ImagesFollow);
#   2. the schema step of the STAGED release runs before any image moves - expand-only, so the old images keep reading it
#      (Test-SitExpandOnlySql refuses a destructive statement; a failed or refused step stages nothing, the next run tries again);
#   3. the updater wakes caj-sit-imagepatch with the release's signed answer (kind code-release, the same wake path as an
#      image-only release);
#   4. the job verifies the signature itself (pinned key), self-updates first when its own code is older (the existing rule),
#      builds sit-jobs, sit-pkgrun and sit-web FROM SOURCE at the release commit on the release's signed bases (the canonical
#      OS-update layer in its Dockerfiles), swaps, and proves (watcher + updater green on the new images, nothing old on the
#      portal). "Already on this image" is the only no-op;
#   5. green: the job records 'released' on caj-sit-updater's tags; red: every image goes back (the job's rollback) and it
#      records 'rolledback' - the pointers never moved, so code and images are back TOGETHER;
#   6. the updater's next run moves the job-code pointers - only on 'released', with the staged pointers' signature verified
#      again and no newer release applied meanwhile - and records the clean-up's totals for this version (IMAGEPRUNE-FRESH).
# A release the job ROLLED BACK (a red proof) stays not applied - code and images back together - and the NEXT sequence is
# attempted as usual: fail closed per release, never forever. A release the job never answered (4 wakes) is applied the old
# way (pointer-first, said; its images follow the next release) - a customer install is NEVER held (Invardia ruling 2026-12-12,
# the owner's). The image-only release path (ScheduleIT.ImagePatch.ps1) is unchanged and never waits on this (SEC-LANE-1).
# The switch turns ON BY ITSELF (Invardia 2026-12-12): once the updater reads back caj-sit-imagepatch running 1.2.48 or newer
# (Get-SitImagesFollowState: the job's image tag commit, from its ARM read or its self-update record, against the releases this
# install applied - releases/images-follow.json); no env var, no installer run, no new right. Off / the job too old = TODAY's
# pointer-first update unchanged, reported as the setup step images-follow "waiting - image job <version>". The vendor's
# install never takes this path (it keeps the release tool's -DeployInternal; Invardia 2026-12-12).
# Pure parts are tested (tests/ScheduleIT.CodeReleaseImages.Tests.ps1); Invoke-SitCodeReleaseStep takes seams for its calls.

$script:SitCodeStateBlob = 'coderelease-state.json'
$script:SitCodeMaxWakes = 4

function Get-SitCodeTaskId {
    <# Pure. A code release's id on the patched resources' sit-patch-task tag and in the release record: 1.2.48 -> code-1-2-48.
       Only a three-part version (a four-part one is an image update: rel-<v>). Twin: deploy/image-patch/Invoke-SitImagePatch.ps1
       Get-SitCodeTaskId (a test keeps them equal). #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Version)
    if ($Version -notmatch '^\d{1,6}\.\d{1,6}\.\d{1,6}$') { throw "'$Version' is not a code release version (three parts)" }
    'code-' + ($Version -replace '\.', '-')
}
$script:SitFollowStateBlob = 'images-follow.json'
$script:SitFollowMinVersion = '1.2.48'   # the first image patch job that takes a code-release wake
function Test-SitImagesFollow {
    <# Pure. Is the images-follow path on THIS run? A customer install's image patch queue (SIT_IMAGEPATCH_QUEUE) AND the
       updater's own read-back that the job runs 1.2.48 or newer (-On: Get-SitImagesFollowState's On). Anything else = the old
       pointer-first path, unchanged. #>
    param([AllowEmptyString()][AllowNull()][string]$Queue = '', [bool]$On = $false)
    $On -and [bool]"$Queue".Trim()
}
function ConvertTo-SitFollowVersion([AllowEmptyString()][AllowNull()][string]$Version) {
    # x.y.z or x.y.z.w (a '-dirty' suffix dropped) as a [version]; $null for anything else (pure)
    $v = "$Version".Trim() -replace '-dirty$', ''
    if ($v -match '^\d{1,6}(\.\d{1,6}){2,3}$') { [version]$v } else { $null }
}
function Update-SitKnownReleases {
    <# Pure. The releases this install applied, by commit (12 hex, lower case) -> version: the updater adds the release its
       job-code pointer names on every run (and a staged one), so it can tell which code a job image of that commit runs. At
       most 30 kept (the newest added last). -> the map (ordered) #>
    param([System.Collections.IDictionary]$Known, [AllowEmptyString()][string]$Commit = '', [AllowEmptyString()][string]$Version = '')
    $k = [ordered]@{}; if ($Known) { foreach ($x in @($Known.Keys)) { $k["$x"] = "$($Known[$x])" } }
    $c = "$Commit".Trim().ToLowerInvariant()
    if ($c -match '^[0-9a-f]{7,40}$' -and (ConvertTo-SitFollowVersion $Version)) {
        $c = $c.Substring(0, [math]::Min(12, $c.Length))
        if ($k.Contains($c)) { $k.Remove($c) }
        $k[$c] = "$Version".Trim()
        while ($k.Count -gt 30) { $k.RemoveAt(0) }
    }
    $k
}
function Get-SitImagesFollowState {
    <# Pure (Invardia 2026-12-12: the switch turns on by itself). Does caj-sit-imagepatch run 1.2.48 or newer? -JobImage: the
       job's image as read (its ARM GET with the updater's Reader on the resource group; '' when it could not be read);
       -SelfCommit: the commit of its last self-update that read back ok (the sit-patch-self record on caj-sit-updater, the
       fallback); -Known: Update-SitKnownReleases' map. The job's tag commit (an image patch's '-p<time>' kept) is looked up in the
       map, prefix either way. -> @{ On; JobVersion ('' = not known); JobCommit; Line (the setup step's detail) } #>
    param([AllowEmptyString()][string]$JobImage = '', [AllowEmptyString()][string]$SelfCommit = '', [System.Collections.IDictionary]$Known, [string]$MinVersion = $script:SitFollowMinVersion)
    $c = ''
    if ("$JobImage" -match ':([A-Za-z0-9._-]+)$') { $t = $Matches[1]; if ($t -cmatch '^([0-9a-f]{7,40})(?:-p\d{8,14})?$') { $c = $Matches[1] } }
    if (-not $c -and "$SelfCommit".Trim().ToLowerInvariant() -match '^[0-9a-f]{7,40}$') { $c = "$SelfCommit".Trim().ToLowerInvariant() }
    $ver = ''
    if ($c -and $Known) { foreach ($k in @($Known.Keys)) { if ("$k".StartsWith($c) -or $c.StartsWith("$k")) { $ver = "$($Known[$k])" } } }
    $v = ConvertTo-SitFollowVersion $ver; $min = ConvertTo-SitFollowVersion $MinVersion
    $on = [bool]($v -and $min -and $v -ge $min)
    $line = if ($on) { "on - image job ${ver}: a code release's images are built from source and proven before its job code moves" }
        elseif ($ver) { "waiting - image job $ver (code releases update pointer-first until it runs $MinVersion or newer; its self-update brings it there)" }
        elseif ($c) { "waiting - image job $c (a commit this install has not applied: its version is not known; code releases update pointer-first)" }
        else { 'waiting - image job not read (code releases update pointer-first)' }
    @{ On = $on; JobVersion = $ver; JobCommit = $c; Line = $line }
}
function Get-SitImagesFollowStep {
    # the setup step images-follow (pure; heartbeat setupSteps shape) from releases/images-follow.json: ok when on, unknown while
    # waiting (the framework's states have no 'waiting'; the detail says it)
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$At)
    $d = "images-follow: $($State.line)"
    [ordered]@{ key = 'images-follow'; title = 'Images follow each code release'; state = $(if ($State.on -eq $true) { 'ok' } else { 'unknown' }); how = 'updater'; since = '1.2.48'; checkedAt = $At
        detail = $(if ($d.Length -gt 200) { $d.Substring(0, 197) + '...' } else { $d }) }
}
function Test-SitExpandOnlySql {
    <# Pure. The schema step that runs BEFORE the new images (step 2): the staged release's 001-schema.sql may only ADD - the
       old images keep reading the database until the swap is proven. Refused (comments left out): DROP of a table, column,
       view, schema, index, procedure, function, trigger, type, user or role; sp_rename; ALTER COLUMN; TRUNCATE TABLE.
       A DROP CONSTRAINT (a CHECK widened by drop + add, 001 does it) is allowed. -> the refused statements ('' none). #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    $t = [regex]::Replace("$Text", '/\*.*?\*/', ' ', 'Singleline')
    $t = [regex]::Replace($t, '--[^\r\n]*', ' ')
    $hits = [System.Collections.Generic.List[string]]::new()
    foreach ($rx in '(?i)\bDROP\s+(TABLE|COLUMN|VIEW|SCHEMA|INDEX|PROC|PROCEDURE|FUNCTION|TRIGGER|TYPE|USER|ROLE)\b[^;\r\n]{0,80}', '(?i)\bsp_rename\b[^;\r\n]{0,80}',
        '(?i)\bALTER\s+COLUMN\b[^;\r\n]{0,80}', '(?i)\bTRUNCATE\s+TABLE\b[^;\r\n]{0,80}') {
        foreach ($m in [regex]::Matches($t, $rx)) { $hits.Add(($m.Value -replace '\s+', ' ').Trim()) }
    }
    @($hits)
}
function New-SitCodeReleaseState {
    <# Pure. The record of a STAGED code release (releases/coderelease-state.json): its version, sequence, commit, the staged
       pointer texts (written only after the images' proof), the wake count. -Mode follow = the pointers wait for the images;
       catchup = the pointers were already written (an installer run, a forced update, or the old path), only the images follow. #>
    param([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][long]$Sequence, [AllowEmptyString()][string]$Commit = '', [AllowEmptyString()][string]$Ring = '',
          [System.Collections.IDictionary]$Pointers, [AllowEmptyString()][string]$RanBefore = '', [ValidateSet('follow', 'catchup')][string]$Mode = 'follow', [datetime]$NowUtc = [datetime]::UtcNow)
    if ($Mode -eq 'follow' -and (-not $Pointers -or -not "$($Pointers['cloud'])" -or -not "$($Pointers['agent'])")) { throw 'a staged code release needs its two pointer texts' }
    [ordered]@{ kind = 'code'; mode = $Mode; version = $Version; sequence = $Sequence; commit = "$Commit"; ring = "$Ring"; taskId = (Get-SitCodeTaskId $Version)
        outcome = 'pending'; why = ''; wakes = 0; lastWakeUtc = ''; stagedUtc = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); ranBefore = "$RanBefore"
        pointers = $(if ($Pointers) { [ordered]@{ cloud = "$($Pointers['cloud'])"; agent = "$($Pointers['agent'])" } } else { $null }); audited = @() }
}
function Get-SitCodeReleaseHold {
    <# Pure. What the pull does with an offered code release, given the recorded state: new (stage it), pending (staged - its
       images are being built and proven: no download, no second stage), refused (ROLLED BACK by the job's red proof, THIS
       sequence only: neither its code nor its images, said; a NEWER sequence is always 'new' - never held beyond its own release). Another version or
       sequence = new. -> @{ Action; Why } #>
    param($State, [AllowEmptyString()][string]$Version, [long]$Sequence)
    $get = { param($k) if ($null -eq $State) { $null } elseif ($State -is [System.Collections.IDictionary]) { $State[$k] } elseif ($State.PSObject.Properties[$k]) { $State.$k } else { $null } }
    if ($null -eq $State -or "$(& $get 'kind')" -ne 'code' -or "$(& $get 'version')" -ne $Version -or [long]"$(& $get 'sequence')" -ne $Sequence) { return @{ Action = 'new'; Why = '' } }
    switch ("$(& $get 'outcome')") {
        'pending' { return @{ Action = 'pending'; Why = 'its images are being built and proven by caj-sit-imagepatch' } }
        'rolledback' { return @{ Action = 'refused'; Why = "its images were rolled back by caj-sit-imagepatch ($(& $get 'why')) - this release stays not applied; the next release is attempted" } }
        default { return @{ Action = 'new'; Why = '' } }   # applied / superseded: the pointer decides (an applied one is never offered again as new)
    }
}
function Get-SitCodeWakeDecision {
    <# Pure. What this run does for a pending code release (the image-only decision's rules, for code):
         released   the job's record says released -> move the pointers (follow) / done (catchup), audit once
         rolledback the job put every image back -> held for this sequence, audit once, fail this run once
         wake       no record yet / a failed one: wake the job (at most every 14 min, at most 4 times)
         wait       a wake went out less than 14 min ago, or the job says it is running this release (written in the last 65 min)
         gaveup     4 wakes and no outcome -> applied pointer-first (today's path; never held), said once, fails the run once
       -> @{ Action; Audit; Fail; Line } #>
    param([AllowNull()]$State, $Record, [datetime]$NowUtc = [datetime]::UtcNow, [int]$MaxWakes = $script:SitCodeMaxWakes)
    if (-not $State -or "$($State.outcome)" -ne 'pending') { return @{ Action = 'none'; Audit = ''; Fail = $false; Line = '' } }
    $lbl = "the code release $($State.version)"; $aud = @($State.audited)
    $mine = $Record -and "$($Record.TaskId)" -eq "$($State.taskId)"
    $at = { param($s) try { [datetime]::Parse("$s", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal') } catch { $null } }
    if ($mine -and $Record.State -eq 'released') {
        return @{ Action = 'released'; Audit = $(if ('released' -notin $aud) { 'imagepatch.released' } else { '' }); Fail = $false; Line = "$lbl`: its images were built from source and proven by caj-sit-imagepatch ($($Record.Why))" }
    }
    if ($mine -and $Record.State -eq 'rolledback') {
        return @{ Action = 'rolledback'; Audit = $(if ('rolledback' -notin $aud) { 'imagepatch.rolledback' } else { '' }); Fail = 'rolledback' -notin $aud
            Line = "$lbl ROLLED BACK by caj-sit-imagepatch: $($Record.Why) - the images run the previous ones and the job code was not moved; this release stays not applied (code and images back together) and the NEXT release is attempted - support looks at it" }
    }
    $wakes = [int]$State.wakes
    $last = if ("$($State.lastWakeUtc)") { & $at "$($State.lastWakeUtc)" } else { $null }
    $failedNow = $mine -and $Record.State -eq 'failed' -and ("failed@$($Record.At)" -notin $aud)
    $runAt = if ($mine -and $Record.State -eq 'running' -and "$($Record.At)") { & $at "$($Record.At)" } else { $null }
    if ($runAt -and ($NowUtc - $runAt).TotalMinutes -lt 65) { return @{ Action = 'wait'; Audit = ''; Fail = $false; Line = "$lbl`: caj-sit-imagepatch is building and proving its images (since $($runAt.ToString('HH:mm'))Z) - the job code moves after the proof" } }
    if ($last -and ($NowUtc - $last).TotalMinutes -lt 14 -and -not $failedNow) { return @{ Action = 'wait'; Audit = ''; Fail = $false; Line = "$lbl`: caj-sit-imagepatch was woken $([int]($NowUtc - $last).TotalMinutes) min ago" } }
    if ($wakes -ge $MaxWakes) {
        return @{ Action = 'gaveup'; Audit = 'imagepatch.gaveup'; Fail = $true; FailedAudit = $failedNow
            Line = "$lbl`: caj-sit-imagepatch did not build and prove its images after $wakes wakes$(if ($mine -and $Record.State -eq 'failed') { " (last: $($Record.Why))" }) - applied pointer-first (its job code now, its images with the next release); support looks at the image patch job" }
    }
    @{ Action = 'wake'; Audit = $(if ($failedNow) { 'imagepatch.failed' } else { '' }); Fail = $failedNow
        Line = "$lbl`: $(if ($failedNow) { "caj-sit-imagepatch failed ($($Record.Why)) - woken again" } else { 'waking caj-sit-imagepatch to build its images from source' }) (wake $($wakes + 1) of $MaxWakes)" }
}
function Test-SitCodePointerApply {
    <# Pure over its seams. May the STAGED pointers of a released code release be written now? Both staged texts carry the
       release's signed manifest - verified again (-Verify: Test-SitSignedManifest with the pinned key), naming this version
       and sequence; the pointer now in place (-Current: cloud-latest.json as read, or $null) must not carry a verified
       sequence of the same ring at or above it (a newer release, a forced update or an installer run went first: superseded).
       -> @{ Ok; Superseded; Why } #>
    param([Parameter(Mandatory)]$State, $Current, [Parameter(Mandatory)][scriptblock]$Verify)
    $no = { param($w, [switch]$Sup) @{ Ok = $false; Superseded = [bool]$Sup; Why = $w } }
    $pt = $State.pointers
    if (-not $pt) { return (& $no 'no staged pointers') }
    $ring = ''
    foreach ($k in 'agent', 'cloud') {
        $p = try { "$($pt[$k])" | ConvertFrom-Json } catch { $null }
        if (-not $p -or -not $p.PSObject.Properties['signed']) { return (& $no "the staged $k pointer has no signed manifest") }
        $m = try { & $Verify "$($p.signed.manifestB64)" "$($p.signed.signature)" "$($p.signed.keyId)" } catch { $null }
        if (-not $m) { return (& $no "the staged $k pointer's signature does not verify") }
        if ("$($m.version)" -ne "$($State.version)" -or [long]"$($m.sequence)" -ne [long]$State.sequence) { return (& $no "the staged $k pointer names $($m.version) sequence $($m.sequence), not $($State.version) sequence $($State.sequence)") }
        if ("$($p.version)" -ne "$($State.version)" -or [long]"$($p.sequence)" -ne [long]$State.sequence) { return (& $no "the staged $k pointer's own fields do not match its signed manifest") }
        if ($k -eq 'cloud') { $ring = "$(if ($m.PSObject.Properties['ring']) { $m.ring })" }
    }
    if ($Current -and $Current.PSObject.Properties['signed']) {
        $cm = try { & $Verify "$($Current.signed.manifestB64)" "$($Current.signed.signature)" "$($Current.signed.keyId)" } catch { $null }
        if ($cm -and "$(if ($cm.PSObject.Properties['ring']) { $cm.ring })" -eq $ring -and [long]"$($cm.sequence)" -ge [long]$State.sequence) {
            return (& $no "the job code already runs $($cm.version) sequence $($cm.sequence) (applied meanwhile)" -Sup)
        }
    }
    @{ Ok = $true; Superseded = $false; Why = '' }
}
function Test-SitStagedSchemaAhead {
    <# Pure. Is the database on a STAGED release's (newer, expand-only) schema while the running job code is older? Then the
       updater's run-start schema step must not apply the running code's older 001 over it (it would undo the staged step on
       every run while the images are proven, and again after a rollback). True for a staged release (mode follow) that is
       pending or rolled back (a release applied pointer-first after the job gave up runs its own schema). #>
    param($State)
    if ($null -eq $State) { return $false }
    $get = { param($k) if ($State -is [System.Collections.IDictionary]) { $State[$k] } elseif ($State.PSObject.Properties[$k]) { $State.$k } else { $null } }
    "$(& $get 'kind')" -eq 'code' -and "$(& $get 'mode')" -eq 'follow' -and "$(& $get 'outcome')" -in 'pending', 'rolledback'
}
function Read-SitCodeReleaseState {
    # releases/coderelease-state.json as a hashtable, or $null when there is none. A read that FAILS throws (the callers fail
    # closed: no second stage, no pointer, no older schema on a guess)
    param([Parameter(Mandatory)][string]$Account, [hashtable]$Auth = @{ Kind = 'Auto' })
    $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitCodeStateBlob -Auth $Auth
    if ($b -and "$($b.Content)".Trim()) { return ($b.Content | ConvertFrom-Json -AsHashtable) }
    $null
}
function Invoke-SitCodeReleaseStep {
    <# The updater's step for a code release's images, every run after the pull (only when Test-SitImagesFollow is on).
       -Pull: Get-SitLastPull. Seams: -ReadRecord (caj-sit-updater's tags), -SendWake, -ReadState / -WriteState
       (coderelease-state.json), -ReadPointer / -WritePointer (releases/<name>), -Verify (the pinned-key check), -SavePrune (the
       clean-up's totals into imagepatch-state.json, IMAGEPRUNE-FRESH). -> @{ Lines; Failed; State; Applied } #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$ResourceGroupId, $Pull, [hashtable]$Auth = @{ Kind = 'Auto' },
          [scriptblock]$Audit = { param($Action, $Details, $More) }, [string]$Prune = '', [string]$Queue = 'sit-imagepatch',
          [scriptblock]$ReadRecord, [scriptblock]$SendWake, [scriptblock]$ReadState, [scriptblock]$WriteState, [scriptblock]$ReadPointer, [scriptblock]$WritePointer,
          [scriptblock]$Verify, [scriptblock]$SavePrune, [datetime]$NowUtc = [datetime]::UtcNow, [string]$BaseUrl = 'https://invardia.com')
    if (-not $ReadRecord) { $ReadRecord = { (Invoke-SitRest -Uri "https://management.azure.com$ResourceGroupId/providers/Microsoft.App/jobs/caj-sit-updater?api-version=2025-01-01" -Auth $Auth).tags } }
    if (-not $SendWake) { $SendWake = { param($Text) Send-SitQueueMessage -Account $Account -Queue $Queue -Text $Text -TtlSec 1200 -Auth $Auth } }
    if (-not $ReadState) { $ReadState = { Read-SitCodeReleaseState -Account $Account -Auth $Auth } }
    if (-not $WriteState) { $WriteState = { param($S) Set-SitBlob -Account $Account -Container releases -Name $script:SitCodeStateBlob -Content ($S | ConvertTo-Json -Depth 8 -Compress) -Auth $Auth | Out-Null } }
    if (-not $ReadPointer) { $ReadPointer = { param($N) $b = Get-SitBlob -Account $Account -Container releases -Name $N -Auth $Auth; if ($b -and "$($b.Content)".Trim()) { $b.Content | ConvertFrom-Json } } }
    if (-not $WritePointer) { $WritePointer = { param($N, $Text) Set-SitBlob -Account $Account -Container releases -Name $N -Content $Text -Auth $Auth | Out-Null } }
    if (-not $Verify) { $Verify = { param($a, $b, $c) Test-SitSignedManifest -ManifestB64 $a -Signature $b -KeyId $c -Kind @('code', 'community') } }
    if (-not $SavePrune) { $SavePrune = { param($Report, $Version) Save-SitImagePruneState -Account $Account -Auth $Auth -Report $Report -ProductVersion $Version } }
    $lines = [System.Collections.Generic.List[object]]::new(); $failed = $false; $applied = $false
    $st = & $ReadState
    if ($st -and -not ($st -is [System.Collections.IDictionary])) { $st = $st | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable }
    $changed = $false
    # 1. this run's pull: a STAGED release opens a new record; an applied release whose images were never built from it
    #    (catch-up: an installer run, a forced update, the old path) opens one too - once per sequence
    if ($Pull -and "$($Pull.Result)" -eq 'staged' -and $Pull.Staged) {
        $st = New-SitCodeReleaseState -Version "$($Pull.Version)" -Sequence ([long]$Pull.Sequence) -Commit "$($Pull.Commit)" -Ring "$($Pull.Ring)" -Pointers $Pull.Staged -RanBefore "$($Pull.RanBefore)" -NowUtc $NowUtc
        $changed = $true
        $lines.Add(@{ Level = 'OK'; Text = "the code release $($Pull.Version) is staged (signature, SHA-256 and schema step done): caj-sit-imagepatch builds its images from source; the job code moves after their proof" })
    } elseif ($Pull -and "$($Pull.Result)" -eq 'applied' -and "$($Pull.Version)" -match '^\d+\.\d+\.\d+$' -and
        -not ($st -and "$($st.version)" -eq "$($Pull.Version)" -and [long]"$($st.sequence)" -eq [long]$Pull.Sequence)) {
        $st = New-SitCodeReleaseState -Version "$($Pull.Version)" -Sequence ([long]$Pull.Sequence) -Ring "$($Pull.Ring)" -Mode catchup -NowUtc $NowUtc
        $changed = $true
        $lines.Add(@{ Level = 'INFO'; Text = "the code release $($Pull.Version) runs as job code: caj-sit-imagepatch is asked once to bring its images to the release commit (already on it = nothing to do)" })
    }
    # IMAGEPRUNE-FRESH (1.2.48): the job's clean-up after THIS release, recorded ONCE for this version (the heartbeat sends it only
    # while this version runs). The job writes 'released' BEFORE its clean-up, so the totals may come a run after the apply.
    $recordPrune = {
        param($R)
        $pr = if ($R -and $R.Prune -and -not $R.Prune.pending -and "$($R.Prune.for)" -eq "$($st.taskId)") { $R.Prune } else { $null }
        if (-not $pr -or $st.pruneRecorded) { return $false }
        $w = try { & $SavePrune $pr "$($st.version)" } catch { "$((("$($_.Exception.Message)") -split "`n")[0])" }
        if ($w) { $lines.Add(@{ Level = 'WARN'; Text = "the clean-up's totals of the code release $($st.version) not recorded: $w" }); return $false }
        $st.pruneRecorded = $true
        $null = & $Audit 'image.prune' "image prune after the code release $($st.version): $(if ($pr.done) { 'done' } else { 'NOT done' }), $($pr.deleted) deleted" @{ Target = "registry|$($st.version)"; Outcome = $(if ($pr.done) { 'ok' } else { 'error' }); After = $pr }
        $true
    }
    if ($st -and "$($st.outcome)" -eq 'applied' -and -not $st.pruneRecorded) {
        $late = try { ConvertFrom-SitReleaseRecord (& $ReadRecord) } catch { $null }
        if ($late -and "$($late.TaskId)" -eq "$($st.taskId)" -and (& $recordPrune $late)) { $changed = $true }
    }
    # 2. what the job recorded, and what this run does
    $rec = $null
    if ($st -and "$($st.outcome)" -eq 'pending') { try { $rec = ConvertFrom-SitReleaseRecord (& $ReadRecord) } catch { $lines.Add(@{ Level = 'WARN'; Text = "the code release $($st.version): caj-sit-updater's release record could not be read ($(("$($_.Exception.Message)" -split "`n")[0]))" }) } }
    $d = Get-SitCodeWakeDecision -State $st -Record $rec -NowUtc $NowUtc
    if ($d.Line) { $lines.Add(@{ Level = $(switch ($d.Action) { 'released' { 'OK' } { $_ -in 'rolledback', 'gaveup' } { 'ERROR' } 'wake' { if ($d.Fail) { 'ERROR' } else { 'OK' } } default { 'INFO' } }); Text = $d.Line }) }
    if ($d.Fail) { $failed = $true }
    $aud = [System.Collections.Generic.List[string]]::new(); foreach ($x in @($st.audited)) { if ($x) { $aud.Add("$x") } }
    $tgt = "release|$($st.version)"
    switch ($d.Action) {
        'released' {
            if ("$($st.mode)" -eq 'catchup') {
                $st.outcome = 'applied'; $st.why = "$($rec.Why)"; $changed = $true
            } else {
                # 6. the job-code pointers move NOW - only with the staged signature verified again and nothing newer applied
                $cur = try { & $ReadPointer 'cloud-latest.json' } catch { $null }
                $ok = Test-SitCodePointerApply -State $st -Current $cur -Verify $Verify
                if ($ok.Superseded) {
                    $st.outcome = 'superseded'; $st.why = $ok.Why; $changed = $true
                    $lines.Add(@{ Level = 'WARN'; Text = "the code release $($st.version): its images are proven, but $($ok.Why) - its pointers are not written" })
                } elseif (-not $ok.Ok) {
                    # never a pointer on doubt: the images are proven, the code stays - said, failed once, tried again next run
                    $failed = $true
                    $lines.Add(@{ Level = 'ERROR'; Text = "the code release $($st.version): its images are proven, but its job code is NOT moved - $($ok.Why); the next run tries again" })
                    break
                } else {
                    try {
                        & $WritePointer 'latest-canary.json' "$($st.pointers['agent'])"   # the agent first, as the pull always did
                        & $WritePointer 'cloud-latest.json' "$($st.pointers['cloud'])"
                    } catch {
                        $failed = $true
                        $lines.Add(@{ Level = 'ERROR'; Text = "the code release $($st.version): its images are proven, but the job-code pointer could not be written ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" })
                        break
                    }
                    $st.outcome = 'applied'; $st.why = "$($rec.Why)"; $changed = $true; $applied = $true
                    & $Audit 'release.apply' "Invardia: release $(if ($st.ranBefore) { "$($st.ranBefore) -> " })$($st.version) (sequence $($st.sequence)$(if ($st.commit) { ", commit $($st.commit)" })): applied AFTER its images were built from source and proven by caj-sit-imagepatch - cloud job code now, the agent to the canary" @{ Target = $tgt; Before = @{ version = "$($st.ranBefore)" }; After = [ordered]@{ version = $st.version; sequence = $st.sequence; commit = $st.commit; imagesFollow = $true } }
                    $lines.Add(@{ Level = 'OK'; Text = "release $(if ($st.ranBefore) { "$($st.ranBefore) -> " })$($st.version) applied (sequence $($st.sequence)): its images first, built and proven; now the cloud job code from the next run and the agent on the canary pointer" })
                }
            }
            if ($d.Audit) {
                & $Audit $d.Audit "the code release $($st.version): caj-sit-imagepatch built its images from source at the release commit, swapped and proved them ($($rec.Why))" @{ Target = $tgt; Outcome = 'ok'; After = @{ version = $st.version; commit = $st.commit; record = $rec.Why } }
                $aud.Add('released')
            }
            if ("$($st.outcome)" -eq 'applied') { if (& $recordPrune $rec) { $changed = $true } }
        }
        'rolledback' {
            $st.outcome = 'rolledback'; $st.why = "$($rec.Why)"; $changed = $true
            if ($d.Audit) { & $Audit $d.Audit "the code release $($st.version) rolled back (images; its job code was never moved): $($rec.Why)" @{ Target = $tgt; Outcome = 'error'; ErrorText = "$($rec.Why)" }; $aud.Add('rolledback') }
        }
        'gaveup' {
            $st.outcome = 'gaveup'; $st.why = $(if ($rec) { "$($rec.Why)" } else { 'the job took no wake' }); $changed = $true
            if ($d.FailedAudit) { & $Audit 'imagepatch.failed' "the code release $($st.version): caj-sit-imagepatch failed - $($rec.Why)" @{ Target = $tgt; Outcome = 'error'; ErrorText = "$($rec.Why)" } }
            & $Audit $d.Audit $d.Line @{ Target = $tgt; Outcome = 'error'; ErrorText = "$($st.why)" }
            # NEVER HELD (Invardia 2026-12-12, the owner's): the job never answered - the release is applied the old way, pointer-first
            # (today's path: its job code now, its images with the next release), with the staged signature verified again and
            # nothing newer applied. A catch-up release is applied already. A pointer that does not verify is not written: the
            # next pull stages the release afresh.
            if ("$($st.mode)" -ne 'catchup') {
                $cur = try { & $ReadPointer 'cloud-latest.json' } catch { $null }
                $ok = Test-SitCodePointerApply -State $st -Current $cur -Verify $Verify
                if ($ok.Superseded) { $st.outcome = 'superseded'; $st.why = $ok.Why }
                elseif (-not $ok.Ok) { $lines.Add(@{ Level = 'ERROR'; Text = "the code release $($st.version): not applied pointer-first either - $($ok.Why); the next pull stages it afresh" }) }
                else {
                    try {
                        & $WritePointer 'latest-canary.json' "$($st.pointers['agent'])"
                        & $WritePointer 'cloud-latest.json' "$($st.pointers['cloud'])"
                        $st.outcome = 'applied'; $st.why = "pointer-first after the image patch job gave up ($($st.why))"; $applied = $true
                        & $Audit 'release.apply' "Invardia: release $(if ($st.ranBefore) { "$($st.ranBefore) -> " })$($st.version) (sequence $($st.sequence)$(if ($st.commit) { ", commit $($st.commit)" })): applied POINTER-FIRST - caj-sit-imagepatch did not build its images after $($st.wakes) wakes; its images follow the next release" @{ Target = $tgt; Before = @{ version = "$($st.ranBefore)" }; After = [ordered]@{ version = $st.version; sequence = $st.sequence; commit = $st.commit; imagesFollow = $false } }
                        $lines.Add(@{ Level = 'WARN'; Text = "release $(if ($st.ranBefore) { "$($st.ranBefore) -> " })$($st.version) applied pointer-first (sequence $($st.sequence)): the image patch job did not build its images - they follow the next release (never held)" })
                    } catch { $lines.Add(@{ Level = 'ERROR'; Text = "the code release $($st.version): the pointer could not be written ($(("$($_.Exception.Message)" -split "`n")[0])) - the next pull stages it afresh" }) }
                }
            }
        }
        'wake' {
            if ($d.Audit) { & $Audit $d.Audit "the code release $($st.version): caj-sit-imagepatch failed - $($rec.Why)" @{ Target = $tgt; Outcome = 'error'; ErrorText = "$($rec.Why)" }; $aud.Add("failed@$($rec.At)"); $changed = $true }
            # the wake carries THIS release's signed answer with a fresh link: Invardia answers every pull with the ring's release
            if (-not $Pull -or -not $Pull.Answer -or "$($Pull.Version)" -ne "$($st.version)") {
                $lines.Add(@{ Level = 'WARN'; Text = "the code release $($st.version): this run's pull did not bring its signed answer ($(if ($Pull) { 'the ring answered another release' } else { 'no answer' })) - woken next run" })
            } else {
                try {
                    & $SendWake (New-SitPatchWakeMessage -Answer $Pull.Answer -Version "$($st.version)" -Prune $Prune -Kind 'code-release' -BaseUrl $BaseUrl -NowUtc $NowUtc)
                    $st.wakes = [int]$st.wakes + 1; $st.lastWakeUtc = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); $changed = $true
                    & $Audit 'imagepatch.request' "caj-sit-imagepatch woken for the code release $($st.version) signed by Invardia: build its images from source, swap, prove (wake $($st.wakes))" @{ Target = $tgt; Outcome = 'ok'; After = @{ version = $st.version; commit = $st.commit; wake = $st.wakes; mode = $st.mode } }
                } catch {
                    $m = ("$($_.Exception.Message)" -split "`n")[0]; $failed = $true
                    if ($m -match 'HTTP 403|AuthorizationPermissionMismatch|AuthorizationFailure') { $lines.Add(@{ Level = 'ERROR'; Text = "the code release $($st.version): this install's updater may not send to sit-imagepatch (its right is missing) - run the installer again" }) }
                    else { $lines.Add(@{ Level = 'ERROR'; Text = "the code release $($st.version): the wake could not be sent ($m) - the next run tries again" }) }
                }
            }
        }
    }
    if ($st) { $st.audited = @($aud) }
    if ($changed -and $st) { try { & $WriteState $st } catch { $lines.Add(@{ Level = 'WARN'; Text = "coderelease-state.json not written: $(("$($_.Exception.Message)" -split "`n")[0])" }) } }
    @{ Lines = @($lines); Failed = $failed; State = $st; Applied = $applied }
}
function Get-SitInternalPruneUpdate {
    <# Pure (IMAGEPRUNE-FRESH's leftover, 1.2.48 lane l48h). The VENDOR's install: caj-sit-imagepatch's own clean-up writes its
       totals on caj-sit-updater's tags (sit-patch-prune / -counts and sit-patch-prune-at = when), because it holds no storage
       right; the updater records them in imagepatch-state.json for the version it runs. -> the new state, or $null when there is
       nothing newer (no time, a time not after the recorded one, no totals, no running version). #>
    param($Tags, $State, [AllowEmptyString()][string]$RunningVersion = '')
    $get = { param($o, $k) if ($null -eq $o) { '' } elseif ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { "$($o[$k])" } else { '' } } elseif ($o.PSObject.Properties[$k]) { "$($o.$k)" } else { '' } }
    if (-not "$RunningVersion".Trim()) { return $null }
    $at = ConvertTo-SitRecordTime (& $get $Tags 'sit-patch-prune-at')
    if (-not $at) { return $null }
    $had = ConvertTo-SitRecordTime (& $get $State 'imagePruneAtUtc')
    if ($had -and $at -le $had) { return $null }
    $rep = ConvertFrom-SitPruneTag (& $get $Tags 'sit-patch-prune') -Counts (& $get $Tags 'sit-patch-prune-counts')
    if (-not $rep -or $rep.pending) { return $null }
    Set-SitImagePruneRecord -State $State -Report $rep -ProductVersion "$RunningVersion".Trim() -AtUtc $at
}
