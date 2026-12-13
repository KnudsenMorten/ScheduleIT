# ScheduleIT.WebApp.ps1 -- the portal's availability applied by the UPDATER (framework WEBAPP-ALWAYSON-APPLY-1 §12.4e,
# owner 2026-12-04; refines WEBAPP-ONDEMAND-1 points 2 + 5). Dot-sourced by ScheduleIT.psm1.
#
# ONE stored setting, like SI (Invardia's ruling 2026-12-05): sit.settings WebAppAlwaysOn, written by the portal only. The
# installer's -WebAppAlwaysOn is only its FIRST value (an audited, insert-only seed by the portal, web/src/Seed.cs, when no
# row exists); after that only the portal's setting counts. caj-sit-updater reads it on every run (every 15 min) and
# applies it to ca-sit-web: the setting, else the app's tag invardia-webapp-alwayson, else the default (on demand). ONE
# read-modify-write ARM PATCH, only when something differs, of template.scale.minReplicas (1 = 24x7, 0 = on demand)
# together with the portal's own view of it (SIT_WEBAPP_ALWAYSON) and the tag, then the app read back. A failure is
# reported (the run fails) and the next run tries again - except a 403 (1.2.21 review K1): an install updated through the
# channel has the code before the installer / base deploy granted the right, so "not granted yet" is a WARN with what to
# do, recorded (releases/webapp-state.json) for the portal's card and the heartbeat. The web identity never patches its own app: the updater's ONE
# right on it is Container Apps Contributor on ca-sit-web alone (owner 2026-12-04, decision 371a80f9;
# deploy/sit-identity-rights.json role 'updater').
# Everything that decides is a pure function here (tests/ScheduleIT.WebAppApply.Tests.ps1); Invoke-SitWebAppAlwaysOn is
# the one I/O wrapper.

$script:SitWebAppAlwaysOnTag = 'invardia-webapp-alwayson'      # the framework's tag (SIZING-1 convention), the only one
$script:SitWebAppArmApi = '2025-01-01'   # framework ACA-WRITE-API-1: the GET and the PATCH of the app at 2025-01-01 or newer (a template PATCH sent at an older version drops a scale rule's identity)

function Get-SitAppTag {
    <# Pure. One tag of an ARM resource (tags as read: an object or a hashtable); '' when it has none. #>
    param($App, [Parameter(Mandatory)][string]$Name)
    if (-not $App -or -not $App.tags) { return '' }
    if ($App.tags -is [System.Collections.IDictionary]) { return "$($App.tags[$Name])" }
    $p = $App.tags.PSObject.Properties[$Name]; if ($p) { "$($p.Value)" } else { '' }
}

function Resolve-SitWebAppAlwaysOnApply {
    <# Pure (WEBAPP-ALWAYSON-APPLY-1). What the updater applies: the setting (sit.settings WebAppAlwaysOn, -Setting
       'true' | 'false'), else the app's tag invardia-webapp-alwayson (-Tag), else the default, on demand. A value that is
       not true / false is ignored. Returns { Value; MinReplicas; Source }. #>
    param([AllowNull()][AllowEmptyString()][string]$Setting = '', [AllowNull()][AllowEmptyString()][string]$Tag = '')
    $out = { param([bool]$v, [string]$s) [pscustomobject]@{ Value = $v; MinReplicas = $(if ($v) { 1 } else { 0 }); Source = $s } }
    if ("$Setting".Trim() -in 'true', 'false') { return (& $out ("$Setting".Trim() -eq 'true') 'the portal setting') }
    if ("$Tag".Trim() -in 'true', 'false') { return (& $out ("$Tag".Trim() -eq 'true') 'the web app''s tag') }
    & $out $false 'the default (on demand)'
}

function Get-SitWebContainer {
    # the portal's container: the one named 'web' (Deploy-SitWeb), else the first
    param($Template)
    $cs = @(@($Template.containers) | Where-Object { $_ })
    $w = @($cs | Where-Object { "$($_.name)" -eq 'web' })[0]
    if ($w) { $w } else { $cs | Select-Object -First 1 }
}

