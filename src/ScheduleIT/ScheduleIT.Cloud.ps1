# ScheduleIT - the SHARED Azure runner (ADMIN-UX-1 phase 3; framework SHARED-AZURE-RUNNER-1 + RIGHTS-PROFILES-1, owner
# 2026-12-01: "i agree to phase 1-5"). Dot-sourced by ScheduleIT.psm1.
#
# One Container Apps job per RIGHTS PROFILE (caj-sit-pkg-<profile>, identity id-sit-pkg-<profile>, image sit-pkgrun with the
# part-3 isolation) is event-triggered by its storage queue sit-pkg-<profile>. A job that runs there has NO container job of
# its own: job.runner = 'cloud' + job.cloud = { profile, package, version? } + one 'package' task, and no containerJob.
#   - caj-sit-updater plans each due run for the next 2 h as a DELAYED message (visibility = start - now, <= 7 days), with a
#     per-job high-water mark (commands partition '_plan'), so a re-run of the updater never enqueues a run twice;
#   - Run now / a chain: the commands job (or the updater, its fallback) enqueues one message with no delay;
#   - the runner (cloud/runner/Invoke-SitSharedRunner.ps1) takes ONE message, checks it against the job list
#     (Test-SitRunMessage), claims the run by INSERTING its run record under a run id made from (job, scheduled time)
#     - a second run of the same slot fails the insert and is refused - and deletes the message only after the run
#     record is final.
# Everything that decides is a pure function here (tested in tests/ScheduleIT.SharedRunner.Tests.ps1); the IO wrappers are
# small and named Send- / Receive- / Remove- / Invoke-.

# the starting profiles (owner 2026-12-01, READ-ONLY; write profiles are approved script by script). Their exact rights are
# in deploy/sit-identity-rights.json (roles pkg-<profile>, each with a 'sharedRunner' block); a test keeps the two equal.
$script:SitSharedProfiles = @('none', 'graph-read', 'intune-read', 'azure-reader', 'mail-send')
$script:SitSharedMaxTimeout = 240        # minutes: a job on the shared runner (the runner job's replica timeout covers it)
$script:SitSharedHorizonMinutes = 120    # the updater plans the next 2 h every 15 min
$script:SitSharedLateMinutes = 60        # a message picked up later than this after its start time is refused (missed)
$script:SitQueueMaxDelaySec = 604800     # Azure Storage queue: a message is hidden for at most 7 days
$script:SitSharedTake = (255 * 60)       # a message taken is hidden for the longest run + 15 min (no update right needed)
$script:SitSharedRunnerMinAgent = '1.2.16'   # the first agent whose job-list rules know the shared-runner shape (set to the release that ships it)
$script:SitBootstrapParams = @('Entry', 'Common', 'Library', 'CustomerLibrary')
$script:SitCph = 'Europe/Copenhagen'

function Get-SitRightsProfileNames { , @($script:SitSharedProfiles) }

function Test-SitSharedRunnerJob {
    <#
    .SYNOPSIS
    $true when a job-list job runs on the SHARED Azure runner: runner cloud, a cloud.profile and no container job of its own.
    #>
    param($Job)
    if (-not $Job) { return $false }
    $c = $Job['cloud']
    [bool]("$($Job['runner'])" -eq 'cloud' -and -not $Job['containerJob'] -and $c -and $c['profile'])
}

function Get-SitRightsProfiles {
    <#
    .SYNOPSIS
    The shared runner's rights profiles from the rights file (deploy/sit-identity-rights.json): every role with a
    'sharedRunner' block. Name, identity, queue, container job, size and the plain-language rights.
    #>
    param([Parameter(Mandatory)]$Rights)
    foreach ($r in @($Rights.roles | Where-Object { $_.PSObject.Properties['sharedRunner'] -and $_.sharedRunner })) {
        $s = $r.sharedRunner; $p = "$($s.profile)"
        if ($p -cnotmatch '^[a-z][a-z0-9-]{1,20}$') { throw "rights file role $($r.role): profile '$p' is not a profile name" }
        if ("$($r.role)" -cne "pkg-$p" -or "$($r.identity)" -cne "id-sit-pkg-$p" -or "$($s.queue)" -cne "sit-pkg-$p" -or "$($s.containerJob)" -cne "caj-sit-pkg-$p") {
            throw "rights file role $($r.role): a profile's role is pkg-<p>, its identity id-sit-pkg-<p>, its queue sit-pkg-<p> and its runner caj-sit-pkg-<p>" }
        # the APIs whose token the runner hands the package: Graph or Azure Resource Manager only - never Storage, SQL or Key Vault
        $tok = @($s.tokens | Where-Object { $_ } | ForEach-Object { "$_" })
        foreach ($t in $tok) { if ($t -cnotin 'https://graph.microsoft.com', 'https://management.azure.com') { throw "rights file role $($r.role): a package may get a token for Graph or Azure Resource Manager only, not '$t'" } }
        if ($p -eq 'none' -and $tok) { throw 'rights profile none gets no token' }
        # never a subscription-wide right (review 1.2.16 M2): Azure Reader only on the install's NAMED resource groups
        if ('Group.Read.All' -cin @($r.rights.graph)) { throw "rights file role $($r.role): Group.Read.All reads group content too - a profile gets GroupMember.Read.All (review 1.2.16 M4)" }
        foreach ($a in @($r.rights.azure)) { if ("$a" -match '@<sub>') { throw "rights file role $($r.role): '$a' is subscription-wide - a profile reads named resource groups only (<pkg-reader-rgs>)" } }
        [pscustomobject]@{ Name = $p; Role = "$($r.role)"; Identity = "$($r.identity)"; Queue = "$($s.queue)"; ContainerJob = "$($s.containerJob)"; Tokens = $tok
            Cpu = [double]$s.cpu; Memory = "$($s.memory)"; MemoryGiB = [double]("$($s.memory)" -replace 'Gi$', ''); Plain = "$($s.plain)"; PlainRights = @($s.plainRights | ForEach-Object { "$_" })
            Graph = @($r.rights.graph); Azure = @($r.rights.azure | Where-Object { "$_" -notmatch '\[when: customer-trust\]' }); Exchange = @($r.rights.exchange) }
    }
}

function Get-SitMaskValues {
    <#
    .SYNOPSIS
    What a run log must never show (review 1.2.16 M1): each token, and each of a JWT's parts of 16+ characters (a
    package printing half a token shows no usable part either). Longest first, so a whole token is masked before its
    parts. Values shorter than 8 characters are left out (they would mask ordinary words). Pure.
    #>
    param([AllowNull()][AllowEmptyCollection()][string[]]$Tokens)
    $all = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($t in @($Tokens | Where-Object { $_ })) {
        $t = "$t".Trim(); if ($t.Length -ge 8) { [void]$all.Add($t) }
        foreach ($part in $t.Split('.')) { if ($part.Length -ge 16) { [void]$all.Add($part) } }
    }
    @($all | Sort-Object { $_.Length } -Descending)
}
function Protect-SitLogLine {
    <#
    .SYNOPSIS
    One log line with every mask value (Get-SitMaskValues) replaced by '***' (pure; the server runner's Hide, for the
    container package runner).
    #>
    param([AllowEmptyString()][string]$Line, [AllowNull()][AllowEmptyCollection()][string[]]$Mask)
    foreach ($m in @($Mask)) { if ($m) { $Line = $Line.Replace($m, '***') } }
    $Line
}

