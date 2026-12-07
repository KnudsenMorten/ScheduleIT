# ScheduleIT

**Job scheduling for Windows servers and Azure, run from your own Azure subscription.** ScheduleIT starts your
PowerShell, Python, command-line and Azure CLI jobs on their schedules, shows every run live and keeps the history,
and tells you when a job fails, runs late or goes silent. It installs in one resource group in your own subscription:
the portal, the database and ScheduleIT's own jobs in Azure. Nothing runs outside your tenant.

Documentation: **https://invardia.com/docs/scheduleit/**

## What it does

- **Jobs and tasks:** a job is an ordered list of tasks with a schedule (daily, weekly, every N minutes in a window,
  days of the month, the first or last workday, manual), retries and chains, and a time limit.
- **Live view:** the Today board, the live log of a running job, the run history and trends, in the portal and from
  PowerShell.
- **Alerts:** a mail when a run fails, is missed or goes silent, to the job's own recipients.
- **Servers:** a small agent on each Windows server (an Azure VM or an Azure Arc-enabled server) runs the jobs as SYSTEM
  or as a group managed service account. The server signs in with its own managed identity: no password or secret is
  created or stored.
- **Security:** a job runs a script only from an allowed folder and only with its approved SHA-256 fingerprint; a
  changed script is refused until it is approved again. Roles (Reader, Operator, SuperAdmin), an append-only audit trail,
  and signed releases checked before they are installed.
- **Updates:** ScheduleIT updates itself from a signed release channel, between runs.

## Editions

| | Community | Pro |
|---|---|---|
| Price | Free, no licence | Licensed per year - https://invardia.com/pricing/ |
| Windows servers | Up to 2 | Included in the licence, more in packs |
| Jobs, schedules, live view, history, alerts, roles, audit, signed updates | Yes | Yes |
| Script packages and their approval workflow | - | Yes |
| Jobs in Azure (a shared runner per rights profile, also without a server) | - | Yes |
| Advanced scheduling (repeating maintenance windows, named calendars, wait for, finish by, catch-up) | - | Yes |
| Advanced alerting (daily digest, quiet hours, findings mails, slow-run alerts, recipients per group) | - | Yes |
| Run with options and dry run | - | Yes |

Every security feature is in Community. Community and Pro are the same installation: a Pro licence switches the Pro
features on, and the installation keeps its jobs, servers and history.

## Install (Community)

You need an Azure subscription where you are Owner (or Contributor and User Access Administrator), Application
Administrator and Privileged Role Administrator in Microsoft Entra ID (or a Global Administrator) once during the
install, and PowerShell 7 on Windows. No PowerShell module and no Azure CLI are needed: you sign in through your browser.

Open PowerShell 7. The install is two lines: line 1 downloads the installer from invardia.com, line 2 runs it with `-Edition Community`:

```powershell
Invoke-WebRequest https://invardia.com/support/sit/Install-ScheduleIT.ps1 -OutFile Install-ScheduleIT.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\Install-ScheduleIT.ps1 -TenantId <tenant id> -SubscriptionId <subscription id> -Edition Community
```

The installer checks the signature, size and SHA-256 of the release before it uses anything in it. A stopped install
continues where it stopped when you run the same two lines again. Then add a server in the portal (**Servers > Add
server**) and run the agent installer it shows on that server.

The scripts a person runs, what they are for and the rights they need:
[Community edition: the scripts you run](docs/public/docs/community-scripts.md). Pro and the 60-day trial use the same
installer: [Start a 60-day trial](docs/public/docs/trial.md).

## What is in this repository

The released source of the ScheduleIT version in `VERSION`: the PowerShell modules (`src/`), ScheduleIT's own jobs in
Azure (`cloud/`), the install and deploy scripts (`deploy/`, `support/`), the portal (`web/`), the public documentation
(`docs/public/`) and the release notes (`RELEASENOTES.md`, `whats-new/`). Install ScheduleIT with the two lines above:
they take the signed release, not this copy.

## Licence

The ScheduleIT Community edition is licensed under the **PolyForm Shield License 1.0.0** - see [LICENSE](LICENSE). In
short: you may use, change and run it, also commercially for your own organisation, but not to provide a product that
competes with it.

This copy also contains the ScheduleIT Pro components, listed in [LICENSE-PRO](LICENSE-PRO). They are switched off by
the licence check and are not licensed under PolyForm Shield: they may be used only with a ScheduleIT Pro licence
(https://invardia.com/pricing/).