function New-SitWebAppAlwaysOnPatch {
    <# Pure. The ONE ARM PATCH body that applies -AlwaysOn to the web app as just read (-App, ARM shape), or $null when it
       already runs that way. Only what differs is sent:
         - properties.template (the WHOLE template as read - a template PATCH replaces the container list) with
           scale.minReplicas 1 | 0 and the portal's own view SIT_WEBAPP_ALWAYSON; the revision suffix, the default
           imageType and the read-only ephemeralStorage left out (as SI's New-SIWebAppSizePatchBody); never the
           configuration (ARM returns secrets without values);
         - tags (every tag as read) with invardia-webapp-alwayson.
       Returns { Body (JSON); Template; Tags; From; To; Changes }. #>
    param([Parameter(Mandatory)]$App, [Parameter(Mandatory)][bool]$AlwaysOn)
    $want = if ($AlwaysOn) { 1 } else { 0 }; $wantS = if ($AlwaysOn) { 'true' } else { 'false' }
    $tpl = ConvertTo-Json -InputObject $App.properties.template -Depth 60 | ConvertFrom-Json
    if (-not $tpl) { throw 'the web app has no template to read' }
    $changes = [System.Collections.Generic.List[string]]::new()
    $have = 0; if ($tpl.PSObject.Properties['scale'] -and $tpl.scale -and $tpl.scale.PSObject.Properties['minReplicas'] -and $null -ne $tpl.scale.minReplicas) { $have = [int]$tpl.scale.minReplicas }
    $tplChange = $false
    if ($have -ne $want) {
        if (-not ($tpl.PSObject.Properties['scale'] -and $tpl.scale)) { $tpl | Add-Member -NotePropertyName scale -NotePropertyValue ([pscustomobject]@{}) -Force }
        # min replicas 0 (on demand): ScheduleIT relies on Azure's default HTTP scale rule for an app with ingress (it wakes on a request); SI adds an explicit http-on-demand rule instead (1.2.21 review F2 (b))
        $tpl.scale | Add-Member -NotePropertyName minReplicas -NotePropertyValue $want -Force
        # ScheduleIT's portal runs at most ONE replica (Deploy-SitWeb); a missing maximum is set to that, never raised
        if (-not $tpl.scale.PSObject.Properties['maxReplicas'] -or $null -eq $tpl.scale.maxReplicas -or [int]$tpl.scale.maxReplicas -lt 1) { $tpl.scale | Add-Member -NotePropertyName maxReplicas -NotePropertyValue 1 -Force }
        $changes.Add("min replicas $have -> $want"); $tplChange = $true
    }
    # the portal's own view of what is applied (Program.cs /api/settings/webapp), in the same template and revision
    $c = Get-SitWebContainer $tpl
    if ($c) {
        $envs = @(@($c.env) | Where-Object { $_ })
        $ev = @($envs | Where-Object { "$($_.name)" -eq 'SIT_WEBAPP_ALWAYSON' })[0]
        if (-not $ev) { $c | Add-Member -NotePropertyName env -NotePropertyValue ([object[]]($envs + [pscustomobject]@{ name = 'SIT_WEBAPP_ALWAYSON'; value = $wantS })) -Force; $changes.Add("SIT_WEBAPP_ALWAYSON -> $wantS"); $tplChange = $true }
        elseif ("$($ev.value)" -ne $wantS) { $changes.Add("SIT_WEBAPP_ALWAYSON $($ev.value) -> $wantS"); $ev | Add-Member -NotePropertyName value -NotePropertyValue $wantS -Force; $tplChange = $true }
    }
    # every tag as read, its value untouched (only ours is compared)
    $tags = [ordered]@{}
    if ($App.tags -is [System.Collections.IDictionary]) { foreach ($k in $App.tags.Keys) { $tags["$k"] = $App.tags[$k] } }
    elseif ($App.tags) { foreach ($p in $App.tags.PSObject.Properties) { $tags[$p.Name] = $p.Value } }
    $tagChange = $false
    if ("$($tags[$script:SitWebAppAlwaysOnTag])" -ne $wantS) { $changes.Add("tag $($script:SitWebAppAlwaysOnTag) -> $wantS"); $tags[$script:SitWebAppAlwaysOnTag] = $wantS; $tagChange = $true }
    if (-not $tplChange -and -not $tagChange) { return $null }
    $body = [ordered]@{}
    if ($tagChange) { $body.tags = $tags }
    if ($tplChange) {
        foreach ($x in (@($tpl.containers) + @($tpl.initContainers))) {
            if (-not $x) { continue }
            if ($x.PSObject.Properties['imageType'] -and ("$($x.imageType)" -in '', 'ContainerImage')) { $x.PSObject.Properties.Remove('imageType') }
            if ($x.PSObject.Properties['resources'] -and $x.resources -and $x.resources.PSObject.Properties['ephemeralStorage']) { $x.resources.PSObject.Properties.Remove('ephemeralStorage') }
        }
        if ($tpl.PSObject.Properties['revisionSuffix']) { $tpl.PSObject.Properties.Remove('revisionSuffix') }
        $body.properties = [ordered]@{ template = $tpl }
    }
    [pscustomobject]@{ Body = (ConvertTo-Json -InputObject $body -Depth 60 -Compress); Template = $tplChange; Tags = $tagChange; From = $have; To = $want; Changes = $changes.ToArray() }
}

function Test-SitWebAppAlwaysOnApplied {
    <# Pure. The read-back: what of -AlwaysOn the web app as read (-App) does NOT show - min replicas, the tag
       invardia-webapp-alwayson, the portal's SIT_WEBAPP_ALWAYSON. Empty = applied. #>
    param($App, [Parameter(Mandatory)][bool]$AlwaysOn)
    if (-not $App -or -not $App.properties -or -not $App.properties.template) { return @('the web app could not be read back') }
    $want = if ($AlwaysOn) { 1 } else { 0 }; $wantS = if ($AlwaysOn) { 'true' } else { 'false' }
    $d = [System.Collections.Generic.List[string]]::new()
    $sc = $App.properties.template.scale
    $mr = if ($sc -and $null -ne $sc.minReplicas) { [int]$sc.minReplicas } else { 0 }
    if ($mr -ne $want) { $d.Add("min replicas $mr, not $want") }
    $tg = Get-SitAppTag -App $App -Name $script:SitWebAppAlwaysOnTag
    if ($tg -ne $wantS) { $d.Add("tag $($script:SitWebAppAlwaysOnTag) '$tg', not '$wantS'") }
    $c = Get-SitWebContainer $App.properties.template
    $ev = if ($c) { @(@($c.env) | Where-Object { $_ -and "$($_.name)" -eq 'SIT_WEBAPP_ALWAYSON' })[0] }
    if ($c -and "$($ev.value)" -ne $wantS) { $d.Add("SIT_WEBAPP_ALWAYSON '$($ev.value)', not '$wantS'") }
    $d.ToArray()
}

$script:SitWebAppNotGrantedText = 'the update job has no right on the web app yet - run the installer again (or the base deploy) to grant it; until then a change in Settings applies at the next redeploy'

function Test-SitWebAppNotGranted {
    <# Pure (1.2.21 review K1). An ARM answer that means "the updater's right on ca-sit-web is not granted (yet)": HTTP 403 or
       AuthorizationFailed. An install updated through the channel gets the code before the right, which only the installer
       / base deploy grants - that is a state to show, never a failed run. #>
    param([AllowNull()][AllowEmptyString()][string]$Message)
    # 1.2.21 review F2 (a): EXACTLY the ARM code AuthorizationFailed (a whole word: never LinkedAuthorizationFailed), or a
    # plain 403 that names no other ARM code. LinkedAuthorizationFailed, RequestDisallowedByPolicy or any other code is a
    # real error (ERROR with its code) - never "run the installer again".
    $m = "$Message"
    if ($m -cmatch '\bAuthorizationFailed\b') { return $true }
    if ($m -notmatch '\bHTTP 403\b') { return $false }
    $codes = @([regex]::Matches($m, '"code"\s*:\s*"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    if ($codes.Count) { return $false }   # a 403 with a code of its own (not AuthorizationFailed, checked above)
    $m -cnotmatch '\b(RequestDisallowedByPolicy|[A-Z][a-z]+(?:[A-Z][a-z]+)*(?:Failed|Disallowed|Denied)[A-Za-z]*)\b'   # a bare ARM code in the text
}

function Get-SitWebAppLiveFact {
    <# Pure (1.2.21 review F2 M1). What ca-sit-web RUNS, from an ARM read of the app (-App): { minReplicas; tag } - min
       replicas as read (a missing value = 0, ARM's default) and the tag invardia-webapp-alwayson. $null without a read. #>
    param($App)
    if (-not $App -or -not $App.properties -or -not $App.properties.template) { return $null }
    $sc = $App.properties.template.scale
    [ordered]@{ minReplicas = $(if ($sc -and $null -ne $sc.minReplicas) { [int]$sc.minReplicas } else { 0 }); tag = (Get-SitAppTag -App $App -Name $script:SitWebAppAlwaysOnTag) }
}

function Get-SitSettingCorrelation {
    <# Pure (AUDIT-1.1, 1.2.21 review K3). The ONE correlation id of a portal setting's save: setting|<Name>|<SetUtc to the
       second>Z. The portal writes it on its setting.update row (web/src/AuditLog.cs SettingCorrelation, the stored row's
       SetUtc read back); the updater puts the same id on the webapp.apply row it writes for that save - both from the stored
       row, never a clock of their own. -At: the row's SetUtc (a datetime, or 'yyyy-MM-ddTHH:mm:ss' text). '' without one. #>
    param([Parameter(Mandatory)][string]$Name, $At)
    if ($null -eq $At -or "$At" -eq '') { return '' }
    $s = if ($At -is [datetime]) { $At.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) } else { "$At".Trim() }
    if ($s -notmatch '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})') { return '' }
    "setting|$Name|$($Matches[1])Z"
}

function New-SitWebAppState {
    <# Pure (1.2.21 review K1 + K2). What the updater records in releases/webapp-state.json after every run (non-secret: the
       portal's availability card and the watcher's heartbeat read it; the releases container the portal already reads):
       { state = none | keep | applied | failed | not-granted; alwaysOn (what is applied, for applied / keep); source;
       message (a plain sentence for the card); atUtc }. #>
    # 1.2.21 review F2 M1 (PIM's ConvertTo-PimWebAppSizingFact, "the last fact stays"): liveMinReplicas / liveTag /
    # liveAtUtc = what ca-sit-web RUNS as this run READ it (or read it back) - in every state that had a read; a run without
    # one (not-granted, a failed read, no app) keeps the fact of -Previous (the file as it was), never a guess.
    param([Parameter(Mandatory)]$Result, [datetime]$NowUtc = [datetime]::UtcNow, $Previous)
    $msg = switch ("$($Result.Action)") {
        'not-granted' { $script:SitWebAppNotGrantedText }
        'failed' { 'the last apply did not succeed - the update job tries again on its next run' }
        default { '' }
    }
    $at = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $s = [ordered]@{ state = "$($Result.Action)"; alwaysOn = $(if ("$($Result.Action)" -in 'applied', 'keep') { [bool]$Result.Value } else { $null })
        source = "$($Result.Source)"; message = $msg; atUtc = $at; liveMinReplicas = $null; liveTag = $null; liveAtUtc = $null }
    $live = if ($Result.PSObject.Properties['Live']) { $Result.Live } else { $null }
    if ($live -and $null -ne $live.minReplicas) { $s.liveMinReplicas = [int]$live.minReplicas; $s.liveTag = "$($live.tag)"; $s.liveAtUtc = $at }
    elseif ($Previous -and "$($Previous.liveMinReplicas)" -match '^\d+$') {
        $s.liveMinReplicas = [int]$Previous.liveMinReplicas; $s.liveTag = "$($Previous.liveTag)"
        # ConvertFrom-Json reads the ISO text as a DateTime: written back in the same ISO UTC form
        $s.liveAtUtc = if ($Previous.liveAtUtc -is [datetime]) { $Previous.liveAtUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } else { "$($Previous.liveAtUtc)" }
    }
    $s
}

function Resolve-SitLiveSizing {
    <# Pure (WEBAPP-ONDEMAND-1 point 4, 1.2.21 review K). The heartbeat's Sizing block with what the web app RUNS:
       -Sizing = the block the last deploy set (SIT_SIZING, a hashtable; $null = none). webAppAlwaysOn and the ca-sit-web
       item's minReplicas follow the updater's LIVE read (-Applied: releases/webapp-state.json, its liveMinReplicas - recorded
       in every state that had a read, the last fact kept otherwise), else the deploy's values stay. -Setting (the sit.settings choice) is a wish and never
       decides. Nothing else changes. No block = $null (left out, never guessed). #>
    param($Sizing, [AllowNull()][AllowEmptyString()][string]$Setting = '', $Applied)
    # 1.2.21 review K round 2 + Invardia 2026-12-05: the heartbeat reports what is RUNNING, never the wish. F2 M1: the
    # updater's LIVE read (liveMinReplicas, recorded in every state that had a read; the last fact stays) decides both
    # webAppAlwaysOn (min replicas >= 1) and the ca-sit-web item's minReplicas (as read). No live read yet = the deploy's
    # values stay. -Setting is accepted but never decides.
    $hasLive = $Applied -and "$($Applied.liveMinReplicas)" -match '^\d+$'
    if (-not $Sizing) { return $null }
    $b = [ordered]@{}; foreach ($k in $Sizing.Keys) { $b[$k] = $Sizing[$k] }
    if (-not $hasLive) { return $b }
    $min = [int]"$($Applied.liveMinReplicas)"
    $b.webAppAlwaysOn = $min -ge 1
    $b.items = @(foreach ($i in @($b.items)) {
        if ($i -and "$($i.name)" -eq 'ca-sit-web' -and "$($i.kind)" -eq 'app') { $c = [ordered]@{}; foreach ($k in $i.Keys) { $c[$k] = $i[$k] }; $c.minReplicas = $min; $c } else { $i }
    })
    $b
}
$script:SitPortalPingOnDemandHours = 24   # WEBAPP-ONDEMAND-WAKE (1.2.49): an on-demand portal is woken at most once a day

function Test-SitPortalPingDue {
    <# Pure (WEBAPP-ONDEMAND-WAKE, 1.2.49; owner 2026-12-13 "i feel that the automatic stop of web app is not working").
       Whether the watcher may call the portal's address THIS cycle for its "Portal deployed" setup step. An HTTP request
       is traffic: the watcher's call every 5 minutes kept every on-demand ca-sit-web at one replica (cooldown 300 s), so it
       never scaled to 0. -Applied: releases/webapp-state.json (the updater's live read, liveMinReplicas). -LastUtc: when the
       watcher last called the portal ($null = never). 24x7 (liveMinReplicas >= 1): every cycle - the app runs anyway.
       On demand or not known yet (no live read: the default is on demand): at most once per $SitPortalPingOnDemandHours;
       after a failed call (-LastOk $false) once an hour, so a broken portal is seen again soon. Between calls the setup
       step shows the last answer, so a portal that breaks after a good daily call shows 'ok' until the next call. #>
    [CmdletBinding()]
    param($Applied, $LastUtc, $LastOk, [datetime]$NowUtc = [datetime]::UtcNow)
    if ($Applied -and "$($Applied.liveMinReplicas)" -match '^\d+$' -and [int]"$($Applied.liveMinReplicas)" -ge 1) { return $true }
    if ($null -eq $LastUtc -or "$LastUtc" -eq '') { return $true }
    $last = if ($LastUtc -is [datetime]) { $LastUtc.ToUniversalTime() } else { try { ([datetimeoffset]::Parse("$LastUtc", [cultureinfo]::InvariantCulture)).UtcDateTime } catch { return $true } }
    ($NowUtc.ToUniversalTime() - $last).TotalHours -ge $(if ($LastOk -is [bool] -and -not $LastOk) { 1 } else { $script:SitPortalPingOnDemandHours })
}

function New-SitWebAppApplyAudit {
    <# Pure (AUDIT-1.1, 1.2.21 review K3). The -Audit 'More' of a webapp.apply row: Target webapp|<name>, After { alwaysOn,
       source }. When the value applied is a PERSON's choice (the portal setting, -SetBy a sign-in address): Actor = that
       person, After.setting / setBy, and CorrelationId = the setting.update row's id when known (the updater's Audit then
       records appliedBy = the job). The install's first value ("install (first value)"), the tag and the default name no
       person: the job stays the actor. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Apply, [AllowNull()][AllowEmptyString()][string]$SetBy = '', [AllowNull()][AllowEmptyString()][string]$Correlation = '',
          [ValidateSet('ok', 'error', 'refused')][string]$Outcome = 'ok', [AllowNull()][AllowEmptyString()][string]$ErrorText = '')
    # AUDIT-1.1 / 1.2 (1.2.21 review F2 M2): a PATCH that was sent and did not read back clean is Outcome error, a PATCH
    # ARM refused is Outcome refused (a 4xx) or error (5xx / no answer) - with the error text; only a clean read-back is ok
    $m = @{ Target = "webapp|$Name"; After = @{ alwaysOn = $Apply.Value; source = "$($Apply.Source)" } }
    if ($Outcome -ne 'ok') { $m.Outcome = $Outcome; if ("$ErrorText".Trim()) { $m.ErrorText = "$ErrorText".Trim() } }
    if ("$($Apply.Source)" -eq 'the portal setting' -and "$SetBy".Trim() -match '^[^@\s]+@[^@\s]+$') {
        $m.Actor = "$SetBy".Trim()
        $m.After.setting = 'WebAppAlwaysOn'; $m.After.setBy = "$SetBy".Trim()
        if ("$Correlation".Trim()) { $m.CorrelationId = "$Correlation".Trim() }
    }
    $m
}

