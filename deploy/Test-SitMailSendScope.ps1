#Requires -Version 7.2
<#
  Test-SitMailSendScope.ps1 -- REPORTS what Exchange Online says about rights profile mail-send's scope (review 1.2.16,
  Invardia: "check the mail-send mailbox scope at deploy and report the result, never assume it").

  It asks Exchange Online's admin REST endpoint to run Test-ServicePrincipalAuthorization for the mail-send identity
  (id-sit-pkg-mail-send) against the install's ONE mailbox (pkgMailbox in the install's facts; -Install, default internal) and reads the answer
  with Get-SitMailScopeVerdict: OK only when 'Application Mail.Send' is granted through a custom resource scope that
  holds that mailbox - never organisation-wide. It changes nothing. A call that fails (the deploy identity has no
  Exchange admin right, no mailbox is named, Exchange does not answer) is REPORTED as "could not check" with the reason;
  it never counts as OK. Deploy-SitCloudJobs.ps1 runs it when it deploys the mail-send runner.

  REST only (no ExchangeOnlineManagement module): POST https://outlook.office365.com/adminapi/beta/<tenant>/InvokeCommand.
  Exit code: 0 = in scope, 1 = not in scope or not checked (the text says which).
#>
[CmdletBinding()]
param([hashtable]$Auth, [string]$Mailbox, [ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install = 'internal', [string]$Reason = 'ScheduleIT: mail-send scope check (read only)')
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\ScheduleIT\ScheduleIT.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')   # which install (-Install; default internal)
$inst = Get-SitInstallProfile -Install $Install
$base = Read-SitInstallFacts $inst
if (-not $Mailbox) { $Mailbox = "$($base.PSObject.Properties['pkgMailbox'].Value)" }
if (-not $Auth) { $Auth = (Get-SitInstallAuth -Profile $inst -Reason $Reason).Auth }
$appId = "$($base.identities.'id-sit-pkg-mail-send'.clientId)"
$err = $null; $rows = $null
if ($Mailbox -notmatch '^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$') { $err = "no mailbox is named for mail-send (pkgMailbox in $($inst.FactsLabel))" }
elseif ($appId -notmatch '^[0-9a-fA-F-]{36}$') { $err = 'id-sit-pkg-mail-send does not exist yet (deploy\Deploy-ScheduleITBase.ps1 creates it)' }
else {
    try {
        $body = @{ CmdletInput = @{ CmdletName = 'Test-ServicePrincipalAuthorization'; Parameters = @{ Identity = $appId; Resource = $Mailbox } } }
        $r = Invoke-SitRest -Method POST -Uri "https://outlook.office365.com/adminapi/beta/$($base.tenantId)/InvokeCommand" -Resource 'https://outlook.office365.com' -Body $body -Auth $Auth -MaxRetries 2
        $rows = @($r.value)
    } catch { $err = ($_.Exception.Message -split "`n")[0] }
}
$v = Get-SitMailScopeVerdict -Result $rows -Mailbox $(if ($Mailbox) { $Mailbox } else { '(no mailbox)' }) -CallError $err
Write-SitLog "mail-send scope: $($v.Detail)" $(if ($v.Ok) { 'OK' } else { 'WARN' })
$v
exit $(if ($v.Ok) { 0 } else { 1 })
