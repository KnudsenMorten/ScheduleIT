# ScheduleIT.Release.ps1 -- dot-sourced by ScheduleIT.psm1. Releases from Invardia's Pro channel (SIT-PRO-CHANNEL;
# owner 2026-11-27 "Like the Pro products"; Invardia DESIGN ch 10 "Pull authentication = the licence + the install key").
#
# Invoke-SitProPull (caj-sit-updater, every 15 min):
#   0. the ring: Resolve-SitUpdateRing (RING-AUTHORITY-1) - POST /head without a ring, Invardia's recorded ring (below)
#   1. the install key + the signed licence from the install's OWN vault (kv-sit-<t>: invardia-install-key, invardia-licence)
#   2. POST /api/updates/scheduleit/manifest { kind: code, licence, ring } + X-Invardia-Install-Key   (204 = nothing for this ring)
#   3. the manifest verified with the PINNED update key (Test-SitSignedManifest); its sequence above the applied one (the
#      applied one is read from the CURRENT pointers' own signed manifests, so a pointer edited by hand can neither raise
#      it nor hold an older release in place: the next pull writes the ring's release again); a manual step or a
#      minFromVersion above the installed version HOLDS the release
#   4. the archive downloaded by its 15-minute link and checked (Assert-SitArchive); it must hold cloud-<v>.zip and
#      agent-<v>.zip (Publish-SitRelease.ps1 builds it)
#   5. into 'releases': the archive, the two inner zips (cloud-<v>-s<seq>.zip, agent-<v>-s<seq>.zip: a new name per
#      sequence, so a run that is reading the previous one never finds other bytes under its name), then the pointers
#      cloud-latest.json and latest-canary.json WITH the signed manifest. The cloud runner and the agent verify that
#      signature again and take their zip from inside the archive (Get-SitSignedPart); `file` + `sha256` stay in the pointer
#      for the portal's installer download and for runners / agents older than 1.2.3.

