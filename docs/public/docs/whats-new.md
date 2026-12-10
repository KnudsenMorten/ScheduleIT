Every ScheduleIT version, newest first. The same cards are in the portal under **Help > What's new**.

## 1.2.42 - 2026-12-10

Your company's CA certificate keeps working when it expires, switches off cleanly through support, and a certificate deleted by hand no longer stops ScheduleIT.

**New**

- **An expired certificate in use keeps working:** The CA certificate ScheduleIT already carries is kept as it is, also after it has expired, so it never stops an update or an installer re-run. You still get the expiry mails. A new certificate is checked in full.
- **A clean switch-off through support:** When Invardia support removes your company's CA certificate with you, the setup script marks the removal in your installation's key vault, and ScheduleIT then shows the certificate as off. No warning stays open.
- **A certificate deleted by hand stops nothing:** If the certificate is deleted from the key vault outside the setup script, ScheduleIT takes it off every app and job that still carries it, so they keep starting. It removes no right; a warning stays open until support finishes.

**Fixes**

- **Steadier security image updates:** The security image update job waits with a build that could not finish in time, says clearly when part of an update was already released, and reads its own saved state back at once.

## 1.2.41 - 2026-12-09

ScheduleIT can now work behind a firewall that inspects TLS, with your company's CA certificate set up together with Invardia support.

**New**

- **Your company's CA certificate, set up with support:** Off by default. When your firewall inspects TLS, Invardia support sets up your company's CA certificate together with you during onboarding, through the Support app and Set-ScheduleITCustomerTrustCa.ps1. There is no switch in ScheduleIT.
- **The certificate and its expiry shown read-only:** ScheduleIT shows the certificate and its expiry under Settings > Web app, in the card "Customer CA certificate (firewall TLS inspection)": on or off, each certificate, its SHA-256 thumbprint and when it expires.
- **A mail before the certificate expires:** Your admins get a mail 30, 14 and 7 days before a customer CA certificate expires, and when it has expired. Get the renewed CA certificate from your firewall team and ask Invardia support to update it in ScheduleIT.
- **A mail when the certificate cannot be read:** Your admins get one mail, "The customer CA certificate in ScheduleIT cannot be read": ScheduleIT could not read your company's CA certificate on its last check, so it kept the current setup unchanged. Ask Invardia support to check it.
- **Updates keep the certificate:** Image updates keep the certificate: it lives outside the image. Running the installer again keeps it too; only Invardia support removes it, together with you.

## 1.2.40 - 2026-12-09

The security image update job no longer fails when the registry's OS check is slow.

**Fixes**

- **A slow OS check no longer fails:** The security image update job now waits for the registry's OS check until it ends. A check still running is decided on its next check, at most three times; then it is reported as an error.
- **When your installation gets this fix:** The image update job in your installation is updated by the next security image update or the next installer run. Until then it keeps working as before.

## 1.2.39 - 2026-12-09

Database statistics stay fresh on every table, an alert when Invardia stays busy, and the installer no longer stops when your installation is ahead of its ring.

**New**

- **Database statistics kept fresh on every table:** One approved database procedure now refreshes the out-of-date statistics of every ScheduleIT table, daily and after large writes, without failing a run. Your installation gets it at the next installer run.
- **An alert when Invardia stays busy:** When Invardia answers busy for more than 2 hours in a row, the update job now raises an alert line. The update run itself is still not failed.

**Fixes**

- **The installer goes on when you are ahead:** Running the installer again no longer stops when your installation already runs a newer version than its ring offers. It says so and goes on.
- **Clearer failure causes and a bounded rights check:** A run is named as an Azure platform error only from ScheduleIT's own calls, never from your job's output. The rights check on each update run now stops after 2 minutes at most.
- **Licence retry time capped at 24 hours:** A stored time to retry the licence or its renewal is never more than 24 hours ahead, so a licence check can never wait longer than a day.

## 1.2.38 - 2026-12-09

The rights check runs on every update run, failure causes are clearer, database statistics stay fresh, a busy Invardia never fails an update, and old locked images are cleaned up.

**New**

- **Rights checked on every update run:** Your installation now checks the rights of its own identities on every update run, every 15 minutes, instead of once a day. A right removed by hand shows at once. No new right is needed.
- **Clearer causes when a run fails:** A failure caused by Azure's own servers is now named as such. A run stopped by a forced update is reported as cancelled, not failed. Each report carries a short detail, with secrets masked.
- **Database statistics kept fresh automatically:** ScheduleIT now refreshes only the out-of-date tables after large writes and once a day. The background statistics setting arrives with your next installer run. Pages stay fast as your run history grows.

