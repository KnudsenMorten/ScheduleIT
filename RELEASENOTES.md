# ScheduleIT - release notes (what shipped, newest first)

> What shipped, per date. The feature catalogue is [docs/FEATURES.md](docs/FEATURES.md); how it works is
> [docs/DESIGN.md](docs/DESIGN.md).

## 1.2.50 - 2026-12-13
- **Security fix - support sessions open as approved:** the update job read the support session's id and start from the wrong part of Invardia's answer (the support state instead of the support consent, where the framework puts them), so a support session opened without a ticket was refused and its temporary database access never granted. It now reads both from the consent answer; a session is still known only by its id or its ticket, and still ends at its time, 8 hours at most.

## 1.2.49 - 2026-12-13
- **The on-demand portal stops again:** the watcher's "Portal deployed" setup check opened the portal's address on every 5-minute check, so an on-demand portal never scaled to zero and cost as much as 24x7. The check now opens it every cycle only when the portal runs 24x7; on demand it opens it once a day (every hour after a failed answer) and the setup step shows the last answer in between.

## 1.2.48 - 2026-12-13
- **Customer images follow each new version:** a new version no longer waits for an installer run to bring its images. Your installation's security image update job builds the portal, job and package runner images for that version from the signed release in your own registry, swaps them in, proves them and only then moves the job code to the new version; a failed proof puts code and images back together and that one version stays not applied, while the next version is tried as usual. It turns on by itself once the image update job runs 1.2.48 or newer, with no new right.
- **Open ScheduleIT from the Invardia portal:** every status report and setup report now carries the portal's address (its own domain when one is bound) and the resource group, so the Invardia customer portal can show an "Open ScheduleIT" button for the environment.
- **One mail for one incident:** when three or more jobs fail on the same cause in one check, one incident mail names the jobs, the count and the cause; a later job failing on that cause within the hour joins it without a mail, and the recovery sends one resolved mail. Every job's own alert and record are kept. Failure and incident mails keep the ScheduleIT button and add a link to the environment's page in the Invardia portal.
- **Invardia's signed support requests are verified:** a support session asked by Invardia's support app opens only when Invardia's signature, the installation, the expiry and the ticket all check out and the request has not been used before; a support setting change needs such a signed approval for exactly that value, used once within 15 minutes. Anything else is refused and recorded in the audit trail. The status report also lists the newest support sessions (when opened, until when, closed, level). The database part of both arrives with the next installer run.
- **Smaller fixes:** the customer CA setup script 1.0.5 disables the certificate on removal instead of deleting it; the installer 1.0.12 and the server agent installer 1.1.9 print what they downloaded, from where, and its SHA-256; a rejected licence request is never asked again by itself, only after a person's new request; a brief Ubuntu update error no longer fails the security image update, and the image clean-up in the status report is always the running version's; a deploy never removes a job's database connection; an installation with no jobs of its own no longer reports an error for the last day's runs.

## 1.2.47 - 2026-12-10
- **Pick people by name everywhere:** every field in the portal that names a person or a mail recipient - the alert recipients (Settings and Get Started), a job's "Also mail", the recipients per group, the sender mailbox and the mail check mailbox - now searches the people ScheduleIT knows by name and fills in their mail address; a typed address still works.
- **Support sessions need Invardia's signed request:** Invardia's support app can no longer open a support session on its own request alone. Until Invardia signs each such request and ScheduleIT verifies the signature, opening one this way is refused with a plain reason and recorded in the audit trail, and the settings Invardia support may change are refused the same way. Closing a session still works at once; a session you allow yourself in the Invardia portal is not affected.
- **The status report names the images actually running:** the status report names, for each job and the portal, the image it really runs (its registry digest and its Microsoft base image), and carries the result of the last image clean-up per repository. A new version is tried on Invardia's own installation only once every part runs that version's own images.
- **Installer 1.0.11 ends with the licence state and waits when Invardia is busy:** the installer's last line says the installation's real licence state ("Deployed. Licensed (valid)." on a licensed installation) instead of always "waiting for its licence"; when Invardia answers busy while the installer fetches the install package or the channel, it waits the time Invardia asks (at most 2 minutes, three tries) instead of stopping.
- **Smaller fixes:** the security image update job notes once on Invardia's task when a newer Microsoft base cannot clear a finding; a sign-in token with a nonce is refused first by the portal's API; the rights Invardia grants on its own services are matched to the exact resource; the customer CA setup script 1.0.4 restores a removed certificate first and its removal changes nothing when the key vault does not answer; the prepared support query path (still off) reads its newest rows first and, when switched off, also removes its registry and queue rights and its queue.

## 1.2.46 - 2026-12-10
- **Security: an unused SDK tool removed from the job images:** the job images no longer carry the .NET SDK's developer tools, which held an old cryptography library (Microsoft.Bcl.Cryptography, a published vulnerability); the build now fails if any copy of it is left, also when the security image update job rebuilds an image. The portal uses the fixed version of that library.
- **Security image update tasks are closed by the security scan:** the security image update job no longer marks a finding as solved itself - Invardia's scan of the running image closes it once the finding is gone. When a newer base image cannot clear a finding, the job says so plainly instead of failing.

## 1.2.45 - 2026-12-10
- **Running the installer again goes through:** on an existing installation, running the installer again no longer stops at the security image update job's scope check - a job name an earlier deploy left in that job's settings is put right by the same run. A job that runs ScheduleIT's image outside the rights list still stops the run.
- **A queued OS check is waited for:** the security image update job counts its wait from the moment the registry's operating-system check starts, waits up to 15 minutes for a check still in the registry's queue, and decides a check still queued after that on its next run - never a failure.
- **A stricter check of application calls:** a call that presents roles is taken as an application only when its token also says it was issued to an application; roles alone never prove one.
- **Support queries, still off, safer when switched off:** the prepared support query path is taken down cleanly when it is switched off again (its database user, job and support sender right removed and checked), and it reads long run details in full. It stays off until it is enabled.
- **Every feature or fix release takes a new version:** a release that changes code, features or security fixes always takes the next three-part version number.
- **Rights Invardia grants on its own services are listed:** the rights Invardia grants to ScheduleIT's own identities on Invardia's services are named on the rights list, so they are no longer reported as extra.

## 1.2.44 - 2026-12-10
- **A stricter portal sign-in:** the portal's built-in sign-in accepts only access tokens issued for ScheduleIT's own API; a person's sign-in (ID) token is never taken as access. Setup sets it, and every update run checks it and puts it back.
- **Support queries for private installations - prepared, off:** a read-only way for Invardia support to read a fixed set of troubleshooting views when the database is not reachable from outside. It is built but switched off: nothing is created in your installation until it is enabled.

## 1.2.43 - 2026-12-10
- **Your company's CA certificate - a truer status:** ScheduleIT shows the certificate as off only when every app and job could be read and none still carries it. A part it could not read keeps the warning open and is named. When the key vault's removal mark cannot be read, ScheduleIT says so - it never reports the certificate as deleted by hand on that read.
- **Every change is recorded:** when the update job takes the certificate off a part, or writes it to one, the change is recorded in the audit trail even when Azure's answer could not be read back; the next check reads it again.
- **A clean switch-off, also when it fails:** the setup script Set-ScheduleITCustomerTrustCa.ps1 1.0.3 takes its removal mark off again when the certificate's delete fails or does not read back, so a certificate still in use is never shown as removed. A removal mark found beside a certificate that is still there is reported in the update job's log.
- **Stricter server enrollment:** a server's enrollment accepts only an app's own access token; a person's sign-in (ID) token is refused.
- **Documentation:** the setup page explains how the certificate is switched off through support, and what happens when it is deleted by hand.