function Invoke-SitWebAppAlwaysOn {
    <# Every updater run (WEBAPP-ALWAYSON-APPLY-1): reads the web app (-AppId, its ARM id), decides with
       Resolve-SitWebAppAlwaysOnApply (-Setting = the sit.settings row's value, '' when there is none), and when something
       differs sends ONE PATCH (New-SitWebAppAlwaysOnPatch), waits for the app's provisioning (up to -WaitSeconds) and
       reads it back (Test-SitWebAppAlwaysOnApplied). A change applied is audited: action webapp.apply (framework AUDIT-1; -Audit { param($Action, $Details, $More) }).
       AUDIT-1.1 (1.2.21 review K3): a change that applies a PERSON's choice (the portal setting, -SetBy = the row's SetBy, a
       sign-in address) names that person as the Actor, the job as appliedBy, and carries -Correlation (the setting.update
       row's id, Get-SitSettingCorrelation); the tag or the default stays the job's own change.
       Returns { Action = none | keep | applied | failed | not-granted; Value; Source; Lines }. Never throws: a failure is
       Action failed with its reason, and the next run tries again. A 403 / AuthorizationFailed on the read or the PATCH is
       Action not-granted (1.2.21 review K1): the updater's right is not granted yet - a warning, never a failed run. #>
    param([Parameter(Mandatory)][string]$AppId, [AllowNull()][AllowEmptyString()][string]$Setting = '', [hashtable]$Auth = @{ Kind = 'Auto' }, [scriptblock]$Audit,
          [AllowNull()][AllowEmptyString()][string]$SetBy = '', [AllowNull()][AllowEmptyString()][string]$Correlation = '',
          [int]$WaitSeconds = 180, [int]$PollSeconds = 10)
    $lines = [System.Collections.Generic.List[string]]::new()
    $uri = "https://management.azure.com$AppId`?api-version=$($script:SitWebAppArmApi)"
    $name = ($AppId -split '/')[-1]
    # Live (1.2.21 review F2 M1): what the app RUNS as this run last read it (Get-SitWebAppLiveFact) - in every result that
    # has a read; $null for not-granted, a failed read and no app (the recorded fact then stays, New-SitWebAppState)
    $ret = { param($a, $r, $live) [pscustomobject]@{ Action = $a; Value = $(if ($r) { $r.Value }); Source = $(if ($r) { $r.Source }); Live = $live; Lines = $lines.ToArray() } }
    $notGranted = { param($r, $live) $lines.Add("web app: $($script:SitWebAppNotGrantedText)"); & $ret 'not-granted' $r $live }
    # AUDIT-1.1 / 1.2 (F2 M2): a PATCH that was sent is always audited - ok after a clean read-back, else error / refused
    $writeRow = { param($msg, $outcome, $err)
        if (-not $Audit) { return }
        try { & $Audit 'webapp.apply' $msg (New-SitWebAppApplyAudit -Name $name -Apply $r -SetBy $SetBy -Correlation $Correlation -Outcome $outcome -ErrorText $err) }
        catch { $lines.Add("web app: the audit row was not written ($(("$($_.Exception.Message)" -split "`n")[0]))") } }
    $r = $null; $app = $null
    try {
        $denied = $false
        $app = try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { $null } elseif (Test-SitWebAppNotGranted "$_") { $denied = $true; $null } else { throw } }
        if ($denied) { return (& $notGranted $null $null) }
        if (-not $app) { $lines.Add("web app: no $name in this install - nothing to apply"); return (& $ret 'none' $null $null) }
        $r = Resolve-SitWebAppAlwaysOnApply -Setting $Setting -Tag (Get-SitAppTag -App $app -Name $script:SitWebAppAlwaysOnTag)
        $what = if ($r.Value) { '24x7 (min 1 replica)' } else { 'on demand (min 0 replicas)' }
        $p = New-SitWebAppAlwaysOnPatch -App $app -AlwaysOn $r.Value
        if (-not $p) { $lines.Add("web app: $name runs $what, as chosen ($($r.Source)) - nothing to change"); return (& $ret 'keep' $r (Get-SitWebAppLiveFact $app)) }
        try { Invoke-SitRest -Method PATCH -Uri $uri -Body $p.Body -Auth $Auth | Out-Null }
        catch {
            $em = ("$($_.Exception.Message)" -split "`n")[0]
            # the PATCH was refused: the app still runs what was read before it
            $how = if ($em -match '\bHTTP 4\d\d\b') { 'refused' } else { 'error' }
            & $writeRow "$name was NOT set to $what, from $($r.Source): the change was $(if ($how -eq 'refused') { 'refused' } else { 'not made' })" $how $em
            if (Test-SitWebAppNotGranted $em) { return (& $notGranted $r (Get-SitWebAppLiveFact $app)) }
            $lines.Add("web app: $name was NOT set to $what ($em) - the next run tries again"); return (& $ret 'failed' $r (Get-SitWebAppLiveFact $app))
        }
        # the new revision provisioned, then the app read back
        $now = $null; $state = ''
        $deadline = [datetime]::UtcNow.AddSeconds([math]::Max(0, $WaitSeconds))
        do {
            try { $now = Invoke-SitRest -Uri $uri -Auth $Auth; $state = "$($now.properties.provisioningState)" } catch { $state = '' }
            if ($state -in 'Succeeded', 'Failed', 'Canceled') { break }
            if ($PollSeconds -gt 0) { Start-Sleep -Seconds $PollSeconds }
        } while ([datetime]::UtcNow -lt $deadline)
        $diff = @(Test-SitWebAppAlwaysOnApplied -App $now -AlwaysOn $r.Value)
        # what runs now: the read-back when there was one (a PATCH may have landed although provisioning outlasted the
        # wait), else nothing new - the recorded fact stays (F2 M1)
        $liveNow = Get-SitWebAppLiveFact $now
        if ($diff.Count -or $state -ne 'Succeeded') {
            $why = if ($diff.Count) { $diff -join '; ' } else { "provisioning $(if ($state) { $state } else { 'not finished' })" }
            $lines.Add("web app: $name was set to $what, but the read-back differs ($why) - the next run tries again")
            & $writeRow "$name was set to $what ($($p.Changes -join ', ')), from $($r.Source); the read-back differs" 'error' $why
            return (& $ret 'failed' $r $liveNow)
        }
        $msg = "$name set to $what ($($p.Changes -join ', ')), from $($r.Source); read back"
        $lines.Add("web app: $msg")
        & $writeRow $msg 'ok' ''
        & $ret 'applied' $r $liveNow
    } catch {
        $lines.Add("web app: $name could not be checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again")
        # a failed READ: no live fact; a failure after the read keeps what was read
        & $ret 'failed' $r $(if ($app) { Get-SitWebAppLiveFact $app } else { $null })
    }
}

# ---- the web app's sign-in layer for the heartbeat (framework HEARTBEAT-FIELDS SignIn, SEC-12; 1.2.33) --------------------
# Read from the RUNNING ca-sit-web, never from a config file: a container named signin-front -> 'signin-front' + its image
# tag's version; else ARM authConfigs/current with platform.enabled AND an enabled identity provider (ScheduleIT's
# Microsoft built-in sign-in, Deploy-SitWeb step 4) -> 'easyauth'; else 'none' (an open web app is reported, never left
# out). The watcher holds no ARM read, so the UPDATER reads it (its one right on the app, Container Apps Contributor on
# ca-sit-web, already covers both GETs - no new right) and records releases/signin-state.json; the watcher sends it while
# the record is at most 48 h old (ConvertTo-SitHeartbeatSignIn).
$script:SitSignInStateBlob = 'signin-state.json'
$script:SitAuthConfigArmApi = '2024-10-02-preview'   # the version Deploy-SitWeb writes and reads authConfigs/current at
$script:SitSignInMaxAgeHours = 48

function Get-SitSignInLayer {
    <# Pure. The sign-in layer of the web app as read: -App (the container app, ARM shape) and -AuthConfig (its
       authConfigs/current; $null = none configured, a 404). Returns [ordered]@{ layer; version } - version only for
       signin-front: the image tag up to its first '-' (signin-front:1.2.1-src-<hash> -> 1.2.1), $null when the tag has no
       usable version. $null without an app (nothing to report). #>
    param($App, $AuthConfig)
    if (-not $App -or -not $App.properties) { return $null }
    $front = @(@($App.properties.template.containers) + @($App.properties.template.initContainers) | Where-Object { $_ -and "$($_.name)" -eq 'signin-front' })[0]
    if ($front) {
        $img = ("$($front.image)" -split '@')[0]
        $tag = if ($img -match ':([^:/]+)$') { $Matches[1] } else { '' }
        $ver = ($tag -split '-')[0]
        return [ordered]@{ layer = 'signin-front'; version = $(if ($ver -match '^[0-9A-Za-z.+]{1,50}$' -and $ver -match '\d') { $ver } else { $null }) }
    }
    $p = if ($AuthConfig) { $AuthConfig.properties } else { $null }
    $on = [bool]($p -and $p.platform -and $p.platform.enabled -eq $true)
    $prov = $false
    if ($on -and $p.identityProviders) {
        foreach ($ip in @($p.identityProviders.PSObject.Properties)) {
            $v = $ip.Value
            if ($v -and $v -isnot [string] -and $v.PSObject.Properties['registration'] -and $v.registration -and $v.enabled -ne $false) { $prov = $true }
        }
    }
    [ordered]@{ layer = $(if ($on -and $prov) { 'easyauth' } else { 'none' }); version = $null }
}

function Read-SitSignInState {
    <# Every updater run: reads ca-sit-web (-AppId, its ARM id) and its authConfigs/current, and returns { Record; Line;
       Level }. Record = what goes to releases/signin-state.json: { layer; version; app; checkedUtc } - layer $null when the
       install has no web app (the watcher then leaves SignIn out). Record $null = nothing to write (the read failed or the
       right is not granted yet): the last record stays and ages out after 48 h at the watcher - never a guess. Never throws. #>
    param([Parameter(Mandatory)][string]$AppId, [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow)
    $name = ($AppId -split '/')[-1]
    $at = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    # ENDPOINTS (framework §8.9, 1.2.48): the SAME read gives the portal's address (Get-SitWebEndpointUrl) and the resource group
    # (from the app's id) - the heartbeat's endpoints[] / resourceGroup (ConvertTo-SitHeartbeatEndpoints); no new right
    $rg = if ($AppId -match '/resourceGroups/([^/]+)/') { $Matches[1] } else { $null }
    $rec = { param($l, $v, $u) [ordered]@{ layer = $l; version = $v; app = $name; checkedUtc = $at; portalUrl = $u; resourceGroup = $rg } }
    try {
        $app = try { Invoke-SitRest -Uri "https://management.azure.com$AppId`?api-version=$($script:SitWebAppArmApi)" -Auth $Auth } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { $null } else { throw } }
        if (-not $app) { return [pscustomobject]@{ Record = (& $rec $null $null $null); Line = "sign-in layer: no $name in this install - SignIn is left out of the heartbeat"; Level = 'INFO' } }
        $ac = try { Invoke-SitRest -Uri "https://management.azure.com$AppId/authConfigs/current?api-version=$($script:SitAuthConfigArmApi)" -Auth $Auth } catch { if ("$_" -match 'HTTP 404|NotFound') { $null } else { throw } }
        $s = Get-SitSignInLayer -App $app -AuthConfig $ac
        [pscustomobject]@{ Record = (& $rec $s.layer $s.version (Get-SitWebEndpointUrl -App $app)); Line = "sign-in layer: $name reads $($s.layer)$(if ($s.version) { " $($s.version)" })$(if ($s.layer -eq 'none') { ' - the web app has NO sign-in layer (open)' })"; Level = $(if ($s.layer -eq 'none') { 'WARN' } else { 'INFO' }) }
    } catch {
        $em = ("$($_.Exception.Message)" -split "`n")[0]
        $why = if (Test-SitWebAppNotGranted $em) { $script:SitWebAppNotGrantedText } else { $em }
        [pscustomobject]@{ Record = $null; Line = "sign-in layer: $name could not be read ($why) - the last record stays (left out of the heartbeat after 48 h)"; Level = 'WARN' }
    }
}

