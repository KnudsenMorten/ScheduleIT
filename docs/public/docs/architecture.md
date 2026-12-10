ScheduleIT runs in your own Azure subscription. Nothing of it runs outside your subscription except the agent on each Windows server you enroll, and that agent only connects out.

## Components

| Component | What it is |
|---|---|
| **The portal** | A web app in Azure Container Apps with Microsoft's built-in sign-in. By default it starts when someone opens it and costs nothing while nobody uses it; you can keep it running around the clock. |
| **The database** | A managed Azure SQL database with the job list (every version kept), runs, commands, servers, alerts, roles, settings and the audit trail. Microsoft Entra sign-in only; backed up continuously, with point-in-time restore. |
| **Storage** | The run logs, written live while a job runs, and the signed releases. |
| **Key Vault** | Your job secrets, and the installation's license and install key. |
| **Container registry** | Your installation's own images, built in your registry from Microsoft's .NET base images. |
| **The update job** | A job in Azure that applies signed releases, keeps schedules of jobs in Azure, servers and the database in step, and gets the license. |
| **The alert job** | A job in Azure that sends the alert mails and the health report to Invardia. |
| **The command job** | A job in Azure that carries out run now and stop for jobs in Azure, within about a minute. |
| **The image patch job** | A job in Azure that applies security image updates inside your installation. It runs only when woken. |
| **The support job** | A job in Azure that opens and closes a support session you allow. |
| **The package runners (Pro)** | Shared runners in Azure that run approved script packages, one per rights profile. |
| **The agent** | A small service on each enrolled Windows server. It connects out only. Optional: see [Running without a server](cloud-only). |

## How a job runs on a server

1. The agent reads the job list and keeps the server's Windows Task Scheduler entries in step with it. Task Scheduler is only the timer.
2. At the scheduled time the runner checks each task against its approval, then runs it as the job's identity, with the job's time limit.
3. Every output line goes to the local log and, every few seconds, to the run's log in Azure, so the portal shows it live.
4. The run's result is recorded once. If Azure cannot be reached, the job still runs: the local record is the truth and the agent sends it later.

## How a job runs in Azure

1. At the scheduled time, or on run now, the job's request goes on the queue of the runner for its rights profile.
2. The runner checks the package and its library versions against their approval, every file against its approved hash.
3. The package runs as a separate, unprivileged user, with only the values it declared.
4. The log and the result go to the same run history as server runs, with the ScheduleIT version that ran it.

## How the components talk

- People use the portal; the portal writes to the database and puts run and stop requests on a queue.
- Servers and ScheduleIT's jobs read and write the database and storage with their own managed identities.
- Your installation talks to Invardia only outbound, with its own install key: the health report, run records, the license and the signed releases. See [Security design](security-design#what-scheduleit-sends-to-invardia).
- Invardia's support reaches your installation only through the support app, at the level you choose. See [Support access](security-design-support-access).

## Regions

The portal, the jobs, storage, the registry and Key Vault live in one Azure region you choose. The database may live in another region. The installer checks both regions before it creates anything. See [Setup](setup#region-check).

## Network

ScheduleIT uses the public endpoints of Azure Storage, Key Vault, Azure SQL and the registry, each protected by Microsoft Entra ID and Azure role-based access control: shared keys are off on storage, SQL accepts Entra sign-in only, and the registry has no admin user. The portal is reachable over HTTPS behind Microsoft's built-in sign-in. ScheduleIT's jobs in Azure have no inbound endpoint.
