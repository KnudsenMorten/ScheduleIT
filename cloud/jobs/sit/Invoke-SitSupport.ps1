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
    5. (framework SUPPORT-CHANGE-SIGNED-1 v1, owner decision 500b88c4; the verifier since 1.2.48) an OPEN is an application
       change request: it runs only in the rule's queue form { requestB64, signed } on Invardia's signature, verified HERE
       (this job is the engine: Test-SitSupportChangeSigned in point 5's order - the pinned support-change key, schema, this
       product / environment / install, expiry against the queue's own insertionTime, action + target, bodySha256, ticket,
       the level), its nonce + requestId recorded ONCE in the open's own SQL transaction (a second use = 'replay'). An open
       without a signature is REFUSED 'unsignedChange'; every refusal is audited with its full reason and nothing changes in
       SQL. A CLOSE only removes access: it runs unsigned and audited. A SETTING change (1.2.48, Invardia 2026-12-11 option
       B) is verified the same way (action setting + target { name }); the job then records ONE approval (setting, the SHA-256
       of the exact value text, requestId, nonce) with sitsupport.usp_SupportApproveSetting, in the nonce ledger's
       transaction - it changes no setting itself: the Support app's own call to sitsupport.usp_SupportSetSetting consumes the
       approval once, within 15 minutes, in the write's own transaction.
    6. open / close run the signed procedure, which adds or removes the role in the same transaction as its marker and
       reads it back; the result and every refusal are audited (sit.audit, framework AUDIT-1 shape) and logged.
    Steps 3-6 are Invoke-SitSupportMessage (src/ScheduleIT/ScheduleIT.Support.ps1), tested with a fake SQL and audit.
  Environment: SIT_STORAGE, SIT_SUPPORT_QUEUE (sit-support), SIT_SQL, AZURE_CLIENT_ID, and (1.2.48, a signed open's binding,
  set by the deploy) SIT_INSTALL_ID + SIT_ENVIRONMENT_ID - not set = every signed open is refused 'install'.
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
# (1.2.48, SUPPORT-CHANGE-SIGNED-1 point 7) a VERIFIED signed request also names its requestId, Invardia's requestedBy and the
# key id in the row (the Support app's app id is in the open's own SQL audit row, sitsupport.usp_SupportOpen)
function Write-SupportAudit([string]$Action, [string]$Reason, [string]$OpenedBy, [string]$Ticket, [string]$Outcome = 'ok', [string]$Why = '', [string]$MessageId = '', $Signed = $null) {
    $after = @{ appliedBy = 'caj-sit-support'; messageId = $MessageId }
    if ($Signed) { $after.requestId = "$($Signed.RequestId)"; $after.requestedBy = "$($Signed.RequestedBy)"; $after.keyId = "$($Signed.KeyId)" }
    $null = Write-SitAudit -Action $Action -Actor $(if ($OpenedBy.Trim()) { $OpenedBy } else { 'caj-sit-support' }) -ActorSource job `
        -Target $(if ($Ticket) { "support|ticket $Ticket" } else { 'support|admin' }) -Details "$Action$(if ($Ticket) { " (ticket $Ticket)" })$(if ($Signed) { " (signed request $($Signed.RequestId) for $($Signed.RequestedBy))" })" -Reason $Reason -Outcome $Outcome -ErrorText $Why `
        -After $after -CorrelationId $(if ($Signed) { "$($Signed.RequestId)" } else { $MessageId }) -Account $acct -Auth $auth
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
#    the action, Invardia's signature on an OPEN (SUPPORT-CHANGE-SIGNED-1: verified here against this install's own ids and
#    the queue's receipt time; any failed check = refused with its code, nothing changes in SQL), then the signed procedure
#    (a verified open records its nonce + requestId in the same transaction), whose own read-back throws when the role did
#    not change. A CLOSE only removes access and runs unsigned. Every refusal and every result is audited.
$r = Invoke-SitSupportMessage -Text $m.Text -Level $level -Message $m -Install @{ environmentId = "$env:SIT_ENVIRONMENT_ID"; installId = "$env:SIT_INSTALL_ID" } `
    -Sql { param($Query, $Parameters) @(Invoke-SitSql -Auth $auth -Query $Query -Parameters $Parameters) } `
    -Audit { param($Action, $Reason, $OpenedBy, $Ticket, $Outcome, $Why, $Signed) Write-SupportAudit $Action $Reason $OpenedBy $Ticket $Outcome $Why $m.MessageId $Signed }
if (-not $r.Ok) {
    Write-SitLog "support request $($m.MessageId)$(if ($r.Action) { " ($($r.Action))" }) refused$(if ($r.Code) { " [$($r.Code)]" }): $($r.Why)" ERROR
    exit 1
}
if ($r.Action -eq 'open') { Write-SitLog "support session open for $($r.Request.OpenedBy) until $(@($r.Rows)[0].untilUtc) UTC ($($r.Request.Reason))" OK }
elseif ($r.Action -eq 'setting') { Write-SitLog "signed setting change $($r.Request.Setting) verified and approved once (request $($r.Signed.RequestId)) - the Support app's call to sitsupport.usp_SupportSetSetting consumes it within 15 minutes" OK }
else { Write-SitLog "support session closed and read back ($(@($r.Rows)[0].closed) closed) for $($r.Request.OpenedBy)" OK }
exit 0
