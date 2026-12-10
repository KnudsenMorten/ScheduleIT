#Requires -Version 7.2
<#
  Invoke-SitSupport.ps1 -- caj-sit-support, the ONE small support grant job (framework SECAUDIT-1a 4b, SUPPORT-ACCESS-1;
  SIT-CUSTOMER-INSTALL-1 part D, 1.2.18). Customer installs only. Runs as id-sit-support: no Key Vault, Graph or
  control-plane right; in the database only EXECUTE on the signed sitsupport.usp_SupportOpen / sitsupport.usp_SupportClose.

  Trigger: an azure-queue scale rule on the ONE queue sit-support - the only queue the Invardia Support app may send to
  (Storage Queue Data Message Sender, nothing else). So support can open its access also when the heartbeat, the updater
  or the uplink is broken (4b "consent means support always works").

    1. the sweep first: every session past its time is closed (sitsupport.usp_SupportClose expiry)
    2. ONE message is taken and deleted at once (a refused or failed request is never retried by itself)
    3. the customer's level is read BEFORE anything is done (sitsupport.usp_SupportLevel): none refuses every request; read
       refuses an open (Invardia 2026-12-04)
    4. only the one request shape is accepted (ConvertFrom-SitSupportRequest): open or close, a reason, who, when (at
       most 15 minutes old). The request names no principal and no level - the procedures read both from the database,
       where only the updater writes them, so a request can never exceed the customer's level.
    5. (1.2.47, framework SUPPORT-CHANGE-SIGNED-1 v1, owner decision 500b88c4) an OPEN is an application change request: it
       runs only on Invardia's signature, verified here (Test-SitSupportChangeSigned). The signer is not live, so every open
       is REFUSED with the fixed reason code 'unsignedChange', audited, and nothing changes in SQL. A CLOSE only removes
       access: it runs unsigned and audited.
    6. open / close run the signed procedure, which adds or removes the role in the same transaction as its marker and
       reads it back; the result and every refusal are audited (sit.audit, framework AUDIT-1 shape) and logged.
    Steps 3-6 are Invoke-SitSupportMessage (src/ScheduleIT/ScheduleIT.Support.ps1), tested with a fake SQL and audit.
  Environment: SIT_STORAGE, SIT_SUPPORT_QUEUE (sit-support), SIT_SQL, AZURE_CLIENT_ID.
#>
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT/ScheduleIT.psm1') -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
$acct = $env:SIT_STORAGE
$queue = if ($env:SIT_SUPPORT_QUEUE) { $env:SIT_SUPPORT_QUEUE } else { 'sit-support' }
if ($queue -cne 'sit-support') { throw "caj-sit-support reads only the queue sit-support, not '$queue'" }
# the AUDIT-1 row (Write-SitAudit, the closed lists): the person who opened the request is the actor, this job applied it;
# a refusal is Outcome refused with its reason. A failed write is reported (ACTION REQ), never fails the run's decision.
function Write-SupportAudit([string]$Action, [string]$Reason, [string]$OpenedBy, [string]$Ticket, [string]$Outcome = 'ok', [string]$Why = '', [string]$MessageId = '') {
    $null = Write-SitAudit -Action $Action -Actor $(if ($OpenedBy.Trim()) { $OpenedBy } else { 'caj-sit-support' }) -ActorSource job `
        -Target $(if ($Ticket) { "support|ticket $Ticket" } else { 'support|admin' }) -Details "$Action$(if ($Ticket) { " (ticket $Ticket)" })" -Reason $Reason -Outcome $Outcome -ErrorText $Why `
        -After @{ appliedBy = 'caj-sit-support'; messageId = $MessageId } -CorrelationId $MessageId -Account $acct -Auth $auth
}

# 1. the sweep, on every run
$sweep = Get-SitSupportCall -Sweep
$closed = @(Invoke-SitSql -Auth $auth -Query $sweep.Query -Parameters $sweep.Parameters)
if ($closed.Count -and [int]$closed[0].closed) { Write-SitLog "sweep: $($closed[0].closed) support session(s) past their time closed and read back" OK }

# 2. ONE request, removed before it is handled
$m = Receive-SitQueueMessage -Account $acct -Queue $queue -VisibilitySec 120 -Auth $auth
if (-not $m) { Write-SitLog 'no support request waiting' OK; exit 0 }
Remove-SitQueueMessage -Account $acct -Queue $queue -Message $m -Auth $auth

# 3. the customer's level, read BEFORE anything is decided (Invardia 2026-12-04: none refuses every request, whatever it says)
$level = "$(@(Invoke-SitSql -Auth $auth -Query 'EXEC sitsupport.usp_SupportLevel')[0].level)"
# 4. the decision (Invoke-SitSupportMessage, src/ScheduleIT/ScheduleIT.Support.ps1): the level, the one shape, the level for
#    the action, Invardia's signature on an OPEN (SUPPORT-CHANGE-SIGNED-1, 1.2.47: refused 'unsignedChange' until the signer is
#    live - nothing changes in SQL), then the signed procedure, whose own read-back throws when the role did not change. A
#    CLOSE only removes access and runs unsigned. Every refusal and every result is audited.
$r = Invoke-SitSupportMessage -Text $m.Text -Level $level -Message $m `
    -Sql { param($Query, $Parameters) @(Invoke-SitSql -Auth $auth -Query $Query -Parameters $Parameters) } `
    -Audit { param($Action, $Reason, $OpenedBy, $Ticket, $Outcome, $Why) Write-SupportAudit $Action $Reason $OpenedBy $Ticket $Outcome $Why $m.MessageId }
if (-not $r.Ok) {
    Write-SitLog "support request $($m.MessageId)$(if ($r.Action) { " ($($r.Action))" }) refused: $($r.Why)" ERROR
    exit 1
}
if ($r.Action -eq 'open') { Write-SitLog "support session open for $($r.Request.OpenedBy) until $(@($r.Rows)[0].untilUtc) UTC ($($r.Request.Reason))" OK }
else { Write-SitLog "support session closed and read back ($(@($r.Rows)[0].closed) closed) for $($r.Request.OpenedBy)" OK }
exit 0