function ConvertTo-SitHeartbeatSignIn {
    <# Pure. The heartbeat's SignIn block from releases/signin-state.json as the updater recorded it (-Record, parsed JSON),
       in exactly Invardia's validator shape (heartbeatstate.ts SIGNIN_STATE_CONTRACT): { layer signin-front | easyauth |
       none; version (signin-front only, ^[0-9A-Za-z.+-]{1,50}$) }. $null (SignIn left out) when there is no record, no
       layer (no web app), a layer outside the closed list, or a record older than 48 h or without its time. #>
    param($Record, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $Record) { return $null }
    $layer = "$($Record.layer)"
    if ($layer -cnotin 'signin-front', 'easyauth', 'none') { return $null }
    $c = $Record.checkedUtc
    $t = $null
    if ($c -is [datetime]) { $t = $c.ToUniversalTime() }
    elseif ("$c" -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$') {
        $x = [datetime]::MinValue
        if ([datetime]::TryParse("$c", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$x)) { $t = $x }
    }
    if (-not $t) { return $null }
    $age = ($NowUtc.ToUniversalTime() - $t).TotalHours
    if ($age -gt $script:SitSignInMaxAgeHours -or $age -lt -1) { return $null }
    $o = [ordered]@{ layer = $layer }
    if ($layer -eq 'signin-front' -and "$($Record.version)" -match '^[0-9A-Za-z.+-]{1,50}$') { $o.version = "$($Record.version)" }
    $o
}

