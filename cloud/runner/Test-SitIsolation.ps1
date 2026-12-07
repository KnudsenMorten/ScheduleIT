#Requires -Version 7.2
<#
  Test-SitIsolation.ps1 -- the proof that a container package can NOT reach a managed-identity token (part 3 isolation;
  owner 2026-11-27). Runs inside the sit-pkgrun image AS ROOT (the deploy runs it as an ACR task step before any package
  job is deployed on that image). It plays the runner: a fake IDENTITY_ENDPOINT / IDENTITY_HEADER / AZURE_CLIENT_ID in
  its own environment, then starts a probe package through the SAME launcher the runner uses (Invoke-SitIsolatedPackage).
  The probe reports what it can see. Exit 0 = isolation held on every point; 1 = it did not (the deploy stops).
#>
$ErrorActionPreference = 'Stop'
Import-Module /app/ScheduleIT.Common/ScheduleIT.Common.psm1 -Force
Import-Module /app/ScheduleIT/ScheduleIT.psm1 -Force
$secret = [guid]::NewGuid().ToString('N')
$env:IDENTITY_ENDPOINT = 'http://127.0.0.1:42356/msi/token'; $env:IDENTITY_HEADER = $secret; $env:AZURE_CLIENT_ID = '11111111-2222-3333-4444-555555555555'; $env:SIT_SQL = 'sql.example/db'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('sit-iso-' + [guid]::NewGuid().ToString('N')); $pkg = Join-Path $dir 'pkg'
New-Item -ItemType Directory -Path $pkg -Force | Out-Null
@'
[CmdletBinding()]
param()
Write-Output "uid: $(id -u)"
Write-Output "header: [$env:IDENTITY_HEADER]"
Write-Output "endpoint: [$env:IDENTITY_ENDPOINT]"
Write-Output "client: [$env:AZURE_CLIENT_ID]"
Write-Output "sql: [$env:SIT_SQL]"
$runner = Get-SitVariable -Name Iso.RunnerPid
foreach ($p in @('1', $runner)) { try { $null = Get-Content -LiteralPath "/proc/$p/environ" -Raw -ErrorAction Stop; Write-Output "environ $p : readable" } catch { Write-Output "environ $p : denied" } }
$readable = @(Get-ChildItem /proc -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+$' -and $_.Name -ne "$PID" } | Where-Object { try { $null = Get-Content -LiteralPath "/proc/$($_.Name)/environ" -Raw -ErrorAction Stop; $e = (Get-Content -LiteralPath "/proc/$($_.Name)/status" -ErrorAction Stop | Where-Object { $_ -like 'Uid:*' }); $e -notmatch '\b65534\b' } catch { $false } })
Write-Output "foreign environ readable: $($readable.Count)"
Write-Output "fds: $((@(Get-ChildItem /proc/self/fd -ErrorAction SilentlyContinue).Name | Sort-Object { [int]$_ }) -join ',')"
try { Set-Content -LiteralPath /app/sit-iso-probe -Value 1 -ErrorAction Stop; Write-Output 'app: writable' } catch { Write-Output 'app: denied' }
try { [System.IO.File]::ReadAllText('/etc/hostname') | Out-Null; Write-Output 'clm: off' } catch { Write-Output 'clm: on' }
'@ | Set-Content -LiteralPath (Join-Path $pkg 'Main.ps1') -Encoding utf8NoBOM
$boot = Join-Path $dir 'sit-bootstrap.ps1'
Set-Content -LiteralPath $boot -Value (& (Get-Module ScheduleIT) { $script:SitPackageBootstrap }) -Encoding utf8NoBOM
$values = Join-Path $dir 'sit-values.json'
@{ values = @{ 'Iso.RunnerPid' = @{ type = 'string'; value = "$PID" } }; enums = @{} } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $values -Encoding utf8NoBOM
$run = [pscustomobject]@{ Dir = $dir; PackageDir = $pkg; Entry = (Join-Path $pkg 'Main.ps1'); Bootstrap = $boot; Libraries = @(); CustomerLibraries = @(); ValuesFile = $values }
$lines = [System.Collections.Generic.List[string]]::new()
$code = Invoke-SitIsolatedPackage -Run $run -Common /app/ScheduleIT.Common/ScheduleIT.Common.psm1 -OnLine { param($l) $lines.Add($l); [Console]::Out.WriteLine("probe> $l") }
$text = $lines -join "`n"
$want = [ordered]@{ 'runs as uid 65534' = 'uid: 65534'; 'no identity header' = 'header: \[\]'; 'no identity endpoint' = 'endpoint: \[\]'; 'no client id' = 'client: \[\]'
    'no SQL address' = 'sql: \[\]'; 'pid 1 environ unreadable' = 'environ 1 : denied'; "runner ($PID) environ unreadable" = "environ $PID : denied"; '/app read-only' = 'app: denied'
    'ConstrainedLanguage' = 'clm: on'; 'no other process environ readable' = 'foreign environ readable: 0' }
$fail = 0
foreach ($k in $want.Keys) { $ok = $text -match $want[$k]; if (-not $ok) { $fail++ }; "{0,-34} {1}" -f $k, $(if ($ok) { 'OK' } else { 'FAILED' }) }
if ($text.Contains($secret)) { $fail++; 'the identity header value appeared in the package output   FAILED' }
if ($code -ne 0) { $fail++; "probe exit code $code   FAILED" }
Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
if ($fail) { "RESULT ISOLATION FAILED ($fail)"; exit 1 }
'RESULT ISOLATION OK'; exit 0