## 1.2.42 - 2026-12-10
- **Your company's CA certificate - a certificate in use keeps working when it expires:** the certificate ScheduleIT already carries is kept exactly as it is, also after it has expired, so an expired certificate never stops an update or a setup re-run (you still get the expiry mails). A new or changed certificate is checked in full, and an expired one is refused.
- **A clean switch-off through support:** when Invardia support removes your company's CA certificate with the setup script Set-ScheduleITCustomerTrustCa.ps1 -Remove, the script marks the removal in your installation's key vault, and ScheduleIT then shows the certificate as off - no warning stays open. The script reads the removal back as done only when the key vault answers that the certificate is gone; access denied, throttling or an error is never taken as removed.
- **A certificate deleted by hand no longer stops ScheduleIT:** if the certificate is deleted from the key vault outside the setup script, ScheduleIT's update job takes it off every app and job that still carries it - a reference to a missing certificate would stop that part from starting - with the rights it already has; it never removes a right and reports only what it really took off. A warning stays open until no read of the certificate is left; finish with the setup script's -Remove. A key vault that cannot be read (access denied, throttled, unavailable) never changes anything.
- **Steadier security image updates:** the security image update job defers a build that could not finish before its swap time, says clearly when part of an update was already released, reads its own saved state back at once and never writes a state value longer than Azure keeps.

## 1.2.41 - 2026-12-09
- **Your company's CA certificate for a firewall that inspects TLS (opt-in):** off by default. When your firewall inspects TLS, Invardia support sets up your company's CA certificate together with you during onboarding, through the Support app and the setup script Set-ScheduleITCustomerTrustCa.ps1 - never self-service; there is no switch in ScheduleIT. The script checks the file before anything is written (public CA certificates only, never a key; weak keys, old signatures and expired certificates are refused, each naming the certificate and the reason), reads back every step, and prints the hosts your firewall must still allow and must not decrypt (Azure platform traffic - image pulls and builds - and Microsoft sign-in). ScheduleIT trusts the certificate for its own outbound calls only.
- **Shown read-only in the portal:** Settings > Web app shows the card "Customer CA certificate (firewall TLS inspection)" - on or off, each certificate, its SHA-256 thumbprint and when it expires - and its alerts. On Windows servers the on-site agent only checks that the certificate is in the computer's trusted root store and says so; you import it there.
- **Warnings before it expires, and when it cannot be read:** your admins get a mail 30, 14 and 7 days before a customer CA certificate expires and when it has expired, a mail when it is not on every app and job, and one mail, "The customer CA certificate in ScheduleIT cannot be read", when ScheduleIT could not read it on its last check - it then keeps the current setup unchanged. Each of these mails carries its own next step.
- **Updates keep it:** image updates and installer re-runs keep the certificate (it lives outside the image) and never take it off; only Invardia support removes it, together with you.

## 1.2.40 - 2026-12-09
- **A slow OS check no longer fails the security image update job:** the job now starts the registry's operating-system check for every image side by side and waits for each until it ends (at most 11 minutes). A check that is still running is decided on the job's next check - it reads the same check again instead of starting a new one, and never reads it as "nothing to update"; the images whose Microsoft base moved are updated meanwhile, only the undecided image waits. A check still undecided after three tries, or a check that really fails, is reported as an error. Your installation's image update job gets this change with the next security image update or the next installer run; until then it works as before.

## 1.2.39 - 2026-12-09
- **Database statistics kept fresh on every table:** the statistics refresh now runs through one approved database procedure that reads every ScheduleIT table and refreshes only the statistics more than 10 % out of date - sampled, bounded in time, never failing a run. The update job runs it once a day and after it purges old audit rows; the command job runs it after it collects directory data. Your installation gets the procedure at the next installer run; until then the refresh is skipped with one warning.
- **An alert when Invardia stays busy:** when Invardia answers "busy" for more than 2 hours in a row (8 update runs), the update job writes an alert line. The run itself is still not failed.
- **The installer goes on when you are ahead of your ring:** running the installer again no longer stops when your installation already runs a newer version than its ring offers; it says so and goes on. A busy Invardia, an unreadable or held release still stops it, in plain words.
- **Failure causes judged only from ScheduleIT's own error handling:** a run is named as an Azure platform error only from ScheduleIT's own calls to Azure - never from a line your job printed.
- **The rights check has its own time limit:** the rights check on every update run stops after 2 minutes at most and keeps the last result, so it never holds up the rest of the run.
- **Licence back-off capped at 24 hours:** a stored "try again later" time for the licence or its renewal is never more than 24 hours ahead, and the capped time is saved.

## 1.2.38 - 2026-12-09
- **The rights check runs on every update run:** the update job now reads the rights each of ScheduleIT's own identities really holds in Azure and Microsoft Entra on every run (every 15 minutes) instead of once a day, so a right removed or added by hand between two days shows at once. It uses the same read-only rights as before - no new right - keeps one fixed-size record, and writes the full report only when the result changes (else one summary line with the read's cost).
- **A busy Invardia never fails an update run:** every call the update job makes to Invardia - the release check, the release package, the licence and its renewal - honours Invardia's "busy, retry after" answer: at most three attempts, both forms of the answer, and one bounded wait per run. When Invardia stays busy, the run reports "waiting" and the next run tries again; it is never a failed run.
- **Clearer failure causes:** a run that fails because of Azure's own servers (a server error after the retries) is named as an Azure platform error, not as a fault of your job. A run stopped by a forced update is reported as cancelled - a warning, not a failure. Each run report carries a short detail of the error (at most 500 characters, with secrets masked first).
- **Database statistics kept fresh automatically:** the installer turns on background statistics updates for the database and reads the setting back - a busy database is a warning, never a stopped install, and the next installer run sets it. The update job refreshes only the statistics that are more than 10 % out of date - after it purges old audit rows, and once a day at the start of a run - bounded in time and never failing the run, with the rights it already holds.
- **Old locked images cleaned up:** the image clean-up after a build now also deletes an old image that is locked - it unlocks it first, in ScheduleIT's own repositories only, and never an image that runs - and reports, per repository, how many images it found, kept and deleted.
- **The job list stays in the status report:** when Invardia refuses one field of the hourly status report, the report is sent again without just that field; your job list, alerts and last run are always kept.