**Fixes**

- **A busy Invardia never fails your updates:** Every call to Invardia now waits and retries when Invardia answers busy. If it stays busy, the update tries again at the next run. When Invardia refuses one field of the status report, your job list is still sent.
- **Old locked images cleaned up:** The image clean-up in your registry now also removes old images that are locked, never one that runs, and reports per repository how many images it kept and removed.

## 1.2.37 - 2026-12-09

A lower version offered to your installation no longer fails its updates, image updates are named by Microsoft's image, and the image update job keeps itself and your run limits current.

**New**

- **A lower version never stops your updates:** When an offered version is lower than the one you run and is not marked as a rollback, your installation stays where it is and reports it. The update run no longer fails every 15 minutes.
- **Image updates named by Microsoft's image:** Every security image update is now named by Microsoft's image, its .NET version and Microsoft's release date - in What's new, release notes, the Security page and the audit trail. Never a ScheduleIT version number.
- **Status report shows each version's newest run:** The hourly status report to Invardia now carries the newest finished run of each version, and the error code of a failed step, so a new version is judged on its own runs sooner.

**Fixes**

- **The image update job updates itself again:** The security image update job now updates itself with the same small change it makes to your other jobs, and no longer fails for a missing right. It also restores your jobs' 7-day run limit.
- **Sturdier update packages and rights checks:** Your installation reads Invardia's release packages in both the current and the coming layout and unpacks them more strictly. The installer now reports any Azure right of ScheduleIT's identities that its rights list does not name.

## 1.2.36.1 - 2026-12-08

Every image is rebuilt on Microsoft's newest .NET 10 base images.

**Fixes**

- **Security update of the images:** The portal, cloud job, package runner and security image update images are rebuilt on Microsoft's newest .NET 10 base images (.NET 10.0.16) with Microsoft's latest security fixes. The code is unchanged. No functional change.

## 1.2.36 - 2026-12-08

Invardia's support may change four settings for you, an older version is installed only when the release is marked as a rollback, and the image clean-up and error masking are sturdier.

**New**

- **Support can change four settings for you:** In a support session you allow, Invardia's support may change only a job group's alert level, maintenance windows, holiday calendars and number format, with a ticket and reason in your audit trail. It arrives with your next ScheduleIT installer run.
- **A rollback only when the release says so:** Your installation installs an older version only when Invardia's signed release is marked as a rollback. Without that mark the older version is refused and recorded in the audit trail - never a quiet step back.
- **One setup path for every installation:** Invardia's own installations are now set up and updated like yours: through the Support app, with one database admin group, and every temporary right closed after the run.

**Fixes**

- **Safer clean-up of old images:** The clean-up of old images after a build now handles every case of a single image, tag or reference without stopping, so your registry is cleaned as intended.
- **Steadier masking and held-run notices:** Masking secrets in error text now has fixed bounds, so a very long value cannot slow it down. A notice about held runs goes out at once when different jobs are held, even at the same number.

## 1.2.35 - 2026-12-08

Invardia now gets a daily data-health verdict and a notice when a run is held, the status report shows the portal's health, and error text is masked before it leaves the installation.

**New**

- **A daily data-health verdict:** Once a day the installation tells Invardia whether its run data is healthy, and sends a notice when a run is held (refused or blocked) or a server refused the newest job list. It sends counts, never job output.
- **The portal's health in the status report:** The hourly status report now says how often the portal restarted or failed its health check in the last hour and day, and why it last restarted.
- **A status report right after a run:** The installation also reports right after one of your jobs starts or ends, at most once every 15 minutes, so Invardia sees a new version's first runs at once.

**Fixes**

- **Error text is masked:** Common forms of tokens, keys and passwords in error text are masked before anything leaves the installation, and a run's record names the version that really ran it.
- **No mail check flags without alert mail:** An installation that has no alert mail set up is no longer flagged for the mail checks or the alert recipients.
- **The image clean-up works as intended:** The clean-up of old images no longer stops when exactly one image is to be deleted, and its report counts the images it keeps because they are less than a day old.
- **Fairer judging of job rights:** A job's identity is now judged on its runs within twice the job's own interval (at least a day, at most eight days), so a weekly job is no longer shown as unknown.

## 1.2.34 - 2026-12-08

Running the installer again no longer stops at the security image update job.

**Fixes**

- **Installer re-runs complete again:** Running the installer again no longer stops at the security image update job: a read-only right was counted as a right on that job. Old images are cleaned up after a build again.

## 1.2.33 - 2026-12-08

This update includes everything in 1.2.32: the installation checks its own rights every day, reports its base images and database statistics, and its images take Ubuntu's security updates at every build.

