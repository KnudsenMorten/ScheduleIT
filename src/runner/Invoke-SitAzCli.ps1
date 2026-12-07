#Requires -Version 7.2
<#
  Invoke-SitAzCli.ps1 -- the CUSTOMER's own job runner for the 'azcli' task type (framework NO-AZ: allowed only as this;
  ScheduleIT's own logic never calls az - tests/ScheduleIT.NoAz.Tests.ps1, tests/NoAzGuard.allow.txt). It runs a
  hash-pinned file with one az command per line (without the leading
  'az'; '#' = comment, blank lines ignored). Called by the runner, never directly.
    * a private AZURE_CONFIG_DIR per run (nothing shared with other jobs or people on the server)
    * signs az in with THIS SERVER'S managed identity (Azure VM or Arc) - no secret, no stored login
    * runs the lines in order and stops at the first failing one (exit code = az's)
#>
param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string]$RunId)
$ErrorActionPreference = 'Stop'
$az = (Get-Command az -ErrorAction SilentlyContinue).Source
if (-not $az) { foreach ($p in "$env:ProgramFiles\Microsoft SDKs\Azure\CLI2\wbin\az.cmd", "${env:ProgramFiles(x86)}\Microsoft SDKs\Azure\CLI2\wbin\az.cmd") { if (Test-Path $p) { $az = $p; break } } }
if (-not $az) { Write-Host '[ERROR] Azure CLI (az) is not installed on this server'; exit 2 }
$cfgDir = Join-Path ([IO.Path]::GetTempPath()) "sit-az-$RunId"
New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null
$env:AZURE_CONFIG_DIR = $cfgDir; $env:AZURE_CORE_COLLECT_TELEMETRY = 'false'; $env:AZURE_CORE_ONLY_SHOW_ERRORS = 'true'
try {
    Write-Host "[INFO] az: signing in with this server's managed identity"
    & $az login --identity --allow-no-subscriptions --output none
    if ($LASTEXITCODE) { Write-Host "[ERROR] az login --identity failed (exit $LASTEXITCODE) - does this server have a managed identity with access?"; exit $LASTEXITCODE }
    $n = 0
    foreach ($raw in Get-Content -LiteralPath $File) {
        $line = $raw.Trim(); $n++
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($line -match '^az\s+') { $line = $line.Substring(3) }
        Write-Host "[INFO] line $($n): az $line"
        # the line is split like a command line; the file itself is hash-pinned, so only approved commands run
        $argv = [System.Management.Automation.PSParser]::Tokenize($line, [ref]$null) | Where-Object { $_.Type -ne 'NewLine' } | ForEach-Object { $_.Content }
        & $az @argv
        if ($LASTEXITCODE) { Write-Host "[ERROR] line $n failed (exit $LASTEXITCODE)"; exit $LASTEXITCODE }
    }
    Write-Host '[OK] all az lines succeeded'
    exit 0
} finally {
    & $az logout 2>$null | Out-Null
    Remove-Item -LiteralPath $cfgDir -Recurse -Force -ErrorAction SilentlyContinue
}
