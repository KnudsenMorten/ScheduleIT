#Requires -Version 7.2
<#
  Invoke-SitImagePatch.ps1 -- the entry of the job caj-sit-imagepatch (framework SEC-PATCH-PIPELINE-1, owner yes 2026-11-27;
  design (A) decided by Invardia 2026-11-27: ScheduleIT's agreed design + EPS's shared parts). EVENT trigger (owner 2026-11-27
  "dont run except when needed"; framework pt 8 "The wake"): Invardia puts a wake on the queue imgpatch-scheduleit when its
  Security Inspection opens the image-patch task, then every 15 min while it is open / claimed. Each run first takes every
  wake off the queue (the body is never read), then does one step. Linux, as
  the managed identity id-sit-imagepatch (rights: deploy/sit-identity-rights.json role 'image-patch'). No secret, no
  certificate, no git, no repository, no session.

  State lives on the patched resources as tags (each value set explicitly, so it reads the same whether ARM merges or
  replaces tags): sit-patch-task = the task id, sit-patch-state = proof | released | rolledback, sit-patch-repos = the
  images in this patch, sit-patch-prev / -new = the image before / after, -olddigest / -newdigest / -base, -at, -commit.
  A resource is LIVE (in proof) when its state is 'proof' and it runs sit-patch-new.

  One run:
    1. tokens from the managed identity: Invardia (the Back Office app, role Invardia.Publisher.scheduleit) and ARM.
    2. the task: the one a live patch belongs to; else one this job already holds; else the oldest-due open one
       (image-patch, product scheduleit); claimed once with the constant holder caj-sit-imagepatch (CLAIM-ONCE). A live
       patch whose task is no longer this job's is rolled back.
    3. a live patch: every resource of every image in the patch must be live (else: an incomplete swap = red). Proof:
       caj-sit-watcher + caj-sit-updater green on the new image and none failed on it; the portal's "nothing old
       answers". Green: close the task (evidence), open the merge-forward task, mark 'released'. Red (a failure, no green
       within 25 min, an incomplete swap, something old answers): put EVERY resource of the patch back, read back, a
       board task to ScheduleIT (loud, never silent), close cancelled. The run waits for the proof itself (every minute).
       A task this job already finished (tags 'released' / 'rolledback') is only closed again, never re-planned.
    4. no live patch: each running image's base layers vs Microsoft's newest (anonymous MCR, linux/amd64); never onto an
       older .NET (DOTNET_VERSION). Nothing moved within 60 min of the task = wait (MCR may lag), after that "nothing to
       release" (the next start closes it). Moved: rebuild WITHOUT SOURCE in ACR (FROM the running image BY DIGEST as the payload, the new base by
       digest, OS updates on the sdk image, COPY /app - byte-for-byte the gated commit), then PATCH only the image + tags,
       each resource re-read first (changed meanwhile = stop, nothing touched). Any failure in the swap, or a red portal,
       puts every touched resource back (loud). Running executions keep their image. The OS check (a simulated apt upgrade
       in an ACR run, per image with apt; the checks run side by side) is waited for until the run ENDS, at most its own
       600 s + 1 min (IMAGEPATCH-OSCHECK-WAIT, lane l40b): still running at that bound, or its log unreadable = NOT decided
       this wake for THAT image (no rebuild of it, no close; the task stays claimed, the next wake decides); a real ACR
       failure or no answer = a failure as before. IMAGEPATCH-OSCHECK-BOUND (1.2.40 reviews): the run id and the count of
       undecided wakes are kept on caj-sit-updater's tag sit-patch-oscheck; the next wake reads THAT run first (a new run only
       when there is none, it is gone, or it ended without a readable answer); undecided on 3 wakes in a row, or a build
       deferred 3 times = the failure path (board task / 'failed' record, the 24 h give-up). The images that moved are built
       meanwhile: a green proof with an undecided image held is a PARTIAL release (marked released, the task kept open, no
       clean-up); the next wakes decide only the held image and then close it. Right after the builds: the registry
       keeps only what runs: after the build the running + the new image, after the release the new only, after a rollback the restored only (owner 2026-11-16 / 2026-11-27).
    Any other failure: a board task (deduplicated per task) with the first error line and the ACR log; after 24 h the
    task is closed cancelled. Everything has to fit the run's 3480 s budget (the replica may run 604800 s since
    JOB-RUN-LIMIT; the script's own hard stop ends the process at the budget + 60 s): a build starts only in the first 9 min
    (stretched by the OS checks' own wait, to 12 min at most; any other lateness fails) and a swap only with the whole
    proof's time left.
  The Dockerfile digests + VERSION follow from a session (merge forward: the task this job opens).
  A CUSTOMER install (SIT_PATCH_MODE=customer; 1.2.23, Invardia ruling 2026-12-05): its own caj-sit-imagepatch, its own
  identity (built-in roles on its own registry / caj-sit-* / ca-sit-web only), Event-triggered on its own queue. Its updater's
  wake carries the image-only release (<base>.N) it pulled from its ring; this job verifies Invardia's signature with the
  PINNED key BEFORE it reads or changes anything (Test-SitPatchWake) - only that signed release drives it - takes the archive
  by the release's link and accepts it only with the signed SHA-256, reads image-only.json and the bases the release names
  (Get-SitReleaseBaseDigests), then rebuilds / swaps / proves / rolls back exactly as above on those bases. No Invardia
  board: every outcome is a line here and the release record on caj-sit-updater's tags (Set-SitReleaseRecord), which the
  updater audits and reports. After a proven release: the IMAGE-PRUNE clean-up (Invoke-SitImagePrune) in both modes.
  SELF-UPDATE (customer, 1.2.31 (f), owner decision a5491fd1): once the release verified, a job whose own image is not the
  release's commit builds sit-imagepatch:<commit> from the release's image-patch folder, PATCHes ITS OWN job with only the
  image changed (the swap's body, New-SitImagePatchBody; 1.2.37 SELF-UPDATE-PATCH), reads trigger / scale rule / identity /
  timeout back field by field (the saved template is put back on any difference), once per release sequence (marker: sit-patch-self on caj-sit-updater), keeps ONLY the image it now runs
  in its registry (1.2.33, IMAGE-PRUNE "only the current"; rollback = roll forward), and ends; the next wake patches the other jobs with the new code (Invoke-SitSelfUpdate).
  A CODE RELEASE (customer, RING0-REAL-IMAGES-1 (c), 1.2.48, design agreed with Invardia 2026-12-10): the updater stages the signed
  code release (its job-code pointers wait) and wakes this job with kind code-release; the signature, the archive and the release's
  Dockerfiles are checked first, the self-update runs first, then sit-jobs / sit-pkgrun / sit-web are built FROM SOURCE at the
  release commit in the install's own registry, swapped (with the version env) and proven; the record (code-<v>) says released or
  rolledback and the updater moves the job-code pointers only on released (Invoke-SitCodeRelease). Any doubt before the swap =
  nothing changed; a red proof = every image back, and the code never moved.
  Exit 0 = nothing to do / done / waiting; 4 = rolled back or stopped (a task says why); 1 = any other failure.

  -Library defines the functions only (the Pester suite; no call leaves the process).
#>
[CmdletBinding()]
param([switch]$Library)
$ErrorActionPreference = 'Stop'
$script:Holder = 'caj-sit-imagepatch'
$script:Product = 'scheduleit'
$script:ProofMinutes = 25   # watcher every 5 min, updater every 15 min (5 min timeout): both have run on the new image within 25 min
$script:Required = @('caj-sit-watcher', 'caj-sit-updater')
# the canonical OS-update layer and IMAGE-PRUNE's keep rule (1.2.33): ONE definition, shared with the Dockerfiles, the deploys
# and the change label - in the image next to this script (/app/ScheduleIT.Common), in the repository under src/
$ibFile = @((Join-Path $PSScriptRoot 'ScheduleIT.Common/ScheduleIT.ImageBuild.ps1'), (Join-Path $PSScriptRoot '../../src/ScheduleIT.Common/ScheduleIT.ImageBuild.ps1')) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $ibFile) { throw 'ScheduleIT.ImageBuild.ps1 (ScheduleIT.Common) is missing next to this script' }
. $ibFile
# The runtime of each image, the same lines as cloud/Dockerfile and web/Dockerfile (tests/ScheduleIT.ImagePatch.Tests.ps1
# fails when they drift). 'os' = an OS-update layer (the sdk image has apt; the chiseled aspnet image has none).
$script:Images = [ordered]@{
    'sit-jobs' = @{ base = 'dotnet/sdk'; tag = '10.0-noble'; os = $true
        runtime = @('ENV POWERSHELL_TELEMETRY_OPTOUT=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 TZ=Europe/Copenhagen', 'WORKDIR /app',
            'COPY --from=payload /app /app', 'USER app', 'ENTRYPOINT ["pwsh", "-NoProfile", "-NonInteractive", "-File", "/app/runner/Invoke-SitCloudJob.ps1"]') }
    # the script-package runner (cloud/Dockerfile.pkgrun): sit-jobs' runtime WITHOUT 'USER app' - it starts as root to drop to
    # uid 65534 for the package (part 3 isolation). Patched, kept and rolled back exactly like sit-jobs.
    'sit-pkgrun' = @{ base = 'dotnet/sdk'; tag = '10.0-noble'; os = $true
        runtime = @('ENV POWERSHELL_TELEMETRY_OPTOUT=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 TZ=Europe/Copenhagen', 'WORKDIR /app',
            'COPY --from=payload /app /app', 'ENTRYPOINT ["pwsh", "-NoProfile", "-NonInteractive", "-File", "/app/runner/Invoke-SitCloudJob.ps1"]') }
    'sit-web' = @{ base = 'dotnet/aspnet'; tag = '10.0-noble-chiseled-extra'; os = $false
        runtime = @('ENV TZ=Europe/Copenhagen ASPNETCORE_ENVIRONMENT=Production SIT_WEB_PORT=8080', 'WORKDIR /app',
            'COPY --from=payload /app /app', 'USER app', 'EXPOSE 8080', 'ENTRYPOINT ["dotnet", "SitWeb.dll"]') }
}

function Say([string]$m) { Write-Host "[$([datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))] $m" }

# ---------------------------------------------------------------- pure helpers (tested)
function Split-SitImage([string]$Image) {
    # '<registry>/<repo>:<tag>' -> registry, repo, tag
    if ($Image -notmatch '^(?<reg>[a-z0-9.-]+)/(?<repo>[a-z0-9._/-]+):(?<tag>[A-Za-z0-9._-]+)$') { throw "image '$Image' is not <registry>/<repo>:<tag>" }
    [pscustomobject]@{ Registry = $Matches.reg; Repo = $Matches.repo; Tag = $Matches.tag }
}
function Get-SitPayloadCommit([string]$Tag) { ($Tag -split '-p\d{12}$')[0] }   # sit-jobs:1565df5-p202611271015 -> 1565df5
function New-SitPatchTag([string]$Tag, [datetime]$NowUtc) { "$(Get-SitPayloadCommit $Tag)-p$($NowUtc.ToString('yyyyMMddHHmm'))" }
function Test-SitTaskId([string]$Id) { $Id -match '^[A-Za-z0-9-]{1,64}$' }
function Test-SitBaseCurrent([string[]]$BaseLayers, [string[]]$ImageLayers) {
    # the image is built on that base when the base's layers are the image's first layers, in order. Pass the
    # UNCOMPRESSED ids (config rootfs.diff_ids): compressed manifest digests differ after a rebuild in ACR.
    if (-not $BaseLayers.Count -or $ImageLayers.Count -lt $BaseLayers.Count) { return $false }
    for ($i = 0; $i -lt $BaseLayers.Count; $i++) { if ($BaseLayers[$i] -ne $ImageLayers[$i]) { return $false } }
    $true
}
function Get-SitOsPending([string]$Log) {
    # the count of pending Ubuntu SECURITY updates from the OS check's log (its marker line SITOSSEC=<n>); $null = no answer
    # whole lines only: the run log may echo the command text itself
    if ("$Log" -match '(?m)^\s*SITOSERR\s*$') { return $null }
    $m = [regex]::Matches("$Log", '(?m)^\s*SITOSSEC=(\d+)\s*$')
    if ($m.Count) { [int]$m[$m.Count - 1].Groups[1].Value } else { $null }
}
function Get-SitOsErrorText([AllowNull()][AllowEmptyString()][string]$Log) {
    # IMAGEPATCH-APT-TRANSIENT (b): the first apt error line the OS check printed (SITOSERRTXT=<line>), one line, printable
    # characters only, at most 200 - '' when there is none. Whole lines only (the run log may echo the command text).
    $m = [regex]::Match("$Log", '(?m)^\s*SITOSERRTXT=(.*?)\s*$')
    if (-not $m.Success) { return '' }
    $t = ($m.Groups[1].Value -replace '[^\x20-\x7E]', '').Trim()
    if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
    $t
}
function Get-SitOsCheckShell {
    <# the OS check's shell text (pure; Start-OsCheck runs it in the image as root). No '$' anywhere: ACR Tasks treats $name
       as an alias. A failed apt-get prints SITOSERR (never a false 0) and its first apt error line as SITOSERRTXT=<line>
       (IMAGEPATCH-APT-TRANSIENT (b)); the count line SITOSSEC=<n> as before. #>
    $err = "{ echo SITOSERR; grep -m1 -E '^(E|Err|W):' /tmp/sitERRFILE | cut -c1-200 | sed 's/^/SITOSERRTXT=/'; }"
    "apt-get update -qq >/tmp/situpd 2>&1 || $($err.Replace('ERRFILE', 'upd')); apt-get -s -o Debug::NoLocking=1 upgrade >/tmp/sitsim 2>/tmp/sitsimerr || $($err.Replace('ERRFILE', 'simerr')); grep '^Inst' /tmp/sitsim | grep -c -- '-security' | sed 's/^/SITOSSEC=/'"
}
# IMAGEPATCH-OSCHECK-WAIT (lane l40b, Invardia task 77b89684): the OS check's ACR run is waited for until it ENDS, bounded by
# its own run timeout (600 s) + 1 min - never cut off at 5 min and thrown as a failure
$script:OsCheckMinutes = 11
$script:BuildWindowMinutes = 9   # a build starts only this early in the run (Invoke-SitBuildSwapProve)
function Resolve-SitOsCheck {
    <# The outcome of one OS check's ACR run, from its status at the end of the wait and its log:
         answer   = the run Succeeded and its log carries the count (Pending = the pending Ubuntu security updates)
         checking = the run is still Queued / Started / Running at the bound, its status was never read, a Succeeded run's
                    log could not be read, or a Succeeded run printed SITOSERR (apt failed part-way - IMAGEPATCH-APT-TRANSIENT):
                    NOT decided this wake (no rebuild, no failure, no board task) - never "0"
         error    = a real ACR end (Failed / Canceled / Error / Timeout / anything else), or a Succeeded run without any marker
                    line: the run's failure, as before #>
    param([string]$Status, [AllowNull()][AllowEmptyString()][string]$Log, [bool]$LogRead = $true)
    # IMAGEPATCH-ACR-QUEUE-WAIT (1.2.45): a Queued run has not started - it waits in the ACR queue, said so
    if ($Status -eq 'Queued') { return [pscustomobject]@{ Outcome = 'checking'; Pending = $null; Why = 'still Queued in the ACR queue (not started yet)' } }
    if (-not $Status -or $Status -in 'Started', 'Running') { return [pscustomobject]@{ Outcome = 'checking'; Pending = $null; Why = $(if ($Status) { "still $Status" } else { 'status not read' }) } }
    if ($Status -ne 'Succeeded') { return [pscustomobject]@{ Outcome = 'error'; Pending = $null; Why = "ended $Status" } }
    if (-not $LogRead) { return [pscustomobject]@{ Outcome = 'checking'; Pending = $null; Why = 'Succeeded, its log could not be read' } }
    # IMAGEPATCH-APT-TRANSIENT (1.2.48, Invardia task 60022440): a Succeeded run whose apt-get failed part-way (a mirror mid-sync,
    # 2026-12-11 20:32Z: SITOSERR AND SITOSSEC=4) has no answer YET - undecided (the next wake starts a new run, bounded by
    # $OsCheckMaxWakes like an unread log), never a failure on the first one and never its count
    if ("$Log" -match '(?m)^\s*SITOSERR\s*$') {
        $t = Get-SitOsErrorText $Log
        return [pscustomobject]@{ Outcome = 'checking'; Pending = $null; Why = "Succeeded, but apt failed ($(if ($t) { $t } else { 'no apt error line' }))" }
    }
    $n = Get-SitOsPending $Log
    if ($null -eq $n) { return [pscustomobject]@{ Outcome = 'error'; Pending = $null; Why = 'ended Succeeded' } }
    [pscustomobject]@{ Outcome = 'answer'; Pending = [int]$n; Why = '' }
}
# IMAGEPATCH-ACR-QUEUE-WAIT (1.2.45, Invardia task 00d9f970): internal's run ll9vm (2026-12-10 06:33Z) gave up on ACR run cb8m
# while ACR held it QUEUED 5 min (created 06:34:31Z, started 06:39:32Z, succeeded 06:39:58Z). The wait now counts from the
# run's START: a Queued run may wait in the ACR queue up to $OsCheckQueueMinutes from its creation, and once started it gets
# its own $OsCheckMinutes from the start. Never shorter than the caller's bound (-Until).
$script:OsCheckQueueMinutes = 15
function ConvertTo-SitUtcTime($T) {
    # an ARM time (string / DateTime / DateTimeOffset) -> UTC [datetime], $null when it cannot be read (pure)
    if ($null -eq $T -or "$T" -eq '') { return $null }
    if ($T -is [datetime]) { return $T.ToUniversalTime() }
    if ($T -is [DateTimeOffset]) { return $T.UtcDateTime }
    $o = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse("$T", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$o)) { return $o.UtcDateTime }
    $null
}
function Get-SitOsCheckBound {
    <# The end of the wait for one OS check run (pure): -Until = the caller's bound; -Run = the ARM GET of the ACR run.
         Queued (not started) -> at least its createTime + $OsCheckQueueMinutes (the ACR queue)
         started              -> at least its startTime + $OsCheckMinutes (its own run time, counted from its START)
       A time that cannot be read leaves -Until. -> [datetime] UTC #>
    param([Parameter(Mandatory)][datetime]$Until, $Run)
    $b = $Until   # the job passes a UTC time ([datetime]::UtcNow-based)
    $p = if ($Run) { $Run.properties } else { $null }
    if (-not $p) { return $b }
    $st = "$($p.status)"
    $start = ConvertTo-SitUtcTime $p.startTime
    if ($st -ne 'Queued' -and $start) { $s = $start.AddMinutes($script:OsCheckMinutes); if ($s -gt $b) { $b = $s } }
    elseif ($st -eq 'Queued') { $c = ConvertTo-SitUtcTime $p.createTime; if ($c) { $q = $c.AddMinutes($script:OsCheckQueueMinutes); if ($q -gt $b) { $b = $q } } }
    $b
}
# IMAGEPATCH-OSCHECK-BOUND (1.2.40 review A M1 + B L1-L3): "not decided" has an end. The OS check's state is kept across wakes on
# caj-sit-updater's tag sit-patch-oscheck = 't=<task>;d=<deferred builds>;<repo>=<ACR run id>/<running digest, 12>/<undecided
# wakes>;...': the next wake first reads THAT run (no new run while it has an answer to give), and a repo undecided on
# $OsCheckMaxWakes wakes in a row - or a build deferred that often - takes the failure path (board task / 'failed' record, the
# 24 h give-up). 3: the wakes come every 15 min and each waits up to 11 min, so the 3rd undecided wake is ~1 h after the first
# check started; with the run reused, a healthy check answers on the 2nd wake; and 3 stays under the updater's
# SitPatchMaxWakes (4), so a customer install records the job's own reason ('failed') before the updater gives up generically.
$script:OsCheckMaxWakes = 3
$script:OsCheckTagName = 'sit-patch-oscheck'
$script:BuildWindowMaxMinutes = 12   # the build window may stretch by the OS checks' own wait, never past this (B L3)
$script:BuildMinMinutes = 8          # a build starts only with at least this long left before the swap deadline (1.2.40 review B-L1)
# 1.2.40 review A-L1 (lane l42c): an earlier wake's OS check run is reused only when ACR says it is an encoded task run
# (runType QuickRun - what Start-OsCheck schedules; a build is QuickBuild) created no earlier than the task (internal: the
# task's createdAt, 5 min clock slack) and at most 3 h ago (every legitimate reuse is within the bound of 3 waiting wakes;
# a customer release names no start time). Anything else is not read: a new run is started, as for a run that is gone.
$script:OsCheckReuseMaxMinutes = 180
function Test-SitOsCheckRunReusable {
    # pure: -> '' when the run (ARM GET of the ACR run) may be reused, else the reason
    param($Run, [Nullable[datetime]]$NotBefore, [datetime]$NowUtc)
    $p = $Run.properties
    if ("$($p.runType)" -ne 'QuickRun') { return "it is not an encoded task run (runType '$($p.runType)')" }
    $ct = $p.createTime
    $c = if ($ct -is [datetime]) { $ct.ToUniversalTime() } elseif ($ct -is [DateTimeOffset]) { $ct.UtcDateTime } else { $o = [DateTimeOffset]::MinValue; if ([DateTimeOffset]::TryParse("$ct", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$o)) { $o.UtcDateTime } else { $null } }
    if ($null -eq $c) { return 'its create time could not be read' }
    if ($null -ne $NotBefore -and $c -lt ([datetime]$NotBefore).ToUniversalTime().AddMinutes(-5)) { return "it was created $($c.ToString('yyyy-MM-ddTHH:mm:ssZ')), before the task ($(([datetime]$NotBefore).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')))" }
    if (($NowUtc.ToUniversalTime() - $c).TotalMinutes -gt $script:OsCheckReuseMaxMinutes) { return "it was created $($c.ToString('yyyy-MM-ddTHH:mm:ssZ')), more than $($script:OsCheckReuseMaxMinutes) min ago" }
    ''
}
function Get-SitDigestShort([string]$Digest) { $h = ("$Digest" -replace '^sha256:', '') -replace '[^A-Za-z0-9-]', ''; $h.Substring(0, [math]::Min(12, $h.Length)) }
function ConvertFrom-SitOsCheckTag([AllowNull()][AllowEmptyString()][string]$Tag) {
    # the tag -> { Task; Deferred; Slot; Repos: repo -> { RunId; Digest; Undecided } } (pure; a part that does not parse is dropped)
    # k=1 (IMAGEPATCH-APT-TRANSIENT (d)): a wake inside the task's 2-h build slot ended undecided / failed - the next wake keeps it
    $o = [pscustomobject]@{ Task = ''; Deferred = 0; Slot = 0; Repos = [ordered]@{} }
    foreach ($p in ("$Tag" -split ';')) {
        if ($p -match '^t=([A-Za-z0-9-]{1,64})$') { $o.Task = $Matches[1] }
        elseif ($p -match '^d=(\d{1,3})$') { $o.Deferred = [int]$Matches[1] }
        elseif ($p -ceq 'k=1') { $o.Slot = 1 }
        elseif ($p -match '^(sit-[a-z0-9-]{1,40})=([A-Za-z0-9]{0,32})/([A-Za-z0-9-]{1,12})/(\d{1,3})$') { $o.Repos[$Matches[1]] = [pscustomobject]@{ RunId = $Matches[2]; Digest = $Matches[3]; Undecided = [int]$Matches[4] } }
    }
    $o
}
function ConvertTo-SitOsCheckTag($State) {
    # the state -> the tag; '' = nothing to keep (the tag is cleared)
    $slot = if ($State -and $State.PSObject.Properties['Slot']) { [int]$State.Slot } else { 0 }
    if (-not $State -or -not $State.Task -or (-not $State.Repos.Count -and -not $State.Deferred -and -not $slot)) { return '' }
    $p = @("t=$($State.Task)"); if ($State.Deferred) { $p += "d=$($State.Deferred)" }; if ($slot) { $p += 'k=1' }
    foreach ($r in $State.Repos.Keys) { $e = $State.Repos[$r]; $p += "$r=$($e.RunId)/$($e.Digest)/$($e.Undecided)" }
    $p -join ';'
}
function Get-SitOsCheckPrev($State, [string]$TaskId, [string]$Repo, [string]$Digest) {
    # the earlier wake's entry for this repo - only for the same task AND the same running image (its digest)
    if (-not $State -or -not $TaskId -or $State.Task -ne $TaskId -or -not $State.Repos.Contains($Repo)) { return $null }
    $e = $State.Repos[$Repo]; if ($e.Digest -ne (Get-SitDigestShort $Digest)) { return $null }
    $e
}
function Get-SitOsCheckHeld($State, [string]$TaskId) {
    # the repos still undecided for this task (their build waits; a partial release keeps the task for them)
    if (-not $State -or -not $TaskId -or $State.Task -ne $TaskId) { return @() }
    @($State.Repos.Keys | Where-Object { $State.Repos[$_].Undecided -gt 0 })
}
function Get-SitOsCheckHeldState($State, [switch]$ResetDeferred) {
    # only the undecided entries (a decided run's answer is never reused once the build started or nothing was due)
    # -ResetDeferred (a build starts / nothing due) also ends a kept build slot (IMAGEPATCH-APT-TRANSIENT (d))
    if (-not $State) { return $null }
    $slot = if ($ResetDeferred -or -not $State.PSObject.Properties['Slot']) { 0 } else { [int]$State.Slot }
    $n = [pscustomobject]@{ Task = $State.Task; Deferred = $(if ($ResetDeferred) { 0 } else { $State.Deferred }); Slot = $slot; Repos = [ordered]@{} }
    foreach ($r in $State.Repos.Keys) { if ($State.Repos[$r].Undecided -gt 0) { $n.Repos[$r] = $State.Repos[$r] } }
    $n
}
# 1.2.40 review A-L2 (lane l42c): a PARTIAL release also says so on the resources it marked released - tag sit-patch-held =
# '<task>:<repo>,<repo>' (the repos whose OS check was not decided) - so a lost sit-patch-oscheck tag (or a decided check
# whose build was deferred) never ends the release early: the held repos are decided anew.
$script:HeldTagName = 'sit-patch-held'
function Get-SitPartialHeld([System.Collections.IDictionary]$Res, [string]$TaskId) {
    <# pure: the repos a partial release of -TaskId still holds, from the resources' sit-patch-held marks - a repo that has a
       resource released on THIS task (it was rebuilt and proven since) is no longer held. -> repo names #>
    if (-not $Res -or -not $TaskId) { return @() }
    $rx = '^' + [regex]::Escape($TaskId) + ':(.*)$'
    $held = @(foreach ($n in $Res.Keys) { $t = $Res[$n].Tags; if ($t -and $t['sit-patch-task'] -eq $TaskId -and "$($t[$script:HeldTagName])" -match $rx) { $Matches[1] -split ',' } }) | Where-Object { $_ -cmatch '^sit-[a-z0-9-]{1,40}$' } | Select-Object -Unique
    @($held | Where-Object {
            $repo = $_
            -not @($Res.Keys | Where-Object { $t = $Res[$_].Tags; $img = try { (Split-SitImage "$($Res[$_].Image)").Repo } catch { '' }; $img -eq $repo -and $t -and $t['sit-patch-task'] -eq $TaskId -and $t['sit-patch-state'] -eq 'released' }).Count })
}
function Get-SitPartialNote([System.Collections.IDictionary]$Res, [string]$TaskId, [string[]]$Held) {
    <# pure, 1.2.40 review B-L2 (lane l42c): what a failure of a partial release's later wake must say - part of it IS out:
       the repos released on -TaskId (the resources' sit-patch-repos) and the held ones. '' when nothing was released. #>
    $rel = @(foreach ($n in $Res.Keys) { $t = $Res[$n].Tags; if ($t -and $t['sit-patch-task'] -eq $TaskId -and $t['sit-patch-state'] -eq 'released') { "$($t['sit-patch-repos'])" -split ',' } }) | Where-Object { $_ } | Select-Object -Unique
    if (-not @($rel).Count) { return '' }
    "partly released - $(@($rel) -join ', ') rebuilt, proven and running; $(if (@($Held).Count) { "$(@($Held) -join ', ') not released" } else { 'the rest not released' })"
}
function Test-SitBuildWindow {
    <# B L2 / L3 (pure): may a build start now? -> 'build' | 'defer' | 'late'. In the window (9 min) = build. Past it, only the
       time the OS checks themselves waited is excused: without it the run is still in the window -> 'build' while the run is
       within $BuildWindowMaxMinutes (12), else 'defer' (the next wake reads the same runs at once); any other lateness = 'late'
       (a failure, as before).
       -SwapLeftMinutes (1.2.40 review B-L1, lane l42c): the minutes left until the swap deadline (the build must be done and
       swapped by then). A build that would start with less than $BuildMinMinutes (8) left is deferred instead - a build
       started at minute 10-12 had only 6-8 min before the minute-18 deadline and failed as "took too long". #>
    param([double]$ElapsedMinutes, [double]$OsWaitMinutes = 0, [double]$SwapLeftMinutes = [double]::MaxValue)
    $w = if ($ElapsedMinutes -le $script:BuildWindowMinutes) { 'build' }
    elseif ($ElapsedMinutes - [math]::Max(0, $OsWaitMinutes) -gt $script:BuildWindowMinutes) { 'late' }
    elseif ($ElapsedMinutes -le $script:BuildWindowMaxMinutes) { 'build' }
    else { 'defer' }
    if ($w -eq 'build' -and $SwapLeftMinutes -lt $script:BuildMinMinutes) { return 'defer' }
    $w
}
function Get-SitPatchReason([bool]$BaseCurrent, $OsPending) {
    # why an image is rebuilt: 'base moved' (Microsoft's base), 'OS security updates only' (same base, Ubuntu security
    # updates pending), or $null = nothing to release (Invardia 2026-11-27: the three outcomes)
    if (-not $BaseCurrent) { return 'base moved' }
    if ($null -ne $OsPending -and [int]$OsPending -gt 0) { return 'OS security updates only' }
    $null
}
function Get-SitDotnetVersion([object[]]$Env) {
    # the base's .NET runtime from an image config's Env (inherited by every image built on it); $null when absent
    $v = @($Env | Where-Object { "$_" -like 'DOTNET_VERSION=*' } | ForEach-Object { ("$_" -split '=', 2)[1] }) | Select-Object -First 1
    if ($v -match '^\d+\.\d+\.\d+') { [version]($Matches[0]) } else { $null }
}
function New-SitPatchDockerfile([string]$Repo, [string]$PayloadImage, [string]$BaseDigest) {
    $d = $script:Images[$Repo]; if (-not $d) { throw "no runtime for '$Repo'" }
    if ($BaseDigest -notmatch '^sha256:[0-9a-f]{64}$') { throw "base digest '$BaseDigest' is not sha256:<64 hex>" }
    if ($PayloadImage -notmatch '^[a-z0-9.-]+/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$') { throw "payload '$PayloadImage' must be <registry>/<repo>@sha256:<digest>" }
    $l = [System.Collections.Generic.List[string]]::new()
    $l.Add("# caj-sit-imagepatch: rebuilt without source - the new Microsoft base + the running image's /app (payload $PayloadImage)")
    $l.Add("FROM $PayloadImage AS payload")
    $l.Add("FROM mcr.microsoft.com/$($d.base):$($d.tag)@$BaseDigest")
    if ($d.os) {
        # the SAME canonical OS-update layer as cloud/Dockerfile and cloud/Dockerfile.pkgrun (1.2.33, Invardia rule 2026-12-08):
        # the upgrade, the guard in force and the pwsh start check - a customer rebuild proves the same as the vendor's build
        $l.Add('USER root')
        foreach ($x in ((Get-SitOsUpdateLayer) -split "`n")) { $l.Add($x) }
    }
    foreach ($x in $d.runtime) { $l.Add($x) }
    ($l -join "`n") + "`n"
}
function Select-SitPatchTask([object[]]$Tasks, [string]$Held, [string]$PreferId) {
    # a live patch's own task first; else one this job already holds (CLAIM-ONCE); else the oldest-due open one
    $mine = @($Tasks | Where-Object { "$($_.kind)" -eq 'image-patch' -and "$($_.product)" -eq $script:Product -and (Test-SitTaskId "$($_.taskId)") })
    $ours = @($mine | Where-Object { "$($_.status)" -eq 'claimed' -and "$($_.claimedBy)" -in $Held, $script:Holder })   # ($Held is a [string] parameter)
    if ($PreferId) { return @($mine | Where-Object { "$($_.taskId)" -eq $PreferId -and ("$($_.status)" -eq 'open' -or $_ -in $ours) }) | Select-Object -First 1 }
    $due = { [datetime]"$($_.dueAt ?? $_.createdAt)" }
    # CVE-TASK-CLOSE-ON-RESCAN-1 (1.2.46): a held task Invardia's image scan owns (it closes it, never this job) never blocks
    # newer work: held plain tasks first, then the oldest-due open one, then a held scan-owned one
    $plain = @($ours | Where-Object { -not (Test-SitScanOwnedTask $_) }); $scan = @($ours | Where-Object { Test-SitScanOwnedTask $_ })
    if ($plain) { return @($plain | Sort-Object $due)[0] }
    $open = @($mine | Where-Object { "$($_.status)" -eq 'open' } | Sort-Object $due) | Select-Object -First 1
    if ($open) { return $open }
    if ($scan) { return @($scan | Sort-Object $due)[0] }
}
function Get-SitPatchState([System.Collections.IDictionary]$Resources) {
    # $Resources: name -> @{ Kind; Image; Tags (hashtable) }. -> the live patch (its task, resources, images) and the tasks
    # this job already finished (released / rolledback)
    $live = @($Resources.Keys | Where-Object { $t = $Resources[$_].Tags; $t['sit-patch-state'] -eq 'proof' -and $t['sit-patch-task'] -and $Resources[$_].Image -eq $t['sit-patch-new'] })
    $stale = @($Resources.Keys | Where-Object { $t = $Resources[$_].Tags; $t['sit-patch-state'] -eq 'proof' -and $_ -notin $live })
    $tasks = @($live | ForEach-Object { $Resources[$_].Tags['sit-patch-task'] } | Select-Object -Unique)
    $done = @{}; foreach ($n in $Resources.Keys) { $t = $Resources[$n].Tags; if ($t['sit-patch-state'] -in 'released', 'rolledback' -and $t['sit-patch-task']) { $done[$t['sit-patch-task']] = $t['sit-patch-state'] } }
    $repos = @($live | ForEach-Object { "$($Resources[$_].Tags['sit-patch-repos'])" -split ',' } | Where-Object { $_ } | Select-Object -Unique)
    [pscustomobject]@{ Live = $live; Stale = $stale; Tasks = $tasks; Repos = $repos; Done = $done }
}
function Get-SitSwapGaps([System.Collections.IDictionary]$Resources, [string[]]$Live, [string[]]$Repos, [string]$TaskId) {
    # every resource that runs an image of this patch, or was touched by this task (sit-patch-prev), must be live;
    # -> the ones that are not
    @($Resources.Keys | Where-Object {
            $n = $_; $img = $Resources[$n].Image; $repo = try { (Split-SitImage $img).Repo } catch { '' }
            $prevRepo = if ($Resources[$n].Tags['sit-patch-task'] -eq $TaskId) { try { (Split-SitImage "$($Resources[$n].Tags['sit-patch-prev'])").Repo } catch { '' } } else { '' }
            ($repo -in $Repos -or $prevRepo -in $Repos) -and $n -notin $Live })
}
function Get-SitJobProof {
    # $Executions: name -> executions (properties.status / startTime / template.containers[0].image); $NewImage per job.
    # red = a failed execution on the new image, or no green on every required job within ProofMinutes; green = every
    # required job has a Succeeded execution on its new image; else wait.
    param([hashtable]$Executions, [hashtable]$NewImage, [string[]]$Required, [datetime]$PatchedUtc, [datetime]$NowUtc)
    $green = [ordered]@{}; $failed = @()
    foreach ($j in $NewImage.Keys) {
        # on the new image: the execution's own template says so; an execution without that detail counts when it started
        # after the swap
        $on = @(@($Executions[$j]) | Where-Object { $_ } | Where-Object { $cs = @($_.properties.template.containers | Where-Object { $_ }); $img = if ($cs) { "$($cs[0].image)" } else { '' }
                if ($img) { $img -eq $NewImage[$j] } else { $_.properties.startTime -and ([datetime]$_.properties.startTime).ToUniversalTime() -ge $PatchedUtc.ToUniversalTime() } })
        $f = @($on | Where-Object { "$($_.properties.status)" -in 'Failed', 'Degraded' })
        if ($f) { $failed += "$j $($f[0].name) $($f[0].properties.status)" }
        $ok = @($on | Where-Object { "$($_.properties.status)" -eq 'Succeeded' } | Sort-Object { [datetime]$_.properties.startTime })
        if ($ok) { $green[$j] = $ok[0].name }
    }
    if ($failed) { return [pscustomobject]@{ State = 'red'; Why = "failed on the new image: $($failed -join ', ')"; Green = $green } }
    $need = @($Required | Where-Object { $NewImage.Contains($_) })
    if (@($need | Where-Object { -not $green.Contains($_) }).Count -eq 0) { return [pscustomobject]@{ State = 'green'; Why = ''; Green = $green } }
    if (($NowUtc.ToUniversalTime() - $PatchedUtc.ToUniversalTime()).TotalMinutes -ge $script:ProofMinutes) {
        return [pscustomobject]@{ State = 'red'; Why = "no green execution within $($script:ProofMinutes) min on: $((@($need | Where-Object { -not $green.Contains($_) })) -join ', ')"; Green = $green }
    }
    [pscustomobject]@{ State = 'wait'; Why = ''; Green = $green }
}
function Get-SitPatchSummary([System.Collections.IDictionary]$Resources, [string[]]$Names) {
    # one line per image of the patch (not per resource): commit, old -> new with both digests, the base, the resources
    $by = [ordered]@{}
    foreach ($n in $Names) { $t = $Resources[$n].Tags; $k = "$($t['sit-patch-new'])"; if (-not $by.Contains($k)) { $by[$k] = [System.Collections.Generic.List[string]]::new() }; $by[$k].Add($n) }
    @(foreach ($k in $by.Keys) {
            $t = $Resources[$by[$k][0]].Tags
            "$((Split-SitImage $k).Repo) ($($t['sit-patch-reason'])) commit $($t['sit-patch-commit']): $($t['sit-patch-prev'])@$($t['sit-patch-olddigest']) -> $k@$($t['sit-patch-newdigest']), base $($t['sit-patch-base']) on $($by[$k] -join ', ')"
        }) -join '; '
}
function Get-SitPurgeFilter([string]$Repo, [string[]]$Tags, [string[]]$Keep) {
    # an acr purge filter that matches EXACTLY the tags to delete (every tag but $Keep); $null when none. Tags are plain
    # ([A-Za-z0-9._-]); anything else is refused rather than put into a regex. Never deletes when a kept tag is missing.
    foreach ($t in @($Tags) + @($Keep)) { if ("$t" -notmatch '^[A-Za-z0-9._-]{1,128}$') { throw "tag '$t' is not a plain tag" } }
    if (@($Keep | Where-Object { $_ -notin $Tags }).Count) { throw "$Repo`: a tag to keep ($(@($Keep | Where-Object { $_ -notin $Tags }) -join ', ')) is not in the registry - nothing deleted" }
    $del = @($Tags | Where-Object { $_ -notin $Keep } | Sort-Object -Unique)
    if (-not $del) { return $null }
    "^$([regex]::Escape($Repo))`$:^($(@($del | ForEach-Object { [regex]::Escape($_) }) -join '|'))$"
}
function Get-SitKeepRunning([System.Collections.IDictionary]$Res, [string[]]$Names, [string]$TagKey) {
    # repository -> the tags those resources run (TagKey '' = their current image, else that sit-patch-* tag's image)
    $k = [ordered]@{}
    foreach ($n in $Names) {
        $img = if ($TagKey) { "$($Res[$n].Tags[$TagKey])" } else { $Res[$n].Image }
        try { $i = Split-SitImage $img } catch { continue }
        if (-not $k.Contains($i.Repo)) { $k[$i.Repo] = [System.Collections.Generic.List[string]]::new() }
        if ($i.Tag -notin $k[$i.Repo]) { $k[$i.Repo].Add($i.Tag) }
    }
    $k
}
function Get-SitPatchTagValue([string]$Key, [AllowNull()]$Value) {
    <# 1.2.40 review A-L3 (lane l42c, pure): the value Set-Image writes for one tag. ARM keeps at most 256 characters: a free-text
       reason (a key ending in 'why', sit-patch-reason) is cut to 253 + '...'; ANY other value over 256 is REFUSED (a throw
       before the PATCH, nothing written) - a cut state, record or image would read back as something else. #>
    $v = "$Value"
    if ($v.Length -le 256) { return $v }
    if ($Key -match '(^|-)why$' -or $Key -eq 'sit-patch-reason') { return $v.Substring(0, 253) + '...' }
    throw "the tag $Key is $($v.Length) characters, more than the 256 a tag value holds - refused, nothing written"
}
function Test-SitTagsRead($Resource, [System.Collections.IDictionary]$Want) {
    # 1.2.40 review B-L5 (pure): does the resource as read carry every wanted tag value (case-sensitive)? A wanted '' (a record
    # cleared) is also met by no tag at all.
    $t = $Resource.tags
    foreach ($k in $Want.Keys) {
        $have = if ($null -eq $t) { $null } elseif ($t -is [System.Collections.IDictionary]) { if ($t.Contains($k)) { "$($t[$k])" } else { $null } } elseif ($t.PSObject.Properties[$k]) { "$($t.$k)" } else { $null }
        if ($null -eq $have) { if ("$($Want[$k])" -eq '') { continue }; return $false }
        if ($have -cne "$($Want[$k])") { return $false }
    }
    $true
}
function Get-SitCheckEvidence([string]$Text) { if ($Text.Length -gt 2000) { $Text.Substring(0, 1997) + '...' } else { $Text } }
function Get-SitJwtClaims([string]$Token) {
    $p = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/'); $p += '=' * ((4 - $p.Length % 4) % 4)
    [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
}
function ConvertFrom-SitContent($Content) { if ($Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($Content) } else { "$Content" } }
# the wake (framework SEC-PATCH-PIPELINE-1 pt 8): a Get Messages reply -> MessageId + PopReceipt only; the body is NEVER read
function Get-SitQueueMessages([string]$Xml) {
    $Xml = $Xml.TrimStart([char]0xFEFF).Trim()
    if (-not $Xml) { return @() }
    $d = [xml]$Xml
    @(foreach ($m in @($d.QueueMessagesList.QueueMessage | Where-Object { $_ })) {
        if ("$($m.MessageId)" -and "$($m.PopReceipt)") { [pscustomobject]@{ MessageId = "$($m.MessageId)"; PopReceipt = "$($m.PopReceipt)" } } })
}
# builds within the task's first hour on every wake; after that only in the first 15 min of each 2-hour window (a build that
# keeps failing then costs 12 tries a day, not 96 - Invardia wakes every 15 min while the task is open)
function Test-SitBuildSlot([double]$AgeMinutes, [switch]$Kept) {
    # a task older than 1 h builds only in its 2-h slot (age mod 120 < 15). -Kept (IMAGEPATCH-APT-TRANSIENT (d)): an earlier
    # wake inside the slot ended with its OS check undecided or failed - this wake keeps that slot (no 2-h delay for a
    # security update the check just found)
    $Kept.IsPresent -or $AgeMinutes -lt 60 -or ($AgeMinutes % 120) -lt 15
}
function Get-SitReleaseStepRow([string]$TaskId, [string]$Step, $AtUtc, [string]$Detail = '') {
    # one row of the Security image release overview (sit.security_releases); $null when the time is missing or bad, so
    # a step without a recorded time is never written with a guessed one (SEC-RELEASE-TIMELINE-1: "not recorded")
    if ($Step -notin 'detected', 'started', 'built', 'live', 'rolledback', 'nothing' -or -not (Test-SitTaskId $TaskId)) { return $null }
    $t = $null
    if ($AtUtc -is [datetime]) { $t = $AtUtc.ToUniversalTime() }
    elseif ("$AtUtc") { $p = [datetime]::MinValue; if ([datetime]::TryParse("$AtUtc", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal', [ref]$p)) { $t = $p } }
    if (-not $t -or $t.Year -lt 2020) { return $null }
    $d = ($Detail -replace '[\x00-\x1f]', ' ').Trim(); if ($d.Length -gt 1000) { $d = $d.Substring(0, 997) + '...' }
    @{ t = $TaskId; s = $Step; a = [datetime]::SpecifyKind($t, 'Utc'); d = $(if ($d) { $d } else { $null }) }
}
function Get-SitWakeDeleteUri([string]$QueueUri, [string]$MessageId, [string]$PopReceipt) {
    "$QueueUri/messages/$([uri]::EscapeDataString($MessageId))?popreceipt=$([uri]::EscapeDataString($PopReceipt))"
}

# ---------------------------------------------------------------- the CUSTOMER install's patch (1.2.23, pure, tested)
# Invardia ruling 2026-12-05: a customer install has its OWN caj-sit-imagepatch, woken by its updater with the SIGNED
# image-only release (<base>.N) the updater pulled from its ring. The job verifies Invardia's signature ITSELF (the pinned
# update key in ScheduleIT.Common, never read from the message or the release) BEFORE it touches anything; only a verified
# release drives it. The message's other fields (the download link, the prune switch) drive nothing on their own: the link
# must deliver exactly the bytes the signed manifest names, and the switch can only turn the clean-up off.
# The Dockerfile (in the release's cloud part, repo/<path>) that names each image's base, by digest
$script:ImageDockerfiles = [ordered]@{ 'sit-jobs' = 'cloud/Dockerfile'; 'sit-pkgrun' = 'cloud/Dockerfile.pkgrun'; 'sit-web' = 'web/Dockerfile' }
function Get-SitPatchTaskId([string]$Version) {
    # the release's id on the resources' sit-patch-task tag (dots are not task-id characters): 1.2.23.1 -> rel-1-2-23-1
    if ($Version -notmatch '^\d{1,6}(\.\d{1,6}){3}$') { throw "'$Version' is not an image-only release version (<base>.N, four parts)" }
    'rel-' + ($Version -replace '\.', '-')
}
function ConvertFrom-SitPatchTaskId([string]$TaskId) {
    # rel-1-2-23-1 -> 1.2.23.1 (pure); '' for anything else
    if ("$TaskId" -match '^rel-(\d{1,6})-(\d{1,6})-(\d{1,6})-(\d{1,6})$') { "$($Matches[1]).$($Matches[2]).$($Matches[3]).$($Matches[4])" } else { '' }
}
function Resolve-SitReleasePruneTag([string]$TaskId, $Report, [AllowEmptyString()][string]$Existing = '', [switch]$Keep) {
    # the sit-patch-prune tag to write with a release record (pure). This run's own totals win. A record written AGAIN for a
    # release done before (-Keep: the replay rule's "done", or the resources' tags say done) keeps the totals already on the
    # job for THAT release - never back to 'pending' (1.2.23 review LOW: the updater would wait 65 min and close without them)
    if ($Report) { return (ConvertTo-SitReleasePruneTag $TaskId $Report) }
    if ($Keep -and "$Existing" -like "v=$TaskId;*") { return "$Existing" }
    ConvertTo-SitReleasePruneTag $TaskId $null
}
function ConvertTo-SitReleasePruneTag([string]$TaskId, $Report) {
    # the sit-patch-prune tag FOR ONE RELEASE (product review round 2, F1): 'v=<rel-id>;pending' until that release's clean-up
    # has its totals, then 'v=<rel-id>;' + the totals - the updater closes a release only on totals of THAT release (pure)
    $p = "v=$TaskId;"
    if (-not $Report) { return "${p}pending" }
    $s = $p + (ConvertTo-SitPruneTag $Report)
    if ($s.Length -gt 256) { $s = $p + "d=$(if ($Report.done) { 1 } else { 0 });x=$($Report.deleted);more" }
    $s
}
function Resolve-SitReleasePruneCountsTag([string]$TaskId, $Report, [AllowEmptyString()][string]$Existing = '', [switch]$Keep) {
    # B-L3 (lane l39d): the sit-patch-prune-counts tag for one release, beside sit-patch-prune (pure): 'v=<rel-id>;' + the
    # counts (ConvertTo-SitPruneCountsTag; nothing after the ';' = none or not known yet). The same rules as the totals:
    # this run's report wins, a record written again for a done release keeps the counts already there for THAT release.
    $p = "v=$TaskId;"
    if ($Report) { return ($p + (ConvertTo-SitPruneCountsTag $Report)) }
    if ($Keep -and "$Existing" -like "$p*") { return "$Existing" }
    $p
}
function Get-SitPatchWakeKind {
    <# Pure. The manifest kind a wake must carry: the install's OWN channel (SIT_CHANNEL, written by the image patch deploy) -
       'community' at a Community install, else 'code' (a Pro install, the vendor's, or a job deployed before 1.2.32 without
       SIT_CHANNEL), as Invoke-SitProPull takes only its own channel (1.2.32 review round 1, A2). #>
    param([AllowEmptyString()][AllowNull()][string]$Channel = '')
    if ("$Channel".Trim() -ieq 'community') { 'community' } else { 'code' }
}
function Test-SitPatchWake {
    <# One message of the customer's wake queue -> the verified image-only release, or a throw that says why it is refused.
       The body is base64 JSON { kind: 'image-patch-release', manifestB64, signature, keyId, downloadUrl, prune, at } (the
       updater's New-SitPatchWakeMessage). -Verify is Test-SitSignedManifest (ScheduleIT.Common: the PINNED key, product
       scheduleit, the install's OWN channel kind - 'community' at a Community install, else 'code' (Get-SitPatchWakeKind,
       1.2.32 review round 1 A2: the replay check shares one sequence across channels, so the other channel is refused); the version must be four parts (<base>.N). Nothing here trusts a field the signature does not
       cover: the download link is only https, and its bytes are checked against the signed SHA-256 later.
       RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h): kind 'code-release' = the same wake for a signed CODE release (three parts;
       TaskId code-<v>), whose images this job builds from source (Invoke-SitCodeRelease). The kind is only the doorbell: the
       SIGNED version decides - a four-part version under kind code-release, or a three-part one under image-patch-release, is
       refused. -> also Kind ('image' | 'code'). #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Body, [Parameter(Mandatory)][scriptblock]$Verify, [string]$AllowedHost = 'invardia.com')
    $j = try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Body.Trim())) | ConvertFrom-Json } catch { throw 'the message is not base64 JSON' }
    if ("$($j.kind)" -notin 'image-patch-release', 'code-release') { throw "the message kind is '$($j.kind)', not image-patch-release or code-release" }
    foreach ($k in 'manifestB64', 'signature', 'keyId', 'downloadUrl') { if (-not "$($j.$k)") { throw "the message has no $k" } }
    $m = try { & $Verify "$($j.manifestB64)" "$($j.signature)" "$($j.keyId)" } catch { throw "Invardia's signature does not verify: $(("$($_.Exception.Message)" -split "`n")[0])" }
    if (-not $m) { throw "Invardia's signature does not verify" }
    $v = "$($m.version)"
    $code = "$($j.kind)" -eq 'code-release'
    # an image wake: throws on a three-part (normal) release - never an image patch; a code wake: throws on a four-part one
    $id = if ($code) { Get-SitCodeTaskId $v } else { Get-SitPatchTaskId $v }
    if (-not (Test-SitDownloadUrl "$($j.downloadUrl)" $AllowedHost)) { throw "the download link is not under https://$AllowedHost (security review LOW-2)" }
    [pscustomobject]@{ TaskId = $id; Version = $v; Sequence = [long]$m.sequence; Ring = "$($m.ring)"; Manifest = $m; DownloadUrl = "$($j.downloadUrl)"
        Prune = "$($j.prune)"; At = "$($j.at)"; Kind = $(if ($code) { 'code' } else { 'image' }) }
}
function Test-SitDownloadUrl([string]$Url, [string]$AllowedHost = 'invardia.com') {
    # the release's download link (security review of 75e54db, LOW-2): a path on Invardia's release API, or https on that one
    # host - never another host the message could name (pure)
    if ($Url -match '^/[^\s/][^\s]*$') { return $true }
    $u = $null; if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return $false }
    $u.Scheme -eq 'https' -and $u.Host -eq $AllowedHost -and $u.Port -eq 443 -and -not $u.UserInfo
}
function Test-SitWakeFresh([string]$At, [datetime]$NowUtc = [datetime]::UtcNow, [int]$MaxAgeMinutes = 30) {
    # the wake's own time (security review of 75e54db, LOW-1): at most 30 min old, at most 5 min ahead; no time = stale (pure)
    $p = [datetime]::MinValue
    if (-not [datetime]::TryParse("$At", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal', [ref]$p)) { return $false }
    $age = ($NowUtc.ToUniversalTime() - $p).TotalMinutes
    $age -le $MaxAgeMinutes -and $age -ge -5
}
function Get-SitReplayVerdict {
    <# The replay rule (framework UPDATE-1.2; security review of 75e54db, LOW-1), pure: the release this install's image patch
       last recorded (caj-sit-updater's sit-patch-release-version / -seq / state) against the signed wake:
         refuse  a LOWER signed sequence, or a version that is not a later patch of the same base (Test-SitImagePatchFrom:
                 1.2.23.1 after 1.2.23.2 is a downgrade; a patch of other code), or the SAME release already released or
                 rolled back (only a 'failed' or 'running' one is taken again);
         go      nothing recorded yet, a newer line, or a later patch. -> @{ Go; Why; Done (the same release, finished) } #>
    param([string]$LastVersion = '', [long]$LastSequence = 0, [string]$LastState = '', [Parameter(Mandatory)]$Wake, [string]$LastTaskId = '')
    if ($LastSequence -gt 0 -and [long]$Wake.Sequence -lt $LastSequence) { return @{ Go = $false; Done = $false; Why = "signed sequence $($Wake.Sequence) is lower than the last applied $LastSequence (a replay)" } }
    if (-not $LastVersion) { return @{ Go = $true; Done = $false; Why = 'nothing recorded yet' } }
    if ($LastVersion -eq "$($Wake.Version)") {
        # "done" only from a record whose release id AND version are this release's (product review round 2, F2)
        if ($LastState -in 'released', 'rolledback' -and (-not $LastTaskId -or $LastTaskId -eq "$($Wake.TaskId)")) { return @{ Go = $false; Done = $true; Why = "$LastVersion is already $LastState on this install" } }
        return @{ Go = $true; Done = $false; Why = "$LastVersion again (last $LastState)" }
    }
    $from = (("$($Wake.Version)" -split '\.')[0..2]) -join '.'
    if ($LastVersion -match '^\d+\.\d+\.\d+(\.\d+)?$' -and ([version](((($LastVersion -split '\.')[0..2]) -join '.')) -lt [version]$from)) { return @{ Go = $true; Done = $false; Why = "a newer line than the last applied $LastVersion" } }
    if (Test-SitImagePatchFrom -Ran $LastVersion -From $from -Target "$($Wake.Version)") { return @{ Go = $true; Done = $false; Why = "a later patch than $LastVersion" } }
    @{ Go = $false; Done = $false; Why = "$($Wake.Version) is not a later patch of what this install last applied ($LastVersion) - refused (a downgrade or other code)" }
}
function Test-SitOwnRegistryHost([string]$RegistryHost, [string]$AcrName) {
    # the registry this job sends a token to (security review of 75e54db, LOW-4): ONLY this install's own acrsit<token>
    # registry, the one its rights name (SIT_ACR) - never another host (pure)
    "$AcrName" -cmatch '^acrsit([0-9a-f]{6}|[0-9a-f]{12})$' -and "$RegistryHost" -ceq "$AcrName.azurecr.io"
}
function Select-SitPatchWake([object[]]$Verified) {
    # several verified wakes (a pile-up): the newest release (highest signed sequence) drives the run; $null = none
    @($Verified | Where-Object { $_ } | Sort-Object { [long]$_.Sequence } -Descending) | Select-Object -First 1
}
function Test-SitImageOnlyDoc {
    <# image-only.json from INSIDE the signed archive (the release tool writes it; EPS's marker shape): imageOnly true, the
       signed version, fromVersion = the release it patches (the first three parts), imageDiff. -> fromVersion, or a throw #>
    param([Parameter(Mandatory)]$Doc, [Parameter(Mandatory)][string]$Version)
    if ($Doc.imageOnly -ne $true) { throw 'image-only.json does not say imageOnly: true' }
    if ("$($Doc.version)" -ne $Version) { throw "image-only.json names $($Doc.version), the signed release is $Version" }
    $base = ($Version -split '\.')[0..2] -join '.'
    if ("$($Doc.fromVersion)" -ne $base) { throw "image-only.json patches $($Doc.fromVersion), not $base (the release's own base)" }
    if (-not $Doc.PSObject.Properties['imageDiff']) { throw 'image-only.json has no imageDiff' }
    $base
}
function Get-SitReleaseBaseDigests {
    <# The base each image is built on, as the RELEASE names it (SEC-PATCH-PIPELINE-1 point 1: "base + versions exactly as the
       release names them"): $Texts = path -> Dockerfile text (cloud/Dockerfile, cloud/Dockerfile.pkgrun, web/Dockerfile).
       The LAST stage's FROM must be mcr.microsoft.com/<the image's base>:<its tag>@sha256:<64 hex> - another image, tag or a
       FROM without a digest is refused. -> repo -> digest #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Texts)
    $out = [ordered]@{}
    foreach ($repo in $script:ImageDockerfiles.Keys) {
        $p = $script:ImageDockerfiles[$repo]
        if (-not $Texts.Contains($p)) { throw "the release has no $p" }
        $from = @("$($Texts[$p])" -split "`r?`n" | Where-Object { $_ -match '^\s*FROM\s' }) | Select-Object -Last 1
        $d = $script:Images[$repo]
        $rx = '^\s*FROM\s+mcr\.microsoft\.com/' + [regex]::Escape($d.base) + ':' + [regex]::Escape($d.tag) + '@(sha256:[0-9a-f]{64})(\s|$)'
        if ("$from" -notmatch $rx) { throw "$p`: its last stage is not FROM mcr.microsoft.com/$($d.base):$($d.tag)@sha256:<digest> ('$from')" }
        $out[$repo] = $Matches[1]
    }
    $out
}
function Test-SitPruneOn([AllowEmptyString()][string]$Message, [AllowEmptyString()][string]$EnvValue) {
    # SIT_Updater_ImagePrune (framework IMAGE-PRUNE point 1): default ON; only an explicit 'off' (the message the updater
    # read from the install's configuration, else the job's env) turns it off. Anything else = on.
    $v = if ("$Message".Trim()) { "$Message" } else { "$EnvValue" }
    "$v".Trim().ToLowerInvariant() -notin 'off', 'false', '0', 'no'
}
function Get-SitPrunePlan {
    <# IMAGE-PRUNE point 2 + 5 for ONE repository (pure). $Manifests: @{ digest; tags[] } of every manifest in it; $KeepTags:
       the tags that RUN now (current only, owner FINAL 2026-11-16); $Children: the digests a kept image needs (index children,
       referrers: Defender's attestations and their signatures). -> before / kept / children / delete (digests) + the line
       said BEFORE any delete. A repository with nothing kept is emptied (owner 2026-11-16: an abandoned repository's old
       image is what Defender maps onto the live app). #>
    param([Parameter(Mandatory)][string]$Repo, [AllowEmptyCollection()][object[]]$Manifests = @(), [AllowEmptyCollection()][string[]]$KeepTags = @(), [AllowEmptyCollection()][string[]]$Children = @(),
          [datetime]$NowUtc = [datetime]::UtcNow)
    $all = @($Manifests | Where-Object { $_ -and "$($_.digest)" })
    # 1.2.33 release review round 1 (m5 / IMAGE-PRUNE, a blocker for Invardia): a manifest created in the last 24 h is KEPT,
    # running or not - a deploy's fresh build before its PUT is never deleted by this job (Test-SitImageFresh, ScheduleIT.Common)
    $kept = @($all | Where-Object { @(@($_.tags) | Where-Object { "$_" -in $KeepTags }).Count -or (Test-SitImageFresh -Created $_.createdTime -NowUtc $NowUtc) })
    $keptD = @($kept | ForEach-Object { "$($_.digest)" })
    $child = @($all | Where-Object { "$($_.digest)" -notin $keptD -and "$($_.digest)" -in $Children })
    $childD = @($child | ForEach-Object { "$($_.digest)" })
    $del = @($all | Where-Object { "$($_.digest)" -notin $keptD -and "$($_.digest)" -notin $childD } | ForEach-Object { "$($_.digest)" })
    $missing = @($KeepTags | Where-Object { $t = $_; -not @($all | Where-Object { "$t" -in @($_.tags) }).Count })
    # IMAGE-PRUNE amended 2026-12-08 points 3 + 4 (lane l38d): what the purge really deletes (Purgeable: every tagged delete,
    # and the untagged ones only where no kept image has children / referrers - else --untagged is not run there) and which
    # of those are LOCKED (Get-AcrManifestList's 'locked': the manifest or one of its tags) - unlocked, then deleted
    $isTagged = { param($m) [bool]@(@($m.tags) | Where-Object { $_ }).Count }
    $purge = @($all | Where-Object { "$($_.digest)" -in $del -and ((& $isTagged $_) -or -not $child.Count) } | ForEach-Object { "$($_.digest)" })
    $lockedDel = @($all | Where-Object { "$($_.digest)" -in $purge -and [bool]$(if ($_ -is [System.Collections.IDictionary]) { $_['locked'] } elseif ($_.PSObject.Properties['locked']) { $_.locked }) } | ForEach-Object { "$($_.digest)" })
    [pscustomobject]@{ Repo = $Repo; Before = $all.Count; Kept = $kept.Count; Children = $child.Count; Delete = $del; KeptDigests = @($keptD + $childD)
        DeleteTags = @($all | Where-Object { "$($_.digest)" -in $del } | ForEach-Object { @($_.tags) } | Where-Object { $_ } | Sort-Object -Unique)
        Purgeable = $purge; LockedDelete = $lockedDel
        # IMAGEPRUNE-CHILD-READBACK (lane l48h): the kept TAGGED images, and whether this repository's purge runs --untagged (it
        # does only with deletes and no child / referrer to keep - Get-SitPurgeRuns); Get-SitPruneAfter judges a lost kept one by them
        KeptTagged = @($kept | Where-Object { & $isTagged $_ } | ForEach-Object { "$($_.digest)" }); UntaggedPurge = [bool]($del.Count -and -not $child.Count)
        Missing = $missing
        Line = "$Repo`: $($all.Count) images, $($kept.Count) kept$(if ($child.Count) { " (+ $($child.Count) child / referrer manifest(s) of a kept image)" }), $($del.Count) to delete" }
}
function Get-SitPruneAfter {
    # the read-back of one repository after the deletes (pure): -> deleted / left + the line said at once, WARNING when a kept
    # image is missing (point 5). IMAGE-PRUNE amended 2026-12-08 points 3 + 4 (lane l38d): Unlocked = the plan's LOCKED
    # deletes that are gone (unlocked, then deleted); FailedCount = what the purge should have deleted that is still there
    # (a locked one included) + a kept image missing; the counts at the end of the line (Format-SitPruneCounts)
    # IMAGEPRUNE-CHILD-READBACK (task 7f702aae, 2026-12-11, lane l48h): a kept manifest that is gone is a failure (LostKept) only
    # when it is a kept TAGGED image (the plan's KeptTagged), or when THIS clean-up's purge could have deleted it (--untagged ran
    # in this repository: the plan's UntaggedPurge). An untagged child / referrer (an attestation) that vanished while our purge
    # never touched untagged manifests here was replaced by another process (Defender re-attests the new image) - LostChild,
    # one INFO note in the line, never a failure. A plan without these fields (older shape) counts every lost one, as before.
    param([Parameter(Mandatory)]$Plan, [AllowEmptyCollection()][object[]]$After = @(), [string]$Failed = '')
    $left = @($After | Where-Object { $_ -and "$($_.digest)" })
    $leftD = @($left | ForEach-Object { "$($_.digest)" })
    $missing = @($Plan.KeptDigests | Where-Object { $_ -notin $leftD })
    $pg = { param($n) if ($Plan.PSObject.Properties[$n]) { @($Plan.$n | Where-Object { $_ }) } else { @() } }
    $known = [bool]($Plan.PSObject.Properties['KeptTagged'] -and $Plan.PSObject.Properties['UntaggedPurge'])
    $gone = @(if (-not $known -or $Plan.UntaggedPurge) { $missing } else { $missing | Where-Object { $_ -in @(& $pg 'KeptTagged') } })
    $lostChild = @($missing | Where-Object { $_ -notin $gone })
    $deleted = [math]::Max(0, $Plan.Before - $left.Count - $lostChild.Count)
    $stillThere = @(& $pg 'Purgeable' | Where-Object { $_ -in $leftD })
    $lockedLeft = @(& $pg 'LockedDelete' | Where-Object { $_ -in $leftD })
    $unlocked = @(& $pg 'LockedDelete' | Where-Object { $_ -notin $leftD }).Count
    $failedN = $stillThere.Count + @($gone).Count
    [pscustomobject]@{ Repo = $Plan.Repo; Deleted = $deleted; Left = $left.Count; LostKept = $gone; LostChild = $lostChild; Unlocked = $unlocked; FailedCount = $failedN
        Line = "$($Plan.Repo): $deleted deleted, $($left.Count) left$(if ($Failed) { " - FAILED: $Failed" })$(if ($gone) { " - WARNING: $($gone.Count) kept image(s) missing in the read-back ($($gone -join ', '))" })$(if ($lostChild) { " - INFO: $($lostChild.Count) untagged child / referrer manifest(s) of a kept image gone, not deleted by this clean-up (replaced by another process): $($lostChild -join ', ')" })$(if ($lockedLeft) { " - locked, still there: $($lockedLeft -join ', ')" }); $(Format-SitPruneCounts -Deleted $deleted -Kept $Plan.Kept -Unlocked $unlocked -Failed $failedN)" }
}
function New-SitImagePruneReport {
    <# the imagePrune key of the update report (IMAGE-PRUNE point 5; the wire shape Invardia reads from PIM and SI:
       { done, deleted, atUtc, version, repos: [ { repo, before, kept, children, deleted, left, failed, unlocked, failedCount } ] })
       (pure). failed = a kept image missing (the '!' of the tag); unlocked / failedCount = IMAGE-PRUNE amended 2026-12-08
       point 4 (lane l38d): the locked items unlocked then deleted, and what should have gone but is still there + a kept
       image missing. #>
    param([bool]$Done, [AllowEmptyCollection()][object[]]$Plans = @(), [AllowEmptyCollection()][object[]]$Afters = @(), [string]$Version = '', [datetime]$AtUtc = [datetime]::UtcNow, [string]$Why = '')
    $repos = @(foreach ($p in $Plans) {
        $a = @($Afters | Where-Object { $_.Repo -eq $p.Repo })[0]
        $av = { param($n) if ($a -and $a.PSObject.Properties[$n]) { [int]$a.$n } else { 0 } }
        [ordered]@{ repo = $p.Repo; before = $p.Before; kept = $p.Kept; children = $p.Children; deleted = $(if ($a) { $a.Deleted } else { 0 }); left = $(if ($a) { $a.Left } else { $p.Before }); failed = [bool]($a -and $a.LostKept.Count)
            unlocked = (& $av 'Unlocked'); failedCount = (& $av 'FailedCount') }
    })
    $r = [ordered]@{ done = $Done; deleted = [int](@($repos | ForEach-Object { $_.deleted }) | Measure-Object -Sum).Sum; atUtc = $AtUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); version = $Version; repos = $repos }
    if ($Why) { $r.why = $Why }
    $r
}
function ConvertTo-SitPruneTag($Report) {
    # the report on ONE resource tag (<= 256 characters), read by the updater (ScheduleIT.ImagePatch.ps1 ConvertFrom-SitPruneTag):
    # d=<done 1|0>;x=<deleted>;<repo>=<before>/<kept>/<children>/<deleted>/<left>[!];...  ('!' = a kept image missing).
    # 1.2.38 review B-L3 (lane l39d): ALWAYS the 1.2.37 form - a 1.2.37 updater's regex ('^(sit-[a-z0-9-]+)=(\d+)/(\d+)/(\d+)/
    # (\d+)/(\d+)(!?)$') drops a repository entry with more numbers, so the two counts of IMAGE-PRUNE amended 2026-12-08
    # (unlocked / failedCount, lane l38d) travel on their own tag (ConvertTo-SitPruneCountsTag, sit-patch-prune-counts).
    $s = "d=$(if ($Report.done) { 1 } else { 0 });x=$($Report.deleted)"
    foreach ($r in @($Report.repos)) {
        $s += ";$($r.repo)=$($r.before)/$($r.kept)/$($r.children)/$($r.deleted)/$($r.left)$(if ($r.failed) { '!' })"
    }
    if ($s.Length -gt 256) { $s = "d=$(if ($Report.done) { 1 } else { 0 });x=$($Report.deleted);more" }
    $s
}
function ConvertTo-SitPruneCountsTag($Report) {
    # B-L3 (lane l39d): the amended rule's two per-repository counts on their OWN tag (pure): '<repo>=<unlocked>/<failedCount>;...'
    # for each repository where one is not 0; '' when none (a 1.2.37 updater never reads this tag). Over 256 characters: 'more'.
    $s = @(foreach ($r in @($Report.repos)) {
            $u = if ($r.Contains('unlocked')) { [int]$r.unlocked } else { 0 }; $fc = if ($r.Contains('failedCount')) { [int]$r.failedCount } else { 0 }
            if ($u -or $fc) { "$($r.repo)=$u/$fc" } }) -join ';'
    if ($s.Length -gt 240) { $s = 'more' }
    $s
}
function New-SitInternalPruneTags($Report, [datetime]$NowUtc = [datetime]::UtcNow) {
    # IMAGEPRUNE-FRESH's leftover (1.2.48, lane l48h; pure): the VENDOR's install's clean-up totals on caj-sit-updater's tags - the
    # 1.2.37 totals form, the counts on their own tag, and WHEN (sit-patch-prune-at); the updater records them for its version
    # (src/ScheduleIT/ScheduleIT.CodeRelease.ps1 Get-SitInternalPruneUpdate)
    @{ 'sit-patch-prune' = (ConvertTo-SitPruneTag $Report); 'sit-patch-prune-counts' = (ConvertTo-SitPruneCountsTag $Report); 'sit-patch-prune-at' = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}
function Merge-SitKeepSet {
    # THE keep set (pure; security review of 75e54db, M1): repository -> tags = what runs now + the intended tags + the
    # extra images (SIT_PATCH_KEEP / SIT_SELF_IMAGE) of THIS registry; an extra that is not <registry>/<repo>:<tag> is ignored
    param([System.Collections.IDictionary]$Running = [ordered]@{}, [System.Collections.IDictionary]$Intended = [ordered]@{}, [string[]]$Extra = @(), [Parameter(Mandatory)][string]$AcrHost)
    $k = [ordered]@{}
    $add = { param($r, $tg) if (-not $r -or -not $tg) { return }; if (-not $k.Contains($r)) { $k[$r] = [System.Collections.Generic.List[string]]::new() }; if ("$tg" -notin $k[$r]) { $k[$r].Add("$tg") } }
    foreach ($src in $Running, $Intended) { foreach ($r in @($src.Keys)) { foreach ($tg in @($src[$r])) { & $add $r $tg } } }
    foreach ($img in @($Extra | Where-Object { $_ })) { try { $i = Split-SitImage "$img"; if ($i.Registry -eq $AcrHost) { & $add $i.Repo $i.Tag } } catch { } }
    $k
}
function Get-SitPurgeRuns {
    <# The acr purge commands for the plans (pure; security review LOW-3): --untagged ONLY for repositories whose kept images
       have no child or referrer (else acr purge --untagged deletes them); in the others only their other TAGS are deleted
       and their untagged manifests stay (counted in KeptUntagged). -Manifests: { param($repo) manifests } ; -KeepTags: the
       keep set. -> @{ Commands; KeptUntagged (repo -> count) } #>
    param([object[]]$Plans = @(), [Parameter(Mandatory)][scriptblock]$Manifests, [System.Collections.IDictionary]$KeepTags = @{})
    $plain = [System.Collections.Generic.List[string]]::new(); $tagsOnly = [System.Collections.Generic.List[string]]::new(); $kept = [ordered]@{}
    # IMAGE-PRUNE amended 2026-12-08 point 3 (lane l38d): a command whose repositories hold a LOCKED item the rule may delete
    # (the plan's LockedDelete) runs with --include-locked - unlocked, then deleted; every filter still names only what the rule
    # deletes, so a kept item is never unlocked. Without one the command is exactly as before.
    $lockPlain = $false; $lockTags = $false
    foreach ($p in @($Plans | Where-Object { $_ -and @($_.Delete).Count })) {
        $hasLock = [bool]($p.PSObject.Properties['LockedDelete'] -and @($p.LockedDelete | Where-Object { $_ }).Count)
        if ([int]$p.Children -gt 0) { $lockTags = $lockTags -or $hasLock } else { $lockPlain = $lockPlain -or $hasLock }
        $ms = @(& $Manifests $p.Repo)
        $kt = @($KeepTags[$p.Repo] | Where-Object { $_ })
        $kAll = @(@($kt) + @($ms | Where-Object { "$($_.digest)" -in $p.KeptDigests } | ForEach-Object { @($_.tags) }) | Where-Object { $_ } | Sort-Object -Unique)
        $f = if (@($p.DeleteTags).Count) { Get-SitPurgeFilter $p.Repo @($ms | ForEach-Object { @($_.tags) } | Where-Object { $_ }) $kAll } else { $null }
        if ([int]$p.Children -gt 0) {
            if ($f) { $tagsOnly.Add("--filter '$f'") }
            $u = @($ms | Where-Object { -not @($_.tags).Count -and "$($_.digest)" -in @($p.Delete) }).Count
            if ($u) { $kept[$p.Repo] = $u }
        } else {
            if (-not $f) { $f = "^$([regex]::Escape($p.Repo))`$:^$" }   # untagged only: a filter on the repository, no tag
            $plain.Add("--filter '$f'")
        }
    }
    $cmds = @()
    if ($plain.Count) { $cmds += "acr purge $($plain -join ' ') --ago 1d --untagged$(if ($lockPlain) { ' --include-locked' })" }   # --ago 1d: never a tag / manifest changed in the last 24 h (1.2.33 review round 1)
    if ($tagsOnly.Count) { $cmds += "acr purge $($tagsOnly -join ' ') --ago 1d$(if ($lockTags) { ' --include-locked' })" }
    @{ Commands = $cmds; KeptUntagged = $kept }
}
function Step-SitPruneBeat {
    # IMAGE-PRUNE point 4: the run says it is alive at least once a minute during the clean-up (each registry call and each
    # poll); rate-limited, and a failing beat never stops the clean-up. -> $true when it beat
    param([Parameter(Mandatory)][hashtable]$State, [string]$What = '', [datetime]$NowUtc = [datetime]::UtcNow, [int]$EverySeconds = 50)
    if ($State.ContainsKey('last') -and ($NowUtc - [datetime]$State.last).TotalSeconds -lt $EverySeconds) { return $false }
    $State.last = $NowUtc; $State.beats = 1 + [int]$State['beats']
    try { Say "image prune: alive ($What)" } catch { }
    $true
}

# ---------------------------------------------------------------- a CODE release's images (RING0-REAL-IMAGES-1 (c), 1.2.48, pure, tested)
# Design agreed with Invardia 2026-12-10 (lane l48h): a customer's images follow a CODE release. The updater STAGES the signed
# release (its job-code pointers wait) and wakes this job with kind code-release; this job verifies the signature itself,
# self-updates first when its own code is older (the rule above), then builds sit-jobs, sit-pkgrun and sit-web FROM SOURCE - the
# release's own cloud part repo/ (the allow-listed source the installer deploys from) at the release COMMIT, on the bases its
# Dockerfiles pin (every FROM by @sha256, the canonical OS-update layer on the sdk images) - in this install's own registry
# (Container Registry Tasks Contributor: listBuildSourceUploadUrl + scheduleRun, no new right), tags them with the commit, swaps
# (each resource's own previous image kept for the rollback), proves (as an image patch) and records 'released' - only THEN does
# the updater move the job-code pointers. Red = every image back; the pointers never moved, so code and images are back
# together. "Already on this image" (every resource on the release commit) is the only no-op. Any doubt = nothing changed.
function Get-SitCodeTaskId([AllowEmptyString()][string]$Version) {
    # a code release's id (pure): 1.2.48 -> code-1-2-48; only three parts. Twin of src/ScheduleIT/ScheduleIT.CodeRelease.ps1
    # Get-SitCodeTaskId (a test keeps them equal)
    if ($Version -notmatch '^\d{1,6}\.\d{1,6}\.\d{1,6}$') { throw "'$Version' is not a code release version (three parts)" }
    'code-' + ($Version -replace '\.', '-')
}
function ConvertFrom-SitCodeTaskId([AllowEmptyString()][string]$TaskId) {
    # code-1-2-48 -> 1.2.48 (pure); '' for anything else
    if ("$TaskId" -match '^code-(\d{1,6})-(\d{1,6})-(\d{1,6})$') { "$($Matches[1]).$($Matches[2]).$($Matches[3])" } else { '' }
}
function Get-SitRecordVersion([AllowEmptyString()][string]$TaskId) {
    # the release record's version (pure): rel-1-2-23-1 -> 1.2.23.1 (an image update), code-1-2-48 -> 1.2.48 (a code release)
    $v = ConvertFrom-SitPatchTaskId $TaskId; if ($v) { return $v }
    ConvertFrom-SitCodeTaskId $TaskId
}
function Test-SitCodeDockerfiles {
    <# The release's three image Dockerfiles before anything is built from them (pure; fail closed): EVERY FROM on
       mcr.microsoft.com and pinned by @sha256 (a build stage too), the last stage on the image's own base (Get-SitReleaseBaseDigests),
       and the sdk images (cloud/Dockerfile, cloud/Dockerfile.pkgrun) with the canonical OS-update layer ONCE, directly after the
       final FROM (Remove-SitOsUpdateLayer finds it there). -> repo -> base digest, or a throw that says why nothing is built. #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Texts)
    foreach ($repo in $script:ImageDockerfiles.Keys) {
        $p = $script:ImageDockerfiles[$repo]
        if (-not $Texts.Contains($p)) { throw "the release has no $p" }
        $t = "$($Texts[$p])" -replace "`r`n", "`n"
        $froms = @($t -split "`n" | Where-Object { $_ -match '^\s*FROM\s' })
        if (-not $froms) { throw "$p names no FROM" }
        foreach ($f in $froms) {
            if ($f -notmatch '^\s*FROM\s+(--platform=\S+\s+)?mcr\.microsoft\.com/[a-z0-9._/-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}(\s|$)') { throw "$p`: '$($f.Trim())' is not a Microsoft image pinned by @sha256 - nothing is built from it" }
        }
        if ($script:Images[$repo].os -and (Remove-SitOsUpdateLayer $t) -eq $t) { throw "$p carries no canonical OS-update layer directly after its final FROM - nothing is built from it" }
    }
    Get-SitReleaseBaseDigests $Texts
}
function Get-SitCodeReleasePlan {
    <# Which resources run an image that is NOT the release commit's (pure). -Res: name -> @{ Kind; Image; Tags }; -Commit: the
       signed archive's COMMIT. A resource runs the release's image when its image is in this install's own registry and its
       tag's commit (an image patch's '-p<time>' kept) is the release commit. One of our repositories in another registry =
       Refused (only the installer moves it). Repositories this job does not build (its own sit-imagepatch) are left out.
       -> Due: [ { Repo; Tag (the commit, 12); Users } ], Already: the names on the commit, Refused: lines #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Res, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$AcrHost)
    $c = "$Commit".Trim().ToLowerInvariant()
    if ($c -notmatch '^[0-9a-f]{7,40}$') { throw "the release names no valid commit ('$Commit')" }
    $tag = $c.Substring(0, [math]::Min(12, $c.Length))
    $due = [ordered]@{}; $already = [System.Collections.Generic.List[string]]::new(); $refused = [System.Collections.Generic.List[string]]::new()
    foreach ($n in @($Res.Keys)) {
        $img = try { Split-SitImage "$($Res[$n].Image)" } catch { $null }
        if (-not $img) { $refused.Add("$n runs '$($Res[$n].Image)', not <registry>/<repo>:<tag>"); continue }
        if (-not $script:ImageDockerfiles.Contains($img.Repo)) { continue }
        if ($img.Registry -ne $AcrHost) { $refused.Add("$n runs $($Res[$n].Image), not this install's registry $AcrHost - only the installer moves it"); continue }
        $rc = (Get-SitPayloadCommit $img.Tag).ToLowerInvariant()
        if ($rc -match '^[0-9a-f]{7,40}$' -and ($c.StartsWith($rc) -or $rc.StartsWith($tag))) { $already.Add($n); continue }
        if (-not $due.Contains($img.Repo)) { $due[$img.Repo] = [System.Collections.Generic.List[string]]::new() }
        $due[$img.Repo].Add($n)
    }
    [pscustomobject]@{ Due = @(foreach ($r in $due.Keys) { [pscustomobject]@{ Repo = $r; Tag = $tag; Users = @($due[$r]) } }); Already = @($already); Refused = @($refused); Tag = $tag }
}
function New-SitCodeSwapEnv([string]$Kind, [string]$Version, [string]$Commit, [datetime]$NowUtc = [datetime]::UtcNow) {
    # the release's version in the template env a deploy writes (pure): the portal's SIT_VERSION / SIT_COMMIT / SIT_RELEASED_UTC
    # (deploy/Deploy-SitWeb.ps1), a job's SIT_PRODUCT_VERSION (Deploy-SitCloudJobs.ps1). Only names the resource already has are
    # changed (Set-SitTemplateEnv), never added, never a secret
    if ($Kind -eq 'containerApps') { return [ordered]@{ SIT_VERSION = $Version; SIT_COMMIT = $Commit; SIT_RELEASED_UTC = $NowUtc.ToUniversalTime().ToString('o') } }
    [ordered]@{ SIT_PRODUCT_VERSION = $Version }
}
function Set-SitTemplateEnv([System.Collections.IDictionary]$Container, [System.Collections.IDictionary]$SetEnv) {
    # sets the VALUE of env entries the container already has with a plain value (pure over the hashtable) - never a new name,
    # never an entry with a secretRef. -> 'NAME: old -> new' per change
    $out = [System.Collections.Generic.List[string]]::new()
    if (-not $SetEnv -or -not $Container) { return @($out) }
    foreach ($e in @($Container['env'] | Where-Object { $_ -is [System.Collections.IDictionary] })) {
        $nm = "$($e['name'])"
        if (-not $SetEnv.Contains($nm) -or ($e.Contains('secretRef') -and "$($e['secretRef'])")) { continue }
        if ("$($e['value'])" -cne "$($SetEnv[$nm])") { $out.Add("$nm`: $($e['value']) -> $($SetEnv[$nm])"); $e['value'] = "$($SetEnv[$nm])" }
    }
    @($out)
}
function Get-SitTemplateEnvValues($Resource, [string[]]$Names) {
    # the plain env values a resource's first container has for -Names, as read (pure) -> ordered name -> value
    $o = [ordered]@{}
    $c = @($Resource.properties.template.containers | Where-Object { $_ })
    if (-not $c) { return $o }
    foreach ($e in @($c[0].env | Where-Object { $_ })) { if ("$($e.name)" -in $Names -and -not "$($e.secretRef)") { $o["$($e.name)"] = "$($e.value)" } }
    $o
}
function ConvertTo-SitPrevEnvTag([System.Collections.IDictionary]$Values) {
    # the env values before a code release's swap, on the resource's sit-patch-prevenv tag (pure): 'NAME=value;...' - the rollback
    # puts them back. A value with ';' or '=' or over the 256 characters of a tag is refused (nothing written)
    $s = @(foreach ($k in $Values.Keys) { $v = "$($Values[$k])"; if ($v -match '[;=]') { throw "the env value of $k holds ';' or '=' - not kept on a tag" }; "$k=$v" }) -join ';'
    if ($s.Length -gt 256) { throw 'the env values before the swap do not fit on one tag - nothing written' }
    $s
}
function ConvertFrom-SitPrevEnvTag([AllowEmptyString()][AllowNull()][string]$Tag) {
    # sit-patch-prevenv -> ordered name -> value; $null when there is none (an image patch, or a resource that had no such env)
    if (-not "$Tag".Trim()) { return $null }
    $o = [ordered]@{}
    foreach ($p in ("$Tag" -split ';')) { if ($p -match '^(SIT_[A-Z0-9_]{1,40})=(.*)$') { $o[$Matches[1]] = $Matches[2] } }
    if ($o.Count) { $o } else { $null }
}
function Get-SitCodeReplayVerdict {
    <# The replay rule for a CODE release wake (pure; framework UPDATE-1.2): -> @{ Go; Done; Why }
         refuse  a signed sequence LOWER than the last release this install's image patch recorded (a replay)
         done    the same release already released or rolled back here (its record is written again)
         go      anything else (nothing recorded, a newer release, the same one again after 'failed' / 'running') #>
    param([string]$LastTaskId = '', [long]$LastSequence = 0, [string]$LastState = '', [Parameter(Mandatory)]$Wake)
    if ($LastSequence -gt 0 -and [long]$Wake.Sequence -lt $LastSequence) { return @{ Go = $false; Done = $false; Why = "signed sequence $($Wake.Sequence) is lower than the last applied $LastSequence (a replay)" } }
    if ($LastTaskId -and $LastTaskId -eq "$($Wake.TaskId)" -and $LastState -in 'released', 'rolledback') { return @{ Go = $false; Done = $true; Why = "the code release $($Wake.Version) is already $LastState on this install" } }
    @{ Go = $true; Done = $false; Why = $(if ($LastTaskId -eq "$($Wake.TaskId)") { "the code release $($Wake.Version) again (last $LastState)" } else { 'a newer release than the last one recorded' }) }
}
function Copy-SitCodeTree([string]$From, [string]$To) {
    # every file under -From (hidden ones too) at the same relative paths under -To (the build context; no robocopy - Linux)
    New-Item -ItemType Directory -Force -Path $To | Out-Null
    foreach ($f in @(Get-ChildItem -LiteralPath $From -Recurse -File -Force)) {
        $t = Join-Path $To ([IO.Path]::GetRelativePath($From, $f.FullName))
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $t) | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $t
    }
}
function New-SitCodeBuildContext {
    <# The build context of one image family FROM SOURCE (file copies only; tested with a folder). -RepoDir: the signed release's
       cloud part repo/ folder. 'jobs' (sit-jobs + sit-pkgrun, deploy/Deploy-SitCloudJobs.ps1's context): src/ScheduleIT.Common,
       src/ScheduleIT, cloud/runner, cloud/jobs, Dockerfile (= cloud/Dockerfile), Dockerfile.pkgrun, deploy/sit-identity-rights.json,
       VERSION. 'web' (deploy/Deploy-SitWeb.ps1's): the web/ folder (no bin / obj) + what the deploy adds before its build -
       wwwroot/install/Install-SitAgent.ps1, the What's new index (every card; this release's must be there) and the customer
       docs the package ships (FEATURES, RELEASENOTES). A missing input = a throw (nothing is built). -> -OutDir #>
    param([Parameter(Mandatory)][string]$RepoDir, [Parameter(Mandatory)][ValidateSet('jobs', 'web')][string]$Family, [Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][string]$Version)
    $need = { param($rel) $f = Join-Path $RepoDir $rel; if (-not (Test-Path -LiteralPath $f)) { throw "the release has no $rel - nothing is built" }; $f }
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    if ($Family -eq 'jobs') {
        foreach ($d in 'src/ScheduleIT.Common', 'src/ScheduleIT', 'cloud/runner', 'cloud/jobs') { Copy-SitCodeTree -From (& $need $d) -To (Join-Path $OutDir $d) }
        Copy-Item -LiteralPath (& $need 'cloud/Dockerfile') -Destination (Join-Path $OutDir 'Dockerfile')
        Copy-Item -LiteralPath (& $need 'cloud/Dockerfile.pkgrun') -Destination (Join-Path $OutDir 'Dockerfile.pkgrun')
        New-Item -ItemType Directory -Force (Join-Path $OutDir 'deploy') | Out-Null
        Copy-Item -LiteralPath (& $need 'deploy/sit-identity-rights.json') -Destination (Join-Path $OutDir 'deploy/sit-identity-rights.json')
        Copy-Item -LiteralPath (& $need 'VERSION') -Destination (Join-Path $OutDir 'VERSION')
        return $OutDir
    }
    $web = & $need 'web'
    foreach ($f in @(Get-ChildItem -LiteralPath $web -Recurse -File -Force)) {
        $rel = [IO.Path]::GetRelativePath($web, $f.FullName) -replace '\\', '/'
        if ($rel -match '(^|/)(bin|obj)/') { continue }
        $t = Join-Path $OutDir $rel; New-Item -ItemType Directory -Force (Split-Path -Parent $t) | Out-Null; Copy-Item -LiteralPath $f.FullName -Destination $t
    }
    $ww = Join-Path $OutDir 'src/wwwroot'
    New-Item -ItemType Directory -Force (Join-Path $ww 'install'), (Join-Path $ww 'whats-new'), (Join-Path $ww 'docs') | Out-Null
    Copy-Item -LiteralPath (& $need 'support/Install-SitAgent.ps1') -Destination (Join-Path $ww 'install/Install-SitAgent.ps1')
    $cards = @(foreach ($f in @(Get-ChildItem -LiteralPath (& $need 'whats-new') -Filter '*.json' -File | Sort-Object Name)) { try { Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json } catch { throw "what's new file $($f.Name) does not parse - nothing is built" } })
    if (-not @($cards | Where-Object { "$($_.version)" -eq $Version })) { throw "whats-new/$Version.json is missing in the release - nothing is built (framework WHATS-NEW-1)" }
    ConvertTo-Json -InputObject @($cards) -Depth 6 | Set-Content -LiteralPath (Join-Path $ww 'whats-new/index.json') -Encoding utf8NoBOM
    $docs = @(foreach ($d in @([ordered]@{ file = 'FEATURES.md'; title = 'Features'; src = 'docs/FEATURES.md' }, [ordered]@{ file = 'RELEASENOTES.md'; title = 'Release notes'; src = 'RELEASENOTES.md' })) {
            $f = Join-Path $RepoDir $d.src; if (Test-Path -LiteralPath $f -PathType Leaf) { Copy-Item -LiteralPath $f -Destination (Join-Path $ww "docs/$($d.file)"); [ordered]@{ file = $d.file; title = $d.title } } })
    ConvertTo-Json -InputObject @($docs) | Set-Content -LiteralPath (Join-Path $ww 'docs/index.json') -Encoding utf8NoBOM
    $OutDir
}

# ---------------------------------------------------------------- the SELF-UPDATE (1.2.31, pure, tested)
# REQUIREMENTS 1.2.31 (f), owner decision a5491fd1 (2026-12-07, the ONE new right: Container Apps Jobs Contributor on
# caj-sit-imagepatch itself for id-sit-imagepatch). A support session cannot redeploy this job (the Support app holds no
# Azure RBAC at an install), so a CUSTOMER install's image patch job redeploys ITSELF from the signed release it was woken
# with: after the release verified (signature with the pinned key, SHA-256, a sequence newer than the last one it took),
# it builds sit-imagepatch:<the release's commit> in its own registry from the release's own image-patch folder, GETs its
# own job and PATCHes ONLY template.containers[0].image (2025-01-01; the swap's body, New-SitImagePatchBody - 1.2.37
# SELF-UPDATE-PATCH: no environmentId, so no join/action right), reads back trigger / scale rule / identity / timeout
# field by field and PATCHes the saved template back on any difference. One self-update per release
# sequence: the marker is the tag sit-patch-self on caj-sit-updater (the release record's place - this identity holds no
# storage right, and a second new right was not asked for). The other jobs are patched on the NEXT wake, by the new image.
$script:SelfJob = 'caj-sit-imagepatch'
$script:SelfRepo = 'sit-imagepatch'
function ConvertFrom-SitSelfTag {
    # caj-sit-updater's tags -> the last self-update { Sequence; State; Commit; Prev; Why; At } or $null (pure). The tag
    # sit-patch-self = '<sequence>;<started|ok|failed|rolledback>;<commit>'. Twin: src/ScheduleIT/ScheduleIT.ImagePatch.ps1
    # ConvertFrom-SitSelfUpdateTag (the updater's copy; a test keeps them equal).
    param($Tags)
    $get = { param($k) if ($Tags -is [System.Collections.IDictionary]) { if ($Tags.Contains($k)) { "$($Tags[$k])" } } elseif ($Tags -and $Tags.PSObject.Properties[$k]) { "$($Tags.$k)" } }
    if ("$(& $get 'sit-patch-self')" -notmatch '^(\d{1,12});(started|ok|failed|rolledback);([0-9a-f]{7,40})$') { return $null }
    [pscustomobject]@{ Sequence = [long]$Matches[1]; State = $Matches[2]; Commit = $Matches[3]; Prev = "$(& $get 'sit-patch-self-prev')"; Why = "$(& $get 'sit-patch-self-why')"; At = "$(& $get 'sit-patch-self-at')" }
}
function New-SitSelfTags {
    # the marker / record of one self-update on caj-sit-updater's tags (pure; each value <= 256)
    param([Parameter(Mandatory)][long]$Sequence, [Parameter(Mandatory)][ValidateSet('started', 'ok', 'failed', 'rolledback')][string]$State, [Parameter(Mandatory)][string]$Commit,
          [AllowEmptyString()][string]$Prev = '', [AllowEmptyString()][string]$Why = '', [datetime]$NowUtc = [datetime]::UtcNow)
    $w = if ("$Why".Trim()) { "$Why".Trim() } else { '-' }
    @{ 'sit-patch-self' = "$Sequence;$State;$Commit"; 'sit-patch-self-prev' = $(if ($Prev) { $Prev } else { '-' }); 'sit-patch-self-why' = $w.Substring(0, [math]::Min(256, $w.Length))
       'sit-patch-self-at' = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}
function ConvertTo-SitCodeVersion([AllowEmptyString()][string]$Version) {
    # a version (1.2.31 or 1.2.31.1) as four parts for the comparison (1.2.31 = 1.2.31.0); $null when it is not one (pure)
    $v = "$Version".Trim()
    if ($v -notmatch '^\d{1,6}(\.\d{1,6}){2,3}$') { return $null }
    $p = @($v -split '\.'); while ($p.Count -lt 4) { $p += '0' }
    [version]($p -join '.')
}
function Get-SitSelfBaseDigest {
    <# 1.2.31 review L2 (pure): the release's deploy/image-patch/Dockerfile, as the three image Dockerfiles are checked
       (Get-SitReleaseBaseDigests): EVERY FROM pinned by @sha256, the last on mcr.microsoft.com/dotnet/sdk:10.0-noble. -> the
       base digest it builds on, or a throw that says why the self-update is refused. #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    $froms = @("$Text" -split "`r?`n" | Where-Object { $_ -match '^\s*FROM\s' })
    if (-not $froms) { throw 'deploy/image-patch/Dockerfile names no FROM' }
    foreach ($f in $froms) { if ($f -notmatch '@sha256:[0-9a-f]{64}(\s|$)') { throw "deploy/image-patch/Dockerfile: '$($f.Trim())' is not pinned by @sha256" } }
    if ($froms[-1] -notmatch '^\s*FROM\s+(--platform=\S+\s+)?mcr\.microsoft\.com/dotnet/sdk:10\.0-noble@(sha256:[0-9a-f]{64})(\s|$)') { throw "deploy/image-patch/Dockerfile: its last stage is not FROM mcr.microsoft.com/dotnet/sdk:10.0-noble@sha256:<digest> ('$($froms[-1].Trim())')" }
    $Matches[2]
}
function Get-SitPatchImageRecords {
    <# 1.2.31 review M1 (pure): what a PROVEN patch set, per image repository: the resources -Live (each marked released) ->
       records { repo; tag (the patched image's tag); base (the digest of sit-patch-base, the base it was rebuilt on);
       components } for New-SitImageRecord. A resource whose base tag is not a pinned digest gives a record without a base
       (its components are then left out of the heartbeat, never reported on an older base). #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Res, [string[]]$Live = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $by = [ordered]@{}
    foreach ($n in @($Live)) {
        $img = try { Split-SitImage "$($Res[$n].Image)" } catch { $null }
        if (-not $img) { continue }
        $base = if ("$($Res[$n].Tags['sit-patch-base'])" -match '@(sha256:[0-9a-f]{64})$') { $Matches[1] } else { '' }
        $k = "$($img.Repo)|$($img.Tag)|$base"
        if (-not $by.Contains($k)) { $by[$k] = @{ Repo = $img.Repo; Tag = $img.Tag; Base = $base; Components = [System.Collections.Generic.List[string]]::new() } }
        $by[$k].Components.Add($n)
    }
    foreach ($v in $by.Values) { New-SitImageRecord -Repo $v.Repo -Tag $v.Tag -Base $v.Base -Components @($v.Components) -By 'imagepatch' -NowUtc $NowUtc }
}
function Get-SitSelfUpdatePlan {
    <# Is a self-update due for this verified release? (pure) -Commit: the signed archive's COMMIT; -OwnImage: what the job
       runs now (its own GET); -WakeSequence: the release's signed sequence; -Marker: ConvertFrom-SitSelfTag; -HasFiles: the
       release carries deploy/image-patch/Dockerfile + Invoke-SitImagePatch.ps1 and src/ScheduleIT.Common.
       -ReleaseVersion: the signed release's version; -OwnVersion: the VERSION baked into this job's image (1.2.31 review L1:
       a replay of an OLDER signed release with a fresh, unsigned 'at' is refused - older or equal is never taken; an image
       without a baked VERSION, built before 1.2.31, is judged by the commit and the marker as before).
       -> @{ Due; Why; Tag (the new image tag = the commit's first 12); Image; PrevTag } #>
    param([AllowEmptyString()][string]$Commit = '', [AllowEmptyString()][string]$OwnImage = '', [Parameter(Mandatory)][string]$AcrHost, [long]$WakeSequence = 0, $Marker, [bool]$HasFiles = $true,
          [AllowEmptyString()][string]$ReleaseVersion = '', [AllowEmptyString()][string]$OwnVersion = '')
    $c = "$Commit".Trim().ToLowerInvariant()
    $no = { param($w) @{ Due = $false; Why = $w; Tag = ''; Image = ''; PrevTag = '' } }
    if ($c -notmatch '^[0-9a-f]{7,40}$') { return (& $no "the release names no valid commit ('$Commit')") }
    if (-not $HasFiles) { return (& $no 'the release carries no image patch folder (deploy/image-patch, src/ScheduleIT.Common)') }
    $rv = ConvertTo-SitCodeVersion $ReleaseVersion; $ov = ConvertTo-SitCodeVersion $OwnVersion
    if ("$ReleaseVersion" -and -not $rv) { return (& $no "the release's version '$ReleaseVersion' is not a version - refused") }
    if ($rv -and $ov -and $rv -le $ov) { return (& $no "the signed release $ReleaseVersion is not newer than the code this job runs ($OwnVersion) - refused (a replay of an older release)") }
    $own = try { Split-SitImage $OwnImage } catch { $null }
    if (-not $own) { return (& $no "this job's own image could not be read ('$OwnImage')") }
    if ($own.Registry -ne $AcrHost -or $own.Repo -ne $script:SelfRepo) { return (& $no "this job runs $OwnImage, not $AcrHost/$($script:SelfRepo) - only the installer moves it") }
    $tag = $c.Substring(0, [math]::Min(12, $c.Length))
    $have = "$($own.Tag)".ToLowerInvariant()
    if ($have -match '^[0-9a-f]{7,40}$' -and ($c.StartsWith($have) -or $have.StartsWith($tag))) { return (& $no "this job already runs the release's code ($($own.Tag))") }
    if ($Marker -and [long]$Marker.Sequence -ge $WakeSequence) { return (& $no "release sequence $WakeSequence was already taken for a self-update (last: sequence $($Marker.Sequence), $($Marker.State)) - one self-update per release sequence") }
    @{ Due = $true; Why = "this job runs $($own.Tag), the signed release (sequence $WakeSequence) carries $tag"; Tag = $tag; Image = "$AcrHost/$($script:SelfRepo):$tag"; PrevTag = "$($own.Tag)" }
}
function New-SitImagePatchBody {
    <# The PATCH body of an image swap (pure) - the ONE body every image change of this job sends: the swap of the other jobs
       and the app (Set-Image), their rollback, and the self-update of caj-sit-imagepatch itself (SELF-UPDATE-PATCH, 1.2.37).
       properties.template as read with ONLY containers[0].image changed (revisionSuffix left out: a repeated suffix is
       refused, the platform names the new revision). Never location, identity, environmentId, workloadProfileName or the
       configuration's secrets / registries / trigger: a PATCH leaves what it does not carry, and a body with environmentId
       would need managedEnvironments/join/action, which id-sit-imagepatch does not hold (the 2026-12-09 HTTP 403 of every
       customer's self-update, when it was a full PUT). -Tags: the whole tag set to write (left out when not given).
       -Configuration: only the run-limit part of New-SitRunLimitPatch (left out when not given). #>
    param([Parameter(Mandatory)]$Resource, [Parameter(Mandatory)][string]$Image, [System.Collections.IDictionary]$Tags, [System.Collections.IDictionary]$Configuration, [string]$Name = 'the resource',
          # RING0-REAL-IMAGES-1 (c) (1.2.48): a code release's version in the env the resource already has (New-SitCodeSwapEnv; the
          # rollback's: the values before, sit-patch-prevenv) - Set-SitTemplateEnv, never a new name or a secret
          [System.Collections.IDictionary]$SetEnv)
    $tpl = if ($Resource.properties) { $Resource.properties.template }
    if (-not $tpl) { throw "$Name has no template - nothing written" }
    $t = $tpl | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
    $t.containers = @($t.containers | Where-Object { $null -ne $_ })   # one container may come as one object
    if (@($t.containers).Count -ne 1) { throw "$Name has $(@($t.containers).Count) containers - expected 1" }
    $t.containers[0].image = $Image
    if ($SetEnv) { $null = Set-SitTemplateEnv -Container $t.containers[0] -SetEnv $SetEnv }
    # the customer trust layer (CUSTOMER-TRUST-LAYER-1 v4 point 5; lane l40a) is in the template as read - its secret volume,
    # the mount and the TEMPLATE env go out unchanged with it, its Key Vault reference / value stays in the configuration (never
    # sent). On the init-container route the helper's init container runs the app's OWN image: it is patched with it (ScheduleIT
    # uses the env route today - no container calls a native-libssl tool - so this keeps the rule for any later one)
    foreach ($ic in @($t['initContainers'] | Where-Object { $_ -is [System.Collections.IDictionary] -and "$($_['name'])" -eq 'customer-trust-init' })) { $ic['image'] = $Image }
    $t.Remove('revisionSuffix')
    $props = @{ template = $t }
    if ($Configuration) { $props.configuration = $Configuration }
    $b = @{ properties = $props }
    if ($null -ne $Tags) { $b.tags = $Tags }
    $b
}
function Get-SitFlatJson {
    # an object as path -> text (pure): the read-back compares definitions field by field. Nulls and empty lists are left out.
    param($Value, [string]$Path = '')
    $o = [ordered]@{}
    if ($null -eq $Value) { return $o }
    if ($Value -is [string] -or $Value -is [ValueType]) { $o[$Path] = "$Value"; return $o }
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in @($Value.Keys | Sort-Object)) { $s = Get-SitFlatJson $Value[$k] $(if ($Path) { "$Path.$k" } else { "$k" }); foreach ($x in $s.Keys) { $o[$x] = $s[$x] } }; return $o }
    if ($Value -is [pscustomobject]) { foreach ($pp in @($Value.PSObject.Properties | Sort-Object Name)) { $s = Get-SitFlatJson $pp.Value $(if ($Path) { "$Path.$($pp.Name)" } else { $pp.Name }); foreach ($x in $s.Keys) { $o[$x] = $s[$x] } }; return $o }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) { $i = 0; foreach ($e in $Value) { $s = Get-SitFlatJson $e "$Path[$i]"; foreach ($x in $s.Keys) { $o[$x] = $s[$x] }; $i++ }; return $o }
    $o[$Path] = "$Value"
    $o
}
function Compare-SitSelfJob {
    <# The field-by-field read-back of the self-update (pure): the trigger (type, its config, the scale rule with its
       identity), the identity, the timeouts, the registries, the environment and the whole template but the image must be
       what was saved; the image must be the new one. -> the differences ('path: saved x, now y'); none = in step. #>
    param([Parameter(Mandatory)]$Saved, [Parameter(Mandatory)]$Now, [Parameter(Mandatory)][string]$Image)
    $roots = 'properties.configuration.triggerType', 'properties.configuration.eventTriggerConfig', 'properties.configuration.manualTriggerConfig',
        'properties.configuration.scheduleTriggerConfig', 'properties.configuration.replicaTimeout', 'properties.configuration.replicaRetryLimit',
        'properties.configuration.registries', 'properties.environmentId', 'properties.workloadProfileName', 'identity.type', 'identity.userAssignedIdentities', 'properties.template'
    $pick = { param($flat) $r = [ordered]@{}; foreach ($k in $flat.Keys) { if (@($roots | Where-Object { $k -eq $_ -or $k.StartsWith("$_.") -or $k.StartsWith("$_[") }).Count -and $k -ne 'properties.template.containers[0].image' -and $k -notmatch '\.(principalId|clientId)$' -and $k -ne 'properties.template.revisionSuffix') { $r[$k] = $flat[$k] } }; $r }
    $a = & $pick (Get-SitFlatJson ($Saved | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable)); $b = & $pick (Get-SitFlatJson ($Now | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable))
    $d = [System.Collections.Generic.List[string]]::new()
    foreach ($k in @(@($a.Keys) + @($b.Keys) | Sort-Object -Unique)) { if ("$($a[$k])" -cne "$($b[$k])") { $d.Add("$k`: saved '$($a[$k])', now '$($b[$k])'") } }
    $img = "$($Now.properties.template.containers[0].image)"
    if ($img -ne $Image) { $d.Add("properties.template.containers[0].image: expected '$Image', now '$img'") }
    @($d)
}
function Get-SitSelfKeep {
    # the images of THIS job the clean-up keeps (pure). 1.2.33 (IMAGE-PRUNE, owner FINAL 2026-11-16 "we agreed NOT to keep 1
    # previous, only the current"; rollback = roll forward): ONLY what it runs now (its own GET; only when that GET failed the
    # deployed SIT_SELF_IMAGE) - never the image before the last self-update (1.2.31 kept N and N-1). A PENDING self-update
    # image (built, its PATCH not yet read back: -PendingTag) is kept apart by Get-SitSelfPending, never deleted under it.
    param([AllowEmptyString()][string]$OwnImage = '', [AllowEmptyString()][string]$EnvSelf = '', [Parameter(Mandatory)][string]$AcrHost)
    $k = [System.Collections.Generic.List[string]]::new()
    if ($OwnImage) { $k.Add($OwnImage) } elseif ($EnvSelf) { $k.Add($EnvSelf) }
    @($k | Select-Object -Unique)
}
function Get-SitSelfPending {
    # a PENDING self-update image (pure): the marker says a self-update STARTED (its image built or being built, its PATCH not
    # read back) for another tag than the one this job runs -> that image, else none. Kept by the clean-up when it exists,
    # never a reason to keep nothing (it may never have been built: the next self-update writes a new marker).
    param($Marker, [AllowEmptyString()][string]$OwnImage = '', [Parameter(Mandatory)][string]$AcrHost)
    if (-not $Marker -or "$($Marker.State)" -ne 'started' -or "$($Marker.Commit)" -notmatch '^[0-9a-f]{7,40}$') { return @() }
    $img = "$AcrHost/$($script:SelfRepo):$($Marker.Commit)"
    if ($img -eq $OwnImage) { return @() }
    @($img)
}

function Start-SitHardStop {
    <# Framework JOB-RUN-LIMIT §12.24 (1.2.21 review F2 M3): this job runs WITHOUT the runner's watchdog, and its replica
       limit is Azure's 7 days (604800 s), so a hung run would block every later security patch (maxExecutions 1) for up to
       7 days. Its own hard stop: a .NET System.Threading.Timer whose callback is compiled C# (Add-Type) - it fires on a
       thread-pool thread, which is a BACKGROUND thread, so it never holds open a process that ends on its own (the 1.2.21
       gate found that a PowerShell runspace watchdog did: an `exit 0` waited for it). At -At it writes one line and ends
       the process with Environment.Exit(-Code). Returns { Timer } - .Timer.Dispose() cancels it (used by the tests only). #>
    param([Parameter(Mandatory)][datetime]$At, [string]$Why = 'the run outlasted its time', [int]$Code = 1)
    if (-not ('SitHardStop' -as [type])) {
        Add-Type -TypeDefinition @"
public static class SitHardStop {
    public static System.Threading.Timer Arm(long dueMs, string why, int code) {
        return new System.Threading.Timer(_ => {
            System.Console.Out.WriteLine("[" + System.DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss") + "] [ERROR] HARD STOP: " + why + " - the process ends now (exit " + code + ")");
            System.Console.Out.Flush();
            System.Environment.Exit(code);
        }, null, dueMs, System.Threading.Timeout.Infinite);
    }
}
"@
    }
    $ms = [long][Math]::Max(0, ($At.ToUniversalTime() - [datetime]::UtcNow).TotalMilliseconds)
    [pscustomobject]@{ Timer = [SitHardStop]::Arm($ms, $Why, $Code) }
}
# CVE-TASK-CLOSE-ON-RESCAN-1 (1.2.46): the close rules ABOVE the -Library return, so the Pester suite loads them (Invoke-Inv / Say are
# resolved at call time)
function Test-SitScanOwnedTask($Task) {
    # CVE-TASK-CLOSE-ON-RESCAN-1 (1.2.46, Invardia 2026-12-10): a task Invardia's image scan opened (source
    # agent:security:image-scan*) is closed by that scan on a clean rescan of the running digest (0 High / 0 Critical),
    # never by this job - "already on the newest base" or our own proof is not a scan (PIM / SI / EPS closed CVE tasks
    # falsely that way). Pure.
    "$(if ($Task) { $Task.source })" -like 'agent:security:image-scan*'
}
function Test-SitScanOwnsCloseAnswer([int]$Status, $Body) {
    # the back office's guard (Invardia 1.0.1756): a 'done' close of an image-scan task answers 409 { error: 'scanOwnsClose' }. Pure.
    $Status -eq 409 -and "$(if ($Body) { $Body.error })" -eq 'scanOwnsClose'
}
# IMAGEPATCH-MERGEFWD-ONCE (1.2.48, lane l48h; live 2026-12-12: the scan-owned task 64b77274 stayed claimed after its release, so
# every 15-min wake closed it again AND opened a new merge-forward board task - 40d172f6, 6f6eb8e3). The job keeps the task ids
# whose merge-forward it opened on caj-sit-updater's tag sit-patch-mergefwd (it holds no storage right; the newest 3, comma-joined,
# <= 256 characters): a merge-forward opens ONCE per task, never again - also after that board task was closed.
$script:MergeFwdTagName = 'sit-patch-mergefwd'
function Test-SitMergeForwardOpened([AllowEmptyString()][AllowNull()][string]$Tag, [string]$TaskId) {
    # pure: was the merge-forward of -TaskId opened already (the tag lists it)?
    [bool]("$TaskId" -and @("$Tag" -split ',' | Where-Object { $_ -ceq "$TaskId" }).Count)
}
function Add-SitMergeForwardTag([AllowEmptyString()][AllowNull()][string]$Tag, [string]$TaskId) {
    # pure: the tag with -TaskId added (the newest last, at most 3 ids, the value at most 256 characters)
    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @("$Tag" -split ',' | Where-Object { $_ -and $_ -cne "$TaskId" -and (Test-SitTaskId $_) })) { $ids.Add($x) }
    if (Test-SitTaskId "$TaskId") { $ids.Add("$TaskId") }
    while ($ids.Count -gt 3 -or ($ids -join ',').Length -gt 256) { $ids.RemoveAt(0) }
    $ids -join ','
}
function Get-SitDoneTaskAction {
    <# IMAGEPATCH-MERGEFWD-ONCE (pure): a task this job finished earlier (its resources say released / rolledback) that is still on
       the board as ours. -> @{ Close (send the close again); MergeForward (Open-SitMergeForward: once per task); Note (the one
       note of a scan-owned task, Send-SitScanTaskNote: once per task) }
         (a) a scan-owned task (CVE-TASK-CLOSE-ON-RESCAN-1: only Invardia closes it, on a clean rescan): NO close, NO
             merge-forward, the one note;
         (c) any other task: closed again (its close did not go through), the merge-forward of a released one (once). #>
    param([Parameter(Mandatory)][ValidateSet('released', 'rolledback')][string]$How, [bool]$ScanOwned)
    if ($ScanOwned) { return @{ Close = $false; MergeForward = $false; Note = $true } }
    @{ Close = $true; MergeForward = ($How -eq 'released'); Note = $false }
}
function ConvertTo-SitScanTaskNote([AllowEmptyString()][AllowNull()][string]$Evidence, [switch]$Released) {
    # Pure (IMAGEPATCH-MERGEFWD-ONCE, Invardia 2026-12-12): the ONE note on a scan-owned task - one line of 3-500 characters that
    # starts "waiting for rebuild of " (released: the rebuilt images wait for Invardia's rescan) or "Not fixable image-only: "
    $w = ("$Evidence" -replace '[\r\n\t]+', ' ' -replace '\s{2,}', ' ').Trim()
    if (-not $Released) { return (ConvertTo-SitNotFixableNote $w) }
    $n = "waiting for rebuild of the released images to be rescanned by Invardia: $(if ($w) { $w } else { 'rebuilt and proven by caj-sit-imagepatch' })"
    if ($n.Length -gt 500) { $n = $n.Substring(0, 497).TrimEnd() + '...' }
    $n
}
function Close-Task([string]$Id, [string]$Evidence, [switch]$Cancelled) {
    # a customer install has no Invardia board: the outcome is this line + the resources' tags (the updater audits them)
    if ($script:Mode -eq 'customer') { Say "OUTCOME $Id$(if ($Cancelled) { ' (not released)' }): $Evidence"; return }
    # CVE-TASK-CLOSE-ON-RESCAN-1 (Invardia 2026-12-10, rule restated 2026-12-12 - IMAGEPATCH-MERGEFWD-ONCE): an image-scan task is
    # closed ONLY by Invardia (a clean rescan, the fixed image proven) - this job NEVER sends its close, done or cancelled; the
    # outcome is said and written ONCE as the task's note (Send-SitScanTaskNote), the claim stays
    if ((Test-SitScanOwnedTask $script:CurrentTask) -and "$($script:CurrentTask.taskId)" -eq $Id) {
        Say "OUTCOME $Id (the claim stays - Invardia's image scan closes it on a clean rescan of the running digest): $Evidence"
        $null = Send-SitScanTaskNote $Id (ConvertTo-SitScanTaskNote $Evidence -Released:(-not $Cancelled)); return
    }
    $b = [ordered]@{ evidence = (Get-SitCheckEvidence $Evidence); holder = $script:Holder }; if ($Cancelled) { $b.cancelled = $true }
    $r = Invoke-Inv POST "/api/tasks/$Id/close" $b
    # (b) a 409 scanOwnsClose (a scan-owned task this run did not know as such): the same - one note, never a retry of the close
    if (Test-SitScanOwnsCloseAnswer $r.Status $r.Body) {
        Say "task $Id stays claimed: Invardia's image scan owns its close (409 scanOwnsClose) - not retried as a failure; outcome: $Evidence"
        $null = Send-SitScanTaskNote $Id (ConvertTo-SitScanTaskNote $Evidence -Released:(-not $Cancelled)); return
    }
    if ($r.Status -ge 300) { throw "close $Id -> HTTP $($r.Status)" }
    Say "task $Id closed$(if ($Cancelled) { ' (cancelled)' }): $Evidence"
}
$script:ScanNoteTagName = 'sit-patch-scannote'
function Send-SitScanTaskNote([string]$TaskId, [string]$Line) {
    # IMAGEPATCH-MERGEFWD-ONCE (Invardia 2026-12-12): the ONE note of a scan-owned task (Send-SitNotFixableNote -Line), written
    # once: caj-sit-updater's tag sit-patch-scannote keeps the task ids already noted (the newest 3; this job holds no storage
    # right). A task listed there gets no call at all. -> added | present | recorded | refused | skipped
    if ($script:Mode -eq 'customer') { return 'skipped' }
    $u = try { Get-Resource 'jobs' 'caj-sit-updater' } catch { $null }
    $have = if ($u -and $u.tags -and $u.tags.PSObject.Properties[$script:ScanNoteTagName]) { "$($u.tags.($script:ScanNoteTagName))" } else { '' }
    if (Test-SitMergeForwardOpened $have $TaskId) { return 'recorded' }
    $o = Send-SitNotFixableNote -TaskId $TaskId -Why '' -Line $Line
    if ($o -in 'added', 'present' -and $u) {
        try { $img = "$($u.properties.template.containers[0].image)"; Set-Image 'jobs' 'caj-sit-updater' $img @{ $script:ScanNoteTagName = (Add-SitMergeForwardTag $have $TaskId) } $img }
        catch { Say "the note of task $TaskId is on the task, but not recorded on caj-sit-updater: $((("$($_.Exception.Message)") -split "`n")[0])" }
    }
    $o
}
# IMAGEPATCH-NOTFIXABLE-NOTE (1.2.47, Invardia 2026-12-10; route live in Invardia 1.0.1763): the "not fixable image-only" outcome of
# a scan-owned task is written ON the task as one note line (POST /api/tasks/<id>/note { note }; caller rules as close), so
# Invardia's stall detector holds the task instead of calling it stalled. Above the -Library return: the Pester suite loads it.
function ConvertTo-SitNotFixableNote([AllowEmptyString()][AllowNull()][string]$Why) {
    # Pure. ONE line that STARTS "Not fixable image-only: ", 3-500 characters (Invardia's field rule); the same why gives the
    # same line (the route dedupes it: added:false), so no time or run id goes in it
    $w = ("$Why" -replace '[\r\n\t]+', ' ' -replace '\s{2,}', ' ').Trim()
    if (-not $w) { $w = 'every running image is already on the newest base and no Ubuntu security update is pending' }
    $n = "Not fixable image-only: $w"
    if ($n.Length -gt 500) { $n = $n.Substring(0, 497).TrimEnd() + '...' }
    $n
}
function Send-SitNotFixableNote([string]$TaskId, [AllowEmptyString()][string]$Why, [AllowEmptyString()][string]$Line = '') {
    # -Line (IMAGEPATCH-MERGEFWD-ONCE, 1.2.48): a ready note (ConvertTo-SitScanTaskNote: "waiting for rebuild of ..." or "Not fixable
    # image-only: ..."), sent as it is; any other text is made a not-fixable line
    # once per task: the route keeps one copy of a line (a repeat answers 200 added:false = it is there). Never a failure: a
    # refusal (409 closed / tooManyNotes / evidenceFull, 429 tooManyRequests, 422 fields) or a thrown call is ONE log line and
    # the run goes on as before. -> the outcome word (tests): added | present | refused | skipped
    if ($script:Mode -eq 'customer') { Say "not-fixable note: a customer install has no Invardia board - the outcome is this log line"; return 'skipped' }
    if (-not (Test-SitTaskId $TaskId)) { Say "not-fixable note not posted: '$TaskId' is not a task id"; return 'skipped' }
    $note = if ("$Line" -match '^(Not fixable image-only: |waiting for rebuild of )' -and "$Line".Length -le 500 -and "$Line" -notmatch "[`r`n]") { "$Line" } elseif ("$Line".Trim()) { ConvertTo-SitNotFixableNote $Line } else { ConvertTo-SitNotFixableNote $Why }
    $r = $null; $callErr = ''
    try { $r = Invoke-Inv POST "/api/tasks/$TaskId/note" ([ordered]@{ note = $note }) } catch { $callErr = (("$($_.Exception.Message)") -split "`n")[0] }
    if ($callErr -or -not $r) { Say "not-fixable note not posted on task $TaskId (the call failed: $(if ($callErr) { $callErr } else { 'no answer' })) - the next wake tries again"; return 'refused' }
    $st = [int]$r.Status
    $err = "$(if ($r.Body -and $r.Body.PSObject.Properties['error']) { $r.Body.error })"
    if ($st -eq 200 -or $st -eq 201) {
        $added = -not ($r.Body -and $r.Body.PSObject.Properties['added'] -and $r.Body.added -eq $false)
        if ($added) { Say "not-fixable note posted on task $TaskId (Invardia holds the task, not stalled): $note"; return 'added' }
        Say "not-fixable note already on task $TaskId (added:false) - nothing more to post"; return 'present'
    }
    $why = switch ($st) {
        409 { "409 $(if ($err) { $err } else { 'refused' }) (closed, 20 notes, or the evidence is full) - not posted again for this answer" }
        429 { '429 tooManyRequests (10 a minute) - the next wake posts it' }
        422 { "422 $(if ($err) { $err } else { 'the note was refused as invalid' }) - the line: $note" }
        default { "HTTP $st$(if ($err) { " $err" }) - the next wake tries again" }
    }
    Say "not-fixable note not posted on task $TaskId`: $why"
    'refused'
}
function Open-SitMergeForward([string]$TaskId, [string]$Summary) {
    # IMAGEPATCH-MERGEFWD-ONCE: the merge-forward board task of -TaskId, ONCE - opened only when caj-sit-updater's sit-patch-mergefwd
    # does not list the task yet, then recorded there. A record that cannot be read = not opened now (said; the next wake tries);
    # one that cannot be written after the open = said (the board's dedupe key still catches a repeat while that task is open)
    if ($script:Mode -eq 'customer') { return }
    # (c) never for a scan-owned task (Invardia 2026-12-12): Invardia closes it after its rescan; nothing is merged forward for it
    if ((Test-SitScanOwnedTask $script:CurrentTask) -and "$($script:CurrentTask.taskId)" -eq $TaskId) { return }
    if ('caj-sit-updater' -notin $jobNames) { Say "merge-forward of task $TaskId not opened: caj-sit-updater is not in this job's scope (its record lives there)"; return }
    $u = try { Get-Resource 'jobs' 'caj-sit-updater' } catch { Say "merge-forward of task $TaskId not opened now: its record could not be read ($((("$($_.Exception.Message)") -split "`n")[0])) - the next wake"; return }
    $have = if ($u.tags -and $u.tags.PSObject.Properties[$script:MergeFwdTagName]) { "$($u.tags.($script:MergeFwdTagName))" } else { '' }
    if (Test-SitMergeForwardOpened $have $TaskId) { return }
    Open-Task "scheduleit image-patch merge forward (task $TaskId)" "Merge forward into the repo: the Dockerfile digests (cloud/Dockerfile, web/Dockerfile, deploy/image-patch/Dockerfile) + VERSION + RELEASENOTES for: $Summary" "image-patch-merge-forward:scheduleit:$TaskId"
    try { $img = "$($u.properties.template.containers[0].image)"; Set-Image 'jobs' 'caj-sit-updater' $img @{ $script:MergeFwdTagName = (Add-SitMergeForwardTag $have $TaskId) } $img }
    catch { Say "merge-forward of task $TaskId opened, but not recorded on caj-sit-updater: $((("$($_.Exception.Message)") -split "`n")[0])" }
}
if ($Library) { return }

# ---------------------------------------------------------------- the run
Import-Module '/app/ScheduleIT.Common/ScheduleIT.Common.psm1' -Force
$started = [datetime]::UtcNow
# the run's time: 3480 s, as when the replica was killed at 3600 s. Since JOB-RUN-LIMIT the replica may run 604800 s
# (Deploy-SitImagePatchJob.ps1), so the run ends ITSELF: the hard stop below at $budgetEnd + 60 s (3540 s, still under the
# old 3600 s) - every step already plans within $budgetEnd; the hard stop only ends a run that hangs.
$budgetEnd = $started.AddSeconds(3480)
$hardStop = Start-SitHardStop -At $budgetEnd.AddSeconds(60) -Why "caj-sit-imagepatch ran past its time ($budgetEnd UTC + 60 s; JOB-RUN-LIMIT) - a hung run never blocks the next security patch"
$mi = @{ Kind = 'MI'; ClientId = $env:AZURE_CLIENT_ID }
$arm = 'https://management.azure.com'
$inv = $env:SIT_INVARDIA_URL ?? 'https://invardia.com'
$audience = $env:SIT_INVARDIA_AUDIENCE ?? 'api://a5a57537-c847-482b-8878-9a229cbca61b'
$rgId = $env:SIT_RG_ID; $acrName = $env:SIT_ACR; $acrHost = "$acrName.azurecr.io"; $acrId = "$rgId/providers/Microsoft.ContainerRegistry/registries/$acrName"
$jobNames = @("$env:SIT_PATCH_JOBS" -split ',' | Where-Object { $_ }); $appName = $env:SIT_PATCH_APP
$script:AcrLog = ''; $script:WebProof = ''
# internal = the vendor's install (Invardia's task + wake, as before); customer = a customer install (1.2.23): its updater's
# wake carries the signed image-only release, there is no Invardia board, task or app role - every outcome is said in this
# log and on the patched resources' sit-patch-* tags, which the updater reads, audits and reports
$script:Mode = if ("$env:SIT_PATCH_MODE" -eq 'customer') { 'customer' } else { 'internal' }
# images the clean-up must keep although this job may not patch them: SIT_PATCH_KEEP (what the out-of-scope jobs run,
# e.g. caj-sit-support at a customer; written by the deploy) and the patch job's own image (SIT_SELF_IMAGE)
$script:KeepExtra = @(@("$env:SIT_PATCH_KEEP" -split ',') + @("$env:SIT_SELF_IMAGE") | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
$script:KeepPending = @()   # a pending self-update image (Update-SitSelfKeep; kept only when it is in the registry)
$script:ReadGaps = [System.Collections.Generic.List[string]]::new()   # in-scope resources that could not be read: no image is deleted then
$script:PruneSwitch = ''   # the message's SIT_Updater_ImagePrune (customer); empty = the job's env, default on
$script:PruneReport = $null; $script:PatchVersion = ''
$script:PartialRelease = $false; $script:PartialNote = ''; $script:OsCheckState = $null; $script:OsWaitMinutes = 0; $script:OsUndecided = [System.Collections.Generic.List[string]]::new()
# the code this job runs (1.2.31 review L1): the VERSION baked into its image (deploy/image-patch/Dockerfile; Deploy-SitImagePatchJob
# and the self-update write it into the build context); '' for an image built before 1.2.31
$script:OwnVersion = $(try { $vf = Join-Path $PSScriptRoot 'VERSION'; if (Test-Path -LiteralPath $vf -PathType Leaf) { "$(Get-Content -LiteralPath $vf -TotalCount 1)".Trim() } else { '' } } catch { '' })

function Add-SitImageRecord([object[]]$Records) {
    # 1.2.31 review M1: what this job set and read back, on caj-sit-updater's tags (sit-img-<repo>), which the updater copies to
    # releases/running-images.json (the heartbeat's Update.runningImages). Never fails the patch: said loudly when not written.
    $recs = @($Records | Where-Object { $_ })
    if (-not $recs) { return }
    if ('caj-sit-updater' -notin $jobNames) { Say "image record NOT written: caj-sit-updater is not in this job's scope ($(@($recs.repo) -join ', '))"; return }
    try {
        $t = @{}; foreach ($r in $recs) { $x = ConvertTo-SitImageRecordTags $r; foreach ($k in $x.Keys) { $t[$k] = $x[$k] } }
        $u = Get-Resource 'jobs' 'caj-sit-updater'; $img = "$($u.properties.template.containers[0].image)"
        Set-Image 'jobs' 'caj-sit-updater' $img $t $img
        Say "image record written: $(@($recs | ForEach-Object { "$($_.repo):$($_.tag) on $(if ($_.base) { $_.base.Substring(0, 19) } else { 'an unknown base' }) ($(@($_.components) -join ', '))" }) -join '; ')"
    } catch { Say "image record NOT written: $((("$($_.Exception.Message)") -split "`n")[0]) - the heartbeat reports the earlier record until the next deploy or patch" }
}

function Invoke-Inv([string]$Method, [string]$Path, $Body) {
    $h = @{ Authorization = "Bearer $(Get-SitAccessToken -Resource $audience -Auth $mi)"; Accept = 'application/json' }
    $p = @{ Method = $Method; Uri = "$inv$Path"; Headers = $h; SkipHttpErrorCheck = $true; TimeoutSec = 120 }
    if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Depth 8 -Compress); $p.ContentType = 'application/json; charset=utf-8' }
    $r = Invoke-WebRequest @p
    [pscustomobject]@{ Status = [int]$r.StatusCode; Body = $(try { $c = ConvertFrom-SitContent $r.Content; if ($c) { $c | ConvertFrom-Json } } catch { $null }) }
}
function Add-ReleaseStep([string]$TaskId, [string]$Step, $AtUtc, [string]$Detail = '') {
    # INSERT only (role sit_imagepatch: no SELECT, no other table; owner decision c0921405). Never fails the patch: a
    # step that cannot be written is said in the log and shows "not recorded" on the page.
    $row = Get-SitReleaseStepRow $TaskId $Step $AtUtc $Detail
    if ($script:Mode -eq 'customer') { Say "release step: $Step $(if ($row) { $row.a.ToString('yyyy-MM-ddTHH:mm:ssZ') }) $Detail (a customer install records it on the resources' tags; the updater audits it)"; return }
    if (-not $row) { Say "release step '$Step' not recorded: no usable time ('$AtUtc')"; return }
    if (-not $env:SIT_SQL) { Say "release step '$Step' not recorded: SIT_SQL is not set"; return }
    try {
        # ONE attempt: a slow or failing SQL never eats the patch's time (review 2026-11-29: the retries could take ~3 min)
        Invoke-SitSql -NonQuery -Auth $mi -Retries 1 -Parameters $row -Query 'INSERT sit.security_releases (TaskId, Step, AtUtc, Detail) VALUES (@t, @s, @a, @d)' | Out-Null
        Say "release step recorded: $Step $($row.a.ToString('yyyy-MM-ddTHH:mm:ssZ'))"
    } catch { Say "release step '$Step' not recorded: $((("$($_.Exception.Message)") -split "`n")[0])" }
}
function Open-Task([string]$Title, [string]$Evidence, [string]$Dedupe) {
    # a customer install: never silent (NO-SILENT-ACTION-1) - an ACTION line in the job's log; the rollback / failure itself
    # is on the resources' tags, which the updater turns into an audit row and a failed run
    if ($script:Mode -eq 'customer') { Say "ACTION REQ: $Title - $Evidence"; return }
    $b = [ordered]@{ kind = 'other'; title = $Title.Substring(0, [math]::Min(200, $Title.Length)); source = $script:Holder; product = $script:Product
        ownerKind = 'product'; ownerName = $script:Product; due = [datetime]::UtcNow.AddHours(4).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        evidence = (Get-SitCheckEvidence $Evidence); dedupeKey = $Dedupe.ToLowerInvariant() }
    $r = Invoke-Inv POST '/api/tasks' $b
    if ($r.Status -ge 300 -and $r.Status -ne 409) { throw "open task '$Title' -> HTTP $($r.Status)" }
    Say "board task: $Title (HTTP $($r.Status))"
}
function Get-AcrToken([string]$Repo) {
    if (-not (Test-SitOwnRegistryHost $acrHost $acrName)) { throw "the registry '$acrHost' is not this install's own (SIT_ACR) - no token is sent to it" }
    $armTok = Get-SitAccessToken -Resource 'Arm' -Auth $mi; $tid = (Get-SitJwtClaims $armTok).tid
    $rt = (Invoke-RestMethod -Method POST -Uri "https://$acrHost/oauth2/exchange" -ContentType 'application/x-www-form-urlencoded' -Body @{ grant_type = 'access_token'; service = $acrHost; tenant = $tid; access_token = $armTok }).refresh_token
    (Invoke-RestMethod -Method POST -Uri "https://$acrHost/oauth2/token" -ContentType 'application/x-www-form-urlencoded' -Body @{ grant_type = 'refresh_token'; service = $acrHost; scope = "repository:${Repo}:pull"; refresh_token = $rt }).access_token
}
$accept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
function Get-Manifest([string]$Base, [string]$Repo, [string]$Ref, [hashtable]$Headers = @{}) {
    # -> the reference's digest (the index for a multi-arch tag), the linux/amd64 layers and its config Env
    $h = @{ Accept = $accept } + $Headers
    $r = Invoke-WebRequest -Uri "$Base/v2/$Repo/manifests/$Ref" -Headers $h -TimeoutSec 60
    $digest = "$($r.Headers['Docker-Content-Digest'])"; $m = ConvertFrom-SitContent $r.Content | ConvertFrom-Json
    if ($m.manifests) {
        $a = @($m.manifests | Where-Object { $_.platform.os -eq 'linux' -and $_.platform.architecture -eq 'amd64' })[0]
        if (-not $a) { throw "$Repo`:$Ref has no linux/amd64 manifest" }
        $m = ConvertFrom-SitContent (Invoke-WebRequest -Uri "$Base/v2/$Repo/manifests/$($a.digest)" -Headers $h -TimeoutSec 60).Content | ConvertFrom-Json
    }
    if ($digest -notmatch '^sha256:[0-9a-f]{64}$') { throw "$Repo`:$Ref answered no digest" }
    $cfg = ConvertFrom-SitContent (Invoke-WebRequest -Uri "$Base/v2/$Repo/blobs/$($m.config.digest)" -Headers $Headers -TimeoutSec 60).Content | ConvertFrom-Json
    # DiffIds = the UNCOMPRESSED layer ids (config rootfs.diff_ids): an ACR build re-pushes the base layers with other
    # compressed digests, so only these compare (first live run 2026-11-27: the compressed digests never matched)
    [pscustomobject]@{ Digest = $digest; Layers = @($m.layers.digest); DiffIds = @($cfg.rootfs.diff_ids); Env = @($cfg.config.Env) }
}
function Get-Executions([string]$Job) { @((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/jobs/$Job/executions?api-version=2024-03-01" -Auth $mi).value) }
function Get-Resource([string]$Kind, [string]$Name) { Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.App/$Kind/$Name`?api-version=2025-01-01" -Auth $mi }
function Read-All {
    $r = [ordered]@{}
    foreach ($j in $jobNames) { $r[$j] = @{ Kind = 'jobs' } }; if ($appName) { $r[$appName] = @{ Kind = 'containerApps' } }
    foreach ($n in @($r.Keys)) {
        # a resource in the scope that does not exist (yet) - e.g. a package job's container job before its identity exists -
        # is not part of the platform: nothing to patch, never a reason to stop patching the others (review A 2026-11-27)
        $x = try { Get-Resource $r[$n].Kind $n } catch {
            if ("$_" -match 'HTTP 404|ResourceNotFound|NotFound') { Say "$n does not exist (yet) - not patched"; $r.Remove($n); continue }
            # a resource that exists but this identity may not read yet (a new package job before the base deploy granted it) is
            # skipped LOUDLY: a board task, and every other image is still patched (review A 2026-11-27)
            if ("$_" -match 'HTTP 403|AuthorizationFailed') { $script:ReadGaps.Add($n); Say "$n cannot be read by caj-sit-imagepatch - not patched (re-run Deploy-ScheduleITBase)"; try { Open-Task "scheduleit image-patch: no right on $n" "caj-sit-imagepatch cannot read $n (403), so it is not patched. Re-run deploy/Deploy-ScheduleITBase.ps1 (the rights file grants it)." "image-patch-no-right:scheduleit:$n" } catch { Say "could not open the board task: $_" }; $r.Remove($n); continue }
            throw
        }
        $r[$n].Image = "$($x.properties.template.containers[0].image)"
        $t = @{}; if ($x.tags) { foreach ($p in $x.tags.PSObject.Properties) { $t[$p.Name] = "$($p.Value)" } }; $r[$n].Tags = $t
    }
    $r
}
function Set-Image([string]$Kind, [string]$Name, [string]$Image, [hashtable]$PatchTags, [string]$Expect, [System.Collections.IDictionary]$SetEnv = $null) {
    # -SetEnv (RING0-REAL-IMAGES-1 (c), 1.2.48): a code release's version in the env the resource already has (New-SitImagePatchBody)
    # PATCH only the image of the one container (the template is sent whole with only the image changed; the configuration's
    # secrets, registries, identity and trigger settings are not sent, so they stay) + the sit-patch-* tags, each set
    # explicitly. Read back: Succeeded on $Image.
    # $Expect: the image it must still run (changed meanwhile = stop, nothing written).
    # JOB-RUN-LIMIT (framework 12.24, the 2026-12-07 exception: "raises those jobs to 604,800 s at every deploy and every image
    # patch"; 1.2.37): for a JOB whose run limit was lowered (replicaTimeout under 604800 or none, replicaRetryLimit not 0) the
    # SAME PATCH carries configuration { replicaTimeout 604800, replicaRetryLimit 0, triggerType as read } (New-SitRunLimitPatch,
    # ScheduleIT.Common - the updater's own body) and the read-back requires it (Test-SitRunLimitApplied). ScheduleIT names no
    # timer job (the 2026-12-08 timer-job exception is not taken: the runner's watchdog ends a stuck short-timer run), so every
    # job is raised to 604800; a job already there gets no configuration in the PATCH. An app has no run limit.
    # 1.2.40 review B-L5 (lane l42c): a TAG-ONLY save (the image stays) whose every value already reads as wanted, with no run
    # limit to raise, sends nothing; any other tag-only save is read back at once (no first 5 s wait) and only when its tags
    # read back as sent too. An image swap is read back exactly as before.
    $r = Get-Resource $Kind $Name
    if ($Expect -and "$($r.properties.template.containers[0].image)" -ne $Expect) { throw "$Name changed meanwhile (runs $($r.properties.template.containers[0].image), expected $Expect) - nothing written" }
    $tags = @{}; if ($r.tags) { foreach ($p in $r.tags.PSObject.Properties) { $tags[$p.Name] = "$($p.Value)" } }
    # 1.2.40 review A-L3 (lane l42c): a value over ARM's 256 characters is never cut silently (Get-SitPatchTagValue)
    $want = @{}; foreach ($k in $PatchTags.Keys) { $want[$k] = Get-SitPatchTagValue $k $PatchTags[$k] }
    $tagOnly = "$($r.properties.template.containers[0].image)" -eq $Image
    $same = $tagOnly -and -not $SetEnv -and -not @($want.Keys | Where-Object { -not $tags.ContainsKey($_) -or $tags[$_] -cne $want[$_] }).Count
    foreach ($k in $want.Keys) { $tags[$k] = $want[$k] }
    $rl = if ($Kind -eq 'jobs') { New-SitRunLimitPatch -Job $r } else { $null }
    if ($same -and -not $rl -and "$($r.properties.provisioningState)" -eq 'Succeeded') { return }
    $body = New-SitImagePatchBody -Resource $r -Image $Image -Tags $tags -Configuration $(if ($rl) { $rl.Body.properties.configuration }) -Name $Name -SetEnv $SetEnv
    Invoke-SitRest -Method PATCH -Uri "$arm$rgId/providers/Microsoft.App/$Kind/$Name`?api-version=2025-01-01" -Auth $mi -Body $body | Out-Null
    for ($i = 0; $i -lt 18; $i++) {
        if ($i -or -not $tagOnly -or $rl) { Start-Sleep 5 }
        $b = Get-Resource $Kind $Name; $st = "$($b.properties.provisioningState)"
        if ($st -eq 'Failed') { throw "$Name provisioning Failed on $Image" }
        if ($tagOnly -and -not (Test-SitTagsRead $b $want)) { continue }
        if ("$($b.properties.template.containers[0].image)" -eq $Image -and $st -eq 'Succeeded') {
            # ACA-WRITE-API-1 pt 3: every scale rule that had an identity before the PATCH still reads back with it (GET at 2025-01-01)
            $exp = @{}; foreach ($x in @(Get-SitScaleRuleIdentity $r | Where-Object { $_.Identity })) { $exp[$x.Rule] = $x.Identity }
            $lost = @(if ($exp.Count) { Test-SitScaleRuleIdentity -Resource $b -Expected $exp })
            if ($lost.Count) { throw "$Name runs $Image, but its scale rule did not read back with its identity: $($lost -join '; ')" }
            # JOB-RUN-LIMIT: a job reads back with the run limit (604800 s, no retry) - raised now or already there
            $gap = @(if ($Kind -eq 'jobs') { Test-SitRunLimitApplied -Job $b })
            if ($gap.Count) { throw "$Name runs $Image, but its run limit did not read back: $($gap -join '; ')" }
            Say "$Name -> $Image (read back$(if ($exp.Count) { "; scale rule identity kept: $(@($exp.Keys) -join ', ')" })$(if ($rl) { "; run limit raised: $($rl.Changes -join ', ')" }))"; return
        }
    }
    throw "$Name does not read back Succeeded on $Image$(if ($tagOnly) { ' with the tags as sent' })"
}
function Test-NothingOld([string]$Image) {
    # SEC-PATCH-PIPELINE-1 point 6, the same check as deploy/Deploy-SitWeb.ps1 step 6, + the active revision runs $Image.
    # -> $null when good, else the reason. Waits up to 3 min for Single mode to retire the previous revision.
    $path = "$rgId/providers/Microsoft.App/containerApps/$appName"
    for ($i = 0; ; $i++) {
        $a = Invoke-SitRest -Uri "$arm$path`?api-version=2025-01-01" -Auth $mi
        $revs = @((Invoke-SitRest -Uri "$arm$path/revisions?api-version=2024-03-01" -Auth $mi).value)
        $active = @($revs | Where-Object { $_.properties.active })
        $ok = $a.properties.configuration.activeRevisionsMode -eq 'Single' -and $active.Count -eq 1 -and $active[0].properties.trafficWeight -eq 100 -and
            $active[0].name -eq $a.properties.latestReadyRevisionName -and "$($active[0].properties.template.containers[0].image)" -eq $Image
        if ($ok -or $i -ge 18) { break }
        Start-Sleep 10
    }
    if (-not $ok) { return "mode $($a.properties.configuration.activeRevisionsMode), active $(($active | ForEach-Object { "$($_.name) $($_.properties.trafficWeight) %" }) -join ', ') - expected Single, 1 at 100 % on $Image" }
    $fqdn = "$($a.properties.configuration.ingress.fqdn)"; $domain = $fqdn -replace "^$appName\.", ''
    $hc = [System.Net.Http.HttpClient]::new([System.Net.Http.HttpClientHandler]@{ AllowAutoRedirect = $false }); $hc.Timeout = [timespan]::FromSeconds(15)
    try {
        $code = 0; for ($i = 0; $i -lt 6; $i++) { $code = try { [int]$hc.GetAsync("https://$fqdn/api/me").GetAwaiter().GetResult().StatusCode } catch { 0 }; if ($code -in 302, 401) { break }; Start-Sleep 10 }
        if ($code -notin 302, 401) { return "the portal answers HTTP $code on /api/me (expected 302/401 from the platform)" }
        $old = @($revs | Where-Object { -not $_.properties.active } | Sort-Object { $_.properties.createdTime } -Descending | Select-Object -First 3)
        foreach ($o in $old) {
            $c = try { [int]$hc.GetAsync("https://$($o.name).$domain/").GetAwaiter().GetResult().StatusCode } catch { 0 }
            if ($c -ne 404 -and $c -ne 0) { return "old revision $($o.name) still answers (HTTP $c)" }
        }
        $script:WebProof = "ca-sit-web $($active[0].name) Single, 1 active at 100 %, $($old.Count) old hostnames do not answer, /api/me $code"
        $null
    } finally { $hc.Dispose() }
}
function Invoke-AcrBuild([string]$Repo, [string]$Dockerfile, [string]$Tag) {
    # this build's OWN folder (1.2.29: no fixed temp name), removed once the source is uploaded - also on a failure
    $ctx = Join-Path ([IO.Path]::GetTempPath()) "sitpatch-$Repo-$Tag-$([guid]::NewGuid().ToString('N').Substring(0, 8))"; $tgz = "$ctx.tar.gz"
    try {
        New-Item -ItemType Directory -Force $ctx | Out-Null
        Set-Content -LiteralPath (Join-Path $ctx 'Dockerfile') -Value $Dockerfile -NoNewline -Encoding utf8NoBOM
        & tar -czf $tgz -C $ctx Dockerfile; if ($LASTEXITCODE) { throw 'tar failed' }
        $up = Invoke-SitRest -Method POST -Uri "$arm$acrId/listBuildSourceUploadUrl?api-version=2019-06-01-preview" -Auth $mi
        Invoke-WebRequest -Method PUT -Uri $up.uploadUrl -InFile $tgz -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
    } finally { Remove-Item -LiteralPath $ctx, $tgz -Recurse -Force -ErrorAction SilentlyContinue }
    $run = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $mi -Body @{
        type = 'DockerBuildRequest'; sourceLocation = $up.relativePath; dockerFilePath = 'Dockerfile'; imageNames = @("${Repo}:$Tag")
        isPushEnabled = $true; noCache = $true; platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 600 }
    Say "ACR build $($run.properties.runId) for ${Repo}:$Tag"
    $run.properties.runId
}
function Test-SitPkgIsolationImage([string]$ImageByDigest) {
    # cloud/runner/Test-SitIsolation.ps1 inside the image, AS ROOT, in an ACR run: true only on 'RESULT ISOLATION OK'
    # (no '$' in the task: ACR Tasks treats it as an alias)
    try {
        $yaml = "version: v1.1.0`nsteps:`n  - cmd: $ImageByDigest -NoProfile -NonInteractive -File /app/runner/Test-SitIsolation.ps1`n    entryPoint: pwsh`n    disableWorkingDirectoryOverride: true`n    timeout: 600`n"
        $r = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $mi -Body @{ type = 'EncodedTaskRunRequest'; encodedTaskContent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml)); platform = @{ os = 'Linux' }; timeout = 900 }
        $id = $r.properties.runId
        for ($i = 0; $i -lt 90; $i++) { Start-Sleep 10; $st = (Invoke-SitRest -Uri "$arm$acrId/runs/$id`?api-version=2019-06-01-preview" -Auth $mi).properties.status; if ($st -notin 'Queued', 'Started', 'Running') { break } }
        $l = Invoke-SitRest -Method POST -Uri "$arm$acrId/runs/$id/listLogSasUrl?api-version=2019-06-01-preview" -Auth $mi
        $log = (Invoke-WebRequest -Uri $l.logLink -TimeoutSec 60).Content
        $ok = $st -eq 'Succeeded' -and $log -match 'RESULT ISOLATION OK'
        Say "isolation self-test of $ImageByDigest (ACR run $id): $(if ($ok) { 'OK' } else { "NOT OK ($st)" })"
        $ok
    } catch { Say "isolation self-test of $ImageByDigest could not run: $(($_.Exception.Message -split "`n")[0])"; $false }
}
function Start-OsCheck([string]$Repo, [string]$Digest) {
    # SIMULATED apt upgrade inside the running image (by digest), as an ACR run as root: the number of pending packages
    # from Ubuntu's -security pocket. Changes nothing anywhere. -> the run id (Wait-OsCheck reads the answer)
    # no '$' anywhere: ACR Tasks treats $name as an alias. A failed apt-get update prints SITOSERR (never a false 0) and,
    # IMAGEPATCH-APT-TRANSIENT (b), its first apt error line as SITOSERRTXT=<line> (E: / Err: / W:, cut at 200) so the log
    # says why; Resolve-SitOsCheck reads a Succeeded run with SITOSERR as undecided.
    $sh = Get-SitOsCheckShell
    $yaml = "version: v1.1.0`nsteps:`n  - cmd: {{.Run.Registry}}/$Repo@$Digest -c `"$($sh.Replace('"', '\"'))`"`n    entryPoint: /bin/bash`n    user: root`n    timeout: 300`n"
    $r = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $mi -Body @{
        type = 'EncodedTaskRunRequest'; encodedTaskContent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml)); platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 600 }
    "$($r.properties.runId)"
}
function Wait-OsCheck([string]$Repo, [string]$RunId, [datetime]$Until, [switch]$Reused, [Nullable[datetime]]$NotBefore = $null) {
    # IMAGEPATCH-OSCHECK-WAIT (lane l40b): waits for the run until it ENDS, bounded by -Until (its start + the run's own
    # timeout + 1 min). -> { Outcome answer | checking | gone; Pending; RunId; Status }; a real ACR failure / no answer THROWS,
    # as before. 'checking' (still running at the bound, or the log not readable) is never "0" and never a failure by itself:
    # decided next wake, at most $OsCheckMaxWakes wakes in a row (IMAGEPATCH-OSCHECK-BOUND). -Reused: an earlier wake's run
    # (read at once; 'gone' = it is not there any more).
    # IMAGEPATCH-ACR-QUEUE-WAIT (1.2.45): the bound moves with the run - a Queued run waits in the ACR queue up to
    # $OsCheckQueueMinutes from its creation, a started one gets $OsCheckMinutes from its START (Get-SitOsCheckBound)
    $st = ''; $first = $true; $vetted = -not $Reused; $bound = $Until
    do {
        # a REUSED run (an earlier wake's) is read at once: it has usually ended long ago
        if (-not ($first -and $Reused)) { Start-Sleep 10 }; $first = $false
        # one status read that fails (ARM blip) is not the run's end: read again until the bound
        try {
            $rr = Invoke-SitRest -Uri "$arm$acrId/runs/$RunId`?api-version=2019-06-01-preview" -Auth $mi
            # A-L1 (1.2.40 review, lane l42c): an earlier wake's run is read only when it is an OS check run of this task
            if (-not $vetted) {
                $why = Test-SitOsCheckRunReusable -Run $rr -NotBefore $NotBefore -NowUtc ([datetime]::UtcNow)
                if ($why) { Say "$Repo OS check: the earlier ACR run $RunId is not reused ($why) - a new run"; return [pscustomobject]@{ Outcome = 'gone'; Pending = $null; RunId = $RunId; Status = '' } }
                $vetted = $true
            }
            $st = "$($rr.properties.status)"
            $bound = Get-SitOsCheckBound -Until $Until -Run $rr
        } catch {
            $em = ((("$($_.Exception.Message)") -split "`n")[0])
            # the earlier wake's run is gone (purged / unknown): no answer to read - a new run is started for it
            if ($Reused -and $em -match '404|NotFound') { Say "$Repo OS check: the earlier ACR run $RunId is not there any more ($em) - a new run"; return [pscustomobject]@{ Outcome = 'gone'; Pending = $null; RunId = $RunId; Status = '' } }
            Say "$Repo OS check (ACR run $RunId): status not read ($em) - reading again"
        }
    } while ((-not $st -or $st -in 'Queued', 'Started', 'Running') -and [datetime]::UtcNow -lt $bound)
    $log = $null; $read = $false; $logWhy = ''
    if ($st -eq 'Succeeded') {
        try {
            $l = Invoke-SitRest -Method POST -Uri "$arm$acrId/runs/$RunId/listLogSasUrl?api-version=2019-06-01-preview" -Auth $mi
            $log = ConvertFrom-SitContent (Invoke-WebRequest -Uri $l.logLink -TimeoutSec 30).Content; $read = $true
        } catch { $logWhy = ((("$($_.Exception.Message)") -split "`n")[0]) }
    }
    $o = Resolve-SitOsCheck -Status $st -Log $log -LogRead $read
    if ($o.Outcome -eq 'error') { throw "the OS check of $Repo (ACR run $RunId) $($o.Why) without an answer" }
    if ($o.Outcome -eq 'checking') {
        # IMAGEPATCH-APT-TRANSIENT: apt failed part-way in a Succeeded run - not decided, a new run on the next wake (never a failure)
        if ($o.Why -like 'Succeeded, but apt failed*') { Say "OS check of $Repo not decided (ACR run $RunId`: $($o.Why)) - a new run on the next wake" }
        else { Say "OS check of $Repo still running (ACR run $RunId$(if ($st -in 'Succeeded', '') { ": $($o.Why)$(if ($logWhy) { " - $logWhy" })" } elseif ($st -eq 'Queued') { ": $($o.Why), waited until $($bound.ToString('HH:mm:ss'))Z" } else { ", $st" })) - decided on the next wake" }
        return [pscustomobject]@{ Outcome = 'checking'; Pending = $null; RunId = $RunId; Status = $st; Why = $o.Why }
    }
    Say "$Repo OS check (ACR run $RunId$(if ($Reused) { ', from an earlier wake' })): $($o.Pending) pending Ubuntu security update(s)"
    [pscustomobject]@{ Outcome = 'answer'; Pending = $o.Pending; RunId = $RunId; Status = $st; Why = '' }
}
function Wait-AcrBuild([string]$RunId, [datetime]$Deadline) {
    do { Start-Sleep 10; $r = Invoke-SitRest -Uri "$arm$acrId/runs/$RunId`?api-version=2019-06-01-preview" -Auth $mi } while ("$($r.properties.status)" -in 'Queued', 'Started', 'Running' -and [datetime]::UtcNow -lt $Deadline)
    if ("$($r.properties.status)" -ne 'Succeeded') {
        try {
            $l = Invoke-SitRest -Method POST -Uri "$arm$acrId/runs/$RunId/listLogSasUrl?api-version=2019-06-01-preview" -Auth $mi
            $script:AcrLog = ((ConvertFrom-SitContent (Invoke-WebRequest -Uri $l.logLink -TimeoutSec 30).Content) -split "`n" | Select-Object -Last 15) -join ' | '
        } catch { }
        throw "ACR build $RunId $(if ("$($r.properties.status)" -in 'Queued', 'Started', 'Running') { 'not done within the time left' } else { $r.properties.status })"
    }
    $o = @($r.properties.outputImages)[0]; "$($o.digest)"
}
function Invoke-Rollback([System.Collections.IDictionary]$Res, [string[]]$Names, [string]$TaskId, [string]$Why) {
    # the loud board task FIRST (a kill during the rollback still leaves it), then put EVERY named resource back on its
    # sit-patch-prev (each on its own: one failure never stops the others), re-check the portal, the outcome, close cancelled
    $out = [System.Collections.Generic.List[string]]::new(); $summary = Get-SitPatchSummary $Res $Names
    $script:LastWhy = $Why
    try { Open-Task "scheduleit image-patch rolling back (task $TaskId)" "caj-sit-imagepatch is rolling back: $Why. Patch: $summary. The outcome follows in the task's close evidence and the next board task." "image-patch-rolling-back:scheduleit:$TaskId" } catch { Say "could not open the board task: $_" }
    try {
        foreach ($n in $Names) {
            $prev = "$($Res[$n].Tags['sit-patch-prev'])"
            try {
                if (-not $prev) { throw 'no sit-patch-prev tag' }
                $nowImg = "$((Get-Resource $Res[$n].Kind $n).properties.template.containers[0].image)"
                # sit-patch-why: the reason, for the updater's audit row at a customer install (1.2.23; nothing silent)
                $whyTag = @{ 'sit-patch-state' = 'rolledback'; 'sit-patch-task' = $TaskId; 'sit-patch-why' = $Why }
                # RING0-REAL-IMAGES-1 (c): a CODE release's swap also set the version env - the values before it go back with the image
                # (only this task's own sit-patch-prevenv: an older code release's tag never moves the env of a later image patch)
                $penv = if ("$TaskId" -like 'code-*' -and "$($Res[$n].Tags['sit-patch-task'])" -eq $TaskId) { ConvertFrom-SitPrevEnvTag "$($Res[$n].Tags['sit-patch-prevenv'])" } else { $null }
                if ($nowImg -eq $prev) { Set-Image $Res[$n].Kind $n $prev $whyTag $prev $penv; $out.Add("$n back on $prev (it never left it)"); continue }
                Set-Image $Res[$n].Kind $n $prev $whyTag "$($Res[$n].Tags['sit-patch-new'])" $penv
                $out.Add("$n back on $prev")
            } catch {
                $m = (("$($_.Exception.Message)") -split "`n")[0]
                # moved by someone else meanwhile (a deploy): theirs stays - never overwritten, not a failed rollback
                if ($m -match 'changed meanwhile') { $out.Add("$n left as deployed meanwhile ($m)") } else { $out.Add("$n NOT rolled back: $m") }
            }
        }
        if ($appName -in $Names) { $w = Test-NothingOld "$($Res[$appName].Tags['sit-patch-prev'])"; $out.Add("portal after the rollback: $(if ($w) { $w } else { $script:WebProof })") }
    } finally {
        $evidence = "caj-sit-imagepatch rolled back: $Why. Patch: $summary. Outcome: $($out -join '; '). Fix and re-send."
        try { Open-Task "scheduleit image-patch rolled back (task $TaskId)" $evidence "image-patch-rolled-back:scheduleit:$TaskId" } catch { Say "could not open the board task: $_" }
    }
    if (-not @($out | Where-Object { $_ -match ' NOT rolled back' }).Count) { Start-AcrPurge (Get-SitKeepRunning $Res $Names 'sit-patch-prev') 'after the rollback'; $out.Add("registry: $($script:PurgeResult)") }   # only the restored images stay
    if (@($out | Where-Object { $_ -match ' NOT rolled back' }).Count) {
        # not every resource is back: leave the task claimed, so the next start retries it (the incomplete-swap path)
        throw "rollback incomplete: $(@($out | Where-Object { $_ -match ' NOT rolled back' }) -join '; ')"
    }
    Add-ReleaseStep $TaskId rolledback ([datetime]::UtcNow) 'rolled back to the previous images (the reason is on the board task)'   # no error text on a Reader page
    Close-Task $TaskId "rolled back: $Why ($summary; $($out -join '; '))" -Cancelled
}
function Invoke-Proof([System.Collections.IDictionary]$Res, [string[]]$Live, [string[]]$Repos, [string]$TaskId, [string[]]$Hold = @()) {
    # the whole proof in this run (the job only runs when started): the swap complete and the portal's "nothing old answers"
    # once, then the jobs' executions every minute until green, red, or ProofMinutes after the swap (= red). -> exit code
    # -Hold (IMAGEPATCH-OSCHECK-BOUND (c)): repos whose OS check is not decided yet - a green proof is a PARTIAL release: marked
    # released and recorded, but the task stays open for them (no clean-up, no close, no customer 'released' record); the
    # next wake decides only those, and its last round closes the task (the internal / customer flows below)
    $at = [datetime]::Parse($Res[$Live[0]].Tags['sit-patch-at'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal')
    $gaps = Get-SitSwapGaps $Res $Live $Repos $TaskId
    $why = @()
    if ($gaps) { $why += "incomplete swap: $($gaps -join ', ') not on the new image" }
    if (-not $why -and $appName -in $Live) { $w = Test-NothingOld $Res[$appName].Image; if ($w) { $why += "the portal: $w" } else { Say "portal proven: $($script:WebProof)" } }
    $jobsIn = @($Live | Where-Object { $Res[$_].Kind -eq 'jobs' })
    $newImg = @{}; foreach ($j in $jobsIn) { $newImg[$j] = $Res[$j].Image }
    $proof = $null
    while (-not $why) {
        $ex = @{}; foreach ($j in $jobsIn) { $ex[$j] = Get-Executions $j }
        $proof = Get-SitJobProof -Executions $ex -NewImage $newImg -Required $script:Required -PatchedUtc $at -NowUtc ([datetime]::UtcNow)
        if ($proof.State -eq 'red') { $why += $proof.Why; break }
        if ($proof.State -eq 'green') { break }
        # never leave an unproven image live until the next start: with only the rollback's time left, it is red
        if ([datetime]::UtcNow -gt $budgetEnd.AddMinutes(-12)) { $why += "no green within this run's time (the patch is $([int]([datetime]::UtcNow - $at).TotalMinutes) min old)"; break }
        Say "proof waiting ($([int]([datetime]::UtcNow - $at).TotalMinutes) min): green so far $(@($proof.Green.Keys | ForEach-Object { "$_ $($proof.Green[$_])" }) -join ', ')"
        Start-Sleep 60
    }
    if ($why) { Say "RED: $($why -join '; ')"; Invoke-Rollback $Res $Live $TaskId ($why -join '; '); return 4 }
    $summary = Get-SitPatchSummary $Res $Live
    $ev = "released ($summary): first green executions $(@($proof.Green.Keys | ForEach-Object { "$_ $($proof.Green[$_])" }) -join ', ')$(if ($script:WebProof) { "; $($script:WebProof)" })"
    # mark 'released' BEFORE the close: a resource left in 'proof' after a close would read as a lost task (see the start)
    $marked = 0; $markedLive = [System.Collections.Generic.List[string]]::new()
    # A-L2 (1.2.40 review, lane l42c): a PARTIAL release marks the repos it still holds with the same write (sit-patch-held)
    $heldNow = @($Hold | Where-Object { $_ })
    $relTags = @{ 'sit-patch-state' = 'released' }; if ($heldNow.Count) { $relTags[$script:HeldTagName] = "$($TaskId):$($heldNow -join ',')" }
    foreach ($n in $Live) { try { Set-Image $Res[$n].Kind $n $Res[$n].Image $relTags $Res[$n].Image; $marked++; $markedLive.Add($n); foreach ($k in $relTags.Keys) { $Res[$n].Tags[$k] = $relTags[$k] } } catch { Say "marking $n released: $_ (the start treats a done task's live patch as released)" } }
    # 1.2.31 review M1: the image record - ONLY now, after the green proof and the read-back (Set-Image reads every resource back
    # on its image): a failed or rolled-back patch records nothing, so the heartbeat keeps reporting the base that still runs.
    # Review round 2: only the components whose 'released' marking (and read-back) went through are recorded
    if ($markedLive.Count) { Add-SitImageRecord @(Get-SitPatchImageRecords -Res $Res -Live @($markedLive)) }
    if (@($Hold | Where-Object { $_ }).Count) {
        # a resource whose 'released' mark did not go through still reads 'proof' and is proven again on the next wake
        $script:PartialRelease = $true
        Say "released $summary (proven); the OS check of $(@($Hold | Where-Object { $_ }) -join ', ') is not decided - the task stays open, the next wake decides only that"
        return 0
    }
    # IMAGE-PRUNE (framework, 1.2.23): only after the swap is PROVEN and every resource holds 'released' (the release record,
    # written before the first delete; else a later red would lack its way back) - current only, every repository we made
    # a customer install: the release record BEFORE the first delete (IMAGE-PRUNE point 5; product review of 75e54db), again after with the totals
    if ($marked -eq $Live.Count -and $script:Mode -eq 'customer') { Set-SitReleaseRecord $TaskId 'released' 'proven; the clean-up follows' }
    if ($marked -eq $Live.Count) { Invoke-SitImagePrune 'after the release' $TaskId } else { $script:PurgeResult = "not cleaned: $($Live.Count - $marked) resource(s) not marked released" }
    # merge-forward BEFORE the close (deduplicated, so a repeat is safe): a closed task is never selected again. A customer
    # install has nothing to merge: the release it applied is already the vendor's
    # IMAGEPATCH-MERGEFWD-ONCE (1.2.48): once per task (Open-SitMergeForward records it); a customer install has nothing to merge
    Open-SitMergeForward $TaskId $summary
    Add-ReleaseStep $TaskId live ([datetime]::UtcNow) "released after the green proof ($(@($Live).Count) resource(s))"
    Close-Task $TaskId "$ev; registry: $($script:PurgeResult)"
    0
}
function Get-AcrTags([string]$Repo) {
    $h = @{ Authorization = "Bearer $(Get-AcrToken $Repo)" }; $all = @(); $u = "https://$acrHost/v2/$Repo/tags/list?n=1000"
    while ($u) {
        $r = Invoke-WebRequest -Uri $u -Headers $h -TimeoutSec 60
        $all += @((ConvertFrom-SitContent $r.Content | ConvertFrom-Json).tags)
        $u = if ("$($r.Headers['Link'])" -match '<([^>]+)>') { "https://$acrHost$($Matches[1])" } else { $null }
    }
    @($all | Where-Object { $_ })
}
function Start-AcrPurge([System.Collections.IDictionary]$Keep, [string]$When) {
    # SEC-PATCH-PIPELINE-1 pt 8 (owner 2026-11-27 / FINAL 2026-11-16): the clean-up of the PATCHED repositories as a step of
    # this run - after a build (the running + the new image), after a rollback (the restored image). Since 1.2.23 (security
    # review of 75e54db, M1) it is the SAME clean-up as the image prune: the ONE keep set (Get-SitKeepSetNow: what runs now +
    # what the out-of-scope jobs run, SIT_PATCH_KEEP, + this job's own image), children and referrers kept, the plan line
    # before any delete, the switch. -> $script:PurgeResult
    Invoke-SitRegistryClean -When $When -Repos @($Keep.Keys) -Intended $Keep | Out-Null
}
function Get-AcrScopedToken([string]$Scope) {
    if (-not (Test-SitOwnRegistryHost $acrHost $acrName)) { throw "the registry '$acrHost' is not this install's own (SIT_ACR) - no token is sent to it" }
    # a registry data-plane token for ONE scope (this install's own registry only; the job's AcrPull right decides what the
    # registry grants - it never deletes through it: the deletes run as an ACR run)
    $armTok = Get-SitAccessToken -Resource 'Arm' -Auth $mi; $tidA = (Get-SitJwtClaims $armTok).tid
    $rt = (Invoke-RestMethod -Method POST -Uri "https://$acrHost/oauth2/exchange" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30 -Body @{ grant_type = 'access_token'; service = $acrHost; tenant = $tidA; access_token = $armTok }).refresh_token
    (Invoke-RestMethod -Method POST -Uri "https://$acrHost/oauth2/token" -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30 -Body @{ grant_type = 'refresh_token'; service = $acrHost; scope = $Scope; refresh_token = $rt }).access_token
}
function Get-AcrOurRepos([hashtable]$Beat) {
    # every repository ScheduleIT made in THIS registry (sit-*; IMAGE-PRUNE point 3: never one we did not make). The catalog
    # when the registry grants it, else the repositories we know
    $known = @(@($script:Images.Keys) + 'sit-imagepatch')
    try {
        $h = @{ Authorization = "Bearer $(Get-AcrScopedToken 'registry:catalog:*')" }; $all = @(); $u = "https://$acrHost/v2/_catalog?n=1000"
        while ($u) {
            $null = Step-SitPruneBeat $Beat 'reading the repository list'
            $r = Invoke-WebRequest -Uri $u -Headers $h -TimeoutSec 30
            $all += @((ConvertFrom-SitContent $r.Content | ConvertFrom-Json).repositories)
            $u = if ("$($r.Headers['Link'])" -match '<([^>]+)>') { "https://$acrHost$($Matches[1])" } else { $null }
        }
        @(@($all | Where-Object { "$_" -cmatch '^sit-[a-z0-9-]+$' }) + $known | Sort-Object -Unique)
    } catch { Say "image prune: the repository list could not be read ($((("$($_.Exception.Message)") -split "`n")[0])) - the known repositories only"; $known }
}
function Get-AcrManifestList([string]$Repo, [hashtable]$Beat) {
    # every manifest of a repository with its tags (ACR's metadata list); a repository that does not exist = none
    $h = @{ Authorization = "Bearer $(Get-AcrScopedToken "repository:${Repo}:pull,metadata_read")" }; $all = @(); $u = "https://$acrHost/acr/v1/$Repo/_manifests?n=1000"
    while ($u) {
        $null = Step-SitPruneBeat $Beat "reading $Repo"
        $r = Invoke-WebRequest -Uri $u -Headers $h -TimeoutSec 30 -SkipHttpErrorCheck
        if ([int]$r.StatusCode -eq 404) { return @() }
        if ([int]$r.StatusCode -ne 200) { throw "$Repo manifests -> HTTP $([int]$r.StatusCode)" }
        # locked (IMAGE-PRUNE amended 2026-12-08 point 3, lane l38d): the manifest's own changeableAttributes say
        # writeEnabled / deleteEnabled = false; a locked TAG is added below
        $all += @((ConvertFrom-SitContent $r.Content | ConvertFrom-Json).manifests | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ digest = "$($_.digest)"; tags = @($_.tags | Where-Object { $_ }); mediaType = "$($_.mediaType)"; createdTime = "$($_.createdTime)"; locked = (Test-SitAcrLocked $(if ($_.PSObject.Properties['changeableAttributes']) { $_.changeableAttributes })) } })
        $u = if ("$($r.Headers['Link'])" -match '<([^>]+)>') { "https://$acrHost$($Matches[1])" } else { $null }
    }
    # a manifest one of whose TAGS is locked is locked too (acr purge skips that tag without --include-locked); the tag list
    # is read with the same pull + metadata_read token - no new right. Not readable = said; no tag lock is known then
    if (@($all | Where-Object { @($_.tags).Count }).Count) {
        try {
            $lt = [System.Collections.Generic.HashSet[string]]::new(); $u = "https://$acrHost/acr/v1/$Repo/_tags?n=1000"
            while ($u) {
                $null = Step-SitPruneBeat $Beat "reading $Repo tag locks"
                $r = Invoke-WebRequest -Uri $u -Headers $h -TimeoutSec 30 -SkipHttpErrorCheck
                if ([int]$r.StatusCode -ne 200) { throw "$Repo tags -> HTTP $([int]$r.StatusCode)" }
                foreach ($t in @((ConvertFrom-SitContent $r.Content | ConvertFrom-Json).tags | Where-Object { $_ })) { if (Test-SitAcrLocked $(if ($t.PSObject.Properties['changeableAttributes']) { $t.changeableAttributes })) { $null = $lt.Add("$($t.name)") } }
                $u = if ("$($r.Headers['Link'])" -match '<([^>]+)>') { "https://$acrHost$($Matches[1])" } else { $null }
            }
            foreach ($m in $all) { if (@($m.tags | Where-Object { $lt.Contains("$_") }).Count) { $m.locked = $true } }
        } catch { Say "image prune: $Repo tag locks could not be read ($((("$($_.Exception.Message)") -split "`n")[0])) - a locked tag stays this time (acr purge skips it)" }
    }
    $all
}
function Get-AcrKeptClosure([string]$Repo, [string[]]$Digests, [hashtable]$Beat) {
    # what a kept image needs (IMAGE-PRUNE point 2): its index's child manifests and every REFERRER (an OCI manifest whose
    # subject is a kept image - Defender's attestations and their signatures), transitively, at most 200 reads. A manifest
    # that cannot be read keeps everything ($null = keep all)
    $h = @{ Authorization = "Bearer $(Get-AcrScopedToken "repository:${Repo}:pull,metadata_read")"; Accept = $accept }
    $seen = [System.Collections.Generic.HashSet[string]]::new(); $todo = [System.Collections.Generic.Queue[string]]::new()
    foreach ($d in $Digests) { if ($seen.Add($d)) { $todo.Enqueue($d) } }
    $reads = 0
    while ($todo.Count) {
        $d = $todo.Dequeue()
        if (++$reads -gt 200) { Say "image prune: $Repo needs more than 200 reads for its kept images - nothing is deleted there"; return $null }
        $null = Step-SitPruneBeat $Beat "reading what $Repo keeps"
        try {
            $m = ConvertFrom-SitContent (Invoke-WebRequest -Uri "https://$acrHost/v2/$Repo/manifests/$d" -Headers $h -TimeoutSec 30).Content | ConvertFrom-Json
            foreach ($c in @($m.manifests | Where-Object { $_ })) { if ($seen.Add("$($c.digest)")) { $todo.Enqueue("$($c.digest)") } }
            $rr = Invoke-WebRequest -Uri "https://$acrHost/v2/$Repo/referrers/$d" -Headers @{ Authorization = $h.Authorization; Accept = 'application/vnd.oci.image.index.v1+json' } -TimeoutSec 30 -SkipHttpErrorCheck
            if ([int]$rr.StatusCode -eq 200) { foreach ($c in @((ConvertFrom-SitContent $rr.Content | ConvertFrom-Json).manifests | Where-Object { $_ })) { if ($seen.Add("$($c.digest)")) { $todo.Enqueue("$($c.digest)") } } }
            elseif ([int]$rr.StatusCode -ne 404) { throw "referrers -> HTTP $([int]$rr.StatusCode)" }
        } catch { Say "image prune: $Repo $d cannot be read ($((("$($_.Exception.Message)") -split "`n")[0])) - nothing is deleted there"; return $null }
    }
    @($seen | Where-Object { $_ -notin $Digests })
}
function Get-SitKeepSetNow([System.Collections.IDictionary]$Intended) {
    # THE keep set of every delete this job makes (security review of 75e54db, M1): a FRESH read of every resource in scope
    # (what runs now) + the intended tags + $script:KeepExtra (SIT_PATCH_KEEP: what caj-sit-support runs; SIT_SELF_IMAGE).
    # $null = a resource in scope could not be read: what it runs is unknown, so nothing may be deleted
    $script:ReadGaps.Clear()
    $fresh = Read-All
    if ($script:ReadGaps.Count) { return $null }
    Merge-SitKeepSet -Running (Get-SitKeepRunning $fresh @($fresh.Keys) '') -Intended $Intended -Extra $script:KeepExtra -AcrHost $acrHost
}
function Invoke-SitRegistryClean {
    <# The ONE delete path of this job (the patch's purge and the image prune): for each repository - the plan line BEFORE
       any delete ("<repo>: N images, K kept, D to delete"), the deletes as ACR runs (the registry's own run token; the
       identity holds no delete right), the read-back line ("<repo>: d deleted, L left", WARNING when a kept image is
       missing). A repository whose kept images have children or referrers gets NO --untagged (security review LOW-3: acr
       purge --untagged would delete them); only its other TAGS go there, its untagged manifests stay and are said.
       The switch SIT_Updater_ImagePrune off = nothing deleted. Never fails the patch. -> the report (imagePrune) #>
    param([string]$When, [string[]]$Repos, [System.Collections.IDictionary]$Intended = [ordered]@{}, [switch]$Report)
    $beat = @{}; $plans = @(); $afters = @(); $script:PurgeResult = ''; $rep = $null
    try {
        if (-not (Test-SitPruneOn $script:PruneSwitch "$env:SIT_UPDATER_IMAGEPRUNE")) {
            Say "image prune ($When): SIT_Updater_ImagePrune is off for this install - nothing deleted"
            $rep = New-SitImagePruneReport -Done $false -Version $script:PatchVersion -Why 'switched off'
            $script:PurgeResult = 'image prune off (SIT_Updater_ImagePrune) - nothing deleted'; return $rep
        }
        $keep = Get-SitKeepSetNow $Intended
        if ($null -eq $keep) {
            Say "image prune ($When): $($script:ReadGaps -join ', ') could not be read - what they run is unknown, so NOTHING is deleted"
            $rep = New-SitImagePruneReport -Done $false -Version $script:PatchVersion -Why 'a resource in scope could not be read'
            $script:PurgeResult = 'image prune skipped: a resource in scope could not be read'; return $rep
        }
        # a PENDING self-update image (1.2.33, IMAGE-PRUNE: what runs + a pending image): kept when it is in the registry
        $pending = Merge-SitKeepSet -Extra @($script:KeepPending) -AcrHost $acrHost
        foreach ($repo in $Repos) {
            $ms = @(Get-AcrManifestList $repo $beat)
            if (-not $ms.Count) { continue }
            foreach ($pt in @($pending[$repo] | Where-Object { $_ })) {
                if ("$pt" -notin @($ms | ForEach-Object { @($_.tags) })) { Say "image prune ($When): the pending image $repo`:$pt is not in the registry - nothing to keep for it"; continue }
                if (-not $keep.Contains($repo)) { $keep[$repo] = [System.Collections.Generic.List[string]]::new() }
                if ("$pt" -notin $keep[$repo]) { $keep[$repo].Add("$pt"); Say "image prune ($When): keeps the pending self-update image $repo`:$pt" }
            }
            $kt = @($keep[$repo] | Where-Object { $_ })
            $keptD = @($ms | Where-Object { @(@($_.tags) | Where-Object { "$_" -in $kt }).Count } | ForEach-Object digest)
            $closure = Get-AcrKeptClosure $repo $keptD $beat
            if ($null -eq $closure) { $plans += [pscustomobject]@{ Repo = $repo; Before = $ms.Count; Kept = $ms.Count; Children = 0; Delete = @(); KeptDigests = @($ms.digest); DeleteTags = @(); Purgeable = @(); LockedDelete = @(); Missing = @(); KeptTagged = @($ms | Where-Object { @($_.tags | Where-Object { $_ }).Count } | ForEach-Object { "$($_.digest)" }); UntaggedPurge = $false; Line = "$repo`: $($ms.Count) images, all kept (a kept image could not be read), 0 to delete" }; Say $plans[-1].Line; continue }
            $p = Get-SitPrunePlan -Repo $repo -Manifests $ms -KeepTags $kt -Children $closure
            if ($p.Missing.Count) { $p.Delete = @(); $p.DeleteTags = @(); $p.Purgeable = @(); $p.LockedDelete = @(); $p.Line = "$repo`: $($ms.Count) images, a running tag is missing ($($p.Missing -join ', ')) - nothing deleted there" }
            $plans += $p
            Say $p.Line   # said BEFORE any delete, at once
            if (@($p.LockedDelete).Count) { Say "image prune ($When): $repo`: $(@($p.LockedDelete).Count) locked image(s) the rule may delete - unlocked, then deleted (acr purge --include-locked): $(@($p.LockedDelete) -join ', ')" }
        }
        $runs = Get-SitPurgeRuns -Plans $plans -Manifests { param($r) @(Get-AcrManifestList $r $beat) } -KeepTags $keep
        $st = 'nothing to delete'
        foreach ($cmd in @($runs.Commands)) {
            $yaml = "version: v1.1.0`nsteps:`n  - cmd: $cmd`n    disableWorkingDirectoryOverride: true`n    timeout: 600`n"
            $r = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $mi -Body @{
                type = 'EncodedTaskRunRequest'; encodedTaskContent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($yaml)); platform = @{ os = 'Linux' }; timeout = 900 }
            Say "image prune ($When): deleting in ACR run $($r.properties.runId)"
            $until = [datetime]::UtcNow.AddMinutes(10)
            do { Start-Sleep 10; $null = Step-SitPruneBeat $beat "ACR run $($r.properties.runId)"; $st = "$((Invoke-SitRest -Uri "$arm$acrId/runs/$($r.properties.runId)?api-version=2019-06-01-preview" -Auth $mi).properties.status)" } while ($st -in 'Queued', 'Started', 'Running' -and [datetime]::UtcNow -lt $until)
            if ($st -ne 'Succeeded') { break }
        }
        foreach ($k in @($runs.KeptUntagged.Keys)) { Say "image prune ($When): $k keeps $($runs.KeptUntagged[$k]) untagged manifest(s) - its kept images have children or referrers, which --untagged would delete" }
        foreach ($p in $plans) {
            $a = Get-SitPruneAfter -Plan $p -After @(Get-AcrManifestList $p.Repo $beat) -Failed $(if ($p.Delete.Count -and $st -notin 'Succeeded', 'nothing to delete') { "the ACR run ended $st" } else { '' })
            $afters += $a; Say $a.Line
        }
        $rep = New-SitImagePruneReport -Done ($st -in 'Succeeded', 'nothing to delete') -Plans $plans -Afters $afters -Version $script:PatchVersion
        $script:PurgeResult = "image prune ($When) $st; deleted $($rep.deleted): $(@($afters | ForEach-Object { "$($_.Repo) $($_.Left) left" }) -join ', ')"
        if (@($afters | Where-Object { $_.LostKept.Count }).Count) { throw 'a kept image is missing in the read-back' }
        $rep
    } catch {
        $e = (("$($_.Exception.Message)") -split "`n")[0]; Say "image prune ($When): $e - everything not yet deleted is kept; the next patch tries again"
        if (-not $rep) { $rep = New-SitImagePruneReport -Done $false -Plans $plans -Afters $afters -Version $script:PatchVersion -Why $e }
        if (-not $script:PurgeResult) { $script:PurgeResult = "image prune ($When) failed: $e" }
        try { Open-Task "scheduleit image-patch registry clean-up failed (task $tid)" "caj-sit-imagepatch: the registry clean-up ($When) did not finish: $e. Old images stay until the next patch (Defender noise)." "image-patch-purge-failed:scheduleit:$tid" } catch { Say "could not open the board task: $_" }
        $rep
    }
}
function Invoke-SitImagePrune([string]$When, [string]$For = '') {
    <# IMAGE-PRUNE (framework contract, owner FINAL 2026-11-16 "current only"), a STEP of this run after the release is proven
       and recorded on the resources' tags (point 1 + 5: the release record before the first delete): every repository
       ScheduleIT made in this install's OWN registry, through Invoke-SitRegistryClean (the one keep set, the lines, the
       heartbeat, the read-back, never fails the patch). The totals: $script:PruneReport (imagePrune). #>
    $script:PruneReport = Invoke-SitRegistryClean -When $When -Repos @(Get-AcrOurRepos @{})
    $script:PruneFor = $For   # the release these totals belong to (product review round 2, F1)
    # IMAGEPRUNE-FRESH's leftover (1.2.48, lane l48h): the VENDOR's install has no release record - the totals go on caj-sit-updater's
    # tags (this job holds no storage right), which the updater records for the version it runs (Get-SitInternalPruneUpdate)
    if ($script:Mode -ne 'customer' -and $script:PruneReport) { Save-SitInternalPruneTags $script:PruneReport }
}
function Save-SitInternalPruneTags($Report) {
    # the vendor's install: the clean-up's totals + when, on caj-sit-updater's tags (New-SitInternalPruneTags). Never fails the patch.
    if ('caj-sit-updater' -notin $jobNames) { Say "image prune totals NOT recorded: caj-sit-updater is not in this job's scope"; return }
    try {
        $u = Get-Resource 'jobs' 'caj-sit-updater'; $img = "$($u.properties.template.containers[0].image)"
        Set-Image 'jobs' 'caj-sit-updater' $img (New-SitInternalPruneTags $Report) $img
        Say "image prune totals recorded on caj-sit-updater for the updater (the heartbeat's imagePrune)"
    } catch { Say "image prune totals NOT recorded on caj-sit-updater: $((("$($_.Exception.Message)") -split "`n")[0]) - the heartbeat sends none for this clean-up" }
}
function Receive-Wake {
    # take every waiting wake off the queue BEFORE any work (a wake left there would start the job again and again); the
    # body is a doorbell only and never read - the work comes from the task API. Up to 10 rounds of 32.
    if (-not $env:SIT_WAKE_ACCOUNT -or -not $env:SIT_WAKE_QUEUE) { Say 'wake: no queue configured (started by hand)'; return }
    $q = "https://$($env:SIT_WAKE_ACCOUNT).queue.core.windows.net/$($env:SIT_WAKE_QUEUE)"
    try {
        $h = @{ Authorization = "Bearer $(Get-SitAccessToken -Resource 'Storage' -Auth $mi)"; 'x-ms-version' = '2023-11-03' }
        $taken = 0
        for ($i = 0; $i -lt 10; $i++) {
            $r = Invoke-WebRequest -Uri "$q/messages?numofmessages=32&visibilitytimeout=60" -Headers $h -SkipHttpErrorCheck -TimeoutSec 30
            if ([int]$r.StatusCode -ne 200) { throw "get messages -> HTTP $([int]$r.StatusCode)" }
            $ms = @(Get-SitQueueMessages (ConvertFrom-SitContent $r.Content))
            if (-not $ms) { break }
            foreach ($m in $ms) {
                $d = Invoke-WebRequest -Method DELETE -Uri (Get-SitWakeDeleteUri $q $m.MessageId $m.PopReceipt) -Headers $h -SkipHttpErrorCheck -TimeoutSec 30
                if ([int]$d.StatusCode -notin 204, 404) { throw "delete message -> HTTP $([int]$d.StatusCode)" }
                $taken++
            }
        }
        Say "wake: $taken message(s) taken off $($env:SIT_WAKE_QUEUE)"
    } catch {
        # never fatal for the patch step itself; Invardia's hold stops further wakes for the task, the board task says why
        $e = (("$($_.Exception.Message)") -split "`n")[0]; Say "WAKE NOT TAKEN: $e"
        try { Open-Task 'scheduleit image-patch job cannot take its wake' "caj-sit-imagepatch could not take its wake off $($env:SIT_WAKE_QUEUE): $e. The Event trigger keeps starting it while the wake waits; Invardia holds further wakes." "image-patch-wake-failed:scheduleit:$([datetime]::UtcNow.ToString('yyyyMMdd'))" } catch { Say "could not open the board task: $_" }
    }
}
function Get-SitPatchPlanLive {
    # what moved: each image's running base vs the target base - Microsoft's newest for its tag (internal: Invardia's
    # task), or exactly the base the signed release names (customer: -ReleaseBases repo -> digest). -> the plan (one per image)
    # -TaskId / -OsState (ConvertFrom-SitOsCheckTag of caj-sit-updater's sit-patch-oscheck): the earlier wakes' OS check runs
    # and counts (IMAGEPATCH-OSCHECK-BOUND); -Only: just these repos (the held ones after a partial release).
    # -> the plan; $script:OsUndecided, $script:OsCheckState (the state to keep), $script:OsWaitMinutes (the checks' own wait)
    # -NotBefore (1.2.40 review A-L1): the task's start - an earlier wake's run created before it is never reused
    param([System.Collections.IDictionary]$Res, [datetime]$Now, [System.Collections.IDictionary]$ReleaseBases, [string]$TaskId = '', $OsState = $null, [string[]]$Only = @(), [Nullable[datetime]]$NotBefore = $null)
    $res = $Res; $now = $Now
    $plan = @()
    # IMAGEPATCH-OSCHECK-WAIT (lane l40b): pass 1 reads every image and STARTS its OS check (the checks run side by side),
    # pass 2 waits for each until it ends (bounded); a repo whose check is still running is not decided this wake.
    # IMAGEPATCH-OSCHECK-BOUND: pass 1 REUSES the earlier wake's run of the same task + image instead of starting one; a repo
    # undecided on $OsCheckMaxWakes wakes in a row throws (the failure path) - after the state is kept
    $script:OsUndecided = [System.Collections.Generic.List[string]]::new(); $script:OsWaitMinutes = 0
    $same = $OsState -and $TaskId -and $OsState.Task -eq $TaskId
    $script:OsCheckState = [pscustomobject]@{ Task = $TaskId; Deferred = $(if ($same) { [int]$OsState.Deferred } else { 0 }); Slot = $(if ($same -and $OsState.PSObject.Properties['Slot']) { [int]$OsState.Slot } else { 0 }); Repos = [ordered]@{} }
    $bound = [System.Collections.Generic.List[string]]::new()
    $only = @($Only | Where-Object { $_ })   # $null / empty = every image
    $seen = @()
    foreach ($repo in $script:Images.Keys) {
        if ($only.Count -and $repo -notin $only) { continue }
        $users = @($res.Keys | Where-Object { (Split-SitImage $res[$_].Image).Repo -eq $repo })
        if (-not $users) { continue }
        $imgs = @($users | ForEach-Object { $res[$_].Image } | Select-Object -Unique)
        if ($imgs.Count -ne 1) { throw "$repo runs $($imgs.Count) different images ($($imgs -join ', ')) - a session must align them first" }
        $cur = Split-SitImage $imgs[0]
        if ($cur.Registry -ne $acrHost) { throw "$repo runs from $($cur.Registry), not $acrHost - refused" }
        $d = $script:Images[$repo]
        # the target base: Microsoft's newest for the tag (internal), or EXACTLY the digest the signed release names (customer)
        $mcrRef = if ($ReleaseBases) { if (-not $ReleaseBases.Contains($repo)) { throw "the release names no base for $repo" }; "$($ReleaseBases[$repo])" } else { $d.tag }
        $mcr = Get-Manifest 'https://mcr.microsoft.com' $d.base $mcrRef
        $run = Get-Manifest "https://$acrHost" $repo $cur.Tag @{ Authorization = "Bearer $(Get-AcrToken $repo)" }
        if (-not $mcr.DiffIds.Count -or -not $run.DiffIds.Count) { throw "$repo`: no rootfs.diff_ids in an image config - cannot tell whether the base moved" }
        $baseCurrent = Test-SitBaseCurrent $mcr.DiffIds $run.DiffIds
        # the base did not move: on an image with a package manager, a simulated apt upgrade says whether Ubuntu security
        # updates are pending (Invardia 2026-11-27) - that alone is a reason to rebuild
        $osRun = $null; $osUntil = $null; $prev = $null; $reused = $false
        if ($baseCurrent -and $d.os) {
            # the earlier wake's run of THIS task and THIS image first; a new run only when there is none
            $prev = Get-SitOsCheckPrev $OsState $TaskId $repo $run.Digest
            if ($prev -and $prev.RunId) { $osRun = $prev.RunId; $reused = $true; Say "$repo OS check: reading the earlier wake's ACR run $osRun first ($($prev.Undecided) undecided wake(s) so far)" }
            else { $osRun = Start-OsCheck $repo $run.Digest }
            $osUntil = [datetime]::UtcNow.AddMinutes($script:OsCheckMinutes)
            $script:OsCheckState.Repos[$repo] = [pscustomobject]@{ RunId = $osRun; Digest = (Get-SitDigestShort $run.Digest); Undecided = $(if ($prev) { $prev.Undecided } else { 0 }) }
        }
        $seen += [pscustomobject]@{ Repo = $repo; Users = $users; Img = $imgs[0]; Cur = $cur; D = $d; Mcr = $mcr; Run = $run; BaseCurrent = $baseCurrent; OsRun = $osRun; OsUntil = $osUntil; Reused = $reused }
    }
    $waitFrom = [datetime]::UtcNow
    foreach ($s in $seen) {
        $repo = $s.Repo; $users = $s.Users; $imgs = @($s.Img); $cur = $s.Cur; $d = $s.D; $mcr = $s.Mcr; $run = $s.Run; $baseCurrent = $s.BaseCurrent
        $os = $null
        if ($s.OsRun) {
            $e = $script:OsCheckState.Repos[$repo]
            try {
                $w = Wait-OsCheck $repo $s.OsRun $s.OsUntil -Reused:$s.Reused -NotBefore $NotBefore
                if ($w.Outcome -eq 'gone') {
                    # the earlier run is not there any more: a new one now, waited for as usual
                    $e.RunId = Start-OsCheck $repo $run.Digest
                    $w = Wait-OsCheck $repo $e.RunId ([datetime]::UtcNow.AddMinutes($script:OsCheckMinutes))
                }
            } catch { [void]$script:OsCheckState.Repos.Remove($repo); throw }   # a real ACR end: its run is never read again
            if ($w.Outcome -eq 'checking') {
                # not decided this wake: no rebuild of THIS repo (the others go ahead); counted - the bound is the failure path
                $e.Undecided++
                # a Succeeded run whose log could not be read ended without an answer: the next wake starts a new run
                if ($w.Status -eq 'Succeeded') { $e.RunId = '' }
                if ($e.Undecided -ge $script:OsCheckMaxWakes) { $bound.Add("the OS check of $repo was not decided on $($e.Undecided) wakes in a row (last: $($w.Why), ACR run $($w.RunId))") }
                else { $script:OsUndecided.Add($repo); Say "$repo`: not decided (wake $($e.Undecided) of at most $($script:OsCheckMaxWakes))" }
                continue
            }
            $e.Undecided = 0
            $os = $w.Pending
        }
        $reason = Get-SitPatchReason $baseCurrent $os
        if (-not $reason) { Say "$repo`:$($cur.Tag) already on $($d.base):$($d.tag)@$($mcr.Digest)$(if ($d.os) { ', no pending Ubuntu security update' })"; continue }
        if ($reason -eq 'base moved') {
            $vNew = Get-SitDotnetVersion $mcr.Env; $vRun = Get-SitDotnetVersion $run.Env
            if ($vNew -and $vRun -and $vNew -lt $vRun) { Say "$repo`: MCR $($d.base):$($d.tag) has .NET $vNew, older than the running $vRun - never moved back"; continue }
        }
        Say "$repo`: $reason$(if ($null -ne $os) { " ($os pending)" })"
        $plan += [pscustomobject]@{ Repo = $repo; Users = $users; Current = $imgs[0]; CurrentDigest = $run.Digest; Base = "$($d.base):$($d.tag)@$($mcr.Digest)"; BaseDigest = $mcr.Digest; Tag = (New-SitPatchTag $cur.Tag $now)
            Reason = "$reason$(if ($null -ne $os) { " ($os pending)" })" }
    }
    # B L2: only the time the OS checks themselves waited may excuse a late build (Test-SitBuildWindow)
    if (@($seen | Where-Object OsRun).Count) { $script:OsWaitMinutes = ([datetime]::UtcNow - $waitFrom).TotalMinutes }
    # B-L3 (1.2.40 review, lane l42c): ONE bound for the wakes this task waits - a wake that ends with nothing to build because
    # an OS check is not decided counts in d, the same count a deferred build adds to (Invoke-SitBuildSwapProve); a wake that
    # builds starts it again. So undecided and deferred wakes together stay under the updater's 4 wakes.
    if ($script:OsUndecided.Count -and -not @($plan).Count -and $TaskId) {
        $script:OsCheckState.Deferred = [int]$script:OsCheckState.Deferred + 1
        if ($script:OsCheckState.Deferred -ge $script:OsCheckMaxWakes -and -not $bound.Count) { $bound.Add("task $TaskId has waited $($script:OsCheckState.Deferred) wakes in a row (OS checks not decided / builds deferred; the OS check of $($script:OsUndecided -join ', ') is still not decided)") }
    }
    # IMAGEPATCH-OSCHECK-BOUND: never "not decided" without end - the failure path (the caller keeps the state first)
    if ($bound.Count) { throw "$($bound -join '; ') - IMAGEPATCH-OSCHECK-BOUND: a failure now, never read as 0 pending" }
    @($plan)
}
function Save-SitOsCheckState {
    <# IMAGEPATCH-OSCHECK-BOUND: the OS check's state on caj-sit-updater's tag sit-patch-oscheck - written only when it changed
       ('' clears it). A state that cannot be kept THROWS (the failure path): an uncounted "not decided" would have no end. #>
    param([System.Collections.IDictionary]$Res, $State)
    $new = ConvertTo-SitOsCheckTag $State
    $old = if ($Res -and $Res.Contains('caj-sit-updater') -and $Res['caj-sit-updater'].Tags) { "$($Res['caj-sit-updater'].Tags[$script:OsCheckTagName])" } else { '' }
    if ($new -eq $old) { return }
    if ('caj-sit-updater' -notin $jobNames) { throw "the OS check state cannot be kept: caj-sit-updater is not in this job's scope" }
    try {
        $u = Get-Resource 'jobs' 'caj-sit-updater'; $img = "$($u.properties.template.containers[0].image)"
        Set-Image 'jobs' 'caj-sit-updater' $img @{ $script:OsCheckTagName = $new } $img
        if ($Res -and $Res.Contains('caj-sit-updater')) { $Res['caj-sit-updater'].Tags[$script:OsCheckTagName] = $new }
    } catch { throw "the OS check state could not be kept on caj-sit-updater: $((("$($_.Exception.Message)") -split "`n")[0])" }
}
function Get-SitPatchPlanKept {
    # Get-SitPatchPlanLive + the state kept on every outcome (a throw at the bound keeps the count first). A plan that is
    # due keeps the decided runs too (a deferred build reads them again at once); else only the undecided ones.
    # -InSlot (IMAGEPATCH-APT-TRANSIENT (d)): this wake is inside the task's build slot (or keeps one) - a wake that ends with an
    # OS check undecided (nothing to build) or failed keeps the slot for the next wake (k=1 on the tag)
    param([System.Collections.IDictionary]$Res, [datetime]$Now, [System.Collections.IDictionary]$ReleaseBases, [string]$TaskId, $OsState, [string[]]$Only = @(), [Nullable[datetime]]$NotBefore = $null, [switch]$InSlot)
    try { $p = @(Get-SitPatchPlanLive -Res $Res -Now $Now -ReleaseBases $ReleaseBases -TaskId $TaskId -OsState $OsState -Only $Only -NotBefore $NotBefore) }
    catch {
        if ($InSlot -and $TaskId -and $script:OsCheckState) { $script:OsCheckState | Add-Member -Force -NotePropertyName Slot -NotePropertyValue 1 }
        try { Save-SitOsCheckState $Res $script:OsCheckState } catch { Say "$($_.Exception.Message)" }; throw
    }
    if ($InSlot -and $TaskId -and -not $p.Count -and $script:OsUndecided.Count) { $script:OsCheckState.Slot = 1 }
    # B-L3 (lane l42c): every check decided and nothing due = no waiting wake: the count d starts again
    Save-SitOsCheckState $Res $(if ($p.Count) { $script:OsCheckState } else { Get-SitOsCheckHeldState $script:OsCheckState -ResetDeferred:(-not $script:OsUndecided.Count) })
    $p
}
function Invoke-SitBuildSwapProve {
    # build every moved image, swap (PATCH of the image only, each resource re-read first), prove; red = every resource
    # back. -> the exit code (0 released / nothing left, 4 rolled back or stopped)
    # -Hold: repos whose OS check is not decided yet (IMAGEPATCH-OSCHECK-BOUND (c)): the plan is built without them, and a
    # green proof keeps the task for them (Invoke-Proof -Hold)
    param([object[]]$Plan, [System.Collections.IDictionary]$Res, [string]$Tid, [string[]]$Hold = @())
    $plan = @($Plan); $res = $Res; $tid = $Tid
    # build every moved image at once (only now: a base really moved); the swap starts only with the whole proof's time left
    # a red after the full proof window still leaves 15 min for the rollback
    $swapBy = $budgetEnd.AddMinutes( - ($script:ProofMinutes + 15))
    $script:BuildDeferred = $false
    # B-L1 (1.2.40 review, lane l42c): the minutes left before the swap deadline go in too - too few for a build = deferred
    $win = Test-SitBuildWindow -ElapsedMinutes ([datetime]::UtcNow - $started).TotalMinutes -OsWaitMinutes $script:OsWaitMinutes -SwapLeftMinutes ($swapBy - [datetime]::UtcNow).TotalMinutes
    if ($win -eq 'late') { throw 'the run reached the build too late to build, swap and prove within its time' }
    if ($win -eq 'defer') {
        # IMAGEPATCH-OSCHECK-WAIT (lane l40b) + BOUND: late only because the OS checks waited = the build is due on the next
        # wake, which reads the same runs at once (task kept) - at most $OsCheckMaxWakes times in a row, then the failure path.
        # B-L3 (1.2.40 review, lane l42c): the count d is ONE bound for the waiting wakes of this task - a wake that ended with
        # its OS check not decided counts in it too (Get-SitPatchPlanLive), so undecided + deferred wakes never add up past it
        $st = $script:OsCheckState; if (-not $st) { $st = [pscustomobject]@{ Task = $tid; Deferred = 0; Repos = [ordered]@{} } }
        $st.Deferred = [int]$st.Deferred + 1
        Save-SitOsCheckState $res $st
        if ($st.Deferred -ge $script:OsCheckMaxWakes) { throw "the build of $(@($plan.Repo) -join ', ') was deferred on $($st.Deferred) wakes in a row (counting the wakes its OS check was not decided; the OS checks ended after the build window) - IMAGEPATCH-OSCHECK-BOUND: a failure now" }
        $script:BuildDeferred = $true; Say "a build is due ($(@($plan.Repo) -join ', ')), but the OS checks ended $([int]([datetime]::UtcNow - $started).TotalMinutes) min into this run, too late to build and swap by the deadline - built on the next wake (waiting wake $($st.Deferred) of at most $($script:OsCheckMaxWakes))"; return 0
    }
    # the build starts: only the undecided repos' runs are kept, the deferral count starts again
    Save-SitOsCheckState $res (Get-SitOsCheckHeldState $script:OsCheckState -ResetDeferred)
    if (@($Hold | Where-Object { $_ }).Count) { Say "building $(@($plan.Repo) -join ', ') now; the OS check of $(@($Hold | Where-Object { $_ }) -join ', ') is not decided - only that waits for the next wake" }
    foreach ($p in $plan) { $p | Add-Member RunId (Invoke-AcrBuild $p.Repo (New-SitPatchDockerfile $p.Repo "$acrHost/$($p.Repo)@$($p.CurrentDigest)" $p.BaseDigest) $p.Tag) }
    # each repository is cleaned right after ITS build succeeded (a failed other build does not keep its old tags)
    foreach ($p in $plan) { $p | Add-Member NewDigest (Wait-AcrBuild $p.RunId $swapBy); Say "built $($p.Repo):$($p.Tag) $($p.NewDigest) on $($p.Base)"; Start-AcrPurge ([ordered]@{ $p.Repo = @((Split-SitImage $p.Current).Tag, $p.Tag) }) 'after the build' }
    # sit-pkgrun (script packages, starts as root): the NEW image proves its isolation before any job moves to it (review A
    # 2026-11-27); a failed proof drops it from this patch (its jobs stay on the proven image) and opens a task
    foreach ($p in @($plan | Where-Object Repo -eq 'sit-pkgrun')) {
        $ok = Test-SitPkgIsolationImage "$acrHost/sit-pkgrun@$($p.NewDigest)"
        if (-not $ok) { $plan = @($plan | Where-Object { $_ -ne $p }); try { Open-Task "scheduleit image-patch: sit-pkgrun isolation self-test failed (task $tid)" "The rebuilt sit-pkgrun $($p.NewDigest) did not pass cloud/runner/Test-SitIsolation.ps1; its package jobs stay on the proven image. A session checks the image." "image-patch-pkgrun-isolation:scheduleit:$tid" } catch { Say "could not open the board task: $_" } }
    }
    if (-not $plan) { Say 'nothing left to swap'; return 0 }
    if ([datetime]::UtcNow -gt $swapBy) { throw 'the builds took too long to swap and prove within this run' }
    # recorded only for a build that goes on to the swap (a build past its deadline is rebuilt next run)
    Add-ReleaseStep $tid built ([datetime]::UtcNow) "$(@($plan).Count) image(s) built"
    $at = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); $repos = ($plan.Repo -join ',')
    $touched = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($p in $plan) {
            $newImage = "$acrHost/$($p.Repo):$($p.Tag)"
            $tags = [ordered]@{ 'sit-patch-task' = $tid; 'sit-patch-state' = 'proof'; 'sit-patch-repos' = $repos; 'sit-patch-at' = $at
                'sit-patch-prev' = $p.Current; 'sit-patch-new' = $newImage; 'sit-patch-olddigest' = $p.CurrentDigest; 'sit-patch-newdigest' = $p.NewDigest
                'sit-patch-base' = $p.Base; 'sit-patch-commit' = (Get-SitPayloadCommit (Split-SitImage $p.Current).Tag); 'sit-patch-reason' = $p.Reason }
            foreach ($n in $p.Users) {
                $touched.Add($n)   # before the PATCH: a PATCH that lands but fails its read-back is rolled back too
                Set-Image $res[$n].Kind $n $newImage $tags $p.Current
                $res[$n].Image = $newImage; $res[$n].Tags = @{} + $res[$n].Tags; foreach ($k in $tags.Keys) { $res[$n].Tags[$k] = $tags[$k] }
            }
        }
    } catch {
        $e = (("$($_.Exception.Message)") -split "`n")[0]
        # the rollback target is THIS patch's previous image (kept by the purge), never a tag left from an earlier patch
        foreach ($n in $touched) {
            $pp = @($plan | Where-Object { $n -in $_.Users })[0]
            $res[$n].Tags = @{} + $res[$n].Tags
            $res[$n].Tags['sit-patch-prev'] = $pp.Current; $res[$n].Tags['sit-patch-task'] = $tid; $res[$n].Tags['sit-patch-new'] = "$acrHost/$($pp.Repo):$($pp.Tag)"
            $res[$n].Tags['sit-patch-olddigest'] = $pp.CurrentDigest; $res[$n].Tags['sit-patch-newdigest'] = $pp.NewDigest; $res[$n].Tags['sit-patch-base'] = $pp.Base
            $res[$n].Tags['sit-patch-commit'] = (Get-SitPayloadCommit (Split-SitImage $pp.Current).Tag); $res[$n].Tags['sit-patch-reason'] = $pp.Reason
        }
        if ($e -match 'changed meanwhile') {
            # nothing was written to that one (a deploy or another run moved it): never roll it back over the other's image
            $touched.RemoveAt($touched.Count - 1)
            if (-not $touched.Count) { Say "STOP: $e"; Open-Task "scheduleit image-patch stopped (task $tid)" "caj-sit-imagepatch stopped before the swap, nothing changed: $e" "image-patch-stopped:scheduleit:$tid"; return 4 }
        }
        Say "RED (swap): $e"; Invoke-Rollback $res @($touched) $tid "the swap failed: $e"; return 4
    }
    Say "swapped $($touched -join ', '); proving it in this run"
    return (Invoke-Proof $res @($touched) @($plan.Repo) $tid -Hold $Hold)
}

# ---------------------------------------------------------------- a CUSTOMER install (1.2.23, Invardia ruling 2026-12-05)
function Receive-SitCustomerWake {
    <# Takes EVERY message off the install's own queue (sit-imagepatch) before anything else, and keeps only the ones whose
       signed release verifies (Test-SitPatchWake: Invardia's signature with the PINNED key, a four-part version). A message
       that does not verify is REFUSED and said - it never drives anything. -> the verified wakes #>
    if (-not $env:SIT_WAKE_ACCOUNT -or -not $env:SIT_WAKE_QUEUE) { Say 'wake: no queue configured - a customer install acts only on its updater''s signed wake'; return @() }
    $q = "https://$($env:SIT_WAKE_ACCOUNT).queue.core.windows.net/$($env:SIT_WAKE_QUEUE)"
    $ok = [System.Collections.Generic.List[object]]::new(); $taken = 0; $refused = 0
    $h = @{ Authorization = "Bearer $(Get-SitAccessToken -Resource 'Storage' -Auth $mi)"; 'x-ms-version' = '2023-11-03' }
    # the install's OWN channel only (1.2.32 review round 1, A2)
    $wakeKind = Get-SitPatchWakeKind "$env:SIT_CHANNEL"
    $verifyWake = { param($a, $b, $c) Test-SitSignedManifest -ManifestB64 $a -Signature $b -KeyId $c -Kind $wakeKind }.GetNewClosure()
    for ($i = 0; $i -lt 10; $i++) {
        $r = Invoke-WebRequest -Uri "$q/messages?numofmessages=32&visibilitytimeout=60" -Headers $h -SkipHttpErrorCheck -TimeoutSec 30
        if ([int]$r.StatusCode -ne 200) { throw "get messages -> HTTP $([int]$r.StatusCode)" }
        $xml = (ConvertFrom-SitContent $r.Content).TrimStart([char]0xFEFF).Trim()
        if (-not $xml) { break }
        $msgs = @(([xml]$xml).QueueMessagesList.QueueMessage | Where-Object { $_ })
        if (-not $msgs) { break }
        foreach ($m in $msgs) {
            try { $ok.Add((Test-SitPatchWake -Body "$($m.MessageText)" -AllowedHost ([uri]$inv).Host -Verify $verifyWake)) }
            catch { $refused++; Say "REFUSED a wake message: $((("$($_.Exception.Message)") -split "`n")[0]) - only a release with Invardia's signature drives this job" }
            $d = Invoke-WebRequest -Method DELETE -Uri (Get-SitWakeDeleteUri $q "$($m.MessageId)" "$($m.PopReceipt)") -Headers $h -SkipHttpErrorCheck -TimeoutSec 30
            if ([int]$d.StatusCode -notin 204, 404) { throw "delete message -> HTTP $([int]$d.StatusCode)" }
            $taken++
        }
    }
    Say "wake: $taken message(s) taken off $($env:SIT_WAKE_QUEUE), $($ok.Count) verified, $refused refused"
    @($ok)
}
function Get-SitReleaseFiles([string]$ArchivePath, [string]$Version, [string]$WorkDir, [switch]$Code) {
    # -Code (RING0-REAL-IMAGES-1 (c), 1.2.48): a CODE release - it must NOT carry image-only.json (an image update never comes as
    # a code release), and its cloud part repo/ is the source the images are built from
    # the VERIFIED archive (its SHA-256 is the signed one) -> image-only.json + the three Dockerfiles from its cloud part.
    # ARCHIVE-READERS-BOTH (1.2.37): unpacked with no entry outside its folder, then the layout decided - never guessed: the
    # zip of zips carries cloud-<v>.zip; a FLAT release tree has it built from its files (ConvertFrom-SitPublicTree, the
    # same staging), so the self-update and the Dockerfiles come from the same cloud part either way
    $x = Join-Path $WorkDir 'a'; Expand-SitZipSafe -Path $ArchivePath -DestinationPath $x
    $lay = Get-SitReleaseLayout -Dir $x -Version $Version -Name "the signed release $Version"
    $io = Join-Path $lay.Root 'image-only.json'
    $doc = $null
    if ($Code) { if (Test-Path -LiteralPath $io -PathType Leaf) { throw "the signed release $Version carries image-only.json - an image update is never applied as a code release" } }
    else {
        if (-not (Test-Path -LiteralPath $io -PathType Leaf)) { throw "the signed release $Version carries no image-only.json - it is not an image-only release" }
        $doc = Get-Content -LiteralPath $io -Raw | ConvertFrom-Json
    }
    $cz = Join-Path $x "cloud-$Version.zip"
    if ($lay.Layout -eq 'flat') {
        $pd = Join-Path $WorkDir 'p'
        $cz = (ConvertFrom-SitPublicTree -TreeDir $x -OutDir $pd -Version $Version -Part cloud).Cloud
    }
    if (-not (Test-Path -LiteralPath $cz -PathType Leaf)) { throw "the signed release has no cloud-$Version.zip" }
    $c = Join-Path $WorkDir 'c'; Expand-SitZipSafe -Path $cz -DestinationPath $c
    $texts = [ordered]@{}
    foreach ($p in $script:ImageDockerfiles.Values) { $f = Join-Path $c "repo/$p"; if (Test-Path -LiteralPath $f -PathType Leaf) { $texts[$p] = Get-Content -LiteralPath $f -Raw } }
    # the release's commit (the archive's COMMIT, signed with it) and its cloud part: the self-update's source (1.2.31 (f))
    $cm = Join-Path $lay.Root 'COMMIT'
    [pscustomobject]@{ Doc = $doc; Dockerfiles = $texts; CloudDir = $c; Commit = $(if (Test-Path -LiteralPath $cm -PathType Leaf) { "$(Get-Content -LiteralPath $cm -Raw)".Trim() } else { '' }) }
}
function Get-SitSelfImageNow {
    # what THIS job runs now (its own GET - the 1.2.31 right); '' when it cannot be read (an install before the right)
    try { "$((Get-Resource 'jobs' $script:SelfJob).properties.template.containers[0].image)" }
    catch { Say "self-update: this job cannot read its own definition ($((("$($_.Exception.Message)") -split "`n")[0])) - the installer grants the right (1.2.31)"; '' }
}
function Update-SitSelfKeep {
    # the clean-up's extra keep list (customer): SIT_PATCH_KEEP + what this job runs now (Get-SitSelfKeep; 1.2.33: current
    # only, no N-1) + a PENDING self-update image (Get-SitSelfPending, kept only when it is in the registry). Its own image
    # comes from its GET, never only from SIT_SELF_IMAGE: after a self-update that env still names the deployed image
    $marker = try { ConvertFrom-SitSelfTag (Get-Resource 'jobs' 'caj-sit-updater').tags } catch { $null }
    $own = Get-SitSelfImageNow
    $self = @(Get-SitSelfKeep -OwnImage $own -EnvSelf "$env:SIT_SELF_IMAGE" -AcrHost $acrHost)
    $script:KeepExtra = @(@("$env:SIT_PATCH_KEEP" -split ',') + $self | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $script:KeepPending = @(Get-SitSelfPending -Marker $marker -OwnImage $own -AcrHost $acrHost)
}
function Set-SitSelfRecord([hashtable]$Tags) {
    # the self-update's marker / record on caj-sit-updater's tags (the release record's place, read by the updater: the
    # heartbeat's setupStep image-patch-self). A record that cannot be written stops the self-update.
    if ('caj-sit-updater' -notin $jobNames) { throw "the self-update record cannot be written: caj-sit-updater is not in this job's scope" }
    $u = Get-Resource 'jobs' 'caj-sit-updater'; $img = "$($u.properties.template.containers[0].image)"
    Set-Image 'jobs' 'caj-sit-updater' $img $Tags $img
}
function Invoke-SitSelfBuild([string]$Dir, [string]$Tag) {
    # the ACR quick build of sit-imagepatch:<tag> from -Dir (Dockerfile, the entry, ScheduleIT.Common) -> the image digest
    $tgz = "$Dir.tar.gz"
    try {
        & tar -czf $tgz -C $Dir . ; if ($LASTEXITCODE) { throw 'tar failed' }
        $up = Invoke-SitRest -Method POST -Uri "$arm$acrId/listBuildSourceUploadUrl?api-version=2019-06-01-preview" -Auth $mi
        Invoke-WebRequest -Method PUT -Uri $up.uploadUrl -InFile $tgz -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
    } finally { Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue }
    $run = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $mi -Body @{
        type = 'DockerBuildRequest'; sourceLocation = $up.relativePath; dockerFilePath = 'Dockerfile'; imageNames = @("$($script:SelfRepo):$Tag")
        isPushEnabled = $true; noCache = $true; platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 1200 }
    Say "self-update: ACR build $($run.properties.runId) for $($script:SelfRepo):$Tag"
    Wait-AcrBuild $run.properties.runId ([datetime]::UtcNow.AddMinutes(20))
}
function Wait-SitSelfJob([string]$Image) {
    # this job's own definition read back Succeeded on -Image (at most 3 min) -> the GET
    for ($i = 0; $i -lt 36; $i++) {
        Start-Sleep 5
        $b = Get-Resource 'jobs' $script:SelfJob; $st = "$($b.properties.provisioningState)"
        if ($st -eq 'Failed') { throw "$($script:SelfJob) provisioning Failed on $Image" }
        if ($st -eq 'Succeeded' -and "$($b.properties.template.containers[0].image)" -eq $Image) { return $b }
    }
    throw "$($script:SelfJob) does not read back Succeeded on $Image"
}
function Invoke-SitSelfUpdate {
    <# 1.2.31 (f): the self-update from the VERIFIED release (Test-SitPatchWake + Assert-SitArchive ran first). -> updated |
       skipped | rolledback | failed. Only 'updated' ends the run; the other jobs are patched on the next wake by the new
       image. A refused or failed self-update is said loudly, recorded, and this run goes on with its current code. #>
    param([Parameter(Mandatory)]$Wake, [Parameter(Mandatory)][string]$CloudDir, [AllowEmptyString()][string]$Commit = '')
    $src = Join-Path $CloudDir 'repo'
    $has = (Test-Path -LiteralPath (Join-Path $src 'deploy/image-patch/Dockerfile') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $src 'deploy/image-patch/Invoke-SitImagePatch.ps1') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $src 'src/ScheduleIT.Common/ScheduleIT.Common.psm1') -PathType Leaf)
    $marker = ConvertFrom-SitSelfTag (Get-Resource 'jobs' 'caj-sit-updater').tags
    $own = Get-SitSelfImageNow
    $plan = Get-SitSelfUpdatePlan -Commit $Commit -OwnImage $own -AcrHost $acrHost -WakeSequence ([long]$Wake.Sequence) -Marker $marker -HasFiles $has -ReleaseVersion "$($Wake.Version)" -OwnVersion "$($script:OwnVersion)"
    if (-not $plan.Due) { Say "self-update: not needed - $($plan.Why)"; return 'skipped' }
    Say "self-update: $($plan.Why)"
    # the marker FIRST: one self-update per release sequence, also when this run dies part-way
    Set-SitSelfRecord (New-SitSelfTags -Sequence ([long]$Wake.Sequence) -State started -Commit $plan.Tag -Prev $plan.PrevTag -Why "building $($plan.Image)")
    $uri = "$arm$rgId/providers/Microsoft.App/jobs/$($script:SelfJob)?api-version=2025-01-01"
    $saved = $null
    try {
        # 1.2.31 review L2: the release's own image-patch Dockerfile builds only on a base pinned by @sha256 (as the three
        # image Dockerfiles, Get-SitReleaseBaseDigests) - else refused before anything is built
        $selfBase = Get-SitSelfBaseDigest (Get-Content -LiteralPath (Join-Path $src 'deploy/image-patch/Dockerfile') -Raw)
        $ctx = Join-Path ([IO.Path]::GetTempPath()) "sitself-$($plan.Tag)-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        try {
            New-Item -ItemType Directory -Force $ctx | Out-Null
            Copy-Item -LiteralPath (Join-Path $src 'deploy/image-patch/Dockerfile'), (Join-Path $src 'deploy/image-patch/Invoke-SitImagePatch.ps1') -Destination $ctx
            Copy-Item -LiteralPath (Join-Path $src 'src/ScheduleIT.Common') -Destination (Join-Path $ctx 'ScheduleIT.Common') -Recurse
            # the code version the new image runs = the SIGNED release's version (1.2.31 review L1: its next self-update refuses
            # this release or an older one)
            Set-Content -LiteralPath (Join-Path $ctx 'VERSION') -Value "$($Wake.Version)" -Encoding ascii
            $digest = Invoke-SitSelfBuild $ctx $plan.Tag
        } finally { Remove-Item -LiteralPath $ctx -Recurse -Force -ErrorAction SilentlyContinue }
        Say "self-update: built $($plan.Image) ($digest)"
        # GET, then PATCH of its OWN job with ONLY the image changed - the same body as the swap of the other jobs
        # (New-SitImagePatchBody; SELF-UPDATE-PATCH 1.2.37: the full PUT it sent before carried environmentId, which needs
        # managedEnvironments/join/action - HTTP 403 at every customer on 2026-12-09). 2025-01-01: an older version drops the
        # scale rule's identity.
        $saved = Get-Resource 'jobs' $script:SelfJob
        if ("$($saved.properties.template.containers[0].image)" -ne $own) { $saved = $null; throw "$($script:SelfJob) changed meanwhile (runs $($own)) - nothing written" }
        Invoke-SitRest -Method PATCH -Uri $uri -Auth $mi -Body (New-SitImagePatchBody -Resource $saved -Image $plan.Image -Name $script:SelfJob) | Out-Null
        $now = Wait-SitSelfJob $plan.Image
        $diff = @(Compare-SitSelfJob -Saved $saved -Now $now -Image $plan.Image)
        if ($diff.Count) {
            Say "self-update: the read-back differs from the saved definition ($($diff -join '; ')) - the saved template is put back"
            Invoke-SitRest -Method PATCH -Uri $uri -Auth $mi -Body (New-SitImagePatchBody -Resource $saved -Image $own -Name $script:SelfJob) | Out-Null
            $back = Wait-SitSelfJob $own
            # a PATCH puts back only the template; anything else that differs is said (support redeploys the job)
            $left = @(Compare-SitSelfJob -Saved $saved -Now $back -Image $own)
            $why = "self-update refused / rolled back: $($diff[0])$(if ($diff.Count -gt 1) { " (+$($diff.Count - 1) more)" }); back on $own$(if ($left.Count) { " - NOT all back ($($left[0])): support redeploys the job (Deploy-SitImagePatchJob)" })"
            Set-SitSelfRecord (New-SitSelfTags -Sequence ([long]$Wake.Sequence) -State rolledback -Commit $plan.Tag -Prev $plan.PrevTag -Why $why)
            Say "SELF-UPDATE REFUSED / ROLLED BACK: $why - this run patches with its current code"
            return 'rolledback'
        }
        # the record ok + the image record of this job (1.2.31 review M1: read back above; built on the release's pinned base)
        Set-SitSelfRecord ((New-SitSelfTags -Sequence ([long]$Wake.Sequence) -State ok -Commit $plan.Tag -Prev $plan.PrevTag -Why "runs $($plan.Image); trigger, scale rule, identity and timeout read back unchanged") +
            (ConvertTo-SitImageRecordTags (New-SitImageRecord -Repo $script:SelfRepo -Tag $plan.Tag -Base $selfBase -Components @($script:SelfJob) -By 'imagepatch-self')))
        Say "self-update OK: $($script:SelfJob) runs $($plan.Image) (was $own); trigger, scale rule, identity and timeout read back unchanged"
        # the registry keeps ONLY the image this job now runs (1.2.33, IMAGE-PRUNE "only the current"; rollback = roll
        # forward): the one keep set (Update-SitSelfKeep), the new image intended - never the image it ran before
        Update-SitSelfKeep
        $null = Invoke-SitRegistryClean -When 'after the self-update' -Repos @($script:SelfRepo) -Intended ([ordered]@{ $script:SelfRepo = @($plan.Tag) })
        Say "self-update: $($script:PurgeResult)"
        'updated'
    } catch {
        $e = (("$($_.Exception.Message)") -split "`n")[0]
        # a PATCH that went out but did not read back: the saved template is put back (it is what ran before)
        if ($saved) {
            try { $cur = Get-Resource 'jobs' $script:SelfJob; if ("$($cur.properties.template.containers[0].image)" -ne $own) { Invoke-SitRest -Method PATCH -Uri $uri -Auth $mi -Body (New-SitImagePatchBody -Resource $saved -Image $own -Name $script:SelfJob) | Out-Null; $null = Wait-SitSelfJob $own; Say "self-update: the saved template is back ($own)" } }
            catch { Say "self-update: the saved definition could NOT be put back: $((("$($_.Exception.Message)") -split "`n")[0]) - support redeploys the job (Deploy-SitImagePatchJob)" }
        }
        Say "SELF-UPDATE REFUSED / ROLLED BACK: $e - this run patches with its current code"
        try { Set-SitSelfRecord (New-SitSelfTags -Sequence ([long]$Wake.Sequence) -State failed -Commit $plan.Tag -Prev $plan.PrevTag -Why "self-update refused / rolled back: $e") } catch { Say "the self-update record could not be written: $((("$($_.Exception.Message)") -split "`n")[0])" }
        'failed'
    }
}
function Invoke-SitCustomerPatch {
    <# One run at a customer install: the signed release FIRST (nothing is read or changed before it verifies), then the
       same rebuild / swap / proof / rollback as the vendor's install, on EXACTLY the bases the release names, then the
       image prune. The outcome is on the resources' tags (sit-patch-task = rel-<version>, sit-patch-state, sit-patch-why,
       sit-patch-prune on caj-sit-updater), which the updater audits and reports. -> exit code #>
    $w = Select-SitPatchWake @(Receive-SitCustomerWake)
    if (-not $w) { Say 'no verified image-only release in the wake: nothing to do'; return 0 }
    # RING0-REAL-IMAGES-1 (c) (1.2.48): a signed CODE release - its images are built from source (the image-only path below is unchanged)
    if ("$($w.Kind)" -eq 'code') { return (Invoke-SitCodeRelease $w) }
    Say "image-only release $($w.Version) (sequence $($w.Sequence), ring $($w.Ring)): Invardia's signature verified with the pinned key"
    # the replay rule (UPDATE-1.2; security review of 75e54db, LOW-1): a fresh wake, and never a release at or below the
    # last one this install applied (its release record on caj-sit-updater); the same release done before = its record again
    if (-not (Test-SitWakeFresh $w.At)) { Say "REFUSED: the wake for $($w.Version) is not fresh (sent $($w.At)) - the updater sends a new one at its next run"; return 0 }
    $lt = Get-SitLastRelease
    $rv = Get-SitReplayVerdict -LastVersion $lt.Version -LastSequence $lt.Sequence -LastState $lt.State -LastTaskId $lt.TaskId -Wake $w
    $script:tid = $w.TaskId; $tid = $w.TaskId; $script:PruneSwitch = $w.Prune; $script:PatchVersion = $w.Version; $script:PatchSequence = $w.Sequence
    $script:PatchName = 'the image update'   # SEC-LANGUAGE-1: named by Microsoft's image once the release's bases are read, never by the four-part number
    if ($rv.Done) { Say "$($script:PatchName): $($rv.Why) - its release record is written again"; Set-SitReleaseRecord $tid $lt.State "$($lt.Why)" -KeepPrune; return 0 }
    if (-not $rv.Go) { Say "REFUSED: $($rv.Why)"; return 0 }
    # this job's own image in the clean-up's keep set: what it runs now, from its own GET (1.2.33: current only) + a pending
    # self-update image
    Update-SitSelfKeep
    Set-SitReleaseRecord $tid 'running' "applying the signed image update ($($rv.Why))"   # the updater spends no wake while this runs
    $work = Join-Path ([IO.Path]::GetTempPath()) "sitpatch-$tid-$([guid]::NewGuid().ToString('N').Substring(0, 8))"; New-Item -ItemType Directory -Force $work | Out-Null   # this run's own (1.2.29)
    $selfDone = $false
    try {
        # the archive by the release's own download link, accepted only when its bytes are the signed ones (SHA-256, size)
        $url = if ($w.DownloadUrl.StartsWith('/')) { "$inv$($w.DownloadUrl)" } else { $w.DownloadUrl }
        $a = Join-Path $work "scheduleit-$($w.Version).zip"
        # at most the signed size (or 200 MB, Invardia's archive limit), from Invardia's host only (security review LOW-2)
        $cap = if ($w.Manifest.PSObject.Properties['size'] -and [long]$w.Manifest.size -gt 0) { [long]$w.Manifest.size } else { 200MB }
        $code = Save-SitCappedDownload -Uri $url -OutFile $a -MaxBytes $cap
        if ($code -ne 200) { Say "the release's download link answered HTTP $code (a link lives 15 min) - nothing done; the updater sends a fresh one at its next run"; Set-SitReleaseRecord $tid 'failed' "the download link answered HTTP $code"; return 0 }
        Assert-SitArchive -Path $a -Manifest $w.Manifest
        $rf = Get-SitReleaseFiles $a $w.Version $work
        $from = Test-SitImageOnlyDoc -Doc $rf.Doc -Version $w.Version
        $bases = Get-SitReleaseBaseDigests $rf.Dockerfiles
        $script:PatchName = Get-SitImageUpdateLabel (Get-SitImageUpdateName -Digests @($bases.Values))
        Say "release $($w.Version) patches $from; its bases: $(@($bases.Keys | ForEach-Object { "$_ $($bases[$_].Substring(0, 19))" }) -join ', ')"
        # 1.2.31 (f): the SELF-UPDATE first, from this verified release's own image patch folder - never while a patch is in
        # proof (that is proven first; the next wake of this release updates). On success this run ends here: the next wake
        # patches the other jobs with the new code.
        $inProof = try { @((Get-SitPatchState (Read-All)).Live) } catch { @('unknown') }
        if ($inProof.Count) { Say "self-update: a patch is in proof ($($inProof -join ', ')) - it is proven first; the self-update waits for the next wake" }
        elseif (@(Invoke-SitSelfUpdate -Wake $w -CloudDir $rf.CloudDir -Commit $rf.Commit)[-1] -eq 'updated') { $selfDone = $true }
    } finally { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
    if ($selfDone) {
        # the release record goes back to what it was before this run's 'running', so the updater wakes the NEW image for this
        # release at its next run (it never waits 65 min on a run that has ended)
        Restore-SitReleaseRecord $lt
        Say "self-update done: the next wake patches the images of $($w.Version) with the new code"
        return 0
    }
    $res = Read-All
    $state = Get-SitPatchState $res
    if ($state.Tasks.Count -gt 1) { throw "resources are in proof for $($state.Tasks.Count) releases ($($state.Tasks -join ', ')) - support must sort it out" }
    # a live patch (a run that was killed or timed out) is proven first, whichever release it was
    # IMAGEPATCH-OSCHECK-BOUND: the earlier wakes' OS check runs and counts (caj-sit-updater's sit-patch-oscheck)
    $osState = ConvertFrom-SitOsCheckTag $(if ($res.Contains('caj-sit-updater') -and $res['caj-sit-updater'].Tags) { "$($res['caj-sit-updater'].Tags[$script:OsCheckTagName])" } else { '' })
    if ($state.Live) {
        $lv = "$($state.Tasks[0])"; $code = Invoke-Proof $res $state.Live $state.Repos $lv -Hold @(Get-SitOsCheckHeld $osState $lv)
        if ($script:PartialRelease) { Restore-SitReleaseRecord $lt; return 0 }   # proven; the held repo is decided on the next wake
        Set-SitReleaseRecord $lv $(if ($code -eq 0) { 'released' } else { 'rolledback' }) $script:LastWhy; return $code
    }
    # a partial release (IMAGEPATCH-OSCHECK-BOUND (c)): released for the repos that moved, an undecided repo still held - the
    # release goes on for that repo only
    $osHeld = @(Get-SitOsCheckHeld $osState $tid)
    # A-L2 (1.2.40 review, lane l42c): the resources' own partial mark too (a lost sit-patch-oscheck tag never ends it early)
    $markHeld = @(Get-SitPartialHeld $res $tid)
    if ($state.Done.Contains($tid) -and $state.Done[$tid] -eq 'released' -and -not $osHeld.Count -and $markHeld.Count) { Say "a partial release of $($script:PatchName) still holds $($markHeld -join ', ') (its resources' mark; no undecided OS check on record) - decided now"; $osHeld = $markHeld }
    $partial = $state.Done.Contains($tid) -and $state.Done[$tid] -eq 'released' -and $osHeld.Count -gt 0
    # B-L2 (1.2.40 review): a later wake of a partial release that fails says part of it is out (the 'failed' record)
    if ($partial) { $script:PartialNote = Get-SitPartialNote $res $tid $osHeld }
    # done before, but the record was lost (product review of 75e54db): written again, never a silent return
    if ($state.Done.Contains($tid) -and -not $partial) { Say "$($script:PatchName) is already $($state.Done[$tid]) on this install - its release record is written again"; Set-SitReleaseRecord $tid $state.Done[$tid] "already $($state.Done[$tid]) (the resources' tags)" -KeepPrune; return 0 }
    # A-L1 (1.2.40 review): a customer release names no start time - the reuse is bounded by the run's age alone
    $plan = @(Get-SitPatchPlanKept -Res $res -Now ([datetime]::UtcNow) -ReleaseBases $bases -TaskId $tid -OsState $osState -Only $(if ($partial) { $osHeld } else { @() }))
    if (-not $plan -and $script:OsUndecided.Count) {
        # IMAGEPATCH-OSCHECK-WAIT (lane l40b): not decided this wake - the release record goes back to what it was before this
        # run's 'running' (as after a self-update), so the updater wakes again at its next run; never 'released' or 'failed'.
        # BOUND: counted on sit-patch-oscheck; the wake that reaches $OsCheckMaxWakes throws above = the 'failed' record
        Restore-SitReleaseRecord $lt
        Say "not decided this wake: the OS check of $($script:OsUndecided -join ', ') is still running - the next wake of $($script:PatchName) decides"
        return 0
    }
    # B (1.2.40) LOW: the 'started' line only on a wake that goes on to a step
    if (-not $partial) { Add-ReleaseStep $tid started ([datetime]::UtcNow) "$($script:PatchName): Invardia's signature verified" }
    if (-not $plan) {
        # nothing to rebuild: every image is on the release's bases already. Recorded (the release record), then the clean-up
        # (the install is healthy on this release)
        # B-L4 (1.2.40 review, lane l42c): after a PARTIAL release the images WERE rebuilt (earlier wake) - said so, never
        # "every image is already on ..."
        $onWhat = $script:PatchName -replace '^the image update to ', ''
        $doneWhy = if ($partial) { "rebuilt earlier and proven on $onWhat; the OS check of $($osHeld -join ', ') decided afterwards: nothing more to rebuild" } else { "nothing to rebuild: every image is already on $onWhat" }
        Set-SitReleaseRecord $tid 'released' $doneWhy
        Invoke-SitImagePrune $(if ($partial) { 'after the release' } else { 'after the release (nothing rebuilt)' }) $tid
        Set-SitReleaseRecord $tid 'released' $doneWhy
        Close-Task $tid "$(if ($partial) { "released: $doneWhy" } else { "nothing to rebuild: every running image is already on $onWhat" }); $($script:PurgeResult)"
        return 0
    }
    $code = Invoke-SitBuildSwapProve $plan $res $tid -Hold @($script:OsUndecided)
    # the build is due on the next wake (lane l40b, bounded), or a partial release waits for its undecided repo: the record back
    if ($script:BuildDeferred -or $script:PartialRelease) { Restore-SitReleaseRecord $lt; return 0 }
    Set-SitReleaseRecord $tid $(if ($code -eq 0) { 'released' } else { 'rolledback' }) $(if ($code -eq 0) { "rebuilt $(@($plan.Repo) -join ', ') on $($script:PatchName -replace '^the image update to ', ''), proven" } else { $script:LastWhy })
    $code
}
function Invoke-SitSourceBuild([string]$ContextDir, [string]$Dockerfile, [string]$Repo, [string]$Tag) {
    # an ACR quick build FROM SOURCE (RING0-REAL-IMAGES-1 (c)): the context folder as one upload (ACR consumes an uploaded source,
    # so one upload per build), the Dockerfile inside it, pushed as <repo>:<tag> in this install's own registry -> the run id
    $tgz = Join-Path ([IO.Path]::GetTempPath()) "sitcode-$Repo-$Tag-$([guid]::NewGuid().ToString('N').Substring(0, 8)).tar.gz"
    try {
        & tar -czf $tgz -C $ContextDir . ; if ($LASTEXITCODE) { throw 'tar failed' }
        $up = Invoke-SitRest -Method POST -Uri "$arm$acrId/listBuildSourceUploadUrl?api-version=2019-06-01-preview" -Auth $mi
        Invoke-WebRequest -Method PUT -Uri $up.uploadUrl -InFile $tgz -Headers @{ 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
    } finally { Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue }
    $run = Invoke-SitRest -Method POST -Uri "$arm$acrId/scheduleRun?api-version=2019-06-01-preview" -Auth $mi -Body @{
        type = 'DockerBuildRequest'; sourceLocation = $up.relativePath; dockerFilePath = $Dockerfile; imageNames = @("${Repo}:$Tag")
        isPushEnabled = $true; noCache = $true; platform = @{ os = 'Linux'; architecture = 'amd64' }; timeout = 1500 }
    Say "ACR build $($run.properties.runId) for ${Repo}:$Tag from the release's source"
    "$($run.properties.runId)"
}
function Invoke-SitCodeBuildSwapProve {
    <# RING0-REAL-IMAGES-1 (c): build every due image of the CODE release from source, then swap (each resource re-read first; its
       own previous image and env kept on its tags for the rollback) and prove in this run. Any build failure, a refused
       isolation self-test, or too little time = NOTHING swapped (a throw: the release record 'failed', the updater wakes again,
       the job code stays). A failed swap or a red proof = every image back (Invoke-Rollback). -> 0 released / 4 rolled back #>
    param([object[]]$Plan, [System.Collections.IDictionary]$Res, [string]$Tid, [string]$RepoDir, [System.Collections.IDictionary]$Bases, [string]$Commit, [string]$Version, [string]$WorkDir)
    $swapBy = $budgetEnd.AddMinutes( - ($script:ProofMinutes + 15))
    if (($swapBy - [datetime]::UtcNow).TotalMinutes -lt $script:BuildMinMinutes) { throw "the run reached the build too late to build, swap and prove the code release within its time - the next wake builds" }
    $fam = @{ 'sit-jobs' = 'jobs'; 'sit-pkgrun' = 'jobs'; 'sit-web' = 'web' }
    $file = @{ 'sit-jobs' = 'Dockerfile'; 'sit-pkgrun' = 'Dockerfile.pkgrun'; 'sit-web' = 'Dockerfile' }
    $ctx = @{}
    foreach ($p in $Plan) {
        $f = $fam[$p.Repo]
        if (-not $ctx.Contains($f)) { $ctx[$f] = New-SitCodeBuildContext -RepoDir $RepoDir -Family $f -OutDir (Join-Path $WorkDir "ctx-$f") -Version $Version }
        # always built (never a tag already in the registry: only a build of THIS run is known to come from the signed source)
        $p | Add-Member -Force RunId (Invoke-SitSourceBuild $ctx[$f] $file[$p.Repo] $p.Repo $p.Tag)
    }
    foreach ($p in @($Plan | Where-Object { $_.RunId })) { $p | Add-Member -Force NewDigest (Wait-AcrBuild $p.RunId $swapBy); Say "built $($p.Repo):$($p.Tag) $($p.NewDigest) from the release's source" }
    # sit-pkgrun (script packages, starts as root): the new image proves its isolation before ANYTHING moves - for a code release a
    # failed proof stops the whole release (its code would run on images of two commits)
    foreach ($p in @($Plan | Where-Object Repo -eq 'sit-pkgrun')) {
        if (-not (Test-SitPkgIsolationImage "$acrHost/sit-pkgrun@$($p.NewDigest)")) { throw "the release's sit-pkgrun $($p.NewDigest) did not pass cloud/runner/Test-SitIsolation.ps1 - nothing swapped (the job code and the images stay)" }
    }
    if ([datetime]::UtcNow -gt $swapBy) { throw 'the builds took too long to swap and prove within this run - nothing swapped; the next wake uses the images built' }
    Add-ReleaseStep $Tid built ([datetime]::UtcNow) "$(@($Plan).Count) image(s) built from the release's source"
    $at = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); $repos = (@($Plan.Repo) -join ',')
    $touched = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($p in $Plan) {
            $newImage = "$acrHost/$($p.Repo):$($p.Tag)"
            $d = $script:Images[$p.Repo]
            foreach ($n in $p.Users) {
                $cur = "$($Res[$n].Image)"
                $setEnv = New-SitCodeSwapEnv -Kind $Res[$n].Kind -Version $Version -Commit $Commit
                $prevEnv = ConvertTo-SitPrevEnvTag (Get-SitTemplateEnvValues (Get-Resource $Res[$n].Kind $n) @($setEnv.Keys))
                $tags = [ordered]@{ 'sit-patch-task' = $Tid; 'sit-patch-state' = 'proof'; 'sit-patch-repos' = $repos; 'sit-patch-at' = $at
                    'sit-patch-prev' = $cur; 'sit-patch-new' = $newImage; 'sit-patch-olddigest' = '-'; 'sit-patch-newdigest' = $p.NewDigest
                    'sit-patch-base' = "mcr.microsoft.com/$($d.base):$($d.tag)@$($Bases[$p.Repo])"; 'sit-patch-commit' = $p.Tag; 'sit-patch-reason' = "code release $Version"
                    'sit-patch-prevenv' = $prevEnv }
                $touched.Add($n)   # before the PATCH: a PATCH that lands but fails its read-back is rolled back too
                $Res[$n].Tags = @{} + $Res[$n].Tags; foreach ($k in $tags.Keys) { $Res[$n].Tags[$k] = $tags[$k] }
                Set-Image $Res[$n].Kind $n $newImage $tags $cur $setEnv
                $Res[$n].Image = $newImage
            }
        }
    } catch {
        $e = (("$($_.Exception.Message)") -split "`n")[0]
        if ($e -match 'changed meanwhile') {
            # nothing was written to that one (a deploy or another run moved it): never roll it back over the other's image
            $touched.RemoveAt($touched.Count - 1)
            if (-not $touched.Count) { Say "STOP: $e"; throw "stopped before the swap, nothing changed: $e" }
        }
        Say "RED (swap): $e"; Invoke-Rollback $Res @($touched) $Tid "the swap failed: $e"; return 4
    }
    Say "swapped $($touched -join ', ') to the code release $Version's images; proving it in this run (the job code moves after the proof)"
    Invoke-Proof $Res @($touched) @($Plan.Repo) $Tid
}
function Invoke-SitCodeRelease {
    <# RING0-REAL-IMAGES-1 (c) (1.2.48, lane l48h): one run for a signed CODE release (Test-SitPatchWake verified it with the pinned
       key). The replay rule, the archive by its link (signed SHA-256 and size), the release's Dockerfiles checked
       (Test-SitCodeDockerfiles), the self-update first (the existing rule - it ends the run, the next wake goes on), then the
       images FROM SOURCE at the release commit, the swap and the proof, recorded on caj-sit-updater's tags (code-<v>): the updater
       moves the job-code pointers only on 'released'. Any doubt before the swap = nothing changed and the record says why. -> exit code #>
    param([Parameter(Mandatory)]$Wake)
    $w = $Wake
    if (-not (Test-SitWakeFresh $w.At)) { Say "REFUSED: the wake for the code release $($w.Version) is not fresh (sent $($w.At)) - the updater sends a new one at its next run"; return 0 }
    $lt = Get-SitLastRelease
    $rv = Get-SitCodeReplayVerdict -LastTaskId $lt.TaskId -LastSequence $lt.Sequence -LastState $lt.State -Wake $w
    $script:tid = $w.TaskId; $tid = $w.TaskId; $script:PruneSwitch = $w.Prune; $script:PatchVersion = $w.Version; $script:PatchSequence = $w.Sequence
    $script:PatchName = "the code release $($w.Version)"
    Say "code release $($w.Version) (sequence $($w.Sequence), ring $($w.Ring)): Invardia's signature verified with the pinned key"
    if ($rv.Done) { Say "$($rv.Why) - its release record is written again"; Set-SitReleaseRecord $tid $lt.State "$($lt.Why)" -KeepPrune; return 0 }
    if (-not $rv.Go) { Say "REFUSED: $($rv.Why)"; return 0 }
    Update-SitSelfKeep
    Set-SitReleaseRecord $tid 'running' "building the images of the signed code release ($($rv.Why))"   # the updater spends no wake while this runs
    $work = Join-Path ([IO.Path]::GetTempPath()) "sitcode-$tid-$([guid]::NewGuid().ToString('N').Substring(0, 8))"; New-Item -ItemType Directory -Force $work | Out-Null
    try {
        $url = if ($w.DownloadUrl.StartsWith('/')) { "$inv$($w.DownloadUrl)" } else { $w.DownloadUrl }
        $a = Join-Path $work "scheduleit-$($w.Version).zip"
        $cap = if ($w.Manifest.PSObject.Properties['size'] -and [long]$w.Manifest.size -gt 0) { [long]$w.Manifest.size } else { 200MB }
        $code = Save-SitCappedDownload -Uri $url -OutFile $a -MaxBytes $cap
        if ($code -ne 200) { Say "the release's download link answered HTTP $code (a link lives 15 min) - nothing done; the updater sends a fresh one at its next run"; Set-SitReleaseRecord $tid 'failed' "the download link answered HTTP $code"; return 0 }
        Assert-SitArchive -Path $a -Manifest $w.Manifest
        $rf = Get-SitReleaseFiles $a $w.Version $work -Code
        $commit = "$($rf.Commit)".Trim().ToLowerInvariant()
        if ($commit -notmatch '^[0-9a-f]{7,40}$') { throw "the signed code release $($w.Version) names no commit (COMMIT) - its images cannot be built at the release commit; nothing changed" }
        # every FROM by @sha256 on Microsoft's registry, the canonical OS-update layer on the sdk images - else nothing is built
        $bases = Test-SitCodeDockerfiles $rf.Dockerfiles
        Say "code release $($w.Version) at commit $commit; its bases: $(@($bases.Keys | ForEach-Object { "$_ $($bases[$_].Substring(0, 19))" }) -join ', ')"
        # the SELF-UPDATE first (1.2.31 (f)): never while a patch is in proof; on success this run ends - the next wake builds
        $inProof = try { @((Get-SitPatchState (Read-All)).Live) } catch { @('unknown') }
        if ($inProof.Count) { Say "self-update: a patch is in proof ($($inProof -join ', ')) - it is proven first; the self-update waits for the next wake" }
        elseif (@(Invoke-SitSelfUpdate -Wake $w -CloudDir $rf.CloudDir -Commit $commit)[-1] -eq 'updated') {
            Restore-SitReleaseRecord $lt
            Say "self-update done: the next wake builds the images of the code release $($w.Version) with the new code"
            return 0
        }
        $res = Read-All
        $state = Get-SitPatchState $res
        if ($state.Tasks.Count -gt 1) { throw "resources are in proof for $($state.Tasks.Count) releases ($($state.Tasks -join ', ')) - support must sort it out" }
        if ($state.Live) {
            # a live patch (a run that was killed or timed out) is proven first, whichever release it was
            $lv = "$($state.Tasks[0])"; $code = Invoke-Proof $res $state.Live $state.Repos $lv
            Set-SitReleaseRecord $lv $(if ($code -eq 0) { 'released' } else { 'rolledback' }) $(if ($code -eq 0) { "proven (a swap of an earlier run)" } else { $script:LastWhy })
            if ($lv -ne $tid) { Say "the earlier live patch $lv was finished first - the code release $($w.Version) is built on the next wake" }
            return $code
        }
        # a code release names its own three-part product version (never an image update number - SEC-LANGUAGE-1)
        $codeVer = "$($w.Version)"
        if ($state.Done.Contains($tid)) {
            Say "the code release $codeVer is already $($state.Done[$tid]) on this install - its release record is written again"
            Set-SitReleaseRecord $tid $state.Done[$tid] "already $($state.Done[$tid]) (the resources' tags)" -KeepPrune; return 0
        }
        $plan = Get-SitCodeReleasePlan -Res $res -Commit $commit -AcrHost $acrHost
        if ($plan.Refused.Count) { throw "$($plan.Refused -join '; ') - nothing changed (the job code and the images stay)" }
        if (-not $plan.Due.Count) {
            # the ONLY no-op: every image already runs the release commit
            Set-SitReleaseRecord $tid 'released' "already on this image: every image runs the release commit $($plan.Tag)"
            Say "the code release $($w.Version): already on this image - every image runs $($plan.Tag); nothing built"
            return 0
        }
        Add-ReleaseStep $tid started ([datetime]::UtcNow) "the code release $($codeVer): Invardia's signature verified"
        $code = Invoke-SitCodeBuildSwapProve -Plan $plan.Due -Res $res -Tid $tid -RepoDir (Join-Path $rf.CloudDir 'repo') -Bases $bases -Commit $commit -Version $w.Version -WorkDir $work
        Set-SitReleaseRecord $tid $(if ($code -eq 0) { 'released' } else { 'rolledback' }) $(if ($code -eq 0) { "built $(@($plan.Due.Repo) -join ', ') from source at $($plan.Tag), swapped and proven" } else { $script:LastWhy })
        return $code
    } finally { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
}
function Set-SitReleaseRecord([string]$TaskId, [string]$State, [string]$Why, [switch]$KeepPrune) {
    <# A CUSTOMER install's release record (IMAGE-PRUNE point 5: written before the first delete; NO-SILENT-ACTION-1): the
       outcome of an image-only release on caj-sit-updater's tags, which the updater reads (its OWN job), audits once and
       reports: sit-patch-release = <rel-id>;<released|rolledback|failed>, sit-patch-release-why, sit-patch-prune (the
       imagePrune totals), sit-patch-release-version / -seq (the replay rule). A record that cannot be written is said AND
       fails the run (product review of 75e54db): the updater would otherwise wake for a release that is done. #>
    if ('caj-sit-updater' -notin $jobNames) { throw "the release record cannot be written: caj-sit-updater is not in this job's scope" }
    try {
        $u = Get-Resource 'jobs' 'caj-sit-updater'; $img = "$($u.properties.template.containers[0].image)"
        $t = @{ 'sit-patch-release' = "$TaskId;$State"; 'sit-patch-release-why' = $(if ($Why) { if ($Why.Length -gt 250) { $Why.Substring(0, 247) + '...' } else { $Why } } else { '-' }); 'sit-patch-release-at' = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            # the version / sequence of THE RECORDED release, never the current wake's (product review round 2, F2): a left-over
            # release proven in this run is recorded with its own version and no sequence
            'sit-patch-release-version' = (ConvertFrom-SitPatchTaskId $TaskId) + (ConvertFrom-SitCodeTaskId $TaskId); 'sit-patch-release-seq' = $(if ($TaskId -eq $script:tid) { "$($script:PatchSequence)" } else { '' })
            'sit-patch-prune' = (Resolve-SitReleasePruneTag $TaskId $(if ($script:PruneReport -and $script:PruneFor -eq $TaskId) { $script:PruneReport } else { $null }) -Existing $(if ($u.tags -and $u.tags.PSObject.Properties['sit-patch-prune']) { "$($u.tags.'sit-patch-prune')" } else { '' }) -Keep:$KeepPrune)
            # B-L3 (lane l39d): the unlocked / failed counts on their own tag, so sit-patch-prune stays what a 1.2.37 updater reads
            'sit-patch-prune-counts' = (Resolve-SitReleasePruneCountsTag $TaskId $(if ($script:PruneReport -and $script:PruneFor -eq $TaskId) { $script:PruneReport } else { $null }) -Existing $(if ($u.tags -and $u.tags.PSObject.Properties['sit-patch-prune-counts']) { "$($u.tags.'sit-patch-prune-counts')" } else { '' }) -Keep:$KeepPrune) }
        Set-Image 'jobs' 'caj-sit-updater' $img $t $img
    } catch { $e = (("$($_.Exception.Message)") -split "`n")[0]; Say "the release record could NOT be written on caj-sit-updater: $e"; throw "the release record could not be written: $e" }
}
function Restore-SitReleaseRecord($Last) {
    # caj-sit-updater's release record back to the values read before this run (Get-SitLastRelease .Raw); '' = it had none
    $t = @{}; foreach ($k in $script:ReleaseRecordKeys) { $t[$k] = $(if ($Last -and $Last.Raw -and $Last.Raw.Contains($k)) { "$($Last.Raw[$k])" } else { '' }) }
    try { $u = Get-Resource 'jobs' 'caj-sit-updater'; $img = "$($u.properties.template.containers[0].image)"; Set-Image 'jobs' 'caj-sit-updater' $img $t $img }
    catch { $e = (("$($_.Exception.Message)") -split "`n")[0]; Say "the release record could NOT be put back on caj-sit-updater: $e"; throw "the release record could not be put back: $e" }
}
$script:ReleaseRecordKeys = 'sit-patch-release', 'sit-patch-release-why', 'sit-patch-release-at', 'sit-patch-release-version', 'sit-patch-release-seq'
function Get-SitLastRelease {
    # the release this install's image patch last recorded (caj-sit-updater's tags): { Version; Sequence; State; Why; Raw }
    $x = Get-Resource 'jobs' 'caj-sit-updater'; $g = { param($k) if ($x.tags -and $x.tags.PSObject.Properties[$k]) { "$($x.tags.$k)" } else { '' } }
    $st = ''; $ti = ''; if ((& $g 'sit-patch-release') -match '^(rel-[0-9-]{7,40}|code-[0-9-]{5,40});(running|released|rolledback|failed)$') { $ti = $Matches[1]; $st = $Matches[2] }
    $sq = 0L; [void][long]::TryParse((& $g 'sit-patch-release-seq'), [ref]$sq)
    $raw = @{}; foreach ($k in $script:ReleaseRecordKeys) { if ($x.tags -and $x.tags.PSObject.Properties[$k]) { $raw[$k] = "$($x.tags.$k)" } }
    [pscustomobject]@{ TaskId = $ti; Version = (& $g 'sit-patch-release-version'); Sequence = $sq; State = $st; Why = (& $g 'sit-patch-release-why'); Raw = $raw }
}
function Save-SitCappedDownload([string]$Uri, [string]$OutFile, [long]$MaxBytes) {
    # the archive, streamed to disk and stopped beyond -MaxBytes (security review of 75e54db, LOW-2) -> the HTTP status
    $hc = [System.Net.Http.HttpClient]::new(); $hc.Timeout = [timespan]::FromSeconds(300)
    try {
        $r = $hc.GetAsync($Uri, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ([int]$r.StatusCode -ne 200) { return [int]$r.StatusCode }
        if ($r.Content.Headers.ContentLength -and [long]$r.Content.Headers.ContentLength -gt $MaxBytes) { throw "the archive is $($r.Content.Headers.ContentLength) bytes, more than the $MaxBytes allowed" }
        $in = $r.Content.ReadAsStreamAsync().GetAwaiter().GetResult(); $out = [IO.File]::Create($OutFile)
        try { $buf = [byte[]]::new(81920); $n = 0L; while (($k = $in.Read($buf, 0, $buf.Length)) -gt 0) { $n += $k; if ($n -gt $MaxBytes) { throw "the archive is larger than the $MaxBytes bytes allowed - stopped" }; $out.Write($buf, 0, $k) } }
        finally { $out.Dispose(); $in.Dispose() }
        200
    } finally { $hc.Dispose() }
}

if ($script:Mode -eq 'customer') {
    try { exit (Invoke-SitCustomerPatch) }
    catch {
        # loud: the line, and the release record 'failed' with the reason (the updater audits it, fails its run once and stops
        # waking for this release) - never silent
        $e = (("$($_.Exception.Message)") -split "`n")[0]
        # B-L2 (1.2.40 review, lane l42c): a partial release that fails later says part of it is out
        if ($script:PartialNote) { $e = "$($script:PartialNote); then: $e" }
        Say "FAILED: $e$(if ($script:AcrLog) { ". ACR log: $($script:AcrLog)" })"
        if ($script:tid) { try { Set-SitReleaseRecord $script:tid 'failed' $e } catch { Say "$($_.Exception.Message)" } }
        exit 1
    }
}
Receive-Wake
$task = $null
try {
    # 1 + 2. the state on the resources, then the task
    $res = Read-All
    $state = Get-SitPatchState $res
    if ($state.Tasks.Count -gt 1) { throw "resources are in proof for $($state.Tasks.Count) tasks ($($state.Tasks -join ', ')) - a session must sort it out" }
    if ($state.Stale) { Say "WARNING: $($state.Stale -join ', ') say 'proof' but no longer run sit-patch-new (changed by a deploy?) - ignored" }
    $tok = Get-SitAccessToken -Resource $audience -Auth $mi
    $held = "$((Get-SitJwtClaims $tok).oid)/$($script:Holder)"
    $tb = Invoke-Inv GET '/api/tasks?status=all&kind=image-patch'
    if ($tb.Status -ne 200) { throw "tasks -> HTTP $($tb.Status)" }
    $liveTask = if ($state.Tasks) { "$($state.Tasks[0])" } else { '' }
    $task = Select-SitPatchTask @($tb.Body.tasks) $held $liveTask
    if ($liveTask -and -not $task) {
        $lt = @($tb.Body.tasks | Where-Object { "$($_.taskId)" -eq $liveTask }) | Select-Object -First 1
        if ($lt -and "$($lt.status)" -eq 'done' -and -not $lt.cancelled -and "$($lt.evidence)" -match '^released') {
            # closed as released, but marking a resource 'released' did not go through: it IS released, never rolled back
            foreach ($n in $state.Live) { try { Set-Image $res[$n].Kind $n $res[$n].Image @{ 'sit-patch-state' = 'released' } $res[$n].Image } catch { Say "marking $n released: $_" } }
            Say "task $liveTask was closed done: its patch is marked released"; exit 0
        }
        # the live patch's task is gone / cancelled / someone else's: never leave its images unproven
        Say "the live patch's task $liveTask is no longer this job's ($(if ($lt) { $lt.status } else { 'not on the board' })) - rolling back"
        try { Invoke-Rollback $res $state.Live $liveTask "its task $liveTask is no longer open for caj-sit-imagepatch" } catch { Say "close after the rollback: $_" }
        exit 4
    }
    if (-not $task) { Say 'no open image-patch task: nothing to do'; exit 0 }
    $script:CurrentTask = $task
    $tid = "$($task.taskId)"
    Say "image-patch task $tid ($($task.status), due $($task.dueAt)): $($task.title)"
    # IMAGEPATCH-OSCHECK-BOUND: the earlier wakes' OS check runs and counts; a partial release keeps its task for the held repo
    $osState = ConvertFrom-SitOsCheckTag $(if ($res.Contains('caj-sit-updater') -and $res['caj-sit-updater'].Tags) { "$($res['caj-sit-updater'].Tags[$script:OsCheckTagName])" } else { '' })
    $osHeld = @(Get-SitOsCheckHeld $osState $tid)
    # A-L2 (1.2.40 review, lane l42c): the resources' own partial mark too - a lost sit-patch-oscheck tag (or a decided check
    # whose build was deferred) never closes a partial release before its held repo is decided
    $markHeld = @(Get-SitPartialHeld $res $tid)
    if ($state.Done.Contains($tid) -and $state.Done[$tid] -eq 'released' -and -not $osHeld.Count -and $markHeld.Count) { Say "a partial release of task $tid still holds $($markHeld -join ', ') (its resources' mark; no undecided OS check on record) - decided now"; $osHeld = $markHeld }
    $partial = $state.Done.Contains($tid) -and $state.Done[$tid] -eq 'released' -and $osHeld.Count -gt 0
    # B-L2 (1.2.40 review): a later wake of a partial release that fails says part of it is out (the catch below)
    if ($partial) { $script:PartialNote = Get-SitPartialNote $res $tid $osHeld }
    if ($state.Done.Contains($tid) -and $tid -notin $state.Tasks -and -not $partial) {   # a resource still live for it = not finished (an incomplete rollback): prove / roll back below
        # finished before, but the close did not go through: only close again, never re-plan. IMAGEPATCH-MERGEFWD-ONCE (1.2.48): a
        # scan-owned task is never closed by this job (one note, once) and gets no merge-forward; any other task is closed again and
        # its merge-forward opens ONCE per task (Open-SitMergeForward records it) - never again on a later wake
        $how = $state.Done[$tid]
        $names = @($res.Keys | Where-Object { $res[$_].Tags['sit-patch-task'] -eq $tid }); $summary = Get-SitPatchSummary $res $names
        $act = Get-SitDoneTaskAction -How $how -ScanOwned (Test-SitScanOwnedTask $task)
        $doneEv = "$(if ($how -eq 'released') { 'released' } else { 'rolled back' }) earlier by caj-sit-imagepatch ($summary; resource tags sit-patch-state=$how)"
        if ($act.Note) { $null = Send-SitScanTaskNote $tid (ConvertTo-SitScanTaskNote $doneEv -Released:($how -eq 'released')) }
        if ($act.Close) { Close-Task $tid "$doneEv; this run only closes it" -Cancelled:($how -eq 'rolledback') }
        if ($act.MergeForward) { Open-SitMergeForward $tid $summary }
        exit 0
    }
    if ("$($task.status)" -eq 'open') {
        $c = Invoke-Inv POST "/api/tasks/$tid/claim" @{ holder = $script:Holder }
        if ($c.Status -eq 409) { Say "claimed by $($c.Body.claimedBy) meanwhile: nothing to do"; exit 0 }
        if ($c.Status -ge 300) { throw "claim -> HTTP $($c.Status)" }
        Say "claimed as $($script:Holder)"
        # the overview's first two steps, once (only the run that claims the task records them)
        Add-ReleaseStep $tid detected $task.createdAt 'Invardia opened the image-patch task'
        Add-ReleaseStep $tid started ([datetime]::UtcNow) 'caj-sit-imagepatch claimed the task'
    }
    $now = [datetime]::UtcNow

    # 3. a live patch (a run that was killed or timed out): prove it now
    if ($state.Live) { exit (Invoke-Proof $res $state.Live $state.Repos $tid -Hold @(Get-SitOsCheckHeld $osState $tid)) }

    # 4. what moved (after a partial release: only the held repos)
    # A-L1 (1.2.40 review): an earlier wake's OS check run is reused only when created after the task (unreadable = none named)
    $taskStart = try { ([datetime]"$($task.createdAt ?? $task.dueAt)").ToUniversalTime() } catch { $null }
    # IMAGEPATCH-APT-TRANSIENT (d): this wake is inside the task's 2-h build slot, or keeps the slot of an earlier wake whose
    # OS check was undecided / failed inside it (k=1) - read BEFORE the checks; an undecided / failed wake here keeps it
    $taskAge = ($now - ([datetime]"$($task.createdAt ?? $task.dueAt)").ToUniversalTime()).TotalMinutes
    $inSlot = Test-SitBuildSlot $taskAge -Kept:($osState.Task -eq $tid -and [int]$osState.Slot -eq 1)
    $plan = @(Get-SitPatchPlanKept -Res $res -Now $now -ReleaseBases $null -TaskId $tid -OsState $osState -Only $(if ($partial) { $osHeld } else { @() }) -NotBefore $taskStart -InSlot:$inSlot)
    # IMAGEPATCH-OSCHECK-WAIT (lane l40b): an OS check still running = no rebuild of THAT repo, no close (the moved repos are
    # built below); the task stays this job's and the next wake decides. BOUND: counted on sit-patch-oscheck - the wake that
    # reaches $OsCheckMaxWakes throws above = the board task + the 24 h give-up (the catch below)
    if (-not $plan -and $script:OsUndecided.Count) { Say "not decided this wake: the OS check of $($script:OsUndecided -join ', ') is still running - task $tid stays claimed, the next wake decides"; exit 0 }
    if (-not $plan -and $partial) {
        # the held repo is decided and needs nothing: the partial release is complete - closed as released, as one release
        $names = @($res.Keys | Where-Object { $res[$_].Tags['sit-patch-task'] -eq $tid }); $summary = Get-SitPatchSummary $res $names
        Invoke-SitImagePrune 'after the release' $tid
        Open-SitMergeForward $tid $summary   # IMAGEPATCH-MERGEFWD-ONCE: once per task
        Add-ReleaseStep $tid live ([datetime]::UtcNow) "released after the green proof; the OS check of $($osHeld -join ', ') decided: nothing more"
        Close-Task $tid "released ($summary); the OS check of $($osHeld -join ', ') decided afterwards: nothing more to release; registry: $($script:PurgeResult)"
        exit 0
    }
    if (-not $plan) {
        $age = ($now - ([datetime]"$($task.createdAt ?? $task.dueAt)").ToUniversalTime()).TotalMinutes
        if ($age -lt 60) { Say "nothing moved yet ($([int]$age) min after the task) - MCR may lag; next run"; exit 0 }
        # CVE-TASK-CLOSE-ON-RESCAN-1: an image-scan task here is NOT fixable image-only (the finding is not in the base or an
        # Ubuntu package this job can update - e.g. a NuGet / SDK-tool DLL): said, never closed, no release step per wake; a code release fixes it
        if (Test-SitScanOwnedTask $task) { Say "NOT FIXABLE IMAGE-ONLY: task $tid ($($task.title)) - every running image is already on Microsoft's newest base and no Ubuntu security update is pending, so a rebuild cannot clear its findings; a code release must (the claim stays, Invardia's scan closes it on a clean rescan)"
            # IMAGEPATCH-NOTFIXABLE-NOTE (1.2.47): the same outcome as ONE note on the task (once; any refusal = a log line only)
            $null = Send-SitNotFixableNote $tid 'every running image is already on Microsoft''s newest base and no Ubuntu security update is pending, so a rebuild cannot clear the findings - a code release must; Invardia''s scan closes the task on a clean rescan'
            exit 0 }
        Add-ReleaseStep $tid nothing ([datetime]::UtcNow) 'every running image is already on the newest base, no Ubuntu security update pending'
        Close-Task $tid "nothing to release: every running image is already on Microsoft's newest base ($(@($script:Images.Keys | ForEach-Object { "$_ $($script:Images[$_].base):$($script:Images[$_].tag)" }) -join ', ')) and no Ubuntu security update is pending"
        exit 0
    }
    # a failing build is not retried on every 15-min wake: after the task's first hour one build per 2 h (cost); a slot kept by
    # an undecided / failed wake inside it is this wake's ($inSlot above, IMAGEPATCH-APT-TRANSIENT (d))
    if (-not $inSlot) { Save-SitOsCheckState $res (Get-SitOsCheckHeldState $script:OsCheckState); Say "a build is due, but the task is $([int]$taskAge) min old: builds after its first hour run once per 2 h (next slot); nothing done"; exit 0 }
    exit (Invoke-SitBuildSwapProve $plan $res $tid -Hold @($script:OsUndecided))
} catch {
    $e = (("$($_.Exception.Message)") -split "`n")[0]
    # B-L2 (1.2.40 review, lane l42c): a partial release that fails later is never reported as a plain failure - part is out
    if ($script:PartialNote) { $e = "$($script:PartialNote); then: $e" }
    Say "FAILED: $e"
    # loud, deduplicated per task; after 24 h the task is given up (closed cancelled) so it never hangs claimed
    if ($task) {
        $tid = "$($task.taskId)"
        try { Open-Task "scheduleit image-patch failing (task $tid)" "caj-sit-imagepatch fails: $e$(if ($script:AcrLog) { ". ACR log: $($script:AcrLog)" })" "image-patch-failed:scheduleit:$tid" } catch { Say "could not open the board task: $_" }
        try {
            $age = ([datetime]::UtcNow - ([datetime]"$($task.createdAt ?? $task.dueAt)").ToUniversalTime()).TotalHours
            $live = try { (Get-SitPatchState (Read-All)).Live } catch { @('unknown') }
            if ($age -ge 24 -and -not $live) { Close-Task $tid "stopped: caj-sit-imagepatch kept failing for $([int]$age) h: $e" -Cancelled }
        } catch { Say "could not give the task up: $_" }
    } else {
        # before a task was known (a job gone, two patches in proof, the board unreachable): still loud, once a day
        try { Open-Task "scheduleit image-patch job failing ($([datetime]::UtcNow.ToString('yyyy-MM-dd')))" "caj-sit-imagepatch fails before it reaches a task: $e" "image-patch-job-failed:scheduleit:$([datetime]::UtcNow.ToString('yyyyMMdd'))" } catch { Say "could not open the board task: $_" }
    }
    exit 1
}
