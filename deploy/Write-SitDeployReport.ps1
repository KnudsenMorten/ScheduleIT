#Requires -Version 7.2
<#
  Write-SitDeployReport.ps1 -- the deploy report at the end of a customer install (framework DEPLOY-REPORT-1, owner
  2026-12-03): ONE complete text in five parts - who / where, the addresses read back live, what was created (resources,
  identities, every right, the install's own grants and that they were closed), the result with times in Danish time,
  and the next steps. Written to <installs folder>\<install>.deploy-report.txt (kept with the install's profile and
  facts); returns the file's path. The installer hands the path to the person who ran it, who sends the text to Invardia.

  Read only: one read of the subscription's name and one HTTP read of each address. Runs also when the install stopped.
  pwsh -File deploy\Write-SitDeployReport.ps1 -Install <name> -StartedUtc <time> [-StoppedAt <step> -Why <text>]
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string]$Install,
    [Parameter(Mandatory)][datetime]$StartedUtc,
    [string]$StoppedAt = '', [string]$Why = '', [string]$CloseError = '', [string]$By = '',
    # the installer's job list seed line (installer 1.0.6+ passes it when this script takes it; CLOUD-ONLY-1): in part 3,
    # so the owner's mail carries it too
    [string]$JobListLine = '',
    # installer 1.0.7 (1.2.29) passes these when this script takes them: part 1 (where the ring came from, the edition it was
    # run as) and part 3 (the Support app's just-in-time subscription grant, SUPPORT-JIT-SUB-GRANT-1)
    [string[]]$InstallerLines = @(),
    [string[]]$SupportGrantLines = @(),
    [string]$Reason = 'ScheduleIT install: the deploy report (read only)',
    # Invardia's hand-over folder for the owner's mail (DEPLOY-REPORT-1, 1.2.26); used only for a Support-app install and
    # only when its parent exists on this machine
    [string]$HandoverRoot = 'C:\ProgramData\Invardia\handover\deploy-report\scheduleit'
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\ScheduleIT.Common\ScheduleIT.Common.psm1') -Force
. (Join-Path $PSScriptRoot 'SitInstall.ps1')
$inst = Get-SitInstallProfile -Install $Install
if ($inst.Kind -eq 'internal') { throw 'the deploy report is for a customer install (DEPLOY-REPORT-1)' }
$facts = if (Test-Path -LiteralPath $inst.FactsPath) { Read-SitInstallFacts $inst } else { [pscustomobject]@{} }
$web = if (Test-Path -LiteralPath $inst.WebFile) { Get-Content -LiteralPath $inst.WebFile -Raw | ConvertFrom-Json } else { $null }
$ver = try { (Get-Content -LiteralPath (Join-Path $repo 'VERSION') -TotalCount 1).Trim() } catch { '' }
$subName = ''
try { $subName = "$((Invoke-SitRest -Uri "https://management.azure.com/subscriptions/$($inst.SubscriptionId)?api-version=2022-12-01" -Auth (Get-SitInstallAuth -Profile $inst -Reason $Reason).Auth).displayName)" } catch { }
# every address a person opens, read back live (an answer from the sign-in counts: the portal is there)
$addresses = @(if ($web -and "$($web.url)" -match '^https://') {
    # WEBAPP-ONDEMAND-1 point 6: an on-demand portal starts on this call - at least 90 s for it, plus one retry
    $r = Invoke-SitColdStartCall -Call { param($sec) Invoke-WebRequest -Uri "$($web.url)/" -MaximumRedirection 0 -SkipHttpErrorCheck -TimeoutSec $sec } -Accept { param($x) [int]$x.StatusCode -ge 200 -and [int]$x.StatusCode -lt 500 }
    $ans = if ($r) { "HTTP $([int]$r.StatusCode)" } else { 'no answer after 90 s and one retry' }
    [pscustomobject]@{ What = 'portal'; Url = "$($web.url)"; Answer = $ans }
})
# the install's real names for the rights lines (install review LOW): never <st> / <kv> in the report
$fv = { param($k) "$(Get-SitInstallFactValue -Facts $facts -Key $k)" }
$names = @{ '<st>' = (& $fv 'storageAccount'); '<kv>' = (& $fv 'keyVault'); 'kv-sit-<t>' = (& $fv 'keyVault'); '<acr>' = ((& $fv 'registry') -replace '\.azurecr\.io$', '')
    'sql-sit<t>' = ((& $fv 'sqlServer') -replace '\.database\.windows\.net$', ''); '<sql>' = ((& $fv 'sqlServer') -replace '\.database\.windows\.net$', ''); '<caj>/' = ''; '<ca>/' = ''
    '<pkg-reader-rgs>' = (@(Get-SitInstallFactValue -Facts $facts -Key 'pkgReaderResourceGroups') -join ', '); '<rg>' = (& $fv 'resourceGroup') }
$rec = Read-SitOpenGrants $inst
$rights = Get-SitInstallRights -Profile $inst -Rights (Get-Content (Join-Path $PSScriptRoot 'sit-identity-rights.json') -Raw | ConvertFrom-Json)
$text = New-SitDeployReport -Profile $inst -Facts $facts -Web $web -RightsLines (Get-SitReportRights -Rights $rights -SqlGrants (Get-Content (Join-Path $PSScriptRoot 'sql\grants.json') -Raw | ConvertFrom-Json) -Names $names) -SubscriptionName $subName -Version $ver `
    -Addresses $addresses -StartedUtc $StartedUtc.ToUniversalTime() -EndedUtc ([datetime]::UtcNow) -StoppedAt $StoppedAt -Why $Why -CloseError $CloseError -By $By -GrantsOpen @($rec.open) -GrantsClosed @($rec.closed) -JobListLine $JobListLine `
    -InstallerLines @($InstallerLines) -SupportGrantLines @($SupportGrantLines)
$out = Join-Path (Split-Path -Parent $inst.FactsPath) "$($inst.Name).deploy-report.txt"
Set-Content -LiteralPath $out -Value $text -Encoding utf8
# DEPLOY-REPORT-1 (1.2.26): a NEW install through the Support app runs on Invardia's side - the report is handed to Invardia
# AT ONCE as the owner's mail (Invardia sends it): a new folder in Invardia's hand-over folder, when that folder is on this
# machine. A customer admin's own install has no Support app and no such folder: the person sends the file, as before.
if (($inst.Auth -eq 'support' -or $inst.SupportHandle) -and $HandoverRoot -and (Test-Path -LiteralPath (Split-Path -Parent $HandoverRoot))) {
    try {
        $mail = New-SitDeployReportMail -Report $text -Install $inst.Name -Environment "$($inst.SupportHandle)" -StoppedAt $StoppedAt -Version $ver
        $hd = Save-SitDeployReportHandover -Root $HandoverRoot -Mail $mail
        Write-Host "    handed to Invardia for the owner's mail (DEPLOY-REPORT-1): $hd" -ForegroundColor Green
    } catch { Write-Host "    the report could NOT be handed to Invardia ($($_.Exception.Message)) - send $out to Invardia" -ForegroundColor Red }
}
$out
