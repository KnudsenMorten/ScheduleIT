# ScheduleIT.Directory.ps1 -- people / groups for the portal's person fields, read by the ENGINE and stored in ScheduleIT's
# SQL (framework PEOPLE-SEARCH-1 §12.4d, owner 2026-12-04 "PIM's way"; 1.2.21). Dot-sourced by ScheduleIT.psm1.
#
# THE RULE: the internet-facing portal (id-sit-web) makes NO Graph call and holds no Graph permission. It searches
# sit.directory_principals (SQL only, web/src/Directory.cs). The ENGINE - caj-sit-commands as id-sit-commands, the
# event-triggered job the portal already wakes on the queue sit-commands - fills it:
#   (a) the SCOPED collect (Invoke-SitDirectoryCollect): only the people ScheduleIT's own rows name - its users (sit.roles),
#       the people in the audit of the last 3 months and every
#       address in the job list - at most every 6 hours; never a whole-directory crawl;
#   (b) the TARGETED lookups (Invoke-SitDirectoryLookupQueue): when the store holds less than a page for a typed name, the
#       portal writes ONE validated request row (sit.directory_lookups) and sends the bare wake-up; this job validates the
#       key AGAIN (Test-SitDirectoryLookupKey) and builds the Graph path ITSELF (Get-SitDirectoryLookupGraphPath).
# THE QUEUE CONTRACT (the same in web/src/Directory.cs): kind user -> key type upn | mail (name@domain, <= 120 characters) |
# id (a GUID) | prefix (2-64 letters, digits, space . _ @ ' & ( ) -); kind group -> id | prefix. A request never carries a
# Graph URL or filter text. Dedupe + rates are in the portal's ONE request batch (DirectorySearch.RequestSql).
# THE RIGHT: id-sit-commands' Graph APPLICATION permission User.ReadBasic.All is a NEW right = an owner decision, PENDING
# (deploy/sit-identity-rights.json, not granted by any deploy). Until it is granted Graph answers 403: a request ends as
# 'notgranted' (the portal says so), the scoped collect stops at its first call, and the people ScheduleIT knows still work.
# Reference: PIM engine/_shared/PIM-DirectoryPrincipals.ps1. No module; every SQL / Graph call takes a seam for the tests.

function Get-SitDirectoryLookupKinds { [ordered]@{ user = @('upn', 'mail', 'id', 'prefix'); group = @('id', 'prefix') } }
function Get-SitDirectoryUserSelect { 'id,displayName,userPrincipalName,mail' }    # the basic profile: what User.ReadBasic.All returns
function Get-SitDirectoryGroupSelect { 'id,displayName,mail' }
function Get-SitDirectoryNotGrantedText { "ScheduleIT may not read the directory yet (the directory read permission is not granted) - the people ScheduleIT knows are shown, and a sign-in address can be typed" }

