A scheduler must not become a new external dependency, stop your jobs over a license, or break when it updates. ScheduleIT runs in your own Azure subscription, keeps running jobs running whatever happens to a license, and takes only signed releases.

## Runs in your own Azure

The portal, the database and ScheduleIT's own jobs are installed into your own Azure subscription, as Azure Container Apps and an Azure SQL database. Each part signs in as its own managed identity. Your job list, run history, logs and audit trail stay in your subscription. What ScheduleIT sends to Invardia is listed in [Security design](security-design#what-scheduleit-sends-to-invardia).

## Get Started

The first item in the menu walks through the setup one step at a time: administrators, alerts, your first server, portal availability, rights for jobs in Azure, the license and support access. One page shows "N of M steps done", a progress bar and one chip per step: done, required and still open, or optional.

- Each step saves exactly as the normal page does, with the same checks. A refused save stays on the step with the reasons under the fields.
- A step is done when the setting is in place - for example two SuperAdmins, a working alert sender, an active server - never because someone ticked it.
- Read-only steps (the rights profiles for jobs in Azure, the license, support access) show where they are changed.
- Get Started stays in the menu after everything is done, to change a setting the same way later.

Read more in [Setup](setup#after-the-install-get-started).

## The Settings page

Every setting is on one page, with quick links per area: Mail & notifications, Schedules & what runs, Licence & updates, Users & roles, and Web app. Each save is read back and shown on its card. Next to the settings that need it, a **More info** button explains what the setting does, the risk, what it needs, and the default and recommended value. When a setting a page depends on is off, Today, Jobs, History, Packages, Servers and Health show a bar at the top with the setting, what it means on that page and a link to it. Read more in [Settings](settings).

## Editions compared

| Capability | Community | Pro |
|---|---|---|
| Jobs, tasks and groups; run, stop, activate and deactivate one job, many jobs or a group | Yes | Yes |
| Every schedule type, Danish public holidays and extra days off, retries and chains | Yes | Yes |
| One-off maintenance windows for everything, a group or a server | Yes | Yes |
| The Today board, live logs, history with trends, Health and the run problem codes | Yes | Yes |
| Alert mails for failed, timed-out, silent, missed and late runs and silent servers; one mail per problem; alert levels | Yes | Yes |
| Servers enrolled from the portal; jobs as the system account or a gMSA; moving jobs | Yes | Yes |
| The roles Reader, Operator and SuperAdmin; the audit trail and the database audit | Yes | Yes |
| Get Started, the Settings page, Help and What's new | Yes | Yes |
| Script approval by fingerprint, no stored passwords, package isolation | Yes | Yes |
| Signed releases and security image updates inside your installation | Yes | Yes |
| Windows servers included | 2 | 5, plus packs of 10 |
| Script packages and their approval workflow, GitHub delivery, the Developer role | | Yes |
| Jobs in Azure on a shared runner per rights profile | | Yes |
| Advanced scheduling: repeating maintenance windows, named calendars, wait for, finish by, catch-up | | Yes |
| Advanced alerting: daily digest, quiet hours, findings mails, slow-run alerts, recipients per group | | Yes |
| Run with options and dry run | | Yes |

Security is never the upsell: every security feature is in both editions.

Only the Windows servers that run jobs are counted; jobs in Azure are not. A new server beyond the limit is refused at enrollment with a plain message, servers already enrolled keep running, and the portal warns from 90 %.

One installer on invardia.com installs every edition: Pro by default, `-Edition Community` for the free edition with no license and no license request, and `-Edition Trial` for Pro with the free 60-day trial license. See [Community edition: the scripts you run](community-scripts) and [Start a 60-day trial](trial). A Pro installation without a valid license works with the Community features.

Prices are on request from Invardia through [invardia.com](https://invardia.com/).

## License

- The license is a signed document from Invardia. You never paste it: a Pro installation asks Invardia for its license, and once Invardia approves it, the installation gets its license and its install key by itself.
- A renewed, re-issued or upgraded license arrives by itself too: the update job asks again when Invardia has replaced the license, in the last 30 days before it ends and during its grace period, and checks the new license exactly like the first. Once a day the installation also asks Invardia whether its license is still the newest, so a replaced license is picked up within a day.
- ScheduleIT checks the license signature, the product it names, its dates, and that it belongs to your real tenant.
- While it waits, the portal says "ScheduleIT Pro - waiting for its licence; Pro features start when it arrives".
- The header and the **Edition and licence** card under Settings show the edition, how long the license is valid, and the servers used against the limit.
- During a trial the header says "Pro trial", and a banner on every page shows the day the trial ends and the days left, then that it has ended. When it ends nothing is deleted and your jobs keep running.
- A Community installation needs no license: it installs and updates from Invardia's signed public release, through the signed Community channel.
- After a license ends, Pro keeps working through a grace period of 30 days, unless the license names another period.
- **When a license lapses, nothing stops:** running jobs keep running on their schedule, run now works, and nothing is deleted. A new or changed Pro setting, a Pro action and the Pro-only alert mails need the license again. Removing or deactivating Pro configuration is always allowed.

## Updates

- An update job in your installation checks for a signed release on your update ring, checks its signature against a key built into ScheduleIT, then its SHA-256 and size, and applies it.
- Security updates of the images are rebuilt and applied inside your own installation, without stopping a running job, and rolled back if the new image does not prove itself.
- The job that applies them keeps its own image current too: it first updates itself from the signed release, then checks its own job definition and restores it if anything other than the image changed.
- After an update, the portal says what changed: a security update of the Microsoft base image (no feature changes), or a feature update with its notes.

Read more in [Updates and license](security-design-updates).

## Help and What's new

The **Help** menu holds **Help + glossary** (what each page is for and the words ScheduleIT uses), **Documentation** (these pages, in the portal), the **Function library**, and **What's new**: one card per version, newest first. A blue **New** mark shows after an update until you open it. The same list is in [What's new](whats-new).

## Your environment, your time zone

The portal's header and every mail show the name of your environment. The header also shows the edition, the update ring, a health light, the package versions waiting for approval and one search box over jobs, servers and packages. Times are shown in your browser's time zone; choose how numbers are shown, with a default for everyone. The theme follows your computer, or choose light or dark.