function Get-SitMailScopeVerdict {
    <#
    .SYNOPSIS
    Reads Exchange's answer to Test-ServicePrincipalAuthorization for the mail-send identity and its ONE mailbox (pure):
    { Ok, Detail }. Ok only when 'Application Mail.Send' is granted and IN scope for that mailbox, through a custom
    resource scope - never organisation-wide. No rows, an error or an unknown shape = not Ok, said so (never assumed).
    #>
    param([AllowNull()]$Result, [Parameter(Mandatory)][string]$Mailbox, [string]$CallError)
    if ($CallError) { return [pscustomobject]@{ Ok = $false; Detail = "could not check the mail-send scope: $CallError - check it by hand (Test-ServicePrincipalAuthorization -Resource $Mailbox)" } }
    $rows = @($Result | Where-Object { $_ })
    $ms = @($rows | Where-Object { "$($_.RoleName)" -eq 'Application Mail.Send' })
    if (-not $ms) { return [pscustomobject]@{ Ok = $false; Detail = "the mail-send identity has no 'Application Mail.Send' role assignment in Exchange - grant it for $Mailbox only (New-ManagementRoleAssignment -CustomResourceScope)" } }
    $wide = @($ms | Where-Object { "$($_.ScopeType)" -match '(?i)organization|tenant|^$' -or -not "$($_.AllowedResourceScope)" })
    if ($wide) { return [pscustomobject]@{ Ok = $false; Detail = "'Application Mail.Send' is NOT limited to one mailbox (scope '$($wide[0].ScopeType)') - it would send as anyone; replace it with a custom resource scope of $Mailbox" } }
    $in = @($ms | Where-Object { $_.InScope -eq $true -or "$($_.InScope)" -eq 'True' })
    if (-not $in) { return [pscustomobject]@{ Ok = $false; Detail = "'Application Mail.Send' is granted, but $Mailbox is not in its scope ($($ms[0].AllowedResourceScope))" } }
    [pscustomobject]@{ Ok = $true; Detail = "'Application Mail.Send' is in scope for $Mailbox only (scope $($in[0].AllowedResourceScope))" }
}