function Get-SitInstallPackage {
    <# A NEW Pro install's first signed release (SIT-CUSTOMER-INSTALL-1; the SI / PIM Pro installers' call): GET
       <BaseUrl>/api/install/scheduleit/package?tenantId=<tid>&ring=<n> as the installing identity (an ARM-audience bearer:
       through -Auth, so a Support-app call is recorded). The answer is flat, or nested under 'package':
       { manifestB64, signature, keyId, downloadUrl, version, sha256, size, sequence, ring }. 204 = nothing released ($null).
       Invardia's refusals are said in plain words. The signature is checked by the caller (Test-SitSignedManifest). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$TenantId, [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring,
          [Parameter(Mandatory)][hashtable]$Auth, [string]$BaseUrl = 'https://invardia.com')
    $u = "$BaseUrl/api/install/scheduleit/package?tenantId=$($TenantId.ToLowerInvariant())&ring=$Ring"
    $r = try { Invoke-SitRest -Uri $u -Resource Arm -Auth $Auth -Headers @{ Accept = 'application/json' } -MaxRetries 3 }
         catch { throw (ConvertTo-SitInstallPackageError "$($_.Exception.Message)" $Ring) }
    if ($null -eq $r -or "$r" -eq '') { return $null }
    if ($r.PSObject.Properties['package'] -and $r.package) { $r = $r.package }
    foreach ($k in 'manifestB64', 'signature', 'keyId', 'downloadUrl') { if (-not "$($r.$k)") { throw "Invardia's install package answer has no $k" } }
    $r
}
function ConvertTo-SitInstallPackageError {
    # Invardia's install-package refusals in plain words (pure); anything else keeps its HTTP status
    param([Parameter(Mandatory)][string]$Message, [int]$Ring)
    if ($Message -match 'HTTP 401|notSignedIn') { return 'Invardia did not accept the sign-in for the install package (notSignedIn) - sign in again' }
    if ($Message -match 'HTTP 403|wrongTenant') { return 'Invardia refused the install package for this tenant (wrongTenant): the signed-in identity is not of the tenant the install names' }
    if ($Message -match 'noEnvironment') { return 'Invardia has no ScheduleIT environment for this tenant yet (noEnvironment) - Invardia creates it, then run the install again' }
    if ($Message -match 'nothingReleased|HTTP 404') { return "nothing is released to ring $Ring for ScheduleIT Pro yet (nothingReleased)" }
    if ($Message -match 'HTTP (503|429)') { return 'Invardia is busy or not set up for the install package yet (HTTP 503 / 429) - run the install again later' }
    "the install package could not be read: $(($Message -split "`n")[0])"
}

function Invoke-SitProPull {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName,
          # the ring this pull names (0-3): for the Pro channel the ring Resolve-SitUpdateRing gave - Invardia's record
          # (framework RING-AUTHORITY-1), the install's own ring only as its fallback; for the Community channel the own ring
          [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring, [hashtable]$Auth = @{ Kind = 'Auto' },
          [scriptblock]$Audit = { param($Action, $Details, $More) }, [string]$BaseUrl = 'https://invardia.com', [hashtable]$Keys,
          [string]$WorkDir = (Join-Path ([IO.Path]::GetTempPath()) 'sit-pro-pull'),
          # EDITIONS-1 / UPDATE-1.1: the SOURCE follows the edition (Get-SitUpdateSource). 'community' = Invardia's signed
          # Community channel, read anonymously from -CommunityUrl (channel.json on the public repo's update-channel branch,
          # or a route answering one ring); rings 2 and 3 only. Everything after the manifest is the same as the Pro channel.
          [ValidateSet('invardia', 'community', 'package')][string]$Source = 'invardia', [string]$CommunityUrl = '',
          # 'package' (SIT-CUSTOMER-INSTALL-1, Invardia 2026-12-04: "one way for all", as SI / PIM Pro): a NEW Pro install's
          # first release, before it has a key or a licence - GET /api/install/scheduleit/package?tenantId=&ring= signed in
          # as the installing identity (ARM audience, -Auth), the same signed 'code' manifest as the Pro channel
          [ValidatePattern('^$|^[0-9a-fA-F-]{36}$')][string]$TenantId = '')
    $script:SitLastPull = $null   # what this pull saw (Get-SitLastPull): the image-only step reads it (1.2.23)
    $kp = @{}; if ($Keys) { $kp.Keys = $Keys }
    $kp.Kind = if ($Source -eq 'community') { 'community' } else { 'code' }
    $chan = if ($Source -eq 'community') { 'Community channel' } else { 'Pro channel' }
    if ($Source -eq 'package') {
        if (-not $TenantId) { throw 'a Pro install package is asked for with the tenant id (-TenantId)' }
        $pk = Get-SitInstallPackage -TenantId $TenantId -Ring $Ring -Auth $Auth -BaseUrl $BaseUrl
        if (-not $pk) { Write-SitLog "Pro install package: nothing released to ring $Ring"; return 'none' }
        $ans = $pk
    } elseif ($Source -eq 'community') {
        if ($Ring -notin 2, 3) { throw "a Community install takes ring 2 or 3, not ring $Ring" }
        if ($CommunityUrl -notmatch '^https://') { Write-SitLog 'Community channel: no channel address set (SIT_COMMUNITY_CHANNEL) - this install takes no updates' WARN; return 'no-channel' }
        # anonymous: no install key, no licence, no code (UPDATE-1.1)
        $u = if ($CommunityUrl -match '\.json$') { $CommunityUrl } else { "$($CommunityUrl.TrimEnd('/'))/$Ring" }
        $r = Invoke-WebRequest -Uri $u -SkipHttpErrorCheck -TimeoutSec 60
        $code = [int]$r.StatusCode
        if ($code -in 204, 404) { Write-SitLog "Community channel: nothing released to ring $Ring"; return 'none' }
        $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
        if ($code -ne 200) { throw "Community channel HTTP $code $($text.Substring(0, [math]::Min(300, $text.Length)))" }
        $ans = Select-SitCommunityOffer -Channel ($text | ConvertFrom-Json) -Ring $Ring
        if (-not $ans) { Write-SitLog "Community channel: nothing released to ring $Ring"; return 'none' }
    } else {
    # no key or licence = NO UPDATES for this install: a failure the run shows, never a quiet WARN (review 2026-11-29)
    $key = "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim()
    if (-not $key -or $key -eq 'not-issued') { throw "no install key in $VaultName/invardia-install-key - this install gets no updates (Invardia issues it)" }
    # the licence: the vault secret, or - a Pro customer install whose licence came through its own knock - the stored file
    $lic = Read-SitLicenceText -VaultName $VaultName -Account $Account -Auth $Auth -Channel "$env:SIT_CHANNEL"
    if (-not $lic.Trim() -or $lic.Trim() -eq 'not-issued') { throw "no licence in $VaultName/invardia-licence - this install gets no updates (Invardia issues it)" }

    # the key and the licence never reach a log
    $r = Invoke-WebRequest -Method Post -Uri "$BaseUrl/api/updates/scheduleit/manifest" -Headers @{ 'X-Invardia-Install-Key' = $key } `
        -ContentType 'application/json' -Body (@{ kind = 'code'; licence = $lic; ring = $Ring } | ConvertTo-Json -Compress) -SkipHttpErrorCheck -TimeoutSec 60
    $code = [int]$r.StatusCode
    if ($code -eq 204) { Write-SitLog 'Pro channel: nothing newer for this ring'; return 'none' }
    $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    if ($code -ne 200) { throw "manifest pull HTTP $code $($text.Substring(0, [math]::Min(300, $text.Length)))" }
    $ans = $text | ConvertFrom-Json
    }
    $m = Test-SitSignedManifest -ManifestB64 "$($ans.manifestB64)" -Signature "$($ans.signature)" -KeyId "$($ans.keyId)" @kp
    $ver = "$($m.version)"; $seq = [long]$m.sequence
    $script:SitLastPull = [pscustomobject]@{ Result = ''; Version = $ver; Sequence = $seq; Answer = $ans; Marker = $null; RanBefore = '' }
    # an answer's own (unsigned) fields must say what the signed manifest says (as SI): never a mixed answer
    foreach ($k in 'version', 'sha256', 'size', 'sequence') {
        $top = $ans.PSObject.Properties[$k]; $sig = $m.PSObject.Properties[$k]
        if ($top -and $null -ne $top.Value -and "$($top.Value)" -and $sig -and "$($top.Value)" -ne "$($sig.Value)") { throw "the answer's $k '$($top.Value)' is not the signed '$($sig.Value)' - refused" }
    }

    # what is applied = the sequence a pointer's OWN valid signature carries. An unsigned pointer, a bad signature or an
    # older signed one counts as less than the ring's release, so the release is written again: whoever can write
    # 'releases' can neither freeze the channel nor hold an older release in place - the next pull repairs it
    # (review 2026-11-29). Invardia answers every pull with the ring's current release, so the repair comes every 15 min.
    # sequences count PER RING (Invardia DESIGN ch 10): a pointer's sequence counts only when its signed ring is the ring
    # of the manifest just pulled - after a ring change, or a genuine manifest of another ring, it counts as 0 and the
    # ring's release is written again (review 2026-11-29: never a silent freeze)
    $mRing = "$($m.PSObject.Properties['ring'] ? $m.ring : '')"
    if ($mRing -ne "$Ring") { throw "the signed manifest is a ring '$mRing' release, this install pulls ring $Ring" }
    # EDITIONS-1 review (security, 1.2.17): a pointer is verified as a release of EITHER channel ('code' or 'community', the
    # same pinned key). Its sequence counts only for the SAME channel (sequences of two channels are not comparable); its
    # signed version is kept as signedVer for the cross-channel rule below.
    $kpAny = @{ Kind = @('code', 'community') }; if ($kp.ContainsKey('Keys')) { $kpAny['Keys'] = $kp['Keys'] }
    $seqOf = {
        param([string]$name)
        $b = Get-SitBlob -Account $Account -Container releases -Name $name -Auth $Auth
        if (-not $b) { return @{ seq = 0L; ver = ''; signedVer = ''; kind = '' } }
        $p = $b.Content | ConvertFrom-Json
        if (-not $p.PSObject.Properties['signed']) { return @{ seq = 0L; ver = "$($p.version)"; signedVer = ''; kind = '' } }
        try {
            $pm = Test-SitSignedManifest -ManifestB64 "$($p.signed.manifestB64)" -Signature "$($p.signed.signature)" -KeyId "$($p.signed.keyId)" @kpAny
            $pr = "$($pm.PSObject.Properties['ring'] ? $pm.ring : '')"; $pk = "$($pm.kind)"
            $r = @{ seq = 0L; ver = "$($p.version)"; signedVer = "$($pm.version)"; kind = $pk }
            if ($pk -ne $kp['Kind']) { Write-SitLog "$chan`: $name is a '$pk' release of the other channel - its sequence does not count here" WARN; return $r }
            if ($pr -ne $mRing) { Write-SitLog "Pro channel: $name is a ring '$pr' release, this install pulls ring $Ring - written again" WARN; return $r }
            $r.seq = [long]$pm.sequence; $r
        } catch { Write-SitLog "Pro channel: $name does not verify ($($_.Exception.Message)) - written again" WARN; @{ seq = 0L; ver = "$($p.version)"; signedVer = ''; kind = '' } }
    }
    $cloudNow = & $seqOf 'cloud-latest.json'; $canaryNow = & $seqOf 'latest-canary.json'
    $curSeq = $cloudNow.seq; $curVer = $cloudNow.ver
    # the same ring with a HIGHER sequence applied than Invardia offers: something is wrong - a failure, never quiet
    if ($seq -lt $curSeq) { throw "REFUSED $ver ring $Ring sequence $seq - lower than the applied $curSeq of the same ring" }
    # a release of the OTHER channel is applied: its sequence says nothing here, so its signed VERSION decides - an offered
    # version lower than it is refused (a rollback across channels). Within one channel a signed rollback stays possible:
    # a NEW, higher sequence naming an older version (framework UPDATE-1.2).
    $cmpVer = { param($x) $y = "$x" -replace '-dirty$', ''; if ($y -match '^\d+(\.\d+){2,3}$') { [version]$y } else { $null } }
    foreach ($now in @($cloudNow, $canaryNow)) {
        if ($now.kind -and $now.kind -ne $kp['Kind'] -and (& $cmpVer $now.signedVer) -and (& $cmpVer $ver) -and (& $cmpVer $ver) -lt (& $cmpVer $now.signedVer)) {
            throw "REFUSED $ver from the $chan - lower than the applied signed $($now.signedVer) of the other channel"
        }
    }
    if ($seq -eq $curSeq -and $canaryNow.seq -ge $seq) { Write-SitLog "Pro channel: $ver (sequence $seq) is applied"; $script:SitLastPull.Result = 'applied'; return 'applied' }
    $ms = $m.PSObject.Properties['manualStep']
    if ($ms -and "$($ms.Value)".Trim()) {
        Write-SitLog "Pro channel: $ver HELD - it needs a manual step first: $("$($ms.Value)".Trim())" WARN
        & $Audit 'release.hold' "$ver sequence $seq needs a manual step: $("$($ms.Value)".Trim())" @{ Target = "release|$ver"; Outcome = 'held' }
        $script:SitLastPull.Result = 'held'; return 'held'
    }
    # minFromVersion (signed): an install older than it cannot take this release directly - held, said
    $mf = $m.PSObject.Properties['minFromVersion']; $cv = $curVer -replace '-dirty$', ''
    if ($mf -and "$($mf.Value)" -match '^\d+(\.\d+){2,3}$' -and $cv -match '^\d+(\.\d+){2,3}$' -and [version]$cv -lt [version]"$($mf.Value)") {
        Write-SitLog "Pro channel: $ver HELD - it needs at least $($mf.Value) installed first (this install runs $curVer)" WARN
        & $Audit 'release.hold' "$ver sequence $seq needs at least $($mf.Value) first; installed $curVer" @{ Target = "release|$ver"; Outcome = 'held' }
        $script:SitLastPull.Result = 'held'; return 'held'
    }

    Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force $WorkDir | Out-Null
    try {
        $archive = "scheduleit-$ver.zip"; $a = Join-Path $WorkDir $archive
        $url = "$($ans.downloadUrl)"; if ($url.StartsWith('/') -and $Source -in 'invardia', 'package') { $url = "$BaseUrl$url" }
        if ($url -notmatch '^https://') { throw "the download link is not https" }
        $d = Invoke-WebRequest -Uri $url -OutFile $a -SkipHttpErrorCheck -PassThru -TimeoutSec 300
        if ([int]$d.StatusCode -ne 200) { throw "archive download HTTP $([int]$d.StatusCode)" }
        Assert-SitArchive -Path $a -Manifest $m
        $x = Join-Path $WorkDir 'x'; Expand-Archive -LiteralPath $a -DestinationPath $x -Force
        $parts = @{}
        foreach ($p in 'cloud', 'agent') {
            $f = Join-Path $x "$p-$ver.zip"
            if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "$archive has no $p-$ver.zip" }
            $parts[$p] = @{ path = $f; name = "$p-$ver-s$seq.zip"; sha256 = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash }
        }
        # an IMAGE-ONLY release (1.2.23): image-only.json inside the verified archive (the release tool writes it)
        $io = Join-Path $x 'image-only.json'; if (Test-Path -LiteralPath $io -PathType Leaf) { $script:SitLastPull.Marker = Get-SitImageOnlyMarker -Text (Get-Content -LiteralPath $io -Raw) -Version $ver }
        $commit = if (Test-Path (Join-Path $x 'COMMIT')) { "$(Get-Content (Join-Path $x 'COMMIT') -TotalCount 1)".Trim() } else { '' }
        if ($commit -notmatch '^[0-9a-f]{7,40}$') { $commit = '' }

        Send-SitBlobFile -Account $Account -Container releases -Name $archive -InFile $a -ContentType 'application/zip' -Auth $Auth
        foreach ($p in 'cloud', 'agent') { Send-SitBlobFile -Account $Account -Container releases -Name $parts[$p].name -InFile $parts[$p].path -ContentType 'application/zip' -Auth $Auth }
        $signed = [ordered]@{ manifestB64 = "$($ans.manifestB64)"; signature = "$($ans.signature)"; keyId = "$($ans.keyId)" }
        $now = [datetime]::UtcNow.ToString('o')
        $ptr = { param($p) [ordered]@{ version = $ver; commit = $commit; file = $parts[$p].name; sha256 = $parts[$p].sha256; sequence = $seq; archive = $archive; signed = $signed; publishedUtc = $now; source = $(if ($Source -eq 'community') { 'github' } else { 'invardia' }) } | ConvertTo-Json -Depth 4 -Compress }
        # the agent first: a run that starts between the two writes then finds a consistent cloud release either way
        Set-SitBlob -Account $Account -Container releases -Name 'latest-canary.json' -Content (& $ptr 'agent') -Auth $Auth | Out-Null
        Set-SitBlob -Account $Account -Container releases -Name 'cloud-latest.json' -Content (& $ptr 'cloud') -Auth $Auth | Out-Null
    } finally { Remove-Item $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
    $what = if ($curVer) { "$curVer -> $ver" } else { $ver }
    & $Audit 'release.apply' "Invardia $chan`: $what (sequence $seq, ring $($m.ring)$(if ($commit) { ", commit $commit" })): cloud job code now, the agent to the canary" @{ Target = "release|$ver"; Before = @{ version = "$curVer" }; After = @{ version = $ver; sequence = $seq; commit = $commit; channel = $chan } }
    Write-SitLog "Pro channel: release $what applied (sequence $seq, signature + SHA-256 checked) - cloud job code from the next run; the agent on the canary pointer" OK
    $script:SitLastPull.Result = 'applied-new'; $script:SitLastPull.RanBefore = "$curVer"
    'applied-new'
}
function Get-SitLastPull { $script:SitLastPull }   # what the last Invoke-SitProPull of this process saw (the image-only step, 1.2.23)

