# ScheduleIT script packages (design approved by the owner 2026-11-27; DESIGN "Script packages"): the manifest, the
# hashes and the validator. Dot-sourced by ScheduleIT.psm1. Pure: reads files, never runs package code, never sends
# anything. Every package is clean pwsh 7 + REST / .NET (owner: "clean on ps7 only so i dont have to support ps
# modules that break and ps51"); function names follow one standard with the vendor prefix Sit (owner: "use Sit").

$script:SitPackageRuleSet = '1.1.0'   # stored on every approval; a new rule set re-checks approved versions
# 1.1.0 (ADMIN-UX-1 phase 4, 2026-12-01): a direct web call (Invoke-RestMethod / Invoke-WebRequest / a .NET web client)
# BLOCKS (S024: it would bypass the dry run and the job's identity); the dry-run switch is never touched (S025). A version
# approved under 1.0.0 is re-checked at run time with ITS rule set, so S024 stays a warning for it and it keeps running.
$script:SitRuleSet11 = [version]'1.1.0'
# the read-only rights profiles a container package may name (owner-approved 2026-12-01; phase 3 builds the runners)
$script:SitPackageProfiles = @('none', 'graph-read', 'intune-read', 'azure-reader', 'mail-send')
# commands with a change verb that change nothing outside the run (no W008 in a dry-run package)
$script:SitDryRunHarmless = '^(Write-(Output|Host|Verbose|Warning|Error|Information|Debug|Progress)|Write-SitLog|Start-Sleep|Join-Path|Split-Path|Add-Member|Import-Module|New-Object|New-TimeSpan|New-Guid|Invoke-SitRest|Invoke-SitGraph|Send-SitMail|Set-SitBlob|Add-SitAppendBlob|Send-SitBlobFile|Test-SitDryRun|Select-Object|Sort-Object|Group-Object|Measure-Object|Compare-Object)$'
$script:SitVendorPrefix = 'Sit'
$script:SitPackageFileTypes = @('.ps1', '.json', '.txt', '.csv', '.md')
$script:SitPackageTypes = @('string', 'int', 'bool', 'list', 'choice', 'enum', 'connection', 'secretRef')
$script:SitChangeVerbs = @('New', 'Set', 'Add', 'Remove', 'Update', 'Enable', 'Disable', 'Clear', 'Reset', 'Rename', 'Move', 'Copy',
    'Start', 'Stop', 'Restart', 'Register', 'Unregister', 'Grant', 'Revoke', 'Install', 'Uninstall', 'Publish', 'Unpublish', 'Send', 'Write',
    'Import', 'Initialize', 'Invoke', 'Lock', 'Unlock', 'Approve', 'Deny', 'Submit', 'Sync', 'Push', 'Save', 'Restore', 'Block', 'Unblock',
    'Protect', 'Unprotect', 'Suspend', 'Resume', 'Close', 'Open', 'Deploy', 'Edit', 'Merge', 'Mount', 'Dismount', 'Join', 'Split', 'Redo', 'Undo')

# PowerShell modules by command family: a command counts when its noun starts with the prefix followed by an upper-case
# letter (Get-MgUser -> Mg; Add-Member is not AD). Shared with tools/Get-SitLegacyReport.ps1.
$script:SitModuleFamilies = [ordered]@{
    'Microsoft.Graph'          = @{ nounPrefix = @('Mg'); retired = $false; to = 'Microsoft Graph REST (Invoke-SitGraph)' }
    'Az'                       = @{ nounPrefix = @('Az'); retired = $false; to = 'Azure Resource Manager REST (Invoke-SitRest)' }
    'ExchangeOnlineManagement' = @{ nounPrefix = @('EXO', 'Mailbox', 'DistributionGroup', 'TransportRule', 'MailContact', 'MailUser', 'UnifiedGroup', 'RecipientPermission', 'InboxRule', 'CalendarProcessing', 'ExchangeOnline'); retired = $false; to = 'Graph where it exists; an Exchange admin task with no REST API stays a legacy job' }
    'PnP.PowerShell'           = @{ nounPrefix = @('PnP'); retired = $false; to = 'Microsoft Graph / SharePoint REST' }
    'MicrosoftTeams'           = @{ nounPrefix = @('Team', 'CsTeam', 'Cs', 'MicrosoftTeams'); retired = $false; to = 'Microsoft Graph REST' }
    'AzureAD'                  = @{ nounPrefix = @('AzureAD'); retired = $true; to = 'Microsoft Graph REST (AzureAD is retired)' }
    'MSOnline'                 = @{ nounPrefix = @('Msol'); retired = $true; to = 'Microsoft Graph REST (MSOnline is retired)' }
    'ActiveDirectory'          = @{ nounPrefix = @('AD'); retired = $false; to = 'LDAP through .NET (System.DirectoryServices) on a domain-joined server' }
    'SqlServer'                = @{ nounPrefix = @('Sqlcmd', 'SqlDatabase', 'SqlInstance'); retired = $false; to = 'Microsoft.Data.SqlClient through .NET' }
    'ImportExcel'              = @{ nounPrefix = @('Excel'); retired = $false; to = 'CSV, or the .xlsx writer in ScheduleIT.Common' }
    'MicrosoftPowerBIMgmt'     = @{ nounPrefix = @('PowerBI'); retired = $false; to = 'Power BI REST' }
}
function Get-SitModuleFamilies { $script:SitModuleFamilies }
function Get-SitModuleFamily([string]$Command) {
    if ($Command -notmatch '^[A-Za-z]+-(.+)$') { return $null }
    $noun = $Matches[1]
    foreach ($m in $script:SitModuleFamilies.Keys) {
        foreach ($p in $script:SitModuleFamilies[$m].nounPrefix) { if ($noun -cmatch "^$([regex]::Escape($p))([A-Z]|$)") { return $m } }
    }
    $null
}

# ---------------------------------------------------------------- manifest
function Get-SitFileSha256([byte[]]$Bytes) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant() }
function Get-SitPackageHash($Manifest) {
    # the package's own hash: SHA-256 of the manifest in a canonical form. The manifest holds every file's hash, so this
    # one hash covers the whole package. Canonical = .NET's own JSON reader (System.Text.Json: strings stay strings, no
    # date conversion on any pwsh version), keys sorted ORDINALLY at every level (never by culture: da-DK sorts 'aa'
    # after 'z'), numbers / true / false / null as written, strings re-encoded one way. $Manifest: the JSON text, or an object.
    $text = if ($Manifest -is [string]) { $Manifest } else { $Manifest | ConvertTo-Json -Depth 64 -Compress }
    $doc = [System.Text.Json.JsonDocument]::Parse($text, [System.Text.Json.JsonDocumentOptions]@{ MaxDepth = 64 })
    try {
        $sb = [Text.StringBuilder]::new()
        $write = $null
        $write = {
            param($e)
            switch ("$($e.ValueKind)") {
                'Object' {
                    $props = @($e.EnumerateObject()); $names = [string[]]@($props | ForEach-Object Name); [Array]::Sort($names, [StringComparer]::Ordinal)
                    # a key twice (also in another case) would collapse to one value here: such a manifest has no hash
                    if ([Linq.Enumerable]::Count([Linq.Enumerable]::Distinct($names, [StringComparer]::OrdinalIgnoreCase)) -ne $names.Count) { throw 'the manifest has a key twice (keys must differ, also in case)' }
                    [void]$sb.Append('{'); $first = $true
                    foreach ($n in $names) { if (-not $first) { [void]$sb.Append(',') }; $first = $false; [void]$sb.Append(('"' + [System.Text.Json.JsonEncodedText]::Encode($n).Value + '"')).Append(':'); & $write ($props | Where-Object { $_.Name -ceq $n } | Select-Object -First 1).Value }
                    [void]$sb.Append('}')
                }
                'Array' { [void]$sb.Append('['); $first = $true; foreach ($x in $e.EnumerateArray()) { if (-not $first) { [void]$sb.Append(',') }; $first = $false; & $write $x }; [void]$sb.Append(']') }
                'String' { [void]$sb.Append(('"' + [System.Text.Json.JsonEncodedText]::Encode($e.GetString()).Value + '"')) }
                default { [void]$sb.Append($e.GetRawText()) }
            }
        }
        & $write $doc.RootElement
        Get-SitFileSha256 ([Text.Encoding]::UTF8.GetBytes($sb.ToString()))
    } finally { $doc.Dispose() }
}
function New-SitFinding([string]$Level, [string]$Rule, [string]$Message, [string]$File = '', [int]$Line = 0) {
    [pscustomobject]@{ Level = $Level; Rule = $Rule; File = $File; Line = $Line; Message = $Message }
}
function Get-SitList($Value) { @($Value | Where-Object { $null -ne $_ }) }   # an absent list is empty, never one $null
function Get-SitManifestProfile($Manifest) {
    # the rights profile a manifest asks for, read STRICTLY - the same rule as the portal (Packages.ManifestProfile) and the
    # approval trigger (50144): only the key 'profile' in exactly that case, and only a string; no key = 'none'.
    # $null = unreadable (a key 'Profile' / 'PROFILE', or a list / object / number): never treated as 'none' (review 1.2.16:
    # PowerShell reads keys without case and turns a one-item list into its item, the portal and SQL did not - a package
    # asking for 'graph-read' could pass as 'none' for single-admin approval and still get the Graph runner).
    if ($null -eq $Manifest) { return 'none' }
    $props = @(([pscustomobject]$Manifest).PSObject.Properties | Where-Object { $_.Name -ieq 'profile' })
    if (-not $props.Count) { return 'none' }
    if ($props.Count -ne 1 -or $props[0].Name -cne 'profile' -or $props[0].Value -isnot [string]) { return $null }
    $props[0].Value
}

function Test-SitPackageManifest($Manifest) {
    # the manifest's schema. Returns findings (block); none = valid.
    $f = [System.Collections.Generic.List[object]]::new()
    $m = [pscustomobject]$Manifest
    $has = { param($n) $null -ne $m.PSObject.Properties[$n] -and $null -ne $m.$n }
    if ("$($m.id)" -notmatch '^[a-z0-9][a-z0-9-]{1,62}$') { $f.Add((New-SitFinding block P001 "id must be 2-63 lower-case letters, digits or dashes (got '$(Get-SitShort $m.id)')" 'sit-package.json')) }
    if ("$($m.version)" -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { $f.Add((New-SitFinding block P001 "version must be major.minor.patch (got '$(Get-SitShort $m.version)')" 'sit-package.json')) }
    if ("$($m.kind)" -notin 'job', 'library') { $f.Add((New-SitFinding block P001 "kind must be 'job' or 'library'" 'sit-package.json')) }
    if ($null -eq (Get-SitManifestProfile $m)) { $f.Add((New-SitFinding block P001 "the rights profile is the key 'profile' (lower case) with one name as text" 'sit-package.json')) }
    if ("$($m.kind)" -eq 'job' -and "$($m.entry)" -notmatch '^[A-Za-z0-9._/-]+\.ps1$') { $f.Add((New-SitFinding block P001 'a job names its entry script (.ps1)' 'sit-package.json')) }
    if ("$($m.kind)" -eq 'library') {
        if (& $has 'entry') { $f.Add((New-SitFinding block P001 'a library has no entry script' 'sit-package.json')) }
        if (& $has 'uses') { $f.Add((New-SitFinding block P001 'a library uses no other library (one level only)' 'sit-package.json')) }
        if (-not (Get-SitList $m.exports).Count) { $f.Add((New-SitFinding block P001 'a library names the functions it exports' 'sit-package.json')) }
    }
    if (-not (Get-SitList $m.files).Count) { $f.Add((New-SitFinding block P001 'the manifest lists its files' 'sit-package.json')) }
    foreach ($x in (Get-SitList $m.files)) {
        if ("$($x.path)" -notmatch '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$' -or "$($x.path)" -match '(^|/)\.\.?(/|$)') { $f.Add((New-SitFinding block P001 "file path '$(Get-SitShort $x.path)' must be relative, inside the package, no '..'" 'sit-package.json')) }
        if ("$($x.sha256)" -notmatch '^[0-9a-f]{64}$') { $f.Add((New-SitFinding block P001 "file '$(Get-SitShort $x.path)' needs its SHA-256 (64 hex)" 'sit-package.json')) }
    }
    $runsOn = (Get-SitList $m.runsOn)
    if (-not $runsOn.Count -or @($runsOn | Where-Object { $_ -notin 'server', 'container' }).Count) { $f.Add((New-SitFinding block P001 "runsOn is 'server' and/or 'container'" 'sit-package.json')) }
    if ("$($m.kind)" -eq 'job') {
        if ('container' -in $runsOn -and "$($m.profile)" -notmatch '^[a-z][a-z0-9-]{1,30}$') { $f.Add((New-SitFinding block P001 'a container job names its rights profile' 'sit-package.json')) }
        $t = $m.limits.timeoutMinutes
        if (-not ($t -is [int] -or $t -is [long]) -or $t -lt 1 -or $t -gt 1440) { $f.Add((New-SitFinding block P001 'limits.timeoutMinutes is required (1-1440)' 'sit-package.json')) }
        if ((& $has 'limits') -and $null -ne $m.limits.concurrency -and "$($m.limits.concurrency)" -notin 'skip', 'queue1') { $f.Add((New-SitFinding block P001 "limits.concurrency is 'skip' or 'queue1'" 'sit-package.json')) }
    }
    foreach ($h in (Get-SitList $m.hostRequires)) { if ("$h" -notmatch '^(domain-joined|tool:[a-z0-9-]+|share:[a-z0-9-]+)$') { $f.Add((New-SitFinding block P001 "hostRequires '$(Get-SitShort $h)' is not a server reach (domain-joined, tool:<name>, share:<name>) - never a module" 'sit-package.json')) } }
    if ((Get-SitList $m.hostRequires).Count -and 'container' -in $runsOn) { $f.Add((New-SitFinding block P001 'a package that needs server reach (hostRequires) cannot run in a container' 'sit-package.json')) }
    # uses is a LIST (the approval's SQL reads it as a JSON array) and a major fits the version rule (0-999999) (review 2026-11-29)
    if ((& $has 'uses') -and $m.uses -isnot [array]) { $f.Add((New-SitFinding block P001 'uses is a list of { library, major } entries' 'sit-package.json')) }
    # at most 20 libraries, each major once (the worker checks every passed version's libraries; review 2026-11-29)
    $ul = @(Get-SitList $m.uses)
    if ($ul.Count -gt 20) { $f.Add((New-SitFinding block P001 'a job uses at most 20 libraries' 'sit-package.json')) }
    if (@($ul | ForEach-Object { "$($_.library)|$($_.major)" } | Group-Object | Where-Object Count -gt 1).Count) { $f.Add((New-SitFinding block P001 'uses names each library major once' 'sit-package.json')) }
    foreach ($u in (Get-SitList $m.uses)) { if ("$($u.library)" -notmatch '^[a-z0-9][a-z0-9-]{1,62}$' -or -not ($u.major -is [int] -or $u.major -is [long]) -or $u.major -lt 0 -or $u.major -gt 999999) { $f.Add((New-SitFinding block P001 "uses entry needs a library id and a major version (0-999999)" 'sit-package.json')) } }
    foreach ($e in (Get-SitList $m.egress)) { if ("$e" -notmatch '^[a-z0-9.-]+\.[a-z]{2,}$') { $f.Add((New-SitFinding block P001 "egress '$(Get-SitShort $e)' must be a host name" 'sit-package.json')) } }
    $seen = @{}
    foreach ($v in (Get-SitList $m.variables)) {
        $n = "$($v.name)"
        if ($n -cnotmatch '^[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)+$|^[A-Z][A-Za-z0-9]*$') { $f.Add((New-SitFinding block N010 "variable '$(Get-SitShort $n)' must be PascalCase, Area.Name (e.g. Mail.SenderAddress)" 'sit-package.json')) }
        if ($seen.ContainsKey($n)) { $f.Add((New-SitFinding block P001 "variable '$(Get-SitShort $n)' is declared twice" 'sit-package.json')) }; $seen[$n] = $true
        # phase 4: an optional description (what the value is for; the portal shows it where the value is set)
        if ($null -ne $v.description -and ($v.description -isnot [string] -or $v.description.Length -gt 300)) { $f.Add((New-SitFinding block P001 "variable '$(Get-SitShort $n)': description is a text of at most 300 characters" 'sit-package.json')) }
        if ($v.shared) { if ($n -notmatch '^Customer\.') { $f.Add((New-SitFinding block P001 "a shared variable is a Customer.* name ('$(Get-SitShort $n)')" 'sit-package.json')) }; continue }
        if ("$($v.type)" -notin $script:SitPackageTypes) { $f.Add((New-SitFinding block P001 "variable '$n' has type '$(Get-SitShort $v.type)' (allowed: $($script:SitPackageTypes -join ', '))" 'sit-package.json')) }
        if ("$($v.type)" -eq 'enum' -and "$($v.enum)" -cnotmatch '^Enum\.[A-Z][A-Za-z0-9]*$') { $f.Add((New-SitFinding block P001 "enum variable '$(Get-SitShort $n)' names its list (Enum.Name)" 'sit-package.json')) }
        if ("$($v.type)" -eq 'choice' -and -not (Get-SitList $v.choices).Count) { $f.Add((New-SitFinding block P001 "choice variable '$(Get-SitShort $n)' lists its choices" 'sit-package.json')) }
        if ("$($v.type)" -eq 'secretRef' -and $null -ne $v.default) { $f.Add((New-SitFinding block P001 "secret variable '$(Get-SitShort $n)' can have no default" 'sit-package.json')) }
    }
    foreach ($x in (Test-SitManifestRunOptions $m)) { $f.Add($x) }
    @($f)
}
function Test-SitManifestRunOptions {
    <#
    .SYNOPSIS
    The phase-4 manifest fields (pure): "parameters" (run options a job copies into its policy.params) and "supportsDryRun".
    .DESCRIPTION
    parameters: at most 20 of { name, values | pattern, description } - the same rules as a job's policy.params, so
    "Create job from this package" can copy them as they are. supportsDryRun: true or false, for a job package only.
    .EXAMPLE
    Test-SitManifestRunOptions ([pscustomobject]@{ kind = 'job'; parameters = @(@{ name = 'Mode'; values = @('Full', 'Delta') }) })
    #>
    param($Manifest)
    $m = [pscustomobject]$Manifest
    $has = { param($n) $null -ne $m.PSObject.Properties[$n] -and $null -ne $m.$n }
    $out = [System.Collections.Generic.List[object]]::new()
    $blk = { param($msg) $out.Add((New-SitFinding block P005 $msg 'sit-package.json')) }
    if (& $has 'supportsDryRun') {
        if ($m.supportsDryRun -isnot [bool]) { & $blk 'supportsDryRun is true or false' }
        elseif ($m.supportsDryRun -and "$($m.kind)" -ne 'job') { & $blk 'only a job package supports a dry run' }
    }
    if (-not (& $has 'parameters')) { return @($out) }
    if ("$($m.kind)" -ne 'job') { & $blk 'only a job package declares run parameters'; return @($out) }
    if ($m.parameters -isnot [array]) { & $blk 'parameters is a list of { name, values | pattern, description }'; return @($out) }
    $pl = @(Get-SitList $m.parameters)
    if ($pl.Count -gt 20) { & $blk 'a package declares at most 20 run parameters' }
    $names = @{}
    $field = { param($o, $k) if ($o -is [System.Collections.IDictionary]) { $o[$k] } elseif ($o.PSObject.Properties[$k]) { $o.PSObject.Properties[$k].Value } }   # JSON object or hashtable
    foreach ($p in $pl) {
        $n = "$(& $field $p 'name')"
        if ($n -cnotmatch '^[A-Za-z][A-Za-z0-9_]{0,31}$') { & $blk "run parameter '$(Get-SitShort $n)': a name of letters, digits and _ (at most 32), starting with a letter"; continue }
        if ($names.ContainsKey($n.ToLowerInvariant())) { & $blk "run parameter '$n' is declared twice" }; $names[$n.ToLowerInvariant()] = $true
        $vals = @(Get-SitList (& $field $p 'values'))
        $pv = & $field $p 'pattern'; $pat = if ($null -ne $pv) { "$pv" } else { '' }
        $desc = & $field $p 'description'
        if (-not $vals.Count -and -not $pat) { & $blk "run parameter '$n' needs its allowed values or a pattern" }
        if ($vals.Count -and $pat) { & $blk "run parameter '$n': allowed values or a pattern, not both" }
        if ($vals.Count -gt 50) { & $blk "run parameter '$n': at most 50 allowed values" }
        foreach ($x in $vals) { if ($x -isnot [string] -or $x.Length -gt 100 -or $x -match '[\r\n\x00`"'']') { & $blk "run parameter '$n': each allowed value is a text of at most 100 characters without quotes or line breaks" } }
        if ($pat) {
            if ($pat.Length -gt 200) { & $blk "run parameter '$n': the pattern has at most 200 characters" }
            else { try { $null = [regex]::new("^(?:$pat)$") } catch { & $blk "run parameter '$n': the pattern is not a valid regular expression" } }
        }
        if ($null -ne $desc -and ($desc -isnot [string] -or $desc.Length -gt 300)) { & $blk "run parameter '$n': description is a text of at most 300 characters" }
    }
    @($out)
}
function Get-SitEntryParameters([string]$Text) {
    <#
    .SYNOPSIS
    The parameters of a script's own param() block (pure; parse only): Name, Mandatory, ValidateSet, Type.
    .EXAMPLE
    Get-SitEntryParameters "param([Parameter(Mandatory)][ValidateSet('Full','Delta')][string]`$Mode)"
    #>
    $err = $null; $a = ConvertTo-SitScriptAst $Text ([ref]$err)
    if (-not $a -or @($err).Count -or -not $a.ParamBlock) { return @() }
    @(foreach ($p in @($a.ParamBlock.Parameters)) {
        $mand = $false; $set = @(); $type = 'object'
        foreach ($at in @($p.Attributes)) {
            if ($at -is [System.Management.Automation.Language.TypeConstraintAst]) { $type = "$($at.TypeName.Name)"; continue }
            if ($at.TypeName.Name -eq 'Parameter') { foreach ($na in @($at.NamedArguments)) { if ($na.ArgumentName -eq 'Mandatory' -and ($na.ExpressionOmitted -or "$($na.Argument)" -match '^\$true$|^1$')) { $mand = $true } } }
            if ($at.TypeName.Name -eq 'ValidateSet') { $set = @($at.PositionalArguments | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] } | ForEach-Object Value) }
        }
        [pscustomobject]@{ Name = $p.Name.VariablePath.UserPath; Mandatory = $mand; ValidateSet = @($set); Type = $type; HasDefault = $null -ne $p.DefaultValue }
    })
}
function Test-SitManifestParameters {
    <#
    .SYNOPSIS
    The manifest's run parameters against the entry's param() block (pure): warnings only (W010 / W011).
    .DESCRIPTION
    W010: a declared parameter the entry does not take (the run would fail on it), or an allowed value outside the
    entry's ValidateSet. W011: a Mandatory parameter of the entry without a default that the manifest does not declare
    (a run could never pass it).
    .EXAMPLE
    Test-SitManifestParameters -Manifest $m -EntryText (Get-Content .\Main.ps1 -Raw) -File Main.ps1
    #>
    param([Parameter(Mandatory)]$Manifest, [AllowEmptyString()][string]$EntryText, [string]$File = '')
    $declared = @(Get-SitList ([pscustomobject]$Manifest).parameters)
    $have = @(Get-SitEntryParameters $EntryText)
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($d in $declared) {
        $e = $have | Where-Object { $_.Name -eq "$($d.name)" } | Select-Object -First 1
        if (-not $e) { $out.Add((New-SitFinding warn W010 "run parameter '$(Get-SitShort $d.name)' is declared in the manifest, but the entry's param() block has no -$(Get-SitShort $d.name) (a run with it would fail)" $File)); continue }
        if ($e.ValidateSet.Count) {
            $bad = @(Get-SitList $d.values | Where-Object { "$_" -notin $e.ValidateSet })
            if ($bad.Count) { $out.Add((New-SitFinding warn W010 "run parameter '$($d.name)': $(Get-SitShort ($bad -join ', ')) is not in the entry's ValidateSet" $File)) }
        }
    }
    foreach ($e in $have | Where-Object { $_.Mandatory -and -not $_.HasDefault }) {
        if (-not @($declared | Where-Object { "$($_.name)" -eq $e.Name }).Count) { $out.Add((New-SitFinding warn W011 "the entry's mandatory -$($e.Name) is not a declared run parameter: no run can pass it" $File)) }
    }
    @($out)
}

