#Requires -Version 7.2
<#
  Grant-SitTrigger.ps1 -- THE REMOTE TRIGGER IS OFF at every install since 1.2.23 (owner 2026-12-05, SEC-DEVIATION-1 b):
  /api/trigger answers "not found" before any token is read, so a role this script assigns starts nothing. Use it only to
  REMOVE an old assignment (-Revoke). What it does: assigns / removes the 'ScheduleIT.Trigger' app role of ONE application
  identity on the ScheduleIT app registration; the job allow-lists (job > Rules > Remote trigger) are read-only and off.
  An Entra change, so it runs here as the deploy identity (MFN management SPN, certificate) - never from the portal.
  -Install <name> (deploy\SitInstall.ps1): a customer install's portal, through the Invardia Support app of its tenant.

  .EXAMPLE  .\Grant-SitTrigger.ps1 -PrincipalId <object id of the managed identity / enterprise app>
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$PrincipalId, [switch]$Revoke,
      [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal', [string]$Reason = 'ScheduleIT: remote trigger right')
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
$web = Get-Content $inst.WebFile -Raw | ConvertFrom-Json
$auth = (Get-SitInstallAuth -Profile $inst -Reason $Reason).Auth
$roleId = 'b8d1c0a4-5f3e-4c2a-9d7b-1e6f0a2c3b4d'   # ScheduleIT.Trigger (fixed, Deploy-SitWeb.ps1)
$sp = Invoke-SitGraph -Path "servicePrincipals/$PrincipalId`?`$select=id,displayName,servicePrincipalType" -Auth $auth
$have = @((Invoke-SitGraph -Path "servicePrincipals/$PrincipalId/appRoleAssignments" -Auth $auth).value | Where-Object { $_.resourceId -eq $web.servicePrincipalId -and $_.appRoleId -eq $roleId })
if ($Revoke) {
    foreach ($a in $have) { Invoke-SitGraph -Method DELETE -Path "servicePrincipals/$PrincipalId/appRoleAssignments/$($a.id)" -Auth $auth | Out-Null }
    Write-SitLog "$($sp.displayName) ($PrincipalId): ScheduleIT.Trigger removed" OK; return
}
if ($have) { Write-SitLog "$($sp.displayName) ($PrincipalId) already holds ScheduleIT.Trigger" OK }
else {
    Invoke-SitGraph -Method POST -Path "servicePrincipals/$PrincipalId/appRoleAssignments" -Auth $auth -Body @{ principalId = $PrincipalId; resourceId = $web.servicePrincipalId; appRoleId = $roleId } | Out-Null
    Write-SitLog "$($sp.displayName) ($PrincipalId, $($sp.servicePrincipalType)) granted ScheduleIT.Trigger" OK
}
Write-SitLog "Note: the remote trigger is OFF at every installation since 1.2.23 (owner 2026-12-05) - the job allow-list is read-only and this right has no effect until the queue-based replacement is approved." WARN