# ---- the ring this install updates from (framework RING-AUTHORITY-1, owner 2026-11-30 "Invardia's record (Recommended)") --
# Invardia's RECORD of the install is the ring authority for a Pro install; the install's own ring (SIT_RING) is the
# fallback only. Invardia's contract (apps/front/src/updates.ts, the head call):
#   POST /api/updates/scheduleit/head { kind: 'code', licence } (NO ring) + X-Invardia-Install-Key [+ X-Invardia-Install-Id]
#     200 { version, sequence, ring, ringSource: 'record'[, wave][, expedite] }    -> the recorded ring
#     409 { error: 'noRingOnRecord' }                                               -> the own ring
#     422 { fields: [.., 'ring'] } (an OLD Invardia that needs the ring)            -> the call again WITH the own ring; own
#     network error / timeout / 5xx                                                 -> the own ring
#     401 / 403 (key, licence, installKeyBound)                                     -> a refusal: NEVER the own ring, no pull
# Anything else is a failure of the run (never a guessed ring). The effective ring + where it came from go to
# releases/ring-state.json; the watcher reports them in the heartbeat (Ring, Update.ringSource) and the portal header shows it.
$script:SitRingStateBlob = 'ring-state.json'
function Resolve-SitUpdateRing {
    <# Returns [pscustomobject]@{ Ring; RingSource ('record' | 'own'); Why; Head (the /head answer, or $null) }. Throws on a
       refusal and when the own ring is needed but not set. Neither the key nor the licence reaches a returned or thrown
       text. -Http is a test seam (Method, Uri, Headers, Body -> StatusCode, Content); StatusCode 0 = not reached. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][AllowEmptyString()][string]$LicenceText,
          [AllowEmptyString()][AllowNull()][string]$OwnRing = '', [AllowEmptyString()][AllowNull()][string]$InstallId = '',
          [string]$BaseUrl = 'https://invardia.com', [scriptblock]$Http)
    if (-not $Http) {
        $Http = {
            param($Method, $Uri, $Headers, $Body)
            try { $r = Invoke-WebRequest -Method $Method -Uri $Uri -Headers $Headers -Body $Body -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction Stop }
            catch { return [pscustomobject]@{ StatusCode = 0; Content = '' } }   # not reached: DNS, TLS, timeout
            [pscustomobject]@{ StatusCode = [int]$r.StatusCode; Content = $(if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }) }
        }
    }
    $h = @{ 'X-Invardia-Install-Key' = $Key.Trim() }
    if ("$InstallId" -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { $h['X-Invardia-Install-Id'] = "$InstallId".ToLowerInvariant() }
    $uri = "$BaseUrl/api/updates/scheduleit/head"
    $parse = { param($r) try { if ("$($r.Content)".Trim()) { "$($r.Content)" | ConvertFrom-Json } } catch { $null } }
    $field = { param($j, $n) if ($j -and $j.PSObject.Properties[$n]) { $j.$n } }
    $own = {
        param([string]$why, $head)
        if ("$OwnRing" -notmatch '^[0-3]$') { throw "$why, and this install has no own ring set (SIT_RING 0-3) - no update this run; run deploy/Deploy-SitCloudJobs.ps1" }
        [pscustomobject]@{ Ring = [int]$OwnRing; RingSource = 'own'; Why = $why; Head = $head }
    }
    $refused = { param($code, $j) "Invardia refused the ring call (HTTP $code $(& $field $j 'error')$(if (& $field $j 'reason') { " $(& $field $j 'reason')" })) - a refusal never falls back to the own ring; no update this run" }

    # (a) WITHOUT a ring: Invardia's record decides
    $r = & $Http 'POST' $uri $h (@{ kind = 'code'; licence = $LicenceText } | ConvertTo-Json -Compress)
    $code = [int]$r.StatusCode; $j = & $parse $r
    if ($code -eq 200) {
        $ring = "$(& $field $j 'ring')"; $src = "$(& $field $j 'ringSource')"
        if ($src -eq 'record' -and $ring -match '^[0-3]$') { return [pscustomobject]@{ Ring = [int]$ring; RingSource = 'record'; Why = "Invardia's record names ring $ring"; Head = $j } }
        throw "Invardia's ring answer names no recorded ring (ring '$ring', ringSource '$src') - no update this run"
    }
    if ($code -eq 0 -or $code -ge 500) { return (& $own "Invardia could not be reached for the ring ($(if ($code) { "HTTP $code" } else { 'no answer' }))" $null) }
    if ($code -eq 409 -and "$(& $field $j 'error')" -eq 'noRingOnRecord') { return (& $own 'Invardia has no ring on record for this install (noRingOnRecord)' $null) }
    if ($code -in 401, 403) { throw (Hide-SitInstallKey (& $refused $code $j)) }
    if ($code -eq 422 -and @(& $field $j 'fields') -contains 'ring') {
        # an OLD Invardia: the old contract, WITH the own ring, and the own ring for this run
        $why = 'an older Invardia needs the ring in the call (422 ring) - the own ring'
        if ("$OwnRing" -notmatch '^[0-3]$') { return (& $own $why $null) }
        $r2 = & $Http 'POST' $uri $h (@{ kind = 'code'; licence = $LicenceText; ring = [int]$OwnRing } | ConvertTo-Json -Compress)
        $c2 = [int]$r2.StatusCode; $j2 = & $parse $r2
        if ($c2 -in 401, 403) { throw (Hide-SitInstallKey (& $refused $c2 $j2)) }
        return (& $own $why $(if ($c2 -eq 200) { $j2 }))
    }
    $t = "$($r.Content)"; throw (Hide-SitInstallKey "Invardia's ring call answered HTTP $code $($t.Substring(0, [math]::Min(200, $t.Length))) - no update this run")
}
function Save-SitRingState {
    # the updater's effective ring and where it came from, for the watcher's heartbeat and the portal header (non-secret)
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][ValidateRange(0, 3)][int]$Ring,
          [Parameter(Mandatory)][ValidateSet('record', 'own')][string]$RingSource, [string]$Why = '', [hashtable]$Auth = @{ Kind = 'Auto' })
    $c = [ordered]@{ ring = $Ring; ringSource = $RingSource; why = $Why; atUtc = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } | ConvertTo-Json -Compress
    Set-SitBlob -Account $Account -Container releases -Name $script:SitRingStateBlob -Content $c -ContentType 'application/json' -Auth $Auth | Out-Null
}
function Read-SitRingState {
    <# The heartbeat's ring: releases/ring-state.json when it holds a ring 0-3 and a source record | own; else the install's
       own ring (-OwnRing, SIT_RING) with source 'own' (an updater that has not resolved a ring yet uses its own). A ring
       that cannot be read at all is 0, as before. Never throws. #>
    param([Parameter(Mandatory)][string]$Account, [AllowEmptyString()][AllowNull()][string]$OwnRing = '', [hashtable]$Auth = @{ Kind = 'Auto' })
    try {
        $b = Get-SitBlob -Account $Account -Container releases -Name $script:SitRingStateBlob -Auth $Auth
        if ($b -and "$($b.Content)".Trim()) {
            $s = "$($b.Content)" | ConvertFrom-Json
            if ("$($s.ring)" -match '^[0-3]$' -and "$($s.ringSource)" -in 'record', 'own') { return [pscustomobject]@{ Ring = [int]"$($s.ring)"; RingSource = "$($s.ringSource)" } }
        }
    } catch { }
    [pscustomobject]@{ Ring = $(if ("$OwnRing" -match '^[0-3]$') { [int]$OwnRing } else { 0 }); RingSource = 'own' }
}