# ---------------------------------------------------------------- code rules
function Get-SitApprovedVerbs { $script:SitApprovedVerbs ??= @((Get-Verb).Verb); $script:SitApprovedVerbs }
function Get-SitModulePrefixes { @($script:SitModuleFamilies.Values | ForEach-Object { $_.nounPrefix }) }
function Get-SitCoreCommands {
    # the commands built into pwsh 7 (its own Microsoft.PowerShell.* modules) - listed, never loaded from elsewhere
    if (-not $script:SitCoreCommands) {
        $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($c in Get-Command -CommandType Cmdlet, Function -Module Microsoft.PowerShell.Core, Microsoft.PowerShell.Utility, Microsoft.PowerShell.Management, Microsoft.PowerShell.Security, Microsoft.PowerShell.Host, Microsoft.PowerShell.Archive, Microsoft.PowerShell.Diagnostics -ErrorAction SilentlyContinue) { [void]$set.Add($c.Name) }
        foreach ($n in 'ForEach-Object', 'Where-Object', 'Get-Verb', 'Clear-Host', 'Get-Help') { [void]$set.Add($n) }
        $script:SitCoreCommands = $set
    }
    $script:SitCoreCommands
}
function Get-SitOwnCommands {
    # ScheduleIT's own commands (ScheduleIT + ScheduleIT.Common, as loaded): a vendor package may use the Sit naming but
    # never define one of these names, or its function would replace ScheduleIT's own inside the run
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($mod in @(Get-Module -All ScheduleIT, ScheduleIT.Common)) { foreach ($k in $mod.ExportedCommands.Keys) { [void]$set.Add($k) } }
    , $set
}
function Find-SitSecret([string]$Text, [string]$File) {
    # hardcoded secrets in ANY text file of a package (for a customer upload this is the only scan). The finding never
    # quotes the secret, only its kind and line.
    $rx = @(
        @{ n = 'private key'; r = '-----BEGIN [A-Z ]*PRIVATE KEY-----' }
        @{ n = 'client secret'; r = '(?i)\b(client_?secret|clientsecret)\b[''"]?\s*[=:]\s*[''"][^''"\s]{12,}' }
        # a name ENDING in password (not PasswordPolicyName / ResetPasswordUri): a variable, a JSON / hashtable key, a parameter
        @{ n = 'password'; r = '(?i)(\$\w*|\b)(password|passwd|pwd)[''"]?\s*[=:]\s*[''"](?!https?://)[^''"\s]{6,}[''"]' }
        @{ n = 'password parameter'; r = '(?i)-(Password|Pwd)\s+[''"][^''"\s]{6,}[''"]' }
        # a secret / token / key name only with a value that looks generated (16+ chars, letters AND digits) - not 'kv-app-secret' or 'X-CSRF-TOKEN'
        @{ n = 'secret, token or key'; r = '(?i)(\$\w*|\b)(secret|token|apikey|api_key|accesskey)[''"]?\s*[=:]\s*[''"](?=[^''"\s]*\d)(?=[^''"\s]*[A-Za-z])[A-Za-z0-9+/=_.~-]{16,}[''"]' }
        @{ n = 'password in a connection string'; r = '(?i)\b(password|pwd)\s*=\s*[^;''"\s]{4,}\s*;' }
        @{ n = 'storage / service bus key or SAS'; r = '(?i)(AccountKey=[A-Za-z0-9+/=]{40,}|SharedAccessKey=[A-Za-z0-9+/=]{20,}|[?&]sig=[A-Za-z0-9%+/=]{20,})' }
        @{ n = 'token (JWT)'; r = '\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}' }
        @{ n = 'GitHub token'; r = '\b(ghp|gho|ghs|ghu|github_pat)_[A-Za-z0-9_]{20,}\b' }
        @{ n = 'AWS key'; r = '\bAKIA[0-9A-Z]{16}\b' }
        @{ n = 'Entra client secret'; r = '\b[A-Za-z0-9_~.-]{3}8Q~[A-Za-z0-9_~.-]{31,34}\b' }
    )
    $lines = $Text -split "`n"
    @(for ($i = 0; $i -lt $lines.Count; $i++) { foreach ($s in $rx) { if ($lines[$i] -match $s.r) { New-SitFinding block S030 "looks like a hardcoded $($s.n) - use a secretRef variable" $File ($i + 1) } } })
}
function Read-SitManifestText([string]$Text) {
    # dates stay strings (ConvertFrom-Json would turn an ISO date into a DateTime and write it back by the machine's zone)
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $Text | ConvertFrom-Json -Depth 20 -DateKind String } else { $Text | ConvertFrom-Json -Depth 20 }
}
function Get-SitShort([string]$Value) { $v = ($Value -replace '[^\w.@:/ -]', '?'); if ($v.Length -gt 40) { $v.Substring(0, 37) + '...' } else { $v } }   # an echoed value: short and plain, never a whole secret
$script:SitReflection = '^(GetMethods?|GetConstructors?|GetProperty|GetProperties|GetFields?|GetMembers?|GetEvents?|InvokeMember|CreateDelegate|CreateInstance|GetRuntimeMethods?|GetTypeInfo|MakeGenericMethod)$'
$script:SitUsingLoad = '(?i)\busing\s+(module|assembly)\b'   # ANYWHERE (a comment may come first on the line); a hit in a string only blocks
function ConvertFrom-SitScriptBytes([byte[]]$Bytes) {
    # the text pwsh would run, or $null when it cannot be read the same way (UTF-16 / UTF-32, NUL bytes, invalid UTF-8)
    if ($Bytes.Length -ge 2 -and (($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) -or ($Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF))) { return $null }
    if ($Bytes.Length -ge 4 -and $Bytes[0] -eq 0 -and $Bytes[1] -eq 0 -and $Bytes[2] -eq 0xFE -and $Bytes[3] -eq 0xFF) { return $null }
    if ([Array]::IndexOf($Bytes, [byte]0) -ge 0) { return $null }
    try { [Text.UTF8Encoding]::new($false, $true).GetString($Bytes).TrimStart([char]0xFEFF) } catch { $null }
}
function ConvertTo-SitScriptAst([string]$Text, [ref]$Errors) {
    # parse ONLY - and never a text with 'using module / assembly': the parser would load that module or DLL itself
    $tok = $null; $err = $null
    if ($Text -match $script:SitUsingLoad) { $Errors.Value = @(); return $null }
    $a = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tok, [ref]$err)
    $Errors.Value = @($err); $a
}
function Test-SitScriptText([string]$Text, [string]$File, [string[]]$PackageFiles = @(), [string[]]$Egress = @(), [switch]$Vendor, [string]$Prefix, [string[]]$Defined = @(),
    [switch]$DryRun, [string]$RuleSet = $script:SitPackageRuleSet) {
    # the rules for one .ps1. Findings: block / warn. -DryRun: the manifest says supportsDryRun (W008 applies). -RuleSet:
    # the rule set to apply (a version approved under 1.0.0 is re-checked with 1.0.0 at run time: S024 only warns there).
    $out = [System.Collections.Generic.List[object]]::new()
    $add = { param($lvl, $rule, $msg, $ast) $out.Add((New-SitFinding $lvl $rule $msg $File $(if ($ast) { $ast.Extent.StartLineNumber } else { 0 }))) }
    $rs = try { [version]$RuleSet } catch { [version]'1.0.0' }
    $webLvl = if ($rs -ge $script:SitRuleSet11) { 'block' } else { 'warn' }
    # S025 (every rule set): the dry-run switch is the runner's alone - a package never names it (it could switch a dry run off)
    if ($Text -match '(?i)SIT_DRYRUN|SitRunDryRun') {
        $out.Add((New-SitFinding block S025 "names the dry-run switch ($($Matches[0])): only the runner sets it - use Test-SitDryRun" $File (($Text.Substring(0, [regex]::Match($Text, '(?i)SIT_DRYRUN|SitRunDryRun').Index) -split "`n").Count)))
    }
    if ($Text -match $script:SitUsingLoad) {
        $ln = ($Text.Substring(0, [regex]::Match($Text, $script:SitUsingLoad).Index) -split "`n").Count
        $out.Add((New-SitFinding block $(if ($Matches[1] -eq 'module') { 'S010' } else { 'S020' }) "using $($Matches[1]): packages load no modules or assemblies (not parsed further: the parser would load it)" $File $ln))
        return @($out)
    }
    $err = $null
    $ast = ConvertTo-SitScriptAst $Text ([ref]$err)
    foreach ($e in @($err)) { $out.Add((New-SitFinding block S001 "does not parse ($($e.ErrorId))" $File $e.Extent.StartLineNumber)) }   # the id only: an error message can quote a secret on that line
    if ($err.Count) { return @($out) }
    $pfx = if ($Vendor) { $script:SitVendorPrefix } else { $Prefix }

    # #Requires
    foreach ($r in @($ast.ScriptRequirements)) {
        if ($r.RequiredModules.Count) { & $add block S010 "#Requires -Modules: packages use no PowerShell modules" $null }
        if ($r.RequiredPSVersion -and $r.RequiredPSVersion.Major -lt 7) { & $add block S012 "#Requires -Version $($r.RequiredPSVersion): packages are pwsh 7" $null }
        if ($r.RequiredPSEditions -contains 'Desktop') { & $add block S012 '#Requires -PSEdition Desktop: packages are pwsh 7' $null }
    }
    foreach ($u in $ast.UsingStatements) {
        if ("$($u.UsingStatementKind)" -eq 'Module') { & $add block S010 "using module: packages use no PowerShell modules" $u }
        if ("$($u.UsingStatementKind)" -eq 'Assembly') { & $add block S020 'using assembly: loads compiled code' $u }
    }
    $isPkgFile = { param([string]$p) ($p -replace '\\', '/' -replace '^\./', '') -cin $PackageFiles }
    # text that names something sensitive - also when it is glued together from pieces ('Func'+'tion:', -join, -f)
    $sensitive = '(?i)\b(alias|function|variable)::?|\b(Invoke-?Expression|iex|Add-?Type|ExecutionContext|InvokeScript|NewScriptBlock|InvokeCommand|InvokeProvider|SessionState|scriptblock|powershell|pwsh|runspacefactory|AppDomain|AssemblyLoadContext|Activator|GetMethod|InvokeMember|CreateInstance)\b'
    foreach ($x in $ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.BinaryExpressionAst] -and "$($n.Operator)" -in 'Plus', 'Join', 'Format') -or ($n -is [System.Management.Automation.Language.UnaryExpressionAst] -and "$($n.TokenKind)" -eq 'Join') }, $true)) {
        if ($x.Parent -is [System.Management.Automation.Language.BinaryExpressionAst] -and "$($x.Parent.Operator)" -in 'Plus', 'Join', 'Format') { continue }   # the outermost only
        $parts = @($x.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object Value)
        if ($parts.Count -ge 2 -and ($parts -join '') -match $sensitive -and -not (@($parts | Where-Object { $_ -match $sensitive }).Count)) { & $add block S020 "text glued together to name '$($Matches[0])' - write it plainly (or not at all)" $x }
    }
    # splatting hides the arguments of the commands whose arguments are checked
    $inspected = '^(Invoke-Command|icm|Start-Job|sajb|Start-ThreadJob|Set-Item|si|New-Item|ni|Set-Content|sc|Add-Content|ac|Rename-Item|rni|Copy-Item|cpi|copy|Move-Item|mi|move|Set-Location|sl|cd|chdir|Push-Location|pushd|Get-Item|gi|Get-ChildItem|gci|dir|ls|Get-Content|gc|type|cat|Import-Module|ipmo|Start-Process|saps|start|ForEach-Object|foreach|%)$'

    foreach ($c in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $el = @($c.CommandElements)
        $name = $c.GetCommandName()
        if ("$name" -replace '^.*\\', '' -match $inspected -and @($el | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted }).Count) { & $add block S021 "$name with splatted arguments (@...): what it does is hidden - pass the arguments directly" $c; continue }
        if ($c.InvocationOperator -in 'Dot', 'Ampersand') {
            $target = $el[0]
            if ($target -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { continue }   # its commands are checked on their own
            if ($target -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $target.Value -notmatch '[\\/$]|\.ps1$') {
                $name = $target.Value   # & 'Invoke-Expression' / & "iex": a command by name - the same rules as a plain call
            }
            else {
                $ok = $false
                if ($target -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $ok = & $isPkgFile $target.Value }
                elseif ($target -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and $target.Value -match '^\$PSScriptRoot[\\/](.+)$') { $ok = & $isPkgFile $Matches[1] }
                elseif ($target -is [System.Management.Automation.Language.ParenExpressionAst]) {
                    # . (Join-Path $PSScriptRoot 'lib.ps1') - the usual clean idiom, with constant arguments only
                    $jp = $target.Pipeline.PipelineElements
                    if ($jp.Count -eq 1 -and $jp[0] -is [System.Management.Automation.Language.CommandAst] -and $jp[0].GetCommandName() -eq 'Join-Path') {
                        $je = @($jp[0].CommandElements | Select-Object -Skip 1)
                        if ($je.Count -eq 2 -and "$($je[0])" -eq '$PSScriptRoot' -and $je[1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $ok = & $isPkgFile $je[1].Value }
                    }
                }
                elseif ($target -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    # & $x / . $x: what runs is chosen at run time (a variable can be set by name, from another scope or
                    # another file) - only a scriptblock LITERAL may be called: & { ... }
                    & $add block S021 "calls `$$($target.VariablePath.UserPath)`: a command or file chosen at run time - call a scriptblock literal or a function" $c; continue
                }
                if (-not $ok) { & $add block S021 "dot-sources or calls '$($target.Extent.Text)': only a file of this package, by a constant path" $c }
                continue
            }
        }
        if (-not $name) { continue }
        $name = $name -replace '^.*\\', ''   # Microsoft.PowerShell.Utility\Invoke-Expression -> Invoke-Expression
        switch -Regex ($name) {
            '^(Import-Module|ipmo)$' {
                # only ScheduleIT.Common, by exactly that name (-Force / -Name / -Name: are fine), and no other module
                $vals = @(foreach ($x in @($el | Select-Object -Skip 1)) {
                    if ($x -is [System.Management.Automation.Language.CommandParameterAst]) { if ($x.ParameterName -eq 'Name' -and $x.Argument) { $x.Argument } }
                    else { $x } })
                if (-not ($vals.Count -eq 1 -and $vals[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $vals[0].Value -ceq 'ScheduleIT.Common')) { & $add block S010 "$(Get-SitShort $c.Extent.Text): packages use no PowerShell modules" $c }
            }
            '^(Invoke-Command|icm|Start-Job|sajb|Start-ThreadJob|Receive-Job|rcjb|New-PSSession|nsn|Enter-PSSession|etsn|New-PSSessionConfigurationFile|Register-PSSessionConfiguration)$' {
                # a new runspace, job or remote session starts outside the run's constraints (and can run a file): never.
                # Call a function, or & { ... }.
                & $add block S020 "$name`: runs code in another runspace, job or session - call a function or & { ... }" $c
            }
            '^(New-PSDrive|ndr|mount)$' { & $add block S020 "$name`: packages need no new drives" $c }
            '^(Start-Process|saps|start)$' {
                # a native program chosen at run time is limited only by the run account's rights: the approver must see it
                $b = try { [System.Management.Automation.Language.StaticParameterBinder]::BindCommand($c, $true) } catch { $null }
                $fp = if ($b -and $b.BoundParameters.ContainsKey('FilePath')) { $b.BoundParameters['FilePath'].Value }
                if ($fp -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { & $add warn W006 "$name of a program chosen at run time - only the run account's rights limit it" $c }
            }
            '^(Set-Item|si|New-Item|ni|Set-Content|sc|Add-Content|ac|Rename-Item|rni|Copy-Item|cpi|copy|Move-Item|mi|move|Set-Location|sl|cd|chdir|Push-Location|pushd)$' {
                # the alias: and function: drives turn text into a command: refused however the path is written (Alias:,
                # Alias::, provider-qualified) - checked on the ARGUMENTS, so a log message that says 'function:' is fine
                # an argument that IS a path on those drives (starts with Alias: / Function:, maybe provider-qualified)
                $drv = @($el | Select-Object -Skip 1 | ForEach-Object {
                        $a = if ($_ -is [System.Management.Automation.Language.CommandParameterAst]) { $_.Argument } else { $_ }
                        if ($null -eq $a) { return }
                        $v = if ($a -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $a -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { $a.Value } else { "$a".Trim('''', '"') }
                        if ($v -match '(?i)^(Microsoft\.PowerShell\.Core\\)?(alias|function)::?') { $v } })
                if ($drv.Count) { & $add block S020 "$name on the alias: / function: drive: defines a command at run time" $c }
                elseif ($name -match '^(Set-Item|si|New-Item|ni)$') {
                    $b = try { [System.Management.Automation.Language.StaticParameterBinder]::BindCommand($c, $true) } catch { $null }
                    $pv = if ($b) { @('Path', 'LiteralPath', 'Name' | Where-Object { $b.BoundParameters.ContainsKey($_) } | ForEach-Object { $b.BoundParameters[$_].Value }) } else { @() }
                    if (-not $b -or $b.BindingExceptions.Count -or ($b.BoundParameters.ContainsKey('Value') -and @($pv | Where-Object { $_ -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -and $_ -isnot [System.Management.Automation.Language.ExpandableStringExpressionAst] }).Count) -or ($name -match '^(Set-Item|si)$' -and @($pv | Where-Object { $_ -isnot [System.Management.Automation.Language.StringConstantExpressionAst] }).Count)) {
                        & $add block S020 "$name with a path built at run time: it could define a command - use Set-Content / New-Item with a plain path" $c
                    }
                }
            }
            '^(Get-Item|gi|Get-ChildItem|gci|dir|ls|Get-Content|gc|type|cat)$' {
                if ("$(@($el | Select-Object -Skip 1) -join ' ')" -match '(?i)\bExecutionContext\b|variable::?') { & $add block S020 "$name reaching the engine or variables by name" $c }
            }
            '^(Set-Variable|sv|New-Variable|nv|Remove-Variable|rv|Clear-Variable|clv|Get-Variable|gv)$' { & $add block S020 "$name`: a variable by name at run time - use the variable directly" $c }
            '^(ForEach-Object|foreach|%)$' {
                # ForEach-Object <Name> / -MemberName <Name> calls a method or property by name
                $b = try { [System.Management.Automation.Language.StaticParameterBinder]::BindCommand($c, $true) } catch { $null }
                if ($b -and $b.BoundParameters.ContainsKey('MemberName')) {
                    $mn = $b.BoundParameters['MemberName'].Value
                    if ($mn -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $mn.Value -match $sensitive -or $mn.Value -match $script:SitReflection) { & $add block S020 "$name calling '$(Get-SitShort "$mn")' by name: runs or reaches code at run time" $c }
                }
            }
            '^(Set-Alias|New-Alias|sal|nal)$' { & $add block S020 "$name`: an alias hides which command runs" $c }
            '^(Install-Module|Install-PSResource|Save-Module|Save-PSResource|Update-Module|Set-ExecutionPolicy|Install-Package)$' { & $add block S022 "$name`: packages never install modules or change the execution policy" $c }
            '^(Invoke-Expression|iex|Add-Type)$' { & $add block S020 "$name`: runs or compiles text as code" $c }
            '^(powershell|powershell\.exe|pwsh|pwsh\.exe)$' { & $add block S020 "$name`: starts another PowerShell" $c }
            '^(Start-Process|saps|start|cmd|cmd\.exe|wsl|wsl\.exe|bash|sh|Invoke-Item|ii)$' { if ("$(@($el | Select-Object -Skip 1) -join ' ')" -match '(?i)\b(powershell|pwsh)(\.exe)?\b') { & $add block S020 "$name starting PowerShell" $c } }
            '^(Register-ScheduledTask|Unregister-ScheduledTask|Set-ScheduledTask|schtasks|schtasks\.exe|New-Service|Set-Service|sc|sc\.exe)$' { & $add warn S023 "$name`: changes scheduled tasks or services - the run account's rights decide, the approver must see why" $c }
            '^(Invoke-RestMethod|Invoke-WebRequest|irm|iwr|curl|curl\.exe|wget|wget\.exe)$' {
                # S024 (rule set 1.1.0): every web call goes through ScheduleIT.Common - the job's identity, retries, and a
                # dry run that records a change instead of making it (a direct call would make it for real)
                & $add $webLvl S024 "$name`: calls the web directly - use Invoke-SitRest / Invoke-SitGraph (the job's identity, and a dry run records the change instead of making it)" $c
            }
            '^New-Object$' { if ("$(@($el | Select-Object -Skip 1) -join ' ')" -match '(?i)\bNet\.(WebClient|Http\.HttpClient|HttpWebRequest|WebRequest|Sockets\.)') { & $add $webLvl S024 "New-Object $($Matches[1]): a web client of its own - use Invoke-SitRest / Invoke-SitGraph" $c } }
            '^(Invoke-RestMethod|Invoke-WebRequest|irm|iwr|Invoke-SitRest)$' {
                $uri = $null
                for ($i = 1; $i -lt $el.Count; $i++) { if ("$($el[$i])" -match '^-Uri$' -and $i + 1 -lt $el.Count) { $uri = $el[$i + 1] } }
                if (-not $uri -and $el.Count -gt 1 -and $el[1] -isnot [System.Management.Automation.Language.CommandParameterAst]) { $uri = $el[1] }
                $hostName = if ($uri -is [System.Management.Automation.Language.StringConstantExpressionAst] -or ($uri -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and $uri.Value -match '^https?://[^/$]+')) { if ("$($uri.Value)" -match '^https?://([^/:$]+)') { $Matches[1].ToLowerInvariant() } }
                if (-not $hostName) { & $add warn W001 "$name to a host built at run time - name it in egress or use a literal URL" $c }
                elseif ($hostName -notin $Egress) { & $add warn W001 "$name to $hostName, which is not in the manifest's egress" $c }
            }
            '^ConvertTo-SecureString$' { if ("$($c.Extent.Text)" -match '-AsPlainText') { & $add warn W002 'ConvertTo-SecureString -AsPlainText: a secret in plain text' $c } }
        }
        if ($name -match '^Connect-(AzAccount|MgGraph|ExchangeOnline|PnPOnline|MicrosoftTeams|AzureAD|MsolService)$') { & $add block S011 "$name`: sign in with the job's identity (Connect-SitTarget), not a module" $c }
        elseif ($fam = Get-SitModuleFamily $name) { & $add block S011 "$name is a $fam command - use $($script:SitModuleFamilies[$fam].to)" $c }
    }
    # a function may not take a module command's name (it would hide the module, or auto-load it when not defined)
    foreach ($fd in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if ($fam = Get-SitModuleFamily $fd.Name) { & $add block S011 "function $($fd.Name) has a $fam command's name - use your own prefix" $fd }
    }
    # code built or loaded at run time: the members and types that do it, however they are reached
    foreach ($m in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
        $t = "$($m.Expression)"
        if ($m.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { & $add block S020 "a method chosen at run time ($(Get-SitShort $m.Extent.Text))" $m; continue }
        $mem = $m.Member.Value   # the name itself: .'InvokeScript'() is InvokeScript
        # reflection (finds and calls any method, e.g. ScriptBlock.Create, without naming it), and .ForEach('Name') / .Where('Name')
        if ($mem -match $script:SitReflection -or ($mem -eq 'GetType' -and (Get-SitList $m.Arguments).Count)) { & $add block S020 "$mem`: reflection reaches any code - not in a package" $m; continue }
        if ($mem -in 'ForEach', 'Where' -and (Get-SitList $m.Arguments).Count -and $m.Arguments[0] -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { & $add block S020 ".$mem() with a method name: calls it by name at run time" $m; continue }
        # a static call (::) on a type that is not written as a literal ([type]'scriptblock', 'x' -as [type], a variable)
        if ($m.Static -and $m.Expression -isnot [System.Management.Automation.Language.TypeExpressionAst]) { & $add block S020 "a static call on a type chosen at run time ($(Get-SitShort $m.Extent.Text))" $m; continue }
        if ($mem -in 'InvokeScript', 'NewScriptBlock', 'AddScript', 'InvokeCommand' -or ($mem -eq 'Create' -and $t -match '(?i)scriptblock\]$|powershell\]$') -or ($mem -match '^Load' -and $t -match '(?i)Assembly\]$|AppDomain|AssemblyLoadContext|CurrentDomain')) { & $add block S020 "$t.$mem`: runs or loads code at run time" $m }
    }
    # the engine's handles on ANY object ($PSCmdlet.InvokeCommand, .SessionState, .InvokeProvider, .PSObject.Methods) and
    # the reflection entry points (.Assembly), read as a property too - not only called
    foreach ($ma in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst] }, $true)) {
        $mn = if ($ma.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $ma.Member.Value } else { $null }
        if ($null -eq $mn) {
            # $h.$key (a hashtable by key) is ordinary - but never on the engine's objects; a METHOD chosen at run time is blocked above
            if ("$($ma.Expression)" -match '(?i)PSCmdlet|ExecutionContext|\bHost\b|MyInvocation') { & $add block S020 "a property of the engine chosen at run time ($(Get-SitShort $ma.Extent.Text))" $ma }
            elseif ($ma -isnot [System.Management.Automation.Language.InvokeMemberExpressionAst]) { & $add warn W007 "a property chosen at run time ($(Get-SitShort $ma.Extent.Text)) - fine for a hashtable key, the approver must see what it reads" $ma }
            continue
        }
        if ($mn -in 'InvokeCommand', 'SessionState', 'InvokeProvider', 'Assembly', 'Module' -or ($mn -eq 'Methods' -and "$($ma.Expression)" -match '(?i)\.PSObject$')) { & $add block S020 ".$mn`: reaches the engine or reflection" $ma }
    }
    # a type made from a string: [type]'scriptblock' / 'scriptblock' -as [type] (then any member call on it)
    foreach ($cv in $ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.ConvertExpressionAst] -and "$($n.Type.TypeName.FullName)" -match '(?i)^(System\.)?type$') -or ($n -is [System.Management.Automation.Language.BinaryExpressionAst] -and "$($n.Operator)" -eq 'As' -and "$($n.Right)" -match '(?i)^\[(System\.)?type\]$') }, $true)) { & $add block S020 "a type made from text ($(Get-SitShort $cv.Extent.Text))" $cv }
    foreach ($ty in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TypeExpressionAst] }, $true)) {
        if ("$($ty.TypeName.FullName)" -match '(?i)^(System\.Management\.Automation\.)?(scriptblock|powershell|runspaces?\.runspacefactory|runspacefactory)$|^(System\.)?Reflection\.Assembly$|AssemblyLoadContext$|^(System\.)?AppDomain$|^(System\.)?(Type|Activator)$|^(System\.)?Reflection\.') { & $add block S020 "[$($ty.TypeName.FullName)]: runs or loads code at run time" $ty }
        if ("$($ty.TypeName.FullName)" -match '(?i)^(System\.)?Net\.(WebClient|Http\.HttpClient|Http\.HttpRequestMessage|HttpWebRequest|WebRequest|Sockets\.)') { & $add $webLvl S024 "[$($ty.TypeName.FullName)]: a web client of its own - use Invoke-SitRest / Invoke-SitGraph" $ty }
    }
    # W008: a dry-run package (supportsDryRun) that changes something OUTSIDE ScheduleIT.Common's web calls (which a dry run
    # records instead of making) without checking Test-SitDryRun first: in a dry run that change would still happen
    if ($DryRun) {
        $guarded = { param($n) for ($p = $n.Parent; $p; $p = $p.Parent) { if ($p -is [System.Management.Automation.Language.IfStatementAst] -and @($p.Clauses | Where-Object { "$($_.Item1)" -match '(?i)Test-SitDryRun' }).Count) { return $true } }; $false }
        foreach ($c in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq 'Unknown' }, $true)) {
            $n = "$($c.GetCommandName())" -replace '^.*\\', ''
            if ($n -cnotmatch '^([A-Z][a-z]+)-' -or $Matches[1] -notin $script:SitChangeVerbs -or $n -match $script:SitDryRunHarmless -or $n -cin $Defined) { continue }
            if (-not (& $guarded $c)) { & $add warn W008 "$n changes something, and a dry run would not stop it: wrap it in if (-not (Test-SitDryRun)) { ... } (or log what it would do)" $c }
        }
    }
    foreach ($v in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
        if ($v.VariablePath.IsGlobal) { & $add block S013 "`$$($v.VariablePath.UserPath): no global variables - declare a variable and read it with Get-SitVariable" $v }
        # $ExecutionContext, $script:ExecutionContext, ...
        elseif (($v.VariablePath.UserPath -replace '^\w+:', '') -eq 'ExecutionContext') { & $add block S020 '$ExecutionContext: reaches the engine (runs code at run time)' $v }
        elseif ("$($v.VariablePath.DriveName)" -in 'alias', 'function') { & $add block S020 "`${$($v.VariablePath.UserPath)}: defines or reaches a command through its drive" $v }
    }
    foreach ($s in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true)) {
        if ("$($s.Value)" -match '(?i)-EncodedCommand\b|\s-enc\s') { & $add block S020 'an encoded command' $s }
        # ScheduleIT's own install / data folders (ACLs are the real boundary; this catches the plain cases)
        if ("$($s.Value)" -match '(?i)ProgramData[\\/]+ScheduleIT|Program Files[\\/]+ScheduleIT') { & $add warn S023 "touches ScheduleIT's own folders (their permissions are the boundary; the approver must see why)" $s }
    }
    foreach ($x in Find-SitSecret $Text $File) { $out.Add($x) }
    # commands that are not built into pwsh, not ScheduleIT's (Sit), and not the package's own: a module would load
    # by itself (PowerShell auto-loads any installed module) - the approver must see it
    $core = Get-SitCoreCommands
    foreach ($c in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq 'Unknown' }, $true)) {
        $n = "$($c.GetCommandName())" -replace '^.*\\', ''
        if ($n -match '^[A-Za-z]+-[A-Za-z0-9]+$' -and $n -cnotin $Defined -and -not $core.Contains($n) -and $n -notmatch '^[A-Za-z]+-Sit[A-Z]' -and -not (Get-SitModuleFamily $n)) { & $add warn W004 "$n is not a pwsh, ScheduleIT or package command (an installed module would load) - write it with REST / .NET" $c }
    }

    # functions: the naming standard
    $own = if ($Vendor) { Get-SitOwnCommands } else { $null }
    foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $lvl = if ($Vendor) { 'block' } else { 'warn' }
        if ($fn.Name -cnotmatch '^([A-Z][a-z]+)-([A-Z][A-Za-z0-9]*)$') { & $add $lvl N001 "function '$($fn.Name)': Verb-PrefixNoun in PascalCase, no underscores" $fn; continue }
        $verb = $Matches[1]; $noun = $Matches[2]
        if ($verb -notin (Get-SitApprovedVerbs)) { & $add $lvl N001 "function '$($fn.Name)': '$verb' is not an approved PowerShell verb (Get-Verb)" $fn }
        if ($pfx -and -not $noun.StartsWith($pfx, [StringComparison]::Ordinal)) { & $add $lvl N002 "function '$($fn.Name)': the noun starts with the prefix '$pfx'" $fn }
        if (-not $Vendor -and $noun -cmatch "^$($script:SitVendorPrefix)[A-Z]") { & $add block N002 "function '$($fn.Name)': the prefix '$($script:SitVendorPrefix)' is ScheduleIT's own - use your own prefix" $fn }
        if ($Vendor -and $own.Contains($fn.Name)) { & $add block N007 "function '$($fn.Name)': ScheduleIT has its own command of that name - the package's would replace it in the run; choose another name" $fn }
        $cb = @($fn.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
        if (-not $cb) { & $add $lvl N003 "function '$($fn.Name)': [CmdletBinding()] and a param() block" $fn }
        elseif ($verb -in $script:SitChangeVerbs -and -not @($cb[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'SupportsShouldProcess' }).Count) { & $add $lvl N004 "function '$($fn.Name)' changes something: [CmdletBinding(SupportsShouldProcess)] so a test run can use -WhatIf" $fn }
        if (@($fn.Body.ParamBlock.Parameters | ForEach-Object { $_.Attributes } | Where-Object { $_.TypeName.Name -eq 'Alias' }).Count) { & $add warn N005 "function '$($fn.Name)': no parameter aliases" $fn }
        $help = $fn.GetHelpContent()
        if (-not $help -or -not $help.Synopsis -or -not $help.Examples.Count) { & $add $lvl N006 "function '$($fn.Name)': comment-based help with .SYNOPSIS and an .EXAMPLE" $fn }
    }
    @($out)
}

function Test-SitPackage {
    <#
    .SYNOPSIS
    Validates an unpacked script package: the manifest, every file's hash, and the code rules (rule set $SitPackageRuleSet).
    .PARAMETER Path
    The folder that holds sit-package.json and the package's files.
    .PARAMETER Vendor
    The package is ScheduleIT's own or the vendor's (prefix Sit, the naming rules block instead of warn).
    .PARAMETER Prefix
    A customer package's function prefix (never Sit).
    .PARAMETER RuleSet
    The rule set to check with (default: the current one). The runner re-checks an approved version with the rule set it
    was approved under, so a newer rule never stops a version that was approved before it.
    .EXAMPLE
    Test-SitPackage -Path .\my-package -Prefix Ctso
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [switch]$Vendor, [string]$Prefix, [string]$RuleSet = $script:SitPackageRuleSet)
    if ($RuleSet -notmatch '^\d{1,3}\.\d{1,3}\.\d{1,3}$') { $RuleSet = '1.0.0' }   # an older row without a rule set: the first one
    $findings = [System.Collections.Generic.List[object]]::new()
    $mf = Join-Path $Path 'sit-package.json'
    if (-not (Test-Path -LiteralPath $mf)) { return [pscustomobject]@{ RuleSet = $RuleSet; Ok = $false; PackageHash = $null; Findings = @(New-SitFinding block P001 'no sit-package.json') } }
    $m = try { Read-SitManifestText (Get-Content -LiteralPath $mf -Raw) } catch { $null }
    if (-not $m) { return [pscustomobject]@{ RuleSet = $RuleSet; Ok = $false; PackageHash = $null; Findings = @(New-SitFinding block P001 'sit-package.json is not valid JSON') } }
    foreach ($x in Test-SitPackageManifest $m) { $findings.Add($x) }
    if (-not $Vendor -and $Prefix -and $Prefix -cnotmatch '^[A-Z][a-z]{1,5}$') { $findings.Add((New-SitFinding block N002 "prefix '$(Get-SitShort $Prefix)': 2-6 letters, PascalCase")) }
    if (-not $Vendor -and $Prefix -ceq $script:SitVendorPrefix) { $findings.Add((New-SitFinding block N002 "the prefix '$($script:SitVendorPrefix)' is ScheduleIT's own")) }
    if (-not $Vendor -and $Prefix -and $Prefix -cin (Get-SitModulePrefixes)) { $findings.Add((New-SitFinding block N002 "the prefix '$Prefix' is a PowerShell module's (its commands would read as module commands) - choose another")) }

    # the files: exactly the manifest's (case-sensitive, hidden files included, no links), each by its hash, of an allowed type
    $root = (Resolve-Path -LiteralPath $Path).Path
    $items = @(Get-ChildItem -LiteralPath $root -Recurse -Force)
    $links = @($items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint -or $_.LinkType } | ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/' })
    foreach ($l in $links) { $findings.Add((New-SitFinding block P002 "'$(Get-SitShort $l)' is a link - a package holds plain files only" 'sit-package.json')) }
    $onDisk = @($items | Where-Object { -not $_.PSIsContainer } | ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/' } | Where-Object { $_ -cne 'sit-package.json' })
    $listed = @((Get-SitList $m.files) | ForEach-Object { "$($_.path)" })
    foreach ($p in $onDisk | Where-Object { $_ -cnotin $listed }) { $findings.Add((New-SitFinding block P002 "'$p' is in the package but not in the manifest" $p)) }
    foreach ($g in @($listed + $onDisk | Sort-Object -Unique -CaseSensitive | Group-Object { $_.ToLowerInvariant() } | Where-Object Count -gt 1)) { $findings.Add((New-SitFinding block P002 "'$(@($g.Group) -join "' and '")' differ only in case" 'sit-package.json')) }
    # each listed file read ONCE as the text pwsh would run (UTF-16 / UTF-32 / NUL / invalid UTF-8 refused)
    $texts = [ordered]@{}
    foreach ($x in (Get-SitList $m.files)) {
        $p = "$($x.path)"; $full = Join-Path $root $p
        if (@($links | Where-Object { $p -ceq $_ -or $p.StartsWith("$_/", [StringComparison]::Ordinal) }).Count) { continue }   # a link (or under one) is never read: its target is outside
        if ($p -match '(^|/)\.\.?(/|$)' -or $p -cnotin $onDisk) { $findings.Add((New-SitFinding block P002 "'$(Get-SitShort $p)' is in the manifest but not in the package" 'sit-package.json')); continue }
        if ([IO.Path]::GetExtension($p).ToLowerInvariant() -notin $script:SitPackageFileTypes) { $findings.Add((New-SitFinding block P003 "'$p': only $($script:SitPackageFileTypes -join ' ') files" $p)); continue }
        $bytes = [IO.File]::ReadAllBytes($full)
        if ((Get-SitFileSha256 $bytes) -ne "$($x.sha256)".ToLowerInvariant()) { $findings.Add((New-SitFinding block P002 "'$p' does not match its SHA-256 in the manifest" $p)) }
        $t = ConvertFrom-SitScriptBytes $bytes
        if ($null -eq $t) { $findings.Add((New-SitFinding block P004 "'$p' is not plain UTF-8 text (UTF-16 / UTF-32 / NUL bytes): pwsh could read it differently than the check" $p)); continue }
        $texts[$p] = $t
        foreach ($s in Find-SitSecret $t $p) { $findings.Add($s) }   # every text file, not only scripts
    }
    foreach ($s in Find-SitSecret (Get-Content -LiteralPath $mf -Raw) 'sit-package.json') { $findings.Add($s) }
    # every function the package defines (its own calls to them are never module commands)
    $defined = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @($texts.Keys | Where-Object { $_ -like '*.ps1' })) {
        $err = $null; $a = ConvertTo-SitScriptAst $texts[$p] ([ref]$err)
        if (-not $a) { continue }
        foreach ($fd in $a.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $defined.Add($fd.Name) }
        if ("$($m.kind)" -eq 'library') {
            # a library holds functions only: nothing runs when it loads (no top-level statement, trap, param or other block)
            foreach ($st in @($a.EndBlock.Statements)) { if ($st -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $findings.Add((New-SitFinding block L001 'a library holds function definitions only (no code that runs on load)' $p $st.Extent.StartLineNumber)) } }
            $clean = if ($a.PSObject.Properties['CleanBlock']) { $a.CleanBlock } else { $null }
            if ($a.BeginBlock -or $a.ProcessBlock -or $a.DynamicParamBlock -or $a.ParamBlock -or $clean -or (Get-SitList $a.EndBlock.Traps).Count) { $findings.Add((New-SitFinding block L001 'a library has no param, begin, process, clean block or trap at the top level' $p)) }
        }
    }
    foreach ($p in @($texts.Keys | Where-Object { $_ -like '*.ps1' })) {
        foreach ($y in Test-SitScriptText $texts[$p] $p $listed (Get-SitList $m.egress) -Vendor:$Vendor -Prefix $Prefix -Defined @($defined) -DryRun:([bool]($m.supportsDryRun -eq $true)) -RuleSet $RuleSet) { $findings.Add($y) }
    }
    if ("$($m.kind)" -eq 'job' -and $m.entry -and "$($m.entry)" -cnotin $listed) { $findings.Add((New-SitFinding block P001 "the entry '$(Get-SitShort $m.entry)' is not one of the package's files" 'sit-package.json')) }
    # phase 4: the run parameters the manifest declares, against the entry's own param() block (warnings)
    if ("$($m.kind)" -eq 'job' -and $m.entry -and $texts.Contains("$($m.entry)")) { foreach ($y in Test-SitManifestParameters -Manifest $m -EntryText $texts["$($m.entry)"] -File "$($m.entry)") { $findings.Add($y) } }
    if ("$($m.kind)" -eq 'library') {
        # exports exactly the functions it defines
        foreach ($e in (Get-SitList $m.exports) | Where-Object { $_ -cnotin $defined }) { $findings.Add((New-SitFinding block L002 "exports '$e', which the library does not define" 'sit-package.json')) }
        foreach ($d in $defined | Where-Object { $_ -cnotin (Get-SitList $m.exports) }) { $findings.Add((New-SitFinding block L002 "defines '$d' but does not export it" 'sit-package.json')) }
    }
    # PackageHash = the canonical manifest (stable across machines); ManifestSha256 = the exact bytes approved (both pinned)
    $ph = try { Get-SitPackageHash (Get-Content -LiteralPath $mf -Raw) } catch { $findings.Add((New-SitFinding block P001 "the manifest has no canonical form: $(($_.Exception.Message -split "`n")[0])" 'sit-package.json')); $null }
    $ok = -not @($findings | Where-Object Level -eq 'block').Count
    [pscustomobject]@{ RuleSet = $RuleSet; Ok = $ok; PackageHash = $(if ($ok) { $ph })
        ManifestSha256 = (Get-SitFileSha256 ([IO.File]::ReadAllBytes($mf))); Findings = @($findings) }
}

function New-SitPackageFromScript {
    <#
    .SYNOPSIS
    Wraps one uploaded .ps1 into a package folder with a generated manifest (the customer never has to write one).
    .PARAMETER ScriptPath
    The uploaded script.
    .PARAMETER Destination
    An empty folder to write the package to.
    .PARAMETER Id
    The package id (lower-case, dashes); defaults to the script's file name.
    .EXAMPLE
    New-SitPackageFromScript -ScriptPath .\Get-Report.ps1 -Destination .\pkg -RunsOn server
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$ScriptPath, [Parameter(Mandatory)][string]$Destination, [string]$Id,
        [ValidateSet('server', 'container')][string[]]$RunsOn = @('server'), [string]$RightsProfile, [int]$TimeoutMinutes = 60)
    $leaf = Split-Path -Leaf $ScriptPath
    if (-not $Id) { $Id = (($leaf -replace '\.ps1$', '') -creplace '([a-z0-9])([A-Z])', '$1-$2' -replace '[^A-Za-z0-9-]', '-').ToLowerInvariant().Trim('-') }
    if (-not $PSCmdlet.ShouldProcess($Destination, "write package '$Id'")) { return }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Copy-Item -LiteralPath $ScriptPath -Destination (Join-Path $Destination $leaf)
    $m = [ordered]@{ id = $Id; version = '1.0.0'; kind = 'job'; entry = $leaf
        files = @([ordered]@{ path = $leaf; sha256 = (Get-SitFileSha256 ([IO.File]::ReadAllBytes((Join-Path $Destination $leaf)))) })
        runsOn = $RunsOn; limits = [ordered]@{ timeoutMinutes = $TimeoutMinutes; concurrency = 'skip' }; variables = @() }
    if ($RightsProfile) { $m.profile = $RightsProfile }
    $m | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $Destination 'sit-package.json') -Encoding utf8
    Get-Item -LiteralPath $Destination
}

# ---- the package store (part 2b): sit.packages / sit.package_versions / sit.package_approvals ------------------------
# The rules live in the DATABASE (deploy/sql/001-schema.sql triggers); these functions are the one way the components
# call them, and they check what they read back (a hash that does not match = refused, never run).
function Test-SitPackageKey([string]$PackageId, [string]$Version) {
    if ($PackageId -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw "package id must be 2-63 lower-case letters, digits or dashes" }
    if ($Version -and $Version -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { throw "version must be major.minor.patch" }
}
function Get-SitZipManifestBytes([byte[]]$Content) {
    # the ONE root 'sit-package.json' of a package zip, read in memory (nothing is unpacked to disk here)
    $ms = [IO.MemoryStream]::new($Content, $false)
    try {
        $zip = try { [IO.Compression.ZipArchive]::new($ms, [IO.Compression.ZipArchiveMode]::Read) } catch { throw 'the content is not a zip' }
        try {
            $e = @($zip.Entries | Where-Object { $_.FullName -ceq 'sit-package.json' })
            if ($e.Count -ne 1) { throw 'the zip must hold exactly one sit-package.json at its root' }
            if ($e[0].Length -gt 1MB) { throw 'sit-package.json is larger than 1 MB' }
            $s = $e[0].Open(); $out = [IO.MemoryStream]::new()
            try { $s.CopyTo($out) } finally { $s.Dispose() }
            , $out.ToArray()
        } finally { $zip.Dispose() }
    } finally { $ms.Dispose() }
}
# the package row of a save, in its transaction (the SAME text in web/src/Store.cs): created on the first version with its
# source; an older package without a source gets it now; the kind and the source must be the package's own
$script:SitPackageRowSql = @'
IF NOT EXISTS (SELECT 1 FROM sit.packages WITH (UPDLOCK, HOLDLOCK) WHERE PackageId = @id)
    INSERT sit.packages (PackageId, Kind, CreatedBy, Source) VALUES (@id, @kind, @by, @src);
ELSE UPDATE sit.packages SET Source = @src WHERE PackageId = @id AND Source IS NULL;
IF EXISTS (SELECT 1 FROM sit.packages WHERE PackageId = @id AND Kind <> @kind) THROW 50151, N'the package exists with another kind', 1;
DECLARE @have nvarchar(10) = (SELECT Source FROM sit.packages WHERE PackageId = @id);
IF @have <> @src
BEGIN
    DECLARE @msg nvarchar(400) = CASE @have
        WHEN N'github' THEN N'this package is managed in GitHub: change it in the package repo (the portal shows it read-only)'
        WHEN N'vendor' THEN N'this package is a ScheduleIT managed package: it changes only with its release - save your own copy under a new id'
        ELSE N'this package is managed in the portal, not in the package repo: give the repo''s package another id' END;
    THROW 50152, @msg, 1;
END
'@
function Save-SitPackageVersion {
    # The portal saves a new version: the zip bytes. The manifest is read FROM the zip (its root sit-package.json) and
    # every hash is computed HERE from what is saved (never taken from the caller), so the stored manifest is always the
    # one inside the stored content. The package row is created on the first version. A version is never overwritten.
    # -Source is where the package is managed (portal / github / vendor): set by its first save, and a version from
    # anywhere else is refused (one source per package, design review 2026-11-28).
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][ValidateSet('job', 'library')][string]$Kind,
        [Parameter(Mandatory)][byte[]]$Content, [Parameter(Mandatory)][string]$SavedBy, [ValidateSet('portal', 'github', 'vendor')][string]$Source = 'portal',
        [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId $Version
    $mb = Get-SitZipManifestBytes $Content
    if ($mb.Length -ge 3 -and $mb[0] -eq 0xEF -and $mb[1] -eq 0xBB -and $mb[2] -eq 0xBF) { throw 'sit-package.json must be UTF-8 without a BOM' }
    $Manifest = try { [Text.UTF8Encoding]::new($false, $true).GetString($mb) } catch { throw 'sit-package.json is not valid UTF-8' }
    $m = try { $Manifest | ConvertFrom-Json -ErrorAction Stop } catch { throw 'the manifest is not valid JSON' }
    if ("$($m.id)" -cne $PackageId -or "$($m.version)" -cne $Version -or "$($m.kind)" -cne $Kind) { throw 'the manifest''s id / version / kind do not match the version being saved' }
    $ph = Get-SitPackageHash $Manifest
    $mh = Get-SitFileSha256 $mb
    $q = "SET XACT_ABORT ON; BEGIN TRAN;`n$script:SitPackageRowSql`nINSERT sit.package_versions (PackageId, Version, Manifest, ManifestSha256, PackageHash, Content, SavedBy) VALUES (@id, @ver, @man, @mh, @ph, @c, @by);`nCOMMIT;"
    Invoke-SitSql -NonQuery -Auth $Auth -Query $q -Parameters @{ id = $PackageId; ver = $Version; kind = $Kind; src = $Source; man = $Manifest; mh = $mh; ph = $ph; c = $Content; by = $SavedBy } | Out-Null
    [pscustomobject]@{ PackageId = $PackageId; Version = $Version; PackageHash = $ph; ManifestSha256 = $mh; ContentSha256 = (Get-SitFileSha256 $Content); ValidationState = 'Pending' }
}
# ---- the package repo on GitHub (owner 2026-11-28: "Own private repo" + "Auto-sync on push"; DESIGN "Package source on
# GitHub"). A push to main drops one zip per changed package into the write-only blob inbox 'sit-pkg-inbox'
# (<id>/<version>/<commit>.zip, metadata pusher + commit). caj-sit-commands collects the inbox on EVERY run and saves
# each zip through Save-SitPackageVersion (the same rules as a portal upload: Pending, then checked, then the MFA
# approval). The saver is the pusher's GitHub login mapped to a person (sit.config 'packages-github-users',
# { "<login>": "<upn>" }), never the worker: an unmapped pusher is refused, so "the saver never approves" means a person.
$script:SitPackageInbox = 'sit-pkg-inbox'
function Resolve-SitInboxItem {
    # Pure: what one inbox blob is, or why it is refused. Returns @{ PackageId; Version; Commit; Login; SavedBy }.
    param([Parameter(Mandatory)][string]$Name, [hashtable]$Metadata = @{}, $UserMap)
    if ($Name -cnotmatch '^([a-z0-9][a-z0-9-]{1,62})/((?:0|[1-9]\d{0,5})\.(?:0|[1-9]\d{0,5})\.(?:0|[1-9]\d{0,5}))/([0-9a-f]{40})\.zip$') { throw "not an inbox name (<id>/<major.minor.patch>/<commit>.zip): $(Get-SitShort $Name)" }
    $id = $Matches[1]; $ver = $Matches[2]; $commit = $Matches[3]
    $login = "$($Metadata['pusher'])".Trim()
    if ($login -cnotmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$') { throw 'the inbox item names no GitHub pusher' }
    if ("$($Metadata['commit'])".Trim() -cne $commit) { throw 'the inbox item''s commit metadata does not match its name' }
    $upn = $null
    if ($UserMap) { foreach ($k in @($UserMap.Keys)) { if ("$k" -ieq $login) { $upn = "$($UserMap[$k])".Trim() } } }
    if (-not $upn -or $upn -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { throw "the GitHub user '$login' is not mapped to a person (sit.config packages-github-users) - nothing from them is saved" }
    # SavedBy is the PERSON alone: the database refuses an approval whose DecidedBy equals SavedBy, so any decoration here
    # would let the pusher approve their own version. Where it came from (login, commit) goes into the audit row.
    @{ PackageId = $id; Version = $ver; Commit = $commit; Login = $login; SavedBy = $upn; From = "GitHub $login @ $commit" }
}
function Import-SitPackageInbox {
    <#
    .SYNOPSIS
    caj-sit-commands: saves every zip in the GitHub inbox as a new Pending package version, then removes it from the inbox.
    .DESCRIPTION
    Each item is either saved or refused with its reason (a version that exists already, an unmapped pusher, a zip
    whose manifest does not match its name); both are audited and the item is removed. A storage or database fault
    leaves the item for the next run. Returns one row per item.
    .PARAMETER Source
    What the inbox delivers: github (the install's own package repo, the default) or vendor (ScheduleIT's own managed
    packages, only in the vendor's install: SIT_PACKAGE_INBOX_SOURCE=vendor on caj-sit-commands, set by the deploy).
    .EXAMPLE
    Import-SitPackageInbox -Account $acct -Worker caj-sit-commands -Auth $auth
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Worker, [hashtable]$Auth = @{ Kind = 'Auto' }, [int]$Max = 50,
        [ValidateSet('github', 'vendor')][string]$Source = $(if ($env:SIT_PACKAGE_INBOX_SOURCE -eq 'vendor') { 'vendor' } else { 'github' }))
    $base = "https://$Account.blob.core.windows.net/$script:SitPackageInbox"
    $r = Invoke-SitStorage -Uri "$base`?restype=container&comp=list&include=metadata&maxresults=$Max" -AllowStatus 404 -Auth $Auth
    if ($r.Status -eq 404) { return }
    $x = [xml]($r.Content.Substring([Math]::Max(0, $r.Content.IndexOf('<'))))
    $blobs = @($x.EnumerationResults.Blobs.Blob | Where-Object { $_ })
    if (-not $blobs) { return }
    $cfg = Get-SitBlob -Account $Account -Container config -Name 'packages-github-users' -Auth $Auth
    $map = if ($cfg -and $cfg.Content) { try { $cfg.Content | ConvertFrom-Json -AsHashtable } catch { $null } } else { $null }
    foreach ($b in $blobs) {
        $name = [string]$b.Name
        $meta = @{}; if ($b.Metadata) { foreach ($n in @($b.Metadata.ChildNodes)) { $meta[$n.Name.ToLowerInvariant()] = [string]$n.InnerText } }
        $res = [ordered]@{ Item = $name; State = $null; PackageId = $null; Version = $null; SavedBy = $null; Reason = $null }
        $item = $null
        try { $item = Resolve-SitInboxItem -Name $name -Metadata $meta -UserMap $map } catch { $res.State = 'Refused'; $res.Reason = ($_.Exception.Message -split "`n")[0] }
        if ($item) {
            $res.PackageId = $item.PackageId; $res.Version = $item.Version; $res.SavedBy = $item.SavedBy
            $h = @{ Authorization = 'Bearer ' + (Get-SitAccessToken -Resource Storage -Auth $Auth); 'x-ms-version' = '2021-12-02' }
            $dl = Invoke-WebRequest -Uri "$base/$([uri]::EscapeDataString($name) -replace '%2F', '/')" -Headers $h -SkipHttpErrorCheck
            if ([int]$dl.StatusCode -ne 200) { Write-SitLog "inbox $name`: download HTTP $([int]$dl.StatusCode) - left for the next run" WARN; continue }
            [byte[]]$bytes = $dl.Content
            if ($bytes.Length -gt 50MB) { $res.State = 'Refused'; $res.Reason = 'the zip is larger than 50 MB' }
            else {
                try {
                    $mb = Get-SitZipManifestBytes $bytes
                    $m = [Text.UTF8Encoding]::new($false, $true).GetString($mb) | ConvertFrom-Json -ErrorAction Stop
                    $kind = "$($m.kind)"; if ($kind -notin 'job', 'library') { throw "the manifest's kind '$(Get-SitShort $kind)' is not job or library" }
                    Save-SitPackageVersion -PackageId $item.PackageId -Version $item.Version -Kind $kind -Content $bytes -SavedBy $item.SavedBy -Source $Source -Auth $Auth | Out-Null
                    $res.State = 'Saved'
                } catch {
                    $e = $_.Exception; while ($e -and -not ($e -is [System.Data.SqlClient.SqlException])) { $e = $e.InnerException }
                    if (-not $e) { $res.State = 'Refused'; $res.Reason = ($_.Exception.Message -split "`n")[0] }
                    # a rule the database enforces (the version exists already, a trigger's refusal) is final; any other
                    # database fault leaves the item for the next run
                    elseif ($e.Number -in 2627, 2601) { $res.State = 'Refused'; $res.Reason = 'this version exists already - raise the version in sit-package.json' }
                    elseif ($e.Number -ge 50000) { $res.State = 'Refused'; $res.Reason = ($e.Message -split "`n")[0] }
                    else { Write-SitLog "inbox $name`: database error $($e.Number) - left for the next run" WARN; continue }
                }
            }
        }
        # the audit row (framework AUDIT-1): the mapped PERSON who pushed it is the actor, the worker applied it; the row must
        # be written before the item leaves the inbox (-Throw), else it stays for the next run
        try {
            $null = Write-SitAudit -Action $(if ($res.State -eq 'Saved') { 'package.inbox.save' } else { 'package.inbox.refuse' }) `
                -Actor $(if ($item) { $item.SavedBy } else { "GitHub $($meta['pusher'])" }) -ActorSource job -Target $(if ($item) { "package|$($item.PackageId)@$($item.Version)" } else { "inbox|$name" }) `
                -Details "package from GitHub: $($res.State.ToLowerInvariant()) $name$(if ($item) { " ($($item.From))" })" -Outcome $(if ($res.State -eq 'Saved') { 'ok' } else { 'refused' }) -ErrorText "$($res.Reason)" `
                -After @{ item = $name; appliedBy = $Worker; source = $Source; commit = $(if ($item) { $item.Commit }) } -CorrelationId $(if ($item) { $item.Commit } else { '' }) -Account $Account -Auth $Auth -Throw
        } catch { Write-SitLog "inbox $name`: audit failed ($(($_.Exception.Message -split "`n")[0])) - left for the next run" WARN; continue }
        Invoke-SitStorage -Method DELETE -Uri "$base/$([uri]::EscapeDataString($name) -replace '%2F', '/')" -AllowStatus 404 -Auth $Auth | Out-Null
        [pscustomobject]$res
    }
}
function Get-SitPackageVersion {
    # One version as saved (the portal and the validator). -NoContent leaves the zip out (lists).
    param([Parameter(Mandatory)][string]$PackageId, [string]$Version, [switch]$NoContent, [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId $Version
    $cols = 'v.PackageId, v.Version, p.Kind, p.Source, p.Withdrawn, v.Manifest, v.ManifestSha256, v.PackageHash, v.ContentSha256, v.SavedBy, v.SavedUtc, v.ValidationState, v.ValidationRuleSet, v.ValidationFindings, v.ValidatedBy, v.ValidatedUtc' + $(if (-not $NoContent) { ', v.Content' })
    $where = 'v.PackageId = @id' + $(if ($Version) { ' AND v.Version = @ver' })
    @(Invoke-SitSql -Auth $Auth -Parameters @{ id = $PackageId; ver = $Version } -Query "SELECT $cols FROM sit.package_versions v JOIN sit.packages p ON p.PackageId = v.PackageId WHERE $where ORDER BY v.SavedUtc DESC") |
        ForEach-Object { [pscustomobject]$_ }
}
function Set-SitPackageValidation {
    # caj-sit-commands writes the validator's result ONCE. Passed only when Test-SitPackage said Ok AND its PackageHash /
    # ManifestSha256 are the ones saved (the unpacked package is the one the portal stored).
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)][string]$ValidatedBy, [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId $Version
    $v = @(Get-SitPackageVersion -PackageId $PackageId -Version $Version -NoContent -Auth $Auth)
    if (-not $v) { throw "no saved version $PackageId $Version" }
    $findings = [System.Collections.Generic.List[object]]::new(); foreach ($x in @($Result.Findings)) { if ($x) { $findings.Add($x) } }
    $match = $Result.PackageHash -and $Result.PackageHash -ceq $v[0].PackageHash -and $Result.ManifestSha256 -ceq $v[0].ManifestSha256
    if ($Result.Ok -and -not $match) { $findings.Add([pscustomobject]@{ Level = 'block'; Rule = 'P002'; Message = 'the validated package is not the saved one (hash mismatch)'; File = 'sit-package.json' }) }
    $state = if ($Result.Ok -and $match) { 'Passed' } else { 'Failed' }
    $json = ConvertTo-Json -InputObject @($findings) -Depth 6 -Compress
    $n = Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ id = $PackageId; ver = $Version; s = $state; rs = [string]$Result.RuleSet; f = $json; by = $ValidatedBy } -Query `
        "UPDATE sit.package_versions SET ValidationState = @s, ValidationRuleSet = @rs, ValidationFindings = @f, ValidatedBy = @by, ValidatedUtc = SYSUTCDATETIME() WHERE PackageId = @id AND Version = @ver AND ValidationState = N'Pending'"
    if ($n -ne 1) { throw "the validation result of $PackageId $Version is already written" }
    $state
}
function Add-SitPackageApproval {
    # The portal records a decision (Approved / Rejected / Revoked) - append-only. -PackageHash is the hash the approver
    # SAW in the portal; the database refuses it when it is not the saved one, and refuses a self-approval unless
    # single-admin mode is on and -SingleAdmin says so. An approval ticks off every warning of the version (the guided
    # approval): -Acknowledged is the JSON list of { Rule, File, Line } the approver ticked; -AcknowledgeWarnings ticks
    # every warning the version has (a deliberate choice of the caller, never the default).
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][ValidateSet('Approved', 'Rejected', 'Revoked')][string]$Decision,
        [Parameter(Mandatory)][string]$DecidedBy, [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$PackageHash, [switch]$Mfa, [switch]$SingleAdmin,
        [ValidateLength(0, 400)][string]$Reason, [string]$Acknowledged, [switch]$AcknowledgeWarnings, [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId $Version
    if ($AcknowledgeWarnings) {
        $v = @(Get-SitPackageVersion -PackageId $PackageId -Version $Version -NoContent -Auth $Auth)[0]
        $w = @(if ($v.ValidationFindings) { @($v.ValidationFindings | ConvertFrom-Json) | Where-Object { "$($_.Level)" -eq 'warn' } | ForEach-Object { [ordered]@{ Rule = "$($_.Rule)"; File = "$($_.File)"; Line = [int]$_.Line } } })
        $Acknowledged = ConvertTo-Json -InputObject @($w) -Compress -Depth 3
    }
    $r = @(Invoke-SitSql -Auth $Auth -Parameters @{ id = $PackageId; ver = $Version; h = $PackageHash; d = $Decision; by = $DecidedBy; mfa = [int][bool]$Mfa; sa = [int][bool]$SingleAdmin; why = $Reason; ack = $(if ($Acknowledged) { $Acknowledged } else { $null }) } -Query @'
DECLARE @o TABLE (ApprovalId bigint, DecidedUtc datetime2(3));   -- OUTPUT INTO: the table has triggers
INSERT sit.package_approvals (PackageId, Version, PackageHash, Decision, DecidedBy, Mfa, SingleAdmin, Reason, Acknowledged)
OUTPUT inserted.ApprovalId, inserted.DecidedUtc INTO @o
VALUES (@id, @ver, @h, @d, @by, CAST(@mfa AS bit), CAST(@sa AS bit), @why, @ack);
SELECT ApprovalId, DecidedUtc FROM @o;
'@)
    [pscustomobject]@{ ApprovalId = $r[0].ApprovalId; PackageId = $PackageId; Version = $Version; Decision = $Decision; DecidedUtc = $r[0].DecidedUtc }
}
function Set-SitPackageWithdrawn {
    # Withdraw a package (the catalog's withdrawal, design §5): no new version, no approval, no run. Never undone.
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$By, [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId
    Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ id = $PackageId; by = $By } -Query "UPDATE sit.packages SET Withdrawn = 1, WithdrawnBy = @by, WithdrawnUtc = SYSUTCDATETIME() WHERE PackageId = @id AND Withdrawn = 0" | Out-Null
}
function Get-SitApprovedPackage {
    # The server agent: an APPROVED version (the newest when -Version is left out) from sit.vPackagesApproved only.
    # The zip's SHA-256 is re-computed here and must equal the database's; the manifest's hashes must match too.
    param([Parameter(Mandatory)][string]$PackageId, [string]$Version, [int]$Major = -1, [switch]$All, [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId $Version
    $rows = @(Invoke-SitSql -Auth $Auth -Parameters @{ id = $PackageId; ver = $Version } -Query ("SELECT PackageId, Version, Kind, Source, Manifest, ManifestSha256, PackageHash, ContentSha256, Content, ValidationRuleSet, ApprovedBy, ApprovedUtc, SingleAdmin, Libraries FROM sit.vPackagesApproved WHERE PackageId = @id" + $(if ($Version) { ' AND Version = @ver' })))
    if ($Major -ge 0) { $rows = @($rows | Where-Object { ([version]$_.Version).Major -eq $Major }) }   # a library: the newest approved of that major
    if (-not $rows) { return $null }
    $sorted = @($rows | Sort-Object { [version]$_.Version } -Descending)
    if ($All) { return @(foreach ($x in $sorted) { Assert-SitApprovedRow $PackageId $x; [pscustomobject]$x }) }   # newest first, every one checked
    $best = $sorted[0]
    Assert-SitApprovedRow $PackageId $best
    [pscustomobject]$best
}
function Get-SitPackageTestCandidate {
    # The runner WITHOUT rights, for an author-only test run (ADMIN-UX-1 phase 4): ONE checked version that waits for
    # approval, from sit.vPackageTestCandidates only - Passed, no decision, not withdrawn, a job whose manifest asks for
    # runsOn container and profile none. $null when the version is not such a version. Hashes re-checked as for an approved one.
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)][string]$Version, [hashtable]$Auth = @{ Kind = 'Auto' })
    Test-SitPackageKey $PackageId $Version
    if (-not $Version) { throw 'a test run names its version' }
    $row = @(Invoke-SitSql -Auth $Auth -Parameters @{ id = $PackageId; ver = $Version } -Query 'SELECT PackageId, Version, Kind, Source, Withdrawn, Manifest, ManifestSha256, PackageHash, ContentSha256, Content, SavedBy, ValidationState, ValidationRuleSet FROM sit.vPackageTestCandidates WHERE PackageId = @id AND Version = @ver')[0]
    if (-not $row) { return $null }
    Assert-SitApprovedRow $PackageId $row
    [pscustomobject]$row
}
function Assert-SitApprovedRow([string]$PackageId, $best) {
    if ((Get-SitFileSha256 ([byte[]]$best.Content)) -cne "$($best.ContentSha256)".Trim()) { throw "package $PackageId $($best.Version): the content does not match its hash - refused" }
    if ((Get-SitFileSha256 ([Text.Encoding]::UTF8.GetBytes([string]$best.Manifest))) -cne "$($best.ManifestSha256)".Trim() -or (Get-SitPackageHash ([string]$best.Manifest)) -cne "$($best.PackageHash)".Trim()) {
        throw "package $PackageId $($best.Version): the manifest does not match its hashes - refused" }
}

# ---- validation of saved versions (part 2c): caj-sit-commands --------------------------------------------------------
$script:SitZipLimits = @{ Entries = 500; FileBytes = 10MB; TotalBytes = 50MB; Ratio = 200 }
function Expand-SitPackageZip {
    <#
    .SYNOPSIS
    Unpacks a package zip into an EMPTY folder, refusing anything that could write outside it or hide a file.
    .DESCRIPTION
    Refused: a path that is absolute, has a drive, a backslash, '..' or '.' parts, or a control character; a link (Unix
    mode bits); two names that differ only in case; more than 500 entries, a file over 10 MB, over 50 MB in all, or a
    compression ratio over 200 (a zip bomb). Sizes are counted on the bytes actually read, not on what the zip claims.
    Throws on the first problem; the caller records it as the version's finding.
    .PARAMETER Content
    The zip bytes as saved.
    .PARAMETER Destination
    A folder that does not exist yet or is empty.
    .EXAMPLE
    Expand-SitPackageZip -Content $bytes -Destination (Join-Path $tmp 'pkg')
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][byte[]]$Content, [Parameter(Mandatory)][string]$Destination)
    if ((Test-Path -LiteralPath $Destination) -and @(Get-ChildItem -LiteralPath $Destination -Force).Count) { throw 'the destination is not empty' }
    if (-not $PSCmdlet.ShouldProcess($Destination, 'unpack package')) { return }
    $root = [IO.Path]::GetFullPath((New-Item -ItemType Directory -Path $Destination -Force).FullName).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $ms = [IO.MemoryStream]::new($Content, $false)
    try {
        $zip = try { [IO.Compression.ZipArchive]::new($ms, [IO.Compression.ZipArchiveMode]::Read) } catch { throw 'the content is not a zip' }
        try {
            $entries = @($zip.Entries)
            if ($entries.Count -gt $script:SitZipLimits.Entries) { throw "more than $($script:SitZipLimits.Entries) entries" }
            $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $total = [long]0
            foreach ($e in $entries) {
                $name = $e.FullName
                if ($name -match '[\x00-\x1f\\:]' -or $name.StartsWith('/') -or $name -match '(^|/)\.{1,2}(/|$)' -or $name -match '//') { throw "unsafe path in the zip: '$(Get-SitShort $name)'" }
                $mode = ($e.ExternalAttributes -shr 16) -band 0xF000
                if ($mode -eq 0xA000) { throw "a link in the zip: '$(Get-SitShort $name)'" }
                if ($mode -ne 0 -and $mode -notin 0x8000, 0x4000) { throw "not a plain file in the zip: '$(Get-SitShort $name)'" }
                $isDir = $name.EndsWith('/')
                $key = $name.TrimEnd('/')
                if ($isDir) { [void]$seen.Add('d:' + $key) } elseif (-not $seen.Add('f:' + $key)) { throw "'$(Get-SitShort $key)' is in the zip twice (names compared without case)" }
                $parts = $key -split '/'; for ($i = 1; $i -lt $parts.Count; $i++) { [void]$seen.Add('d:' + ($parts[0..($i - 1)] -join '/')) }   # folders a path implies
                $target = [IO.Path]::GetFullPath((Join-Path $root $key))
                if (-not $target.StartsWith($root, [StringComparison]::Ordinal)) { throw "unsafe path in the zip: '$(Get-SitShort $name)'" }
                if ($isDir) { New-Item -ItemType Directory -Path $target -Force | Out-Null; continue }
                New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                $in = $e.Open(); $out = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
                try {
                    $buf = [byte[]]::new(81920); $n = [long]0
                    while (($r = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                        $n += $r; $total += $r
                        if ($n -gt $script:SitZipLimits.FileBytes) { throw "'$(Get-SitShort $key)' is larger than 10 MB" }
                        if ($total -gt $script:SitZipLimits.TotalBytes) { throw 'the package is larger than 50 MB unpacked' }
                        $out.Write($buf, 0, $r)
                    }
                } finally { $in.Dispose(); $out.Dispose() }
                if ($n -gt 1MB -and $e.CompressedLength -gt 0 -and ($n / $e.CompressedLength) -gt $script:SitZipLimits.Ratio) { throw "'$(Get-SitShort $key)' compresses more than $($script:SitZipLimits.Ratio):1 (a zip bomb?)" }
            }
            # files and folders that collide without case ('a' the file and 'A/' the folder)
            $f = @($seen | Where-Object { $_.StartsWith('f:') } | ForEach-Object { $_.Substring(2) }); $d = @($seen | Where-Object { $_.StartsWith('d:') } | ForEach-Object { $_.Substring(2) })
            foreach ($x in $f) { if ($d -contains $x) { throw "'$(Get-SitShort $x)' is both a file and a folder" } }
        } finally { $zip.Dispose() }
    } finally { $ms.Dispose() }
    Get-Item -LiteralPath $Destination
}
function Invoke-SitPackageValidation {
    <#
    .SYNOPSIS
    Validates every saved version still Pending (oldest first, at most -Max per run) and writes each result once.
    .DESCRIPTION
    Each version is unpacked into its own new temp folder (Expand-SitPackageZip), checked with Test-SitPackage, and the
    folder is removed. A zip that cannot be unpacked safely is Failed with finding P004. A package whose source is vendor is
    checked as ScheduleIT's own (-Vendor: the Sit naming, as blocks); every other one as customer code, with the
    install's function prefix from SIT_PACKAGE_PREFIX when it is set.
    .PARAMETER Worker
    Who validated (stored on the version).
    .EXAMPLE
    Invoke-SitPackageValidation -Worker caj-sit-commands -Auth $auth
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Worker, [int]$Max = 20, [string]$Prefix = $env:SIT_PACKAGE_PREFIX, [hashtable]$Auth = @{ Kind = 'Auto' })
    $pending = @(Invoke-SitSql -Auth $Auth -Parameters @{ n = [long]$Max } -Query "SELECT TOP (@n) PackageId, Version FROM sit.package_versions WHERE ValidationState = N'Pending' ORDER BY SavedUtc, PackageId, Version")
    $done = foreach ($p in $pending) {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ('sit-pkg-' + [guid]::NewGuid().ToString('N'))
        try {
            $v = @(Get-SitPackageVersion -PackageId $p.PackageId -Version $p.Version -Auth $Auth)[0]
            $res = try {
                Expand-SitPackageZip -Content ([byte[]]$v.Content) -Destination $dir | Out-Null
                $a = @{ Path = $dir }; if ("$($v.Source)" -eq 'vendor') { $a.Vendor = $true } elseif ($Prefix) { $a.Prefix = $Prefix }
                Test-SitPackage @a
            } catch {
                [pscustomobject]@{ RuleSet = $script:SitPackageRuleSet; Ok = $false; PackageHash = $null; ManifestSha256 = $null
                    Findings = @([pscustomobject]@{ Level = 'block'; Rule = 'P004'; Message = "the zip cannot be unpacked safely: $(($_.Exception.Message -split "`n")[0])"; File = '' }) }
            }
            $state = Set-SitPackageValidation -PackageId $p.PackageId -Version $p.Version -Result $res -ValidatedBy $Worker -Auth $Auth
            Write-SitLog "package $($p.PackageId) $($p.Version): $state ($(@($res.Findings).Count) finding(s))" $(if ($state -eq 'Passed') { 'OK' } else { 'WARN' })
            [pscustomobject]@{ PackageId = $p.PackageId; Version = $p.Version; State = $state }
        } catch { Write-SitLog "package $($p.PackageId) $($p.Version): not validated: $(($_.Exception.Message -split "`n")[0])" WARN }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    @($done)
}

# ---- running an approved package on a server (part 2e) -------------------------------------------------------------
function New-SitPackageTask([string]$Name, $Edit) {
    # a job-list task that runs an approved package: the newest approved version, or the one -version pins
    $id = [string]$Edit.package
    if ($id -cnotmatch '^[a-z0-9][a-z0-9-]{1,62}$') { throw 'a package task names its package id (lower-case letters, digits, -)' }
    $v = [string]$Edit.version
    if ($v -and $v -notmatch '^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$') { throw 'package version must be major.minor.patch, or empty for the newest approved' }
    [ordered]@{ name = $Name; type = 'package'; package = $id; version = $v; continueOnError = [bool]$Edit.continueOnError }
}
function Test-SitPackageOptIn {
    <#
    .SYNOPSIS
    The server's own consent (agent.json, admin-only): $null when this server runs packages as this identity, else why not.
    .DESCRIPTION
    agent.json: "packages": { "enabled": true, "runAs": [ "DOMAIN\\gMSA-x$" ] }. SYSTEM runs a package only when the
    list names it (never by default).
    .EXAMPLE
    Test-SitPackageOptIn -Config (Get-SitAgentConfig) -RunAs 'NT AUTHORITY\SYSTEM'
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$RunAs)
    $pk = if ($Config.PSObject.Properties['packages']) { $Config.packages } else { $null }
    if (-not $pk -or -not $pk.enabled) { return 'this server has not opted in to script packages (agent.json: packages.enabled)' }
    $allowed = @($pk.runAs | Where-Object { $_ } | ForEach-Object { "$_".Trim() })
    $names = @($RunAs.Trim()); if ($RunAs -match '^(NT AUTHORITY\\SYSTEM|SYSTEM)$') { $names = @('SYSTEM', 'NT AUTHORITY\SYSTEM') }
    if (-not @($names | Where-Object { $_ -in $allowed }).Count) { return "this server runs packages only as $(if ($allowed) { $allowed -join ', ' } else { '(nobody listed)' }) (agent.json: packages.runAs), not as $RunAs" }
    $null
}
function Protect-SitRunFolder([string]$Path) {
    # Windows: the run's own folder is readable by this identity, SYSTEM and Administrators only (no inheritance)
    if (-not $IsWindows) { return }
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $inh = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'), [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', $inh, 'None', 'Allow'))
    }
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($Path), $acl)   # .NET Core: no static Directory.SetAccessControl (live 2026-11-27 21:08Z)
}
$script:SitPackageBootstrap = @'
# ScheduleIT package bootstrap (written by the runner for one run; part 2e). FullLanguage: ScheduleIT.Common and
# ScheduleIT's own (vendor) libraries load first and do the .NET work; then the session switches to ConstrainedLanguage
# for good, loads the customer's libraries (-CustomerLibrary) and runs the package's entry script. All of them are
# approved and re-checked. Run parameters pass through as named parameters.
param([string]$Entry, [string]$Common, [string]$Library = '', [string]$CustomerLibrary = '')
$ErrorActionPreference = 'Stop'
# a dry run (SIT_DRYRUN=1, set by the runner on THIS process only) is fixed before any package code loads: a constant the
# package cannot change, read by Test-SitDryRun even if the package clears the environment variable (phase 4)
Set-Variable -Name SitRunDryRun -Value ($env:SIT_DRYRUN -eq '1') -Option Constant -Scope Global
Import-Module $Common -Force
# a container run with a rights profile (ADMIN-UX-1 phase 3): the runner's token for the profile's API(s) only, from a file
# in this run's own home, put into ScheduleIT.Common's token cache and deleted BEFORE any package code loads
if ($env:SIT_TOKENS_FILE) {
    $sitTok = Get-Content -LiteralPath $env:SIT_TOKENS_FILE -Raw | ConvertFrom-Json
    Remove-Item -LiteralPath $env:SIT_TOKENS_FILE -Force; Remove-Item Env:\SIT_TOKENS_FILE
    & (Get-Module ScheduleIT.Common) { param($t) foreach ($e in @($t)) { $script:TokenCache["Auto|||$($e.resource)"] = @{ Token = "$($e.token)"; ExpiresOn = [DateTimeOffset]::FromUnixTimeSeconds([long]$e.expiresOn) } } } $sitTok
    Remove-Variable sitTok
}
foreach ($l in @($Library -split ';' | Where-Object { $_ })) {
    foreach ($f in @(Get-ChildItem -LiteralPath $l -Filter *.ps1 -File -Recurse | Sort-Object FullName)) { . $f.FullName }
}
# the entry and its arguments are fixed BEFORE any customer code loads: a library cannot repoint the run (review 2026-11-29)
Set-Variable -Name SitRunEntry -Value $Entry -Option Constant
Set-Variable -Name SitRunArgs -Value $args -Option Constant   # the same objects: splatting keeps "-Name value" as named
Set-Variable -Name SitRunCustomerLibrary -Value @($CustomerLibrary -split ';' | Where-Object { $_ }) -Option Constant
$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
foreach ($l in $SitRunCustomerLibrary) {
    foreach ($f in @(Get-ChildItem -LiteralPath $l -Filter *.ps1 -File -Recurse | Sort-Object FullName)) { . $f.FullName }
}
& $SitRunEntry @SitRunArgs
'@
function Test-SitDryRunRuleSet([string]$RuleSet) {
    # $true when a version checked under this rule set may run as a dry run: 1.1.0 or newer (empty = 1.0.0); pure
    "$RuleSet".Trim() -match '^\d{1,3}\.\d{1,3}\.\d{1,3}$' -and [version]"$RuleSet".Trim() -ge [version]'1.1.0'
}
function Initialize-SitPackageRun {
    <#
    .SYNOPSIS
    Prepares one run of an approved package: fetched from sit.vPackagesApproved, unpacked into the run's own folder,
    re-checked there (every file's SHA-256 and the code rules), with its libraries; returns how to start it.
    .DESCRIPTION
    Throws the reason to REFUSE the run: no approved version, not a server job, the re-check finds a block, the hash
    differs from the approved one, a library is missing / not approved / not a library.
    .EXAMPLE
    $r = Initialize-SitPackageRun -PackageId get-report -WorkRoot C:\ProgramData\ScheduleIT\work -RunId $runId
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PackageId, [string]$Version, [Parameter(Mandatory)][string]$WorkRoot, [Parameter(Mandatory)][string]$RunId,
        [ValidateSet('server', 'container')][string]$Target = 'server', [string]$RightsProfile, [int]$JobTimeoutMinutes = 0,
        [string]$Prefix = $env:SIT_PACKAGE_PREFIX, [hashtable]$Auth = @{ Kind = 'Auto' },
        [switch]$DryRun,   # phase 4: the version that would run must declare supportsDryRun, else the dry run is refused
        # phase 4, the author-only test run: the version row from Get-SitPackageTestCandidate (NOT approved) - only on a
        # container with profile none; every other check below applies unchanged
        [object]$TestCandidate)
    if ($TestCandidate) {
        if ($Target -ne 'container' -or $RightsProfile -cne 'none') { throw 'a test run runs only in a container without rights (profile none)' }
        if ("$($TestCandidate.PackageId)" -cne $PackageId -or "$($TestCandidate.Version)" -cne $Version) { throw 'the test-run version is not the one named' }
        $cands = @($TestCandidate)
    } else { $cands = @(Get-SitApprovedPackage -PackageId $PackageId -Version $Version -All -Auth $Auth) }
    if (-not $cands) { throw "no approved version of $PackageId$(if ($Version) { " $Version" })" }
    # the "needs input" gate (part 4): the newest approved version whose libraries are approved and whose variables all
    # have usable values runs; a newer one that still waits is named in the log, never run
    $values = Get-SitPackageValues -Auth $Auth
    $waiting = [System.Collections.Generic.List[string]]::new(); $unfit = [System.Collections.Generic.List[string]]::new(); $p = $null; $m = $null; $libSet = @()
    foreach ($c in $cands) {
        $cm = [string]$c.Manifest | ConvertFrom-Json
        if ("$($cm.kind)" -ne 'job') { throw "$PackageId is a $($cm.kind), not a job" }
        # a version that does not fit THIS job (where it runs, its profile, its time limit) is skipped, never run (review A 2026-11-27)
        $nofit = if ($Target -notin @($cm.runsOn)) { "$PackageId $($c.Version) does not run on a $Target (runsOn: $(@($cm.runsOn) -join ', '))" }
            elseif ($Target -eq 'container' -and (Get-SitManifestProfile $cm) -cne $RightsProfile) { "$PackageId $($c.Version) asks for rights profile '$($cm.profile)', this container job runs profile '$RightsProfile'" }
            elseif ($JobTimeoutMinutes -gt 0 -and $cm.limits.timeoutMinutes -and $JobTimeoutMinutes -gt [int]$cm.limits.timeoutMinutes) { "$PackageId $($c.Version) allows at most $([int]$cm.limits.timeoutMinutes) min; the job allows $JobTimeoutMinutes" }
        if ($nofit) { $unfit.Add($nofit); $waiting.Add("$($c.Version) does not fit this job ($nofit)"); continue }
        $cl = @(Get-SitPackageLibraries -Manifest $cm -Pins "$($c.Libraries)" -Values $values -Auth $Auth)
        $why = @(@($cl | Where-Object { -not $_.package } | ForEach-Object { "library $($_.id) $($_.major).x $($_.reason)" }) +
                 @(Get-SitPackageNeeds -PackageId $PackageId -Manifest $cm -Libraries @($cl | Where-Object package) -Values $values | ForEach-Object { "$($_.Name): $($_.Reason)" }))
        if ($why) { $waiting.Add("$($c.Version) needs input ($($why -join '; '))"); continue }
        $p = $c; $m = $cm; $libSet = $cl
        foreach ($x in $cl) { foreach ($n in $x.notes) { $waiting.Add($n) } }   # a newer library that is not used yet, and why
        break
    }
    if (-not $p) { if ($unfit.Count -eq $waiting.Count) { throw $unfit[0] }; throw "needs input: $(@($waiting | Where-Object { $_ -notmatch 'does not fit this job' })[0])" }
    if ($DryRun -and $m.supportsDryRun -ne $true) { throw "dry run refused: $PackageId $($p.Version) does not support a dry run (its manifest has no ""supportsDryRun"": true)" }
    # only a version checked under rule set 1.1.0 or newer: S024 (no direct web call that would bypass the dry run) blocks
    # there, it only warns under 1.0.0 (review 1.2.16 L)
    if ($DryRun -and -not (Test-SitDryRunRuleSet "$($p.ValidationRuleSet)")) { throw "dry run refused: $PackageId $($p.Version) was checked under rule set $(if ("$($p.ValidationRuleSet)") { "$($p.ValidationRuleSet)" } else { '1.0.0' }); a dry run needs 1.1.0 or newer (save it again to have it checked under the current rules)" }
    if ($RunId -notmatch '^[A-Za-z0-9._-]+$') { throw 'bad run id' }
    $dir = Join-Path $WorkRoot $RunId
    if (Test-Path -LiteralPath $dir) { throw "the run folder $dir exists already" }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {   # a refused run never leaves unpacked code behind (review A 2026-11-27)
    Protect-SitRunFolder $dir
    $check = { param($Bytes, $Into, $What, $Hash, $Source, $RuleSet)   # checked the way it was validated: a vendor package with the vendor rules, under the rule set it was approved with
        Expand-SitPackageZip -Content $Bytes -Destination $Into | Out-Null
        $a = @{ Path = $Into; RuleSet = $(if ("$RuleSet" -match '^\d{1,3}\.\d{1,3}\.\d{1,3}$') { "$RuleSet" } else { '1.0.0' }) }; if ("$Source" -eq 'vendor') { $a.Vendor = $true } elseif ($Prefix) { $a.Prefix = $Prefix }
        $r = Test-SitPackage @a
        $b = @($r.Findings | Where-Object Level -eq 'block')
        if (-not $r.Ok) { throw "$What fails the re-check at run time: $(if ($b) { "$($b[0].Rule) $($b[0].Message)" } else { 'not valid' })" }
        if ($r.PackageHash -cne "$Hash".Trim()) { throw "$What is not the approved package (hash $($r.PackageHash.Substring(0, 12)) vs approved $("$Hash".Trim().Substring(0, 12)))" }
    }
    $pkgDir = Join-Path $dir 'pkg'
    & $check ([byte[]]$p.Content) $pkgDir "$PackageId $($p.Version)" $p.PackageHash $p.Source $p.ValidationRuleSet
    # ScheduleIT's own (vendor) libraries load in FullLanguage, before the switch; every other library loads after it, in
    # ConstrainedLanguage like the job (design review 2026-11-28, security 4)
    $libs = [System.Collections.Generic.List[string]]::new(); $custLibs = [System.Collections.Generic.List[string]]::new(); $libInfo = [System.Collections.Generic.List[string]]::new()
    foreach ($u in $libSet) {
        $lid = $u.id; $l = $u.package
        if ("$($l.Kind)" -ne 'library') { throw "$lid is not a library" }
        $ld = Join-Path (Join-Path $dir 'lib') $lid
        & $check ([byte[]]$l.Content) $ld "library $lid $($l.Version)" $l.PackageHash $l.Source $l.ValidationRuleSet
        if ("$($l.Source)" -eq 'vendor') { $libs.Add($ld); $libInfo.Add("$lid $($l.Version)") } else { $custLibs.Add($ld); $libInfo.Add("$lid $($l.Version) (ConstrainedLanguage)") }
    }
    $entry = Join-Path $pkgDir ([string]$m.entry)
    if (-not [IO.Path]::GetFullPath($entry).StartsWith([IO.Path]::GetFullPath($pkgDir), [StringComparison]::Ordinal)) { throw 'the entry is outside the package' }
    $boot = Join-Path $dir 'sit-bootstrap.ps1'
    Set-Content -LiteralPath $boot -Value $script:SitPackageBootstrap -Encoding utf8NoBOM
    # the run's values (no secret: a secretRef stays a reference; the job's identity resolves it via Get-SitVariable)
    $rv = New-SitRunValues -PackageId $PackageId -Manifest $m -Libraries @($libSet | ForEach-Object { @{ id = $_.id; manifest = $_.manifest } }) -Values $values
    $valuesFile = Join-Path $dir 'sit-values.json'
    Set-Content -LiteralPath $valuesFile -Value ($rv | ConvertTo-Json -Depth 8) -Encoding utf8NoBOM
    $secretRefs = @(foreach ($k in $rv.values.Keys) { if ($rv.values[$k].type -eq 'secretRef' -and $rv.values[$k].value) { $rv.values[$k].value } })
    [pscustomobject]@{ Dir = $dir; PackageDir = $pkgDir; Entry = $entry; Bootstrap = $boot; Libraries = @($libs); CustomerLibraries = @($custLibs); LibraryInfo = @($libInfo)
        Version = $p.Version; PackageHash = "$($p.PackageHash)".Trim(); ApprovedBy = $p.ApprovedBy; SingleAdmin = [bool]$p.SingleAdmin
        ValuesFile = $valuesFile; SecretRefs = @($secretRefs); Waiting = @($waiting)
        DryRun = [bool]$DryRun; SupportsDryRun = ($m.supportsDryRun -eq $true); Test = [bool]$TestCandidate }
    } catch { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue; throw }
}

# ---- variables + "needs input" (part 4) ------------------------------------------------------------------------------
# Values live in sit.package_values: (Scope, Name) -> Type + Value (JSON). Scope '#customer' = shared Customer.* values,
# '#enum' = shared lists (Enum.Name), else the declaring package's id. ONE rule decides "needs input" (Get-SitPackageNeeds):
# the worker records it per approved version (sit.package_needs, shown by the portal) and the runner applies it at start.
function Test-SitValue {
    <#
    .SYNOPSIS
    $null when a value fits its declared type (and its enum / choices), else why not.
    .EXAMPLE
    Test-SitValue -Type enum -Value 'Test' -Enum @('Production', 'Test')
    #>
    param([Parameter(Mandatory)][string]$Type, $Value, [string[]]$Enum, [string[]]$Choices)
    if ($null -eq $Value) { return 'no value' }
    switch ($Type) {
        'string'     { if ($Value -isnot [string] -or -not $Value.Trim()) { 'not a text' } }
        'int'        { if (-not ($Value -is [int] -or $Value -is [long]) -and "$Value" -notmatch '^-?\d{1,18}$') { 'not a whole number' } }
        'bool'       { if ($Value -isnot [bool]) { 'not yes / no' } }
        'list'       { if ($Value -is [string] -or $Value -isnot [System.Collections.IEnumerable]) { 'not a list' } }
        'choice'     { if ("$Value" -cnotin @($Choices)) { "not one of the choices ($(@($Choices) -join ', '))" } }
        'enum'       { if (-not $Enum) { 'its list is not defined' } elseif ("$Value" -cnotin $Enum) { "not one of $(@($Enum) -join ', ')" } }
        'connection' { if (-not ($Value.kind -and $Value.target)) { 'a connection names its kind and target' } }
        'secretRef'  { if (-not ($Value.vault -and $Value.name) -or "$($Value.vault)" -notmatch '^[A-Za-z0-9-]{3,24}$' -or "$($Value.name)" -notmatch '^[A-Za-z0-9-]{1,127}$') { 'a secret reference names a Key Vault and a secret name' } }
        'enumList'   { if ($Value -is [string] -or $Value -isnot [System.Collections.IEnumerable] -or -not @($Value).Count) { 'a list of at least one value' } }
        default      { "unknown type '$Type'" }
    }
}
function Get-SitPackageValues {
    # every value as a hashtable 'scope|name' -> @{ Type; Value (decoded) }
    param([hashtable]$Auth = @{ Kind = 'Auto' })
    $h = @{}
    foreach ($r in @(Invoke-SitSql -Auth $Auth -Query 'SELECT Scope, Name, Type, Value FROM sit.package_values')) {
        $v = if ($null -eq $r.Value) { $null } else { try { ConvertFrom-Json -InputObject ([string]$r.Value) -NoEnumerate } catch { $null } }
        $h["$($r.Scope)|$($r.Name)"] = @{ Type = [string]$r.Type; Value = $v }
    }
    $h
}
function Set-SitPackageValue {
    <#
    .SYNOPSIS
    Sets one value (the history keeps every change). -Value $null clears it.
    .EXAMPLE
    Set-SitPackageValue -Scope '#customer' -Name Customer.TenantDomain -Type string -Value 'contoso.com' -By alice@x
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Type, $Value, [Parameter(Mandatory)][string]$By, [hashtable]$Auth = @{ Kind = 'Auto' })
    if ($null -ne $Value -and $Type -notin 'enum', 'choice') { $why = Test-SitValue -Type $Type -Value $Value; if ($why) { throw "$Name : $why" } }   # enum / choice: checked against their list by Get-SitPackageNeeds
    if (-not $PSCmdlet.ShouldProcess("$Scope/$Name", 'set value')) { return }
    $json = if ($null -eq $Value) { $null } else { ConvertTo-Json -InputObject $Value -Depth 6 -Compress }
    Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ s = $Scope; n = $Name; t = $Type; v = $json; by = $By } -Query @'
UPDATE sit.package_values SET Type = @t, Value = @v, UpdatedBy = @by, UpdatedUtc = SYSUTCDATETIME() WHERE Scope = @s AND Name = @n;
IF @@ROWCOUNT = 0 INSERT sit.package_values (Scope, Name, Type, Value, UpdatedBy) VALUES (@s, @n, @t, @v, @by);
'@ | Out-Null
}
function Get-SitPackageNeeds {
    <#
    .SYNOPSIS
    What a job package (with its libraries) still needs: one entry per variable without a usable value. Empty = Ready.
    .DESCRIPTION
    A required variable needs a value (or a default); a value must fit its type, enum and choices; Customer.* values are
    shared; a library's variables count for every job that uses it; two packages declaring the same name is a conflict.
    .EXAMPLE
    Get-SitPackageNeeds -PackageId get-report -Manifest $m -Libraries @(@{ id = 'lib-mail'; manifest = $lm }) -Values (Get-SitPackageValues)
    #>
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)]$Manifest, [object[]]$Libraries = @(), [Parameter(Mandatory)][hashtable]$Values)
    $out = [System.Collections.Generic.List[object]]::new(); $seen = @{}
    $sets = @(@{ id = $PackageId; manifest = $Manifest }) + @($Libraries)
    foreach ($s in $sets) {
        foreach ($v in (Get-SitList $s.manifest.variables)) {
            $name = [string]$v.name; $shared = [bool]$v.shared -or $name -like 'Customer.*'
            $scope = if ($shared) { '#customer' } else { [string]$s.id }
            if ($seen.ContainsKey($name)) { if (-not $shared -and $seen[$name] -ne $scope) { $out.Add([pscustomobject]@{ Name = $name; Scope = $scope; Type = [string]$v.type; Reason = "declared by both $($seen[$name]) and $scope" }) }; continue }
            $seen[$name] = $scope
            $type = if ($v.type) { [string]$v.type } else { 'string' }
            $row = $Values["$scope|$name"]
            $has = $row -and $null -ne $row.Value
            if (-not $has) {
                if ($null -ne $v.default) { continue }
                if ($shared -or $v.required) { $out.Add([pscustomobject]@{ Name = $name; Scope = $scope; Type = $type; Reason = 'no value' }) }
                continue
            }
            $enum = if ($type -eq 'enum') { $e = $Values["#enum|$($v.enum)"]; if ($e) { @($e.Value | ForEach-Object { "$_" }) } } else { $null }
            $why = Test-SitValue -Type $type -Value $row.Value -Enum $enum -Choices @($v.choices)
            if ($why) { $out.Add([pscustomobject]@{ Name = $name; Scope = $scope; Type = $type; Reason = $why }) }
        }
    }
    @($out)
}
function Get-SitPackageLibraries {
    # Each library a job version uses (by major): the newest version that the JOB'S APPROVAL holds (-Pins, the view's
    # Libraries: the library versions approved when the job was approved) and that is ready itself (-Values: its own
    # variables have usable values). A newer one is named in .notes: approved after the job (it waits for the job's next
    # approval) or still needing input. No usable version: .package is $null and .reason says why. (Design review
    # 2026-11-28: libraries fall back like jobs, and are pinned to the job's approval.)
    param([Parameter(Mandatory)]$Manifest, [string]$Pins, [hashtable]$Values, [hashtable]$Auth = @{ Kind = 'Auto' })
    $pinned = @(if ($Pins.Trim()) { $Pins | ConvertFrom-Json })
    foreach ($u in (Get-SitList $Manifest.uses)) {
        $id = [string]$u.library; $major = [int]$u.major
        $all = @(Get-SitApprovedPackage -PackageId $id -Major $major -All -Auth $Auth)
        $notes = [System.Collections.Generic.List[string]]::new(); $pick = $null; $pickM = $null
        foreach ($l in $all) {
            $pin = @($pinned | Where-Object { "$($_.Library)" -ceq $id -and "$($_.Version)" -ceq "$($l.Version)" -and "$($_.PackageHash)".Trim() -ceq "$($l.PackageHash)".Trim() })
            if (-not $pin) { $notes.Add("library $id $($l.Version) is not approved with this job version: approve the job again to use it"); continue }
            $lm = [string]$l.Manifest | ConvertFrom-Json
            if ($Values) {
                $n = @(Get-SitPackageNeeds -PackageId $id -Manifest $lm -Values $Values)
                if ($n) { $notes.Add("library $id $($l.Version) needs input ($(@($n | ForEach-Object { "$($_.Name): $($_.Reason)" }) -join '; '))"); continue }
            }
            $pick = $l; $pickM = $lm; break
        }
        $reason = if ($pick) { $null } elseif (-not $all) { 'has no approved version' } elseif (@($notes | Where-Object { $_ -match 'needs input' }).Count) { "has no ready version ($($notes[-1]))" } else { 'has no version approved with this job version: approve the job again' }
        [pscustomobject]@{ id = $id; major = $major; package = $pick; manifest = $pickM; notes = @($notes); reason = $reason }
    }
}
function Update-SitPackageNeeds {
    <#
    .SYNOPSIS
    The worker: records for every PASSED version (job or library, approved or not yet) what it still needs
    (sit.package_needs; [] = Ready), so the approver sees what is missing before approving (design review 2026-11-28,
    lifecycle 3).
    .DESCRIPTION
    An approved job is checked with the library versions its approval holds. A job not approved yet is checked with the
    library versions its approval WOULD record now (every approved version of each major it uses). A library is checked
    for its own variables.
    .EXAMPLE
    Update-SitPackageNeeds -Auth $auth
    #>
    [CmdletBinding()]
    param([hashtable]$Auth = @{ Kind = 'Auto' })
    $values = Get-SitPackageValues -Auth $Auth
    $rows = @(Invoke-SitSql -Auth $Auth -Query @'
SELECT v.PackageId, v.Version, p.Kind, v.Manifest, a.Libraries, CASE WHEN a.PackageId IS NULL THEN 0 ELSE 1 END AS Approved
FROM sit.package_versions v JOIN sit.packages p ON p.PackageId = v.PackageId
LEFT JOIN sit.vPackagesApproved a ON a.PackageId = v.PackageId AND a.Version = v.Version
WHERE v.ValidationState = N'Passed' AND p.Withdrawn = 0   -- (the worker has no right on the approvals: never read here)
'@)
    $n = 0
    foreach ($r in $rows) {
        # one bad row never stops the verdicts of the others (review 2026-11-29)
        try {
        $m = [string]$r.Manifest | ConvertFrom-Json
        $need = [System.Collections.Generic.List[object]]::new()
        if ("$($r.Kind)" -eq 'library') {
            foreach ($x in (Get-SitPackageNeeds -PackageId $r.PackageId -Manifest $m -Values $values)) { $need.Add($x) }
        } else {
            $pins = if ([int]$r.Approved) { "$($r.Libraries)" } else { Get-SitPinsNow -Manifest $m -Auth $Auth }
            $libs = @(Get-SitPackageLibraries -Manifest $m -Pins $pins -Values $values -Auth $Auth)
            foreach ($l in $libs | Where-Object { -not $_.package }) { $need.Add([pscustomobject]@{ Name = "$($l.id) $($l.major).x"; Scope = 'library'; Type = 'library'; Reason = $l.reason }) }
            foreach ($x in (Get-SitPackageNeeds -PackageId $r.PackageId -Manifest $m -Libraries @($libs | Where-Object package) -Values $values)) { $need.Add($x) }
        }
        $json = ConvertTo-Json -InputObject @($need) -Depth 4 -Compress
        Invoke-SitSql -NonQuery -Auth $Auth -Parameters @{ id = $r.PackageId; v = $r.Version; m = $json } -Query @'
UPDATE sit.package_needs SET Missing = @m, CheckedUtc = SYSUTCDATETIME() WHERE PackageId = @id AND Version = @v;
IF @@ROWCOUNT = 0 INSERT sit.package_needs (PackageId, Version, Missing) VALUES (@id, @v, @m);
'@ | Out-Null
        $n++
        } catch { Write-SitLog "needs of $($r.PackageId) $($r.Version) not checked: $((("$($_.Exception.Message)") -split "`n")[0])" WARN }
    }
    # a version that is no longer a passed version of a live package has no verdict
    Invoke-SitSql -NonQuery -Auth $Auth -Query "DELETE n FROM sit.package_needs n WHERE NOT EXISTS (SELECT 1 FROM sit.package_versions v JOIN sit.packages p ON p.PackageId = v.PackageId WHERE v.PackageId = n.PackageId AND v.Version = n.Version AND v.ValidationState = N'Passed' AND p.Withdrawn = 0)" | Out-Null
    $n
}
function Get-SitPinsNow {
    <#
    .SYNOPSIS
    What a job version's approval WOULD record now: every approved version of each library major it uses (the view's
    Libraries JSON), so a version not approved yet is checked the way it would run once approved.
    .EXAMPLE
    Get-SitPinsNow -Manifest ($v.Manifest | ConvertFrom-Json)
    #>
    param([Parameter(Mandatory)]$Manifest, [hashtable]$Auth = @{ Kind = 'Auto' })
    $l = foreach ($u in (Get-SitList $Manifest.uses)) {
        foreach ($x in @(Get-SitApprovedPackage -PackageId ([string]$u.library) -Major ([int]$u.major) -All -Auth $Auth | Where-Object { $_ -and "$($_.Kind)" -eq 'library' })) {
            [ordered]@{ Library = [string]$x.PackageId; Version = [string]$x.Version; PackageHash = "$($x.PackageHash)".Trim() }
        }
    }
    ConvertTo-Json -InputObject @($l) -Compress -Depth 3
}
function New-SitRunValues {
    # the run's values file content: every declared variable (job + libraries) with its value or default, and the enums
    # they name. secretRef values stay REFERENCES - the job's identity resolves them (Get-SitVariable).
    param([Parameter(Mandatory)][string]$PackageId, [Parameter(Mandatory)]$Manifest, [object[]]$Libraries = @(), [Parameter(Mandatory)][hashtable]$Values)
    $vals = [ordered]@{}; $enums = [ordered]@{}
    foreach ($s in @(@{ id = $PackageId; manifest = $Manifest }) + @($Libraries)) {
        foreach ($v in (Get-SitList $s.manifest.variables)) {
            $name = [string]$v.name; if ($vals.Contains($name)) { continue }
            $shared = [bool]$v.shared -or $name -like 'Customer.*'
            $row = $Values["$(if ($shared) { '#customer' } else { $s.id })|$name"]
            $type = if ($v.type) { [string]$v.type } elseif ($row) { $row.Type } else { 'string' }
            $val = if ($row -and $null -ne $row.Value) { $row.Value } else { $v.default }
            $vals[$name] = [ordered]@{ type = $type; value = $val }
            if ($type -eq 'enum' -and $v.enum -and $Values["#enum|$($v.enum)"]) { $enums[[string]$v.enum] = @($Values["#enum|$($v.enum)"].Value) }
        }
    }
    [ordered]@{ values = $vals; enums = $enums }
}

# ---- a container package runs as another user (part 3 isolation; owner 2026-11-27 "Separate user in container") -----
# The runner (root in the sit-pkgrun image, holding the profile's managed identity) has already read everything the run
# needs. The package is started as uid/gid 65534 (nobody), no groups, no new privileges, with a CLEARED environment that
# names only plain values: no IDENTITY_ENDPOINT / IDENTITY_HEADER / AZURE_CLIENT_ID / SIT_SQL reaches it, and another uid
# cannot read the runner's /proc/<pid>/environ. Without root or setpriv the run is refused - never run unisolated.
$script:SitIsolationUid = 65534
function New-SitIsolationCommand {
    <#
    .SYNOPSIS
    The exact command line that starts a package as the unprivileged user with a cleared environment (pure; tested).
    .EXAMPLE
    New-SitIsolationCommand -Pwsh /usr/bin/pwsh -Bootstrap b.ps1 -Entry Main.ps1 -Common c.psm1 -Library '' -ValuesFile v.json -RunHome /tmp/h
    #>
    param([Parameter(Mandatory)][string]$Pwsh, [Parameter(Mandatory)][string]$Bootstrap, [Parameter(Mandatory)][string]$Entry, [Parameter(Mandatory)][string]$Common,
        [string]$Library = '', [string]$CustomerLibrary = '', [Parameter(Mandatory)][string]$ValuesFile, [Parameter(Mandatory)][string]$RunHome, [string]$Setpriv = '/usr/bin/setpriv', [string]$EnvExe = '/usr/bin/env',
        [System.Collections.IDictionary]$RunParams, [string]$TokensFile,
        # the customer trust layer's TEMPLATE env the package keeps (CUSTOMER-TRUST-LAYER-1; lane l40a): Get-SitTrustPassEnv -
        # SSL_CERT_DIR / NODE_EXTRA_CA_CERTS only, with the layer's own non-secret paths; none while the layer is off
        [string[]]$PassEnv = @(),
        [switch]$DryRun)   # phase 4: SIT_DRYRUN=1 on the PACKAGE's process only (never the runner's: its own records must be written)
    $u = $script:SitIsolationUid
    $envList = @('PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin', "HOME=$RunHome", "TMPDIR=$RunHome", "SIT_VARIABLES_FILE=$ValuesFile",
        'POWERSHELL_TELEMETRY_OPTOUT=1', 'DOTNET_CLI_TELEMETRY_OPTOUT=1', 'DOTNET_NOLOGO=1', 'TZ=Europe/Copenhagen')
    if ($DryRun) { $envList += 'SIT_DRYRUN=1' }
    foreach ($pe in @($PassEnv | Where-Object { $_ })) { if ("$pe" -cnotmatch '^(SSL_CERT_DIR|NODE_EXTRA_CA_CERTS)=[/A-Za-z0-9._:-]{1,200}$') { throw "'$pe' is not an environment value a package may keep" }; $envList += "$pe" }
    # a profile's API token (phase 3): only the PATH of a file in the run's own home, read and deleted by the bootstrap
    if ($TokensFile) { if (-not $TokensFile.StartsWith($RunHome.TrimEnd('/') + '/', [StringComparison]::Ordinal)) { throw 'the tokens file must be in the run home' }; $envList += "SIT_TOKENS_FILE=$TokensFile" }
    # run parameters (ADMIN-UX-1 phase 3 fix; already allow-listed by the job, Test-SitRunParams): as on a server, the entry
    # gets each as a named parameter (-Name value: separate arguments, never a command line) and as SIT_PARAM_<NAME>. A name
    # that is the bootstrap's own parameter (or a prefix of one) could rebind it, so it is refused here as well.
    $pArgs = @()
    foreach ($k in @(if ($RunParams) { $RunParams.Keys })) {
        $n = "$k"; $v = [string]$RunParams[$k]
        if ($n -notmatch '^[A-Za-z][A-Za-z0-9_]{0,31}$' -or $v -match '[\r\n\x00`"'']') { throw "run parameter '$n' is not allowed" }
        if (@($script:SitBootstrapParams | Where-Object { $_.StartsWith($n, [StringComparison]::OrdinalIgnoreCase) })) { throw "run parameter '$n' is a name the package bootstrap uses itself" }
        $envList += "SIT_PARAM_$($n.ToUpperInvariant())=$v"; $pArgs += @("-$n", $v)
    }
    @($Setpriv, "--reuid=$u", "--regid=$u", '--clear-groups', '--no-new-privs', '--', $EnvExe, '-i') + $envList +
        @($Pwsh, '-NoProfile', '-NonInteractive', '-File', $Bootstrap, '-Entry', $Entry, '-Common', $Common, '-Library', $Library, '-CustomerLibrary', $CustomerLibrary) + $pArgs
}
function Invoke-SitIsolatedPackage {
    <#
    .SYNOPSIS
    Starts a prepared package run (Initialize-SitPackageRun) as the unprivileged user; streams each output line to -OnLine; returns the exit code.
    .EXAMPLE
    Invoke-SitIsolatedPackage -Run $r -Common /app/ScheduleIT.Common/ScheduleIT.Common.psm1 -OnLine { param($l) Write-Output $l }
    #>
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][string]$Common, [Parameter(Mandatory)][scriptblock]$OnLine, [System.Collections.IDictionary]$RunParams)
    if (-not $IsLinux) { throw 'isolation unavailable: a container package runs only in the Linux runner image' }
    if ((& id -u) -ne '0') { throw 'isolation unavailable: the package runner must start as root (image sit-pkgrun) to run the package as another user' }
    $setpriv = (Get-Command setpriv -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    $envExe = (Get-Command env -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $setpriv -or -not $envExe) { throw 'isolation unavailable: setpriv / env not in the image' }
    # the unprivileged user reads the run (package, libraries, values; no secret in them) and owns only its own home
    $homeDir = Join-Path $Run.Dir 'home'; New-Item -ItemType Directory -Path $homeDir -Force | Out-Null
    & chmod -R 'a+rX' $Run.Dir; if ($LASTEXITCODE) { throw 'chmod of the run folder failed' }
    & chown "$($script:SitIsolationUid):$($script:SitIsolationUid)" $homeDir; if ($LASTEXITCODE) { throw 'chown of the run home failed' }
    & chmod 700 $homeDir
    # a rights profile's API token(s) (phase 3; $Run.Tokens = [{ resource, token, expiresOn }], none under profile 'none'):
    # a file only the package's user reads, in its own home; the bootstrap deletes it before the package's code loads
    $tokFile = $null
    if (@($Run.PSObject.Properties['Tokens'] | Where-Object { $_.Value }).Count) {
        $tokFile = Join-Path $homeDir '.sit-tokens.json'
        Set-Content -LiteralPath $tokFile -Value (ConvertTo-Json -Compress -Depth 3 -InputObject @($Run.Tokens)) -Encoding utf8NoBOM
        & chown "$($script:SitIsolationUid):$($script:SitIsolationUid)" $tokFile; if ($LASTEXITCODE) { throw 'chown of the tokens file failed' }
        & chmod 600 $tokFile
    }
    $cmd = New-SitIsolationCommand -Pwsh (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source -Bootstrap $Run.Bootstrap -Entry $Run.Entry -Common $Common `
        -Library ($Run.Libraries -join ';') -CustomerLibrary (@($Run.CustomerLibraries) -join ';') -ValuesFile $Run.ValuesFile -RunHome $homeDir -Setpriv $setpriv -EnvExe $envExe -RunParams $RunParams -TokensFile $tokFile -PassEnv @(Get-SitTrustPassEnv) `
        -DryRun:([bool]($Run.PSObject.Properties['DryRun'] -and $Run.DryRun))
    $psi = [Diagnostics.ProcessStartInfo]::new($cmd[0]); foreach ($a in $cmd[1..($cmd.Count - 1)]) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $homeDir   # the package writes only in its own home (HOME / TMPDIR); its code folder is read-only to it
    $p = [Diagnostics.Process]::Start($psi)
    # both streams line by line, polled on THIS thread (no script block on another thread); at most 10000 lines of each
    # are passed on - the rest is drained and counted, so a package cannot flood the runner's memory or the log
    $outT = $p.StandardOutput.ReadLineAsync(); $errT = $p.StandardError.ReadLineAsync(); $outDone = $false; $errDone = $false; $nOut = 0; $nErr = 0
    while (-not ($outDone -and $errDone)) {
        $got = $false
        if (-not $outDone -and $outT.IsCompleted) { $l = $outT.Result; if ($null -eq $l) { $outDone = $true } else { if (++$nOut -le 10000) { & $OnLine $l }; $outT = $p.StandardOutput.ReadLineAsync(); $got = $true } }
        if (-not $errDone -and $errT.IsCompleted) { $l = $errT.Result; if ($null -eq $l) { $errDone = $true } else { if (++$nErr -le 10000) { & $OnLine "[stderr] $l" }; $errT = $p.StandardError.ReadLineAsync(); $got = $true } }
        if (-not $got) { Start-Sleep -Milliseconds 50 }
    }
    $p.WaitForExit()
    if ($nOut -gt 10000 -or $nErr -gt 10000) { & $OnLine "[scheduleit] the package wrote $nOut output and $nErr error line(s); only the first 10000 of each are kept" }
    $p.ExitCode
}

# ---- author-only test runs (ADMIN-UX-1 phase 4; owner-approved 2026-12-01: "test runs before approval: by the author
# only, in a container with no rights, never scheduled") --------------------------------------------------------------
# The portal (web/src/Program.cs, POST /api/packages/{id}/{version}/test-run, twin: TestRuns.Refusal in web/src/Roles.cs)
# checks the same rules before it queues the request; the shared runner (phase 3, cloud/jobs/sit/Invoke-SitPackageRun.ps1)
# calls THIS function again before it runs anything, because it must never trust the queue alone.
function Test-SitTestRunRequest {
    <#
    .SYNOPSIS
    $null when an author-only test run of a checked, not yet approved version may start on this runner; else why not.
    .DESCRIPTION
    Pure. The request is the shared runner's message: { test: true, package, version, requestedBy } (never a
    scheduledUtc). Refused unless: the runner's profile is 'none' (no rights at all); the version is a job package that
    runs in a container with profile 'none'; its check Passed; it has NO decision (approved, rejected or revoked) and is
    not withdrawn; the requester is the person who saved it; and it had no test run before (one per version).
    .PARAMETER Request
    The queue message (test, package, version, requestedBy, scheduledUtc).
    .PARAMETER Version
    The saved version row: PackageId, Version, Manifest (JSON text), SavedBy, ValidationState, Withdrawn.
    .PARAMETER Decisions
    The version's decisions (sit.package_approvals rows); any decision refuses the test run.
    .PARAMETER RunnerProfile
    The rights profile of the runner that got the message.
    .PARAMETER PreviousTestRuns
    How many test runs this version had already.
    .EXAMPLE
    Test-SitTestRunRequest -Request $msg -Version $row -Decisions @() -RunnerProfile none
    #>
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)]$Version, [object[]]$Decisions = @(), [Parameter(Mandatory)][string]$RunnerProfile, [int]$PreviousTestRuns = 0)
    $r = [pscustomobject]$Request; $v = [pscustomobject]$Version
    $get = { param($o, $n) $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } }
    if ((& $get $r 'test') -ne $true) { return 'not a test-run request' }
    if ("$(& $get $r 'scheduledUtc')" -or "$(& $get $r 'trigger')" -eq 'schedule') { return 'a test run is never scheduled' }
    if ($RunnerProfile -cne 'none') { return "a test run runs only on the runner without rights (profile none), not on '$(Get-SitShort $RunnerProfile)'" }
    if ("$(& $get $r 'package')" -cne "$(& $get $v 'PackageId')" -or "$(& $get $r 'version')" -cne "$(& $get $v 'Version')") { return 'the request does not name this version' }
    if ([bool](& $get $v 'Withdrawn')) { return 'the package is withdrawn' }
    if ("$(& $get $v 'ValidationState')" -cne 'Passed') { return "only a version whose check passed can be test-run (this one is $(Get-SitShort (& $get $v 'ValidationState')))" }
    if (@($Decisions | Where-Object { $_ }).Count) { return 'the version has a decision already: a test run is for a version that waits for approval' }
    $who = ("$(& $get $r 'requestedBy')" -replace '\s*\(web\)$', '').Trim()
    if (-not $who -or $who -ne "$(& $get $v 'SavedBy')".Trim()) { return 'only the person who saved this version can test-run it' }   # -ne ignores case, like the database's never-the-saver rule
    $mt = & $get $v 'Manifest'
    $m = try { if ($mt -is [string]) { $mt | ConvertFrom-Json } else { $mt } } catch { $null }
    if (-not $m) { return 'the manifest cannot be read' }
    if ("$($m.kind)" -ne 'job') { return 'only a job package can be test-run' }
    if ('container' -notin @($m.runsOn)) { return 'a test run runs in a container: the manifest must allow runsOn container' }
    if ((Get-SitManifestProfile $m) -cne 'none') { return "a test run has no rights: the manifest asks for profile '$(Get-SitShort $m.profile)', only 'none' can be test-run" }
    if ($PreviousTestRuns -ge 1) { return 'this version had its test run already (one per version: save a new version to test again)' }
    $null
}