**New**

- **The installation checks its own rights daily:** Daily, the update job checks ScheduleIT's own identities hold only their rights and reports who administers its database. Its new read rights, tenant-wide reads of app registrations and group memberships, arrive at the next installer run.
- **The base image of every part is reported:** The installation reports which Microsoft base image each part runs, also for images built before this update: it proves the base by comparing the image layers, without a rebuild.
- **Ubuntu security updates at every build:** The job images ScheduleIT builds, and the security image update's own rebuild, now take Ubuntu's latest security updates during the build.
- **Old images cleaned up after every build:** After every build only the images that run, and the new one, stay in your registry; older images are deleted and the result is read back.
- **Database statistics health is reported:** The hourly status report says whether the database refreshes its statistics in the background; after the next installer run also how many are out of date and when they were last refreshed.

**Fixes**

- **Also in this update: 1.2.32:** A Community installation now completes, the licence is checked once a day, the setup report goes to Invardia support by default, and the status report gives a finer licence state.
- **The docs-check mail links to Health:** The daily documentation check mail now carries the link to the Health page, like the other alert mails.
- **The sign-in protection is reported:** The status report says whether the portal is protected by Microsoft's built-in sign-in.

## 1.2.32 - 2026-12-08

A Community installation now completes, the licence is checked once a day, and the setup report goes to Invardia support by default.

**New**

- **The licence is checked once a day:** An installation with a licence now asks Invardia once a day whether its licence is still the newest one, so a replaced licence is picked up within a day. When it is current, nothing changes and nothing is stored.
- **The setup report is on by default:** An installation identified to Invardia now sends its setup report by default, like the hourly status report, so Invardia support sees which setup steps are done. It can be switched off when the installation is deployed.
- **A clearer licence state in the status report:** The hourly status report now also says when the installation is waiting for its licence or cannot read it, and sends the grace end date only while the licence is in grace.

**Fixes**

- **A Community installation now completes:** The cloud jobs step now accepts the signed Community release, so a Community installation no longer stops there and shows the version it runs.
- **A clear next step for Community installs:** When the cloud jobs step finds no usable release, a Community installation is told to wait for the update job to apply the Community release and then run the installer again.

## 1.2.31 - 2026-12-07

The free Community edition installs from its public download, every page says when a setting it depends on is off, and the security image update keeps itself current.

**New**

- **Community installs from its public download:** The installer and the server installer build ScheduleIT Community from the signed public release after checking its signature, so a Community installation and its servers install and update from the same code anyone can read.
- **A bar when a setting is off:** Today, Jobs, History, Packages, Servers and Health show one bar at the top when a setting the page depends on is off - what it means on that page and a link that opens the setting.
- **The security image update keeps itself current:** The job that applies Microsoft's security image updates first updates its own image from the signed release, checks its own definition afterwards and puts it back if anything else changed.
- **More in the status report:** The installation now reports its licence state (valid, in grace, expired), the Microsoft base image each part runs, and how many of your scheduled runs started, succeeded, failed or were missed in the last 24 hours.

**Fixes**

- **Licence renewals now arrive:** An installation now asks for its licence again when Invardia replaces it, before it ends and in its grace period, so a renewed or upgraded licence is picked up by itself. Before, it never asked again after the first claim.
- **The remote trigger is removed:** The unused remote trigger and its sign-in role are removed from the portal and the app registration, so ScheduleIT offers no app-only entry point.
- **A new licence counts at once:** The first update run that brings a licence now shows the edition straight away instead of on the next run.
- **Install fixes:** The installer checks the base images again, and says in plain words when an installation's production setting does not match its support environment.

## 1.2.30 - 2026-12-07

Jobs started by a queue keep their trigger when ScheduleIT changes them.

**Fixes**

- **Queue-started jobs keep their trigger:** Every change ScheduleIT makes to a job or the portal in Azure now uses an API version that keeps the identity of a queue trigger, and a deploy reads each trigger back.

## 1.2.29 - 2026-12-06

ScheduleIT Community and the free 60-day Pro trial install with the same installer as Pro, and alert mails come only for problems that recur.

**New**

