# Start a 60-day trial

> **The 60-day trial opens soon.** It cannot be started at invardia.com yet; this page describes how it will work.

The trial is ScheduleIT Pro for 60 days, in your own tenant and your own Azure subscription. It installs exactly like Pro: the same installer, the same portal and sign-in, the same jobs and settings. Only the license is different - it ends after 60 days. You never paste or upload a license: the installation asks Invardia for it by itself.

## 1. Take the trial at invardia.com

When the trial opens, you start it at [invardia.com](https://invardia.com/) with the tenant you will install into. The trial is for that one tenant.

## 2. Install with -Edition Trial

Two lines in PowerShell 7. Line 1 downloads the installer from invardia.com; line 2 installs, with `-Edition Trial` at the end:

```powershell
Invoke-WebRequest https://invardia.com/support/sit/Install-ScheduleIT.ps1 -OutFile Install-ScheduleIT.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-ScheduleIT.ps1 -TenantId <tenant id> -SubscriptionId <subscription id> -Edition Trial
```

You need the same rights as for any install - see [Setup](setup#prerequisites). Every other setting has the same default as a Pro install.

The installer records the installation as a trial and ends with "Deployed. Waiting for its 60-day trial licence from Invardia." The update job then asks Invardia for the license of your tenant, the same request a Pro installation makes; Invardia recognises the trial it issued for that tenant and hands out the trial license by itself. The installation checks the license - that Invardia signed it, and that it is for ScheduleIT, your tenant and these dates - before it uses it. Nobody has to approve it by hand.

Until the license arrives the portal says it waits for its license, and the Community features work.

## 3. See the trial in the portal

Open **Settings > Edition and licence**. The edition reads Pro, with the day the trial license started and the day it ends, and the servers used against the limit. While the trial runs the header says "Pro trial", and a banner on every page shows the day the trial ends and how many days are left; after the end it says that the trial has ended.

The trial has every Pro feature for one tenant: script packages and their approval, jobs in Azure on the shared runner, advanced scheduling and alerting, run with options and dry run, and the Pro server limit. Everything Community does is there as well and stays there.

## After 60 days

- When the trial license ends, ScheduleIT goes on as Community. The header and **Settings > Edition and licence** say so.
- **Nothing stops and nothing is deleted.** Jobs keep running on their schedules - package jobs and jobs in Azure included - and run now works. Your jobs, servers, packages, settings, history and audit trail stay in your database.
- A new or changed Pro setting and a Pro action need a license again, and the Pro-only alert mails stop. Removing or deactivating Pro configuration is always allowed.
- Servers you enrolled during the trial keep running; a new server beyond the 2 that Community includes is refused.

## Move to Pro

Order Pro at invardia.com. The Pro license arrives the same way the trial did - the installation asks for it by itself, with no new install and no change to the installation. The Pro features work again from the moment it arrives.

To stop altogether, remove the installation - see [Setup](setup#remove-it).

## An installation you already have

- **A Community installation:** run the two lines above with `-Edition Trial`, with the same tenant, subscription and resource group. The installation is updated in place and keeps its jobs, servers and history; it then asks Invardia for the trial license by itself, and takes its updates from the Pro channel from then on.
- **Running the install again later** (after a stop, or to change a setting) keeps the edition the installation has: a run without `-Edition` never turns a trial or Pro installation back into Community.
