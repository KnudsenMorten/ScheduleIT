---
title: Architecture and security
updated: 2026-12-06
---

ScheduleIT runs the scheduled work of an IT team - on your Windows servers and in Azure - from one web portal in your own Azure subscription. Nothing of it runs outside your subscription except the small agent on each Windows server you enroll, and that agent only connects out. This page covers ScheduleIT 1.2.28, Community and Pro - they install and run the same way: how the parts fit together, how they sign in, which rights are highly privileged, how updates arrive, what Invardia can see, and how long data is kept.

## At a glance

- **Runs in your own tenant and subscription.** The portal, the database, storage, the container registry, the Key Vault and ScheduleIT's own jobs are installed into one resource group of your subscription. Nothing is hosted by Invardia.
- **Your data stays in your environment.** The job list (every version kept), runs, logs, alerts, roles, settings and the audit trail are kept in your own Azure SQL database and storage account.
- **Only approved code runs.** A server job runs a script only while it matches the fingerprint an administrator approved; a script package runs only while every file matches the hash a second administrator approved.
- **No passwords or secrets.** The portal, each of ScheduleIT's jobs and each server sign in as their own managed identity; server jobs run as the system account or a group managed service account. No ScheduleIT identity has a password or a client secret. Job secrets are references to your own Key Vault.
- **Commands name a job, never a command line.** The portal and the command line send "run this job" or "stop this job"; what runs is what was approved.
- **Servers connect out.** A server needs no inbound port and no public IP address.
- **Signed releases only.** Every release and every security image update is checked against Invardia's signature before it is used.
- **No PowerShell modules to install.** The installer, the jobs and the agent use REST and .NET only.
- **Nothing silent.** Every change, every refusal and every update step is written to an audit trail that ScheduleIT's own parts cannot edit.

## Components

| Component | What it does |
|---|---|
| **Portal** | A web app in Azure Container Apps behind Microsoft's built-in Container Apps sign-in - the only address the internet reaches. By default it starts when someone opens it and costs nothing while nobody uses it; you can keep it running around the clock. It reads the job list, runs, servers and logs, and records commands; it never changes the job list itself. |
| **Azure SQL Database** | The job list with every version, runs, commands, servers, alerts, roles, settings, script packages and their approvals, and the audit trail. Microsoft Entra authentication only; backed up continuously with point-in-time restore. |
| **Storage account** | The run logs, written live while a job runs, the signed releases, and the queues through which run and stop requests reach ScheduleIT's jobs. Shared keys are off. |
| **Key Vault** | Your job secrets (you choose which), and the installation's licence and install key. |
| **Container registry** | Your installation's own images, built in your registry from Microsoft's .NET base images. No admin user. |
| **Update job** | A Container Apps job that applies signed releases, keeps schedules of jobs in Azure, servers' access and the database audit in step, applies the portal availability setting, and gets the licence. |
| **Alert job** | Sends the alert mails from the one alert mailbox, runs the daily checks and sends the health report to Invardia. |
| **Command job** | Carries out run now and stop for jobs in Azure within about a minute, collects package deliveries and answers people searches. |
| **Image patch job** | Applies security image updates inside your installation. It runs only when woken. |
| **Support job** | Opens and closes a support session you allow, through signed database procedures. |
| **Package runners (Pro)** | Shared Container Apps jobs that run approved script packages in Azure, one per rights profile. |
| **Agent** | A small service on each Windows server you enroll (an Azure VM or an Azure Arc-enabled server). It reads the job list, keeps the server's Windows Task Scheduler entries in step with it, starts and stops runs, and sends each run's log and result. Optional: an installation can run all its jobs in Azure. |

## How a job runs on a server

1. The agent reads the job list and keeps the server's Windows Task Scheduler entries in step with it. Task Scheduler is only the timer.
2. At the scheduled time the runner checks each task against its approval - the script's SHA-256, or every file of a package against its approved hash - then runs it as the job's identity, with the job's time limit.
3. Every output line goes to the local log and, every few seconds, to the run's log in Azure, so the portal shows it live.
4. The run's result is recorded once. If Azure cannot be reached, the job still runs: the local record is the truth and the agent sends it later.

