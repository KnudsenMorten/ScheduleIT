Scheduled admin scripts run the quiet work of an IT team: backups, clean-ups, reports, account checks. On a classic desktop scheduler they run as whoever set them up, with stored passwords, and nobody notices when one stops. Invardia ScheduleIT runs the same work from one web portal in your own Azure subscription, with no stored passwords, only approved scripts, and an alert when something goes wrong.

## In short

- **One portal for every job.** Create, run, stop, activate and deactivate one job, many jobs or a whole group, on your Windows servers or in Azure.
- **Only approved scripts run.** A job runs a script only while it matches what an administrator approved. A changed script is held until it is approved again.
- **No stored passwords.** Jobs sign in with managed identities or group managed service accounts.
- **You hear about problems once.** One alert mail per problem, at the alert level you choose, and one mail when it is resolved.

## The problem with classic schedulers

| Problem | What it looks like |
|---|---|
| **Stored passwords** | A job runs as a service account whose password is saved in the scheduler. Rotating it breaks jobs; leaving it is a standing risk. |
| **Scripts change silently** | Anyone who can write to the script folder changes what a job does the next night. Nobody approved the change. |
| **One server, one console** | Each server has its own scheduler. To see what ran, you sign in to each one. |
| **Silent failures** | A job that hangs, or a server that stops, sends nothing. You find out when the backup is missing. |
| **No record** | Who changed a schedule, and when, is not written down anywhere. |

## What ScheduleIT brings

ScheduleIT runs in your own Azure subscription. Its main parts are a web portal, a managed Azure SQL database that holds the job list and the run history, and a few small jobs in Azure that send alerts and apply updates. A small agent runs on each Windows server you enroll. See [Architecture](architecture).

- **Jobs where they belong.** A job runs on one of your Windows servers, as the system account or a group managed service account, or in Azure as an approved script package (Pro). See [Where jobs run](features-where-jobs-run).
- **Scripts pinned to their approval.** Every code file a job loads is pinned by its fingerprint. Script packages (Pro) add automatic checks and approval by a second administrator. See [Script packages](features-script-packages).
- **Every run visible.** A live Today board, live logs, and the run history with duration, exit code, CPU and memory. See [Monitoring and alerts](features-monitoring).
- **Alerts that explain.** Each alert mail says what happened, the likely cause, what ScheduleIT already did and the one next step.
- **Every change on the record.** The audit trail records who changed what, from where, and the value before and after.
- **Updates you can trust.** Releases are signed, and security updates of the images are applied inside your own installation. See [Updates and license](security-design-updates).

## What you get

- **Where it runs.** ScheduleIT is installed into your own Azure subscription and runs as your own managed identities. The Azure resources are on your own Azure bill. See [Setup](setup).
- **How it is installed.** One installer, two lines: your tenant id and your subscription id. The **Get Started** steps that follow are in [Setup](setup#after-the-install-get-started).
- **Servers are optional.** Jobs in Azure run without any server. See [Running without a server](cloud-only).
- **Community edition.** A complete scheduler on up to 2 of your own Windows servers, without a license. See [Community edition: the scripts you run](community-scripts).
- **Try Pro for free.** A 60-day Pro trial installs with the same installer. See [Start a 60-day trial](trial).
- **Pro edition.** Adds script packages and their approval workflow, jobs in Azure, advanced scheduling and alerting, and run with options. Pro includes 5 Windows servers, with packs of 10 more. See [Platform and editions](features-platform#editions-compared).

Prices are on request from Invardia through [invardia.com](https://invardia.com/).

Read on:

- [Features](features): everything ScheduleIT does.
- [Security design](security-design): the identities, rights and controls ScheduleIT uses.
- [Setup](setup): the install, step by step.
