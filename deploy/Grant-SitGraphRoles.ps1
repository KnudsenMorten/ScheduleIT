#Requires -Version 7.2
<#
  Grant-SitGraphRoles.ps1 -- grants each ScheduleIT cloud-job identity EXACTLY the Microsoft Graph app roles its job
  needs (least privilege), and nothing else. Idempotent; reads every grant back. -Revoke removes roles NOT in the list
  (drift cleanup).

  Granted by the existing MFN management SPN (certificate; holds AppRoleAssignment.ReadWrite.All) - owner 2026-11-19:
  "Use existing identity". -Install <name> (deploy\SitInstall.ps1): a customer install, granted by the Invardia Support
  app of its tenant, without the vendor-only identities.
#>
[CmdletBinding(SupportsShouldProcess)]
param([switch]$Revoke, [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal', [string]$Reason = 'ScheduleIT install: grant the Graph roles')
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
$base = Read-SitInstallFacts $inst

# the Graph rights per identity come ONLY from sit-identity-rights.json (framework RIGHTS-1), as this install uses it
$rights = Get-SitInstallRights -Profile $inst -Rights (Get-Content (Join-Path $PSScriptRoot 'sit-identity-rights.json') -Raw | ConvertFrom-Json)
$want = [ordered]@{}
foreach ($r in @($rights.roles | Where-Object { $_.identity -like 'id-sit-*' })) {
    # a row may carry a note in [...] after the role name (the decision behind it); the role is the name before it
    $want[$r.identity] = @($r.rights.graph | Where-Object { $_ -and $_ -notmatch '\[when:' } | ForEach-Object { ($_ -replace '\s*\[.*$', '').Trim() })
    # the shared runner's rights profiles (ADMIN-UX-1 phase 3; RIGHTS-PROFILES-1, owner 2026-12-01: READ-ONLY to start): only
    # .Read.All roles, and never a Graph Mail.* role - mail-send is ONE mailbox through Exchange RBAC for Applications
    if ($r.PSObject.Properties['sharedRunner'] -and $r.sharedRunner) {
        foreach ($g in $want[$r.identity]) {
            if ($g -like 'Mail*') { throw "$($r.role): Graph $g would reach every mailbox - a profile sends from one mailbox through Exchange RBAC for Applications only" }
            if ($g -notmatch '\.Read\.All$') { throw "$($r.role): Graph $g is not read-only - the starting profiles are read-only (write profiles are approved script by script)" }
            # group memberships only (review 1.2.16 M4): Group.Read.All also reads every group's content (files,
            # conversations, calendars); a profile that needs groups gets GroupMember.Read.All
            if ($g -eq 'Group.Read.All') { throw "$($r.role): Graph Group.Read.All reads group content too - a profile gets GroupMember.Read.All" }
        }
    }
}

$auth = (Get-SitInstallAuth -Profile $inst -Reason $Reason).Auth

$graph = @((Invoke-SitGraph -Path "servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id,appRoles" -Auth $auth).value)[0]
$roleId = @{}; foreach ($r in $graph.appRoles) { $roleId[$r.value] = $r.id }

foreach ($name in $want.Keys) {
    $pid_ = $base.identities.$name.principalId
    if (-not $pid_) { throw "identity $name not in $($inst.FactsLabel) - run Deploy-ScheduleITBase.ps1 first" }
    # an identity the base deploy made minutes ago (Entra replication): Invoke-SitGraphNewObjectCall, read and write
    $have = @((Invoke-SitGraphNewObjectCall -What "$name's Graph roles" -Call { Invoke-SitGraph -Path "servicePrincipals/$pid_/appRoleAssignments" -Auth $auth }).value | Where-Object resourceId -eq $graph.id)
    foreach ($role in $want[$name]) {
        if (-not $roleId[$role]) { throw "unknown Graph app role $role" }
        if ($have | Where-Object appRoleId -eq $roleId[$role]) { Write-SitLog "$name has $role" OK; continue }
        if ($PSCmdlet.ShouldProcess($name, "grant Graph $role")) {
            $null = Invoke-SitGraphNewObjectCall -What "$name's Graph role $role" -Call { Invoke-SitGraph -Path "servicePrincipals/$pid_/appRoleAssignments" -Method POST -Auth $auth -Body @{ principalId = $pid_; resourceId = $graph.id; appRoleId = $roleId[$role] } }
            Write-SitLog "$name granted $role" OK
        }
    }
    foreach ($h in $have) {
        $rv = ($graph.appRoles | Where-Object id -eq $h.appRoleId).value
        if ($rv -in $want[$name]) { continue }
        if ($Revoke -and $PSCmdlet.ShouldProcess($name, "revoke Graph $rv")) { Invoke-SitGraph -Path "servicePrincipals/$pid_/appRoleAssignments/$($h.id)" -Method DELETE -Auth $auth | Out-Null; Write-SitLog "$name revoked $rv (not in the list)" WARN }
        else { Write-SitLog "$name holds $rv which is NOT in the list (run with -Revoke)" WARN }
    }
    $after = @((Invoke-SitGraph -Path "servicePrincipals/$pid_/appRoleAssignments" -Auth $auth).value | Where-Object resourceId -eq $graph.id | ForEach-Object { $a = $_; ($graph.appRoles | Where-Object id -eq $a.appRoleId).value })
    Write-SitLog "$name Graph roles now: $(if ($after) { $after -join ', ' } else { '(none)' })"
}