A run that passes its time limit is stopped together with every process it started. Scripts run only from the folders the server allows.

## How a job runs in Azure (Pro)

1. At the scheduled time, or on run now, the job's request goes on the queue of the runner for its rights profile.
2. The runner checks the package and its library versions against their approval, every file against its approved hash.
3. The package runs as a separate, unprivileged user with nothing in its environment, so it can never use the runner's own identity, and gets only the values it declared.
4. The log and the result go to the same run history as server runs, with the ScheduleIT version that ran it.

## How the components talk

- People use the portal; the portal writes to the database and puts run and stop requests on a queue. It cannot start a job or change Azure itself.
- Servers and ScheduleIT's jobs read and write the database and storage with their own managed identities.
- Your installation talks to Invardia only outbound, with its own install key: the health report, run records, the licence and the signed releases.
- Invardia's support reaches your installation only through the support app, at the level you choose.

## Identities and rights

| Identity | What it does | Its rights, in plain words |
|---|---|---|
| Portal (managed identity) | The web portal people sign in to | Reads the job list, runs, servers and logs. Writes commands, roles, servers and audit rows. Sends "run" and "stop" requests to one queue. No Microsoft Graph permission, no Azure management right, and no right on its own web app. |
| Update job (managed identity) | Applies signed releases, keeps servers' access in step, keeps the database audit and run limits, applies the portal availability setting, gets the licence | Writes releases into your own storage (never deletes them). Gives a newly enrolled server its storage access - an Azure condition lets it grant only those two data roles, only to service identities, never to itself. Reads and stores only its own three secrets in your Key Vault. Container Apps Contributor on the portal app only. A custom role on the SQL server for the audit setting only. Send-only on the package runners' queues and the image patch queue. |
| Alert job (managed identity) | Alert mails, daily checks, the health report to Invardia | Reads the job data and writes alerts. Sends mail only from the one alert mailbox, limited by Exchange RBAC for Applications. Reads the install key for the health report. |
| Command job (managed identity) | Run now and stop for jobs in Azure, package deliveries, people searches | Starts and stops ScheduleIT's jobs in Azure and sends work to the package runners' queues. With the basic-profile read permission (User.ReadBasic.All: id, name and address only) it looks up people by name; without it, the people ScheduleIT knows still work. |
| Image patch job (managed identity) | Security image updates | Builds images in your own registry and swaps the image of ScheduleIT's own jobs and portal - never the support job. In the database it may only add rows to the release timeline. No Key Vault, Microsoft Graph or storage data right. |
| Support job (managed identity) | Opens and closes a support session you allow | Runs only ScheduleIT's signed support procedures in the database. No Key Vault, Microsoft Graph or control-plane right. |
| Package runners (Pro, managed identities) | Run approved packages in Azure | Only the rights of their profile: none; Microsoft Graph read (users, group members, devices, organisation); Intune read; Reader on the resource groups you choose; or mail from one mailbox you choose. |
| Each server (its own managed identity) | Runs the agent and the jobs on that server | Its Azure VM or Azure Arc managed identity. Writes its own run logs and results, reads releases and its configuration. Cannot change releases or configuration. |

- Every identity's rights are granted from one rights list that ships with each release, and read back after they are granted. A new right is added to that list first, and the release notes say when the installer must run again to grant it.
- Each part also has its own user in the database, made from its Entra identity, with its own database role.
- Your own accounts: the person who installs needs Owner (or Contributor and User Access Administrator) on the subscription, and an Application Administrator and a Privileged Role Administrator in Entra ID - the installer's own temporary Azure roles are removed at the end of the install and read back. Your own security group is the database's Microsoft Entra administrator. Group managed service accounts for Active Directory work are checked by each server before a job may use them; ScheduleIT never grants "Log on as a batch job" itself.

## Highly privileged rights

These rights can change what runs in your installation or what ScheduleIT can reach. Treat the identities and people that hold them like your administrators.