- **ScheduleIT Community installs:** The installer now installs ScheduleIT Community with -Edition Community: free, no licence, and its updates come from the signed Community channel on ring 2 or 3.
- **The free 60-day Pro trial:** -Edition Trial installs Pro and asks Invardia for the trial licence by itself. The portal shows when the trial ends and how many days are left, and says so when it has ended.
- **A mail only for a problem that recurs:** A failed run or a missed start mails after 3 in a row (a job that runs daily or less often: the first). A silent run mails after 60 minutes. Below that the alert is still recorded.
- **Installer 1.0.7 keeps your update ring:** Run without -UpdateRing, the installer takes the ring Invardia has on record for your tenant, so a second run never moves an installation to another ring. The install report says where the ring came from.
- **Support can take a one-run subscription right:** Where you gave the Invardia Support app User Access Administrator above the subscription, an install through Invardia can grant it Contributor for that run only, removed at the end and listed in the install report.

**Fixes**

- **A restart no longer leaves a run Running:** When the agent starts again, a run the restart cut off is closed as failed with the reason, recorded in the audit trail and reported. It sends no failure mail.
- **An open AD Connect wizard is no failure:** The AD Connect sync jobs end as a warning with the reason while the wizard is open, and fail only if it stays open for more than 2 hours.
- **Update and licence fixes:** A new installation key is used at once, a licence still being signed is waited for, a refused licence request is asked again after 1 hour, and the update job no longer warns about jobs you do not have.
- **Installs in slow regions and at once:** The installer waits up to 45 minutes while Azure creates the Container Apps environment, and each deploy uses its own temporary files, so two installations of one release can run at the same time.
- **Smaller fixes:** Jobs list headers no longer cover rows; New job in Azure lines up; the status report names the edition; Get-SitAudit 1.1.2 shows the audit trail; the database audit sends no empty filter; new Community and trial docs pages.

## 1.2.28 - 2026-12-05

Jobs in Azure run without any server, from the first start.

**New**

- **Jobs in Azure run without servers:** A new installation without a server no longer waits for one: cloud jobs, the update job, the status report and the licence request work from the first run. Get Started still lists a first server as a step.
- **Installer 1.0.6 creates the job list:** The installer creates an empty job list once and never overwrites one that is already there. The install report names the job list.

**Fixes**

- **Installs wait for Microsoft Entra:** The installer waits for Microsoft Entra to finish creating the new app, its sign-in identity and the admin group, instead of stopping.
- **Installs wait for database admin rights:** After the SQL admin group changes, the installer waits until the database admin rights are really there, not only the sign-in.
- **Two installs at once on one computer:** Each installer run uses its own work folder, removed at the end, so two installations running at the same time never touch each other.
- **Smaller installer fixes:** A job list that could not be written is read again before it is called kept, a missing audit row is named in the install report, and the job list line reaches the install mail.

## 1.2.27 - 2026-12-05

The cloud jobs deploy again.

**Fixes**

- **Cloud jobs deploy again:** A new installation, or a redeploy of the cloud jobs, no longer stops while building the script package runner.

## 1.2.26 - 2026-12-05

Safer user roles and clearer messages.

**New**

- **Installs finish on the first run:** Installing in a new subscription no longer stops on a database permission line or while Microsoft Entra is still creating the admin group.

**Fixes**

- **Every user entry is shown:** The Users list shows every entry. Two entries with the same address are marked duplicate, so you can remove the wrong one.
- **Roles go to the right person:** When you add a person, ScheduleIT first asks your directory who has that address, so an old address never gives someone else a role.
- **Clearer message when adding a server:** If a server's proof of identity is refused, the message says what to check next, and the reason is kept in the audit trail.
- **Image updates judged on their own:** A security image update is no longer marked failed because of a warning left from an earlier update.
- **Install report handed over at once:** An installation Invardia sets up for you through its support app hands its install report to Invardia the moment it ends, including each right the support app used.

## 1.2.25 - 2026-12-05

Fixes and clearer texts after 1.2.24.

**Fixes**

- **Azure runs name their version:** Runs in Azure now record the ScheduleIT version that ran them, as runs on your servers already do.
- **Status report keeps the last run:** If Invardia refuses the hourly status report and ScheduleIT sends a shorter one, the shorter one still includes the last finished run. The log now says why the first report was refused.
- **Package mailbox alert closes:** When the package mailbox's sender is no longer installed, its open alert now closes without a mail. Installations set up earlier get this after the installer runs again.

## 1.2.24 - 2026-12-05

Sign-in tokens are checked with Microsoft's own library, and people are kept by their Entra object id.

**New**

- **Sign-in checked with Microsoft's library:** Every sign-in token the portal accepts is now checked with Microsoft's own token library, the same way as Invardia's other products.
- **Users kept by their object id:** Each person's role is kept under their Entra object id, which never changes. People added earlier move over at their next sign-in; the move is in the audit trail.

**Fixes**

