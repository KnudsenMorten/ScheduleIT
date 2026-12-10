The scripts you run, and the codes a run problem can carry.

## Editions

Community and Pro are compared in [Platform and editions](features-platform#editions-compared). The installer's `-Edition` parameter chooses Pro (the default), `Trial` or `Community`: see [Setup](setup#install-two-lines).

## Settings catalog

Every setting, its default and its More info text: [Settings](settings) and the [ScheduleIT settings catalog](https://invardia.com/docs/sit/settings/).

## Setup scripts

| Script | What it does |
|---|---|
| [Install-ScheduleIT.ps1](https://invardia.com/support/sit/Install-ScheduleIT.ps1) | Installs ScheduleIT in your Azure subscription, and runs again to repair or to grant what a new release needs. See [Setup](setup). |
| Install-SitAgent.ps1 | Enrolls a Windows server. The portal shows the command with a one-time code under **Servers > Add server**. |
| [Set-ScheduleITCustomerTrustCa.ps1](https://invardia.com/support/sit/Set-ScheduleITCustomerTrustCa.ps1) | Sets up, or removes, your company's CA certificate for ScheduleIT, for a firewall that inspects TLS. Only with Invardia support. -WhatIf shows the plan first. Run by Invardia support together with you, since 1.2.41. See [Setup](setup#customer-ca-certificate-firewall-tls-inspection). |
| [ScheduleIT.ps1](https://invardia.com/support/sit/ScheduleIT.ps1) | Admin commands for PowerShell 7.5 or later: list, export, add, change, delete, run and stop jobs; servers; maintenance windows; job rules; the audit trail (`Get-SitAudit`). Needs a ScheduleIT role. |

Every script is one self-contained file: PowerShell 7, REST and .NET, no PowerShell modules.

## Run problem codes

Every run problem ScheduleIT reports has a code. The portal, the alert mail and Invardia support use the same codes. Each code below says what happened and what to do.

### sit-run-0001 - A scheduled job failed

One of your scheduled jobs did not finish well: a task stopped with an error or a non-zero exit code. ScheduleIT started it and recorded the result. The run's log in the portal (History, open the run) shows what the task reported.

What to do:

1. Open the run in the portal (History) and read the last lines of its log: they name what the task could not do.
2. Fix the cause in the job's script or its target, then use Run now to check it, or wait for the next scheduled run.

### sit-run-0002 - A task of a scheduled job was not allowed to start

ScheduleIT refused to start a task of one of your scheduled jobs, because what it would run is not approved or not ready: a script was changed after it was approved, a script is missing or outside the allowed folders, or a package version is not approved, not enabled on this server or still needs a setting. The refused task and the tasks after it did not run; tasks before it may have run. The run's log names the reason.

What to do:

1. Open the run in the portal (History) and read why the task was refused.
2. If a script was changed on purpose, a SuperAdmin approves it again (Jobs, tick the job, Re-approve scripts). For a package, a SuperAdmin other than the one who saved it approves the version on the Packages page, or sets the value it still needs.

### sit-run-0003 - A scheduled job ran past its time limit

One of your scheduled jobs ran longer than its time limit, so ScheduleIT stopped it. Work the job had not finished is not done.

What to do:

1. Open the run in the portal and look at its Trend: compare its duration with earlier runs.
2. If the job simply has more work, raise its timeout: open the job, Overview, Properties, Timeout (min). If it hung, find the step that did not answer in the log.

### sit-run-0004 - A scheduled job was stopped

One of your scheduled jobs was stopped while it ran, by a person in the portal or the command line. Work it had not finished is not done. Nothing else is wrong.

What to do:

1. Nothing to do. If the job's work is needed now, use Run now in the portal.

### sit-run-0005 - A scheduled job found something to look at

One of your scheduled jobs ran to the end and reported something a person should look at, for example an item it could not process or a value outside its limits. ScheduleIT's alert mail reports what it found to the people set up for the job's alerts, unless the job's alerts are set to the daily summary only.

What to do:

1. Read the findings in the alert mail or in the run's log in the portal (History, open the run), and act on them.

### sit-run-0006 - ScheduleIT could not start a scheduled job

ScheduleIT could not start one of your scheduled cloud jobs, so nothing of the job ran. This is on ScheduleIT's side, not in your job. The ScheduleIT team is told automatically; the next scheduled run starts as usual once it is solved.

What to do:

1. Nothing to do in your job. If its work is needed now, try Run now in the portal; if that fails the same way, wait for the fix.

This one is on ScheduleIT's side: Invardia is told automatically.

### sit-run-0007 - A scheduled job could not read its secret

ScheduleIT did not start one of your scheduled jobs, because a secret the job needs could not be read from your Azure Key Vault with the server's identity. Nothing of the job ran. The run's log names the secret.

What to do:

1. Open the run in the portal (History) and note the secret its log names.
2. Your Azure administrator checks that the secret exists and is enabled, and that the server's managed identity may read it and reach the vault.