function Resolve-SitReaderScopes {
    <#
    .SYNOPSIS
    The ARM scopes of rights profile azure-reader's Reader role: the NAMED resource groups of the install's own
    subscription, never the subscription itself (review 1.2.16 M2). Pure; throws on an empty or bad list.
    .DESCRIPTION
    -ResourceGroups is the per-install setting pkgReaderResourceGroups (internal/azure-base.json, written by
    deploy/Deploy-ScheduleITBase.ps1; the default is the install's own resource group). At most 20, each a valid
    resource-group name; duplicates are dropped.
    #>
    param([Parameter(Mandatory)][string]$SubscriptionId, [AllowEmptyCollection()][string[]]$ResourceGroups)
    if ($SubscriptionId -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { throw 'azure-reader: the subscription id is not a GUID' }
    $rgs = @($ResourceGroups | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    if (-not $rgs) { throw 'azure-reader: name at least one resource group it may read (pkgReaderResourceGroups) - never the whole subscription' }
    if ($rgs.Count -gt 20) { throw 'azure-reader: at most 20 resource groups' }
    foreach ($g in $rgs) { if ($g -notmatch '^[-\w\.\(\)]{1,90}$' -or $g.EndsWith('.')) { throw "azure-reader: '$g' is not a resource group name" } }
    $rgs | ForEach-Object { "/subscriptions/$SubscriptionId/resourceGroups/$_" }
}

function ConvertTo-SitRightsProfilesSetting {
    <#
    .SYNOPSIS
    The portal's SIT_RIGHTS_PROFILES setting (compact JSON, written by deploy/Deploy-SitWeb.ps1): per profile its name, the
    plain-language rights, size and whether its runner is deployed; plus the cost rate when one is configured. Never an
    internal name, scope or id - the exact rights stay in the rights file.
    #>
    param([Parameter(Mandatory)]$Rights, [string[]]$Deployed = @(), $Rate)
    $ps = @(foreach ($p in (Get-SitRightsProfiles -Rights $Rights)) {
        [ordered]@{ name = $p.Name; plain = $p.Plain; rights = @($p.PlainRights); cpu = $p.Cpu; memoryGiB = $p.MemoryGiB; deployed = [bool]($p.Name -cin $Deployed) } })
    $r = $null
    if ($Rate -and $Rate.currency -and ([double]$Rate.perVcpuSecond -gt 0 -or [double]$Rate.perGibSecond -gt 0)) {
        $r = [ordered]@{ currency = "$($Rate.currency)"; perVcpuSecond = [double]$Rate.perVcpuSecond; perGibSecond = [double]$Rate.perGibSecond }
    }
    ConvertTo-Json -Compress -Depth 5 -InputObject ([ordered]@{ profiles = $ps; rate = $r })
}

# ---- the job-list shape (Test-SitJobList calls this for a shared-runner job) -----------------------------------------
function Test-SitSharedRunnerShape {
    <#
    .SYNOPSIS
    Problems (strings) in a job that runs on the shared Azure runner. Empty = valid.
    #>
    param([Parameter(Mandatory)]$Job)
    $p = [System.Collections.Generic.List[string]]::new(); $id = $Job['id']; $c = $Job['cloud']
    foreach ($k in @($c.Keys)) { if ($k -notin 'profile', 'package', 'version') { $p.Add("$($id): cloud.$k is not part of an Azure job (profile, package, version)") } }
    if ("$($c['profile'])" -cnotin $script:SitSharedProfiles) { $p.Add("$($id): rights profile '$($c['profile'])' does not exist ($($script:SitSharedProfiles -join ', '))") }
    if ("$($c['package'])" -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$') { $p.Add("$($id): an Azure job names its approved package (cloud.package)") }
    if ($c['version'] -and "$($c['version'])" -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { $p.Add("$($id): cloud.version must be major.minor.patch, or empty for the newest approved") }
    foreach ($k in 'host', 'runAs') { if ($Job.Contains($k) -and $Job[$k]) { $p.Add("$($id): an Azure job has no $k") } }
    $tasks = @($Job['tasks'] | Where-Object { $_ })
    if ($tasks.Count -ne 1 -or "$($tasks[0]['type'])" -ne 'package' -or "$($tasks[0]['package'])" -cne "$($c['package'])" -or "$($tasks[0]['version'])" -cne "$($c['version'])") {
        $p.Add("$($id): an Azure job has exactly one package task, the package and version of cloud") }
    $tm = [int]($Job['timeoutMinutes'] ?? 0)
    if ($tm -lt 1 -or $tm -gt $script:SitSharedMaxTimeout) { $p.Add("$($id): an Azure job's timeout is 1..$($script:SitSharedMaxTimeout) minutes") }
    $pol = $Job['policy']
    if ($pol) { foreach ($k in 'retry', 'chain', 'secrets') { if ($pol.Contains($k) -and $pol[$k]) { $p.Add("$($id): '$k' is not available for Azure jobs yet") } } }
    , $p.ToArray()
}

# ---- the edit 'cloud-add' (applied by any agent: no script pin, the package is approved) -----------------------------
function Test-SitCloudAddApproved {
    <#
    .SYNOPSIS
    $null when an approved version fits an Azure job (kind job, runsOn container, exactly this profile, a time limit that
    covers the job's), else why not. -Approved = the approved view's rows (newest first) for the package.
    #>
    param([AllowNull()]$Approved, [Parameter(Mandatory)][string]$PackageId, [string]$Version, [Parameter(Mandatory)][string]$RightsProfile, [int]$TimeoutMinutes)
    $rows = @($Approved | Where-Object { $_ -and (-not $Version -or "$($_.Version)" -eq $Version) })
    if (-not $rows) { return "no approved version of $PackageId$(if ($Version) { " $Version" })" }
    $why = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $rows) {
        $m = try { [string]$r.Manifest | ConvertFrom-Json } catch { $null }
        $n = if (-not $m -or "$($m.kind)" -ne 'job') { "$($r.Version) is not a job package" }
             elseif ('container' -notin @($m.runsOn)) { "$($r.Version) does not run in a container (runsOn: $(@($m.runsOn) -join ', '))" }
             elseif ((Get-SitManifestProfile $m) -cne $RightsProfile) { "$($r.Version) asks for rights profile '$($m.profile)', not '$RightsProfile'" }
             elseif ($TimeoutMinutes -gt 0 -and $m.limits.timeoutMinutes -and $TimeoutMinutes -gt [int]$m.limits.timeoutMinutes) { "$($r.Version) allows at most $([int]$m.limits.timeoutMinutes) min, the job $TimeoutMinutes" }
        if (-not $n) { return $null }   # one version fits: the newest approved that fits runs
        $why.Add($n)
    }
    "$PackageId has no approved version for an Azure job with rights profile '$RightsProfile': $($why[0])"
}

function Invoke-SitCloudAdd {
    <#
    .SYNOPSIS
    Applies the edit cloud-add { name, group, package, version?, profile, schedule, timeoutMinutes, description } to the
    job list IN PLACE; returns a one-line description, throws a reason a person can read.
    .DESCRIPTION
    -Approved: the approved view's rows for the package ($null = not checked here; the runner checks at every run).
    -AgentVersions: host -> agent version of the servers that read the job list ($null = not checked). An agent older than
    the shared-runner shape would refuse the whole job list, so the job is refused until every server is updated.
    #>
    param([Parameter(Mandatory)][hashtable]$List, [Parameter(Mandatory)][hashtable]$Edit, [Parameter(Mandatory)][string[]]$JobIds,
        [AllowNull()]$Approved, [AllowNull()][hashtable]$AgentVersions)
    $new = $JobIds[0]
    if ($new -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw "job id '$new' is not valid (a-z, 0-9, -)" }
    if (@($List.jobs | Where-Object { $_.id -eq $new })) { throw "job '$new' already exists" }
    if (-not "$($Edit.name)".Trim() -or -not "$($Edit.group)".Trim()) { throw 'name and group are required' }
    $rp = "$($Edit.profile)"
    if ($rp -cnotin $script:SitSharedProfiles) { throw "rights profile '$rp' does not exist ($($script:SitSharedProfiles -join ', '))" }
    $pkg = "$($Edit.package)"; if ($pkg -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw 'choose an approved package' }
    $ver = "$($Edit.version)"; if ($ver -and $ver -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { throw 'package version must be major.minor.patch, or empty for the newest approved' }
    $tm = if ($Edit.timeoutMinutes) { [int]$Edit.timeoutMinutes } else { 60 }
    if ($tm -lt 1 -or $tm -gt $script:SitSharedMaxTimeout) { throw "an Azure job's timeout is 1 to $($script:SitSharedMaxTimeout) minutes" }
    $sched = if ($Edit.schedule) { $Edit.schedule } else { @{ type = 'manual' } }
    if ($null -ne $Approved) { $why = Test-SitCloudAddApproved -Approved $Approved -PackageId $pkg -Version $ver -RightsProfile $rp -TimeoutMinutes $tm; if ($why) { throw $why } }
    $old = @(Get-SitOldAgents -AgentVersions $AgentVersions -MinVersion $script:SitSharedRunnerMinAgent)
    if ($old) { throw "an Azure job needs ScheduleIT $($script:SitSharedRunnerMinAgent) or newer on every server; update $($old -join ', ') first (an older server would refuse the whole job list)" }
    $List.jobs = @($List.jobs) + @([ordered]@{ id = $new; name = "$($Edit.name)".Trim(); group = "$($Edit.group)".Trim(); enabled = $false
        description = [string]$Edit.description; runner = 'cloud'; cloud = [ordered]@{ profile = $rp; package = $pkg; version = $ver }
        schedule = $sched; timeoutMinutes = $tm
        tasks = @([ordered]@{ name = 'main'; type = 'package'; package = $pkg; version = $ver; continueOnError = $false })
        source = @{ addedVia = 'web/api' } })
    "cloud-add $new (package $pkg$(if ($ver) { " $ver" }), rights profile $rp, $(Format-SitSchedule $sched), deactivated)"
}

function Get-SitCloudAddContext {
    <#
    .SYNOPSIS
    What the agent reads for cloud-add from the store: the approved rows of the package and the agents' versions (seen in
    the last 7 days). Both $null without the SQL store (then the runner's run-time check is the gate).
    #>
    param([Parameter(Mandatory)][hashtable]$Edit, [hashtable]$Auth = @{ Kind = 'Auto' })
    if (-not (Test-SitSqlStore)) { return @{ Approved = $null; AgentVersions = $null } }
    $ap = @(); if ("$($Edit.package)" -cmatch '^[a-z0-9][a-z0-9-]{1,62}$') { $ap = @(Get-SitApprovedPackage -PackageId "$($Edit.package)" -All -Auth $Auth) }
    @{ Approved = @($ap | Where-Object { $_ }); AgentVersions = (Get-SitRecentAgentVersions -Auth $Auth) }
}

# ---- an older agent and a newer job-list shape (review 1.2.16 H1) ------------------------------------------------------
# An agent reads and validates the WHOLE job list. One older than the release that brought a shape refuses the whole list
# when it meets that shape (unknown policy keys after / sla, a named calendar, repeating windows, catch-up mode), and a
# 1.2.14 agent applying a one-off window also drops repeating ones. So such an edit is refused while any server seen in
# the last 7 days reports an older AgentVersion - by the portal (web/src/AgentVersions.cs, the twin) and here, by the
# agent, as the second line. ONE rule for cloud-add and the scheduling depth.
$script:SitScheduleDepthMinAgent = '1.2.16'
function Get-SitRecentAgentVersions {
    <#
    .SYNOPSIS
    host -> AgentVersion of every server with a heartbeat in the last 7 days, from the store; $null without the SQL store
    (then the portal's check is the gate).
    #>
    param([hashtable]$Auth = @{ Kind = 'Auto' })
    if (-not (Test-SitSqlStore)) { return $null }
    $av = @{}
    foreach ($a in @(Get-SitTableEntity -Account 'sql' -Table agents -Filter "PartitionKey eq 'agent'" -Auth $Auth)) {
        $hb = ConvertTo-SitUtc $a.HeartbeatUtc
        if ($hb -and ([datetime]::UtcNow - $hb).TotalDays -le 7) { $av["$($a.RowKey)"] = "$($a.AgentVersion)" }
    }
    $av
}
function Get-SitOldAgents {
    <#
    .SYNOPSIS
    The servers (sorted) whose agent version is older than -MinVersion or not a version at all (pure). $null / empty
    -AgentVersions = nothing known = none.
    #>
    param([AllowNull()][hashtable]$AgentVersions, [Parameter(Mandatory)][string]$MinVersion)
    if (-not $AgentVersions) { return }
    $AgentVersions.Keys | Where-Object { $v = "$($AgentVersions[$_])".Trim(); -not ($v -match '^\d+(\.\d+){1,3}$' -and [version]$v -ge [version]$MinVersion) } | ForEach-Object { "$_".ToLowerInvariant() } | Sort-Object -Unique
}
function Test-SitScheduleDepthEdit {
    <#
    .SYNOPSIS
    What in this edit needs every server on $SitScheduleDepthMinAgent, or $null (pure): set-policy with after / sla / a
    named calendar; set-maintenance with a repeating window or catch-up mode; set-rules. Removing a setting never does.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Edit)
    switch ("$($Edit['op'])") {
        'set-policy' {
            $p = $Edit['policy']; if ($p -isnot [System.Collections.IDictionary]) { return $null }
            if (@($p['after'] | Where-Object { $_ }).Count) { return 'Wait for' }
            if ($p['sla']) { return 'Finish by' }
            if ($p['calendar'] -is [System.Collections.IDictionary] -and "$($p['calendar']['name'])".Trim()) { return 'A named calendar' }
            return $null
        }
        'set-maintenance' {
            $w = $Edit['window']; if ($w -isnot [System.Collections.IDictionary]) { return $null }
            if ($w['repeat']) { return 'A repeating maintenance window' }
            if ("$($w['mode'])" -eq 'catchup') { return 'Catch-up mode' }
            return $null
        }
        'set-rules' { return 'Schedule rules (named calendars, recipients per group)' }
        default { return $null }
    }
}
function Assert-SitAgentsForEdit {
    <#
    .SYNOPSIS
    Throws the reason a person reads when the edit uses the scheduling depth while a server runs an older agent.
    #>
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Edit, [AllowNull()][hashtable]$AgentVersions)
    $what = Test-SitScheduleDepthEdit -Edit $Edit; if (-not $what) { return }
    $old = @(Get-SitOldAgents -AgentVersions $AgentVersions -MinVersion $script:SitScheduleDepthMinAgent)
    if ($old) { throw "$what needs every server on ScheduleIT $($script:SitScheduleDepthMinAgent) or newer; update $($old -join ', ') first (an older server would refuse the whole job list)" }
}

# ---- run ids, messages and their checks -------------------------------------------------------------------------------
function Get-SitUtcStamp([datetime]$Utc) { $Utc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture) }
function ConvertTo-SitCphTime([datetime]$Utc) { [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([datetime]::SpecifyKind($Utc.ToUniversalTime(), 'Utc'), $script:SitCph) }

function Get-SitSharedRunId {
    <#
    .SYNOPSIS
    The run id of one planned run: yyyyMMdd-HHmmss (Copenhagen time of its start) - job - 4 hex of SHA-256(job|start).
    The same (job, start) always gives the same id, so the run record's key refuses a second run of that slot.
    #>
    param([Parameter(Mandatory)][string]$JobId, [Parameter(Mandatory)][datetime]$ScheduledUtc)
    $stamp = Get-SitUtcStamp $ScheduledUtc
    $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$JobId|$stamp"))).Substring(0, 4).ToLowerInvariant()
    '{0}-{1}-{2}' -f (ConvertTo-SitCphTime $ScheduledUtc).ToString('yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture), $JobId, $h
}
function Get-SitSharedRunDay([Parameter(Mandatory)][datetime]$ScheduledUtc) { (ConvertTo-SitCphTime $ScheduledUtc).ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture) }

function New-SitRunMessage {
    <#
    .SYNOPSIS
    One queue message for the shared runner: { jobId, scheduledUtc, attempt, runId, trigger, by, params?, dryRun? }.
    A dry run (ADMIN-UX-1 phase 4) is a manual start only.
    #>
    param([Parameter(Mandatory)][string]$JobId, [Parameter(Mandatory)][datetime]$ScheduledUtc, [int]$Attempt = 1, [System.Collections.IDictionary]$Params,
        [ValidateSet('schedule', 'manual', 'rerun', 'chain')][string]$Trigger = 'schedule', [string]$By = 'schedule', [switch]$DryRun)
    if ($DryRun -and $Trigger -ne 'manual') { throw 'a dry run is a manual start only' }
    $s = [datetime]::ParseExact((Get-SitUtcStamp $ScheduledUtc), "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal')
    $m = [ordered]@{ jobId = $JobId; scheduledUtc = (Get-SitUtcStamp $s); attempt = $Attempt; runId = (Get-SitSharedRunId -JobId $JobId -ScheduledUtc $s); trigger = $Trigger
        by = (($By -replace '[\x00-\x1f]', ' ').Trim() | ForEach-Object { if ($_.Length -gt 200) { $_.Substring(0, 200) } else { $_ } }) }
    if ($Params -and $Params.Count) { $pp = [ordered]@{}; foreach ($k in $Params.Keys) { $pp["$k"] = [string]$Params[$k] }; $m.params = $pp }
    if ($DryRun) { $m.dryRun = $true }
    $m
}
function ConvertTo-SitQueueText($Message) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress -Depth 4 -InputObject $Message))) }
function ConvertFrom-SitQueueText([string]$Text) {
    if (-not $Text -or $Text.Length -gt 8192) { throw 'the message is empty or larger than 8 KB' }
    $json = try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Text.Trim())) } catch { throw 'the message is not base64' }
    # dates stay text (pwsh 7.5+: -DateKind String), so the run id is checked against exactly the stamp that was sent
    $m = try { if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $json | ConvertFrom-Json -AsHashtable -DateKind String } else { $json | ConvertFrom-Json -AsHashtable } } catch { throw 'the message is not JSON' }
    if ($m -isnot [hashtable]) { throw 'the message is not a JSON object' }
    $m
}

