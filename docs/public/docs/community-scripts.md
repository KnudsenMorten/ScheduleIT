
ScheduleIT Community is free and needs no license. It installs in your own Azure subscription, in one resource group, with the same installer, the same portal, the same sign-in and the same updates as Pro. Only the licensed features differ: Community runs your jobs on up to 2 Windows servers, and the Pro features (script packages, jobs in Azure, advanced scheduling and alerting, run with options) are shown but not available. See [Editions compared](features-platform#editions-compared).

This page lists every script in the Community download that a person runs: what it is for, when you run it and the rights it needs. Every script runs in PowerShell 7, signs you in through your browser (never with a device code) and needs no PowerShell module and no Azure CLI: Azure and Microsoft Graph are called over REST.

## How the pieces fit

| Step | What runs | Where the result goes |
|---|---|---|
| Install | The installer, once | One resource group in your subscription: the portal, the database, ScheduleIT's own jobs in Azure and their identities |
| Add a server | The agent installer, once per server | A Windows server (an Azure VM or an Azure Arc-enabled server) that runs your jobs |
| Run | Nothing by hand: each server's agent starts its jobs on their schedules | The portal: the Today board, live logs, history, alerts |
| Update | Nothing by hand: the update job | The signed release of your update ring, installed between runs |

After the install everything is done in the portal: jobs, schedules, servers, alerts, users and roles. The scripts below are for what the portal cannot do itself.

## What you need

- An Azure subscription where you are **Owner**, or **Contributor** and **User Access Administrator**.
- In Microsoft Entra ID, **Application Administrator** (or Cloud Application Administrator) and **Privileged Role Administrator**, or a **Global Administrator**, once during the install.
- PowerShell 7 on Windows, and your browser to sign in.
- For each server that runs jobs: an Azure VM with its system-assigned managed identity, or an Azure Arc-enabled server, with PowerShell 7.5 or later.

[Setup](setup#prerequisites) lists the network addresses the install reaches.

## Install

Open PowerShell 7. The install is two lines: line 1 downloads the installer from invardia.com, line 2 runs it with `-Edition Community`:

```powershell
Invoke-WebRequest https://invardia.com/support/sit/Install-ScheduleIT.ps1 -OutFile Install-ScheduleIT.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-ScheduleIT.ps1 -TenantId <tenant id> -SubscriptionId <subscription id> -Edition Community
```

The installer takes the release approved for your update ring from Invardia's signed Community channel and checks it before it uses anything in it: the signature with Invardia's update key built into the installer, then the size and the SHA-256. A Community release is Invardia's signed public release; the installer builds the Community parts from it only after these checks. Every other setting (region, resource group, update ring, alert mail) is a parameter of line 2 with a default - see [Setup](setup#install-two-lines). A stopped install continues where it stopped when you run the same two lines again; every step is safe to repeat.

A Community installation completes from ScheduleIT 1.2.32: the step that deploys the cloud jobs accepts the signed Community release, and the installation reports the version it runs. When that step finds no Community release it can use yet, the installer says so and names the next step: wait until the update job has applied the Community release, then run the same two lines again.

A Community installation takes update ring 2 or 3 (3, the default, gets each release last). The installer records the edition: a later run without `-Edition` keeps it.

**Pro and the 60-day trial** use the same installer and the same line 1 - see [Start a 60-day trial](trial). The Community scripts will also be published on GitHub; this page names the address when they are.

### The install script

| Script | What it is for | When you run it | Rights to run it |
|---|---|---|---|
| `Install-ScheduleIT.ps1` | Install ScheduleIT in your own Azure subscription | Once, to install. Again with the same lines after a stop, or to change a setting | Owner of the subscription (or Contributor + User Access Administrator); Application Administrator and Privileged Role Administrator in Microsoft Entra ID (or a Global Administrator) |

## Add a server

Community includes 2 Windows servers. In the portal, open **Servers > Add server**: the portal shows a one-time code. Then, on the server, in an elevated PowerShell 7:

```powershell
Invoke-WebRequest https://invardia.com/support/sit/Install-SitAgent.ps1 -OutFile Install-SitAgent.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-SitAgent.ps1 -Portal https://<your ScheduleIT portal> -Code <one-time code>
```

The server signs in with its own managed identity: no password or secret is created or stored. The agent is built from the same signed public release, checked the same way as the installer's (signature, size, SHA-256). A third server is refused with a plain message; a Pro license includes more.

| Script | What it is for | When you run it | Rights to run it |
|---|---|---|---|
| `Install-SitAgent.ps1` | Install the ScheduleIT agent on a server and enroll it | Once per server, after **Add server** has shown a one-time code | A local administrator of the server; a ScheduleIT SuperAdmin to sign in |

## Manage jobs from PowerShell (optional)

| Script | What it is for | When you run it | Rights to run it |
|---|---|---|---|
| `ScheduleIT.ps1` | The admin cmdlets: list, export, add, change, delete, run and stop jobs; servers; maintenance windows; job rules; the audit trail | Whenever you prefer PowerShell to the portal | A ScheduleIT role (Reader, Operator or SuperAdmin) |

## Updates

Nothing by hand. ScheduleIT's update job asks Invardia's signed Community channel for the newest release of your ring every 15 minutes. The request is anonymous: no install key, no license and no tenant id. A release is installed only after its signature, size and SHA-256 are checked; an older release than the one you run is refused, and the update is installed between runs. The portal header shows the version and the ring. A release reaches the Community channel when Invardia opens it for rings 2 and 3 - after the earlier rings run it. See [Updates and license](security-design-updates).

## The anonymous heartbeat

Coming in a later release: once an hour a Community installation will send Invardia an anonymous heartbeat: the ScheduleIT version, the edition (Community) and the update ring. It carries no tenant id, no names of people, servers or jobs, no job content and no logs. Invardia uses it only to count the Community installations per version and ring, so a release can be judged before it reaches everyone.

It will be on by default. You can already choose now: add `-NoHeartbeat` to line 2 of the install (or run the two lines again with it), and the installation keeps that choice, so it never sends the heartbeat. Updates keep working either way.

## What Community does not include

- More than 2 Windows servers.
- Script packages and their approval workflow, GitHub delivery and the Developer role.
- Jobs in Azure on a shared runner per rights profile, and so running without a server at all ([Running without a server](cloud-only) is Pro).
- Advanced scheduling (repeating maintenance windows, named calendars, wait for, finish by, catch-up) and advanced alerting (daily digest, quiet hours, findings mails, slow-run alerts, recipients per group).
- Run with options and dry run.

Every security feature is in Community: script approval by fingerprint, no stored passwords, the roles, the audit trail and signed updates.

To move to Pro, order it at invardia.com and run the two Pro lines - see [Start a 60-day trial](trial#move-to-pro). The installation is updated in place and keeps its jobs, servers and history.