function Test-SitDirectoryLookupKey {
    <# PURE. THE GATE on the portal's input - the portal checks it before it writes a request, this engine again before it
       reads. @{ ok; kind; keyType; key; reason }; the key normalised (lower-case; a prefix also trimmed). #>
    param([AllowEmptyString()][string]$Kind, [AllowEmptyString()][string]$KeyType, [AllowEmptyString()][string]$Key)
    $o = [ordered]@{ ok = $false; kind = "$Kind".Trim().ToLowerInvariant(); keyType = "$KeyType".Trim().ToLowerInvariant(); key = "$Key".Trim(); reason = '' }
    $kinds = Get-SitDirectoryLookupKinds
    if (-not $kinds.Contains($o.kind)) { $o.reason = "'$($o.kind)' is not a lookup kind (user, group)"; return [pscustomobject]$o }
    if (@($kinds[$o.kind]) -notcontains $o.keyType) { $o.reason = "a $($o.kind) is looked up by $(@($kinds[$o.kind]) -join ', ') - not '$($o.keyType)'"; return [pscustomobject]$o }
    if ($o.key.Length -gt 120) { $o.reason = 'the lookup key is longer than 120 characters'; return [pscustomobject]$o }
    if ($o.key -match '[\x00-\x1F\x7F]') { $o.reason = 'the lookup key carries a control character'; return [pscustomobject]$o }
    switch ($o.keyType) {
        { $_ -in 'upn', 'mail' } {
            if ($o.key -cnotmatch "^[A-Za-z0-9._%+'#!$&*=?^{}|~-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,}$") { $o.reason = "'$($o.key)' is not a name@domain address"; return [pscustomobject]$o }
        }
        'id' {
            if ($o.key -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { $o.reason = "'$($o.key)' is not an object id (GUID)"; return [pscustomobject]$o }
        }
        'prefix' {
            if ($o.key.Length -lt 2 -or $o.key.Length -gt 64) { $o.reason = 'a name search takes 2 to 64 characters'; return [pscustomobject]$o }
            if ($o.key -notmatch "^[\p{L}\p{M}\p{N} ._@'&()-]+$") { $o.reason = "a name search takes letters, digits, spaces and . _ @ ' & ( ) - only"; return [pscustomobject]$o }
        }
    }
    $o.key = $o.key.ToLowerInvariant()   # Graph's startswith / eq ignore case: one request per key, whatever was typed
    $o.ok = $true
    [pscustomobject]$o
}

function Get-SitDirectoryLookupGraphPath {
    <# PURE. The ONE Graph path for a validated key - built here, never taken from a request. String literals quoted for
       OData (a ' doubled), the filter URL-encoded once. #>
    param([Parameter(Mandatory)][object]$Key, [int]$Top = 25)
    $us = Get-SitDirectoryUserSelect; $gs = Get-SitDirectoryGroupSelect
    $lit = { param($s) "'" + ("$s" -replace "'", "''") + "'" }
    $k = "$($Key.key)"
    switch ("$($Key.kind)|$($Key.keyType)") {
        'user|upn'     { return "/users/$([uri]::EscapeDataString($k))?`$select=$us" }
        'user|id'      { return "/users/$k`?`$select=$us" }
        'user|mail'    { $l = & $lit $k; return "/users?`$filter=$([uri]::EscapeDataString("mail eq $l or userPrincipalName eq $l"))&`$select=$us&`$top=5" }
        'user|prefix'  { $l = & $lit $k; return "/users?`$filter=$([uri]::EscapeDataString("startswith(displayName,$l) or startswith(userPrincipalName,$l) or startswith(mail,$l)"))&`$select=$us&`$top=$Top" }
        'group|id'     { return "/groups/$k`?`$select=$gs" }
        'group|prefix' { $l = & $lit $k; return "/groups?`$filter=$([uri]::EscapeDataString("startswith(displayName,$l)"))&`$select=$gs&`$top=$Top" }
    }
    ''
}

function Test-SitDirectoryNotGranted {
    # PURE. Graph's answer when the identity holds no read permission (403 Authorization_RequestDenied / Insufficient privileges).
    param([AllowEmptyString()][string]$Message)
    "$Message" -match '(?i)HTTP 403\b|Authorization_RequestDenied|Insufficient privileges'
}

function ConvertTo-SitDirectoryPrincipalRecord {
    # PURE. A Graph user / group -> the record Save-SitDirectoryPrincipals stores; $null when it has no object id.
    param([Parameter(Mandatory)][ValidateSet('user', 'group')][string]$Kind, $Object, [string]$Source = 'lookup')
    if ($null -eq $Object) { return $null }
    $g = { param($n) if ($Object -is [System.Collections.IDictionary]) { $Object[$n] } elseif ($Object.PSObject.Properties[$n]) { $Object.$n } else { $null } }
    $id = "$(& $g 'id')".Trim().ToLowerInvariant()
    if ($id -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { return $null }
    $cut = { param($v) $s = "$v".Trim(); if ($s.Length -gt 400) { $s.Substring(0, 400) } else { $s } }
    [ordered]@{ k = $Kind; i = $id; n = (& $cut (& $g 'displayName')); u = (& $cut (& $g 'userPrincipalName')).ToLowerInvariant(); m = (& $cut (& $g 'mail')).ToLowerInvariant(); src = $Source }
}

function Save-SitDirectoryPrincipals {
    <# ENGINE. Upsert -Records by Kind + ObjectId (a value the record leaves empty keeps the stored one); another stored user
       under the same UPN is a deleted, re-created account and is dropped. Returns the count. -Exec seam (param($sql, $prm)). #>
    param([object[]]$Records = @(), [scriptblock]$Exec, [hashtable]$Auth = @{ Kind = 'Auto' })
    $recs = @($Records | Where-Object { $_ })
    if (-not $recs.Count) { return 0 }
    if (-not $Exec) { $Exec = { param($sql, $prm) [void](Invoke-SitSql -NonQuery -Auth $Auth -Query $sql -Parameters $prm) } }
    $sql = @'
SET NOCOUNT ON;
MERGE sit.directory_principals AS t
USING (SELECT DISTINCT k, i, n, u, m, src FROM OPENJSON(@j) WITH (k nvarchar(10) '$.k', i nvarchar(64) '$.i', n nvarchar(400) '$.n', u nvarchar(400) '$.u', m nvarchar(400) '$.m', src nvarchar(20) '$.src')
       WHERE k IN (N'user', N'group')) AS x
   ON t.Kind = x.k AND t.ObjectId = x.i
WHEN MATCHED THEN UPDATE SET DisplayName = COALESCE(NULLIF(x.n, N''), t.DisplayName), UserPrincipalName = COALESCE(NULLIF(x.u, N''), t.UserPrincipalName),
     Mail = COALESCE(NULLIF(x.m, N''), t.Mail), Source = x.src, CollectedUtc = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (Kind, ObjectId, DisplayName, UserPrincipalName, Mail, Source) VALUES (x.k, x.i, NULLIF(x.n, N''), NULLIF(x.u, N''), NULLIF(x.m, N''), x.src);
DELETE p FROM sit.directory_principals AS p
  JOIN OPENJSON(@j) WITH (k nvarchar(10) '$.k', i nvarchar(64) '$.i', u nvarchar(400) '$.u') AS x
    ON p.Kind = N'user' AND x.k = N'user' AND x.u IS NOT NULL AND x.u <> N'' AND p.UserPrincipalName = x.u AND p.ObjectId <> x.i;
'@
    $n = 0
    for ($i = 0; $i -lt $recs.Count; $i += 500) {
        $chunk = @($recs[$i..([Math]::Min($i + 499, $recs.Count - 1))])
        & $Exec $sql @{ j = (ConvertTo-Json -InputObject @($chunk) -Compress -Depth 4) }
        $n += $chunk.Count
    }
    $n
}

function Invoke-SitDirectoryLookupQueue {
    <#
      ENGINE (caj-sit-commands). The targeted lookups the portal asked for: the oldest -Max pending requests, each validated
      AGAIN (a row that fails is 'refused', nothing read), read with the path THIS function builds, stored, and marked
      done / notfound / error. Graph's 403 marks it 'notgranted' (the read permission is not granted yet) - and every other
      request of this run too, without another call. A request pending for a day is 'expired'; answered rows older than 7
      days are removed. Seams: -Graph { param($path) }, -Query / -Exec { param($sql, $prm) }.
      Returns @{ processed; found; notFound; errors; refused; notGranted }.
    #>
    param([int]$Max = 40, [scriptblock]$Graph, [scriptblock]$Query, [scriptblock]$Exec, [hashtable]$Auth = @{ Kind = 'Auto' })
    if (-not $Graph) { $Graph = { param($p) Invoke-SitGraph -Path $p -Auth $Auth } }
    if (-not $Query) { $Query = { param($sql, $prm) Invoke-SitSql -Auth $Auth -Query $sql -Parameters $prm } }
    if (-not $Exec) { $Exec = { param($sql, $prm) [void](Invoke-SitSql -NonQuery -Auth $Auth -Query $sql -Parameters $prm) } }
    $out = [ordered]@{ processed = 0; found = 0; notFound = 0; errors = 0; refused = 0; notGranted = 0 }
    & $Exec "UPDATE sit.directory_lookups SET Status = N'expired', DoneUtc = SYSUTCDATETIME() WHERE Status = N'pending' AND RequestedUtc < DATEADD(DAY, -1, SYSUTCDATETIME()); DELETE FROM sit.directory_lookups WHERE Status <> N'pending' AND RequestedUtc < DATEADD(DAY, -7, SYSUTCDATETIME());" @{}
    $rows = @(& $Query 'SELECT TOP (@n) Id, Kind, KeyType, KeyValue FROM sit.directory_lookups WHERE Status = N''pending'' ORDER BY Id' @{ n = [long][Math]::Max(1, [Math]::Min(200, $Max)) })
    $mark = { param($id, $st, $found, $detail) $d = "$detail"; if ($d.Length -gt 400) { $d = $d.Substring(0, 400) }
              & $Exec 'UPDATE sit.directory_lookups SET Status = @s, DoneUtc = SYSUTCDATETIME(), Found = @f, Detail = @d WHERE Id = @id AND Status = N''pending''' @{ id = [long]$id; s = $st; f = [long]$found; d = $d } }
    $denied = $false
    foreach ($r in $rows) {
        if (-not $r) { continue }
        $out.processed++
        $v = Test-SitDirectoryLookupKey -Kind "$($r.Kind)" -KeyType "$($r.KeyType)" -Key "$($r.KeyValue)"
        if (-not $v.ok) { $out.refused++; & $mark $r.Id 'refused' 0 $v.reason; continue }
        if ($denied) { $out.notGranted++; & $mark $r.Id 'notgranted' 0 (Get-SitDirectoryNotGrantedText); continue }
        try {
            $path = Get-SitDirectoryLookupGraphPath -Key $v
            $ans = $null; $missing = $false
            try { $ans = & $Graph $path }
            catch {
                $m = "$($_.Exception.Message)"
                if (Test-SitDirectoryNotGranted $m) { throw }
                if ($m -match '(?i)HTTP 404\b|Request_ResourceNotFound|ResourceNotFound|does not exist') { $missing = $true } else { throw }
            }
            $recs = @()
            if (-not $missing) {
                $items = if ($null -ne $ans -and $ans.PSObject.Properties['value']) { @($ans.value) } else { @($ans) }
                $recs = @($items | Where-Object { $_ } | ForEach-Object { ConvertTo-SitDirectoryPrincipalRecord -Kind $v.kind -Object $_ -Source 'lookup' } | Where-Object { $_ })
            }
            if ($recs.Count) { [void](Save-SitDirectoryPrincipals -Records $recs -Exec $Exec); $out.found++; & $mark $r.Id 'done' $recs.Count '' }
            else { $out.notFound++; & $mark $r.Id 'notfound' 0 '' }
        } catch {
            $m = "$($_.Exception.Message)"
            if (Test-SitDirectoryNotGranted $m) { $denied = $true; $out.notGranted++; & $mark $r.Id 'notgranted' 0 (Get-SitDirectoryNotGrantedText) }
            else { $out.errors++; & $mark $r.Id 'error' 0 (($m -split "`n")[0]) }
        }
    }
    [pscustomobject]$out
}

function Get-SitDirectoryNamedAddresses {
    <# PURE. Every distinct name@domain inside -Texts (ScheduleIT's rows), lower-case, valid as a upn key, at most -Max. #>
    param([AllowEmptyCollection()][string[]]$Texts = @(), [int]$Max = 2000)
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($t in $Texts) {
        foreach ($m in [regex]::Matches("$t", "[A-Za-z0-9._%+'#-]{1,64}@[A-Za-z0-9-]{1,63}(\.[A-Za-z0-9-]{1,63})*\.[A-Za-z]{2,24}")) {
            $a = $m.Value.Trim('.').ToLowerInvariant()
            if ((Test-SitDirectoryLookupKey -Kind 'user' -KeyType 'upn' -Key $a).ok -and $seen.Add($a)) { $out.Add($a); if ($out.Count -ge $Max) { return @($out.ToArray()) } }
        }
    }
    @($out.ToArray())
}

function Invoke-SitDirectoryCollect {
    <#
      ENGINE (caj-sit-commands). The SCOPED collect, never a whole-directory crawl: the addresses ScheduleIT's own rows name
      (sit.roles users, the audit's people of the last 3 months, -JobListText) that are not
      stored or older than 7 days, read from Graph in batches of 15 (userPrincipalName in (...), then mail in (...)), at most
      -MaxResolve per run. Runs when its last run (the row Kind 'collect' in sit.directory_principals - a table the portal can
      only read) is older than 6 hours, or 1 hour after a run Graph refused (not granted); -Force runs it now. Removes stored
      people not refreshed for 30 days. Returns @{ ran; named; resolved; notGranted }.
    #>
    param([AllowEmptyString()][string]$JobListText = '', [int]$MaxResolve = 300, [switch]$Force,
          [scriptblock]$Graph, [scriptblock]$Query, [scriptblock]$Exec, [hashtable]$Auth = @{ Kind = 'Auto' })
    if (-not $Graph) { $Graph = { param($p) Invoke-SitGraph -Path $p -Auth $Auth } }
    if (-not $Query) { $Query = { param($sql, $prm) Invoke-SitSql -Auth $Auth -Query $sql -Parameters $prm } }
    if (-not $Exec) { $Exec = { param($sql, $prm) [void](Invoke-SitSql -NonQuery -Auth $Auth -Query $sql -Parameters $prm) } }
    $out = [ordered]@{ ran = $false; named = 0; resolved = 0; notGranted = $false }
    if (-not $Force) {
        $last = @(& $Query "SELECT Source, DATEDIFF(MINUTE, CollectedUtc, SYSUTCDATETIME()) AS AgeMin FROM sit.directory_principals WHERE Kind = N'collect' AND ObjectId = N'scoped'" @{})[0]
        if ($last) { $due = if ("$($last.Source)" -eq 'notgranted') { 60 } else { 360 }; if ([long]$last.AgeMin -lt $due) { return [pscustomobject]$out } }
    }
    $out.ran = $true
    $since = [datetime]::UtcNow.AddMonths(-3).ToString('yyyyMM')
    $texts = [System.Collections.Generic.List[string]]::new()
    foreach ($r in @(& $Query "SELECT RowKey AS t FROM sit.roles WHERE PartitionKey = N'user' UNION ALL SELECT JSON_VALUE(Doc, '$.Upn') AS t FROM sit.roles WHERE PartitionKey = N'oid' UNION ALL SELECT a.t FROM (SELECT DISTINCT TOP (1000) COALESCE(JSON_VALUE(Doc, '$.Actor'), JSON_VALUE(Doc, '$.Who')) AS t FROM sit.audit WHERE PartitionKey >= @m) AS a" @{ m = $since })) { if ($r -and $r.t) { $texts.Add("$($r.t)") } }
    if ($JobListText) { $texts.Add($JobListText) }
    $named = @(Get-SitDirectoryNamedAddresses -Texts $texts.ToArray())
    $out.named = $named.Count
    $known = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($r in @(& $Query "SELECT LOWER(UserPrincipalName) AS u, LOWER(Mail) AS m FROM sit.directory_principals WHERE Kind = N'user' AND CollectedUtc > DATEADD(DAY, -7, SYSUTCDATETIME())" @{})) {
        if ($r -and $r.u) { [void]$known.Add("$($r.u)") }; if ($r -and $r.m) { [void]$known.Add("$($r.m)") } }
    $todo = @($named | Where-Object { -not $known.Contains($_) } | Select-Object -First $MaxResolve)
    $us = Get-SitDirectoryUserSelect
    $lit = { param($s) "'" + ("$s" -replace "'", "''") + "'" }
    :props foreach ($prop in 'userPrincipalName', 'mail') {
        $left = @($todo | Where-Object { -not $known.Contains($_) })
        for ($i = 0; $i -lt $left.Count; $i += 15) {
            $chunk = @($left[$i..([Math]::Min($i + 14, $left.Count - 1))])
            $f = "$prop in ($((@($chunk | ForEach-Object { & $lit $_ })) -join ','))"
            try {
                $ans = & $Graph "/users?`$filter=$([uri]::EscapeDataString($f))&`$select=$us&`$top=999"
                $items = if ($null -ne $ans -and $ans.PSObject.Properties['value']) { @($ans.value) } else { @($ans) }
                $rr = @($items | Where-Object { $_ } | ForEach-Object { ConvertTo-SitDirectoryPrincipalRecord -Kind 'user' -Object $_ -Source 'collect' } | Where-Object { $_ })
                $out.resolved += Save-SitDirectoryPrincipals -Records $rr -Exec $Exec
                foreach ($x in $rr) { if ($x.u) { [void]$known.Add($x.u) }; if ($x.m) { [void]$known.Add($x.m) } }
            } catch {
                if (Test-SitDirectoryNotGranted "$($_.Exception.Message)") { $out.notGranted = $true; break props }   # one refused call is enough
                Write-Verbose "directory collect ($prop): $($_.Exception.Message)"
            }
        }
    }
    & $Exec "DELETE FROM sit.directory_principals WHERE Kind IN (N'user', N'group') AND CollectedUtc < DATEADD(DAY, -30, SYSUTCDATETIME());" @{}
    # the marker: when the collect ran, and whether Graph refused it (then it is tried again after 1 hour, not 6)
    & $Exec @'
UPDATE sit.directory_principals SET Source = @s, DisplayName = @d, CollectedUtc = SYSUTCDATETIME() WHERE Kind = N'collect' AND ObjectId = N'scoped';
IF @@ROWCOUNT = 0 INSERT sit.directory_principals (Kind, ObjectId, DisplayName, Source) VALUES (N'collect', N'scoped', @d, @s);
'@ @{ s = $(if ($out.notGranted) { 'notgranted' } else { 'collect' }); d = "named $($out.named), resolved $($out.resolved)" }
    [pscustomobject]$out
}