# ---- the licence knock + the install-key claim (UPLINK; framework 12.6b / INSTALL-1; Invardia DESIGN §6 "Licence requests
# from the updater" + §8; the same contract SI and PIM run). A NEW Pro customer install has no key and no licence:
#   1. POST /api/licence-requests { product, version, tenantId (the updater's OWN token), installId, edition } -> 202
#      { requestId, pullToken, status, pollAfterSeconds }; the owner approves it at Invardia
#   2. POST /api/licence-requests/pull (X-Invardia-Pull-Token, body {}) -> Pending | Rejected | Approved { licence }
#   3. POST /api/install-keys/claim { product, tenantId, licence } -> 201 { key }; the key into the install's own
#      kv-sit-<t>/invardia-install-key, read back; never in a log line
# A real key already there (the internal install) = nothing to do. Everything secret-like lives in the install's OWN
# vault, each in its own secret with its own secret-scoped right for the updater (Invardia 2026-12-04, security review
# M1: the releases container is read by servers, the portal and every package runner): the pull token
# (invardia-licence-pull-token, cleared once the licence is stored), the approved licence (invardia-licence, where the
# internal install keeps its own) and the install key (invardia-install-key). Only the non-secret request state (status,
# times) is a blob: releases/licence-request.json.
$script:SitLicenceStateBlob = 'licence-request.json'
function Hide-SitInstallKey {
    # an install key (inv-...) never reaches a log line or an error text (pure)
    param([AllowEmptyString()][AllowNull()][string]$Text)
    "$Text" -replace 'inv-[^\s"'',;]{4,}', 'inv-***' -replace '(?i)(lr-)[^\s"'',;]{4,}', '$1***'
}
function Resolve-SitUplinkKey {
    <# The install key the watcher sends (1.2.29): read from the install's OWN vault on EVERY run (-SecretUrl = SIT_INSTALL_KEY_URL,
       the secret's versionless URI), as the updater reads it - never the Container Apps secret reference, which Azure
       refreshed only every ~30 min (two customer installs 2026-12-06: 401 unknownCode for half an hour after the claim).
       A watcher deployed before 1.2.29 has no URI: its -EnvKey (INVARDIA_UPLINK_KEY) is used until its next deploy; a vault
       that cannot be read also falls back to it. 'not-issued' and a missing secret = no key (the uplink stays off).
       Returns { Key; Source = vault | env | none; Why } - Why never holds the key. -Read { param($Vault, $Name) } is a test seam. #>
    param([AllowEmptyString()][string]$SecretUrl = '', [AllowEmptyString()][string]$EnvKey = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [scriptblock]$Read)
    $k = ''; $src = 'none'; $why = ''
    if ("$SecretUrl".Trim()) {
        $m = [regex]::Match("$SecretUrl".Trim(), '^https://(?<v>[A-Za-z0-9-]{3,24})\.vault\.azure\.net/secrets/(?<n>[A-Za-z0-9-]{1,127})/?$')
        if (-not $m.Success) { $why = 'SIT_INSTALL_KEY_URL is not a Key Vault secret address' }
        else {
            try {
                $k = "$(if ($Read) { & $Read $m.Groups['v'].Value $m.Groups['n'].Value } else { Get-SitKeyVaultSecret -VaultName $m.Groups['v'].Value -Name $m.Groups['n'].Value -Auth $Auth })".Trim()
                $src = 'vault'
            } catch {
                $em = ("$($_.Exception.Message)" -split "`n")[0]
                if ($em -match '(?i)SecretNotFound|404|not found') { $src = 'vault'; $k = '' }   # not there = no key yet (the uplink stays off)
                else { $why = "the install key could not be read from the vault: $(Hide-SitInstallKey $em)" }
            }
        }
    }
    if ($src -ne 'vault' -and "$EnvKey".Trim()) { $k = "$EnvKey".Trim(); $src = 'env' }
    if ($k -eq 'not-issued') { $k = '' }
    [pscustomobject]@{ Key = $k; Source = $(if ($k) { $src } else { 'none' }); Why = $why }
}
function Read-SitLicenceText {
    <# The install's licence text: the vault secret invardia-licence (Invardia's issue, or - a Pro customer install - the
       licence its updater's knock brought). Verified by its reader (signature, product, the REAL tenant). '' = none.
       A vault error other than "not found" throws. -Account / -Channel are accepted for the callers; the licence is
       never anywhere but the vault (security review M1). #>
    param([Parameter(Mandatory)][string]$VaultName, [string]$Account = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$Channel = '')
    try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-licence' -Auth $Auth)" } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }
}
function ConvertTo-SitUplinkError {
    # Invardia's answers to the knock / pull / claim in plain words (pure), never with a key or token in them
    param([Parameter(Mandatory)][ValidateSet('request', 'pull', 'claim')][string]$Step, [int]$Status, [AllowEmptyString()][AllowNull()][string]$Content)
    $j = try { "$Content" | ConvertFrom-Json } catch { $null }
    $err = if ($j -and $j.PSObject.Properties['error']) { "$($j.error)" } else { '' }
    $why = if ($j -and $j.PSObject.Properties['reason']) { "$($j.reason)" } else { '' }
    $flds = if ($j -and $j.PSObject.Properties['fields']) { @($j.fields) -join ', ' } else { '' }
    $what = switch ($Step) { 'request' { 'the licence request' } 'pull' { 'the licence pull' } 'claim' { 'the install key claim' } }
    $msg = switch ($Status) {
        0 { "Invardia could not be reached for $what - tried again on a later run" }
        403 { "Invardia refused the licence for $what$(if ($why) { ": $why" })" }
        409 { if ($err -eq 'tenantBelongsToAnotherCompany') { "this tenant belongs to another company at Invardia - contact Invardia support" } else { "Invardia says this install's key was reset or exists - ask Invardia support to reset this install's key" } }
        422 { if ($Step -eq 'request' -and $flds -match '\bproduct\b') { 'Invardia does not take licence requests for ScheduleIT yet (product) - asked again in 1 h' } else { "Invardia refused $what as invalid$(if ($flds) { "; fields: $flds" })" } }
        429 { "Invardia asked to slow down - $what is tried again on a later run" }
        default { if ($Status -ge 500) { "Invardia answered $Status to $what - tried again on a later run" } else { "Invardia answered $Status to $what" } }
    }
    Hide-SitInstallKey $msg
}
function Get-SitBackOfficeVersion {
    <# Invardia's back-office version: GET <BaseUrl>/version.json { version } (the file its build writes, e.g. 1.0.1621).
       '' when it cannot be read or says dev - never guessed. -Http { param($Method, $Uri, $Headers, $Body) } = the knock's
       seam (StatusCode, Content). #>
    param([string]$BaseUrl = 'https://invardia.com', [scriptblock]$Http)
    try {
        $r = if ($Http) { & $Http 'GET' "$BaseUrl/version.json" @{} $null } else { Invoke-WebRequest -Uri "$BaseUrl/version.json" -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction Stop }
        if (-not $r -or [int]$r.StatusCode -ne 200) { return '' }
        $t = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
        $v = "$(($t | ConvertFrom-Json).version)".Trim()
        if ($v -match '^[0-9][0-9A-Za-z.+-]{0,40}$') { $v } else { '' }
    } catch { '' }
}
function Invoke-SitLicenceKnock {
    <#
    .SYNOPSIS
    caj-sit-updater, every run of a Pro customer install (SIT_CHANNEL pro): knocks for its licence, pulls it once approved,
    claims its install key and stores it in the install's own vault. Returns has-key | waiting | rejected | claimed.
    Throws a plain-words reason on a refusal. -Http is a test seam (Method, Uri, Headers, Body -> StatusCode, Content,
    RetryAfter); every other call is the module's own.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$VaultName,
          [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$TenantId, [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$InstallId,
          [string]$Version = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [string]$BaseUrl = 'https://invardia.com',
          [datetime]$NowUtc = [datetime]::UtcNow, [scriptblock]$Http, [scriptblock]$Audit = { param($Action, $Details, $More) })
    if (-not $Http) {
        $Http = {
            param($Method, $Uri, $Headers, $Body)
            $p = @{ Method = $Method; Uri = $Uri; Headers = $Headers; SkipHttpErrorCheck = $true; TimeoutSec = 60; ErrorAction = 'Stop' }
            if ($null -ne $Body) { $p.Body = $Body; $p.ContentType = 'application/json' }
            try { $r = Invoke-WebRequest @p } catch { return [pscustomobject]@{ StatusCode = 0; Content = ''; RetryAfter = 0 } }
            $ra = 0; try { $ra = [int]"$($r.Headers['Retry-After'])" } catch { }
            [pscustomobject]@{ StatusCode = [int]$r.StatusCode; Content = $(if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }); RetryAfter = $ra }
        }
    }
    $TenantId = $TenantId.ToLowerInvariant()
    # 1. a real key = nothing to claim (the internal install; a customer that claimed already) - never claimed twice
    $key = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim() } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }
    $hasKey = [bool]($key -and $key -ne 'not-issued'); $key = $null
    if ($hasKey) { return 'has-key' }
    $sb = Get-SitBlob -Account $Account -Container releases -Name $script:SitLicenceStateBlob -Auth $Auth
    $st = if ($sb -and "$($sb.Content)".Trim()) { "$($sb.Content)" | ConvertFrom-Json -AsHashtable } else { @{} }
    $st.Remove('pullToken')   # never in the state blob: the token lives in the vault only
    # the pull token: its own secret in the install's vault (one scoped right), 'none' = no token
    $tokName = 'invardia-licence-pull-token'
    $getTok = { $v = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name $tokName -Auth $Auth)".Trim() } catch { if ("$($_.Exception.Message)" -match '(?i)SecretNotFound|404|not found') { '' } else { throw } }; if ($v -in 'not-issued', 'none') { '' } else { $v } }
    $setTok = { param($v) $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/$tokName`?api-version=7.4" -Resource KeyVault -Auth $Auth -Body @{ value = $(if ($v) { $v } else { 'none' }); contentType = 'text/plain'; tags = @{ purpose = 'the licence request pull token (UPLINK)' } } }
    $save = { Set-SitBlob -Account $Account -Container releases -Name $script:SitLicenceStateBlob -Content ($st | ConvertTo-Json -Depth 4) -ContentType 'application/json' -Auth $Auth | Out-Null }
    # a time in the state (ConvertFrom-Json may already have made it a DateTime) -> UTC, or $null
    $at = { param($k) if (-not ($st.Contains($k) -and "$($st[$k])")) { return $null }; $v = $st[$k]; if ($v -is [datetime]) { return $v.ToUniversalTime() }; [datetime]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
    $iso = { param($d) $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

    # 2. the licence: already here, or knock / pull
    $lic = Read-SitLicenceText -VaultName $VaultName -Account $Account -Auth $Auth -Channel 'pro'
    if (-not ($lic.Trim() -and $lic.Trim() -ne 'not-issued')) {
        $wait = & $at 'retryAfterUtc'
        if ($wait -and $NowUtc -lt $wait) {
            # a refused request is asked again after 1 h - and AT ONCE after a validation 422 when Invardia's back office has a
            # new version since (Invardia ruling 2026-12-05: the refusal may be fixed on their side)
            if ("$($st['refusedKind'])" -ne 'validation' -or -not "$($st['refusedBoVersion'])") { return 'waiting' }
            $bo = Get-SitBackOfficeVersion -BaseUrl $BaseUrl -Http $Http
            if (-not $bo -or $bo -eq "$($st['refusedBoVersion'])") { return 'waiting' }
            Write-SitLog "licence: Invardia's back office is $bo now ($($st['refusedBoVersion']) refused the request as invalid) - asking again at once" OK
            $st.Remove('retryAfterUtc')
        }
        $knocked = & $at 'knockedUtc'; $rejected = & $at 'rejectedUtc'
        $pullTok = & $getTok
        $needKnock = -not $pullTok -or -not $knocked -or ($NowUtc - $knocked).TotalDays -ge 30 -or ("$($st['status'])" -eq 'Rejected' -and $rejected -and ($NowUtc - $rejected).TotalDays -ge 7)
        if ("$($st['status'])" -eq 'Rejected' -and -not $needKnock) { return 'rejected' }
        if ($needKnock) {
            $body = @{ product = 'scheduleit'; version = $Version; tenantId = $TenantId; installId = $InstallId.ToLowerInvariant(); edition = 'pro-single-tenant' } | ConvertTo-Json -Compress   # Invardia's catalogue edition id (Invardia 2026-12-05); the internal model stays pro/community
            $r = & $Http 'POST' "$BaseUrl/api/licence-requests" @{} $body
            if ($r.StatusCode -eq 202 -or $r.StatusCode -eq 200) {
                $a = $r.Content | ConvertFrom-Json
                & $setTok "$($a.pullToken)"; $pullTok = "$($a.pullToken)"   # the token into the vault first, never the state
                $st = @{ requestId = "$($a.requestId)"; status = "$($a.status)"; knockedUtc = (& $iso $NowUtc)
                    nextPollUtc = (& $iso $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { 1800 }))) }
                & $save
                & $Audit 'licence.request' "ScheduleIT Pro asked Invardia for its licence (request $($a.requestId)); the owner approves it"
                Write-SitLog "licence: requested at Invardia (request $($a.requestId), $($a.status)) - waiting for the approval" OK
                if ("$($a.status)" -ne 'Approved') { return 'waiting' }
            } elseif ($r.StatusCode -eq 429) {
                $st.retryAfterUtc = & $iso $NowUtc.AddSeconds([math]::Max(60, [int]$r.RetryAfter)); & $save
                Write-SitLog (ConvertTo-SitUplinkError request 429 $r.Content) WARN; return 'waiting'
            } elseif ($r.StatusCode -eq 422) {
                # Invardia ruling 2026-12-05: a 422 never backs off 24 h - asked again after 1 h, and at once after a VALIDATION
                # 422 (error invalid) when the back office's version has changed since (its version recorded now)
                $ej = try { "$($r.Content)" | ConvertFrom-Json } catch { $null }
                $kind = if ($ej -and $ej.PSObject.Properties['error'] -and "$($ej.error)" -eq 'invalid') { 'validation' } else { 'other' }
                $st.retryAfterUtc = & $iso $NowUtc.AddHours(1); $st.refusedKind = $kind; $st.refusedUtc = & $iso $NowUtc
                $st.refusedBoVersion = $(if ($kind -eq 'validation') { Get-SitBackOfficeVersion -BaseUrl $BaseUrl -Http $Http } else { '' })
                & $save
                $why = ConvertTo-SitUplinkError request 422 $r.Content
                Write-SitLog "licence: $why - asked again in 1 h$(if ($kind -eq 'validation') { ", or at once when Invardia's back office changes$(if ($st.refusedBoVersion) { " (now $($st.refusedBoVersion))" })" })" WARN
                throw $why
            } else { throw (ConvertTo-SitUplinkError request $r.StatusCode $r.Content) }
        } else {
            $next = & $at 'nextPollUtc'
            if ($next -and $NowUtc -lt $next) { return 'waiting' }
        }
        $r = & $Http 'POST' "$BaseUrl/api/licence-requests/pull" @{ 'X-Invardia-Pull-Token' = $pullTok } '{}'
        $pullTok = $null
        if ($r.StatusCode -eq 401) { & $setTok ''; & $save; Write-SitLog 'licence: the request is no longer known at Invardia - asked again on the next run' WARN; return 'waiting' }
        if ($r.StatusCode -in 0, 429, 503 -or $r.StatusCode -ge 500) { Write-SitLog (ConvertTo-SitUplinkError pull $r.StatusCode $r.Content) WARN; return 'waiting' }
        if ($r.StatusCode -ne 200) { throw (ConvertTo-SitUplinkError pull $r.StatusCode $r.Content) }
        $a = $r.Content | ConvertFrom-Json
        switch ("$($a.status)") {
            'Pending' { $st.status = 'Pending'; $st.nextPollUtc = & $iso $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { 1800 })); & $save; return 'waiting' }
            'Rejected' { $st.status = 'Rejected'; $st.rejectedUtc = & $iso $NowUtc; & $save; & $Audit 'licence.reject' "Invardia rejected the licence request$(if ($a.PSObject.Properties['reason']) { ": $($a.reason)" })" @{ Target = 'licence|scheduleit'; Outcome = 'refused' }; Write-SitLog "licence: Invardia rejected the request$(if ($a.PSObject.Properties['reason']) { ": $($a.reason)" }) - asked again in 7 days" WARN; return 'rejected' }
            'Approved' {
                # approved while the signer has not delivered yet (signing: true, no licence object - three customer installs,
                # 2026-12-06 01:30): WAITING, polled again at pollAfterSeconds - never a failed run (as PIM does)
                $b64 = if ($a.PSObject.Properties['licence'] -and $a.licence -and $a.licence.PSObject.Properties['contentBase64']) { "$($a.licence.contentBase64)".Trim() } else { '' }
                if (-not $b64) {
                    $st.status = 'Signing'; $st.nextPollUtc = & $iso $NowUtc.AddSeconds($(if ($a.PSObject.Properties['pollAfterSeconds'] -and [int]$a.pollAfterSeconds -gt 0) { [int]$a.pollAfterSeconds } else { 300 })); & $save
                    Write-SitLog "licence: approved - the licence is being signed; asked again at $($st.nextPollUtc)" OK
                    return 'waiting'
                }
                $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
                if ($a.licence.PSObject.Properties['sha256'] -and "$($a.licence.sha256)" -match '^[0-9a-fA-F]{64}$') {
                    $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text)))
                    if ($h -ne "$($a.licence.sha256)".ToUpperInvariant()) { throw 'the approved licence is not the bytes Invardia named (SHA-256) - not stored' }
                }
                # verified BEFORE it is stored: Invardia's signature, ScheduleIT, the REAL tenant, the dates
                $chk = ConvertFrom-SitLicence -Text $text -TenantId $TenantId -NowUtc $NowUtc
                if ("$($chk.Status)" -notin 'Valid', 'Grace') { throw "the approved licence does not verify ($($chk.Status): $($chk.Reason)) - not stored" }
                # into the install's own vault (its secret-scoped right), read back; then the pull token is cleared
                $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/invardia-licence?api-version=7.4" -Resource KeyVault -Auth $Auth `
                    -Body @{ value = $text; contentType = 'text/plain'; tags = @{ purpose = 'Invardia licence file (sitlicense), sent with every manifest pull'; state = 'approved' } }
                if ((Read-SitLicenceText -VaultName $VaultName -Auth $Auth) -cne $text) { throw 'the approved licence did not read back from the install''s vault - asked again on the next run' }
                & $setTok ''
                $st.status = 'Approved'; $st.approvedUtc = & $iso $NowUtc; & $save
                & $Audit 'licence.install' "the signed licence $($chk.LicenceId) is stored ($($chk.Sku), valid to $("$($chk.ValidTo)"))"
                Write-SitLog "licence: approved - the signed licence $($chk.LicenceId) is stored" OK
                $lic = $text
            }
            default { throw "Invardia's licence pull answered status '$($a.status)'" }
        }
    }

    # 3. the install key: claimed with the licence, stored in the install's own vault, read back - never logged
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($lic.Trim())))
    # a refused claim is asked again with a new licence at once, with the same licence once every 24 h (install review L4)
    $refusedAt = & $at 'claimRefusedUtc'
    if ("$($st['claimRefusedSha'])" -eq $sha -and $refusedAt -and ($NowUtc - $refusedAt).TotalHours -lt 24) { Write-SitLog "install key: the claim with this licence was refused ($($st['claimRefusedWhy'])) - asked again 24 h after the refusal" WARN; return 'waiting' }
    $body = @{ product = 'scheduleit'; tenantId = $TenantId; licence = $lic } | ConvertTo-Json -Compress
    $r = & $Http 'POST' "$BaseUrl/api/install-keys/claim" @{} $body
    $lic = $null; $body = $null
    if ($r.StatusCode -ne 201) {
        $why = ConvertTo-SitUplinkError claim $r.StatusCode $r.Content
        if ($r.StatusCode -in 403, 409, 422) { $st.claimRefusedSha = $sha; $st.claimRefusedWhy = $why; $st.claimRefusedUtc = & $iso $NowUtc; & $save }
        if ($r.StatusCode -in 0, 429 -or $r.StatusCode -ge 500) { Write-SitLog $why WARN; return 'waiting' }
        throw $why
    }
    $k = "$(($r.Content | ConvertFrom-Json).key)"
    if ($k -notmatch '^inv-[^\s]{8,}$') { $k = $null; throw 'Invardia''s claim answer holds no install key - nothing stored' }
    $null = Invoke-SitRest -Method PUT -Uri "https://$VaultName.vault.azure.net/secrets/invardia-install-key?api-version=7.4" -Resource KeyVault -Auth $Auth `
        -Body @{ value = $k; contentType = 'text/plain'; tags = @{ purpose = 'Invardia install key (X-Invardia-Install-Key)'; state = 'claimed' } }
    $back = try { "$(Get-SitKeyVaultSecret -VaultName $VaultName -Name 'invardia-install-key' -Auth $Auth)".Trim() } catch { '' }
    $ok = $back -ceq $k; $k = $null; $back = $null
    if (-not $ok) { throw 'the install key was claimed but did not read back from the install''s vault - Invardia support resets it' }
    $st.claimedUtc = & $iso $NowUtc; $st.Remove('claimRefusedSha'); $st.Remove('claimRefusedWhy'); $st.Remove('claimRefusedUtc'); & $save
    & $Audit 'installkey.claim' 'the install key was claimed at Invardia and stored in the install''s own vault (not shown)'
    Write-SitLog 'install key: claimed and stored in the install''s own vault - the Pro channel from this run on' OK
    'claimed'
}
