Scheduled jobs spread over servers, run as accounts with stored passwords, and fail without anyone noticing. ScheduleIT keeps every job in one list, runs each one where it belongs and as the right identity, and tells you when one needs a person.

## What ScheduleIT does

You define a job once: where it runs, what runs, as whom and when. ScheduleIT keeps the job list in its database, starts each run on time on your server or in Azure, checks the script against its approval before it runs, and records the result. Every change to a job is checked, versioned and written to the audit trail.

## Feature areas

| Area | What you get |
|---|---|
| [Jobs and schedules](features-jobs) | The New job form, every schedule type, groups, retries and chains, maintenance windows, schedule rules |
| [Where jobs run](features-where-jobs-run) | Windows servers with the system account or a gMSA, jobs in Azure, moving jobs between servers and accounts |
| [Script packages](features-script-packages) | Versioned scripts and libraries, automatic checks, two-person approval, GitHub delivery, dry run |
| [Monitoring and alerts](features-monitoring) | The Today board, live logs, history, Health, alert mails with alert levels, run problem codes |
| [Platform and editions](features-platform) | Runs in your own Azure, Get Started, the Settings page, editions and license, updates, Help |

## Editions

The Community edition is a complete scheduler on up to 2 of your own Windows servers, without a license. Pro adds script packages and their approval workflow, jobs in Azure, advanced scheduling, advanced alerting and run with options. Security is the same in both editions. In the portal, a Pro capability on a Community installation is shown and labeled "Available in ScheduleIT Pro". [Platform and editions](features-platform#editions-compared) compares them. The same installer installs both: Community with `-Edition Community` (see [Community edition: the scripts you run](community-scripts)), and Pro for a free 60-day trial with `-Edition Trial` (see [Start a 60-day trial](trial)).

Prices are on request from Invardia through [invardia.com](https://invardia.com/).

## Where to go next

- How ScheduleIT protects itself and your servers: [security-design](security-design).
- What runs where: [architecture](architecture).
- How to install it: [setup](setup).