# ---- ENDPOINTS (framework §8.9, owner 2026-10-09; customer-visible since owner 2026-12-11 via Invardia: "they need a button
# for the urls") - the heartbeat and the setup report carry endpoints [{ kind webapp, url, label ScheduleIT }] + resourceGroup.
# The address is read from the RUNNING ca-sit-web (a bound custom domain, else its ingress fqdn) by the updater with the right
# it already holds on the app (Read-SitSignInState, releases/signin-state.json portalUrl / resourceGroup); the deploy's own
# read of the same app (SIT_PORTAL_URL, SIT_RESOURCE_GROUP) is the fallback until the updater has read it. https only, no
# path, no query, never a secret.
$script:SitEndpointHostRx = '^(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
function Get-SitWebEndpointUrl {
    <# Pure. The portal's https address from the container app as ARM returns it (-App): a bound custom domain (bindingType
       not Disabled) first, else ingress.fqdn - 'https://<host>' (lower case, no path, no query); $null when there is no
       usable host name. #>
    param($App)
    if (-not $App -or -not $App.properties -or -not $App.properties.configuration -or -not $App.properties.configuration.ingress) { return $null }
    $ing = $App.properties.configuration.ingress
    $hosts = @(@(@($ing.customDomains) | Where-Object { $_ -and "$($_.name)".Trim() -and "$($_.bindingType)" -ne 'Disabled' } | ForEach-Object { "$($_.name)".Trim() }) + @("$($ing.fqdn)".Trim()))
    foreach ($h in $hosts) { $h = $h.ToLowerInvariant().TrimEnd('.'); if ($h -match $script:SitEndpointHostRx) { return "https://$h" } }
    $null
}
function ConvertTo-SitEndpointUrl {
    <# Pure. A URL as Invardia stores it (§8.9: https only, no query string, no secrets): 'https://<host>' with an optional
       plain path; $null for anything else (http, a query, a fragment, user info, a port-less garbage host). #>
    param([AllowEmptyString()][AllowNull()][string]$Url)
    $u = "$Url".Trim()
    if ($u -notmatch '^https://([^/?#@:\s]+)(/[A-Za-z0-9._~/-]*)?$') { return $null }
    $h = $Matches[1].ToLowerInvariant().TrimEnd('.'); $p = "$($Matches[2])".TrimEnd('/')
    if ($h -notmatch $script:SitEndpointHostRx) { return $null }
    "https://$h$p"
}
function ConvertTo-SitHeartbeatEndpoints {
    <# Pure. The heartbeat's / setup report's ENDPOINTS fields: [ordered]@{ endpoints = @([ordered]@{ kind = 'webapp'; url;
       label = 'ScheduleIT' }); resourceGroup } - each key only when known. From the updater's record (-Record,
       releases/signin-state.json: portalUrl / resourceGroup) while it is at most 48 h old, else the deploy's values
       (-FallbackUrl = SIT_PORTAL_URL, -FallbackResourceGroup = SIT_RESOURCE_GROUP). An empty result = nothing sent. #>
    param($Record, [AllowEmptyString()][string]$FallbackUrl = '', [AllowEmptyString()][string]$FallbackResourceGroup = '', [datetime]$NowUtc = [datetime]::UtcNow)
    $get = { param($o, $k) if (-not $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { $o[$k] } } elseif ($o.PSObject.Properties[$k]) { $o.$k } }
    $fresh = $false
    if ($Record) {
        $t = Get-SitUtcOrNull (& $get $Record 'checkedUtc')
        if ($t) { $age = ($NowUtc.ToUniversalTime() - $t).TotalHours; $fresh = $age -le $script:SitSignInMaxAgeHours -and $age -ge -1 }
    }
    $url = if ($fresh) { ConvertTo-SitEndpointUrl "$(& $get $Record 'portalUrl')" } else { $null }
    if (-not $url) { $url = ConvertTo-SitEndpointUrl $FallbackUrl }
    $rg = if ($fresh) { "$(& $get $Record 'resourceGroup')".Trim() } else { '' }
    if (-not $rg) { $rg = "$FallbackResourceGroup".Trim() }
    $o = [ordered]@{}
    if ($url) { $o.endpoints = @([ordered]@{ kind = 'webapp'; url = $url; label = 'ScheduleIT' }) }
    if ($rg -match '^[A-Za-z0-9._()-]{1,90}$' -and $rg -notmatch '\.$') { $o.resourceGroup = $rg }
    $o
}