- **Alerts that never go quiet:** A mail-check alert keeps its daily reminder until a check proves the fix, closes when its runner is removed, and a refused job list stays open while its server is silent.
- **Clearer image update records:** A security image update that is recorded again keeps its clean-up totals, and a missing total is now a warning.

## 1.2.23 - 2026-12-05

Security updates of the images are now applied inside your own installation, and old images are removed safely.

**New**

- **Security image updates in your installation:** Your installation now applies security updates of its images itself, shortly after they reach your update ring. It first checks that the update really comes from Invardia, then switches over without stopping a running job.
- **Old images removed safely:** After a proven update only the images in use are kept. ScheduleIT first says what stays and what goes, and every step is recorded in the audit trail.

**Fixes**

- **Remote trigger switched off:** Another system can no longer start a job over the internet; the job page shows the remote trigger as off.

## 1.2.22 - 2026-12-05

Alert mails that explain the problem, one mail per problem, an alert level you choose, and the database audit kept on every update.

**New**

- **Alert mails that explain:** Each alert mail says what happened, the likely cause, what ScheduleIT already did and the one thing to do next. A button opens the run or the job.
- **One mail per problem:** A problem sends one mail, at most one reminder a day while it lasts, and one mail when it is resolved. It no longer mails every hour.
- **Choose your alert level:** Pick Critical only, Standard or Everything in Settings, for the whole installation or per job group. Critical alerts always arrive, and Health lists every alert, also those not mailed.
- **Database audit kept on every update:** ScheduleIT's update job now checks the database audit every 15 minutes and puts it back when it differs. Every sign-in and every change of rights is recorded for everyone; the audit is kept 90 days.
- **Package mailbox checked every day:** The identity that sends mail for script packages proves once a day, with a test that is never delivered, that it can send only from the mailbox you chose. If not, you get a security mail.

**Fixes**

- **Run limit kept on every update:** The update job now keeps its own jobs at the 7-day run limit on every update. Other jobs get it when ScheduleIT is installed or redeployed.
- **No missed alerts outside a job's hours:** A job that runs every few minutes within set hours is no longer reported as missed outside those hours.
- **Run results are no longer lost:** When a finished run cannot report back at once, ScheduleIT keeps trying and its alerts still go out. If it still has not arrived after about 90 minutes, you get one alert.

## 1.2.21 - 2026-12-05

One Settings page, people found by name, a full audit trail, and the portal availability choice applied within about 15 minutes.

**New**

- **One Settings page:** Every setting is on one page with quick links per area. Each save is read back and shown on its card, with the reason when it did not land.
- **Numbers and times your way:** Choose how numbers are shown, with a default for everyone that an administrator sets. The status bar names the time zone that times are shown in.
- **Find people by name:** Type part of a name and pick the person. A name ScheduleIT does not know yet is looked up in your directory in about a minute, once the directory read permission is granted.
- **A full audit trail:** Every change records who, from where, the outcome and the value before and after; it cannot be changed and is kept 13 months. Only SuperAdmins see it, no longer Readers or Operators, and they can search, export and print it.
- **Portal availability applied within about 15 minutes:** Switching the portal between 24x7 and on demand in Settings takes effect within about 15 minutes, without a redeploy, once ScheduleIT's update job has its right on the web app.

**Fixes**

- **Long runs are never cut short:** Every ScheduleIT job in Azure may run for up to 7 days, the most Azure allows, and a job that hangs is stopped by its own time limit. It applies when ScheduleIT is installed or redeployed.
- **Support sessions in the database audit:** When a support session ends at its time limit, that is now always recorded in the database audit. Like the other database audit settings, it applies when ScheduleIT is installed or redeployed.

## 1.2.20 - 2026-12-05

Every command ends in an outcome you can see, the database audit covers what changed it, and updates follow the ring Invardia has on record.

**New**

- **Every command ends in an outcome:** Run now, Stop and the other commands show as waiting, taken up, done, refused with the reason, or lost. Open commands stay in the bar for up to 7 days, and a job's page lists its waiting and refused commands.
- **The same checks on the command line:** scheduleit job run and job stop refuse what the server would refuse before sending it, with the portal's reasons, and follow the command until the server answers.
- **A fuller database audit:** The database audit records sign-ins, changes to roles, permissions, tables and the audit itself, leaving out only ScheduleIT's own high-volume service identities. It is applied when ScheduleIT is installed or redeployed.
- **Updates follow your recorded ring:** Your installation asks Invardia which update ring it is on and follows that ring. If Invardia has none on record, it keeps its own.

**Fixes**

