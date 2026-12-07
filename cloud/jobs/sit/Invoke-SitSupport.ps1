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
    5. open / close run the signed procedure, which adds or removes the role in the same transaction as its marker and
       reads it back; the result and every refusal are audited (sit.audit, framework AUDIT-1 shape) and logged.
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

# 3. the customer's level FIRST (Invardia 2026-12-04): none refuses every request, whatever it says
$level = "$(@(Invoke-SitSql -Auth $auth -Query 'EXEC sitsupport.usp_SupportLevel')[0].level)"
$no = Get-SitSupportVerdict -Level $level -Action $null
if ($no) {
    Write-SupportAudit 'support.refused' '' '' '' 'refused' $no $m.MessageId
    Write-SitLog "support request $($m.MessageId) $no" ERROR
    exit 1
}
# 4. the one shape, or refused
try { $req = ConvertFrom-SitSupportRequest -Text $m.Text }
catch {
    $why = ($_.Exception.Message -split "`n")[0]
    Write-SupportAudit 'support.refused' '' '' '' 'refused' $why $m.MessageId
    Write-SitLog "support request $($m.MessageId) $why" ERROR
    exit 1
}

$no = Get-SitSupportVerdict -Level $level -Action $req.Action
if ($no) {
    Write-SupportAudit "support.request.$($req.Action)" $req.Reason $req.OpenedBy $req.Ticket 'refused' $no $m.MessageId
    Write-SitLog "support $($req.Action) $no" ERROR
    exit 1
}
# 5. open / close through the signed procedure; its own read-back throws when the role did not change
try {
    $call = Get-SitSupportCall -Request $req   # an open without a ticket is refused here (no session, no ticket = no admin)
    $rows = @(Invoke-SitSql -Auth $auth -Query $call.Query -Parameters $call.Parameters)
    Write-SupportAudit "support.request.$($req.Action)" $req.Reason $req.OpenedBy $req.Ticket 'ok' '' $m.MessageId
    if ($req.Action -eq 'open') { Write-SitLog "support session open for $($req.OpenedBy) until $(@($rows)[0].untilUtc) UTC ($($req.Reason))" OK }
    else { Write-SitLog "support session closed and read back ($(@($rows)[0].closed) closed) for $($req.OpenedBy)" OK }
} catch {
    $why = ($_.Exception.Message -split "`n")[0]
    Write-SupportAudit "support.request.$($req.Action)" $req.Reason $req.OpenedBy $req.Ticket 'refused' $why $m.MessageId
    Write-SitLog "support $($req.Action) refused: $why" ERROR
    exit 1
}
exit 0
