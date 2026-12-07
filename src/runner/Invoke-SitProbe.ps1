#Requires -Version 7.2
<#
  Invoke-SitProbe.ps1 -- the run-as check's probe (ADMIN-UX-1 phase 2). The agent runs it ONCE as the account being
  verified, from the one-off task \ScheduleIT\System\Probe-<account>, and deletes the task afterwards.
  It changes nothing: it reads its own token (whoami /groups and the .NET group list), writes and deletes one temporary
  file in each -Write folder, lists each -Read folder, and writes the result as JSON to -Out (the queue folder).
  Folders are '|'-separated (one argument on the task's command line). Read by Read-SitProbeResult.
#>
param([Parameter(Mandatory)][string]$Out, [string]$Write = '', [string]$Read = '')
$r = [ordered]@{ user = ''; userSid = ''; groupSids = @(); groupsCsv = ''; folders = @(); pwsh = "$($PSVersionTable.PSVersion)"; atUtc = [datetime]::UtcNow.ToString('o') }
try {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent()
    $r.user = $me.Name
    $r.userSid = $me.User.Value   # the agent accepts the result only from the account being checked (Read-SitProbeResult -ExpectedSid)
    $r.groupSids = @($me.Groups | ForEach-Object { $_.Value })
} catch { $r.user = "unknown ($($_.Exception.Message))" }
try { $r.groupsCsv = (& whoami.exe /groups /fo csv /nh 2>&1 | Out-String).Trim() } catch { $r.groupsCsv = '' }
$folders = [System.Collections.Generic.List[object]]::new()
foreach ($d in @($Write -split '\|' | Where-Object { $_ })) {
    $f = Join-Path $d ('probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try { Set-Content -LiteralPath $f -Value 'ScheduleIT run-as probe' -ErrorAction Stop; Remove-Item -LiteralPath $f -Force -ErrorAction Stop; $folders.Add([ordered]@{ path = $d; need = 'write'; ok = $true }) }
    catch { $folders.Add([ordered]@{ path = $d; need = 'write'; ok = $false; error = $_.Exception.Message }) }
}
foreach ($d in @($Read -split '\|' | Where-Object { $_ })) {
    try { $null = Get-ChildItem -LiteralPath $d -ErrorAction Stop | Select-Object -First 1; $folders.Add([ordered]@{ path = $d; need = 'read'; ok = $true }) }
    catch { $folders.Add([ordered]@{ path = $d; need = 'read'; ok = $false; error = $_.Exception.Message }) }
}
$r.folders = $folders.ToArray()
$r | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Out -Encoding utf8