function Test-SitRunParams {
    <#
    .SYNOPSIS
    $null when every run parameter is one the job DECLARES with an allowed value, else why not - the server runner's rule
    (src/runner/Invoke-SitJob.ps1) exactly: policy.params[name] with values or a pattern; no quote, back-tick or line break.
    #>
    param([Parameter(Mandatory)]$Job, [AllowNull()][System.Collections.IDictionary]$Params)
    if (-not $Params -or -not $Params.Count) { return $null }
    if ($Params.Count -gt 20) { return 'at most 20 run parameters' }
    $policy = if ($Job.Contains('policy') -and $Job.policy) { $Job.policy } else { @{} }
    foreach ($k in @($Params.Keys)) {
        $d = @($policy.params) | Where-Object { $_ -and $_.name -ceq "$k" } | Select-Object -First 1
        $v = [string]$Params[$k]
        $ok = $d -and "$k" -match '^[A-Za-z][A-Za-z0-9_]{0,31}$' -and $v -notmatch '[\r\n\x00`"'']' -and ((-not $d['values']) -or $v -cin @($d['values'])) -and ((-not $d['pattern']) -or $v -match "^(?:$($d['pattern']))$")
        if (-not $ok) { return "parameter '$k' = '$v' is not allowed for $($Job.id)" }
    }
    $null
}