## 1.2.37 - 2026-12-09
- **A lower version never stops your updates:** when Invardia's signed channel offers a version LOWER than the one your installation runs and the release is not marked as a rollback (or its version cannot be read, or a ring change would step it back), the installation stays where it is and reports it: the update run succeeds, the status report names the offered version as available, and the audit log records the refusal once per offered version - no longer a failed run every 15 minutes. A marked rollback is installed as before.
- **Image updates named by Microsoft's image:** every security image update is named by Microsoft's image, its .NET version and Microsoft's release date - in What's new, the release notes, the update job's lines and audit trail, and the portal's Security page - never by a ScheduleIT version number.
- **Each version's newest run in the status report:** the hourly status report to Invardia carries, next to the last finished run, the newest finished run of each version seen in the last 24 hours, and a failed step of the last run carries its error code and class - so a new version is judged on its own runs.
- **The image update job updates itself again:** the security image update job brings itself to its new image by changing only the image of its own job, as it does for your other jobs, so it no longer needs a right it does not hold; a change that does not read back is put back. It also restores the 7-day run limit (and no automatic retry) of your jobs in the same change.
- **Release packages in both layouts, and a rights read-back:** every part that reads a release package from Invardia - the update job, the cloud jobs, the server agent, the security image update job and the installers - takes both the current package layout and the coming plain-folder layout, after the signature check and with a stricter unpack. The installer reports any Azure right of ScheduleIT's identities that its rights list does not name, and the status report names whether the installation is a customer or the vendor installation.
- **Built on Microsoft's .NET 10.0.16 images:** dotnet/sdk:10.0-noble and dotnet/aspnet:10.0-noble-chiseled-extra (released by Microsoft 2026-12-08), which every installation already received as a security image update.
## 1.2.36 - 2026-12-08
- **Invardia's support may change four settings for you, and nothing else:** during a support session you allow, at support level troubleshoot or setup, Invardia's support may change only the alert level of one job group (critical, standard or everything - never off), a one-off maintenance window (at most 14 days) or its removal, a holiday calendar, and the installation's default number format. Each change names its ticket and a reason, is saved and checked exactly like a change you make in the portal, and is written to your audit trail (category support) with the old and the new value - a refused attempt too. It reaches an installation at its next installer run.
- **A rollback only when the release says so:** the update job installs a signed release with a LOWER version than the installed one only when Invardia's signed release is marked as a rollback. Without that mark it is refused, recorded in the audit log and the update run fails - never a quiet step back; a marked rollback is named as one in the audit log and the update log.
- **One setup path for every installation:** Invardia's own installations are now deployed and updated through the Invardia Support app like a customer installation - never a standing admin identity, the same single database admin path through the database admin group, and every temporary right opened for a run and closed at its end.
- **Sturdier image clean-up:** the clean-up of old images after a build counts and reads every list safely, also when there is exactly one image, tag or reference, and is now tested end to end under strict checks.
- **Fixes:** masking secrets in error text has fixed bounds (a name prefix of at most 64 characters, at most 4096 characters checked), so a very long value cannot slow it down; a notice about held runs goes out at once when different jobs or servers are held, even at the same number; a failed write of the setup report's state is now a warning; a new version's proof run gets 15 minutes to start.
## 1.2.35 - 2026-12-08
- **A daily data-health verdict and notices when a run is held:** once a day the installation tells Invardia whether its run data is healthy (runs, stuck runs, the job list, the database, the status report and the run results), and it sends a notice when a run is refused or blocked, or a server refused the newest job list - and again when that clears. It sends counts and states, and the job's name only when exactly one job is held; never a job's output. It is on for every installation that sends the status report, like the setup report.
- **The portal's health in the status report:** how often the portal restarted and failed its health check in the last hour and the last day, and when and why it last restarted, read by the update job every 15 minutes with the right it already holds.
- **A status report right after a run:** the installation also reports right after one of your jobs starts or ends, at most once every 15 minutes; a run's record now names the version that really ran it.
- **Error text is masked before it leaves the installation:** common forms of tokens, keys and passwords - also with a prefixed name such as DB_PASSWORD or in a URL-encoded address - connection secrets and certificate blocks are replaced before error text goes into a run record, a setup step or a report.
- **Fairer judging of job rights:** a job's identity is judged on its runs within twice the job's own interval (at least a day, at most eight days), so a weekly job is no longer shown as unknown.
- **Fixes:** an installation without alert mail is no longer flagged for the mail checks or the alert recipients; the image clean-up no longer stops when exactly one image is to be deleted, and its report counts the images kept because they are less than a day old; when the installer stops on a right it must not find, it names the exact assignment to remove.
## 1.2.34 - 2026-12-08
- **Running the installer again no longer stops at the security image update job:** since 1.2.33 the update job's identity can read the installation's resource group, and the installer's check that this identity holds no right on the security image update job counted that read right too, so every installer run stopped at "Deploying the security image patch job". The check now counts only rights that can change the job; the rule itself is unchanged.
- **Old images are cleaned up after a build again:** the clean-up after a build stopped with a warning about an image's creation time it could not read; it now plans and deletes as intended (images younger than a day are still never deleted).

