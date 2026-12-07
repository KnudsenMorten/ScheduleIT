#Requires -Version 7.2
<#
  Get-SitSqlServerName.ps1 -- the name of an install's Azure SQL server (framework RESOURCE-NAMING-1: sql-<p>-<t>).
  Dot-sourced by Deploy-SitSql.ps1. An install that already has a server NEVER gets a second one:
    1. the recorded server (the install's facts file, sqlServer) wins, whatever its form;
    2. no record: the one sql-sit* server already in the install's resource group (a lost record, a deploy that stopped);
    3. neither: the standard name sql-sit-<t>.
  Anything unclear is refused: a record that is not a ScheduleIT server name, a recorded server that is not there while
  another one is, more than one server without a record, a suffix that is not 12 hex (a new install, GLOBAL-NAME-TOKEN-1) or 6 hex (an existing one).
  -Existing is required (an empty list is fine), so a caller cannot forget to look.
#>
function Get-SitSqlServerName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Suffix,
        [AllowEmptyString()][string]$Recorded = '',
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Existing
    )
    $form = '^sql-sit-?([0-9a-f]{6}|[0-9a-f]{12})$'   # 6 hex: an existing install; 12 hex: a new one (GLOBAL-NAME-TOKEN-1)
    $have = @($Existing | Where-Object { $_ -match '^sql-sit' } | Sort-Object -Unique)
    if ($Recorded) {
        $name = ($Recorded -split '\.', 2)[0].ToLowerInvariant()
        if ($name -notmatch $form) { throw "the recorded SQL server '$Recorded' is not a ScheduleIT server name - nothing is created" }
        if ($have.Count -and $name -notin $have) { throw "the recorded SQL server $name is not in the resource group, but $($have -join ', ') is - nothing is created; correct sqlServer in the install's facts file" }
        return $name
    }
    if ($have.Count -gt 1) { throw "the resource group has $($have.Count) ScheduleIT SQL servers ($($have -join ', ')) and none is recorded - nothing is created; record the right one as sqlServer in the install's facts file" }
    if ($have.Count -eq 1) {
        if ($have[0] -notmatch $form) { throw "the resource group's SQL server $($have[0]) is not a ScheduleIT server name - nothing is created" }
        return $have[0]
    }
    if ($Suffix -cnotmatch '^([0-9a-f]{6}|[0-9a-f]{12})$') { throw "the install suffix '$Suffix' is not 12 hex (a new install) or 6 hex (an existing one)" }
    "sql-sit-$Suffix"
}