- **Commands taken up by Azure jobs:** A command picked up by an Azure job is no longer shown as refused, and a rerun of failed jobs from the command line goes to each job's own server.
- **Alert mail checks:** A mail check that cannot reach Microsoft waits like any other result instead of trying every five minutes, and the security mail names the mailbox that was checked.
- **Job list on the command line:** scheduleit job list works again.

## 1.2.19 - 2026-12-05

Get Started: set up ScheduleIT one step at a time, with lists you can search and nothing that happens silently.

**New**

- **Get Started:** The first item in the menu walks through the setup one step at a time: administrators, alerts, your first server, portal availability, Azure job rights, licence and support access. Each step saves exactly as its normal page does.
- **What is still open:** A progress bar and one chip per step show what is done, required or optional. Numbers on Get Started, Packages and Jobs count what waits for you, and a daily mail reminds you of open required steps.
- **Lists you can search:** Fields with a known set of values - people, mail addresses, groups, servers, accounts, packages and versions, schedule kinds, calendars - are lists you type into to search. Where a new value makes sense you can still type it.
- **Nothing happens silently:** Run now on a paused server or Stop on a job that is not running is refused at the click, with the reason. A bar at the top follows every change until the server answers and shows each refusal.
- **More info per setting:** A More info button next to a setting explains what it does when on or off, the risk, what it needs and the recommended value. Alert mails open the run with a blue button.

## 1.2.18 - 2026-12-04

Install ScheduleIT in your own Azure subscription with two lines; the licence arrives by itself.

**New**

- **Install in your own Azure:** One installer, two lines: your tenant id and subscription id. It checks the signed release, then builds storage, Azure SQL, the portal with its Microsoft sign-in and the cloud jobs in your subscription.
- **The licence arrives by itself:** A Pro installation asks Invardia for its licence and, once approved, gets its install key and its updates. Nothing is pasted into the product.
- **Names and regions:** New installations get Azure names that cannot clash, and the installer checks your region before it creates anything. The database may live in another region.
- **Support only as you allow it:** Your own admin group administers the database. Invardia's support app may read, and gets admin rights only during a support session you allow, for at most 8 hours. The installer ends with a report of what it created.
- **The portal on demand:** By default the portal starts when someone opens it and costs nothing while nobody uses it. Choose 24x7 in the installer or in Settings; a change in Settings takes effect at the next install or redeploy.

## 1.2.17 - 2026-12-04

Community and Pro editions, decided by your licence, with the same security in both.

**New**

- **Community and Pro editions:** Without a licence ScheduleIT runs as Community, a complete scheduler on up to 2 of your own Windows servers. A Pro licence adds packages, Azure jobs, the remote trigger, and advanced scheduling and alerting.
- **Nothing stops when a licence lapses:** Running jobs keep running and nothing is deleted. New Pro settings, Pro actions and Pro-only alerts need the licence again, and Pro parts say they are available in Pro.
- **Your edition at a glance:** The header and Settings show your edition, the servers used against your limit, and how long the licence is valid. Community includes 2 servers and Pro 5; a new server beyond that is refused, enrolled ones keep running.

## 1.2.16 - 2026-12-03

Manage servers and accounts, run packages in Azure, turn scripts into schedules, and set richer schedule rules.

**New**

- **Move jobs and set up gMSAs per server:** Move a job to another server or account, and delete or reorder its tasks. Each server's page lists its accounts; add a gMSA with the exact steps shown, and the server checks it before jobs use it.
- **Run packages in Azure:** Once a rights profile is set up for the install, a job can run an approved package in Azure, read-only, with an estimate of the monthly runs. The approval screen shows what it will run with.
- **From a script to a schedule:** Create a job from an approved package, edit a package's settings as a form, and convert a script into a draft package that shows what it needs. A Developer role saves versions but never approves.
- **Try before it changes anything:** A dry run shows what a package would change without changing it. Once a rights profile is set up, the author can test-run a checked version once before approval, in Azure with no rights.
- **Richer schedule rules:** Repeating maintenance windows that skip or catch up runs, holiday calendars, alert recipients per group, finish-by deadlines with a LATE alert, and waiting for other jobs.

**Fixes**

- **Paused servers are not shown as missed:** Runs on a paused or silent server now say so instead of showing as missed.
- **Alert mails open the run:** A link in the alert mail opens that run's log in the portal.
- **Run options reach packages in Azure:** Values chosen in Run with options now reach a package that runs in Azure.
- **Clearer update notice:** The notice after an update says whether it was a security update of the Microsoft base image, with no feature changes, or a feature update to a new version.

## 1.2.15 - 2026-12-02

Easier to create and manage jobs, clearer states, and a Security page that shows where you stand.

**New**