## 1.2.33 - 2026-12-08
> **This update includes everything in 1.2.32**, which went only to Invardia's first installation: an installation on 1.2.31 gets both. The 1.2.32 points are listed under its own heading below and summed up in the last line here.
- **The installation checks its own rights every day:** the update job reads the rights each of ScheduleIT's own identities really holds in Azure and Microsoft Entra, compares them with the rights it should hold, and reports a right that is missing or one it should never hold. It also reports who can administer the installation's database, and names a member who should not be there. **The read rights this check needs (Reader on the installation's resource group, and two read-only Microsoft Graph application permissions that are TENANT-WIDE: they read the tenant's app registrations and group memberships) reach an installation at its next installer run.** Until then the check says "unknown" for what it cannot read; it never fails a run.
- **The base image of every part is reported:** the installation reports which Microsoft base image each part runs, also for images built before this update - the update job proves the base by comparing the image's layers with Microsoft's, once a day, without a rebuild and without a new right.
- **Ubuntu security updates at every build:** the job images ScheduleIT builds, and the security image update's own rebuild, take Ubuntu's latest security updates during the build and check that the image still starts. The portal image is unchanged (a minimal Microsoft image without a package manager).
- **Old images cleaned up after every build:** after every build only the images that run and the new one stay in your registry (no previous image is kept); the rest is deleted and the result read back.
- **Database statistics health:** the hourly status report says whether the database refreshes its statistics in the background. After the next installer run it also says how many statistics are out of date and when they were last refreshed, through one read-only database procedure that only the status report may run.
- **Status report:** it now also says whether the portal is protected by Microsoft's built-in sign-in.
- **Fix:** the daily documentation check mail links to the Health page, like the other alert mails.
- **From 1.2.32:** a Community installation now completes (the cloud jobs step accepts the Community release); the licence is checked once a day; the setup report goes to Invardia support by default; a finer licence state in the status report; a new version is held before the wider rings until no job got worse on the first installation that runs it.
## 1.2.32 - 2026-12-08
- **A Community installation now completes: the cloud jobs step accepts the Community release.** Before, a Community installation stopped at "Deploying the cloud jobs" because the step took only the Pro channel's signed release; a Community installation now also reports the version it runs, and the update job's log names the channel it used. When the step finds no usable release, a Community installation is now told its own next step: wait for the update job to apply the Community release, then run the installer again.
- **The licence is checked once a day:** an installation with a licence asks Invardia at most once a day, with proof that it holds its licence, whether it is still the newest one. When it is, nothing is stored and only the time of the check is recorded; a replaced licence is picked up and checked exactly like the first one.
- **The setup report is on by default** for every installation identified to Invardia, like the hourly status report: existing installations start sending it with this update, without being deployed again. It can be switched off when the installation is deployed.
- **Status report:** the licence state now also says "waiting" (the licence is not there yet) and "unreadable"; the grace end date is sent only while the licence is in grace.
- **Releases:** a new version is held before the wider rings until Invardia's check shows that no job got worse on the first installation that runs it.
## 1.2.31 - 2026-12-07
- **Community installs from its public download:** the installer (1.0.8) and the server installer (1.1.7) build the Community parts from the signed public source release after the signature and SHA-256 check; the update job and the cloud jobs do the same.
- **A bar when a setting is off** on Today, Jobs, History, Packages, Servers and Health: the setting in the Settings page's words, what it means on the page, a link to it.
- **The security image update keeps itself current:** it updates its own image from the signed release, reads its definition back field by field and restores it on any other change.
- **Status report:** licence state, the Microsoft base images that run, and the last 24 hours of your scheduled runs (started, succeeded, failed, missed, late).
- **Removed:** the unused remote trigger (its routes, setting and sign-in role).
- **Licence renewals now arrive:** before 1.2.31 an installation never asked for its licence again after the first claim, so a renewed, re-issued or upgraded licence (for example to Pro Business) was never picked up. The update job now asks again when Invardia says the licence was replaced, in the last 30 days before it ends or in its grace period; it checks the new licence exactly like the first one and keeps its key.
- **Fixes:** the edition shows at once when a licence arrives; the installer's base-image check; a plain message when an installation's production setting does not match its support environment.
## 1.2.30 - 2026-12-07
- **Queue-started jobs keep their trigger:** every change ScheduleIT makes to a job or the portal in Azure Container Apps (deploys, the update job, the security image update) now uses Azure's API version 2025-01-01, which keeps the managed identity of a queue trigger; older versions silently removed it, and the job then never started. ScheduleIT refuses such a change at an older version before it is sent, and after a deploy it reads each queue trigger back and stops when its identity is missing. The security image update job runs its own image, which the update does not replace: it gets the fix when the installer runs again (Invardia support does this for each installation).
## 1.2.29 - 2026-12-06
- **ScheduleIT Community and the free 60-day Pro trial, with the one installer (version 1.0.7):** `-Edition Community` installs the free edition - no licence and no licence request; the release and every later update come from Invardia's signed Community channel on ring 2 or 3. `-Edition Trial` installs Pro with the free 60-day trial licence (public network): the same install and the same licence request as Pro. The portal shows "Pro trial" and a banner with the end date and the days left, then that the trial has ended; nothing is deleted when it ends and your jobs keep running.
- **The installer keeps your update ring:** run without `-UpdateRing`, it takes the ring Invardia has on record for your tenant, so running it again never moves an installation to another ring (until now it went to ring 3); ring 3 only when nothing is on record. The install report says where the ring came from.
- **Invardia support can take a one-run subscription right:** with `-SupportGrantsSubscription`, an install made through the Invardia Support app - only where you gave it User Access Administrator at a management group or the tenant root - grants the Support app Contributor on the subscription for that run only, removes it at the end (also when the install stops), reads both back and lists them in the install report.
- **Fixes:** a slow Azure region no longer stops an install after 15 minutes - it waits up to 45 minutes while Azure is still creating the Container Apps environment, says how long it has waited, and stops at once only when Azure reports a failure; the portal, job image and image patch builds and the first release's download each use their own temporary files, removed at the end, so two installations of the same release can deploy at the same time.
- **A mail only for a problem that recurs:** a failed run or a missed start now mails only after 3 in a row (a job that runs once a day or less often still mails on the first); each job can set its own number from 1 to 5, up to the starts one day holds. A run that stops reporting mails after 60 minutes instead of 10. Below that the alert is still recorded and shown as "mail after 3 in a row". Security alerts still mail at once.
- **A server restart no longer leaves a run "Running":** when the agent starts again, a run that the restart cut off is closed as failed with the reason, recorded in the audit trail and reported; it sends no failure mail.
- **An open AD Connect wizard is not a failure:** the AD Connect sync jobs end as a warning with the reason while the wizard is open, and fail only if it stays open for more than 2 hours.
- **Update fixes:** a newly issued installation key is used at once; a licence that is approved but still being signed is waited for instead of failing the update job; a refused licence request is asked again after 1 hour (at once when Invardia has been updated since); the database audit no longer sends an empty filter; the update job no longer warns about jobs your installation does not have.
- **Status report:** it now names the edition (Pro, Community or trial) and lists the open alerts, so Invardia can watch the runs of Pro installations and act at once on a run that hangs.
- **Admin cmdlets 1.1.2:** `Get-SitAudit` returns the audit trail as the portal's Audit view shows it, with its filters.
- **Fixes in the portal:** on the Jobs list, the column headers now stay under the page header while you scroll and never cover a job's row - before, they sat one row down inside each group, over its second row. On the New job form, choosing "In Azure" now hides the server-only fields completely; their search boxes stayed visible and pushed the labels and fields out of line.
- **Docs:** two new pages - "Community edition: the scripts you run" (the install, what is included, updates from the signed Community channel, and the coming anonymous heartbeat with its opt-out) and "Start a 60-day trial" (`-Edition Trial`, what happens when the trial ends, moving to Pro).
## 1.2.28 - 2026-12-05
- **The jobs in Azure run without any server:** many installations run all their jobs in Azure and never add a server. Until now a new installation had no job list until its first server was added, and every job in Azure stopped on that - the update job before it asked Invardia for the licence. Now the update job, the hourly status report, the commands job, the script package runners and the cloud job runner treat a job list that does not exist yet as an empty list, so cloud jobs, the update job, the status report and the licence request all work on an installation with no server, and the licence request goes out on the first run. A job list that exists but cannot be read still stops the run, as before - it is never taken as "no jobs". The install report's next steps say that a server is optional for cloud jobs. Not changed yet: Get Started and the setup checklist still list a first server (or an Azure runner) as a step, and the setup checklist shows an empty job list as missing; that changes in a later release.
- **The installer, version 1.0.6:** it creates the empty job list in your installation's own database once, and never overwrites a list that is already there (the step is in the audit trail, and the install report names the job list). It waits for Microsoft Entra to finish creating the new app registration, its sign-in identity, the SQL admin group and their rights (up to about a minute each) instead of stopping, and after the SQL admin group changes it waits until the database admin rights are really there, not only the sign-in. Each run unpacks the release into its own work folder, removed at the end, so two installations can run at the same time on one computer.
- **Fixes:** when the installer cannot write the empty job list it reads it again, and says "kept" only when a list really is there; if the audit row for that step could not be written, the install report says so; the install report's job list line also reaches the mail about the install; the release check that every file an image build needs is handed over now looks only at the files actually copied for the build.
## 1.2.27 - 2026-12-05
- **Cloud jobs deploy again:** since 1.2.25 the script package runner's image records the ScheduleIT version it runs, but the deploy did not hand that version file to the image build, so every cloud-jobs deploy - a new installation's first install included - stopped while building that image. The file is now included, and a test checks that every file an image needs is handed over.
## 1.2.26 - 2026-12-05
- **Customer installs finish on the first run:** the SQL step no longer writes an empty permission line for the Invardia Support app's read-only role (a customer install stopped on it), and adding to the new SQL admin group waits for Microsoft Entra to finish creating the group (up to a minute) instead of stopping.
- **Users and roles, safer:** the Users list now shows every entry. If two entries show the same address, both are marked "duplicate" and you can remove the one that is wrong. When you add a person, ScheduleIT first asks your directory who has that address, so a role never goes to someone whose old address it was. An entry that could not be cleaned up is never left hidden.
- **Adding a server:** when a server's proof of identity is refused, the message now says what to check next, and the reason is kept in the audit trail.
- **Install report for the owner:** an installation that Invardia sets up for you through its support app now hands its install report to Invardia the moment it ends, ready to go out as one mail. The report also names your company when the install stopped early, and lists each right the support app gave itself for the install, closed again at the end. Installer 1.0.4.
- **Fixes:** a security image update is no longer marked failed because of a warning left from an earlier update.
## 1.2.25 - 2026-12-05
- **Every run names its version:** runs in Azure now record the ScheduleIT version that ran them, as runs on your servers already did, and the hourly status report names the newest finished run that has a version - so a new release is proven by real runs.
- **Fixes:** when Invardia refuses an hourly status report and ScheduleIT sends a shorter one, the shorter one now keeps the last finished run (it proves a new release works), and the log says why the first one was refused and what the second one left out.
- **Corrections to the 1.2.24 notes:**
  - The package mailbox's alert now really closes when its runner is no longer deployed: the deploy tells the alert job, and the alert closes without a mail, recorded. An installation deployed before 1.2.25 gets this with its next installer run; until then the alert stays open, as in 1.2.24.
  - The database's own record of a server's app id (from the server's database user) is a change to a signed database procedure. Updates never change signed procedures, so it reaches an installation with its next installer run (or SQL deploy); until then the server's app id is recorded as before.
## 1.2.24 - 2026-12-05
- **Sign-in checked with Microsoft's own library:** every sign-in token the portal accepts - a person's, and a server's proof when it is added - is checked with Microsoft's token library (signature, your tenant, the expected audience, expiry), the same way as Invardia's other products. A refused token gets no error text back; the reason is in the portal's log, and a refused server proof is in the audit trail.
- **Users kept by their Entra object id:** each person's role is kept under the person's Entra object id, which never changes, instead of the sign-in address, which can be renamed or given to someone else. The address is still shown. A person added before 1.2.24 is moved over at their next sign-in, recorded in the audit trail; someone added by an address ScheduleIT does not know yet shows as "not signed in yet" until the first sign-in.
- **Fixes:** a mail-check alert keeps its daily reminder until a check verifies the sender, and the package mailbox's alert closes when its runner is removed; a "refused job list" alert stays open while its server is silent; a security image update recorded again keeps its clean-up totals, and a missing total is a warning (a failed run when an image that should stay is missing); a cloned job never copies the remote trigger list; the update job says which waiting cloud commands it leaves to the command job; the database records a server's app id from the server's own database user.
## 1.2.23 - 2026-12-05
- **Security image updates in your own installation:** every installation now has its own image patch job, with built-in Azure roles on its own registry, its own jobs and its own portal only (never the support job). When a security image update (Microsoft's newer base image, named by its image, version and Microsoft's release date) reaches your update ring, your update job wakes it; the job checks Invardia's signature first and acts only on a signed update that is newer than the one it applied last (an old or replayed one is refused), rebuilds the images on exactly the base images the update names plus the newest Ubuntu security updates, swaps only the image (a running job is never stopped), proves the portal and the next runs, and otherwise puts the previous images back. Every step is in the audit trail; a rollback or a failure is reported, never silent. The update job wakes it through a queue of your installation's own, with a right on that queue only. **Action:** run the installer again once: it installs the job and its rights. Until then a security image update reaches your installation with its next deploy, as before.
- **Old images removed, said as it goes:** after a proven update only the images in use stay in your registry - with what they need, such as Microsoft Defender's attestations. Before anything is deleted ScheduleIT writes, per repository, how many images there are, how many stay and how many go, and afterwards how many are left. A support setting can switch it off per installation; it never fails an update.
- **The remote trigger is off by default:** the app-only remote trigger (`Invoke-SitJobTrigger`) is off at every installation: it answers "not found", so there is no internet entry point for it (owner 2026-12-05). The job page shows the remote trigger as off and its saved list read-only. A replacement based on a storage queue is being designed and comes to the owner before it is built.
- **Security inventory per release:** ScheduleIT keeps a list of every part reachable from the internet and every piece of its own security code, each marked as a Microsoft feature or our own code, and checks it again for every release.
## 1.2.22 - 2026-12-05
- **Alert mails that explain:** each alert mail says what happened, the likely cause (read from the run's log and the run data, for example a script that hung until its time limit, a refused right, a network call that failed, or a server that stopped reporting), what ScheduleIT already did, and the one next step, with a button that opens the run, the job or the Servers page.
- **One mail per problem:** a problem keeps one open alert. It sends one mail, at most one "still happening (N times)" reminder a day while it lasts, and one "resolved" mail when it clears. One stuck run no longer mails every hour.
- **Choose your alert level:** Settings > Mail & notifications > Alert level - Critical only, Standard (the default) or Everything, for the whole installation and, if you like, per job group. Critical alerts (failed, timed-out or refused runs, a server that stopped reporting, a run result that never arrived, security) always go out. A lower level only sends fewer mails: Health lists every alert, also those not mailed.
- **Fixes:** a job that runs every few minutes within set hours is no longer reported as missed outside those hours (the count starts at the first planned run of the day). A finished run whose result could not be sent to ScheduleIT at once is no longer lost: the server adds only the missing part of its log and records the run even when the log cannot be sent. If it still has not arrived after about 90 minutes (8 tries), the server tries once a day instead of every few seconds and you get one alert. The daily summary now follows the alert level too, and a security alert about the mail right clears only when a check proves the right is limited.
- **The database audit kept on every update:** ScheduleIT's update job checks the database audit every 15 minutes and puts it back when it differs - turned on, the same recorded events, read back and written to the audit trail. Only the routine statements of ScheduleIT's own high-volume service identities are left out; every sign-in and every change of roles, permissions, users or tables is recorded for everyone, the watcher's included. The audit is kept 90 days. **Action for an installation from before 1.2.22:** run the installer again once to give the update job its rights on the database server and on the jobs; until then the deploy keeps the audit and the run limits, and the update job says so instead of failing.
- **The 7-day run limit kept on every update:** the update job keeps its own jobs in Azure at the 7-day run limit on every update, read back and recorded - not only when ScheduleIT is installed or redeployed. Other jobs are kept at deploy: the update job may not change or start a job that holds rights it does not have.
- **The database audit, safer:** the update job keeps the audit with a role made for that alone (the audit setting and nothing else - never the firewall or the sign-in settings). Only servers that ScheduleIT itself enrolled are left out of the routine statement audit, and the support app, the deploy and the database administrator are always audited. When your SQL server already sends its audit to a target of your own, ScheduleIT leaves it alone and says so.
- **The package mailbox checked every day:** the identity that sends mail for script packages proves once a day, with a test send that is never delivered, that it may send only from the mailbox you chose. If it could send as anyone, the alert recipients get one security mail a day until it is limited again.
## 1.2.21 - 2026-12-05
- **One Settings page:** every setting is on one page with quick links per area - Mail & notifications, Schedules & what runs, Licence & updates, Users & roles and Web app. Each save is read back and shown on its card, with the reason when it did not land.
- **Numbers and times your way:** choose how numbers are shown in the status bar; an administrator sets the default for everyone. The status bar names the time zone that times are shown in.
- **Find people by name:** type part of a name and pick the person. The portal searches ScheduleIT's own list of people; a name it does not know yet is looked up in your directory by a background job and appears in about a minute. The portal itself never calls your directory. The lookup needs the directory read permission for that job, which is decided separately; until then the picker says so, and people ScheduleIT knows or a typed sign-in address still work.
- **A full audit trail:** every change records who made it and from where, the outcome, the value before and after, and links a click in the portal to what the server did. Refused actions are recorded too. The trail cannot be changed or deleted and is kept for 13 months: rows older than 13 full months are removed, as in Invardia's own trail. The audit trail is for SuperAdmins only (Readers and Operators no longer see it): they search it, export it as CSV and print it as evidence, with every time in one date format and the time zone.
- **Web app availability applied quickly:** switching the portal between always on and on demand in Settings takes effect within about 15 minutes, without a redeploy, once ScheduleIT's update job has its right on the web app. **Action for an installation from before 1.2.21:** run the installer again once to give it that right; until then the Settings card says so and a change applies at the next redeploy. The value given at install is only the first value; the portal setting decides from then on.
- **Long runs are never cut short:** every ScheduleIT job in Azure may run for up to 7 days, the most Azure allows, after the next install or redeploy (an update alone keeps the old limits); a job that hangs is stopped by ScheduleIT's own time limit for that job.
- **Fixes:** when a support session ends at its time limit, that is now always recorded in the database audit (applied when ScheduleIT is installed or redeployed).
## 1.2.20 - 2026-12-05
- **Every command ends in an outcome you can see:** Run now, Stop and the other commands are shown as waiting, taken up, done, refused with the reason, or lost when their server was removed, and are followed with no time limit. A command waiting for a server that is off, or a refusal you have not dismissed, stays in the bar at the top for up to 7 days, and a job's page lists its waiting and refused run and stop commands.
- **The same checks on the command line:** `scheduleit job run`, `job run -Failed` and `job stop` refuse what the server would refuse before sending it, with the same reasons as the portal, and follow the command until the server answers.
- **A fuller database audit:** the database audit records sign-ins, every statement, and changes to roles, permissions, users, tables and the audit settings themselves. Only ScheduleIT's own high-volume service identities (the servers, the portal, the watcher and the package runners) are left out; people, updates and support sessions are always recorded. The setting is applied and read back when ScheduleIT is installed or redeployed - an update alone does not change it, so run the installer again for an existing installation.
- **Updates follow your recorded ring:** your installation asks Invardia which update ring it is on and follows that ring; if Invardia has no ring on record, it keeps its own. The portal header shows the ring in use.
- **Alert mail:** a mail check that cannot reach Microsoft waits like any other result instead of trying every five minutes; the security mail names the mailbox that was checked and is sent again later the same day if sending failed; the first values from the install are written once, even when two administrators open the portal at the same time; a mail check mailbox kept across redeploys.
- **Support installs:** an install through the Invardia support app checks the exact app recorded for your environment and refuses any other; an install through the support app now names that app (installer 1.0.2, -SupportAppId).
- **Fixes:** a command picked up by an Azure job is no longer shown as refused; a rerun of failed jobs from the command line goes to each job's own server; `scheduleit job list` works again.
## 1.2.19 - 2026-12-05
- **Get Started:** the first item in the menu walks through the setup one step at a time: administrators, alerts, your first server, portal availability, rights for Azure jobs, your licence and support access. Each step shows its own fields and saves them exactly as the normal page does, with the same checks; a refused save stays on the step and says why.
- **What is still open:** a progress bar and one chip per step show what is done, required or optional. A step is done when the setting is in place, never because someone ticked it, and the number on Get Started counts the required steps still open. It stays in the menu after everything is done.
- **Find people by name:** when you give someone a role, type part of their name or address and pick them from the people ScheduleIT already knows, or type the sign-in address of someone new.
- **Lists you can search:** the fields with a known set of values are lists you type into to search: people, alert mail addresses, groups, servers, run-as accounts, packages and their versions, a package's entry script and rights profile, task types, schedule kinds, calendars, maintenance windows, jobs, gMSA domains and the choices of shared values. Where a new value makes sense (a new group, someone new) you can still type it, and what you typed is kept when you save at once.
- **Nothing happens silently:** Run now on a paused server, a job that is already running, or Stop on a job that is not running is refused at the click, with the reason and where to change it. Every change you send is followed until the server answers: a bar at the top shows what is still waiting and what was refused, History shows runs refused before they started, and every refusal shows its error code.
- **Counts where work waits:** Packages shows the versions waiting for approval, Jobs and its Today tab today's failed runs, and Get Started the required steps still open. While a required step is open, the alert recipients get one reminder mail a day with a blue button to the step; alert mails open the run with the same button.
- **Alert mail and support access in the portal:** choose the mailbox alerts are sent from and who gets them, in the portal, and a mail check mailbox that proves ScheduleIT sends only from its own mailbox; the values given at install are the starting point and your choice is kept. Get Started shows your support access level and any open support session. Searching your directory for people is prepared but off until enabled: it needs a permission that has not been decided yet.
- **More info per setting:** a More info button next to eight settings (portal availability, alert mail, alert recipients per group, the on-demand test server, finding people in the directory, maintenance windows, calendars, users and roles) explains in the portal what the setting does, the risk and the recommended value; switching on the on-demand test server or the directory search asks first.
- **Fixes:** a licence is judged only by what Invardia signed; messages to Microsoft 365 and Azure are sent as UTF-8 with the character set named, so letters such as æ, ø and å always arrive intact; the support connection to Invardia is called the "Invardia support link" everywhere you see it.
## 1.2.18 - 2026-12-04
- **Install ScheduleIT in your own Azure subscription:** one installer, two lines - your tenant id and your subscription id; every other setting has a default. It takes the signed release of your update ring, checks it, then builds the environment in your subscription: storage, a container registry, a Key Vault, Azure SQL, the portal with its Microsoft sign-in, and the cloud jobs. You sign in through your browser; Invardia can also install it for you, with every change it makes in your audit log.
- **Your licence arrives by itself:** a Pro installation asks Invardia for its licence and, once it is approved, gets its install key and its updates. Nothing is pasted into the product.
- **Safer names and regions:** new installations get Azure names that cannot clash with anyone else's, and before anything is created the installer checks that your region offers what ScheduleIT needs. The database may live in another region than the rest.
- **Support only as you allow it:** your own admin group is the database's administrator. Invardia's support app keeps no standing admin right: it may read, and gets admin rights only during a support session you allow in the Invardia portal, for at most 8 hours. What the install needed for itself is closed again at its end and checked, and the installer ends with a report of what it created.
- **The portal on demand by default:** it starts when someone opens it and costs nothing while nobody uses it; choose 24x7 in the installer or in the portal's Settings (a choice in the portal takes effect at the next install or redeploy).
## 1.2.17 - 2026-12-04
- **Community and Pro editions:** ScheduleIT now reads its licence. Without one it runs as Community: a complete scheduler on up to 2 of your own Windows servers. With a Pro licence it adds script packages and their approval workflow, Azure jobs, the remote trigger, advanced scheduling and alerting, and run with options. Security features are the same in both editions.
- **Clear limits, nothing stops:** Pro parts show "Available in ScheduleIT Pro" on Community. If a licence lapses, running jobs keep running and nothing is deleted; new Pro settings, Pro actions and Pro-only alerts need the licence again. Community includes 2 servers and a Pro licence 5, with packs of 10 more: a new server beyond that is refused with a plain message, servers already enrolled keep running, and the portal warns from 90 %. A Pro install waiting for its licence says so.
- **The edition in the portal:** the header and Settings show the edition, the servers used against the limit, and how long the licence is valid.
## 1.2.16 - 2026-12-03
- **Servers and accounts:** move a job to another server or account, and delete or reorder its tasks. Each server has its own page with its run-as accounts, script folders and jobs. Add a gMSA there: the page shows the exact steps for the domain controller and the server, and the server checks that the account works before any job may use it. ScheduleIT never grants the batch logon right itself.
- **Run in Azure:** once a rights profile is set up for the install, a job can run an approved package in Azure, on a shared runner for its rights profile. Profiles start read-only and are shown in plain words, with an estimate of the monthly runs. The approval screen shows what a package will run with.
- **From a script to a schedule:** create a job from an approved package; edit a package's settings as a form; convert a script into a draft package; try a package with a dry run that shows what it would change; a Developer role that saves versions but never approves; one test run by the author before approval, in Azure with no rights, once a rights profile is set up for the install.
- **Schedule rules:** repeating maintenance windows (weekly, or after Patch Tuesday) that skip or catch up runs, named holiday calendars, alert recipients per group, "finish by" deadlines with a LATE alert, and "wait for" other jobs.
- **Fixes:** Add server has a Copy button for the install command; a paused or silent server's runs no longer show as missed; alert mails open the run; run options reach a package in Azure; a server job's chain can start an Azure job; the notice after an update says whether it was a security update of the Microsoft base image (no feature changes) or a feature update to a new version; a new install's SQL server name follows the naming standard; built on the latest Microsoft .NET 10 base images.
## 1.2.15 - 2026-12-02
- **A New job form that guides you:** choose the server, what runs (an approved package and version, or a script on the server), who it runs as and when, from lists. Only the fields for your choice are shown, the id is made from the name, and SYSTEM vs a gMSA is explained. If something is wrong the form stays open and says what to fix; the new job then opens so you can activate it.
- **Clearer states:** a run that is still to come shows how the job did last time, next to its next time. Grey now only means switched off; every state has its own icon. A Needs attention list at the top of Today shows what failed or was missed, with the log and Run again, and the tiles filter the board.
- **Find and change jobs faster:** filter jobs by server, account, type, group and status, sort by any column, show them by group or as one list, and download them as CSV. The actions bar appears only when jobs are ticked and stays below the list. Edit a task's script, type, arguments and error handling, or add a task that runs an approved package.
- **The Security page shows where you stand:** the Microsoft base image each part runs on, its .NET version and whether it was up to date at the last check, and every security patch so far.
- **Look inside packages:** browse every file of a package version, compare it with the version that runs today, see what changed that matters for security, and which jobs use it.
- **A function library:** Help lists the functions a script can call, with parameters and an example to copy, plus the functions of every approved library package.
- **Fixes:** ticking a group takes only the jobs shown; a schedule with no day ticked is refused; what you type in a job's panel is kept while the page refreshes; History shows job names; Run again works for Azure jobs.
## 1.2.14 - 2026-12-01
- **A new header:** the header now shows which environment and ring you are on, a health light, the package versions waiting for approval, and one search box for jobs, servers and packages.
- **Light, dark or automatic:** pick a theme in the header. Automatic follows your computer's setting, and the choice is remembered in your browser.
- **Menu areas:** the menu is grouped into areas (Jobs, Packages, Servers, Health, Security, Settings, Help), each with at most a few tabs. On a narrow screen the areas open as menus.
- **More room:** pages use the full width of the window, a status bar at the bottom shows what is running, what failed today and what waits for approval, and input fields are white so they are easy to see.
## 1.2.13 - 2026-11-30
- **Faster, checked releases:** each change is now checked by what it actually changes. A wording fix needs one review, a code change two; every change runs every test, which stops at the first failure. A new release is applied within minutes instead of at the next 15-minute check.
- **Wrong text caught at once:** text customers read is checked for internal names, ids and placeholders when it is saved, and such a fix can ship on its own straight away.
- **Job scripts locked more tightly:** a job that loads a whole folder of scripts is now locked to every file in it. An added, removed or changed file stops the job until an administrator approves it again.
- **Fixes:** the blue "New" mark on Help comes back after a failed first load; a job secret is reported as your configuration only when the key vault itself refused it; the server agent never updates itself across a major version.
## 1.2.12 - 2026-11-30
- **Run problems explained for support:** every run problem ScheduleIT reports now has a code with a plain explanation and the steps to take, so Invardia support can answer straight away. A job that ran too long, was stopped or found something is no longer passed to the ScheduleIT team as a product fault; a failed or refused job and a job ScheduleIT itself could not start still are.

## 1.2.11 - 2026-11-30
- **Help area:** a new **Help** menu with a guide to every page and a glossary (**Help + glossary**), the product documentation (**Documentation**) and **What's new**: each version's new features and fixes, newest first, for every version ScheduleIT has shipped. A blue "New" mark shows after an update until you open What's new. Clicking the version in the header opens it too.
- **Support requests:** problems Invardia support reports about ScheduleIT are now picked up automatically when they arrive, also outside working hours. Only the hand-over is automatic; the fix is still done by hand.

## 1.2.10 - 2026-11-30
- **API retirement watch:** the weekly watch is now a backend job of ScheduleIT's own install only. It is no longer in the job list and never runs in a customer install.

## 1.2.9 - 2026-11-30
- **Invardia events:** the events job runs the docs check once per run, however many daily notices wait, and is woken only by a wake it can actually read.

## 1.2.8 - 2026-11-30
- **Invardia events:** a new system job reads ScheduleIT's support events from Invardia. It runs the daily docs check when Invardia asks, notes release and fleet notices, and leaves anything that needs action for Invardia to follow up.

## 1.2.7 - 2026-11-30
- **Forced updates:** when a forced update waits but the install's updater has stopped running, the install now says so to Invardia at once instead of staying silent.

## 1.2.6 - 2026-11-30
- **Updates:** the install reports its own update ring to Invardia, and a damaged update record no longer stops the watcher. Also the release for the live forced-update test.

## 1.2.5 - 2026-11-29
- **Update now and forced updates:** when Invardia raises "update now", the install pulls the release at once. A FORCED update first stops the running jobs (and never installs over one that will not stop), installs the version, and reports the result straight away.

## 1.2.4 - 2026-11-29
- **Updates through Invardia:** each install names its own update ring when it asks Invardia for a release (the first live pull of 1.2.3 was refused without it).

## 1.2.3 - 2026-11-29
- **Updates through Invardia:** ScheduleIT releases now come through Invardia's signed update channel, like the other products. Each install checks every 15 minutes, verifies Invardia's signature and the package, and the cloud jobs and server agents check the signature again before they install.

## 1.2.2 - 2026-11-29
- **Servers:** the server agent can follow a test channel (a canary) before every server gets a release, and reports the exact package it runs. Released to every server at once (owner 2026-11-29: "release"); the agent code is the reviewed 1.2.1 code.

## 1.2.1 - 2026-11-29
- **Security** is now an area of its own in the top menu; the security image release overview is its tab **Release timeline**.
- **Packages:** each package shows one plain status - what runs now, and what a newer version waits for (for example "waits for approval").
- **Jobs:** a job's details no longer show where it came from; a cloud job says its script comes from the released job code.
- **Security:** job scripts are no longer kept inside the job image; a cloud job runs only the released, checked job code.
- The weekly API retirement watch is switched off in the job list: it moves to Invardia's backend, where it runs once for the product rather than in every install.

## 1.2.0 - 2026-11-29
ScheduleIT 1.2: everything below down to the image update of 2026-11-26, released from 2026-11-27 to 2026-11-29. From 1.2.0 on, every release carries its own version (framework PUB-8).

### 2026-11-29
- **Libraries are part of the job's approval:** approving a job approves the library versions it uses at that moment.
  A newer library version reaches the job when you approve the job again. A library version that still needs input
  no longer stops the jobs that use it: they run with the newest ready one.
- **Security:** your own libraries now run with the same restrictions as the job (ConstrainedLanguage). Only
  ScheduleIT's own managed libraries run in full mode.
- **A guided approval:** the approve dialog shows which jobs will run the version, what it still needs, and every
  warning to tick off. The ticks are recorded with the approval. What a version still needs is now shown before it is
  approved, too.
- **Security image release overview:** a new portal page shows, for each security image patch, when Microsoft's new
  image was detected, when the patch started, when it was built and when it went live, with the time between steps.
  Only recorded times are shown. The patch job can only add these records.

### 2026-11-28 (1.2.0)
- **The first live package run in a container:** the read-only proof package ran in Azure as approved, with rights
  profile "none", as the separate unprivileged user, in ConstrainedLanguage.
- **Packages from a private GitHub repo:**
  - developers work in branches and pull requests, and every pull request builds and checks each changed package;
  - a merge delivers the changed packages to ScheduleIT, where each becomes a new version that is checked and waits for
    the MFA approval;
  - no secret is involved, and GitHub can only drop packages into an inbox: it can't read, approve or run anything;
  - opening the Packages page collects new pushes.
- **One source per package:** every package is managed in one place, which is the portal, your GitHub repo or
  ScheduleIT. The Packages list shows where. A GitHub or ScheduleIT-managed package is read-only in the portal, and a
  version from anywhere else is refused with the reason.
- **A guide for AI coding assistants** in the package repo: the package rules and every library function a package may
  call, generated from the source.
- **Security:**
  - a server can now only write run logs, and only reads releases and its configuration, so nothing running on a
    server can replace the agent that every server installs;
  - releases are published by the deploy identity alone.
- **Known findings can be accepted per job,** for a set time with a reason, and are then logged as accepted instead
  of being reported every day.

### 2026-11-27 (1.2.0)
- **Script packages (first part):** a new **Packages** page. Write a script in the portal, upload a .ps1, or upload a
  whole package as a .zip. Each saved version is checked automatically. A second SuperAdmin approves it with MFA, and
  the approval is bound to exactly that version. Saved versions and approvals can never be changed afterwards.
- **Packages on servers:** a job can run an approved package on a server that has opted in. The package is checked
  again on every run, and its code runs in PowerShell's ConstrainedLanguage mode.
- **Packages in a container:** a package can run in Azure as well, with rights profile "none". It runs as a separate,
  unprivileged user that can never reach the container's identity, and every deploy and security patch proves that first.
- **The first live package run:** a read-only proof package ran on the server as approved, in ConstrainedLanguage.
- **Package variables and "needs input":** fill in the values a package declares, including shared customer values,
  lists and Key Vault secret references. A version that still needs a value waits; the servers keep running the newest
  ready one.
- **Unattended security image patches:** an Azure job rebuilds the images on Microsoft's newest base and Ubuntu's
  security updates when a security patch is due, swaps only the image, proves it, and otherwise puts the previous images
  back. The cloud jobs and the portal now run on images rebuilt this way (same application, Ubuntu updates applied).
- The registry keeps only the images that run.
- **Log viewer:** a job's latest run opened from Today or from the job's run list now switches by itself to a run you
  start (or one the schedule starts) and follows it live - no need to close and reopen it. An older run stays put.

## 2026-11-26
- **Image update:** the portal runs on Microsoft's .NET 10.0.15 runtime image dotnet/aspnet:10.0-noble-chiseled-extra (released by Microsoft 2026-11-24; security update). No
  functional change.
- **Status report to Invardia:** it now names the installed version, the last finished run (when, how long, result) and,
  while jobs run, when each is expected to end.

## 2026-11-25
- Cloud run now from the portal is carried out by the event-triggered worker again (it had fallen back to the
  15-minute check).

## 2026-11-24
- **Log viewer:** opened on a job's last log, it switches to a new run of that job when one starts and follows it live.
- **Cloud run now / stop** from the portal are carried out by an event-triggered worker instead of waiting for the next
  background check; the background checks run every 15 minutes instead of every minute.

## 2026-11-23
- **Image update:** rebuilt the same evening on Microsoft's next .NET 10.0.15 SDK image dotnet/sdk:10.0-noble (released by Microsoft 2026-11-23; security update). No
  functional change.
- **Image update:** the cloud job image and the portal build on Microsoft's .NET 10.0.15 SDK image dotnet/sdk:10.0-noble (released by Microsoft 2026-11-23)
  (security update). No functional change.
- **Agent 9845306:** each server's status shows its job-list version again after the agent restarts. The command-line
  view names the database it reads.

## 2026-11-21
- Documentation brought up to date: status overview, owner decisions in the design, current layout.

## 2026-11-20
- **Site lines in every hand-over:** ScheduleIT's text on invardia.com is corrected with each release. It supports
  replacing text, removing a list item and adding one, and is checked before it is handed over.
- **Windows test lane:** the allowed-folder guard (a job may only run a script from an approved folder) is now tested
  on Windows too.
- **Storage retirement tool:** a read-only readiness report for the old storage tables. It removes them only after 30
  clean days on the database and no earlier than 2026-12-20.
- **Setup health at the support backend:** ScheduleIT reports its setup steps and controls once a day and on every
  change. Job identities' rights are proven from use: every identity needs a good run each day, and a refused right
  turns the check red.
- **Onboarding:** the setup steps and controls catalogue was handed over to the support backend, so support sees the
  same checks as the Health page.
- **Database:** jobs, schedules, run history, audit and settings moved to a managed SQL database with no passwords;
  every version of the job list is kept, and updates apply schema changes without an admin.
- **Cloud jobs:** a script change takes effect at the next run without an image rebuild, and every schedule type
  works (days of the month, first / last workday, Danish holidays skipped).
- **Portal:** Health page, run trend (last 30 runs) and the full run record. Today's board shows a rerun in the slot
  it replaced.
- **Daily documentation check** against the running release.
- **Mail:** a daily check proves the mail right is limited to ScheduleIT's own mailbox.
- Server installer 1.1.2.

## 2026-11-19 - 1.1.0
- **All scheduled jobs moved off VisualCron**, one at a time between two runs, each switch read back and reversible.
- Local jobs through Windows Task Scheduler (system account or a group managed service account), cloud jobs as Azure
  Container Apps jobs, each with its own identity.
- Portal and CLI: groups, run now / stop / (de)activate one, several or a group, rerun failed, schedules with the next
  5 runs, add / clone / remove jobs and tasks; every change checked, versioned and audited.
- Only approved scripts run (the script and every file it loads are pinned by SHA-256).
- Servers: add with a one-time code, pause, resume, remove; agents update themselves.
- Job rules, maintenance windows, a secure remote trigger, the Users page with roles.
- Watcher mails (failed, silent, missed, agent down), findings mailed while the job stays green.
- Connected to the Invardia support backend: hourly health report and a record of every run.
- Support scripts published at invardia.com/support/sit (admin cmdlets 1.1.0, server installer 1.1.1).
