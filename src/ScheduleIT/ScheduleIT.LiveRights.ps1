# ScheduleIT.LiveRights.ps1 -- dot-sourced by ScheduleIT.psm1. The updater's DAILY rights check (1.2.33):
#   * framework RIGHTS-1.8: every ScheduleIT identity's LIVE Azure role assignments and Graph app role assignments against the
#     rights file the install runs (a customer: the shipped copy; the vendor: the FULL file, Get-SitRightsFilePath -Vendor), reported per identity as the setup step
#     live-rights-<role> (ok | missing | unknown; one live-rights unknown until the first read);
#   * SECURITY-BASELINE-1 / SECURE-WEB-1 point 4: a held right that is not on the list is reported ("also holds"); a
#     "Never" right (by built-in role GUID, else by name; any Graph WRITE application permission) on an internet-facing
#     identity is a SECURITY finding. The updater never removes anything (it holds no role-assignment write here);
#   * ALIGN-AUTO-ALL SEC-10: the install's Key Vault has purge protection (keyvault-purge-protection) and every secret the
#     product uses is a Key Vault secret or reference (keyvault-secrets-only: the count, never a name);
#   * SQL-ADMIN-GROUP G5a: the SQL server's Entra admin is a group and its members are the expected ones (sql-admin-group).
# The rights (owner decisions ebf4ff4a + eaf4ff4a, 2026-12-08): Reader on the install's resource group, Graph
# Application.Read.All + GroupMember.Read.All - all read only. A customer install gets them at its next installer run or
# redeploy (the updater cannot grant itself a right): until then a 403 is "the right is missing", never a failure.
# The read (Invoke-SitLiveRightsRead) makes GET calls only; everything that judges is a pure function.

# SECURE-WEB-1 "Never" roles by built-in role GUID (the same list as Invardia's packages/core/src/secondcheck.ts NEVER_ROLE_IDS)
$script:SitNeverRoleIds = [ordered]@{
    '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' = 'Owner'
    'b24988ac-6180-42a0-ab88-20f7382dd24c' = 'Contributor'
    '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9' = 'User Access Administrator'
    'f58310d9-a9f6-439a-9e8d-f62e7b41a168' = 'Role Based Access Control Administrator'
    'f1a07417-d97a-45cb-824c-7a7467783830' = 'Managed Identity Operator'
    'e40ec5ca-96e0-45a2-b4ff-59039f2c2b59' = 'Managed Identity Contributor'
    '8b54135c-b56d-4d72-a534-26097cfdc8d8' = 'Key Vault Data Access Administrator'
    '00482a5a-887f-4fb3-b363-3b7fe8e74483' = 'Key Vault Administrator'
    'f25e0fa2-a7c8-4377-a976-54943a77a395' = 'Key Vault Contributor'
    'b86a8fe4-44ce-4948-aee5-eccb2c155cd7' = 'Key Vault Secrets Officer'
    '4633458b-17de-408a-b874-0445c86b69e6' = 'Key Vault Secrets User'
    'a4417e6f-fecd-4de8-b567-7b0420556985' = 'Key Vault Certificates Officer'
    '14b46e9e-c2b7-41b4-b07b-48a6ebf60603' = 'Key Vault Crypto Officer'
    '8311e382-0749-4cb8-b61a-304f252e45ec' = 'AcrPush'
}
# ... and by NAME (the live read names roles from the subscription's own definitions; also the Container Apps roles)
$script:SitNeverRoleNames = @(@($script:SitNeverRoleIds.Values) + @('Container Apps ManagedEnvironments Contributor', 'Container Apps Contributor', 'Container Apps Jobs Contributor', 'Container Apps Jobs Operator'))
$script:SitGraphAppId = '00000003-0000-0000-c000-000000000000'
# what a read needs, in the words the steps use
$script:SitLiveRightsNeeds = @{ azure = 'Reader on the resource group'; graph = 'Graph Application.Read.All'; members = 'Graph GroupMember.Read.All' }
$script:SitLiveRightsMissingText = 'the right to read it is missing (the next installer run grants it)'
# Microsoft's own marker secret for a workload identity sign-in on Container Apps: it holds a CLIENT ID, never a secret
$script:SitFicMarkerSecret = 'override-use-mi-fic-assertion-client-id'

