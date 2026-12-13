#Requires -Version 7.2
<#
  Deploy-ScheduleITBase.ps1 -- idempotent ARM REST deploy of the ScheduleIT Azure base (no Az modules, no az CLI).

  Creates / converges:
    rg-sit
      stsit<t>          storage: OAuth only (shared key OFF), TLS1.2, blob versioning + soft delete
                        blob containers: config (jobs.json, versioned), logs (one append blob per run)
                        tables: runs, commands, audit, agents
                        queue: sit-commands (bare wake-ups for caj-sit-commands); sit-pkg-<profile> per rights
                        profile (the shared Azure runner's runs, ADMIN-UX-1 phase 3)
      log-sit           Log Analytics (Container Apps logs)
      cae-sit           Container Apps environment (consumption)
      acrsit<t>         Container registry (Basic, admin user OFF)
      id-sit-*          one user-assigned managed identity per cloud job + the watcher
      kv-sit-<t>        Key Vault (RBAC, purge protection): ONE secret, invardia-install-key (Invardia's install key;
                        a placeholder until Invardia writes it); only id-sit-updater reads it (owner 2026-11-29)
    RBAC (data plane, least privilege): EVERY identity and Azure right comes from deploy/sit-identity-rights.json
    (framework RIGHTS-1) - this script has no rights table of its own.

  -Install (SIT-CUSTOMER-INSTALL-1; deploy\SitInstall.ps1): internal (the default) = the vendor's own install, as before;
  a customer name = its profile internal\installs\<name>.json (tenant, subscription, resource group, edition, ring) and its
  OWN facts file. Tags, edition and ring come from the profile; a customer gets no vendor-only role.

  Auth: internal = since 1.2.36 the Invardia Support app of the internal install's Support environment
  (INTERNAL-VIA-SUPPORT, owner decision c5ee0575; deploy\internal\SitInternalInstall.ps1) - never the Tier-0 management
  identity, never a fallback to it; explicit subscription, never interactive. A customer = the Invardia
  Support app of its tenant (Connect-InvardiaSupport -Environment <handle>), every change in the customer's audit log.
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal',
    # the internal install only (a customer's come from its profile): default the profile's values
    [string]$TenantId, [string]$SubscriptionId, [string]$ResourceGroup, [string]$Location,
    # rights profile azure-reader reads ONLY these resource groups of the install's subscription, never the whole
    # subscription (review 1.2.16 M2). Left out: the value kept in the install's facts, else the install's own group.
    [string[]]$PkgReaderResourceGroups,
    # GLOBAL-NAME-TOKEN-1: pin the install token of the global names (12 hex; the way out when a name is taken elsewhere)
    [ValidatePattern('^$|^([0-9a-f]{6}|[0-9a-f]{12})$')][string]$NameToken,
    # PRIVATE-SUPPORT-READ-1 (lane l44a): the support-query read path - 'on' creates id-sit-support-read and grants its rights
    # (the rights file role support-read); left out = the value kept in the install's facts, else OFF. NEW rights: set it only
    # after the owner's decision (15f4b90b), relayed by Invardia
    [ValidateSet('', 'on', 'off')][string]$SupportQuery = '',
    [string]$Reason = 'ScheduleIT install: converge the Azure base'   # a customer's audit log shows it
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install -Override $PSBoundParameters
# the internal install: only inside a Support-app run opened for the deploy (it always closes the grants opened below) -
# refused before any sign-in or write (1.2.36 review round 1 M1); a customer install is unchanged
Assert-SitInternalDeployRun -Profile $inst -Script 'deploy\Deploy-ScheduleITBase.ps1'
$TenantId = $inst.TenantId; $SubscriptionId = $inst.SubscriptionId; $ResourceGroup = $inst.ResourceGroup; $Location = $inst.Location
Import-Module (Join-Path $PSScriptRoot '..\src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
$ia = Get-SitInstallAuth -Profile $inst -Reason $Reason -ResolveObjectId   # INTERNAL-VIA-SUPPORT: the internal install's deploy identity is its Support app too
$auth = $ia.Auth

# Identities and their Azure rights come ONLY from deploy/sit-identity-rights.json (framework RIGHTS-1), as this install uses it
# PRIVATE-SUPPORT-READ-1 (lane l44a): the support-query setting - the parameter, else the facts' value, else off
$supportQueryNow = if ($SupportQuery) { $SupportQuery } elseif ((Test-Path -LiteralPath $inst.FactsPath) -and (Test-SitSupportQueryOn (Get-Content -LiteralPath $inst.FactsPath -Raw | ConvertFrom-Json))) { 'on' } else { 'off' }
Write-SitLog "support-query read path: $supportQueryNow$(if ($supportQueryNow -ne 'on') { ' (id-sit-support-read and its rights are not created; opt-in, owner decision 15f4b90b)' })" INFO
$rights = Get-SitInstallRights -Profile $inst -Rights (Get-Content (Join-Path $PSScriptRoot 'sit-identity-rights.json') -Raw | ConvertFrom-Json) -DeployPrincipalId $ia.ObjectId -SupportQuery ($supportQueryNow -eq 'on')
$CloudJobIdentities = @($rights.roles | Where-Object { $_.identity -like 'id-sit-*' } | ForEach-Object identity)
# Framework §5.5 naming (product code 'sit', approved by Invardia 2026-11-19): <type>-sit[-<purpose>]; globally unique
# names add the install token <t> (GLOBAL-NAME-TOKEN-1, owner 2026-12-04): a NEW install 12 hex of
# SHA-256(tenant|subscription|rg); an existing one keeps the token its resource group already holds; the internal install
# pins its 6-hex legacy token. Install id = 'sit-' + 12 hex of SHA-256(tenant|subscription|rg).
$InstallId    = Get-SitInstallId -TenantId $TenantId -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup
$inRg = if ($NameToken -or $inst.NameToken) { @() }   # pinned (the internal install always): nothing to look up
    else { try { @((Invoke-SitRest -Uri "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/resources?api-version=2021-04-01" -Auth $auth -All) | ForEach-Object { "$($_.name)" }) } catch { if ("$_" -match 'HTTP 404|ResourceGroupNotFound') { @() } else { throw } } }
# before any write of a NEW customer install (install review M3): the region preflight (providers registered when they are
# not, Container Apps in the compute region, Azure SQL in the SQL region) and - Pro - one read of Invardia's install
# package. The internal install and a re-converge of an existing install skip it.
if ($inst.Kind -ne 'internal') {
    $haveRg = if ($NameToken -or $inst.NameToken) { try { @((Invoke-SitRest -Uri "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/resources?api-version=2021-04-01" -Auth $auth -All) | ForEach-Object { "$($_.name)" }) } catch { @() } } else { $inRg }
    if (Test-SitInstallExists -Names $haveRg) { Write-SitLog 'the install exists already (a re-converge): no region preflight' INFO }
    else { Test-SitRegionPreflight -Auth $auth -SubscriptionId $SubscriptionId -Location $Location -SqlLocation $inst.SqlLocation -Register }   # compute here, SQL in its own region
    if ($inst.Channel -eq 'pro') { Test-SitPackagePreflight -Auth $auth -TenantId $TenantId -Ring $inst.Ring }
}
$t            = Resolve-SitNameToken -Profile $inst -Existing $inRg -NameToken $NameToken
$globalNames  = Get-SitGlobalNames -Token $t   # within Azure's length limits, or refused
$StorageName  = $globalNames.Storage
$RegistryName = $globalNames.Registry
$VaultName    = $globalNames.KeyVault         # framework §5.5: kv-<p>-<t>
$InstallKeySecret = 'invardia-install-key'
Import-Module (Join-Path $PSScriptRoot '..\src\ScheduleIT\ScheduleIT.psm1') -Force   # Resolve-SitReaderScopes (pure)
# ENGINE-JOB-RIGHT-NARROW (1.2.48, owner decision 3ef43d9b; framework RIGHTS-1 v2 point 7b): a rights file that gives a
# ScheduleIT identity a job write right at the resource group or wider, or a right on the updater / image patch / support-query
# jobs beyond the updater's own and the image patch's (decision a5491fd1), is REFUSED before anything is granted
$jobRightFindings = @(Get-SitJobRightRowFindings -Rights $rights)
if ($jobRightFindings.Count) { throw "the rights file breaks RIGHTS-1 7b (job rights per job, never resource-group wide) - nothing granted: $($jobRightFindings -join ' | ')" }
# azure-reader's resource groups (review 1.2.16 M2): the parameter, else the kept setting, else the install's own group
if (-not $PSBoundParameters.ContainsKey('PkgReaderResourceGroups')) {
    $kept = $inst.FactsPath
    $prev = if (Test-Path -LiteralPath $kept) { @((Get-Content -LiteralPath $kept -Raw | ConvertFrom-Json).PSObject.Properties['pkgReaderResourceGroups'].Value | Where-Object { $_ }) } else { @() }
    $PkgReaderResourceGroups = if ($prev) { $prev } else { @($ResourceGroup) }
}
$readerScopes = @(Resolve-SitReaderScopes -SubscriptionId $SubscriptionId -ResourceGroups $PkgReaderResourceGroups)

$arm   = 'https://management.azure.com'
$subId = "/subscriptions/$SubscriptionId"
$rgId  = "$subId/resourceGroups/$ResourceGroup"
# the 7 resource-group tags (framework §5.5), from the install's profile (a customer's never say internal)
$tags  = Get-SitInstallTags -Profile $inst -InstallId $InstallId

function Put([string]$Id, [string]$Api, $Body) {
    $r = Invoke-SitRest -Method PUT -Uri "$arm$Id`?api-version=$Api" -Body $Body -Auth $auth
    Write-SitLog "PUT $($Id.Split('/')[-1]) ($Api)" OK
    return $r
}
# a globally unique name: a create refused because the name is taken (or held by a deleted vault) is said in plain words
# with the way out, never a raw 409 (GLOBAL-NAME-TOKEN-1 point 3)
function Put-SitGlobal([string]$Kind, [string]$Name, [string]$Id, [string]$Api, $Body) {
    try { Put $Id $Api $Body } catch { $m = Get-SitNameTakenMessage -Kind $Kind -Name $Name -ErrorText "$_"; if ($m) { throw $m }; throw }
}
function Get-Arm([string]$Id, [string]$Api) {
    try { Invoke-SitRest -Uri "$arm$Id`?api-version=$Api" -Auth $auth -MaxRetries 1 } catch { if ($_ -match 'HTTP 404') { $null } else { throw } }
}
function Wait-Provisioned([string]$Id, [string]$Api) {
    for ($i = 0; $i -lt 90; $i++) {
        $r = Get-Arm $Id $Api
        $s = $r.properties.provisioningState
        if ($s -eq 'Succeeded') { return $r }
        if ($s -in 'Failed', 'Canceled') { throw "$Id provisioning $s" }
        Start-Sleep 10
    }
    throw "$Id not provisioned after 15 min"
}
# built-in roles are resolved BY NAME at run time (a mistyped GUID failed the first deploy)
$roleDef = @{}
function Get-RoleDefId([string]$RoleName) {
    if (-not $roleDef.ContainsKey($RoleName)) {
        $f = [uri]::EscapeDataString("roleName eq '$RoleName'")
        $rd = @(Invoke-SitRest -Uri "$arm$subId/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$f" -Auth $auth -All)
        if ($rd.Count -ne 1) { throw "built-in role '$RoleName' not found" }
        $roleDef[$RoleName] = $rd[0].name
    }
    $roleDef[$RoleName]
}
# the deploy identity's OWN grants are opened for the run and closed at its end (SECAUDIT-1a) - at EVERY install, the internal
# one too (INTERNAL-VIA-SUPPORT, Invardia ruling 2026-12-08: the Support app holds at internal exactly what it holds at a
# customer). The deploy identity never holds a standing grant (install review HIGH, 2026-12-04), so EVERY one is recorded -
# also one that already existed - and recorded BEFORE it is made, in the install's grant record (<name>.open-grants.json),
# so a run that stops anywhere leaves nothing the close does not see (deploy\Close-SitInstallGrants.ps1).
function Grant([string]$Scope, [string]$PrincipalId, [string]$Role, [string]$Condition, [switch]$Standing) {
    # deterministic assignment name => idempotent (Get-SitRoleAssignmentName, deploy\SitInstall.ps1: the same in Deploy-SitWeb)
    $name = Get-SitRoleAssignmentName -Scope $Scope -PrincipalId $PrincipalId -Role $Role
    # -Standing: a right the customer's consent keeps (the Support app's sender on sit-support), never closed at the run's end
    $track = $PrincipalId -eq $ia.ObjectId -and -not $Standing
    if ($track) { Add-SitOpenGrantRecord -Profile $inst -Entry "$Scope/providers/Microsoft.Authorization/roleAssignments/$name|$Role" }
    $body = @{ properties = @{ roleDefinitionId = "$subId/providers/Microsoft.Authorization/roleDefinitions/$(Get-RoleDefId $Role)"; principalId = $PrincipalId; principalType = $(if ($ia.PrincipalType -and $PrincipalId -eq $ia.ObjectId) { $ia.PrincipalType } else { 'ServicePrincipal' }) } }
    if ($Condition) { $body.properties.condition = $Condition; $body.properties.conditionVersion = '2.0' }
    try { Put "$Scope/providers/Microsoft.Authorization/roleAssignments/$name" '2022-04-01' $body | Out-Null }
    catch {
        if ($_ -notmatch 'RoleAssignmentExists') { throw }
        Write-SitLog "role $Role for $PrincipalId exists" OK
        # the same right under another assignment name: that one is recorded too, so the close removes it
        if ($track) {
            $rid = "$subId/providers/Microsoft.Authorization/roleDefinitions/$(Get-RoleDefId $Role)"
            foreach ($x in @((Invoke-SitRest -Uri "$arm$Scope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" -Auth $auth).value | Where-Object { "$($_.properties.principalId)" -eq $PrincipalId -and "$($_.properties.roleDefinitionId)" -eq $rid -and "$($_.properties.scope)" -eq $Scope })) {
                Add-SitOpenGrantRecord -Profile $inst -Entry "$($x.id)|$Role"
            }
        }
    }
}

# ---- resource group + storage -------------------------------------------------------------------------------
Put $rgId '2021-04-01' @{ location = $Location; tags = $tags } | Out-Null

$stId = "$rgId/providers/Microsoft.Storage/storageAccounts/$StorageName"
Put-SitGlobal 'storage' $StorageName $stId '2023-05-01' @{
    location = $Location; kind = 'StorageV2'; sku = @{ name = 'Standard_LRS' }; tags = $tags
    properties = @{
        allowSharedKeyAccess = $false; minimumTlsVersion = 'TLS1_2'; supportsHttpsTrafficOnly = $true
        allowBlobPublicAccess = $false; defaultToOAuthAuthentication = $true; publicNetworkAccess = 'Enabled'
    }
} | Out-Null
Wait-Provisioned $stId '2023-05-01' | Out-Null
Put "$stId/blobServices/default" '2023-05-01' @{ properties = @{
    isVersioningEnabled = $true
    deleteRetentionPolicy = @{ enabled = $true; days = 30 }
    containerDeleteRetentionPolicy = @{ enabled = $true; days = 30 }
} } | Out-Null
# sit-pkg-inbox: the package repo's pushes land here (owner 2026-11-28), write-only for GitHub, collected by caj-sit-commands
foreach ($c in 'config', 'logs', 'sit-signin-sessions', 'releases', 'sit-pkg-inbox') { Put "$stId/blobServices/default/containers/$c" '2023-05-01' @{ properties = @{ publicAccess = 'None' } } | Out-Null }
foreach ($tb in 'runs', 'commands', 'audit', 'agents', 'alerts', 'roles', 'hosts') { Put "$stId/tableServices/default/tables/$tb" '2023-05-01' @{} | Out-Null }
# the wake-up queue for caj-sit-commands (owner/Invardia 2026-11-24, option B'): the portal may only enqueue to it
Put "$stId/queueServices/default/queues/sit-commands" '2023-05-01' @{ properties = @{ metadata = @{ purpose = 'wake-up for caj-sit-commands' } } } | Out-Null
# QUEUE-START-1 (owner decision d9d532f5 "A) Queue start"; 1.2.48): the start queue of each job that runs as another identity
# (sit-intune-check, sit-dismiss-riskyuser, sit-pkg-proof) - only where the install's rights copy names it (the vendor's
# install: a customer's copy drops them, Get-SitInstallRights), so its rights below can be granted and read back
$qsAllRows = @($rights.roles | ForEach-Object { @($_.rights.azure) } | ForEach-Object { ("$_" -replace '\s*\[[^\]]*\]', '').Trim() })
foreach ($qj in @(Get-SitQueueStartJobs)) {
    $qq = Get-SitQueueStartQueue $qj
    if (@($qsAllRows | Where-Object { $_ -like "*@<st>/queues/$qq" }).Count) { Put "$stId/queueServices/default/queues/$qq" '2023-05-01' @{ properties = @{ metadata = @{ purpose = "start messages for $qj (QUEUE-START-1)" } } } | Out-Null }
}
# the ONE queue the Invardia Support app may send to: its support requests for caj-sit-support (SECAUDIT-1a 4b), customer installs
if ($inst.Kind -ne 'internal') { Put "$stId/queueServices/default/queues/sit-support" '2023-05-01' @{ properties = @{ metadata = @{ purpose = 'support requests for caj-sit-support' } } } | Out-Null }
# PRIVATE-SUPPORT-READ-1 v2 (lane l44a, EPS finding S4): the support-query job's OWN queue - the signed read requests, the job's
# only trigger (no ARM start). Only while the support-query read path is on (its role is in the install's rights copy)
if (@($rights.roles | Where-Object role -eq 'support-read').Count) { Put "$stId/queueServices/default/queues/sit-support-query" '2023-05-01' @{ properties = @{ metadata = @{ purpose = 'signed support read requests for caj-sit-support-query' } } } | Out-Null }
# the wake of the install's OWN image patch job (1.2.23, Invardia ruling 2026-12-05; the EVENTS-WAKE-1 pattern): the updater
# sends the signed image-only release it pulled; caj-sit-imagepatch verifies it and acts. Customer installs (the vendor's
# install is woken by Invardia on Invardia's queue). Its three rights (the updater's Sender, the job's Processor + Reader;
# Invardia ruling 2026-12-05) are granted below with every other row and read back.
if ($inst.Kind -ne 'internal') { Put "$stId/queueServices/default/queues/sit-imagepatch" '2023-05-01' @{ properties = @{ metadata = @{ purpose = 'wake for caj-sit-imagepatch' } } } | Out-Null }
# the SHARED Azure runner (ADMIN-UX-1 phase 3; SHARED-AZURE-RUNNER-1 + RIGHTS-PROFILES-1, owner 2026-12-01): one queue per
# rights profile, sit-pkg-<profile>, from the rights file's 'sharedRunner' blocks (the runs of its jobs, planned or Run now)
foreach ($sr in @($rights.roles | Where-Object { $_.PSObject.Properties['sharedRunner'] -and $_.sharedRunner })) {
    $q = "$($sr.sharedRunner.queue)"
    if ($q -cnotmatch '^sit-pkg-[a-z][a-z0-9-]{1,20}$' -or $q -match '--') { throw "rights file role $($sr.role): queue '$q' is not sit-pkg-<profile>" }
    Put "$stId/queueServices/default/queues/$q" '2023-05-01' @{ properties = @{ metadata = @{ purpose = "shared runner caj-sit-pkg-$($sr.sharedRunner.profile)" } } } | Out-Null
}
# logs: keep 180 days, then delete (history in the 'runs' table is kept)
Put "$stId/managementPolicies/default" '2023-05-01' @{ properties = @{ policy = @{ rules = @(@{
    name = 'logs-retention'; enabled = $true; type = 'Lifecycle'
    definition = @{ filters = @{ blobTypes = @('appendBlob', 'blockBlob'); prefixMatch = @('logs/') }; actions = @{ baseBlob = @{ delete = @{ daysAfterModificationGreaterThan = 180 } } } }
}) } } } | Out-Null

# ---- registry, log analytics, container apps environment ----------------------------------------------------
$acrId = "$rgId/providers/Microsoft.ContainerRegistry/registries/$RegistryName"
Put-SitGlobal 'registry' $RegistryName $acrId '2023-07-01' @{ location = $Location; sku = @{ name = 'Basic' }; tags = $tags; properties = @{ adminUserEnabled = $false } } | Out-Null

$lawId = "$rgId/providers/Microsoft.OperationalInsights/workspaces/log-sit"
Put $lawId '2022-10-01' @{ location = $Location; tags = $tags; properties = @{ sku = @{ name = 'PerGB2018' }; retentionInDays = 30 } } | Out-Null
$law = Wait-Provisioned $lawId '2022-10-01'
$lawKey = (Invoke-SitRest -Method POST -Uri "$arm$lawId/sharedKeys?api-version=2020-08-01" -Auth $auth).primarySharedKey

$caeId = "$rgId/providers/Microsoft.App/managedEnvironments/cae-sit"
if (-not (Get-Arm $caeId '2024-03-01')) {
    Put $caeId '2024-03-01' @{ location = $Location; tags = $tags; properties = @{
        appLogsConfiguration = @{ destination = 'log-analytics'; logAnalyticsConfiguration = @{ customerId = $law.properties.customerId; sharedKey = $lawKey } }
        workloadProfiles = @(@{ name = 'Consumption'; workloadProfileType = 'Consumption' })
    } } | Out-Null
}
# Azure can take far longer than 15 min here (a customer install 2026-12-05: still "Waiting", nothing wrong): up to 45 min while it
# is Waiting / InProgress / ScheduledForCreate, said every few minutes; only Failed / Canceled stop at once, with Azure's error
Wait-SitContainerAppsEnvironment -Get { try { Get-Arm $caeId '2024-03-01' } catch { if ("$_" -match 'HTTP (429|5\d\d)') { $null } else { throw } } } | Out-Null

# ---- identities + RBAC --------------------------------------------------------------------------------------
$ids = @{}
foreach ($n in $CloudJobIdentities) {
    $idPath = "$rgId/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$n"
    $r = Put $idPath '2023-01-31' @{ location = $Location; tags = $tags }
    # an update PUT can answer without the principal id: read it back then
    for ($i = 0; $i -lt 6 -and -not $r.properties.principalId; $i++) { Start-Sleep 5; $r = Get-Arm $idPath '2023-01-31' }
    $ids[$n] = $r.properties
    # a federated credential (GitHub Actions OIDC, no secret): only the exact repo + branch the rights file names
    $fr = $rights.roles | Where-Object { $_.identity -eq $n -and $_.PSObject.Properties['federated'] } | Select-Object -First 1
    if ($fr) {
        $f = $fr.federated
        # one repo's protected environment (only main may deploy to it), never a branch-wide subject (review 2026-11-28).
        # GitHub's immutable form carries the owner's and the repo's numeric ids, so a renamed or re-created repo of the
        # same name never matches.
        if ($f.issuer -ne 'https://token.actions.githubusercontent.com' -or $f.subject -notmatch '^repo:[A-Za-z0-9-]+@\d+/[A-Za-z0-9._-]+@\d+:environment:[a-z0-9-]+$') { throw "$n`: federated credential must be GitHub Actions in one repo's protected environment, by GitHub's immutable ids" }
        Put "$idPath/federatedIdentityCredentials/github-main" '2023-01-31' @{ properties = @{ issuer = $f.issuer; subject = $f.subject; audiences = @('api://AzureADTokenExchange') } } | Out-Null
        $rb = Get-Arm "$idPath/federatedIdentityCredentials/github-main" '2023-01-31'
        if ($rb.properties.subject -cne $f.subject) { throw "$n`: the federated credential reads back as '$($rb.properties.subject)'" }
        Write-SitLog "$n`: federated credential for $($f.subject)" OK
    }
}
Start-Sleep 20   # new principals need a moment before RBAC accepts them

# ---- key vault: the install key Invardia issues (owner 2026-11-29 "i approve same setup as others and framework says";
#      framework 8.18 UPDATE-NOW + SIT-PRO-CHANNEL). It holds ONE secret; only the cloud updater reads it ---------------
$kvId = "$rgId/providers/Microsoft.KeyVault/vaults/$VaultName"
Put-SitGlobal 'Key Vault' $VaultName $kvId '2023-07-01' @{ location = $Location; tags = $tags; properties = @{
    tenantId = $TenantId; sku = @{ family = 'A'; name = 'standard' }
    enableRbacAuthorization = $true; enableSoftDelete = $true; softDeleteRetentionInDays = 90; enablePurgeProtection = $true
    enabledForDeployment = $false; enabledForTemplateDeployment = $false; enabledForDiskEncryption = $false
    publicNetworkAccess = 'Enabled'   # the consumption environment has no fixed outbound address; RBAC is the gate
} } | Out-Null
Wait-Provisioned $kvId '2023-07-01' | Out-Null
# a secret-scoped role needs the secret to exist: the deploy identity (its Secrets Officer right is in the rights file)
# creates a placeholder ONCE; Invardia's hand-over writes the real key as a new version, and this script never touches
# an existing secret
$deployRole = $rights.roles | Where-Object role -eq 'deploy'
Grant $kvId $deployRole.principalId 'Key Vault Secrets Officer'
# the install key and the signed licence (both issued by Invardia; the updater reads both on every pull), and the licence
# request's pull token (UPLINK, 1.2.18: its secret must exist for the updater's secret-scoped right)
foreach ($sec in @(@{ n = $InstallKeySecret; p = 'Invardia install key (X-Invardia-Install-Key)' }, @{ n = 'invardia-licence'; p = 'Invardia licence file (sitlicense), sent with every manifest pull' },
        $(if ($inst.Kind -ne 'internal') { @{ n = 'invardia-licence-pull-token'; p = 'the licence request pull token (UPLINK), written by the updater' } }))) {   # customer installs only (install review L2)
    if (-not $sec -or -not $sec.n) { continue }   # 1.2.37: at the internal install the third entry is $null - never a 'secrets/' call (the Support app's Key Vault path is strict)
    $secretUri = "https://$VaultName.vault.azure.net/secrets/$($sec.n)"
    $exists = $null
    for ($i = 0; $i -lt 12; $i++) {
        try { $null = Invoke-SitRest -Uri "$secretUri`?api-version=7.4" -Resource KeyVault -Auth $auth -MaxRetries 1; $exists = $true; break }
        catch { if ($_ -match 'HTTP 404') { $exists = $false; break } elseif ($_ -match 'HTTP 403') { Start-Sleep 15 } else { throw } }
    }
    if ($null -eq $exists) { throw "$VaultName`: no data access after 3 min (the Secrets Officer right has not reached the vault yet) - run again" }
    if (-not $exists) {
        $null = Invoke-SitRest -Method PUT -Uri "$secretUri`?api-version=7.4" -Resource KeyVault -Auth $auth -Body @{ value = 'not-issued'; contentType = 'text/plain'; tags = @{ purpose = $sec.p; state = 'placeholder' } }
        Write-SitLog "$VaultName`: $($sec.n) created as a placeholder ('not-issued') - Invardia writes it" OK
    } else { Write-SitLog "$VaultName`: $($sec.n) exists (left as it is)" OK }
}

# '<sql>' = the install's ONE Azure SQL server (1.2.22: the updater's custom role ScheduleIT SQL Audit Writer, audit settings only; owner
# 2026-12-05 "Approve (Recommended)"): the recorded server, else the one in the resource group (deploy\Get-SitSqlServerName.ps1,
# the same rule as Deploy-SitSql). No server yet (a first install: Deploy-SitSql creates it after this script and grants the
# same assignment right after it) = '' - the right is skipped and said, as for a container job that does not exist yet.
. (Join-Path $PSScriptRoot 'Get-SitSqlServerName.ps1')
$script:sqlScopeId = $null
function Resolve-SqlScope {
    if ($null -ne $script:sqlScopeId) { return $script:sqlScopeId }
    $rec = if (Test-Path -LiteralPath $inst.FactsPath) { "$((Get-Content -LiteralPath $inst.FactsPath -Raw | ConvertFrom-Json).PSObject.Properties['sqlServer'].Value)" } else { '' }
    $inRg = @((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.Sql/servers?api-version=2023-08-01-preview" -Auth $auth).value | ForEach-Object { "$($_.name)" } | Where-Object { $_ -match '^sql-sit' })
    $script:sqlScopeId = if ($rec -or $inRg.Count) { "$rgId/providers/Microsoft.Sql/servers/$(Get-SitSqlServerName -Suffix $StorageName.Substring(5) -Recorded $rec -Existing $inRg)" } else { '' }
    $script:sqlScopeId
}
# the updater's custom role on the SQL server (Invardia ruling 2026-12-05: ScheduleIT SQL Audit Writer replaces SQL Security
# Manager, which also holds firewallRules/* and azureADOnlyAuthentications/*): created or updated in THIS resource group
# under its fixed name and read back BEFORE any grant names it; Get-RoleDefId then resolves it from the cache (a custom role
# assignable only in the resource group is not listed at the subscription scope). The deploy identity creates it with its
# own Owner / User Access Administrator right (framework: the provisioning identity; the Support app's Setup level). Its
# name carries the install's global token (unique per tenant): the rights row's '(<t>)' is this install's <t>.
if (@($rights.roles | ForEach-Object { @($_.rights.azure) } | Where-Object { "$_" -like "$($script:SitSqlAuditWriterRowName)@*" }).Count) {
    $sqlWriterToken = $StorageName.Substring(5)
    $sqlWriterId = Set-SitSqlAuditWriterRole -ResourceGroupId $rgId -Token $sqlWriterToken -Auth $auth
    $roleDef[$script:SitSqlAuditWriterRowName] = ($sqlWriterId -split '/')[-1]
    Write-SitLog "custom role '$(Get-SitSqlAuditWriterRoleName -Token $sqlWriterToken)' in $ResourceGroup read back ($($script:SitSqlAuditWriterActions.Count) actions)" OK
}
# every Azure right of every role, from sit-identity-rights.json: "<role name>@<scope>"
function Resolve-Scope([string]$s) {
    if ($s -eq '<acr>') { return $acrId }
    if ($s -eq '<sql>') { return (Resolve-SqlScope) }
    # rights profile azure-reader: Reader on the NAMED resource groups only (review 1.2.16 M2) - never the subscription
    if ($s -eq '<pkg-reader-rgs>') { return $readerScopes }
    if ($s -eq '<sub>') { throw 'a subscription-wide right is refused (review 1.2.16 M2): name resource groups (<pkg-reader-rgs>)' }
    # the install's OWN resource group (1.2.33, owner decision ebf4ff4a: the updater's Reader for the daily rights check)
    if ($s -eq '<rg>') { return $rgId }
    if ($s -eq '<st>') { return $stId }
    if ($s -eq '<kv>') { return $kvId }
    if ($s -match '^(<kv>|kv-sit-<t>)/secrets/([a-z0-9-]+)$') { return "$kvId/secrets/$($Matches[2])" }   # the framework writes <kv> as kv-sit-<t>
    if ($s -match '^<st>/tables/([a-z0-9]+)$') { return "$stId/tableServices/default/tables/$($Matches[1])" }
    if ($s -match '^<st>/containers/([a-z0-9-]+)$') { return "$stId/blobServices/default/containers/$($Matches[1])" }
    if ($s -match '^<st>/queues/([a-z0-9-]+)$') { return "$stId/queueServices/default/queues/$($Matches[1])" }
    if ($s -match '^<caj>/(caj-sit-[a-z0-9-]+)$') { return "$rgId/providers/Microsoft.App/jobs/$($Matches[1])" }
    if ($s -match '^<ca>/(ca-sit-[a-z0-9-]+)$') { return "$rgId/providers/Microsoft.App/containerApps/$($Matches[1])" }
    throw "unknown scope '$s' in sit-identity-rights.json"
}
foreach ($role in $rights.roles) {
    # the Invardia Support app's own standing rights (SUPPORT-ACCESS-1 point 4): only when the install is made through the
    # app (it then starts at troubleshoot); a browser install starts at none and gets none of them
    if ($role.role -eq 'support-app') {
        if ($ia.Kind -ne 'support') { Write-SitLog 'support-app: the install is not made through the Invardia Support app - support access starts at none, no right for it' INFO; continue }
        # the customer's level is none (kept by deploy\Deploy-SitSql.ps1, which also removes the right): never granted again
        $lvlNow = if (Test-Path -LiteralPath $inst.FactsPath) { "$((Get-Content -LiteralPath $inst.FactsPath -Raw | ConvertFrom-Json).PSObject.Properties['supportLevel'].Value)" } else { '' }
        if ($lvlNow -eq 'none') { Write-SitLog 'support-app: the customer''s support level is none - no sender right on sit-support' INFO; continue }
        # every [note] off (lane l45a: the support-query row carries two - [when: support-query] [approvalDecision: ...])
        foreach ($r in @($role.rights.azure)) { $name, $scope = ($r -replace '\s*\[[^\]]*\]', '') -split '@', 2; Grant (Resolve-Scope $scope.Trim()) $ia.ObjectId $name.Trim() -Standing }
        continue
    }
    $p = if ($role.PSObject.Properties['principalId'] -and $role.principalId) { $role.principalId } else { $ids[$role.identity].principalId }
    # a customer install has no fixed server: each server gets the host rights at enrollment (caj-sit-updater)
    if (-not $p -and $role.role -eq 'host' -and $inst.Kind -ne 'internal') { Write-SitLog 'host: no fixed server in a customer install - each server is granted at enrollment' INFO; continue }
    if (-not $p) { throw "role $($role.role): no principal id" }
    foreach ($r in @($role.rights.azure)) {
        if ($r -match '\[when:') { Write-SitLog "$($role.role): conditional right '$r' skipped" INFO; continue }
        # a trailing [note] that is not a condition is the right's reason, as the framework's rights list writes it
        $r = $r -replace '\s*\[(?!condition:)[^\]]*\]\s*$', ''
        $cond = $null
        if ($r -match '\s*\[condition: write-only\]') {
            # write-only on a blob container (the GitHub inbox): the role's read and delete data actions are refused
            $r = $r -replace '\s*\[condition: write-only\]', ''
            $cond = "((!(ActionMatches{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read'})) AND (!(ActionMatches{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete'})))"
        }
        elseif ($r -match '\s*\[condition: pro-channel\]') {
            # the updater on 'releases' (SIT-PRO-CHANNEL, review 2026-11-29): no delete, no move, and no write to
            # latest.json - the pointer every server installs from stays with the deploy identity (after the canary)
            $r = $r -replace '\s*\[condition: pro-channel\]', ''
            $b = 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs'
            $cond = "((!(ActionMatches{'$b/delete'})) AND (!(ActionMatches{'$b/move/action'}))) AND ((!(ActionMatches{'$b/write'}) AND !(ActionMatches{'$b/add/action'})) OR (@Resource[$b`:path] StringNotEquals 'latest.json'))"
        }
        elseif ($r -match '\s*\[condition:[^\]]*\]') {
            # the updater's role-assignment right: it may only add/remove the HOST role's data roles, for service
            # principals (= managed identities), on this storage account (Azure ABAC, conditionVersion 2.0)
            $r = $r -replace '\s*\[condition:[^\]]*\]', ''
            $hostRole = $rights.roles | Where-Object role -eq 'host'
            $condRoleIds = @($hostRole.rights.azure | ForEach-Object { Get-RoleDefId (($_ -split '@', 2)[0].Trim()) }) -join ', '
            # ... and NEVER to itself (review 2026-11-29): it cannot give its own identity a right without the releases condition
            $cond = "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$condRoleIds} AND @Request[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'} AND @Request[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidNotEquals {$p})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$condRoleIds} AND @Resource[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}))"
        }
        $name, $scope = $r -split '@', 2
        $sc = Resolve-Scope $scope.Trim()
        # a right on a container job / app that does not exist YET (a new package job: its identity is made here first, its
        # container job by Deploy-SitCloudJobs after) is skipped and said; the next run of this script grants it
        if ($scope.Trim() -match '^<(caj|ca)>/' -and -not (Get-Arm $sc '2025-01-01')) { Write-SitLog "$($role.role): $($name.Trim()) on $($scope.Trim()) skipped - it does not exist yet (re-run after Deploy-SitCloudJobs)" WARN; continue }
        if ($scope.Trim() -eq '<sql>' -and (-not $sc -or -not (Get-Arm $sc '2023-08-01-preview'))) { Write-SitLog "$($role.role): $($name.Trim()) on the SQL server skipped - it does not exist yet (deploy\Deploy-SitSql.ps1 creates it and grants this right)" WARN; continue }
        # <pkg-reader-rgs> is one scope per named group; a right on ONE container app (the updater on ca-sit-web,
        # WEBAPP-ALWAYSON-APPLY-1; the image patch) is read back, and so is a right on the install's resource group (the
        # updater's Reader for the daily rights check, 1.2.33)
        foreach ($one in @($sc)) { Grant $one $p $name.Trim() $cond
            if (($scope.Trim() -match '^<ca>/' -or $scope.Trim() -in '<sql>', '<rg>') -and -not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $one -PrincipalId $p -RoleDefinitionId (Get-RoleDefId $name.Trim()) -RoleName $name.Trim() -Auth $auth | Out-Null; Write-SitLog "$($role.role): $($name.Trim()) on $($scope.Trim()) read back" OK }
        }
        # the image patch's wake queue (Invardia ruling 2026-12-05): its three rights are read back too
        if ($scope.Trim() -eq '<st>/queues/sit-imagepatch' -and -not (Test-SitDryRun)) { Confirm-SitRoleAssignment -Scope $sc -PrincipalId $p -RoleDefinitionId (Get-RoleDefId $name.Trim()) -RoleName $name.Trim() -Auth $auth | Out-Null; Write-SitLog "$($role.role): $($name.Trim()) on the queue sit-imagepatch read back" OK }
        # ... and the start queues (QUEUE-START-1, 1.2.48): the new rights read back BEFORE any old job right can go
        if ($scope.Trim() -match '^<st>/queues/(.+)$' -and $Matches[1] -in @(Get-SitQueueStartJobs | ForEach-Object { Get-SitQueueStartQueue $_ }) -and -not (Test-SitDryRun)) { $qn = $Matches[1]; Confirm-SitRoleAssignment -Scope $sc -PrincipalId $p -RoleDefinitionId (Get-RoleDefId $name.Trim()) -RoleName $name.Trim() -Auth $auth | Out-Null; Write-SitLog "$($role.role): $($name.Trim()) on the start queue $qn read back" OK }
    }
}

# ---- SUPPORT-CHANGE-SIGNED-1 point 4 (1.2.48): on the queue path the caller allow-list is RBAC - ONLY the registered Invardia
# Support app may send to sit-support. Read back on every run of this deploy (setup and every re-run): any other principal whose
# role, at or above the queue, can add a message is named (ERROR; nothing is removed - a customer's own assignment is theirs).
# A signed open still needs Invardia's signature in the job, so a foreign sender cannot open anything; the line says who to remove.
if ($inst.Kind -ne 'internal' -and -not (Test-SitDryRun)) {
    try {
        # the Support app (this run's own identity when the install is made through it; at level none deploy\Deploy-SitSql.ps1
        # takes its sender away right after, read back there)
        $okSender = @(if ($ia.Kind -eq 'support' -and "$($ia.ObjectId)") { "$($ia.ObjectId)" })
        $sv = Test-SitSupportQueueSenders -Auth $auth -QueueId "$stId/queueServices/default/queues/sit-support" -Allowed $okSender
        foreach ($f in @($sv.Foreign)) { Write-SitLog "sit-support: principal $($f.PrincipalId) can send support requests ($($f.Why), role $($f.RoleDefinitionId) at $($f.Scope)) - only the Invardia Support app may (SUPPORT-CHANGE-SIGNED-1); remove that role assignment" ERROR }
        if (-not @($sv.Foreign).Count) { Write-SitLog "sit-support: only the Invardia Support app can send support requests$(if (-not $okSender.Count) { ' (here: no principal at all)' }) - read back" OK }
    } catch { Write-SitLog "sit-support: who can send support requests was not read ($(("$_" -split "`n")[0])) - the next deploy reads again" WARN }
}

# ---- the read-back the other way (1.2.37, RIGHTS-HANDOVER-CONVERTER (e)): every Azure role assignment an id-sit-* identity
# holds at, above or below the install's resource group that the list does NOT name is REPORTED (WARN) - never removed (the
# deploy only grants). The updater's leftover Jobs Operator assignments of 2026-11-19 went unnoticed for 3 weeks. GET only.
$rgJobWrite = @()
if (-not (Test-SitDryRun)) {
    try {
        $sitPrincipals = @{}
        foreach ($i in @(Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.ManagedIdentity/userAssignedIdentities?api-version=2023-01-31" -Auth $auth -All)) { if ("$($i.name)" -like 'id-sit-*' -and $i.properties.principalId) { $sitPrincipals["$($i.properties.principalId)"] = "$($i.name)" } }
        $listed = [System.Collections.Generic.List[object]]::new()
        # 1.2.41 review A-L1 (lane l42c): the [when: customer-trust] rows count as listed only while the install setting is set
        # (ARM read of the secret's metadata, no value) - so a Key Vault Secrets User left over after a failed -Remove of the
        # setup script is REPORTED. A setting that cannot be read counts as set (no WARN guessed).
        $ctSetting = Get-SitTrustSetting -ResourceGroupId $rgId -VaultName $VaultName -Auth $auth
        $ctListed = (-not $ctSetting.Known) -or [bool]$ctSetting.Set
        if (-not $ctSetting.Known) { Write-SitLog "rights read-back: $($ctSetting.ReadError) - the customer trust rows count as listed" INFO }
        foreach ($row in @(Get-SitListedAzureRows -Rights $rights -CustomerTrustSet $ctListed)) {
            $p = $ids[$row.Identity].principalId; if (-not $p) { continue }
            try { $rd = Get-RoleDefId $row.Role; foreach ($one in @(Resolve-Scope $row.Scope)) { if ($one) { $listed.Add([pscustomobject]@{ Scope = $one; PrincipalId = $p; RoleDefinitionId = $rd }) } } }
            catch { Write-SitLog "rights read-back: the listed row $($row.Identity) $($row.Role)@$($row.Scope) not resolved ($(("$_" -split "`n")[0])) - an assignment of it would show below" INFO }
        }
        $liveRa = @(Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01" -Auth $auth -All)
        $unlisted = @(Find-SitUnlistedRoleAssignments -Expected @($listed) -Live $liveRa -Principals $sitPrincipals)
        $rdName = @{}; foreach ($k in @($roleDef.Keys)) { $rdName["$($roleDef[$k])".ToLowerInvariant()] = "$k" }
        foreach ($u in $unlisted) {
            $rn = $rdName[$u.RoleDefinitionId]
            if (-not $rn) { try { $rn = "$((Invoke-SitRest -Uri "$arm$subId/providers/Microsoft.Authorization/roleDefinitions/$($u.RoleDefinitionId)?api-version=2022-04-01" -Auth $auth -MaxRetries 1).properties.roleName)"; $rdName[$u.RoleDefinitionId] = $rn } catch { $rn = '' } }
            Write-SitLog (Get-SitUnlistedRightLine -Unlisted $u -RoleName $rn) WARN
        }
        if (-not $unlisted.Count) { Write-SitLog "rights read-back: every Azure role assignment of the $($sitPrincipals.Count) id-sit-* identities is in the list" OK }
        # ENGINE-JOB-RIGHT-NARROW (1.2.48, owner decision 3ef43d9b; RIGHTS-1 v2 point 7b): a job WRITE right of a ScheduleIT
        # identity at the resource group or wider is REFUSED (below, outside this read's own error handling), never only reported
        # the role NAME of every assignment of ours at the resource group or wider (the Container Apps roles are judged by name)
        foreach ($x in @($liveRa | Where-Object { $_ -and $sitPrincipals.ContainsKey("$($_.properties.principalId)") -and (Test-SitRgWideScope -Scope "$($_.properties.scope)" -RgId $rgId) })) {
            $g = ("$($x.properties.roleDefinitionId)" -split '/')[-1].ToLowerInvariant()
            if (-not $rdName.ContainsKey($g)) { try { $rdName[$g] = "$((Invoke-SitRest -Uri "$arm$subId/providers/Microsoft.Authorization/roleDefinitions/$g`?api-version=2022-04-01" -Auth $auth -MaxRetries 1).properties.roleName)" } catch { $rdName[$g] = '' } }
        }
        $rgJobWrite = @(Find-SitRgJobWriteAssignments -Live $liveRa -Principals $sitPrincipals -ResourceGroupId $rgId -RoleNames $rdName)
    } catch { Write-SitLog "rights read-back: not done ($(("$_" -split "`n")[0])) - nothing was changed; the next deploy reads again" WARN }
}
if ($rgJobWrite.Count) {
    $fix = @(Format-SitRoleAssignmentRemoval -Assignments @($rgJobWrite | ForEach-Object Item) -RoleNames $rdName)
    foreach ($w in $rgJobWrite) { Write-SitLog "rights read-back: REFUSED - $($w.Identity) holds '$(if ($w.RoleName) { $w.RoleName } else { $w.RoleDefinitionId })' on $($w.Scope): a job write right is per job only, never on the resource group or wider (RIGHTS-1 7b, owner decision 3ef43d9b)" ERROR }
    throw "REFUSED: $($rgJobWrite.Count) job write right(s) of a ScheduleIT identity at the resource group or wider (RIGHTS-1 7b) - the install stops here; remove them, then run it again: $($fix -join ' | ')"
}

# ---- PRIVATE-SUPPORT-READ-1 point 13 (v3; PSR-2, lane l48k): SETUP registers id-sit-support-read's object id with Invardia
# (PUT /api/support/sit/query-identity, the install key + install id - Register-SitSupportQueryIdentity), right after
# the identity exists and is READ BACK here. Only while supportQuery is on. The install key is read from the install's own
# vault with the Secrets Officer right this deploy already holds there; a placeholder key (a new install: Invardia issues it
# later) = nothing sent, the updater registers once the key is there. Any failure = one line, never a failed deploy: the
# updater registers on its next run (and again whenever the identity is re-made, IDENTITY-MOVE-1).
if ($supportQueryNow -eq 'on' -and -not (Test-SitDryRun)) {
    try {
        . (Join-Path $PSScriptRoot 'SitSupportQuery.ps1')   # Get-SitSupportQueryInstallId (pure)
        $sqId = Get-Arm "$rgId/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-sit-support-read" '2023-01-31'
        $sqOid = "$($sqId.properties.principalId)"
        if ($sqOid -notmatch '^[0-9a-fA-F-]{36}$' -or ($ids['id-sit-support-read'] -and "$($ids['id-sit-support-read'].principalId)" -ne $sqOid)) { throw 'id-sit-support-read does not read back with the object id this run made' }
        $sqKey = "$((Invoke-SitRest -Uri "https://$VaultName.vault.azure.net/secrets/$InstallKeySecret`?api-version=7.4" -Resource KeyVault -Auth $auth -MaxRetries 1).value)".Trim()
        if (-not $sqKey -or $sqKey -eq 'not-issued') { Write-SitLog "support-query identity: not registered yet - no install key in $VaultName (Invardia issues it); caj-sit-updater registers object id $sqOid once it is there" INFO }
        else {
            Reset-SitInvardiaRetry -BudgetSec 120
            $sqReg = Register-SitSupportQueryIdentity -Key $sqKey -InstallId (Get-SitSupportQueryInstallId -InstallId $InstallId) -ObjectId $sqOid
            if ($sqReg.Ok) { Write-SitLog "support-query identity: id-sit-support-read (object id $sqOid) $($sqReg.Why) with Invardia" OK }
            else { Write-SitLog "support-query identity: not registered ($($sqReg.Why)) - caj-sit-updater registers it on its next run" WARN }
        }
    } catch { Write-SitLog "support-query identity: not registered ($(Hide-SitInstallKey ("$_" -split "`n")[0])) - caj-sit-updater registers it on its next run" WARN }
    finally { $sqKey = $null }
}

$out = [ordered]@{
    installId = $InstallId; tenantId = $TenantId
    subscriptionId = $SubscriptionId; resourceGroup = $ResourceGroup; location = $Location
    pkgReaderResourceGroups = @($PkgReaderResourceGroups | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)   # azure-reader's groups (M2)
    storageAccount = $StorageName; registry = "$RegistryName.azurecr.io"; environmentId = $caeId
    keyVault = $VaultName; installKeySecret = $InstallKeySecret
    ring = $(if ("$($tags.ring)" -match '^r([0-3])$') { [int]$Matches[1] } else { throw "the resource-group tag ring '$($tags.ring)' is not r0-r3" })   # the install's OWN ring: the updater's fallback only (framework RING-AUTHORITY-1: Invardia's record decides); never a silent ring 0
    edition = "$($tags.edition)"   # 'internal' = the vendor's own install: the only one that runs the product's backend jobs
    identities = @{}
}
foreach ($n in $CloudJobIdentities) { $out.identities[$n] = @{ clientId = $ids[$n].clientId; principalId = $ids[$n].principalId; id = "$rgId/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$n" } }
# a customer install's facts name it (the guard: one install's facts are never written over another's)
if ($inst.Kind -ne 'internal') { $out.install = $inst.Name; $out.supportHandle = $inst.SupportHandle; $out.nameToken = $t; $out.sqlLocation = $inst.SqlLocation }
# the grants this run opened for the deploy identity (every install, the internal one too): in the grant record, written as
# they were made
$rec = Read-SitOpenGrants $inst; Save-SitOpenGrants -Profile $inst -Open $rec.open -Closed $rec.closed   # an older facts file's openGrants move to the record
$openNow = @($rec.open)
if ($openNow.Count) { Write-SitLog "$($openNow.Count) grant(s) open for the identity that runs this install - closed by deploy\Close-SitInstallGrants.ps1 -Install $($inst.Name) at the end of the run" WARN }
$outFile = $inst.FactsPath
# facts other deploys add (Deploy-SitSql: sqlServer / sqlDatabase; Switch-SitStore: store) are kept, never dropped
if (Test-Path $outFile) { $prev = Get-Content $outFile -Raw | ConvertFrom-Json; foreach ($k in 'sqlServer', 'sqlDatabase', 'store', 'pkgProfilesDeployed', 'costRate', 'pkgMailbox', 'sqlAdminGroupId', 'closedGrants', 'supportLevel', 'sqlLoginWaitSeconds', 'alertFrom', 'alertTo', 'sqlAuditCustomerTarget') { if ($prev.PSObject.Properties[$k]) { $out[$k] = $prev.$k } } }
$out['supportQuery'] = $supportQueryNow   # PRIVATE-SUPPORT-READ-1 (lane l44a): kept for the SQL and the cloud jobs deploys (Test-SitSupportQueryOn)
Save-SitInstallFacts -Profile $inst -Facts $out -Depth 5
Write-SitLog "ScheduleIT base converged; facts written to $($inst.FactsLabel)" OK