- **A New job form that guides you:** Pick the server, what runs, who it runs as and when from lists. Only the fields for your choice show, and the name gives the id. If something is wrong, the form stays open and explains it.
- **See how every planned run went last time:** A run still to come shows the job's last result next to its next time; grey now only means switched off. Needs attention on Today lists what failed or was missed, with the log and Run again.
- **Find and change jobs faster:** Filter by group, server, account, type and status, sort by any column and download CSV. The actions bar appears only when jobs are ticked. Edit a task's script, arguments and error handling, or add a package task.
- **The Security page shows where you stand:** See which Microsoft base image each part runs on, its .NET version, whether it was up to date at the last check, and every patch so far.
- **Look inside packages and the function library:** Browse every file of a package version, compare it with the one running today and see which jobs use it. Help lists the functions a script can call, with an example to copy.

**Fixes**

- **Group ticks take only the jobs shown:** Before, ticking a group also took jobs that the filter had hidden.
- **A schedule without a day is refused:** A weekly or monthly schedule with no day ticked would never run. The form now asks you to pick a day.
- **Typing is kept while the page refreshes:** The job panel no longer loses what you type when the page updates every 10 seconds.

## 1.2.14 - 2026-12-01

A clearer header, a dark theme and a menu grouped into areas.

**New**

- **See your environment and health at a glance:** The header shows your environment and ring, a health light, the package versions waiting for approval, and one search box for jobs, servers and packages.
- **Light, dark or automatic theme:** Pick a theme in the header. Automatic follows your computer's setting. Your choice is remembered in this browser.
- **The menu is grouped into areas:** Jobs, Packages, Servers, Health, Security, Settings and Help each hold their own tabs. On a narrow screen they open as menus.
- **More room and a status bar:** Pages use the full window width. A status bar shows what is running, what failed today and what waits for approval.

## 1.2.13 - 2026-11-30

Releases reach you faster, and job scripts are locked more tightly.

**New**

- **Updates arrive within minutes:** A new version is applied a few minutes after release, instead of at the next 15-minute check. A wording fix ships on its own, straight away.
- **Every script in a job folder is locked:** A job that loads a whole folder of scripts is now locked to every file in it. A changed, added or removed file stops the job until an administrator approves it again.

**Fixes**

- **The New mark on Help comes back:** If What's new could not be loaded at first, ScheduleIT tries again, so the blue New mark still shows.
- **Secret problems are reported more precisely:** A job secret counts as your configuration only when the key vault refused it. A sign-in or network problem is reported as a failure for us to look at.

## 1.2.12 - 2026-11-30

Support can explain any run problem at once, with the steps to fix it.

**New**

- **Every run problem has a plain explanation:** Each problem a run can report now has a code with a short explanation and the steps to take. Invardia support uses it to answer you straight away.

**Fixes**

- **Fewer false alarms to the ScheduleIT team:** A job that ran too long, was stopped or found something is no longer treated as a ScheduleIT fault. A failed or refused job, or one ScheduleIT could not start, still is.

## 1.2.11 - 2026-11-30

Find help, the documentation and each update's changes in one place.

**New**

- **A Help area in the top menu:** Help holds a short guide to every page, a glossary of the words ScheduleIT uses, and the product documentation.
- **What's new for every version:** Help > What's new shows each version's new features and fixes, newest first. A blue New mark shows after an update until you open it.

**Fixes**

- **Support requests are picked up sooner:** When Invardia support reports a problem with ScheduleIT, it is taken on within minutes, also outside working hours. The fix itself follows as before.

## 1.2.10 - 2026-11-30

Your job list no longer holds a vendor-only job.

**Fixes**

- **Retirement watch moved to the vendor:** The weekly check for retiring Microsoft services runs only at the vendor. It is no longer in your job list.

## 1.2.9 - 2026-11-30

Support messages are handled once, without extra runs.

**Fixes**

- **Documentation check runs once:** However many daily messages wait, the documentation check runs once per batch.

## 1.2.8 - 2026-11-30

ScheduleIT acts on messages from Invardia support by itself.

**New**

- **Messages from Invardia support:** Your install reads its support messages from Invardia. It runs the daily documentation check when asked and leaves anything needing action to Invardia.

## 1.2.7 - 2026-11-30

A stalled update is reported instead of staying silent.

**Fixes**

- **Stalled updates are reported at once:** When a forced update waits but your install has stopped checking for updates, Invardia is told at once.

## 1.2.6 - 2026-11-30

Update status reaches Invardia more reliably.

**Fixes**

- **Smaller fixes and improvements:** Your install reports its update ring to Invardia, and a damaged update record no longer stops the health check.

## 1.2.5 - 2026-11-29