function Test-SitNeverRight {
    <# Pure. Is this Azure role a SECURE-WEB-1 "Never" right for an internet-facing identity - by its role definition GUID
       (-RoleId: a GUID or a full roleDefinitionId), else by its name? #>
    param([AllowEmptyString()][string]$RoleName = '', [AllowEmptyString()][string]$RoleId = '')
    $id = ("$RoleId" -split '/')[-1].Trim().ToLowerInvariant()
    if ($id -and $script:SitNeverRoleIds.Contains($id)) { return $true }
    [bool](@($script:SitNeverRoleNames | Where-Object { $_ -ieq "$RoleName".Trim() }).Count)
}
# ENGINE-JOB-RIGHT-NARROW (1.2.48, owner decision 3ef43d9b "A) Narrow it to the engine's own jobs"; framework RIGHTS-1 v2 point
# 7b): a job WRITE right (it can change a job's settings or command, or start it with an override under the job's identity) is
# held per JOB on the identity's own jobs only - never on the install's resource group or wider, and never on the updater /
# image patch / support-query jobs except the updater's own and the image patch's (owner decision a5491fd1). Owner and
# Contributor by their built-in GUIDs (the same in every tenant), the Container Apps roles by name.
$script:SitJobWriteRoleIds = @('8e3af657-a8ff-443c-a75c-2fe8c4bcb635', 'b24988ac-6180-42a0-ab88-20f7382dd24c')
$script:SitJobWriteRoleNames = @('Owner', 'Contributor', 'Container Apps Contributor', 'Container Apps Jobs Contributor', 'Container Apps Jobs Operator', 'Container Apps Operator')
# the guarded jobs and the only rows allowed on them: role -> jobs
$script:SitGuardedJobs = @('caj-sit-updater', 'caj-sit-imagepatch', 'caj-sit-support-query')
$script:SitGuardedJobAllowed = @{ 'updater' = @('caj-sit-updater'); 'image-patch' = @('caj-sit-updater', 'caj-sit-imagepatch') }
function Test-SitJobWriteRole {
    <# Pure (1.2.48). Is this Azure role a job WRITE right - by its role definition GUID (-RoleId) or its name? #>
    param([AllowEmptyString()][string]$RoleName = '', [AllowEmptyString()][string]$RoleId = '')
    $id = ("$RoleId" -split '/')[-1].Trim().ToLowerInvariant()
    if ($id -and $id -in $script:SitJobWriteRoleIds) { return $true }
    [bool](@($script:SitJobWriteRoleNames | Where-Object { $_ -ieq "$RoleName".Trim() }).Count)
}
function Test-SitRgWideScope {
    <# Pure (1.2.48). Is an Azure scope the install's resource group (-RgId) or wider (a subscription, a management group, the
       tenant root '/')? A rights-file scope token counts too: <rg>, <sub>, <pkg-reader-rgs> (whole resource groups), <mg>. #>
    param([AllowEmptyString()][string]$Scope = '', [AllowEmptyString()][string]$RgId = '')
    $s = "$Scope".Trim().TrimEnd('/')
    if ($s -in '<rg>', '<sub>', '<pkg-reader-rgs>', '<mg>', '<root>') { return $true }
    if (-not $s) { return $true }   # '/' = the tenant root
    if ($s -match '^<') { return $false }   # any other token names a resource (<st>, <caj>/..., <acr>, ...)
    $rg = "$RgId".Trim().TrimEnd('/')
    if ($s -imatch '/managementgroups/' -or $s -imatch '^/subscriptions/[^/]+$') { return $true }
    if ($s -imatch '^/subscriptions/[^/]+/resourcegroups/[^/]+$') { return $true }   # a whole resource group (the install's or another)
    if ($rg -and ($s -ieq $rg -or $rg.StartsWith("$s/", [StringComparison]::OrdinalIgnoreCase))) { return $true }
    $false
}
function Get-SitJobRightRowFindings {
    <# Pure (1.2.48, ENGINE-JOB-RIGHT-NARROW part 1; conf:RIGHTS-1 point 7b). Every row of the rights file (-Rights) that breaks
       point 7b: a job write right (Test-SitJobWriteRole) of a ScheduleIT identity (id-sit-*) at the resource group or wider
       (<rg>, <sub>, <pkg-reader-rgs>, ...), and ANY Azure right on caj-sit-updater / caj-sit-imagepatch / caj-sit-support-query
       other than the updater's on its own job and the image patch's on those two (owner decision a5491fd1). A '[when: ...]'
       row counts (it can be granted). -> @('<role>: <row> - <why>'), empty = the file keeps the rule. The base deploy refuses
       a file with a finding (deploy/Deploy-ScheduleITBase.ps1) and a test keeps the shipped file clean. #>
    param([Parameter(Mandatory)]$Rights)
    @(foreach ($r in @($Rights.roles | Where-Object { $_ })) {
        if ("$($r.identity)" -cnotmatch '^id-sit-[a-z0-9-]+$') { continue }
        foreach ($row in @($r.rights.azure | Where-Object { $_ })) {
            $p = ConvertFrom-SitRightRow -Row "$row"; if (-not $p) { continue }
            if ((Test-SitJobWriteRole -RoleName $p.Name) -and (Test-SitRgWideScope -Scope $p.Scope)) { "$($r.role): $($p.Name)@$($p.Scope) - a job write right at the resource group or wider (RIGHTS-1 7b: per job only)"; continue }
            if ($p.Scope -match '^<caj>/(caj-sit-[a-z0-9-]+)$' -and $Matches[1] -in $script:SitGuardedJobs) {
                $job = $Matches[1]
                $ok = $script:SitGuardedJobAllowed.ContainsKey("$($r.role)") -and $job -in @($script:SitGuardedJobAllowed["$($r.role)"])
                if (-not $ok) { "$($r.role): $($p.Name)@$($p.Scope) - a right on $job (only the updater's on its own job and the image patch's, decision a5491fd1)" }
            }
        }
    })
}
function Test-SitGraphWrite {
    <# Pure. Is a Microsoft Graph application permission a WRITE (…Write…, a send permission such as Mail.Send)? Only
       Microsoft Graph's permissions are judged (-ResourceAppId; default Graph). #>
    param([AllowEmptyString()][string]$Value = '', [string]$ResourceAppId = $script:SitGraphAppId)
    if ("$ResourceAppId".ToLowerInvariant() -ne $script:SitGraphAppId) { return $false }
    [bool]("$Value" -and ("$Value" -match '(?i)write' -or "$Value" -match '(?i)\.send$' -or "$Value" -match '(?i)^mail\.send'))
}
function ConvertFrom-SitRightRow {
    <# Pure. One azure row of the rights file -> @{ Name; Scope; When } - the trailing reason ([...] that is not a
       [condition: ...] / [when: ...] marker) and the condition dropped; When = a conditional '[when: ...]' row (never
       required). $null when it is not '<role>@<scope>'. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Row)
    $when = "$Row" -match '\[when:'
    $v = ("$Row" -replace '\s*\[[^\]]*\]', '').Trim()
    if ($v -notmatch '^([^@]+)@(\S+)$') { return $null }
    [pscustomobject]@{ Name = $Matches[1].Trim(); Scope = $Matches[2].Trim(); When = [bool]$when }
}
function Get-SitExpectedRights {
    <# Pure. The rights each ScheduleIT identity (identity id-sit-*) should hold at THIS install, from the rights file it runs
       (the full file at the vendor's install, the shipped copy at a customer's): -Customer = a customer install (its roles
       marked customerOnly and its 'customer installs' rows count; the vendor's install drops them, as Get-SitInstallRights
       does). Graph rows lose their reason; a '[when: ...]' row is optional. Roles an install does not deploy (vendor-only)
       are dropped later by the live identity list.
       AzureByInvardia (1.2.45 RIGHTS-LIST-INVARDIA-GRANTED): the role's rights.azureByInvardia rows - roles Invardia grants on
       its OWN resources outside the install; never expected (never 'missing'), only listed (Compare-SitIdentityRights).
       -> [ { Role; Identity; InternetFacing; Azure = [ { Name; Scope; When } ]; AzureByInvardia = [ { Name; Scope; When } ];
              Graph = [names]; GraphOptional = [names] } ] #>
    param([Parameter(Mandatory)]$Rights, [switch]$Customer)
    @(foreach ($r in @($Rights.roles)) {
        if ("$($r.identity)" -cnotmatch '^id-sit-[a-z0-9-]+$') { continue }
        if (-not $Customer -and $r.PSObject.Properties['customerOnly'] -and $r.customerOnly) { continue }
        $az = @(foreach ($x in @($r.rights.azure | Where-Object { $_ })) {
            if (-not $Customer -and "$x" -match '\bcustomer installs\b') { continue }
            $p = ConvertFrom-SitRightRow -Row "$x"; if ($p) { $p }
        })
        $byInv = @(foreach ($x in @($(if ($r.rights -and $r.rights.PSObject.Properties['azureByInvardia']) { $r.rights.azureByInvardia }) | Where-Object { $_ })) {
            $p = ConvertFrom-SitRightRow -Row "$x"; if ($p) { $p }
        })
        $g = @($r.rights.graph | Where-Object { $_ })
        [pscustomobject]@{ Role = "$($r.role)"; Identity = "$($r.identity)"
            InternetFacing = [bool]($r.PSObject.Properties['internetFacing'] -and $r.internetFacing -eq $true)
            Azure = $az
            AzureByInvardia = $byInv
            Graph = @($g | Where-Object { "$_" -notmatch '\[when:' } | ForEach-Object { ("$_" -replace '\s*\[.*$', '').Trim() } | Where-Object { $_ })
            GraphOptional = @($g | Where-Object { "$_" -match '\[when:' } | ForEach-Object { ("$_" -replace '\s*\[.*$', '').Trim() } | Where-Object { $_ }) }
    })
}
function Resolve-SitRightScope {
    <# Pure. A rights-file scope token -> the ARM ids it names at this install (lower case), as deploy/Deploy-ScheduleITBase.ps1
       resolves them. -Names: RgId, StId, AcrId, KvId, SqlId (each '' when unknown). '<pkg-reader-rgs>' = any resource group of
       the subscription ('rg:*'). $null = not resolvable here (an unknown token or a resource the install does not know). #>
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][hashtable]$Names)
    $n = { param($k) "$($Names[$k])".TrimEnd('/').ToLowerInvariant() }
    $rg = & $n 'RgId'; $st = & $n 'StId'; $kv = & $n 'KvId'
    $one = { param($v) if ($v) { , @($v) } else { $null } }
    switch -Regex ($Scope) {
        '^<rg>$' { return (& $one $rg) }
        '^<pkg-reader-rgs>$' { return , @('rg:*') }
        '^<acr>$' { return (& $one (& $n 'AcrId')) }
        '^<sql>$' { return (& $one (& $n 'SqlId')) }
        '^<st>$' { return (& $one $st) }
        '^(<kv>|kv-sit-<t>)$' { return (& $one $kv) }
        '^(<kv>|kv-sit-<t>)/secrets/([a-z0-9-]+)$' { return $(if ($kv) { , @("$kv/secrets/$($Matches[2])") } else { $null }) }
        '^<st>/tables/([a-z0-9]+)$' { return $(if ($st) { , @("$st/tableservices/default/tables/$($Matches[1])") } else { $null }) }
        '^<st>/containers/([a-z0-9-]+)$' { return $(if ($st) { , @("$st/blobservices/default/containers/$($Matches[1])") } else { $null }) }
        '^<st>/queues/([a-z0-9-]+)$' { return $(if ($st) { , @("$st/queueservices/default/queues/$($Matches[1])") } else { $null }) }
        '^<caj>/(caj-sit-[a-z0-9-]+)$' { return $(if ($rg) { , @("$rg/providers/microsoft.app/jobs/$($Matches[1])") } else { $null }) }
        '^<ca>/(ca-sit-[a-z0-9-]+)$' { return $(if ($rg) { , @("$rg/providers/microsoft.app/containerapps/$($Matches[1])") } else { $null }) }
    }
    $null
}
function Test-SitRoleNameMatch {
    <# Pure. Does a held role name (-Have) answer a rights-file role name (-Want)? A '<t>' in -Want (the SQL audit writer's
       per-install token) matches 6 or 12 hex. #>
    param([AllowEmptyString()][string]$Want = '', [AllowEmptyString()][string]$Have = '')
    if ($Want -notmatch '<t>') { return $Want -ieq $Have }
    $Have -imatch ('^' + ([regex]::Escape($Want) -replace '<t>', '([0-9a-f]{6}|[0-9a-f]{12})') + '$')
}
function Test-SitFullRights {
    <# Pure (1.2.35 LIVE-RIGHTS-VENDOR-FILE). Is this rights document the FULL deploy/sit-identity-rights.json (the vendor's)
       rather than the copy a release ships? ConvertTo-SitShippedRights drops every vendor-only role (Get-SitShipInternalRoles),
       so the full file is the one that still names one of them. -Rights: the parsed document ($null / no roles = not full). #>
    param([AllowNull()]$Rights)
    if (-not $Rights -or -not $Rights.PSObject.Properties['roles']) { return $false }
    $vendorOnly = @(Get-SitShipInternalRoles)
    [bool](@(@($Rights.roles) | Where-Object { $_ -and "$($_.role)" -in $vendorOnly }).Count)
}
function Get-SitRightsFilePath {
    <# 1.2.33 release review round 1 (minor 2): the rights file the updater reads - the RELEASE's (sit-identity-rights.json at
       the root of the released cloud code, -ReleaseRoot) first, else the image's copy (-ImagePath). After a code-only update
       or a failed image build the image's file is older, and the daily rights check would report the release's new rights
       as extra. -Exists is a test seam. -> the path (the image's when neither exists: reading it then fails as before).
       1.2.35 LIVE-RIGHTS-VENDOR-FILE: -Vendor = the VENDOR's install (no SIT_CHANNEL). A release package carries only the
       SHIPPED copy (its root and repo/deploy/, ConvertTo-SitShippedRights: no vendor-only roles, no 'customer installs'
       marks), which would give the vendor's daily rights check false MISSING rows and leave its vendor-only identities
       unchecked. So the vendor takes the first FULL file (Test-SitFullRights; -IsFull is a test seam) of: the release root,
       the release's repo/deploy/, the image's copy (/app: the vendor's image is built from its own checkout, the full file);
       when none is full, the customer's order below (the caller says so in its log). A customer: unchanged. #>
    param([AllowEmptyString()][string]$ReleaseRoot = '', [string]$ImagePath = '/app/sit-identity-rights.json', [switch]$Vendor,
          [scriptblock]$Exists = { param($p) Test-Path -LiteralPath $p -PathType Leaf },
          [scriptblock]$IsFull = { param($p) try { Test-SitFullRights (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { $false } })
    $rel = if ($ReleaseRoot) { Join-Path $ReleaseRoot 'sit-identity-rights.json' } else { '' }
    if ($Vendor) {
        $repoCopy = if ($ReleaseRoot) { Join-Path (Join-Path (Join-Path $ReleaseRoot 'repo') 'deploy') 'sit-identity-rights.json' } else { '' }
        foreach ($p in @($rel, $repoCopy, $ImagePath)) { if ($p -and (& $Exists $p) -and (& $IsFull $p)) { return $p } }
    }
    if ($rel -and (& $Exists $rel)) { return $rel }
    $ImagePath
}
function Merge-SitReleaseRights {
    <# Pure (1.2.37, LIVE-RIGHTS-VENDOR-FILE m6 - 1.2.35 release review round 1, reviewer A m6). The vendor's daily rights
       check takes the FULL file from its image (/app, Get-SitRightsFilePath -Vendor). After a code-only update (or a failed
       image build) that file is OLDER than the release, so a right the new release lists would not be checked. -Full: the
       full file taken; -Release: the RELEASE's own (shipped) copy, $null = none. Every azure / graph row of a role in
       -Release that the same role of -Full lacks (compared without their [notes]) is added to a COPY of -Full, and a role
       -Full lacks is added whole; nothing is ever removed (the full file's vendor-only roles and 'customer installs' marks
       stay - the reason the vendor reads it). -> { Rights (the merged copy, or -Full itself when nothing is added);
       Added = @('<role>: <row>'); Same = nothing added } #>
    param([Parameter(Mandatory)]$Full, [AllowNull()]$Release)
    $same = [pscustomobject]@{ Rights = $Full; Added = @(); Same = $true }
    if (-not $Release -or -not $Release.PSObject.Properties['roles'] -or -not $Full.PSObject.Properties['roles']) { return $same }
    $bare = { param($x) ("$x" -replace '\s*\[[^\]]*\]', '').Trim() }
    $copy = $Full | ConvertTo-Json -Depth 30 | ConvertFrom-Json
    $added = [System.Collections.Generic.List[string]]::new()
    foreach ($rr in @($Release.roles | Where-Object { $_ -and "$($_.role)" })) {
        $fr = @($copy.roles | Where-Object { "$($_.role)" -eq "$($rr.role)" }) | Select-Object -First 1
        if (-not $fr) { $copy.roles = @(@($copy.roles) + $rr); $added.Add("$($rr.role): the whole role"); continue }
        if (-not $rr.PSObject.Properties['rights'] -or -not $rr.rights) { continue }
        if (-not $fr.PSObject.Properties['rights'] -or -not $fr.rights) { $fr | Add-Member -Force -NotePropertyName rights -NotePropertyValue ([pscustomobject]@{}) }
        foreach ($k in 'azure', 'graph') {
            if (-not $rr.rights.PSObject.Properties[$k]) { continue }
            $have = @(if ($fr.rights.PSObject.Properties[$k]) { @($fr.rights.$k) | Where-Object { $_ } | ForEach-Object { & $bare $_ } })
            $new = @(@($rr.rights.$k) | Where-Object { $_ -and (& $bare $_) -notin $have })
            if (-not $new.Count) { continue }
            $all = @(if ($fr.rights.PSObject.Properties[$k]) { @($fr.rights.$k) | Where-Object { $_ } }) + $new
            $fr.rights | Add-Member -Force -NotePropertyName $k -NotePropertyValue $all
            foreach ($n in $new) { $added.Add("$($rr.role): $n") }
        }
    }
    if (-not $added.Count) { return $same }
    [pscustomobject]@{ Rights = $copy; Added = $added.ToArray(); Same = $false }
}
function Format-SitScopeShort {
    <# Pure. An ARM scope in short words for a step's detail: the install's resource group = '<rg>', below it the last two
       path parts, a subscription '<subscription>', 'another resource group' / 'a management group' / 'another scope' WITHOUT a name, the tenant root '/'. #>
    param([AllowEmptyString()][string]$Scope = '', [AllowEmptyString()][string]$RgId = '')
    $s = "$Scope".TrimEnd('/'); $rg = "$RgId".TrimEnd('/')
    if (-not $s) { return '/' }
    if ($rg -and $s -ieq $rg) { return '<rg>' }
    if ($rg -and $s.StartsWith("$rg/", [StringComparison]::OrdinalIgnoreCase)) { $p = $s.Split('/'); return ($p[-2..-1] -join '/') }
    if ($s -imatch '^/subscriptions/[^/]+$') { return '<subscription>' }
    # 1.2.33 release review round 1 (m3): a scope OUTSIDE the install's resource group is said without its name (the step's
    # detail is customer-visible); which group it is stays for Invardia's own read of the identities, never in the install's text
    if ($s -imatch '^/subscriptions/[^/]+/resourcegroups/[^/]+(/|$)') { return 'another resource group' }
    if ($s -imatch '/managementgroups/') { return 'a management group' }
    'another scope'
}
function ConvertTo-SitPermissionId {
    <# Pure. A missing right as a setup report permission id (Invardia setup.ts PERMISSION_ID: letters, digits . _ -, at most
       100): '<role>.<azure|graph>.<right>'. #>
    param([Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][ValidateSet('azure', 'graph')][string]$Kind, [Parameter(Mandatory)][string]$Right)
    $r = ("$Right" -replace '[<>]', '' -replace '@', '.' -replace '/', '.' -replace '\s+', '-' -replace '[^A-Za-z0-9._-]', '' -replace '\.{2,}', '.').Trim('.', '-')
    $id = "$Role.$Kind.$r" -replace '^[^A-Za-z0-9]+', ''
    $id.Substring(0, [math]::Min(100, $id.Length))
}
function Compare-SitIdentityRights {
    <# Pure. One identity's live rights against its list (RIGHTS-1.8). -Expected: one item of Get-SitExpectedRights.
       -Azure: the held role assignments [ { RoleName; RoleId; Scope } ] (at, above and below the resource group); -Graph: the
       held Microsoft Graph app role values. -AzureRead / -GraphRead: ok | denied (403: the read right is missing) | error.
       -Names: the scope names (Resolve-SitRightScope). -Exists: { param($ArmId) -> $true / $false } - a listed scope whose
       resource the install does not have (a job not deployed, a customer-only secret) is not expected; default: exists.
       -> [ordered] { role; identity; internetFacing; state ok | missing | unknown; expected; missing [..]; extra [..];
          never [..]; missingIds [..]; unread [..]; detail } - 'extra' never changes the state (reported only). #>
    param([Parameter(Mandatory)]$Expected, [object[]]$Azure = @(), [string[]]$Graph = @(), [Parameter(Mandatory)][hashtable]$Names,
        [ValidateSet('ok', 'denied', 'error')][string]$AzureRead = 'ok', [ValidateSet('ok', 'denied', 'error')][string]$GraphRead = 'ok',
        [scriptblock]$Exists = { param($Id) $true })
    $rg = "$($Names['RgId'])".TrimEnd('/')
    $missing = [System.Collections.Generic.List[string]]::new(); $extra = [System.Collections.Generic.List[string]]::new()
    $never = [System.Collections.Generic.List[string]]::new(); $ids = [System.Collections.Generic.List[string]]::new()
    $unread = [System.Collections.Generic.List[string]]::new(); $expectedN = 0
    $held = @(@($Azure) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ RoleName = "$($_.RoleName)"; RoleId = "$($_.RoleId)"; Scope = "$($_.Scope)".TrimEnd('/').ToLowerInvariant(); Show = "$($_.Scope)".TrimEnd('/') } })
    $listed = @{}   # held index -> answers a list row exactly
    if ($AzureRead -eq 'ok') {
        foreach ($row in @($Expected.Azure)) {
            $sc = Resolve-SitRightScope -Scope $row.Scope -Names $Names
            if ($null -eq $sc) { continue }   # a scope this install does not name: nothing to compare
            foreach ($id in @($sc)) {
                if ($id -eq 'rg:*') {
                    $hit = @(for ($i = 0; $i -lt $held.Count; $i++) { if ((Test-SitRoleNameMatch -Want $row.Name -Have $held[$i].RoleName) -and $held[$i].Scope -match '^/subscriptions/[^/]+/resourcegroups/[^/]+$') { $i } })
                    # the named groups may be OTHER resource groups, which the updater's Reader (this group only) cannot see:
                    # a held one is listed, a missing one is never claimed (Invardia's daily read sees them all)
                    foreach ($i in $hit) { $listed[$i] = $true }
                    continue
                }
                $exact = @(for ($i = 0; $i -lt $held.Count; $i++) { if ((Test-SitRoleNameMatch -Want $row.Name -Have $held[$i].RoleName) -and $held[$i].Scope -eq $id) { $i } })
                foreach ($i in $exact) { $listed[$i] = $true }
                if ($row.When) { continue }
                if (-not $exact.Count -and -not (& $Exists $id)) { continue }   # the install does not have that resource
                $expectedN++
                # held at the scope or above it (a broader assignment also answers it; it is then reported as also held)
                $cover = @($held | Where-Object { (Test-SitRoleNameMatch -Want $row.Name -Have $_.RoleName) -and ($_.Scope -eq $id -or $id.StartsWith("$($_.Scope)/")) })
                if (-not $cover.Count) { $missing.Add("$($row.Name)@$($row.Scope)"); $ids.Add((ConvertTo-SitPermissionId -Role $Expected.Role -Kind azure -Right "$($row.Name)@$($row.Scope)")) }
            }
        }
        # RIGHTS-LIST-INVARDIA-GRANTED (1.2.45, lane l45b): a role Invardia grants on its OWN resource (rights.azureByInvardia)
        # is listed, never expected: a held role of the same name in ANOTHER resource group answers it (never reported as
        # also held); none held is never 'missing' from the product side (Invardia grants it and reads it itself). A held one
        # in the install's own group, at the subscription or above is NOT answered by it (it stays 'also held').
        # 1.2.47 A-L4 + B-L2 (1.2.45 review): the held role's RESOURCE must be the row's too - its scope ends with the row's path
        # after '<invardia>/' (e.g. queues/events-scheduleit, accounts/invardia-openai-01), so a same-named role on another
        # resource in another group (a whole group, another queue, another account) is never answered by the row: it stays
        # 'also held'. A row that names no resource answers nothing.
        $rgL = $rg.ToLowerInvariant()
        foreach ($row in @($(if ($Expected.PSObject.Properties['AzureByInvardia']) { $Expected.AzureByInvardia }) | Where-Object { $_ })) {
            if (-not $rgL) { continue }
            $tail = ("$($row.Scope)" -replace '^\s*<invardia>', '').Trim().Trim('/').ToLowerInvariant()
            if (-not $tail -or $tail -match '[<>\s]') { continue }
            for ($i = 0; $i -lt $held.Count; $i++) {
                $s = $held[$i].Scope
                if ($s -notmatch '^/subscriptions/[^/]+/resourcegroups/[^/]+(/|$)' -or $s -eq $rgL -or $s.StartsWith("$rgL/")) { continue }
                if (-not $s.EndsWith("/$tail")) { continue }
                if (Test-SitRoleNameMatch -Want $row.Name -Have $held[$i].RoleName) { $listed[$i] = $true }
            }
        }
        for ($i = 0; $i -lt $held.Count; $i++) {
            $h = $held[$i]; $what = "$($h.RoleName)@$(Format-SitScopeShort -Scope $h.Show -RgId $rg)"
            if ($Expected.InternetFacing -and (Test-SitNeverRight -RoleName $h.RoleName -RoleId $h.RoleId)) { $never.Add($what); continue }
            # ENGINE-JOB-RIGHT-NARROW (1.2.48, owner 3ef43d9b; RIGHTS-1 7b): a job write right at the resource group or wider is
            # REFUSED for every ScheduleIT identity - a SECURITY finding (identity-never-right, error), never 'also holds'
            if ((Test-SitJobWriteRole -RoleName $h.RoleName -RoleId $h.RoleId) -and (Test-SitRgWideScope -Scope $h.Show -RgId $rg)) { $never.Add("$what (a job write right on the resource group or wider - per job only)"); continue }
            if (-not $listed.ContainsKey($i)) { $extra.Add($what) }
        }
    } else { $unread.Add($script:SitLiveRightsNeeds.azure) }
    if ($GraphRead -eq 'ok') {
        $hv = @(@($Graph) | Where-Object { $_ } | ForEach-Object { "$_" })
        foreach ($g in @($Expected.Graph)) {
            $expectedN++
            if ($g -cnotin $hv) { $missing.Add("Graph $g"); $ids.Add((ConvertTo-SitPermissionId -Role $Expected.Role -Kind graph -Right $g)) }
        }
        foreach ($v in $hv) {
            if ($Expected.InternetFacing -and (Test-SitGraphWrite -Value $v)) { $never.Add("Graph $v"); continue }
            if ($v -cnotin @($Expected.Graph) -and $v -cnotin @($Expected.GraphOptional)) { $extra.Add("Graph $v") }
        }
    } else { $unread.Add($script:SitLiveRightsNeeds.graph) }
    $state = if ($missing.Count) { 'missing' } elseif ($unread.Count) { 'unknown' } else { 'ok' }
    $parts = @()
    if ($never.Count) { $parts += "SECURITY: holds $($never -join ', ') ($(if ($Expected.InternetFacing) { 'never on an internet-facing identity' } else { 'never allowed' }))" }
    if ($missing.Count) { $parts += "missing (Invardia support grants it): $($missing -join ', ')" }
    if ($unread.Count) { $parts += "not read - $($script:SitLiveRightsMissingText): $($unread -join ', ')" }
    if ($extra.Count) { $parts += "also holds (reported only): $($extra -join ', ')" }
    if (-not $parts.Count) { $parts += "all $expectedN listed rights held" }
    $d = $parts -join '; '
    $d = ConvertTo-SitRedactedText "$d"   # 1.2.35 review round 1 (A m4): redacted BEFORE the cut, so a cut never leaves half a secret
    [ordered]@{ role = "$($Expected.Role)"; identity = "$($Expected.Identity)"; internetFacing = [bool]$Expected.InternetFacing; state = $state; expected = $expectedN
        missing = @($missing); extra = @($extra); never = @($never); missingIds = @($ids | Select-Object -Unique); unread = @($unread)
        detail = $(if ($d.Length -gt 200) { $d.Substring(0, 197) + '...' } else { $d }) }
}
function Get-SitReadOutcome {
    <# Pure. An error of a read -> denied (HTTP 403 / an authorization refusal: the read right is missing) | missing (404) |
       error. #>
    param([AllowEmptyString()][string]$ErrorText = '')
    if ($ErrorText -match 'HTTP 403\b|AuthorizationFailed|Authorization_RequestDenied|Insufficient privileges|Forbidden') { return 'denied' }
    if ($ErrorText -match 'HTTP 404\b|ResourceNotFound|NotFound') { return 'missing' }
    'error'
}
function Get-SitPlainSecretCount {
    <# Pure (SEC-10 keyvault-secrets-only). The secret values the install keeps OUTSIDE Key Vault, in its container apps and
       jobs as ARM returns them (-Resources: full GETs): a configuration secret without a keyVaultUrl (Microsoft's workload
       identity marker secret, which holds a client id, is not one), and a plain environment value whose name or value looks
       like a secret (a secretRef never counts: its secret is counted where it is defined). The count only - never a name. #>
    param([object[]]$Resources = @())
    $nameRx = '(?i)(secret|password|passwd|pwd|token|connectionstring|connection_string|apikey|api_key|accountkey|account_key|sas|_key)$'
    $valueRx = '(?i)^eyJ[A-Za-z0-9_-]{10,}\.|AccountKey=|SharedAccessSignature|[?&]sig=|-----BEGIN [A-Z ]*PRIVATE KEY-----|^[A-Za-z0-9+/]{86}==$'
    $n = 0
    foreach ($r in @($Resources | Where-Object { $_ -and $_.properties })) {
        foreach ($s in @($r.properties.configuration.secrets | Where-Object { $_ })) {
            if ("$($s.keyVaultUrl)") { continue }
            if ("$($s.name)" -ieq $script:SitFicMarkerSecret) { continue }
            $n++
        }
        $ctr = @(@($r.properties.template.containers) + @($r.properties.template.initContainers) | Where-Object { $_ })
        foreach ($c in $ctr) {
            foreach ($e in @($c.env | Where-Object { $_ })) {
                if ("$($e.secretRef)") { continue }
                $v = "$($e.value)"
                if (-not $v) { continue }
                if ("$($e.name)" -match $nameRx -or $v -match $valueRx) { $n++ }
            }
        }
    }
    $n
}
function Get-SitKeyVaultSteps {
    <# Pure (framework ALIGN-AUTO-ALL SEC-10). The two setupSteps: keyvault-purge-protection (the install's vault, -Vault as
       ARM returns it) and keyvault-secrets-only (-PlainSecrets: Get-SitPlainSecretCount). -VaultRead / -ResourcesRead: ok |
       denied | missing | error. state ok | missing | unknown; how updater. #>
    param($Vault, [string]$VaultRead = 'ok', [int]$PlainSecrets = 0, [string]$ResourcesRead = 'ok', [Parameter(Mandatory)][string]$At, [string]$VaultName = '')
    $step = { param($k, $t, $s, $d) $d = ConvertTo-SitRedactedText "$d"; [ordered]@{ key = $k; title = $t; state = $s; how = 'updater'; since = '1.2.33'; checkedAt = $At; detail = $(if ($d.Length -gt 200) { $d.Substring(0, 200) } else { $d }) } }   # redacted before the cut (A m4)
    $why = { param($r) switch ($r) { 'denied' { $script:SitLiveRightsMissingText } 'missing' { 'the install''s Key Vault was not found' } default { 'the read failed - the next run tries again' } } }
    $pp = if ($VaultRead -ne 'ok' -or -not $Vault) { & $step 'keyvault-purge-protection' 'Key Vault purge protection' 'unknown' "not read: $(& $why $VaultRead)" }
        elseif ($Vault.properties.enablePurgeProtection -eq $true) { & $step 'keyvault-purge-protection' 'Key Vault purge protection' 'ok' "purge protection is on (soft delete $(if ($Vault.properties.softDeleteRetentionInDays) { "$($Vault.properties.softDeleteRetentionInDays) days" } else { 'on' }))" }
        else { & $step 'keyvault-purge-protection' 'Key Vault purge protection' 'missing' 'purge protection is off: a deleted secret could be purged before it can be recovered' }
    $so = if ($ResourcesRead -ne 'ok') { & $step 'keyvault-secrets-only' 'Secrets only in Key Vault' 'unknown' "not read: $(& $why $ResourcesRead)" }
        elseif ($PlainSecrets -eq 0) { & $step 'keyvault-secrets-only' 'Secrets only in Key Vault' 'ok' 'no secret value in the container apps'' or jobs'' settings: every secret is in Key Vault' }
        else { & $step 'keyvault-secrets-only' 'Secrets only in Key Vault' 'missing' "$PlainSecrets secret value(s) kept in app settings, container environment or job definitions instead of Key Vault" }
    @($pp, $so)
}
function Get-SitSqlAdminGroupResult {
    <# Pure (framework SQL-ADMIN-GROUP G5a). The SQL server's Entra admin (-Admin: properties.administrators as ARM returns
       it) and, when it is a group, its members (-Members: Graph directory objects with '@odata.type', id, appId).
       Expected members (the rule's point 2 as ScheduleIT builds it): people (the customer's own admins, the installer adds
       them) and the updater (the identity the rule names; ScheduleIT keeps its schema through signed procedures, so it is
       usually not one). Unexpected: any other ScheduleIT identity (SECURITY when it is internet-facing), the install's own
       identity left after an install run (the Support app is a member only for the run, SECAUDIT-1a 4a), any other
       application, a nested group (its members are admins too), anything else.
       -Identities: app id -> { Name; InternetFacing } of the install's identities. -InstallAppIds: the deploy / Support app
       ids (SIT_KEEP_AUDITED). -ServerRead / -MembersRead: ok | denied | missing | error.
       -> @{ Step; Unexpected = [ { What; Security } ] } #>
    param($Admin, [object[]]$Members = @(), [string]$ServerRead = 'ok', [string]$MembersRead = 'ok', [hashtable]$Identities = @{},
        [string[]]$InstallAppIds = @(), [Parameter(Mandatory)][string]$At)
    $step = { param($s, $how, $d) $d = ConvertTo-SitRedactedText "$d"; [ordered]@{ key = 'sql-admin-group'; title = 'SQL admin group'; state = $s; how = $how; since = '1.2.33'; checkedAt = $At; detail = $(if ($d.Length -gt 200) { $d.Substring(0, 197) + '...' } else { $d }) } }   # redacted before the cut (A m4)
    $why = { param($r, $need) switch ($r) { 'denied' { "$($script:SitLiveRightsMissingText): $need" } 'missing' { 'not found' } default { 'the read failed - the next run tries again' } } }
    if ($ServerRead -eq 'none') { return @{ Step = (& $step 'n/a' 'updater' 'this install keeps its data in Storage: no SQL server'); Unexpected = @() } }
    if ($ServerRead -ne 'ok' -or -not $Admin) { return @{ Step = (& $step 'unknown' 'updater' "the SQL server's admin not read: $(& $why $ServerRead $script:SitLiveRightsNeeds.azure)"); Unexpected = @() } }
    $type = "$($Admin.principalType)"
    if ($type -ine 'Group') {
        return @{ Step = (& $step 'missing' 'support-app' "the SQL admin is one principal ($(if ($type) { $type.ToLowerInvariant() } else { 'unknown type' })), not a group - moving it to a group is a planned step (SQL-ADMIN-GROUP G3a)"); Unexpected = @() }
    }
    if ($MembersRead -ne 'ok') { return @{ Step = (& $step 'unknown' 'updater' "the SQL admin group's members not read: $(& $why $MembersRead $script:SitLiveRightsNeeds.members)"); Unexpected = @() } }
    $inst = @($InstallAppIds | ForEach-Object { "$_".ToLowerInvariant() })
    $people = 0; $ok = [System.Collections.Generic.List[string]]::new(); $bad = [System.Collections.Generic.List[object]]::new()
    foreach ($m in @($Members | Where-Object { $_ })) {
        $t = "$($m.'@odata.type')".ToLowerInvariant(); $app = "$($m.appId)".ToLowerInvariant()
        if ($t -eq '#microsoft.graph.user') { $people++; continue }
        if ($t -eq '#microsoft.graph.serviceprincipal') {
            $me = if ($app -and $Identities.ContainsKey($app)) { $Identities[$app] } else { $null }
            if ($me -and "$($me.Name)" -eq 'id-sit-updater') { $ok.Add('id-sit-updater'); continue }
            if ($me) { $bad.Add([pscustomobject]@{ What = "$($me.Name)$(if ($me.InternetFacing) { ' (internet-facing)' })"; Security = [bool]$me.InternetFacing }); continue }
            if ($app -and $app -in $inst) { $bad.Add([pscustomobject]@{ What = 'the install identity (an install run did not close its membership)'; Security = $false }); continue }
            $bad.Add([pscustomobject]@{ What = 'another application'; Security = $false }); continue
        }
        if ($t -eq '#microsoft.graph.group') { $bad.Add([pscustomobject]@{ What = 'a nested group'; Security = $false }); continue }
        $bad.Add([pscustomobject]@{ What = "a $(($t -replace '^#microsoft\.graph\.', '')) object"; Security = $false })
    }
    $who = "$people person(s)$(if ($ok.Count) { ", $($ok -join ', ')" })"
    if ($bad.Count) { return @{ Step = (& $step 'missing' 'support-app' "unexpected member(s): $(@($bad | ForEach-Object What) -join ', ') - Invardia support removes them; expected: $who"); Unexpected = @($bad) } }
    if (-not $people -and -not $ok.Count) { return @{ Step = (& $step 'missing' 'support-app' 'the SQL admin group has no member: nobody can administer the database'); Unexpected = @() } }
    @{ Step = (& $step 'ok' 'updater' "the SQL admin is a group; members as expected: $who"); Unexpected = @() }
}
function Get-SitRightsHash {
    <# Pure. The rights file's identity (16 hex of its SHA-256, line ends ignored): a new list is checked at once. #>
    param([AllowEmptyString()][string]$Text = '')
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(("$Text" -replace "`r", '')))).Substring(0, 16).ToLowerInvariant()
}
function Get-SitLiveRightsCheckedUtc {
    <# Pure. The record's checkedUtc as a UTC DateTime (a string, or the DateTime ConvertFrom-Json made of it); $null when
       there is none or it cannot be read. #>
    param($State)
    if (-not $State) { return $null }
    $v = if ($State -is [System.Collections.IDictionary]) { $State['checkedUtc'] } else { $State.checkedUtc }
    try { ConvertTo-SitUtc $v } catch { $null }
}
function Get-SitLiveRightsResultHash {
    <# Pure (1.2.38, RIGHTS-1.8 every run). The identity of a record's RESULT (16 hex of its SHA-256): the rights file
       (rightsHash), each identity's role / state / missing / extra / never / unread, the Key Vault steps' key / state and the
       SQL admin group's state + unexpected members. Never the read time or a free-text detail (a read error's text may
       differ run to run): two reads that found the same are the same result. #>
    param($State)
    if (-not $State) { return '' }
    $j = { param($a) (@($a | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { "$_" }) -join ',') }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("rights=$($State.rightsHash)")
    foreach ($i in @($State.identities | Where-Object { $_ })) {
        $parts.Add("id=$($i.role)|$($i.state)|m:$(& $j $i.missing)|x:$(& $j $i.extra)|n:$(& $j $i.never)|u:$(& $j $i.unread)")
    }
    foreach ($k in @($State.keyVault | Where-Object { $_ })) { $parts.Add("kv=$($k.key)|$($k.state)") }
    if ($State.sqlAdmin) { $parts.Add("sql=$($State.sqlAdmin.step.state)|$(& $j @($State.sqlAdmin.unexpected | ForEach-Object { "$($_.What)" }))") }
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($parts -join "`n")))).Substring(0, 16).ToLowerInvariant()
}
function Get-SitLiveRightsReport {
    <# Pure (1.2.38, RIGHTS-1.8: "every updater run reads each identity's LIVE Azure + Graph rights"; Invardia 2026-12-09: a
       daily read plus a read on change is not enough - a right removed by hand between days must show). The updater now
       reads on EVERY run (Invoke-SitLiveRightsRead, -Read) and writes the record every run (one overwrite of a fixed-size
       blob, releases/live-rights-state.json - no history, nothing appended), so the steps, findings and the permissions
       block are never older than the last run. What does NOT grow per run: the run's log lines. The full lines (each
       identity's missing / extra, the SECURITY "ACTION REQ:" lines that make the run a finding and its mail) are written
       when the result differs from the previous record's (-Previous; Get-SitLiveRightsResultHash), when there is no
       previous report, or 24 h after the last full report - the same cadence as before for an unchanged result, at once
       for a change. Otherwise only the one summary line, saying since when it is unchanged.
       -> @{ State (the record + resultHash + reportedUtc); Lines; Full ($true = the full lines); Changed } #>
    param([Parameter(Mandatory)]$Read, $Previous, [datetime]$NowUtc = [datetime]::UtcNow)
    $state = $Read.State
    $hash = Get-SitLiveRightsResultHash $state
    $prevHash = if ($Previous) { "$($Previous.resultHash)" } else { '' }
    $prevAt = $null
    if ($Previous) { $v = if ($Previous -is [System.Collections.IDictionary]) { $Previous['reportedUtc'] } else { $Previous.reportedUtc }; try { $prevAt = ConvertTo-SitUtc $v } catch { $prevAt = $null } }
    $now = $NowUtc.ToUniversalTime()
    $changed = $hash -ne $prevHash
    $full = $changed -or -not $prevAt -or $prevAt -gt $now -or ($now - $prevAt).TotalHours -ge 24
    $repAt = if ($full) { $now } else { $prevAt }
    $state.resultHash = $hash
    $state.reportedUtc = $repAt.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $lines = @($Read.Lines)
    if (-not $full) {
        $sum = @($lines | Where-Object { "$($_.Text)" -like 'rights check: * identities read*' } | Select-Object -Last 1)
        $t = if ($sum.Count) { "$($sum[0].Text)" } else { 'rights check: read' }
        $lines = @([pscustomobject]@{ Text = "$t - unchanged since the full report at $($prevAt.ToString('yyyy-MM-dd HH:mm'))Z (the details again on a change or 24 h after it)"; Level = $(if ($sum.Count) { "$($sum[0].Level)" } else { 'INFO' }) })
    }
    @{ State = $state; Lines = $lines; Full = $full; Changed = $changed }
}
function Get-SitLiveRightsSteps {
    <# Pure. The heartbeat setupSteps of the rights check (-State: releases/live-rights-state.json, $null = never read):
       live-rights-<role> per identity, keyvault-purge-protection, keyvault-secrets-only and sql-admin-group; one
       live-rights (unknown) until the first read. A record older than 48 h (the updater stopped checking) makes every step
       unknown with the date of the last read. #>
    param($State, [datetime]$NowUtc = [datetime]::UtcNow)
    $at = $NowUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $checked = Get-SitLiveRightsCheckedUtc $State
    if (-not $checked) {
        return @([ordered]@{ key = 'live-rights'; title = 'Identity rights read live'; state = 'unknown'; how = 'updater'; since = '1.2.33'; checkedAt = $at; detail = 'not read yet: the update job reads the identities'' rights on every run' })
    }
    $iso = $checked.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $stale = ($NowUtc.ToUniversalTime() - $checked).TotalHours -gt 48
    $old = "last read $($checked.ToString('yyyy-MM-dd HH:mm'))Z - older than 48 h"
    $steps = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($State.identities | Where-Object { $_ })) {
        $s = if ($stale) { 'unknown' } else { "$($r.state)" }
        $steps.Add([ordered]@{ key = "live-rights-$($r.role)"; title = "Rights of $($r.identity)"; state = $s; how = $(if ($s -eq 'missing') { 'support-app' } else { 'updater' }); since = '1.2.33'; checkedAt = $iso
            detail = $(if ($stale) { $old } else { "$($r.detail)" }) })
    }
    foreach ($x in @(@($State.keyVault) + @($State.sqlAdmin.step) | Where-Object { $_ -and $_.key })) {
        $o = [ordered]@{}
        if ($x -is [System.Collections.IDictionary]) { foreach ($k in $x.Keys) { $o[$k] = $x[$k] } } else { foreach ($p in $x.PSObject.Properties) { $o[$p.Name] = $p.Value } }
        $o.checkedAt = $iso
        if ($stale) { $o.state = 'unknown'; $o.detail = $old }
        $steps.Add($o)
    }
    @($steps)
}
function Test-SitLiveRightsFresh {
    <# Pure. A record of the last 48 h (the findings and the permissions block come only from a fresh read). #>
    param($State, [datetime]$NowUtc = [datetime]::UtcNow)
    $c = Get-SitLiveRightsCheckedUtc $State
    if (-not $c) { return $false }
    ($NowUtc.ToUniversalTime() - $c).TotalHours -le 48
}
function Get-SitLiveRightsFindings {
    <# Pure. The setup report's findings from a fresh record (Invardia setup.ts: { id, severity, area, sinceUtc, count }; the
       ids must be in support/setup-catalog.json's findings, which Invardia stored (1.2.33) - sent unless SIT_SETUP_FINDINGS
       is 'off', Test-SitSetupFindingsOn):
         identity-never-right        error    a Never right on an internet-facing identity (SECURE-WEB-1 point 4)
         identity-right-extra        warning  a right that is not on the identity's list (reported only)
         sql-admin-unexpected-member error when a ScheduleIT internet-facing identity, else warning (SQL-ADMIN-GROUP G5a) #>
    param($State, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not (Test-SitLiveRightsFresh -State $State -NowUtc $NowUtc)) { return @() }
    $at = (Get-SitLiveRightsCheckedUtc $State).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $never = @(@($State.identities) | ForEach-Object { @($_.never) } | Where-Object { $_ }).Count
    $extra = @(@($State.identities) | ForEach-Object { @($_.extra) } | Where-Object { $_ }).Count
    $sqlBad = @(@($State.sqlAdmin.unexpected) | Where-Object { $_ })
    @(
        if ($never) { [ordered]@{ id = 'identity-never-right'; severity = 'error'; area = 'identity'; sinceUtc = $at; count = $never } }
        if ($extra) { [ordered]@{ id = 'identity-right-extra'; severity = 'warning'; area = 'permissions'; sinceUtc = $at; count = $extra } }
        if ($sqlBad.Count) { [ordered]@{ id = 'sql-admin-unexpected-member'; severity = $(if (@($sqlBad | Where-Object { $_.Security }).Count) { 'error' } else { 'warning' }); area = 'identity'; sinceUtc = $at; count = $sqlBad.Count } }
    )
}
function Get-SitLiveRightsPermissions {
    <# Pure. The setup report's permissions block { expected, missing, extra } + missingIds from a fresh record in which
       every identity was read in full; $null otherwise (an unread identity would count as nothing missing). #>
    param($State, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not (Test-SitLiveRightsFresh -State $State -NowUtc $NowUtc)) { return $null }
    $ids = @($State.identities | Where-Object { $_ })
    if (-not $ids.Count -or @($ids | Where-Object { @($_.unread | Where-Object { $_ }).Count }).Count) { return $null }
    $sum = { param($f) [int](@($ids | ForEach-Object { @($_.$f | Where-Object { $_ }).Count }) | Measure-Object -Sum).Sum }
    [ordered]@{ permissions = [ordered]@{ expected = [int](@($ids | ForEach-Object { [int]$_.expected }) | Measure-Object -Sum).Sum; missing = (& $sum 'missing'); extra = ((& $sum 'extra') + (& $sum 'never')) }
        missingIds = @(@($ids | ForEach-Object { @($_.missingIds) } | Where-Object { $_ } | Select-Object -Unique) | Select-Object -First 200) }
}
function Test-SitSetupFindingsOn {
    <# Pure. Are the setup report's findings sent? Their ids must be in Invardia's stored catalogue (an unknown finding id
       refuses the WHOLE report - Invardia setup.ts); Invardia stored support/setup-catalog.json with the three ids (back office
       1.0.1671, read back 2026-12-08), so since 1.2.33 they are ON unless SIT_SETUP_FINDINGS is 'off' - empty / missing = on,
       as the setup report itself (Test-SitSetupReportOn), so existing installs need no redeploy. #>
    param([AllowEmptyString()][AllowNull()][string]$Setting = '')
    "$Setting".Trim() -ine 'off'
}
function New-SitLiveRightsState {
    <# Pure. The record releases/live-rights-state.json: checkedUtc, rightsHash, the identities' results, the two Key Vault
       steps and the SQL admin group's step + unexpected members. 1.2.37: -InstallKind customer | vendor (installKind, left
       out when none) - the watcher's heartbeat optionalComponents customer-install / vendor-install
       (Get-SitLiveRightsInstallKind). #>
    param([Parameter(Mandatory)][datetime]$CheckedUtc, [Parameter(Mandatory)][string]$RightsHash, [object[]]$Identities = @(), [object[]]$KeyVault = @(), $SqlAdmin,
        [ValidateSet('', 'customer', 'vendor')][string]$InstallKind = '')
    $o = [ordered]@{ checkedUtc = $CheckedUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); rightsHash = $RightsHash
        identities = @($Identities); keyVault = @($KeyVault)
        sqlAdmin = $(if ($SqlAdmin) { [ordered]@{ step = $SqlAdmin.Step; unexpected = @($SqlAdmin.Unexpected) } } else { $null }) }
    if ($InstallKind) { $o.installKind = $InstallKind }
    $o
}
function Invoke-SitLiveRightsRead {
    <# The updater's read on every run (1.2.38; daily before) (GET only; nothing is written to Azure or Graph). With the updater's own identity (-Auth):
       the install's identities (ARM, Reader on the resource group; else the deploy's SIT_IDENTITY_NAMES + Graph by app id),
       the role definitions and each identity's role assignments (at, above and below the resource group), its Graph app
       role assignments (Application.Read.All), the Key Vault and the container apps / jobs (SEC-10), the SQL server's admin
       and its group's members (GroupMember.Read.All). A 403 is the read right missing ('denied'), never a failure.
       -Rights: the rights file the install runs. -Customer: a customer install. -IdentityNames: name -> client id
       (ConvertFrom-SitIdentityNames). -> New-SitLiveRightsState's record (with -RightsHash) and Lines [ { Text; Level } ];
       the summary line names the read's cost (GET calls, seconds) - it runs every 15 min, so it must stay cheap.
       -MaxSec (1.2.38 review B-L2, lane l39d): the read's OWN time cap - once it has run that long, every later GET is not
       made (an 'error' read, never a failure) and the result says Capped = $true; the updater then keeps the last complete
       record. The read runs before the Invardia calls, whose Retry-After budget is what is left of the run limit
       (Get-SitRetryBudget), so an uncapped slow read could spend it. 0 = no cap. -Clock: a test seam (seconds so far). #>
    param([Parameter(Mandatory)][string]$ResourceGroupId, [Parameter(Mandatory)]$Rights, [Parameter(Mandatory)][string]$RightsHash, [switch]$Customer,
        [string]$VaultName = '', [string]$SqlServerName = '', [switch]$NoSql, [System.Collections.IDictionary]$IdentityNames = @{}, [string[]]$InstallAppIds = @(),
        [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow, [ValidateRange(0, 600)][int]$MaxSec = 0, [scriptblock]$Clock)
    $arm = 'https://management.azure.com'; $rg = $ResourceGroupId.TrimEnd('/')
    $lines = [System.Collections.Generic.List[object]]::new()
    $say = { param($t, $l = 'INFO') $lines.Add([pscustomobject]@{ Text = $t; Level = $l }) }
    $cost = @{ Gets = 0; Clock = [Diagnostics.Stopwatch]::StartNew(); Capped = $false }
    $secs = if ($Clock) { $Clock } else { { $cost.Clock.Elapsed.TotalSeconds } }
    $cap = { if ($MaxSec -gt 0 -and (& $secs) -ge $MaxSec) { $cost.Capped = $true; throw "rights check: its time cap of $MaxSec s was reached - not read this run" } }
    $get = { param($u) & $cap; $cost.Gets++; Invoke-SitRest -Uri $u -Auth $Auth -MaxRetries 2 }
    $all = { param($u) & $cap; $cost.Gets++; @(Invoke-SitRest -Uri $u -Auth $Auth -All -MaxRetries 2) }
    $at = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    # ---- the install's resources and identities (Reader on the resource group) ----
    $resRead = 'ok'; $res = @()
    try { $res = & $all "$arm$rg/resources?api-version=2021-04-01" } catch { $resRead = Get-SitReadOutcome "$_"; & $say "rights check: the resource group not read ($resRead) - $(if ($resRead -eq 'denied') { "$($script:SitLiveRightsMissingText): $($script:SitLiveRightsNeeds.azure)" } else { ("$_" -split "`n")[0] })" 'WARN' }
    $byType = { param($t) @($res | Where-Object { "$($_.type)" -ieq $t }) }
    $live = @{}   # identity name -> @{ principalId; clientId }
    if ($resRead -eq 'ok') {
        try { foreach ($i in (& $all "$arm$rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities?api-version=2023-01-31")) { $live["$($i.name)"] = @{ principalId = "$($i.properties.principalId)"; clientId = "$($i.properties.clientId)".ToLowerInvariant() } } }
        catch { & $say "rights check: the identities not read ($(Get-SitReadOutcome "$_"))" 'WARN' }
    }
    # without Reader: the deploy's list of the install's identities, their object ids from Graph by app id
    foreach ($k in @($IdentityNames.Keys)) {
        if ($live.ContainsKey($k)) { continue }
        $cid = "$($IdentityNames[$k])".ToLowerInvariant(); $p = ''
        try { $p = "$((& $get "https://graph.microsoft.com/v1.0/servicePrincipals(appId='$cid')?`$select=id").id)" } catch { }
        $live[$k] = @{ principalId = $p; clientId = $cid }
    }
    $find = { param($t, $rx) @(& $byType $t | Where-Object { "$($_.name)" -match $rx })[0] }
    $kvRes = if ($VaultName) { @(& $byType 'Microsoft.KeyVault/vaults' | Where-Object { "$($_.name)" -ieq $VaultName })[0] } else { & $find 'Microsoft.KeyVault/vaults' '^kv-sit' }
    $kvName = if ($VaultName) { $VaultName } elseif ($kvRes) { "$($kvRes.name)" } else { '' }
    $sqlName = if ($SqlServerName) { $SqlServerName } else { "$((& $find 'Microsoft.Sql/servers' '^sql-sit').name)" }
    $stRes = & $find 'Microsoft.Storage/storageAccounts' '^stsit'
    $acrRes = & $find 'Microsoft.ContainerRegistry/registries' '^acrsit'
    $names = @{ RgId = $rg; StId = $(if ($stRes) { "$($stRes.id)" } else { '' }); AcrId = $(if ($acrRes) { "$($acrRes.id)" } else { '' })
        KvId = $(if ($kvName) { "$rg/providers/Microsoft.KeyVault/vaults/$kvName" } else { '' }); SqlId = $(if ($sqlName) { "$rg/providers/Microsoft.Sql/servers/$sqlName" } else { '' }) }
    # does a listed scope exist here? top-level resources from the list; a child (table, container, queue, secret) by a GET
    $top = @{}; foreach ($x in $res) { $top["$($x.id)".ToLowerInvariant()] = $true }
    $childApi = @{ 'tableservices' = '2023-05-01'; 'blobservices' = '2023-05-01'; 'queueservices' = '2023-05-01'; 'secrets' = '2023-07-01' }
    $seen = @{}
    $exists = {
        param($Id)
        if ($resRead -ne 'ok') { return $true }
        if ($Id -ieq $rg -or $top.ContainsKey($Id)) { return $true }
        if ($seen.ContainsKey($Id)) { return $seen[$Id] }
        $api = $null; foreach ($k in $childApi.Keys) { if ($Id -match "/$k(/|$)") { $api = $childApi[$k] } }
        $v = if (-not $api) { $false } else { try { $null = & $get "$arm$Id`?api-version=$api"; $true } catch { (Get-SitReadOutcome "$_") -ne 'missing' } }
        $seen[$Id] = $v; $v
    }   # run from Compare-SitIdentityRights, it sees this function's variables (the caller's scope)
    # ---- role definitions (names of every role assignable here) ----
    $roleName = @{}
    if ($resRead -eq 'ok') {
        try { foreach ($d in (& $all "$arm$rg/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01")) { $roleName["$($d.name)".ToLowerInvariant()] = "$($d.properties.roleName)" } }
        catch { & $say "rights check: the role definitions not read ($(Get-SitReadOutcome "$_"))" 'WARN' }
    }
    # ---- Microsoft Graph's app roles ----
    $graphRead = 'ok'; $graphSp = $null; $roleValue = @{}
    try { $graphSp = & $get "https://graph.microsoft.com/v1.0/servicePrincipals(appId='$($script:SitGraphAppId)')?`$select=id,appRoles"; foreach ($r in @($graphSp.appRoles)) { $roleValue["$($r.id)"] = "$($r.value)" } }
    catch { $graphRead = Get-SitReadOutcome "$_"; if ($graphRead -eq 'missing') { $graphRead = 'error' }; & $say "rights check: Microsoft Graph's roles not read ($graphRead)$(if ($graphRead -eq 'denied') { " - $($script:SitLiveRightsMissingText): $($script:SitLiveRightsNeeds.graph)" })" 'WARN' }
    # ---- each identity ----
    $results = [System.Collections.Generic.List[object]]::new()
    $ident = @{}   # app id -> @{ Name; InternetFacing } (the SQL admin group's members)
    $expected = @(Get-SitExpectedRights -Rights $Rights -Customer:$Customer)
    foreach ($e in $expected) { if ($live.ContainsKey($e.Identity) -and $live[$e.Identity].clientId) { $ident[$live[$e.Identity].clientId] = @{ Name = $e.Identity; InternetFacing = $e.InternetFacing } } }
    foreach ($e in $expected) {
        if (-not $live.ContainsKey($e.Identity)) { continue }   # not deployed at this install (a vendor-only job's identity)
        $pid_ = "$($live[$e.Identity].principalId)"
        $azRead = if ($resRead -eq 'denied') { 'denied' } elseif ($resRead -ne 'ok' -or -not $pid_) { 'error' } else { 'ok' }
        $az = @()
        if ($azRead -eq 'ok') {
            try {
                $f = [uri]::EscapeDataString("principalId eq '$pid_'")
                $az = @(foreach ($a in (& $all "$arm$rg/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$f")) {
                    if ("$($a.properties.principalId)" -ne $pid_) { continue }
                    $rid = ("$($a.properties.roleDefinitionId)" -split '/')[-1].ToLowerInvariant()
                    [pscustomobject]@{ RoleName = $(if ($roleName.ContainsKey($rid)) { $roleName[$rid] } else { $rid }); RoleId = $rid; Scope = "$($a.properties.scope)" }
                })
            } catch { $azRead = Get-SitReadOutcome "$_"; if ($azRead -eq 'missing') { $azRead = 'error' } }
        }
        $gRead = if ($graphRead -ne 'ok') { $graphRead } elseif (-not $pid_) { 'error' } else { 'ok' }
        $g = @()
        if ($gRead -eq 'ok') {
            try { $g = @(& $all "https://graph.microsoft.com/v1.0/servicePrincipals/$pid_/appRoleAssignments" | Where-Object { "$($_.resourceId)" -eq "$($graphSp.id)" } | ForEach-Object { $roleValue["$($_.appRoleId)"] } | Where-Object { $_ }) }
            catch { $gRead = Get-SitReadOutcome "$_"; if ($gRead -eq 'missing') { $gRead = 'error' } }
        }
        $c = Compare-SitIdentityRights -Expected $e -Azure $az -Graph $g -Names $names -AzureRead $azRead -GraphRead $gRead -Exists $exists
        $results.Add($c)
        if ($c.never.Count) { & $say "ACTION REQ: SECURITY: $($e.Identity) $(if ($e.InternetFacing) { 'is internet-facing and ' })holds $($c.never -join ', ') - never allowed ($(if ($e.InternetFacing) { 'SECURE-WEB-1; ' })a job write right is per job only, RIGHTS-1 7b); Invardia support removes it" 'ERROR' }
        if ($c.missing.Count) { & $say "rights check: $($e.Identity) misses $($c.missing -join ', ') - Invardia support grants it (or the next installer run)" 'WARN' }
        if ($c.extra.Count) { & $say "rights check: $($e.Identity) also holds $($c.extra -join ', ') (not on its list; reported only)" 'WARN' }
    }
    # ---- SEC-10: the Key Vault and where the secrets are ----
    $vault = $null; $vaultRead = 'ok'
    if (-not $kvName) { $vaultRead = if ($resRead -eq 'ok') { 'missing' } else { $resRead } }
    else { try { $vault = & $get "$arm$rg/providers/Microsoft.KeyVault/vaults/$kvName`?api-version=2023-07-01" } catch { $vaultRead = Get-SitReadOutcome "$_" } }
    $apps = [System.Collections.Generic.List[object]]::new(); $appsRead = $resRead
    if ($resRead -eq 'ok') {
        foreach ($x in @(& $byType 'Microsoft.App/containerApps') + @(& $byType 'Microsoft.App/jobs')) {
            try { $apps.Add((& $get "$arm$($x.id)?api-version=2025-01-01")) } catch { $o = Get-SitReadOutcome "$_"; if ($o -ne 'missing') { $appsRead = $o } }
        }
    }
    $kvSteps = @(Get-SitKeyVaultSteps -Vault $vault -VaultRead $vaultRead -PlainSecrets (Get-SitPlainSecretCount -Resources @($apps)) -ResourcesRead $appsRead -At $at -VaultName $kvName)
    # ---- SQL-ADMIN-GROUP G5a ----
    $admin = $null; $srvRead = 'ok'; $members = @(); $memRead = 'ok'
    if ($NoSql) { $srvRead = 'none' }
    elseif (-not $sqlName) { $srvRead = if ($resRead -eq 'ok') { 'missing' } else { $resRead } }
    else { try { $admin = (& $get "$arm$rg/providers/Microsoft.Sql/servers/$sqlName`?api-version=2023-08-01-preview").properties.administrators } catch { $srvRead = Get-SitReadOutcome "$_" } }
    if ($admin -and "$($admin.principalType)" -ieq 'Group' -and "$($admin.sid)" -match '^[0-9a-fA-F-]{36}$') {
        try { $members = @(& $all "https://graph.microsoft.com/v1.0/groups/$($admin.sid)/members") } catch { $memRead = Get-SitReadOutcome "$_" }
    }
    $sqlA = Get-SitSqlAdminGroupResult -Admin $admin -Members $members -ServerRead $srvRead -MembersRead $memRead -Identities $ident -InstallAppIds $InstallAppIds -At $at
    foreach ($u in @($sqlA.Unexpected)) { & $say "ACTION REQ: $(if ($u.Security) { 'SECURITY: ' })the SQL admin group holds $($u.What) - not an expected member (SQL-ADMIN-GROUP G5a); Invardia support removes it" $(if ($u.Security) { 'ERROR' } else { 'WARN' }) }
    foreach ($s in $kvSteps) { if ($s.state -eq 'missing') { & $say "rights check: $($s.title): $($s.detail)" 'WARN' } }
    $state = New-SitLiveRightsState -CheckedUtc $NowUtc -RightsHash $RightsHash -Identities @($results) -KeyVault $kvSteps -SqlAdmin $sqlA -InstallKind $(if ($Customer) { 'customer' } else { 'vendor' })
    $n = @{ ok = @($results | Where-Object state -eq 'ok').Count; missing = @($results | Where-Object state -eq 'missing').Count; unknown = @($results | Where-Object state -eq 'unknown').Count }
    & $say "rights check: $($results.Count) identities read - $($n.ok) ok, $($n.missing) missing, $($n.unknown) not read; Key Vault: $(@($kvSteps | ForEach-Object { "$($_.key) $($_.state)" }) -join ', '); SQL admin: $($sqlA.Step.state) ($($cost.Gets) GET calls, $([math]::Round($cost.Clock.Elapsed.TotalSeconds, 1)) s)" $(if ($n.missing -or @($results | Where-Object { $_.never.Count }).Count) { 'WARN' } else { 'OK' })
    if ($cost.Capped) { & $say "rights check: stopped at its time cap of $MaxSec s after $($cost.Gets) GET calls - the rest is read on the next run; the last complete result stays reported" 'WARN' }
    [pscustomobject]@{ State = $state; Lines = @($lines); Capped = [bool]$cost.Capped }
}