# ---- the sign-in's allowed audiences (framework SECURITY-BASELINE-1 v2 point 2, Invardia 11bdd108b + e2f00080c; 1.2.44 lane l44b)
# Built-in sign-in (Easy Auth) validates a bearer against identityProviders.azureActiveDirectory.validation.allowedAudiences.
# The list holds ONLY api://<client id>: the bare client id is an ID token's audience and would let an ID token in as a bearer.
# Exception: an app registration that issues v2 access tokens (api.requestedAccessTokenVersion = 2) - their aud IS the bare
# client id, so it is kept and reported, and the portal refuses any bearer without scp / roles (web/src/TokenCheck.cs
# ApiBearerRefusal). null / 1 = the bare id is removed. Set by setup (deploy/Deploy-SitWeb.ps1 step 4) AND by the updater on
# every run (Invoke-SitWebAudience), both read back. The updater writes it with the right it already holds on the ONE app
# ca-sit-web (Container Apps Contributor, decision 371a80f9: it covers authConfigs/write) and reads the registration with its
# read-only Graph Application.Read.All (decisions ebf4ff4a + eaf4ff4a) - no new right. A 403 = reported drift, never a write.

function Get-SitWebAudiencePlan {
    <# Pure. The allowedAudiences for the app registration -ClientId whose api.requestedAccessTokenVersion is
       -AccessTokenVersion (as Graph returns it: $null, 1 or 2). Returns { Audiences; KeepBare; Version; Line } - Audiences
       $null when the value is none of null / 1 / 2 (nothing is decided: the caller changes nothing and reports it). #>
    param([Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string]$ClientId, [AllowNull()]$AccessTokenVersion)
    $v = if ($null -eq $AccessTokenVersion -or "$AccessTokenVersion" -eq '') { $null } else { "$AccessTokenVersion".Trim() }
    if ($null -eq $v -or $v -eq '1') {
        return [pscustomobject]@{ Audiences = @("api://$ClientId"); KeepBare = $false; Version = $v
            Line = "allowed audiences: api://$ClientId only (the app registration issues v1 access tokens - requestedAccessTokenVersion $(if ($null -eq $v) { 'not set' } else { '1' }); the bare client id is an ID token's audience and is never allowed)" }
    }
    if ($v -eq '2') {
        return [pscustomobject]@{ Audiences = @("api://$ClientId", $ClientId); KeepBare = $true; Version = $v
            Line = "allowed audiences: api://$ClientId AND the bare client id - REPORTED: the app registration issues v2 access tokens (requestedAccessTokenVersion 2), whose audience is the bare client id; the portal refuses every bearer without scp or roles (an ID token carries neither)" }
    }
    [pscustomobject]@{ Audiences = $null; KeepBare = $false; Version = $v
        Line = "allowed audiences: NOT decided - the app registration's requestedAccessTokenVersion is '$v' (neither unset, 1 nor 2); nothing is changed" }
}

function Get-SitWebAudienceDrift {
    <# Pure. What the sign-in config as read (-AuthConfig, authConfigs/current) differs in from -Audiences: a list of
       lines, empty = as wanted. The comparison is a set (order and letter case of a GUID ignored). #>
    param($AuthConfig, [Parameter(Mandatory)][string[]]$Audiences)
    $aad = if ($AuthConfig -and $AuthConfig.properties -and $AuthConfig.properties.identityProviders) { $AuthConfig.properties.identityProviders.azureActiveDirectory } else { $null }
    if (-not $aad) { return @('no Microsoft (Entra) sign-in provider is configured') }
    $have = @(if ($aad.validation -and $aad.validation.allowedAudiences) { @($aad.validation.allowedAudiences) | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Where-Object { $_ } })
    $want = @($Audiences | ForEach-Object { "$_".Trim().ToLowerInvariant() })
    $d = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @($have | Sort-Object -Unique)) { if ($x -notin $want) { $d.Add("allowed audience '$x' is not wanted") } }
    foreach ($x in @($want | Sort-Object -Unique)) { if ($x -notin $have) { $d.Add("allowed audience '$x' is missing") } }
    $d.ToArray()
}

function New-SitWebAudienceAuthBody {
    <# Pure. The authConfigs/current PUT body: the config EXACTLY as read (-AuthConfig; a PUT replaces it whole, and its
       GET carries no secret value - only the setting NAME of the federated credential) with ONLY
       identityProviders.azureActiveDirectory.validation.allowedAudiences set to -Audiences. Throws when the read config has
       no Entra provider with a registration (nothing ScheduleIT set up: the updater never builds a sign-in of its own). #>
    param([Parameter(Mandatory)]$AuthConfig, [Parameter(Mandatory)][string[]]$Audiences)
    $c = ConvertTo-Json -InputObject $AuthConfig -Depth 40 | ConvertFrom-Json -AsHashtable
    $p = $c['properties']
    if (-not $p -or -not $p['identityProviders'] -or -not $p['identityProviders']['azureActiveDirectory'] -or -not $p['identityProviders']['azureActiveDirectory']['registration'] -or -not "$($p['identityProviders']['azureActiveDirectory']['registration']['clientId'])") {
        throw 'the sign-in config has no Microsoft (Entra) provider with a registration - the updater does not set one up (run the installer)'
    }
    $aad = $p['identityProviders']['azureActiveDirectory']
    if (-not $aad['validation']) { $aad['validation'] = @{} }
    $aad['validation']['allowedAudiences'] = @($Audiences)
    @{ properties = $p }
}