| Who | Highly privileged right | What it could do | How it is limited |
|---|---|---|---|
| Update job | Grants storage data roles to newly enrolled servers | Give a service identity access to the logs and releases | An Azure condition: only those two data roles, only to service identities, never to itself |
| Update job | Container Apps Contributor on the portal app | Change the portal's container app | On the portal's container app only; used to apply the portal availability setting |
| Image patch job | Build images and swap the image of the portal and ScheduleIT's jobs | Change the code those parts run | Acts only on a security image update signed by Invardia and newer than the last one it applied; builds on exactly the base images the update names; proves the result and puts the previous images back otherwise; never touches the support job |
| SQL admin group (your own group) | Database administrator | Read, change or delete anything in the database, including the audit trail | A group you own; never a person directly or the support app. Monitor its members. |
| Support app (only during a session you allow) | Database administrator | As above, for the session | At most 8 hours, enforced in the database; removed and read back at the end; every statement audited |
| Package runner with a mail or Azure profile (Pro) | Send mail from one mailbox, or read the resource groups you choose | Send mail as that mailbox; read those resources' settings | Only approved packages run; the package runs as an unprivileged user that cannot use the runner's identity |
| A group managed service account you add | Whatever you grant it in Active Directory | Act in your domain as that account | Used only by jobs on servers that verified it, running approved scripts |

A person who can change ScheduleIT's resource group (an Owner or Contributor of the subscription) has the same reach as the update job and the image patch job. Treat that right as an administrator right over every job.

## Network

- The portal is the only public HTTPS endpoint, and Microsoft's built-in Container Apps sign-in stands in front of all of it. A request without a valid sign-in never reaches ScheduleIT's code.
- ScheduleIT's jobs in Azure have no inbound endpoint.
- ScheduleIT uses the public endpoints of Azure Storage, Key Vault, Azure SQL and the registry, each protected by Microsoft Entra ID and Azure role-based access control: shared keys are off on storage, SQL accepts Entra sign-in only, Key Vault uses Azure roles, and the registry has no admin user.
- Each server's agent connects out to your Azure resources over HTTPS. Nothing connects in to it.
- The portal, the jobs, storage, the registry and the Key Vault live in one Azure region you choose; the database may live in another. The installer checks both regions before it creates anything.

## Sign-in and access layers

1. **Microsoft Entra ID, through Microsoft's built-in sign-in.** People sign in with their Entra account to the portal's own app registration - single tenant, no client secret. Your Conditional Access policies apply to that sign-in.
2. **The portal checks every token again.** Behind the built-in sign-in, ScheduleIT checks every token with Microsoft's own token library: a signed token, a key Microsoft Entra ID publishes, your tenant, ScheduleIT's own app, and an expiry. The header the platform adds is never trusted on its own, and a refused token gets no error text back.
3. **Roles in ScheduleIT.** Reader, Operator, SuperAdmin - and Developer with Pro. A role is kept under the person's Entra object id, never under an address that can be renamed or reused. Approving a package version needs a sign-in with multifactor authentication. You cannot remove your own SuperAdmin role.
4. **The agent applies.** A change made in the portal is a command; the server's agent checks it with the same rules as the command line and applies or refuses it.
5. **The database.** Each part has its own database role with only the grants it needs. ScheduleIT's own parts may only add audit rows, never change or delete them.

Adding a server needs a signed-in SuperAdmin, a one-time code that expires after 60 minutes, and the server's own managed identity token - a token of your tenant for an application, never for a person.

## Change control

- Every change to the job list is checked, versioned and written to the audit trail with who made it, from where, and the value before and after. Every version of the job list is kept.
- A new job starts deactivated. A changed script is refused until a SuperAdmin approves it again.
- Script packages (Pro) are checked automatically within seconds of each save, never change once saved, and are approved by a second SuperAdmin with multifactor authentication, bound to the version's hash. The database itself refuses an approval by the person who saved the version, unless single-admin mode is on - and then every such approval is marked.
- Run now on a paused server, a start of a job that is already running, or a stop of a job that is not running is refused at the click, with the reason.
- The database audit records every sign-in and every change of roles, permissions, users or tables, and is kept 90 days; the update job puts it back if it differs.

## Updates

