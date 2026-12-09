#Requires -Version 7.2
<#
  Close-SitInstallGrants.ps1 -- closes what a customer install run OPENED for the identity that ran it (SECAUDIT-1a: the
  Support app's install-time access is temporary; "close removes exactly what the open added", read back).

  The install's grant record (<installs folder>\<name>.open-grants.json, deploy\SitInstall.ps1) lists every grant the run
  made, written BEFORE each one is made (install review HIGH, 2026-12-04): the role assignments the base deploy gives the
  identity that runs the install (the deploy role: Key Vault Secrets Officer, Blob Data Contributor on releases), and the
  Support app's temporary membership of the SQL admin group (deploy\Deploy-SitSql.ps1). This removes exactly those -
  never the customer's SQL admin group or its other members - reads each back, and records what it closed for the report.
  A grant that does not read back as gone stays recorded and the run fails in plain words; running it again finishes it.

  The fallback, for an install made through the Support app: after the record, every role assignment of the Support app
  that holds one of the deploy role's roles on THIS install's resource group itself, its storage account or its vault is
  removed and read back too (never another resource in a shared resource group) - so a
  run that stopped in a way the record did not see still leaves nothing standing. At a customer the Support app never holds
  such a grant standing; its one standing right (the sender on sit-support) is another role and is never touched.

  Works without the install's facts (a base deploy that stopped before writing them). The internal install too
  (INTERNAL-VIA-SUPPORT, Invardia ruling 2026-12-08: the Support app holds at internal exactly what it holds at a customer -
  its install-time grants are closed at the end of the run, never standing): its record is internal\internal.open-grants.json.
  Run at the end of every install run; at a customer the installer does it, also when a step stopped; at the internal
  install the person who ran the deploys runs it (-Install internal), also when a step stopped.
  pwsh -File deploy\Close-SitInstallGrants.ps1 -Install <name> [-Reason <why>]
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install,
    [string]$Reason = 'ScheduleIT install: close the install-time grants'
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install   # internal and customer alike: one path (no internal early return)
$rec = Read-SitOpenGrants $inst
$ia = Get-SitInstallAuth -Profile $inst -Reason $Reason -ResolveObjectId
$auth = $ia.Auth
$r = Close-SitOpenGrants -Auth $auth -Entries @($rec.open)
$closed = [System.Collections.Generic.List[object]]::new(); foreach ($c in @($r.Closed)) { $closed.Add($c) }
$left = [System.Collections.Generic.List[string]]::new(); foreach ($l in @($r.Left)) { $left.Add($l) }

# the fallback: the Support app's deploy-role assignments on this install's resource group, whatever the record says
if ($ia.Kind -eq 'support' -and "$($ia.ObjectId)" -match '^[0-9a-fA-F-]{36}$') {
    $arm = 'https://management.azure.com'
    $rgId = "/subscriptions/$($inst.SubscriptionId)/resourceGroups/$($inst.ResourceGroup)"
    $deployRoles = @((Get-Content (Join-Path $PSScriptRoot 'sit-identity-rights.json') -Raw | ConvertFrom-Json).roles | Where-Object role -eq 'deploy' |
        ForEach-Object { @($_.rights.azure) } | ForEach-Object { ($_ -split '@', 2)[0].Trim() } | Select-Object -Unique)
    $roleIds = @(foreach ($n in $deployRoles) {
        $f = [uri]::EscapeDataString("roleName eq '$n'")
        @((Invoke-SitRest -Uri "$arm/subscriptions/$($inst.SubscriptionId)/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01&`$filter=$f" -Auth $auth).value)[0].name
    })
    $f = [uri]::EscapeDataString("principalId eq '$($ia.ObjectId)'")
    $all = try { @((Invoke-SitRest -Uri "$arm$rgId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$f" -Auth $auth).value) } catch { if ("$_" -match 'HTTP 404|ResourceGroupNotFound') { @() } else { throw } }
    # this install's name token: the facts', else the profile's, else the one a new install gets (GLOBAL-NAME-TOKEN-1)
    $tok = if ((Test-Path -LiteralPath $inst.FactsPath) -and "$((Read-SitInstallFacts $inst).PSObject.Properties['nameToken'].Value)") { "$((Read-SitInstallFacts $inst).nameToken)" }
        elseif ($inst.NameToken) { "$($inst.NameToken)" } else { Get-SitNameToken -TenantId $inst.TenantId -SubscriptionId $inst.SubscriptionId -ResourceGroup $inst.ResourceGroup }
    # only the resource group itself and THIS install's storage account and vault (re-check LOW 2)
    $sweep = @(Select-SitDeployRoleSweep -Assignments $all -ResourceGroupId $rgId -PrincipalId "$($ia.ObjectId)" -RoleDefinitionIds $roleIds -Token $tok)
    if ($sweep.Count) {
        $s = Close-SitOpenGrants -Auth $auth -Entries @($sweep | ForEach-Object { "$_|a deploy role of the Invardia Support app (found by the close's own check)" })
        foreach ($c in @($s.Closed)) { $closed.Add($c) }; foreach ($l in @($s.Left)) { $left.Add($l) }
    }
}
Save-SitOpenGrants -Profile $inst -Open @($left) -Closed (@($rec.closed) + @($closed))
if ($left.Count) { throw "install '$($inst.Name)': $($left.Count) install-time grant(s) could not be closed - run deploy\Close-SitInstallGrants.ps1 -Install $($inst.Name) again: $(($left | ForEach-Object { (ConvertFrom-SitOpenGrant $_).What }) -join '; ')" }
Write-SitLog "install '$($inst.Name)': $($closed.Count) install-time grant(s) closed and read back" OK
