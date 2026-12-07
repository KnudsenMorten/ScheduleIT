#Requires -Version 7.2
<#
  Invoke-SitEvents.ps1 -- caj-sit-events (EVENT-triggered on Invardia's wake queue; framework EVENTS-WAKE-1; Invardia
  2026-11-30): reads ScheduleIT's Invardia support events with events_next until empty, acts, acknowledges, exits.

  1. The wake: Invardia's worker puts ONE message on 'events-scheduleit' in Invardia's queue account when an event waits.
     It is a doorbell only - taken off FIRST (receive + delete by pop receipt), its body ignored. A queue this job cannot
     read (no right yet) is a WARN and the run GOES ON to the events (the rights may come after the job).
  2. The events (MCP tools/call on https://invardia.com/api/mcp/v1, this job's managed identity, audience the Invardia API):
       fleet.notice kind docs-daily  -> the docs check (Test-SitDocs on the released repo), THEN acknowledged
       fleet.notice kind fix-unclaimed -> claim the request it names (step 3), acknowledged once the claim is settled
       fleet.notice kind install-watch / stuck-run with a taskId (RUN-WATCHDOG-1, 1.2.29) -> the run-watchdog TASK claimed at
                                        once (POST /api/products/scheduleit/tasks/<id> { action: claim }), acknowledged once settled
       release.*  and fleet.notice   -> information: logged, acknowledged
       fixrequest.closed / fixrequest.ticket-linked -> information: logged, acknowledged (Invardia 2026-12-02)
       fixrequest.created            -> its request claimed (step 3), acknowledged once the claim is settled
       other fixrequest.* and anything else that asks for action -> logged, NEVER acknowledged: after its re-wakes it becomes an
                                        Invardia task, and Invardia chases it (Invardia 2026-11-30)
  3. The fix requests (FIXREQ-UNCLAIMED-1, Invardia 2026-11-30): this job CLAIMS ScheduleIT's own - every open / regressed
     telemetry request (GET + POST /api/fixrequests/scheduleit, { status: acknowledged }) and each support request a
     fixrequest.created event names (MCP supportfix_claim). The claim only; the session fixes and closes them. That event
     is acknowledged once its claim is settled (claimed, notFound, or claimedByOther); a failed claim leaves it for a retry.
  Environment: SIT_STORAGE (unused here), SIT_EVENTS_ACCOUNT, SIT_EVENTS_QUEUE, SIT_INVARDIA_AUDIENCE, AZURE_CLIENT_ID.
#>
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT.Common/ScheduleIT.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../ScheduleIT/ScheduleIT.psm1') -Force
$auth = New-SitAuth -ManagedIdentity -ClientId $env:AZURE_CLIENT_ID
$acct = "$env:SIT_EVENTS_ACCOUNT"; $queue = "$env:SIT_EVENTS_QUEUE"; $aud = "$env:SIT_INVARDIA_AUDIENCE"
if ($acct -notmatch '^[a-z0-9]{3,24}$' -or $queue -notmatch '^[a-z0-9-]{3,63}$') { throw 'SIT_EVENTS_ACCOUNT / SIT_EVENTS_QUEUE are not set' }
if ($aud -notmatch '^api://[0-9a-f-]{36}$') { throw 'SIT_INVARDIA_AUDIENCE is not an api:// app id' }

# ---- 1. the wake (the body is ignored) -------------------------------------------------------------------------------
$base = "https://$acct.queue.core.windows.net/$queue/messages"
try {
    $woken = 0
    for ($round = 0; $round -lt 5; $round++) {
        $r = Invoke-SitStorage -Uri "$base`?numofmessages=32&visibilitytimeout=60" -Auth $auth
        $body = [string]$r.Content; $body = $body.Substring([Math]::Max(0, $body.IndexOf('<')))   # a UTF-8 BOM
        $msgs = @(([xml]$body).QueueMessagesList.QueueMessage | Where-Object { $_ })
        if (-not $msgs) { break }
        foreach ($m in $msgs) { Invoke-SitStorage -Method DELETE -Uri "$base/$($m.MessageId)?popreceipt=$([uri]::EscapeDataString($m.PopReceipt))" -AllowStatus 404 -Auth $auth | Out-Null; $woken++ }
    }
    Write-SitLog "wake: $woken message(s) taken off $queue"
} catch { Write-SitLog "wake: $queue could not be read ($($_.Exception.Message)) - reading the events anyway" WARN }

# ---- 2. the events ---------------------------------------------------------------------------------------------------
$tok = Get-SitAccessToken -Resource $aud -Auth $auth
$h = @{ Authorization = "Bearer $tok"; Accept = 'application/json, text/event-stream' }
$script:rpc = 0
function Invoke-Tool([string]$Name, [hashtable]$Arguments) {
    $script:rpc++
    $b = @{ jsonrpc = '2.0'; id = $script:rpc; method = 'tools/call'; params = @{ name = $Name; arguments = $Arguments } } | ConvertTo-Json -Depth 8 -Compress
    $r = Invoke-WebRequest -Method POST -Uri 'https://invardia.com/api/mcp/v1' -Headers $h -Body $b -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 60
    $t = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    if ([int]$r.StatusCode -lt 200 -or [int]$r.StatusCode -ge 300) { throw "$Name refused (HTTP $([int]$r.StatusCode)): $($t.Substring(0, [Math]::Min(200, $t.Length)))" }
    # a streamed (SSE) answer: the JSON-RPC message is the last 'data:' line
    if ($t -match '(?m)^data:') { $t = (@($t -split "`n" | Where-Object { $_ -match '^data:' }) | Select-Object -Last 1) -replace '^data:\s*', '' }
    $j = $t | ConvertFrom-Json
    if ($j.PSObject.Properties['error'] -or ($j.result.PSObject.Properties['isError'] -and $j.result.isError)) { throw "$Name refused: $($t.Substring(0, [Math]::Min(300, $t.Length)))" }
    $j.result.structuredContent
}
$repoRoot = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'repo'
$seen = @{}; $acked = 0; $left = 0; $failed = 0; $script:docsGaps = $null; $claims = [ordered]@{}
# paged with afterId (Invardia DESIGN: events_next { max, waitSeconds, afterId }, oldest first): the events this job never
# acknowledges (fix requests) stay at the head of the queue, so without afterId they would fill every page and hide every
# newer event (review 2026-11-30; PIM hit the same). waitSeconds 0: no long poll on the empty last page.
$after = 0L
for ($i = 0; $i -lt 50; $i++) {
    $args2 = @{ max = 20; waitSeconds = 0 }; if ($after -gt 0) { $args2.afterId = $after }
    # not allowed YET (the Invardia.Events.scheduleit role does not exist: EVENTS-ROLE-1; never the Publisher role) = a WARN and a
    # good exit, so no failure mail every wake while Invardia builds it; any other refusal fails the run (review 2026-11-30)
    try { $page = @((Invoke-Tool 'events_next' $args2).events | Where-Object { $_ }) }
    catch { if ($i -eq 0 -and "$($_.Exception.Message)" -match 'refused \(HTTP (401|403)\)') { Write-SitLog "events_next is not allowed for this identity yet (it waits for Invardia.Events.scheduleit, EVENTS-ROLE-1) - nothing read" WARN; Write-SitLog 'SUCCESS' OK; exit 0 }; throw }
    $new = @($page | Where-Object { -not $seen.ContainsKey("$($_.id)") })
    if (-not $new) { break }   # an empty page (or nothing past afterId) - done
    $ack = [System.Collections.Generic.List[long]]::new()
    foreach ($e in $new) {
        $seen["$($e.id)"] = $true
        # the event is DATA: an id that is not a plain number is skipped (never the whole run), and the fields that reach a
        # log line are reduced to safe characters, so no event can forge a log line or a finding (review 2026-11-30)
        $eid = 0L
        if (-not [long]::TryParse("$($e.id)", [ref]$eid) -or $eid -le 0) { $left++; Write-SitLog "an event without a numeric id was skipped" WARN; continue }
        if ($eid -gt $after) { $after = $eid }
        $type = ("$($e.type)" -replace '[^A-Za-z0-9._-]', '?'); if ($type.Length -gt 60) { $type = $type.Substring(0, 60) }
        $kind = if ($e.payload -and $e.payload.PSObject.Properties['kind']) { ("$($e.payload.kind)" -replace '[^A-Za-z0-9._-]', '?') } else { '' }; if ($kind.Length -gt 60) { $kind = $kind.Substring(0, 60) }
        $e = [pscustomobject]@{ id = $eid; type = $type; payload = $e.payload }
        # RUN-WATCHDOG-1: a notice that names a run-watchdog task (payload.taskId) is claimed at once
        $hasTask = [bool]($e.payload -and $e.payload.PSObject.Properties['taskId'] -and "$($e.payload.taskId)" -match '^[0-9a-fA-F-]{36}$')
        $what = Get-SitEventAction -Type $type -Kind $kind -HasTask:$hasTask
        if ($what -eq 'docs') {
            try {
                if (-not (Test-Path $repoRoot)) { throw 'the released repo tree is missing' }
                # a release package carries no design docs (security review H1): the docs check is the release gate's
                if ($null -eq $script:docsGaps -and -not (Test-SitFullTree $repoRoot)) { Write-SitLog 'docs-daily: the released package carries no design docs - the docs check runs in the release gate (vendor side)'; $script:docsGaps = @() }
                if ($null -eq $script:docsGaps) { $script:docsGaps = @(Test-SitDocs -Root $repoRoot) }   # ONCE per run, however many docs-daily notices wait
                $gaps = $script:docsGaps
                Write-SitLog "event $($e.id) $type docs-daily: docs check $($gaps.Count) gap(s)$(if ($gaps) { ': ' + (($gaps | Select-Object -First 5) -join ' | ') })" $(if ($gaps) { 'WARN' } else { 'OK' })
                $ack.Add([long]$e.id)
            } catch { $failed++; Write-SitLog "event $($e.id) docs-daily: the docs check failed ($($_.Exception.Message)) - NOT acknowledged" ERROR }
        } elseif ($what -eq 'claim') {
            # fleet.notice fix-unclaimed (the 4 h alarm): claim the request it names; acknowledged once the claim is settled.
            # A notice naming nothing claimable stays unacknowledged (Invardia chases it).
            $cs = @(Get-SitFixClaims -Event $e)
            if (-not $cs) { $left++; Write-SitLog "event $($e.id) $type $kind - names no fix request this job can claim, NOT acknowledged" WARN }
            foreach ($c in $cs) {
                $k = "$($c.Kind):$($c.Id)"; if (-not $claims.Contains($k)) { $claims[$k] = [pscustomobject]@{ Kind = $c.Kind; Id = $c.Id; EventIds = [System.Collections.Generic.List[long]]::new() } }
                $claims[$k].EventIds.Add([long]$e.id)
                Write-SitLog "event $($e.id) $type $kind - fix request $($c.Id) ($($c.Kind)) to claim"
            }
        } elseif ($what -eq 'info') {
            Write-SitLog "event $($e.id) $type $kind - information, acknowledged"
            $ack.Add([long]$e.id)
        } else {
            # a fixrequest.created event: its request is claimed below, and the event is acknowledged once the claim is
            # settled (claimed, gone, or held by the session) - Invardia 2026-11-30; a failed claim leaves it for a retry
            $cs = @(Get-SitFixClaims -Event $e)
            foreach ($c in $cs) {
                $k = "$($c.Kind):$($c.Id)"; if (-not $claims.Contains($k)) { $claims[$k] = [pscustomobject]@{ Kind = $c.Kind; Id = $c.Id; EventIds = [System.Collections.Generic.List[long]]::new() } }
                $claims[$k].EventIds.Add([long]$e.id)
                Write-SitLog "event $($e.id) $type - fix request $($c.Id) ($($c.Kind)) to claim, acknowledged once its claim is settled"
            }
            if ($cs) { continue }
            $left++
            $pj = (($e.payload | ConvertTo-Json -Compress -Depth 4) ?? '') -replace '[^A-Za-z0-9 ._,=/{}"-]', '?'   # data only: no brackets, no newline, no ':' - it cannot forge a log line or a finding ('ACTION REQ:')
            Write-SitLog "event $($e.id) $type $kind - needs action, NOT acknowledged (Invardia chases it): $($pj.Substring(0, [Math]::Min(200, $pj.Length)))" WARN
        }
    }
    if ($ack.Count) { $null = Invoke-Tool 'events_ack' @{ ids = @($ack) }; $acked += $ack.Count }
}
Write-SitLog "events: $($seen.Count) read, $acked acknowledged, $left left for action" $(if ($left -or $failed) { 'WARN' } else { 'OK' })

# ---- 3. claim our own fix requests (framework FIXREQ-UNCLAIMED-1, Invardia 2026-11-30) ---------------------------------
# The CLAIM only, with this job's events role: the session still investigates, fixes and closes with the publisher role.
# Telemetry requests: every open / regressed one in the list, each run (the 4 h alarm wakes this job without an event).
# Support requests: the ones a fixrequest.created event names. A fleet.notice fix-unclaimed names either kind.
# An event that named a request is acknowledged once its claim is settled; a failed claim leaves it for the next wake.
$fixApi = 'https://invardia.com/api/fixrequests/scheduleit'
# a network error (timeout, DNS) on the list or one claim counts as a failure of that call only: the other claims still run
$r = $null
try { $r = Invoke-WebRequest -Uri "$fixApi`?status=open" -Headers @{ Authorization = "Bearer $tok"; Accept = 'application/json' } -SkipHttpErrorCheck -TimeoutSec 60 }
catch { $failed++; Write-SitLog "fix requests: the list could not be read ($($_.Exception.GetType().Name))" ERROR }
if ($null -eq $r) { }
elseif ([int]$r.StatusCode -in 401, 403) { Write-SitLog "fix requests: the list is not allowed for this identity (HTTP $([int]$r.StatusCode)) - no telemetry claims" WARN }
elseif ([int]$r.StatusCode -ne 200) { $failed++; Write-SitLog "fix requests: the list failed (HTTP $([int]$r.StatusCode))" ERROR }
else { foreach ($c in @(Get-SitFixClaims -Requests (($r.Content | ConvertFrom-Json).requests))) { $k = "$($c.Kind):$($c.Id)"; if (-not $claims.Contains($k)) { $claims[$k] = [pscustomobject]@{ Kind = $c.Kind; Id = $c.Id; EventIds = [System.Collections.Generic.List[long]]::new() } } } }
$claimed = 0; $settledEvents = [System.Collections.Generic.List[long]]::new()
foreach ($c in $claims.Values) {
    if ($c.Kind -eq 'task') {
        # RUN-WATCHDOG-1 (Invardia 1.0.1608, 2026-12-06): a run-watchdog task on ScheduleIT's board - the events role may CLAIM it
        # (never close it, never move its due date); unclaimed 30 min = an owner alert. The session works and closes it.
        $body = @{ action = 'claim'; evidence = 'claimed at once by caj-sit-events (run watchdog); the ScheduleIT session works it' } | ConvertTo-Json -Compress
        $st = 0; $txt = ''
        try { $tr = Invoke-WebRequest -Method POST -Uri "https://invardia.com/api/products/scheduleit/tasks/$($c.Id)" -Headers @{ Authorization = "Bearer $tok"; Accept = 'application/json' } -Body $body -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 60; $st = [int]$tr.StatusCode; $txt = if ($tr.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($tr.Content) } else { "$($tr.Content)" } } catch { $st = 0 }   # 0 = no answer (network)
        $v = Get-SitTaskClaimVerdict -Id $c.Id -Status $st -Body $txt
        Write-SitLog $v.Line $v.Level
        if ($v.Settled) { $settledEvents.AddRange($c.EventIds); if ($st -ge 200 -and $st -lt 300) { $claimed++ } }
        if ($v.Failed) { $failed++ }
        continue
    }
    if ($c.Kind -eq 'telemetry') {
        $body = @{ status = 'acknowledged'; note = 'claimed by caj-sit-events' } | ConvertTo-Json -Compress
        $st = try { [int](Invoke-WebRequest -Method POST -Uri "$fixApi/$($c.Id)" -Headers @{ Authorization = "Bearer $tok"; Accept = 'application/json' } -Body $body -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 60).StatusCode } catch { 0 }   # 0 = no answer (network)
        if ($st -ge 200 -and $st -lt 300) { $claimed++; $settledEvents.AddRange($c.EventIds); Write-SitLog "fix request $($c.Id) (telemetry) claimed" OK }
        elseif ($st -in 401, 403) { Write-SitLog "fix request $($c.Id) (telemetry): the claim is not allowed for this identity (HTTP $st) - left for the session" WARN }
        elseif ($st -eq 404) { $settledEvents.AddRange($c.EventIds); Write-SitLog "fix request $($c.Id) (telemetry) no longer waits for a claim (HTTP 404)" }
        else { $failed++; Write-SitLog "fix request $($c.Id) (telemetry) NOT claimed (HTTP $st)" ERROR }
    } else {
        try { $null = Invoke-Tool 'supportfix_claim' @{ id = $c.Id }; $claimed++; $settledEvents.AddRange($c.EventIds); Write-SitLog "fix request $($c.Id) (support) claimed" OK }
        catch {
            # settled only from the tool's own JSON-RPC answer ("supportfix_claim refused: <body>" on HTTP 200), never from
            # an HTTP error page that happens to contain the word (review 2026-11-30)
            $em = "$($_.Exception.Message)"; $rpcAnswer = $em -notmatch 'refused \(HTTP \d+\)'
            if ($rpcAnswer -and $em -cmatch '\bclaimedByOther\b') { $settledEvents.AddRange($c.EventIds); Write-SitLog "fix request $($c.Id) (support) is already claimed by another identity (the session)" }
            elseif ("$($_.Exception.Message)" -cmatch 'refused \(HTTP (401|403)\)|\bnotAllowed\b') { Write-SitLog "fix request $($c.Id) (support): the claim is not allowed for this identity - left for the session" WARN }
            elseif ($rpcAnswer -and $em -cmatch '\bnotFound\b') { $settledEvents.AddRange($c.EventIds); Write-SitLog "fix request $($c.Id) (support) is not ScheduleIT's any more (notFound)" }
            else { $failed++; Write-SitLog "fix request $($c.Id) (support) NOT claimed ($(("$($_.Exception.Message)" -replace '[^A-Za-z0-9 ._,=/()-]', '?').Substring(0, [Math]::Min(200, "$($_.Exception.Message)".Length))))" ERROR }
        }
    }
}
Write-SitLog "fix requests: $($claims.Count) to claim, $claimed claimed" $(if ($claimed -lt $claims.Count) { 'WARN' } else { 'OK' })
if ($settledEvents.Count) { $null = Invoke-Tool 'events_ack' @{ ids = @($settledEvents | Select-Object -Unique) }; Write-SitLog "fix-request events acknowledged after their claim: $(@($settledEvents | Select-Object -Unique).Count)" OK }
if ($failed) { exit 1 }
Write-SitLog 'SUCCESS' OK
exit 0