function Test-SitRunMessage {
    <#
    .SYNOPSIS
    Checks one shared-runner message against the job list (pure). Returns { Ok, Reason, Job, ScheduledUtc, RunId, Day,
    Trigger, By, Attempt, Params }. A refused message is deleted by the runner and never run.
    .DESCRIPTION
    The job exists, runs on the shared runner with THIS profile; the run id is the one (job, start) gives; a scheduled run:
    the job is active, the start is one of its schedule's times (a changed schedule refuses the old plan), not in a
    maintenance window, not picked up more than an hour late; parameters only on a manual run, allow-listed by the job.
    #>
    param([Parameter(Mandatory)][hashtable]$Message, [Parameter(Mandatory)][hashtable]$JobList, [Parameter(Mandatory)][string]$RightsProfile, [datetime]$NowUtc = [datetime]::UtcNow)
    $out = [ordered]@{ Ok = $false; Reason = ''; Job = $null; ScheduledUtc = $null; RunId = ''; Day = ''; Trigger = ''; By = ''; Attempt = 1; Params = [ordered]@{}; DryRun = $false }
    $no = { param($r) $out.Reason = $r; [pscustomobject]$out }
    foreach ($k in $Message.Keys) { if ($k -cnotin 'jobId', 'scheduledUtc', 'attempt', 'runId', 'trigger', 'by', 'params', 'dryRun') { return & $no "unknown field '$k'" } }
    # a dry run (ADMIN-UX-1 phase 4): true or absent, and only on a manual start (a scheduled, chained or retried start is real)
    if ($Message.Contains('dryRun')) {
        if ($Message.dryRun -isnot [bool] -or -not $Message.dryRun) { return & $no 'dryRun must be true or left out' }
        if ("$($Message.trigger)" -cne 'manual') { return & $no 'a dry run is a manual start only' }
        $out.DryRun = $true
    }
    $jobId = "$($Message.jobId)"
    if ($jobId -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { return & $no 'jobId is not a job id' }
    $su = [datetime]::MinValue
    if ("$($Message.scheduledUtc)" -notmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,7})?Z$' -or -not [datetime]::TryParse("$($Message.scheduledUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal', [ref]$su)) { return & $no 'scheduledUtc is not an ISO UTC time' }
    $out.ScheduledUtc = $su
    $att = 0; if (-not [int]::TryParse("$($Message.attempt)", [ref]$att) -or $att -lt 1 -or $att -gt 10) { return & $no 'attempt must be 1..10' }
    $out.Attempt = $att
    $want = Get-SitSharedRunId -JobId $jobId -ScheduledUtc $su
    if ("$($Message.runId)" -cne $want) { return & $no "runId is not the run id of $jobId at $(Get-SitUtcStamp $su)" }
    $out.RunId = $want; $out.Day = Get-SitSharedRunDay $su
    $trig = if ($Message.trigger) { "$($Message.trigger)" } else { 'schedule' }
    if ($trig -cnotin 'schedule', 'manual', 'rerun', 'chain') { return & $no "trigger '$trig' is not schedule, manual, rerun or chain" }
    $out.Trigger = $trig
    $by = "$($Message.by)"; if ($by.Length -gt 200 -or $by -match '[\x00-\x1f]') { return & $no 'by is too long or holds control characters' }
    $out.By = if ($by) { $by } else { $trig }
    $job = @($JobList.jobs | Where-Object { $_ -and $_.id -eq $jobId })[0]
    if (-not $job) { return & $no "$jobId is not in the job list" }
    if (-not (Test-SitSharedRunnerJob $job)) { return & $no "$jobId does not run on the shared Azure runner" }
    if ("$($job.cloud.profile)" -cne $RightsProfile) { return & $no "$jobId runs rights profile '$($job.cloud.profile)', this runner is '$RightsProfile'" }
    $out.Job = $job
    $late = ($NowUtc - $su).TotalMinutes
    if ($late -gt $script:SitSharedLateMinutes) { return & $no "picked up $([int]$late) min after its start - missed, not run late" }
    if ($late -lt -2) { return & $no 'picked up before its start time' }
    $pp = $Message.params
    if ($pp -and $pp -isnot [System.Collections.IDictionary]) { return & $no 'params must be an object' }
    if ($trig -eq 'schedule') {
        if ($pp -and $pp.Count) { return & $no 'a scheduled run takes no parameters' }
        if (-not $job.enabled) { return & $no "$jobId is inactive - a scheduled run is not started" }
        if ($job.schedule.type -eq 'manual') { return & $no "$jobId runs only by hand" }
        $local = ConvertTo-SitCphTime $su
        $times = @(Get-SitRunTimesOnDate $job.schedule $local.Date (Get-SitJobCalendar $job $JobList) | ForEach-Object { $_.ToString('yyyy-MM-dd HH:mm') })
        if ($local.ToString('yyyy-MM-dd HH:mm') -notin $times -or $local.Second -ne 0 -or $local.Millisecond -ne 0) { return & $no "$($local.ToString('yyyy-MM-dd HH:mm')) is not a start time of $jobId's schedule ($(Format-SitSchedule $job.schedule)) - planned before a change" }
    }
    if ($trig -in 'schedule', 'chain') {
        $mw = Test-SitInMaintenance $JobList $job $su
        if ($mw) { return & $no "maintenance window $($mw.id) ($($mw.reason))" }
    }
    if ($pp) {
        $why = Test-SitRunParams -Job $job -Params $pp
        if ($why) { return & $no $why }
        foreach ($k in $pp.Keys) { $out.Params["$k"] = [string]$pp[$k] }
    }
    $out.Ok = $true
    [pscustomobject]$out
}

# ---- planning (caj-sit-updater) ---------------------------------------------------------------------------------------
function Get-SitCloudFingerprint {
    <#
    .SYNOPSIS
    What a job's plan depends on (schedule, calendar, profile): a change re-plans the job from now.
    #>
    param([Parameter(Mandatory)]$Job, [hashtable]$JobList)   # the list resolves a named calendar: a change to it re-plans (review 1.2.16 M2)
    $j = ConvertTo-Json -Compress -Depth 8 -InputObject ([ordered]@{ s = $Job.schedule; c = (Get-SitJobCalendar $Job $JobList); p = "$($Job.cloud.profile)" })
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($j))).Substring(0, 16).ToLowerInvariant()
}