function Invoke-SitWebAudience {
    <# Every updater run: reads ca-sit-web's sign-in (-AppId, the app's ARM id; authConfigs/current), its app registration's
       api.requestedAccessTokenVersion (Graph, read only), decides with Get-SitWebAudiencePlan and, only when the read config
       differs, PUTs it back with the allowed audiences alone changed, then reads it back. Audited (webapp.apply). Returns
       { Action = none | keep | applied | failed | not-granted | undecided; Line; Level; KeepBare }. Never throws: a 403 on
       the write is not-granted = the drift is REPORTED (WARN), never a failed run; the next run tries again. #>
    param([Parameter(Mandatory)][string]$AppId, [hashtable]$Auth = @{ Kind = 'Auto' }, [scriptblock]$Audit)
    $name = ($AppId -split '/')[-1]
    $uri = "https://management.azure.com$AppId/authConfigs/current?api-version=$($script:SitAuthConfigArmApi)"
    $out = { param($a, $l, $lv, $kb) [pscustomobject]@{ Action = $a; Line = "sign-in ($name): $l"; Level = $lv; KeepBare = [bool]$kb } }
    $row = { param($msg, $outcome, $before, $after)
        if (-not $Audit) { return }
        try { & $Audit 'webapp.apply' $msg @{ Target = "webapp|$name"; Outcome = $outcome; Before = @{ allowedAudiences = $before }; After = @{ allowedAudiences = $after } } } catch { } }
    try {
        $ac = try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { if ("$_" -match 'HTTP 404|NotFound') { $null } elseif (Test-SitWebAppNotGranted "$_") { return (& $out 'not-granted' "allowed audiences not checked - $($script:SitWebAppNotGrantedText)" 'WARN' $false) } else { throw } }
        $aad = if ($ac -and $ac.properties -and $ac.properties.identityProviders) { $ac.properties.identityProviders.azureActiveDirectory } else { $null }
        $cid = if ($aad -and $aad.registration) { "$($aad.registration.clientId)" } else { '' }
        if ($cid -notmatch '^[0-9a-fA-F-]{36}$') { return (& $out 'none' 'no Microsoft sign-in with a registration on the web app - allowed audiences not checked' 'INFO' $false) }
        $reg = try { Invoke-SitGraph -Path "applications(appId='$cid')?`$select=api" -Auth $Auth } catch {
            return (& $out 'failed' "allowed audiences not checked - the app registration $cid could not be read ($(("$($_.Exception.Message)" -split "`n")[0])); nothing is changed" 'WARN' $false) }
        $atv = if ($reg -and $reg.api) { $reg.api.requestedAccessTokenVersion } else { $null }
        $plan = Get-SitWebAudiencePlan -ClientId $cid -AccessTokenVersion $atv
        if ($null -eq $plan.Audiences) { return (& $out 'undecided' $plan.Line 'WARN' $false) }
        $before = @(if ($aad.validation -and $aad.validation.allowedAudiences) { @($aad.validation.allowedAudiences) })
        $drift = @(Get-SitWebAudienceDrift -AuthConfig $ac -Audiences $plan.Audiences)
        if (-not $drift.Count) { return (& $out 'keep' "$($plan.Line) - as wanted (read)" $(if ($plan.KeepBare) { 'WARN' } else { 'INFO' }) $plan.KeepBare) }
        try { Invoke-SitRest -Method PUT -Uri $uri -Body (New-SitWebAudienceAuthBody -AuthConfig $ac -Audiences $plan.Audiences) -Auth $Auth | Out-Null }
        catch {
            $em = ("$($_.Exception.Message)" -split "`n")[0]
            if (Test-SitWebAppNotGranted $em) { return (& $out 'not-granted' "DRIFT REPORTED, not changed: $($drift -join '; ') - the update job may not write the sign-in config ($em); a redeploy (deploy\Deploy-SitWeb.ps1 / the installer) sets it" 'WARN' $plan.KeepBare) }
            & $row "$name allowed audiences NOT set ($em)" 'error' $before $plan.Audiences
            return (& $out 'failed' "allowed audiences NOT set ($($drift -join '; ')): $em - the next run tries again" 'ERROR' $plan.KeepBare)
        }
        $back = try { Invoke-SitRest -Uri $uri -Auth $Auth } catch { $null }
        $left = @(if ($back) { Get-SitWebAudienceDrift -AuthConfig $back -Audiences $plan.Audiences } else { 'the sign-in config could not be read back' })
        if ($left.Count) {
            & $row "$name allowed audiences sent, but the read-back differs ($($left -join '; '))" 'error' $before $plan.Audiences
            return (& $out 'failed' "allowed audiences sent, but the read-back differs ($($left -join '; ')) - the next run tries again" 'ERROR' $plan.KeepBare)
        }
        & $row "$name allowed audiences set to $($plan.Audiences -join ', ') (was $($before -join ', ')); read back" 'ok' $before $plan.Audiences
        & $out 'applied' "$($plan.Line) - set (was: $($before -join ', ')) and read back" $(if ($plan.KeepBare) { 'WARN' } else { 'OK' }) $plan.KeepBare
    } catch {
        & $out 'failed' "allowed audiences could not be checked ($(("$($_.Exception.Message)" -split "`n")[0])) - the next run tries again" 'ERROR' $false
    }
}

# ---- the web app's restarts for the heartbeat (framework HEARTBEAT-FIELDS WebApp, WEBAPP-HEALTH-SIGNAL-1; 1.2.34) ----------
# Invardia's web app restart control judges ONLY the installs' own telemetry: red at >= 3 restarts or >= 3 failed probes in an
# hour. The UPDATER reads its own ca-sit-web on its 15-minute run through ARM - the active revisions and their replicas'
# containers (restartCount, ready, runningState) - with the right it already holds (Container Apps Contributor on ca-sit-web,
# no new right), and keeps the result in the SAME record as the sign-in layer (releases/signin-state.json, key webApp): the
# watcher holds no ARM read. A restart is a container restartCount that went up between two reads (or on a replica created
# since the last read); its time is the read that saw it (<= 15 min late). A failed probe is a restart named probe-failed or a
# running container older than 5 min that is not ready at a read. A new replica (scale out / on demand) or a new revision is
# not a restart. The watcher sends the block while the read is at most 48 h old (ConvertTo-SitHeartbeatWebApp).
$script:SitWebAppHealthMaxAgeHours = 48
$script:SitWebAppCountMax = 10000   # Invardia WEBAPP_COUNT_MAX
$script:SitWebAppRestartReasons = @('probe-failed', 'oom', 'crash', 'deploy', 'scale', 'unknown')   # Invardia WEBAPP_RESTART_REASONS

function Get-SitUtcOrNull($v) {
    # a stored time (ISO text or a DateTime) as UTC; $null when it is not one
    if ($null -eq $v -or "$v" -eq '') { return $null }
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    $x = [datetime]::MinValue
    if ([datetime]::TryParse("$v", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$x)) { return $x }
    $null
}
function Get-SitRestartReason([string]$Detail) {
    # Pure. A restarted container's state text (ARM runningStateDetails) -> Invardia's closed list
    if ($Detail -match '(?i)OOM|out of memory') { 'oom' }
    elseif ($Detail -match '(?i)probe|liveness|readiness|startup') { 'probe-failed' }
    elseif ($Detail -match '(?i)CrashLoop|Error|exit|Terminated|Back-?off') { 'crash' }
    else { 'unknown' }
}
function Update-SitWebAppHealth {
    <# Pure. The next webApp record from the -Previous one (the record's webApp as stored; $null = first read) and this read's
       -Replicas (ARM replica objects of the ACTIVE revisions, each with a 'revision' property). Returns [ordered]@{ readUtc;
       counts (revision/replica/container -> restartCount, this read); restarts [{ atUtc; n; reason }] of the last 24 h;
       probes [{ atUtc; n }] of the last 24 h; lastRestartUtc; lastRestartReason }. #>
    param($Previous, [object[]]$Replicas = @(), [datetime]$NowUtc = [datetime]::UtcNow)
    $now = $NowUtc.ToUniversalTime(); $at = $now.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $get = { param($o, $k) if ($null -eq $o) { $null } elseif ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { $o[$k] } } elseif ($o.PSObject.Properties[$k]) { $o.$k } }
    $prevRead = Get-SitUtcOrNull (& $get $Previous 'readUtc')
    $prevCounts = @{}
    $pc = & $get $Previous 'counts'
    if ($pc -is [System.Collections.IDictionary]) { foreach ($k in $pc.Keys) { $prevCounts["$k"] = [int]$pc[$k] } }
    elseif ($pc) { foreach ($p in $pc.PSObject.Properties) { $prevCounts[$p.Name] = [int]$p.Value } }
    $keep = { param($list)
        foreach ($e in @($list)) {
            if (-not $e) { continue }
            $t = Get-SitUtcOrNull (& $get $e 'atUtc')
            if ($t -and ($now - $t).TotalHours -le 24 -and ($now - $t).TotalHours -ge -1) { [ordered]@{ atUtc = $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"); n = [int](& $get $e 'n'); reason = "$(& $get $e 'reason')" } }
        } }
    $restarts = [System.Collections.Generic.List[object]]::new(); foreach ($e in @(& $keep (& $get $Previous 'restarts'))) { $restarts.Add($e) }
    $probes = [System.Collections.Generic.List[object]]::new(); foreach ($e in @(& $keep (& $get $Previous 'probes'))) { $probes.Add([ordered]@{ atUtc = $e.atUtc; n = $e.n }) }
    $counts = [ordered]@{}
    $newN = 0; $newReason = $null; $notReady = 0
    foreach ($r in @($Replicas | Where-Object { $_ })) {
        $rp = $r.properties
        $created = Get-SitUtcOrNull $(if ($rp) { $rp.createdTime })
        foreach ($c in @(if ($rp) { $rp.containers })) {
            if (-not $c -or -not "$($c.name)") { continue }
            $key = "$($r.revision)/$($r.name)/$($c.name)"
            $n = [math]::Max(0, [int]$c.restartCount)
            $counts[$key] = $n
            $d = 0
            if ($prevCounts.ContainsKey($key)) { $d = $n - $prevCounts[$key]; if ($d -lt 0) { $d = $n } }   # a reset count: what it says now
            elseif ($prevRead -and $created -and $created -gt $prevRead) { $d = $n }                         # a replica created since the last read
            if ($d -gt 0) { $newN += $d; $why = Get-SitRestartReason "$($c.runningStateDetails) $($c.runningState)"; if (-not $newReason -or $newReason -eq 'unknown') { $newReason = $why } }
            if ($c.PSObject.Properties['ready'] -and $c.ready -eq $false -and "$($c.runningState)" -eq 'Running' -and $created -and ($now - $created).TotalMinutes -ge 5) { $notReady++ }
        }
    }
    $last = Get-SitUtcOrNull (& $get $Previous 'lastRestartUtc'); $lastWhy = "$(& $get $Previous 'lastRestartReason')"
    if ($newN -gt 0) {
        $restarts.Add([ordered]@{ atUtc = $at; n = $newN; reason = $newReason })
        $last = $now; $lastWhy = $newReason
        if ($newReason -eq 'probe-failed') { $notReady += $newN }
    }
    if ($notReady -gt 0) { $probes.Add([ordered]@{ atUtc = $at; n = $notReady }) }
    [ordered]@{ readUtc = $at; counts = $counts; restarts = @($restarts | Select-Object -Last 200); probes = @($probes | Select-Object -Last 200)
        lastRestartUtc = $(if ($last) { $last.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } else { $null }); lastRestartReason = $(if ($last -and $lastWhy -in $script:SitWebAppRestartReasons) { $lastWhy } elseif ($last) { 'unknown' } else { $null }) }
}
function Select-SitSignInRecord {
    <# Pure (1.2.35 review round 1, B 5). The releases/signin-state.json record this updater run writes: the sign-in read as
       read now (-SignIn), else the recorded one (-Previous), else - when only the web-app read succeeded - an EMPTY record
       that carries webApp alone; $null when there is nothing to record. #>
    param($SignIn, $Previous, $WebApp)
    if ($SignIn) { return $SignIn }
    if ($Previous) { return $Previous }
    if ($WebApp) { return [ordered]@{} }
    $null
}
function Read-SitWebAppHealth {
    <# Every updater run: reads ca-sit-web's active revisions and their replicas through ARM (-AppId, its ARM id) and returns
       { Record (Update-SitWebAppHealth, from -Previous); Line; Level }. Record $null = nothing to record: no web app in this
       install, or the read failed / is not granted (the last record stays and ages out at the watcher after 48 h). Never
       throws. #>
    param([Parameter(Mandatory)][string]$AppId, $Previous, [hashtable]$Auth = @{ Kind = 'Auto' }, [datetime]$NowUtc = [datetime]::UtcNow)
    $name = ($AppId -split '/')[-1]
    try {
        $revs = try { @((Invoke-SitRest -Uri "https://management.azure.com$AppId/revisions?api-version=$($script:SitWebAppArmApi)" -Auth $Auth).value) } catch { if ("$_" -match 'HTTP 404|ResourceNotFound') { $null } else { throw } }
        if ($null -eq $revs) { return [pscustomobject]@{ Record = $null; Line = "web app restarts: no $name in this install - WebApp is left out of the heartbeat"; Level = 'INFO' } }
        $reps = foreach ($rv in @($revs | Where-Object { $_ -and $_.properties -and $_.properties.active -eq $true })) {
            foreach ($x in @((Invoke-SitRest -Uri "https://management.azure.com$AppId/revisions/$($rv.name)/replicas?api-version=$($script:SitWebAppArmApi)" -Auth $Auth).value)) {
                if ($x) { $x | Add-Member -NotePropertyName revision -NotePropertyValue "$($rv.name)" -Force -PassThru }
            }
        }
        $rec = Update-SitWebAppHealth -Previous $Previous -Replicas @($reps) -NowUtc $NowUtc
        $hb = ConvertTo-SitHeartbeatWebApp -Record @{ webApp = $rec } -NowUtc $NowUtc
        [pscustomobject]@{ Record = $rec; Line = "web app restarts: $name $($hb.restarts1h) in the last hour, $($hb.restarts24h) in 24 h; failed probes $($hb.probeFailures1h) in the last hour ($(@($reps).Count) replica(s))"
            Level = $(if ($hb.restarts1h -ge 3 -or $hb.probeFailures1h -ge 3) { 'WARN' } else { 'INFO' }) }
    } catch {
        $em = ("$($_.Exception.Message)" -split "`n")[0]
        $why = if (Test-SitWebAppNotGranted $em) { $script:SitWebAppNotGrantedText } else { $em }
        [pscustomobject]@{ Record = $null; Line = "web app restarts: $name could not be read ($why) - the last record stays (left out of the heartbeat after 48 h)"; Level = 'WARN' }
    }
}
function ConvertTo-SitHeartbeatWebApp {
    <# Pure. The heartbeat's WebApp block from releases/signin-state.json (-Record, parsed JSON; its webApp key) in exactly
       Invardia's validator shape (heartbeatstate.ts WEBAPP_STATE_CONTRACT): { restarts1h, restarts24h (>= restarts1h),
       probeFailures1h (whole 0..10000), lastRestartUtc (ISO or null), lastRestartReason (closed list or null), readUtc }.
       The counts are as of the read (readUtc). $null (WebApp left out) when there is no record / no webApp, or the read is
       older than 48 h or has no time. #>
    param($Record, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $Record) { return $null }
    $w = if ($Record -is [System.Collections.IDictionary]) { if ($Record.Contains('webApp')) { $Record['webApp'] } } elseif ($Record.PSObject.Properties['webApp']) { $Record.webApp }
    if (-not $w) { return $null }
    $get = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { $o[$k] } } elseif ($o.PSObject.Properties[$k]) { $o.$k } }
    $read = Get-SitUtcOrNull (& $get $w 'readUtc')
    if (-not $read) { return $null }
    $age = ($NowUtc.ToUniversalTime() - $read).TotalHours
    if ($age -gt $script:SitWebAppHealthMaxAgeHours -or $age -lt -1) { return $null }
    $sum = { param($list, $hours) $s = 0; foreach ($e in @($list)) { if (-not $e) { continue }; $t = Get-SitUtcOrNull (& $get $e 'atUtc'); if ($t -and ($read - $t).TotalHours -le $hours -and ($read - $t).TotalHours -ge 0) { $s += [math]::Max(0, [int](& $get $e 'n')) } }; [math]::Min($script:SitWebAppCountMax, $s) }
    $r1 = & $sum (& $get $w 'restarts') 1; $r24 = & $sum (& $get $w 'restarts') 24; $p1 = & $sum (& $get $w 'probes') 1
    $last = Get-SitUtcOrNull (& $get $w 'lastRestartUtc'); $why = "$(& $get $w 'lastRestartReason')"
    [ordered]@{ restarts1h = [int]$r1; restarts24h = [int][math]::Max($r1, $r24); probeFailures1h = [int]$p1
        lastRestartUtc = $(if ($last) { $last.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") } else { $null })
        lastRestartReason = $(if ($last -and $why -cin $script:SitWebAppRestartReasons) { $why } elseif ($last) { 'unknown' } else { $null })
        readUtc = $read.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
}