- An update job in your installation asks Invardia every 15 minutes for the newest release of its update ring, with its own install key. It checks the release's signature against Invardia's update key, built into ScheduleIT, then its SHA-256 and size, and that it is newer than the one it applied - an older or replayed release is refused - and applies it. The jobs in Azure and the agents check the signature again before they take their part.
- **Update rings:** rings 0, 1 and 2 take each release earlier; ring 3 takes it last and is the default. A release reaches the earlier rings first and rings 2 and 3 once the earlier rings run it. The portal header shows the ring in use.
- **Security image updates:** when Microsoft patches a .NET base image, Invardia releases a security image update on your ring. Your own image patch job rebuilds ScheduleIT's images in your registry on exactly the base images it names, swaps only the image - a running job is never stopped - proves the portal and the next runs, and puts the previous images back if they do not prove it. Every step is on the Security > Release timeline page and in the audit trail.
- A forced update for an urgent fix never installs over a running job: it stops the running runs of your jobs in Azure first and tries again later if one still runs. Jobs on your servers are never touched.
- The agent on each server updates itself from a signed package, refuses an older package and never updates across a major version.
- Some releases bring a new right or a new job that only the installer can grant; the release notes and What's new say so. Running the installer again is safe: every step can be repeated.

## Licensing and integrity

- Community and Pro run the same code in your own subscription; the licence decides which features are on. Every security feature is in both editions.
- The licence is a signed document from Invardia. A Pro installation asks for its licence and gets it, with its install key, once Invardia approves it - nothing is pasted. ScheduleIT checks its signature against licensing keys built into the product (separate from the update key), the product it names, its dates, and that it belongs to your real tenant.
- When a licence lapses, nothing stops: running jobs keep their schedule, run now works and nothing is deleted. A 30-day grace period applies unless the licence names another.

## Invardia's touch points

Invardia has no standing access to your tenant or subscription. Your installation connects out to Invardia with its own install key and sends:

- an hourly health report: the jobs, their last results and next runs, updates, mail and sizing;
- a short record of every job run;
- its setup checks, once a day and whenever something changes - the same checks as the Health page;
- the licence request, and the request for the newest signed release of your update ring.

Logs, scripts, job secrets and your job list stay in your subscription.

**Support access is yours to give and to take back.** You set the support level in the Invardia portal:

| Level | What Invardia's support app may do |
|---|---|
| None | Nothing. Every support request is refused, and the read-only access is taken away. |
| Read | Read ScheduleIT's data in the database. No admin session. |
| Troubleshoot | Read, and open a support session with admin rights when a support case needs it. |
| Setup | As troubleshoot, for setup work. |

An installation you install yourself starts at none. A support session is opened for a ticket, within your level; your installation's support job accepts only a request with a reason, a ticket, who asked and a length of 1 to 8 hours, and a signed database procedure makes the support app a database admin for that session only. When the session ends the admin right is removed and read back, also when Invardia cannot be reached. Every statement the support app runs is audited by Invardia and by the database audit in your installation.

## Data retention

| Data | Kept |
|---|---|
| The job list | Every version, in your database |
| Runs and their records | In your database |
| Full run logs | 180 days, in your storage account |
| Audit trail | Append-only, in your database; kept at least 13 months |
| Database audit | 90 days |
| Script package versions and approvals | Every version and every decision; never changed or deleted |
| Alerts | Open alerts until they clear; resolved alerts listed for 7 days on Health |

Deleting the resource group removes all of it. The scheduled tasks on your servers are removed when you remove a server from the portal.

## Hardening you add

The product cannot do these for you, because they are your tenant's decisions:

1. Require multifactor authentication and a compliant device for ScheduleIT's sign-in app with Conditional Access.
2. Keep the SuperAdmin role to a few named people, and at least two, so that a second person approves packages.
3. Limit the alert mailbox, and the package mailbox if you use one, with Exchange RBAC for Applications to that one mailbox. ScheduleIT checks this every day and sends a security alert if it is not limited.
4. Name a mail check mailbox in Get Started, so the daily check can prove that ScheduleIT sends only from its own mailbox.
5. Keep the support level at none or read, and raise it only for a support case.
6. Treat everyone with Owner or Contributor on ScheduleIT's resource group, and the members of the SQL admin group, as administrators of every job, and monitor them.
7. Allow scripts only from admin-only folders on each server, and keep the server's local administrators few.
