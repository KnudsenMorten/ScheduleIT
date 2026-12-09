#Requires -Version 7.2
<#
  Set-SitInstallRelease.ps1 -- a NEW customer install's first released code (SIT-CUSTOMER-INSTALL-1 part B; Invardia
  2026-12-04: "the INSTALLER brings it, as SI and PIM do").

  It takes the install ring's SIGNED release - Pro (and a trial): from Invardia's install package,
  GET https://invardia.com/api/install/scheduleit/package?tenantId=<tid>&ring=<n>
  signed in as the installing identity (Invardia 2026-12-04: "one way for all", as SI and PIM Pro); Community (1.2.29,
  PUBLIC-LAUNCH-1 point 4): from Invardia's signed Community channel, anonymously, rings 2 / 3 - checks its signature against the pinned
  Invardia update key and the archive's SHA-256 and size, and writes it into the install's OWN storage: the archive, its
  cloud and agent parts, latest-canary.json and the signed cloud-latest.json. It is the same code the updater runs every
  15 minutes (Invoke-SitProPull), so the updater is not a special case: from its first run it finds
  this release applied and takes the ring's next one (with the install key, once it is claimed).

  Run after deploy\Deploy-ScheduleITBase.ps1 (the storage exists) and before deploy\Deploy-SitCloudJobs.ps1 (which
  refuses an install without a signed release).
  A customer install only: the internal install's releases come from Publish-SitRelease.

  pwsh -File deploy\Set-SitInstallRelease.ps1 -Install <name> [-Reason <why>]
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install,
    [string]$Reason = 'ScheduleIT install: its first signed release',
    # the public release path; an https override is for a mirror only (SIT_COMMUNITY_CHANNEL)
    [ValidatePattern('^$|^https://[^\s''"]+$')][string]$Channel
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\ScheduleIT\ScheduleIT.psm1') -Force   # Invoke-SitProPull, Get-SitCommunityChannel
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
if ($inst.Kind -eq 'internal') { throw 'the internal install takes its releases from Publish-SitRelease - this step is for a new customer install' }
if ($inst.Channel -notin 'pro', 'community') { throw "install '$($inst.Name)': channel '$($inst.Channel)' is not pro or community" }
$base = Read-SitInstallFacts $inst
$auth = (Get-SitInstallAuth -Profile $inst -Reason $Reason).Auth
# the SAME pull the updater makes: signature (pinned key), ring, SHA-256 and size checked before anything is written.
# The deploy identity's storage right was granted minutes ago by the base deploy: Azure answers 403
# AuthorizationPermissionMismatch until it has spread - waited for up to about 5 minutes (install review M1), as the base
# deploy does for Key Vault
# Pro: the install package, asked for as the installing identity (through -Auth: a Support-app call is recorded).
# Community: Invardia's signed Community channel, anonymously (UPDATE-1.1), the address the updater uses (an https
# -Channel or the facts' communityChannel override, else Invardia's API)
# the pull's own work folder: unique to this run (1.2.29: two installs at once never share %TEMP%\sit-pro-pull), removed at the end
$work = New-SitTempPath -Prefix "sit-pro-pull-$($inst.Name)"
# 1.2.38 review B-L1 (lane l39d): a new check - the busy mark of an earlier call in this session cleared and the wait budget
# set (UPDATE-RETRY-AFTER-1), as the updater does at the start of every run
Reset-SitInvardiaRetry
$pull = if ($inst.Channel -eq 'community') {
    $cu = Get-SitCommunityChannel $(if ($Channel) { $Channel } elseif ($base.PSObject.Properties['communityChannel']) { "$($base.communityChannel)" } else { '' })
    { Invoke-SitProPull -Source community -CommunityUrl $cu -Account $base.storageAccount -VaultName $base.keyVault -Ring $inst.Ring -Auth $auth -WorkDir $work }
} else {
    { Invoke-SitProPull -Source package -TenantId $inst.TenantId -Account $base.storageAccount -VaultName $base.keyVault -Ring $inst.Ring -Auth $auth -WorkDir $work }
}
try { $r = Invoke-SitStorageRightWait -Action $pull -What "install '$($inst.Name)': the release into its storage" }
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
# B-L1 (lane l39d): every outcome in plain words (Get-SitInstallReleaseVerdict) - 'ahead' (a newer signed release is in its
# storage already) goes on; waiting / unparseable / held / none stop with what to do, never "no signed release" for all
$v = Get-SitInstallReleaseVerdict -Result "$r" -Install $inst.Name -Ring $inst.Ring
if (-not $v.Ok) { throw $v.Text }
Write-SitLog $v.Text $v.Level