function Get-SitSharedRunPlan {
    <#
    .SYNOPSIS
    The runs to enqueue now (pure): every start of every ACTIVE shared-runner job in (planned-until, now + horizon], each as
    a message hidden until its start. -Plans: jobId -> @{ PlannedUntilUtc; Fingerprint } (the high-water marks). Returns
    { Messages = [{ JobId, Queue, ScheduledUtc, VisibilitySec, TtlSec, Text, RunId }], Plans = the new marks, Changed = ids }.
    .DESCRIPTION
    Idempotent: a job planned up to T gets nothing at or before T again; a changed schedule (fingerprint) plans from now (the
    runner refuses the old plan's times); an inactive or manual job loses its mark, so re-activating it plans at once. A start
    that falls in a summer-time gap does not exist and is skipped.
    #>
    param([Parameter(Mandatory)][hashtable]$JobList, [datetime]$NowUtc = [datetime]::UtcNow, [hashtable]$Plans = @{}, [int]$HorizonMinutes = $script:SitSharedHorizonMinutes,
        # QUEUE-START-1 (1.2.48, owner decision f750ea9c): plan the job-list jobs whose container job is one of these (the jobs
        # switched to queue start) on THEIR start queue, as the six-field start message (New-SitQueueStartMessage, trigger
        # schedule, run id = Get-SitSharedRunId) - instead of the shared-runner jobs. $null = the shared runner (as before).
        [AllowNull()][AllowEmptyCollection()][string[]]$QueueStartJobs = $null)
    $tz = [TimeZoneInfo]::FindSystemTimeZoneById($script:SitCph)
    # never beyond 7 days: a queue message is hidden for at most that long, and one that shows early is refused by the runner
    $now = [datetime]::SpecifyKind($NowUtc.ToUniversalTime(), 'Utc'); $until = $now.AddMinutes([math]::Min($HorizonMinutes, $script:SitQueueMaxDelaySec / 60))
    $msgs = [System.Collections.Generic.List[object]]::new(); $plans2 = @{}; $changed = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $Plans.Keys) { $plans2[$k] = $Plans[$k] }
    $qsOnly = @(if ($null -ne $QueueStartJobs) { ConvertFrom-SitQueueStartList (@($QueueStartJobs) -join ',') })
    $pick = if ($null -ne $QueueStartJobs) { { param($x) $x -and "$($x['runner'])" -eq 'cloud' -and "$($x['containerJob'])" -and "$($x['containerJob'])" -in $qsOnly } } else { { param($x) Test-SitSharedRunnerJob $x } }
    foreach ($j in @($JobList.jobs | Where-Object { & $pick $_ })) {
        $id = "$($j.id)"; $prev = $Plans[$id]
        if (-not $j.enabled -or $j.schedule.type -eq 'manual') {
            if ($prev -and $prev.PlannedUntilUtc) { $plans2[$id] = @{ PlannedUntilUtc = $null; Fingerprint = '' }; $changed.Add($id) }
            continue
        }
        $fp = Get-SitCloudFingerprint $j $JobList
        $from = $now
        if ($prev -and $prev.PlannedUntilUtc -and "$($prev.Fingerprint)" -eq $fp) { $pu = ConvertTo-SitUtc $prev.PlannedUntilUtc; if ($pu -gt $now) { $from = $pu } }
        if ($from -ge $until) { continue }
        $cal = Get-SitJobCalendar $j $JobList   # named calendars resolve (review 1.2.16 M2)
        $d0 = ([TimeZoneInfo]::ConvertTimeFromUtc($from, $tz)).Date; $d1 = ([TimeZoneInfo]::ConvertTimeFromUtc($until, $tz)).Date
        for ($d = $d0; $d -le $d1; $d = $d.AddDays(1)) {
            foreach ($t in @(Get-SitRunTimesOnDate $j.schedule $d $cal)) {
                $lt = [datetime]::SpecifyKind($t, 'Unspecified')
                if ($tz.IsInvalidTime($lt)) { continue }
                $u = [TimeZoneInfo]::ConvertTimeToUtc($lt, $tz)
                if ($u -le $from -or $u -gt $until) { continue }
                $vis = [int][math]::Min($script:SitQueueMaxDelaySec, [math]::Max(0, [math]::Ceiling(($u - $now).TotalSeconds)))
                if ($null -ne $QueueStartJobs) {
                    # the queue start's own message: the job checks it (Test-SitQueueStartMessage); its run id the same for (job, start)
                    $m = New-SitQueueStartMessage -ContainerJob "$($j.containerJob)" -JobId $id -Trigger schedule -TriggeredBy 'schedule' -AtUtc $u -RunId (Get-SitSharedRunId -JobId $id -ScheduledUtc $u)
                    $q = Get-SitQueueStartQueue "$($j.containerJob)"
                } else { $m = New-SitRunMessage -JobId $id -ScheduledUtc $u -Trigger schedule -By 'schedule'; $q = "sit-pkg-$($j.cloud.profile)" }
                $msgs.Add([pscustomobject]@{ JobId = $id; Queue = $q; ScheduledUtc = $u; VisibilitySec = $vis; TtlSec = ($vis + 86400); Text = (ConvertTo-SitQueueText $m); RunId = $m.runId })
            }
        }
        $plans2[$id] = @{ PlannedUntilUtc = $until; Fingerprint = $fp }; $changed.Add($id)
    }
    [pscustomobject]@{ Messages = $msgs.ToArray(); Plans = $plans2; Changed = $changed.ToArray() }
}

function Get-SitCloudCostEstimate {
    <#
    .SYNOPSIS
    An Azure job's monthly cost at most (pure; the portal's New job shows the same numbers): runs in the next 30 days from
    the schedule x the job's timeout x the profile's size x the configured rate. No rate -> runs and minutes only.
    #>
    param([Parameter(Mandatory)][hashtable]$Schedule, [hashtable]$Calendar, [Parameter(Mandatory)][int]$TimeoutMinutes, [double]$Cpu = 0.5, [double]$MemoryGiB = 1,
        $Rate, [datetime]$From = (Get-Date))
    $runs = 0
    if ($Schedule.type -ne 'manual') { for ($i = 0; $i -lt 30; $i++) { $runs += @(Get-SitRunTimesOnDate $Schedule $From.Date.AddDays($i) $Calendar).Count } }
    $min = $runs * $TimeoutMinutes
    $cost = $null; $cur = $null
    if ($Rate -and $Rate.currency -and ([double]$Rate.perVcpuSecond -gt 0 -or [double]$Rate.perGibSecond -gt 0)) {
        $cost = [math]::Round($min * 60 * ($Cpu * [double]$Rate.perVcpuSecond + $MemoryGiB * [double]$Rate.perGibSecond), 2); $cur = "$($Rate.currency)"
    }
    [pscustomobject]@{ RunsPerMonth = $runs; MaxMinutes = $min; Cost = $cost; Currency = $cur }
}

function Get-SitJwtExpiry {
    <#
    .SYNOPSIS
    The expiry (Unix seconds) of an access token, read from its 'exp' claim; 0 when it cannot be read (never trusted for
    anything but the package's token cache).
    #>
    param([Parameter(Mandatory)][string]$Token)
    $parts = $Token.Split('.'); if ($parts.Count -lt 2) { return [long]0 }
    $b = $parts[1].Replace('-', '+').Replace('_', '/'); $b += '=' * ((4 - $b.Length % 4) % 4)
    try { [long](([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b)) | ConvertFrom-Json).exp) } catch { [long]0 }
}

