A scheduler runs code on your servers and in your cloud every night, as identities with real rights. It has to be held to a higher standard than the jobs it runs. This chapter names each identity, the right it holds, its scope and the control around it.

## The principles

- **It runs in your subscription.** The portal, the database and ScheduleIT's own jobs are installed in your own Azure subscription. Invardia does not host your job list, your logs or your database.
- **One identity per part.** The portal, each of ScheduleIT's jobs in Azure and each server sign in as their own managed identity, with only the rights their work needs. See [Identities](security-design-identities).
- **No passwords or secrets.** No identity has a password or a client secret. The database accepts Microsoft Entra sign-in only. Job secrets are references to your Key Vault.
- **Only approved code runs.** A job runs a script only while it matches its approved fingerprint, and a package only while every file matches its approved hash. See [Approval and audit](security-design-approval-audit).
- **Commands name a job, never a command line.** The portal and the command line send "run this job" or "stop this job"; what runs is what was approved.
- **Servers connect out.** A server needs no inbound port. It can only write its own run logs and results; it reads releases and its configuration but cannot change them.
- **Support only as you allow it.** Invardia's support app keeps no standing admin right in your installation. See [Support access](security-design-support-access).
- **Signed releases only.** Every release and every security image update is checked against Invardia's signature before it is used. See [Updates and license](security-design-updates).
- **Nothing silent.** Every change, every refusal and every update step is written to the audit trail.

Security is never the upsell: everything in this chapter is in both editions.

## Topics

| Page | What it covers |
|---|---|
| [Identities](security-design-identities) | Every identity the product creates or uses, its rights and their scope |
| [Sign-in](security-design-sign-in) | Microsoft's built-in sign-in, the token check, roles and people kept by their Entra object id |
| [Approval and audit](security-design-approval-audit) | Script pins, package approval, the audit trail and the database audit |
| [Support access](security-design-support-access) | The Invardia support app's read access and its just-in-time admin access |
| [Updates and license](security-design-updates) | Signed releases, update rings, security image updates, forced updates, the signed license |

## The internet-facing parts

| Part | Who checks the caller |
|---|---|
| The portal | Microsoft's built-in sign-in for Azure Container Apps in front; unauthenticated traffic never reaches ScheduleIT's code. ScheduleIT then checks every token again with Microsoft's token library. |
| Adding a server | A signed-in SuperAdmin, a one-time code that expires, and the server's own managed identity token. |
| Storage, Key Vault, SQL and the registry | Microsoft Entra tokens and Azure role-based access control. Shared keys are off on the storage account, SQL accepts Entra sign-in only, Key Vault uses Azure roles, and the registry has no admin user. |
| ScheduleIT's jobs in Azure | Container Apps jobs have no inbound endpoint. |
| Other systems | No app-only entry point: the remote trigger was removed in 1.2.31. The portal accepts only a person's sign-in and a server's one-time enrollment. |

ScheduleIT keeps a list of every part reachable from the internet and every piece of its own security code, each marked as a Microsoft feature or ScheduleIT's own code, and reviews it again for every release.

## What ScheduleIT sends to Invardia

Your installation connects out to Invardia with its own install key. It sends:

- an hourly health report: the jobs, their last results and next runs, updates, mail and sizing, the license state (valid, in grace, expired, waiting or unreadable), the Microsoft base images that run, and the last 24 hours of your scheduled runs; since 1.2.33 also whether the database refreshes its statistics and whether the portal is protected by Microsoft's built-in sign-in; since 1.2.35 also the portal's restarts and failed health checks, and a report right after one of your jobs starts or ends (at most once every 15 minutes);
- a short record of every job run, naming the version that ran it;
- once a day a data-health verdict (runs, stuck runs, the job list, the database, the status report and the run results), and a notice when a run is refused or blocked or a server refused the newest job list, and again when that clears: counts and states, a job's name only when exactly one job is held, never a job's output (since 1.2.35);
- its setup report, once a day and whenever something changes: each setup step and control with its state - the same checks as the Health page. Since 1.2.33 it also carries the findings of the daily rights check (a missing or forbidden right of a ScheduleIT identity, the Key Vault's protection settings, and a member of the database admin group who should not be there (a count only, never a name)). A job's identity is judged on its runs within twice the job's own interval (at least a day, at most eight days), so a weekly job is judged too (since 1.2.35). It is on by default (since 1.2.32) and can be switched off when the installation is deployed;
- the license request, once a day a check that the license is still the newest (with proof that the installation holds it; nothing is stored when it is), and the request for the newest signed release of your update ring.

With this, Invardia support sees a failing or stuck job without signing in to your installation. Logs, scripts, job secrets and your job list stay in your subscription. Error text is masked before it leaves your installation (since 1.2.35): common forms of tokens, keys and passwords - also with a prefixed name such as DB_PASSWORD, or in a URL-encoded address - connection secrets and certificate blocks are replaced before error text goes into a run record, a setup step or a report. Since 1.2.36 the masking has fixed bounds - it looks at a name prefix of at most 64 characters and at most 4096 characters of text - so a very long value cannot slow it down.

## Hardening you add

The product cannot do these for you, because they are your tenant's decisions:

1. Require multifactor authentication and a compliant device for ScheduleIT's sign-in app with Conditional Access.
2. Keep the SuperAdmin role to a few named people, and at least two, so that a second person approves packages.
3. Limit the alert mailbox, and the package mailbox if you use one, with Exchange RBAC for Applications to that one mailbox. ScheduleIT checks this every day and sends a security alert if it is not limited.
4. Name a mail check mailbox in Get Started, so the daily check can prove that ScheduleIT sends only from its own mailbox.
5. Keep the support level in the Invardia portal at none or read, and raise it only for a support case.
6. Treat everyone with Owner or Contributor on ScheduleIT's resource group, and the members of the SQL admin group, as administrators of every job, and monitor them.
7. Allow scripts only from admin-only folders on each server, and keep the server's local administrators few.
