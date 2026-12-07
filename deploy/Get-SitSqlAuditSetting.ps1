#Requires -Version 7.2
<#
  Get-SitSqlAuditSetting.ps1 -- the Azure SQL server's auditing setting (framework SECURITY-BASELINE-1, owner 2026-12-04
  via SI: "most important is that we can troubleshoot in full and can show who made wht change"; the form proven by SI).
  Dot-sourced by Deploy-SitSql.ps1. Since 1.2.22 the ONE copy lives in src/ScheduleIT/ScheduleIT.SqlAudit.ps1, which the
  cloud updater uses too (it converges the same setting on every run); this file only loads it, so the deploy and the
  updater can never set two different forms.
    groups     the framework's 10 (authentication, batches, every role / permission / principal / schema change, and
               every change of the audit itself)
    predicate  the principal-AND-action form: (server_principal_name <> 'a@t' AND ...) OR (action_id <> 541934402 AND
               action_id <> 541934418) - only the left-out identities' batch / RPC-completed events are dropped
    target     Azure Monitor (the install's Log Analytics workspace through the master database's diagnostic setting):
               the destination is unchanged, never a second one; the table kept 90 days.
#>
. (Join-Path $PSScriptRoot '../src/ScheduleIT/ScheduleIT.SqlAudit.ps1')