# ---- store + queue IO ---------------------------------------------------------------------------------------------------
function Add-SitTableEntity {
    <#
    .SYNOPSIS
    INSERT only: $true when the row was added, $false when one with the same keys exists (never replaced). The shared
    runner's claim of a run (its run record) and nothing else.
    #>
    param([Parameter(Mandatory)][string]$Account, [ValidateSet('runs')][string]$Table = 'runs', [Parameter(Mandatory)][System.Collections.IDictionary]$Entity, [hashtable]$Auth = @{ Kind = 'Auto' })
    $h = @{}; foreach ($k in $Entity.Keys) { $h[$k] = $Entity[$k] }
    if (Test-SitSqlStore) {
        # the document exactly as Set-SitTableEntity writes it: dates ISO-8601 UTC, $null values left out
        $o = [ordered]@{}; foreach ($k in $h.Keys) { $v = $h[$k]; if ($null -eq $v) { continue }; $o[$k] = if ($v -is [datetime]) { $v.ToUniversalTime().ToString('o') } else { $v } }
        try { Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ pk = [string]$h.PartitionKey; rk = [string]$h.RowKey; doc = ($o | ConvertTo-Json -Depth 6 -Compress) } -Query "INSERT sit.[$Table] (PartitionKey, RowKey, Doc) VALUES (@pk, @rk, @doc)" | Out-Null; return $true }
        catch { $ex = $_.Exception; while ($ex -and -not ($ex -is [System.Data.SqlClient.SqlException])) { $ex = $ex.InnerException }; if ($ex -and $ex.Number -in 2627, 2601) { return $false }; throw }
    }
    $body = @{ PartitionKey = [string]$h.PartitionKey; RowKey = [string]$h.RowKey }
    foreach ($k in $h.Keys) { $v = $h[$k]; if ($k -in 'PartitionKey', 'RowKey' -or $null -eq $v) { continue }
        if ($v -is [datetime]) { $body[$k] = $v.ToUniversalTime().ToString('o'); $body["$k@odata.type"] = 'Edm.DateTime' } elseif ($v -is [long]) { $body[$k] = "$v"; $body["$k@odata.type"] = 'Edm.Int64' } else { $body[$k] = $v } }
    $r = Invoke-SitStorage -Uri "https://$Account.table.core.windows.net/$Table" -Method POST -Body ([Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 4 -Compress))) -ContentType 'application/json' `
        -Headers @{ Accept = 'application/json;odata=nometadata'; Prefer = 'return-no-content' } -AllowStatus 409 -Auth $Auth
    $r.Status -ne 409
}

function Assert-SitQueueName([string]$Queue) { if ($Queue -cnotmatch '^[a-z0-9](?!.*--)[a-z0-9-]{1,61}[a-z0-9]$') { throw "'$Queue' is not a queue name" }; $Queue }
function Send-SitQueueMessage {
    <#
    .SYNOPSIS
    Puts one message on a storage queue, hidden for -VisibilitySec (0..7 days), kept for -TtlSec.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Queue, [Parameter(Mandatory)][string]$Text, [int]$VisibilitySec = 0, [int]$TtlSec = 86400, [hashtable]$Auth = @{ Kind = 'Auto' })
    $q = Assert-SitQueueName $Queue
    if ($VisibilitySec -lt 0 -or $VisibilitySec -gt $script:SitQueueMaxDelaySec) { throw 'a message is hidden for 0 to 7 days' }
    if ($TtlSec -le $VisibilitySec) { $TtlSec = $VisibilitySec + 3600 }
    if ($Text -notmatch '^[A-Za-z0-9+/=]+$') { throw 'the message text is base64 only' }
    Invoke-SitStorage -Method POST -Uri "https://$Account.queue.core.windows.net/$q/messages?visibilitytimeout=$VisibilitySec&messagettl=$TtlSec" -Body "<QueueMessage><MessageText>$Text</MessageText></QueueMessage>" -ContentType 'application/xml' -Auth $Auth | Out-Null
}
function Receive-SitQueueMessage {
    <#
    .SYNOPSIS
    Takes ONE visible message (hidden for -VisibilitySec while it is handled): { MessageId, PopReceipt, Text, DequeueCount,
    InsertionTime }, or $null. InsertionTime: the queue service's OWN receipt time (UTC [datetime]; $null when it cannot be
    read) - the receipt time of a signed request (SUPPORT-CHANGE-SIGNED-1 point 4), never a time inside the message.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Queue, [int]$VisibilitySec = 60, [hashtable]$Auth = @{ Kind = 'Auto' })
    $q = Assert-SitQueueName $Queue
    $r = Invoke-SitStorage -Uri "https://$Account.queue.core.windows.net/$q/messages?numofmessages=1&visibilitytimeout=$VisibilitySec" -Auth $Auth
    $body = [string]$r.Content; $i = $body.IndexOf('<'); if ($i -lt 0) { return $null }; $body = $body.Substring($i)   # the queue service answers with a UTF-8 BOM
    $m = @(([xml]$body).QueueMessagesList.QueueMessage | Where-Object { $_ })[0]
    if (-not $m) { return $null }
    [pscustomobject]@{ MessageId = "$($m.MessageId)"; PopReceipt = "$($m.PopReceipt)"; Text = "$($m.MessageText)"; DequeueCount = [int]$m.DequeueCount
        InsertionTime = (ConvertFrom-SitQueueTime "$($m.InsertionTime)") }
}
function ConvertFrom-SitQueueTime {
    # Pure. The queue service's RFC 1123 time ('Fri, 11 Dec 2026 10:00:00 GMT') -> a UTC [datetime], or $null
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact("$Text".Trim(), 'r', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { return [datetime]::SpecifyKind($d, [DateTimeKind]::Utc) }
    $null
}
function Remove-SitQueueMessage {
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Queue, [Parameter(Mandatory)]$Message, [hashtable]$Auth = @{ Kind = 'Auto' })
    $q = Assert-SitQueueName $Queue
    if ("$($Message.MessageId)" -notmatch '^[0-9a-fA-F-]{36}$') { throw 'not a queue message id' }
    Invoke-SitStorage -Method DELETE -Uri "https://$Account.queue.core.windows.net/$q/messages/$($Message.MessageId)?popreceipt=$([uri]::EscapeDataString("$($Message.PopReceipt)"))" -AllowStatus 404 -Auth $Auth | Out-Null
}

function Send-SitSharedRun {
    <#
    .SYNOPSIS
    Run now / rerun / chain of a shared-runner job: one message with no delay on its profile's queue. Returns the run id.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)]$Job, [ValidateSet('manual', 'rerun', 'chain')][string]$Trigger = 'manual', [string]$By = '',
        [System.Collections.IDictionary]$Params, [datetime]$NowUtc = [datetime]::UtcNow, [hashtable]$Auth = @{ Kind = 'Auto' }, [switch]$DryRun)
    if (-not (Test-SitSharedRunnerJob $Job)) { throw "$($Job.id) does not run on the shared Azure runner" }
    $why = Test-SitRunParams -Job $Job -Params $Params; if ($why) { throw $why }
    $m = New-SitRunMessage -JobId "$($Job.id)" -ScheduledUtc $NowUtc -Trigger $Trigger -By $By -Params $Params -DryRun:$DryRun
    Send-SitQueueMessage -Account $Account -Queue "sit-pkg-$($Job.cloud.profile)" -Text (ConvertTo-SitQueueText $m) -VisibilitySec 0 -TtlSec 86400 -Auth $Auth
    $m.runId
}

function Invoke-SitSharedRunCommand {
    <#
    .SYNOPSIS
    One claimed cloud command (Invoke-SitCloudCommand) for a shared-runner job: run / rerun / chain / dryrun enqueue; stop
    is refused. A dryrun (ADMIN-UX-1 phase 4) is a manual start whose message says dryRun: the runner refuses it for a
    version without supportsDryRun, and the package's own process gets SIT_DRYRUN=1.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)]$Job, [Parameter(Mandatory)]$Command, [hashtable]$Auth = @{ Kind = 'Auto' })
    if ($Command.Action -eq 'stop') { throw 'stop is not available for Azure jobs on the shared runner yet - the job''s own time limit ends a run' }
    if ($Command.Action -notin 'run', 'rerun', 'chain', 'dryrun') { throw "unknown action '$($Command.Action)'" }
    $p = if ("$($Command.Params)") { "$($Command.Params)" | ConvertFrom-Json -AsHashtable } else { $null }
    $trig = switch ($Command.Action) { 'run' { 'manual' } 'dryrun' { 'manual' } default { "$($Command.Action)" } }
    $id = Send-SitSharedRun -Account $Account -Job $Job -Trigger $trig -By "$($Command.RequestedBy)" -Params $p -DryRun:($Command.Action -eq 'dryrun') -Auth $Auth
    "queued $(if ($Command.Action -eq 'dryrun') { 'the dry run ' })$id on the shared Azure runner"
}

# ---- the author-only test run (ADMIN-UX-1 phase 4, wired to the shared runner) ----------------------------------------
# The portal queues a 'test-run' command (partition 'cloud', no job) for the person who saved a checked version that waits
# for approval. It becomes ONE message on the queue of the runner WITHOUT rights (sit-pkg-none): { test, package, version,
# requestedBy } - never a scheduledUtc. That runner checks it again (Test-SitTestRunRequest) against the version as read
# from sit.vPackageTestCandidates before anything is unpacked. Never scheduled; recorded as a run of the job id below.
$script:SitTestRunQueue = 'sit-pkg-none'
function Get-SitTestRunJobId {
    <#
    .SYNOPSIS
    The run record's job id of a version's test run: test-<12 hex of SHA-256(package@version)>. One id per version, so the
    runner counts the version's earlier test runs by it (one per version).
    #>
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$Version)
    'test-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$PackageId@$Version"))).Substring(0, 12).ToLowerInvariant()
}
function Get-SitTestRunId {
    <#
    .SYNOPSIS
    The run id (RowKey) of a version's test run, from package@version ONLY (review 1.2.16 L): 00000000-000000-<job id>-<4 hex>.
    The same every time, so a second test run of the version is refused by the claim's insert (Invoke-SitCloudJob; on
    another day the runners refuse it by the count of runs under its job id). Fits the claim's run-id pattern.
    #>
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$Version)
    $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("test|$PackageId@$Version"))).Substring(0, 4).ToLowerInvariant()
    "00000000-000000-$(Get-SitTestRunJobId -PackageId $PackageId -Version $Version)-$h"
}
function New-SitTestRunMessage {
    <#
    .SYNOPSIS
    The shared runner's message for one claimed 'test-run' command: { test = true, package, version, requestedBy } (pure).
    Throws when the command's payload is not a test-run request for the runner without rights, or names another person.
    #>
    param([Parameter(Mandatory)]$Command)
    $p = try { "$($Command.Payload)" | ConvertFrom-Json -AsHashtable } catch { $null }
    if ($p -isnot [System.Collections.IDictionary] -or $p['test'] -ne $true) { throw 'test-run: the command is not a test-run request' }
    if ("$($p['profile'])" -cne 'none') { throw 'test-run: a test run runs only on the runner without rights (profile none)' }
    Test-SitPackageKey "$($p['package'])" "$($p['version'])"
    if (-not "$($p['version'])") { throw 'test-run: the version is missing' }
    $by = ("$($Command.RequestedBy)" -replace '\s*\(web\)$', '').Trim()
    if (-not $by -or $by -ne "$($p['requestedBy'])".Trim()) { throw 'test-run: the request does not name the person who queued it' }
    [ordered]@{ test = $true; package = "$($p['package'])"; version = "$($p['version'])"; requestedBy = $by }
}
function Invoke-SitTestRunCommand {
    <#
    .SYNOPSIS
    One claimed 'test-run' command (Invoke-SitCloudCommand): its message on the queue of the runner without rights.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)]$Command, [hashtable]$Auth = @{ Kind = 'Auto' })
    $m = New-SitTestRunMessage -Command $Command
    Send-SitQueueMessage -Account $Account -Queue $script:SitTestRunQueue -Text (ConvertTo-SitQueueText $m) -VisibilitySec 0 -TtlSec 86400 -Auth $Auth
    "queued the test run of $($m.package) $($m.version) on the runner without rights"
}
function Test-SitTestRunMessage {
    <#
    .SYNOPSIS
    The shared runner's first check of a test-run message (pure): only the four fields, test = true, and only on the
    runner without rights. $null = go on to Test-SitTestRunRequest with the version row; else why it is refused.
    #>
    param([Parameter(Mandatory)][hashtable]$Message, [Parameter(Mandatory)][string]$RightsProfile)
    foreach ($k in $Message.Keys) { if ($k -cnotin 'test', 'package', 'version', 'requestedBy') { return "unknown field '$k' in a test-run message" } }
    if ($Message['test'] -ne $true) { return 'not a test-run request' }
    if ($RightsProfile -cne 'none') { return "a test run runs only on the runner without rights (profile none), not on '$RightsProfile'" }
    if ("$($Message['package'])" -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$' -or "$($Message['version'])" -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { return 'the message does not name a package version' }
    $by = "$($Message['requestedBy'])"; if (-not $by -or $by.Length -gt 200 -or $by -match '[\x00-\x1f]') { return 'requestedBy is missing, too long or holds control characters' }
    $null
}

function Invoke-SitSharedRunPlanning {
    <#
    .SYNOPSIS
    caj-sit-updater: enqueues the shared-runner jobs' runs of the next 2 h (Get-SitSharedRunPlan) and moves each job's
    high-water mark (commands partition '_plan') only after all of its messages are sent. Returns { Sent, Jobs, Failed }.
    #>
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][hashtable]$JobList, [datetime]$NowUtc = [datetime]::UtcNow, [hashtable]$Auth = @{ Kind = 'Auto' },
        # QUEUE-START-1 (owner decision f750ea9c): the jobs switched to queue start - planned on their own start queue (the
        # updater's Message Sender there); $null = the shared runner's jobs
        [AllowNull()][AllowEmptyCollection()][string[]]$QueueStartJobs = $null)
    $plans = @{}
    foreach ($r in @(Get-SitTableEntity -Account $Account -Table commands -Filter "PartitionKey eq '_plan'" -Auth $Auth)) {
        $plans["$($r.RowKey)"] = @{ PlannedUntilUtc = $(if ($r.PlannedUntilUtc) { ConvertTo-SitUtc $r.PlannedUntilUtc }); Fingerprint = "$($r.Fingerprint)" } }
    $plan = Get-SitSharedRunPlan -JobList $JobList -NowUtc $NowUtc -Plans $plans -QueueStartJobs $QueueStartJobs
    $sent = 0; $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($id in $plan.Changed) {
        try {
            foreach ($m in @($plan.Messages | Where-Object JobId -eq $id)) { Send-SitQueueMessage -Account $Account -Queue $m.Queue -Text $m.Text -VisibilitySec $m.VisibilitySec -TtlSec $m.TtlSec -Auth $Auth; $sent++ }
            $np = $plan.Plans[$id]
            Set-SitTableEntity -Account $Account -Table commands -Auth $Auth -Entity @{ PartitionKey = '_plan'; RowKey = $id; Fingerprint = "$($np.Fingerprint)"; UpdatedUtc = [datetime]::UtcNow
                PlannedUntilUtc = $(if ($np.PlannedUntilUtc) { ([datetime]$np.PlannedUntilUtc).ToUniversalTime().ToString('o') } else { '' }) }
        } catch { $failed.Add("$($id): $(($_.Exception.Message -split "`n")[0])") }   # its mark stays: the next run plans it again (a duplicate is refused by the run's claim)
    }
    [pscustomobject]@{ Sent = $sent; Jobs = @($plan.Changed).Count; Failed = $failed.ToArray() }
}