An urgent update reaches your install within minutes.

**New**

- **Update now:** When Invardia asks every install to update now, your install takes the release at once instead of at its next check.
- **Forced updates wait for your jobs:** A forced update stops running jobs first, never installs over one that will not stop, and reports the result straight away.

## 1.2.4 - 2026-11-29

Your install receives the signed releases meant for it.

**Fixes**

- **Updates reach your install:** Your install names its update ring when it asks for a release, so it gets the right one.

## 1.2.3 - 2026-11-29

Updates now come only as releases signed by Invardia.

**New**

- **Signed updates through Invardia:** Your install checks for a release every 15 minutes and installs only a release Invardia has signed. The signature is checked again before installing.

## 1.2.2 - 2026-11-29

Server agents can try a release on one server first.

**New**

- **A test channel for server agents:** One server can take a release before the others, and each server reports the exact package it runs.

## 1.2.1 - 2026-11-29

Security has its own menu area, and package status is easier to read.

**New**

- **Security is its own menu area:** The security image release overview is the tab Release timeline under Security.
- **One plain status per package:** Each package shows what runs now and what a newer version waits for, for example approval.

**Fixes**

- **Cloud jobs run only released code:** A cloud job runs only the released, checked job code.
- **Smaller fixes and improvements:** Job details are simpler to read.

## 1.2.0 - 2026-11-29

Write, approve and run script packages safely from the portal.

**New**

- **Script packages on a new Packages page:** Write a script in the portal or upload one. Each version is checked, and a second SuperAdmin approves it with MFA before it can run.
- **Packages on servers and in Azure:** An approved package runs on a server that has opted in, or in Azure as a separate user with restricted rights.
- **Packages from your GitHub repo:** Each pull request builds and checks the changed packages. A merge delivers them to ScheduleIT, where they wait for approval.
- **A guided approval:** The approve dialog shows which jobs will run the version, what it still needs and every warning to tick off.
- **Security image release overview:** A new page shows when each security image patch was detected, built and went live.

**Fixes**

- **Log viewer follows the run you start:** A job's latest run, opened from Today or its run list, switches to a run you start and follows it live.
- **Smaller fixes and improvements:** Known findings can be accepted per job for a set time, with a reason.

## 1.1.0.3 - 2026-11-26

The portal runs on Microsoft's newest runtime image, and run now reacts faster.

**New**

- **Run now and stop react at once:** Run now and stop for cloud jobs happen within moments instead of at the next background check.
- **Log viewer follows a new run:** Opened on a job's last log, the viewer switches to a new run of that job and follows it live.

**Fixes**

- **Security update of the portal image:** The portal runs on Microsoft's newest .NET 10 runtime image. No functional change.
- **Smaller fixes and improvements:** The status report to Invardia names the installed version and the last finished run.

## 1.1.0.2 - 2026-11-23

ScheduleIT runs on Microsoft's next base image with its security updates.

**Fixes**

- **Security update of the base image:** Rebuilt on Microsoft's next .NET 10 image the same evening. No functional change.

## 1.1.0.1 - 2026-11-23

ScheduleIT runs on Microsoft's newest base image, and the portal shows more.

**New**

- **A managed database for your jobs:** Jobs, schedules, run history, audit and settings live in a managed database without passwords. Every version of the job list is kept.
- **Health page and run trend:** The portal has a Health page, a trend of the last 30 runs and the full record of each run.
- **Every schedule type works for cloud jobs:** Cloud jobs support days of the month and first or last workday, and skip Danish public holidays.
- **Support sees the same health checks:** ScheduleIT reports its setup checks to Invardia support once a day and on every change.

**Fixes**

- **Security update of the base image:** The cloud jobs and the portal run on Microsoft's newest .NET 10 image. No functional change.
- **Smaller fixes and improvements:** Each server's status shows its job-list version again after a restart, and a script change applies at the next run.

## 1.1.0 - 2026-11-19

All your scheduled jobs now run in ScheduleIT instead of the previous scheduler.

**New**

- **Every scheduled job moved off the previous scheduler:** Each job was switched between two of its runs and read back, so no job ran twice or was missed.
- **Jobs on your servers and in Azure:** Server jobs run through Windows Task Scheduler. Cloud jobs run in Azure, each with its own identity.
- **Manage jobs in the portal:** Group, run, stop, activate and schedule one job, several or a whole group. Every change is checked, versioned and audited.
- **Only approved scripts run:** A job runs only the exact script, and the files it loads, that were approved.
- **Servers, rules and alerts:** Add servers with a one-time code, set maintenance windows and job rules, and get a mail when a job fails or goes silent.
