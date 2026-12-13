# ScheduleIT — features

> Delivered features only, per chapter, in plain language. Items arrive here from `REQUIREMENTS.md` when they are live.
>
> **Product version live: 1.2.50** (2026-12-13: a security fix - an approved Invardia support session opens its temporary database access again, read from the session id Invardia sends. Before: 1.2.49, 2026-12-13: an on-demand portal stops again when nobody uses it - ScheduleIT's own health check no longer keeps it running. Before: 1.2.48, 2026-12-13: customer images follow each new version (built and proven in the installation before the job code moves, rolled back together); an "Open ScheduleIT" button in the Invardia portal from the portal address in the status report; one mail per incident instead of one per failed job, with a link to the environment in the Invardia portal; Invardia's signed support requests verified, a replay refused; the customer CA setup script 1.0.5 disables instead of deleting. Before: 1.2.47, 2026-12-10: pick people by name in every person and mail field; a support session opens only on Invardia's signed request (refused until Invardia signs, closing still works); installer 1.0.11 ends with the licence state and waits when Invardia is busy; the status report names the images actually running and a new version is tried only on its own images. Before: 1.2.46, 2026-12-10: a security fix - the job images no longer carry the .NET SDK's unused developer tools with an old cryptography library (a published vulnerability), the build fails on any copy left, the portal uses the fixed library; security image update findings are closed only by Invardia's scan of the running image. Before: 1.2.45, 2026-12-10: running the installer again on an existing installation no longer stops at the security image update job's scope check; the image update job waits for an operating-system check the registry still holds in its queue; a feature or fix release always takes a new three-part version; an application call to the portal needs a real application token; the prepared support query path is taken down cleanly when it is switched off and reads long run details in full; the rights Invardia grants on its own services are on the rights list. Before: 1.2.44, 2026-12-10: a stricter portal sign-in - the portal accepts only access tokens issued for ScheduleIT's own API, set at install and kept by every update run; a read-only support query path prepared for private installations, off until it is enabled. Before: 1.2.43, 2026-12-10: a truer status for the customer CA certificate - shown as off only when every part was read and none carries it, a removal mark that cannot be read never taken as a deletion by hand, every change to it recorded in the audit trail, a failed removal through support never shown as removed; a stricter token check at server enrollment; the setup page explains the switch-off. Before: 1.2.42, 2026-12-10: the customer CA certificate in use is kept when it expires, a removal through support switches it off cleanly, and a certificate deleted by hand outside the setup script is taken off every app and job so they keep starting; steadier security image updates. Before: 1.2.41, 2026-12-09: the opt-in customer CA certificate for a firewall that inspects TLS - set up only by Invardia support together with the customer, shown read-only under Settings > Web app, mails 30 / 14 / 7 days before it expires, at expiry and when it cannot be read, kept on image updates and installer re-runs. Before: 1.2.40, 2026-12-09: a slow operating-system check no longer fails the security image update job - it waits for the check to end and decides on its next check when it is still running. Before: 1.2.39, 2026-12-09: database statistics kept fresh on every table through one approved database procedure, set up by the next installer run; an alert when Invardia stays busy for more than 2 hours; the installer goes on when the installation is ahead of its ring; failure causes judged only from ScheduleIT's own error handling; the rights check with its own time limit; the stored licence retry time capped at 24 hours. Before: 1.2.38, 2026-12-09: the rights check on every update run; a busy Invardia never fails an update run; clearer failure causes (Azure's own server errors named, runs stopped by a forced update reported as cancelled, a short detail on each report); database statistics kept fresh automatically; old locked images cleaned up with counts per repository; the job list kept in the status report when Invardia refuses one field. Before: 1.2.37, 2026-12-09: a lower version offered without a rollback mark stays put and is reported instead of failing the update run; image updates named by Microsoft's image, .NET version and release date; each version's newest run and a failed step's error code in the status report; the image update job updates itself again and restores the 7-day run limit; release packages read in both layouts, and a read-back of rights outside the rights list. Before: 1.2.36, 2026-12-08: Invardia's support may change four settings for you (alert level per job group, maintenance windows, holiday calendars, number format), audited and visible to you; an older version only with a signed rollback mark; Invardia's own installations set up through the Support app like yours, with one database admin path; a sturdier image clean-up; bounded error masking and held-run notices sent at once. Before: 1.2.35, 2026-12-08: a daily data-health verdict and notices when a run is held, the portal's health and a report right after a run, error text masked before it leaves the installation, fairer judging of job rights, no mail flags without alert mail, two image clean-up fixes. Before: 1.2.34, 2026-12-08: running the installer again no longer stops at the security image update job, and the clean-up of old images after a build works again. Before: 1.2.33, 2026-12-08, includes 1.2.32: the daily check of the installation's own rights and of who can administer its database, the base image of every part reported, Ubuntu security updates at every build, old images cleaned up after every build, database statistics and sign-in in the status report. Before: 1.2.32, 2026-12-08: a Community installation completes - the cloud jobs step accepts the Community release, a daily licence check, the setup report on by default, a finer licence state in the status report, releases held until no job got worse. Before: 1.2.31, 2026-12-07: Community installs from its public download, a bar on every page when a setting it depends on is off, the security image update keeps itself current, licence state / base images / 24 h run counts in the status report, the remote trigger removed. Before: 1.2.30, 2026-12-07: every change to a job or the portal in Azure keeps the identity of a queue trigger. Before: 1.2.29, 2026-12-06: ScheduleIT Community and the 60-day Pro trial with installer 1.0.7, alert mails only for problems that recur, a restart no longer leaves a run Running. Before: 1.2.28, 2026-12-05: the jobs in Azure run without any server - every job treats a missing job list as empty and the licence request goes out on the first run, while Get Started and the setup checklist still list a first server as a step; installer 1.0.6 creates the empty job list once, waits for Microsoft Entra and the database admin rights, and runs two installs at once; 1.2.27, 2026-12-05: the cloud jobs deploy again - the package runner image gets its version file; 1.2.26, 2026-12-05: customer installs finish on the first run, users kept by their Entra object id with tested moves, the deploy report handed to Invardia; 1.2.25, 2026-12-05: every run names the version that ran it, and the status report keeps the last run; 1.2.24, 2026-12-05: sign-in tokens are checked with Microsoft's own library, and people are kept by their Entra object id; 1.2.23, 2026-12-05: security updates of the images are now applied inside your own installation, and old images are removed safely; 1.2.22, 2026-12-05: alert mails that explain the problem, one mail per problem and an alert level you choose, the database audit and the 7-day run limit kept on every update, the package mailbox checked daily; 1.2.21, 2026-12-05: one Settings page, people found by name, a full audit trail, the web app choice applied within 15 minutes; 1.2.20, 2026-12-05: every command ends in an outcome you can see, a fuller database audit, updates that follow the ring Invardia has on record; 1.2.19, 2026-12-05: Get Started, the setup one step at a time from the first item in the menu; 1.2.18, 2026-12-04: the installer for your own Azure subscription, the licence and install key arriving by themselves, names that cannot clash and a region check; 1.2.17, 2026-12-04: Community and Pro editions decided by the licence, with the same security in both; 1.2.16, 2026-12-03: moving jobs between servers and accounts, gMSA set-up with a check, Run in Azure on a shared runner per rights profile, create a job from a package, convert a script, dry run, the Developer role, schedule rules with repeating maintenance windows, finish-by and wait-for; 1.2.15, 2026-12-02: the job form with where / what / as whom / when, the last result on planned runs, the Needs attention list, job filters and sorting, task editing, the Security state, the package file browser and the function library; 1.2.14, 2026-12-01: the BRAND-2 header with environment, health, pending approvals and search, the light / dark theme, menu areas and the status bar; 1.2.13, 2026-11-30: releases checked by what they change, with a fast lane for wording, and job scripts locked per folder; 1.2.12: run problems explained for support - the error catalogue; 1.2.11: the Help area with What's new, and the events job claims its fix requests; 1.2.10: the API watch as a backend job; 1.2.9: events job fixes; 1.2.8: the Invardia events job; 1.2.7: a stopped updater is reported during a forced update; 1.2.6: small update fixes; 1.2.5: update now and forced updates; 1.2.4: releases through Invardia's signed update channel, with the install's own ring; 1.2.3: the signed channel; 1.2.2: the server agent with the canary channel; 1.2.1: fixes on 1.2.0 - the Security menu area, a plain package status; 1.2.0: script packages, packages from GitHub, libraries pinned to the job's approval, the guided approval, the Security image release overview, the weekly API retirement watch; everything since the image update of 2026-11-26).

## 1. Platform
- ✅ 2026-12-08 (in 1.2.36) — **A rollback only when the release says so:** the update job installs a signed release
  whose version is LOWER than the one installed only when Invardia's signed release is marked as a rollback. Without
  that mark the release is refused, recorded in the audit log and the update run fails - never a quiet step back. A marked
  rollback is installed and named as a rollback in the audit log and the update log. Since 1.2.37 the refused release no
  longer fails the update run (next item).
- ✅ 2026-12-09 (in 1.2.37) — **A lower version never stops your updates:** when the signed channel offers a version lower
  than the one installed without the rollback mark (or a version that cannot be read, or a ring change that would step
  back), the installation stays where it is and reports it: the update run succeeds, the status report names the offered
  version as available, and the audit log records the refusal once per offered version - no longer every 15 minutes.
- ✅ 2026-12-09 (in 1.2.37) — **Release packages in both layouts:** every part that reads a release package - the update
  job, the cloud jobs, the server agent, the security image update job and the installers - takes both the current
  layout and the coming plain-folder layout, decided by what the signed package holds, after the signature check; a
  mixed or broken package is refused in plain words, and no file is unpacked outside its folder.
- ✅ 2026-12-09 (in 1.2.38) — **A busy Invardia never fails an update run:** every call the update job makes to
  Invardia - the release check, the release package, the licence and its renewal - honours Invardia's "busy, retry
  after" answer: at most three attempts, both forms of the answer, and one bounded wait per run. When Invardia stays busy, the run
  reports "waiting" and the next run tries again; it is never a failed run.
- ✅ 2026-12-09 (in 1.2.39) — **An alert when Invardia stays busy:** when Invardia answers "busy" for more than 2 hours
  in a row (8 update runs), the update job writes an alert line; the run itself is still not failed. A stored "try again
  later" time for the licence or its renewal is capped at 24 hours ahead, and the capped time is saved.
- ✅ 2026-12-09 (in 1.2.39) — **The installer goes on when you are ahead of your ring:** running the installer again no
  longer stops when the installation already runs a newer version than its ring offers - it says so and goes on; a busy
  Invardia, an unreadable or held release still stops it, in plain words.
- ✅ 2026-12-10 (in 1.2.45) — **Running the installer again no longer stops at the image update job's scope check:** on an
  existing installation, a job name an earlier deploy left in the security image update job's settings is no longer a
  stop - the same installer run redeploys that job, which puts its settings right. A job that runs ScheduleIT's image
  outside the rights list still stops the run, in plain words.
- ✅ 2026-12-10 (in 1.2.47) — **The installer ends with the licence state:** installer 1.0.11's last line says the
  installation's real licence state - "Deployed. Licensed (valid)." on a licensed installation (also when it is run
  again); the waiting line only while no licence is assigned yet; grace, expired or not yet valid said as such, and a
  licence that could not be read said as that, never as "waiting".
- ✅ 2026-12-10 (in 1.2.47) — **The installer waits when Invardia is busy:** when Invardia answers busy while the
  installer fetches the install package, or reads the Community channel, it waits the
  time Invardia asks (both forms of the answer; 30 seconds when none is given) and tries again, at most three times.
  A wait longer than 2 minutes is not made: the installer then says to run it again later. Other errors are never
  retried.
- ✅ 2026-12-10 (in 1.2.47) — **Steadier deploy after switching support queries off:** a deploy run by hand now warns
  that findings it defers are only fixed when the installer follows, and a deploy right after switching the support query
  path off no longer stops on the job it just removed (a job still listed in the image update job's settings is a
  warning).
- ✅ 2026-12-13 (in 1.2.48) — **The installers say what they downloaded:** the installer (1.0.12) and the server agent
  installer (1.1.9) print, after their checks, what they downloaded, the address it came from (without its query) and
  its SHA-256. Both still check the download against Invardia's signed release first and refuse a mismatch.
- ✅ 2026-12-13 (in 1.2.48) — **A deploy never drops the database connection:** a deploy with no database named in its
  settings takes the one the running jobs and portal already use (and stops when there is none), and a deploy that would
  remove a job's or the portal's database connection stops before it writes anything. The package runner's mailbox is
  kept the same way.
- ✅ 2026-12-13 (in 1.2.48) — **A rejected licence request is not asked again by itself:** when Invardia rejects a
  licence request (the first claim, a renewal, a re-issue or the daily check), ScheduleIT no longer asks again after a
  while; it asks again only after a person's new request, made through Invardia support.
- ✅ 2026-12-05 — **Get Started** (1.2.19). The first item in the menu walks through the setup, one step at a time:
  administrators, alerts, your first server, portal availability, rights for Azure jobs, the licence and support access.
  - **One page:** "N of M steps done", a progress bar, and one chip per step: ✓ done, ! required and still open, grey
    optional. Each step is one card with its own fields and Previous / Save & exit / Save & next.
  - **The same settings as the normal pages:** a step saves exactly as Users, Schedule rules, Add server or the portal
    availability setting do, with the same checks. A refused save stays on the step with the reasons under the fields.
  - **Done comes from the data:** a step is done when the setting is in place (two SuperAdmins, a working alert sender,
    an active server), never because someone ticked it. The number on Get Started counts the required steps still open,
    for every role. Get Started stays in the menu after everything is done, to change a setting the same way later.
  - **Find people by name:** when you give someone a role, type part of their name or address and pick them from the
    people ScheduleIT knows, or type the sign-in address of someone new.
  - **Lists you can search:** the fields with a known set of values are lists you type into to search: people, alert
    mail addresses, groups, servers, run-as accounts, packages and their versions, a package's entry script and rights
    profile, task types, schedule kinds, calendars, maintenance-window kinds and scopes, rights profiles, jobs (History,
    chains), gMSA domains, and the choices of shared values. Where a new value makes sense (a new group, someone new) you
    can still type it; what you typed is kept when you save at once. Free text stays free: names, script paths and reasons.
  - **Alert mail in the portal:** choose the mailbox ScheduleIT sends alerts from and who gets them, under Settings >
    Schedule rules or in Get Started. The values given at install are the starting point; your choice is kept from then
    on. The sender stays the mailbox Exchange allows ScheduleIT to use: a new one needs an Exchange admin first.
  - **A mail check mailbox:** name one mailbox of your organisation that ScheduleIT may not send from - in Get Started
    or on the Alert mail card, or at install. The daily mail check uses it to prove that ScheduleIT sends only from its own
    mailbox; until it is set the check says what is missing and a new alert sender cannot be saved.
  - **Support access shown:** Get Started shows how much Invardia's support may do in your installation and whether a
    support session is open, and until when.
  - ✅ 2026-12-10 (in 1.2.47) — **Pick people by name everywhere:** every field that names a person or a mail recipient
    offers the search by name - the alert recipients (Settings and Get Started), a job's "Also mail", the recipients per
    group (in the dialog and in Get Started), the sender mailbox and the mail check mailbox, as Users & roles and Get
    Started's person already did. Picking a person fills in their mail address; a typed address still works. A portal
    test lists every such field and fails on one without the search.
  - ✅ 2026-12-05 (1.2.24) — **Sign-in checked with Microsoft's own library:** every sign-in token the portal accepts is
    checked with Microsoft's token library (signature, your tenant, ScheduleIT's own app, expiry), the same way as
    Invardia's other products. A refused token never gets an error text back.
  - ✅ 2026-12-10 (in 1.2.43) — **A sign-in (ID) token is never taken as access:** a person's ID token presented in place
    of an access token is refused on every path - the portal's sign-in, app-only calls and a server's enrolment, which
    now also refuses a token with a nonce or without an app id. ScheduleIT stores no access token anywhere.
  - ✅ 2026-12-10 (in 1.2.44) — **Only ScheduleIT's own API audience at sign-in:** the portal's built-in sign-in accepts
    a bearer only for ScheduleIT's API (api://<client id>), never the bare client id a sign-in (ID) token carries (kept, and reported, only while the app registration issues v2
    access tokens); a bearer
    without the API's scope or roles is refused. Setup sets it and every update run checks it and puts it back.
  - ✅ 2026-12-10 (in 1.2.45) — **An application call needs an application token:** a bearer that carries roles is
    taken as an application only when the token also says it was issued to an application; roles alone never prove one.
    ScheduleIT's own token check is the barrier, Microsoft's sign-in layer in front of it is an extra layer. The sign-in
    layer check (run by Invardia support) now reads Microsoft's redirect to sign-in as a pass and also sends an unsigned
    sign-in-shaped token, which Microsoft's layer must refuse.
  - ✅ 2026-12-10 (in 1.2.47) — **A token with a nonce is refused first:** the portal's API refuses any bearer that
    carries a nonce (the mark of a sign-in ID token) as its very first check, whatever else the token carries.
  - ✅ 2026-12-05 (1.2.24) — **Users kept by their Entra object id:** ScheduleIT keeps each person's role under the
    person's Entra object id, which never changes, instead of the sign-in address, which can be renamed or reused. The
    address is still shown. A person added before is moved over at the next sign-in, and that move is in the audit trail;
    someone added by an address ScheduleIT does not know yet is shown as "not signed in yet" until the first sign-in.
  - ✅ 2026-12-05 (1.2.26) — **Every user entry shown, roles to the right person:** the Users list shows every entry;
    two entries with the same address are marked "duplicate", and each can be removed on its own. Adding a person asks
    your directory first who holds the address, so an old address never gives someone else a role, and an entry that
    could not be cleaned up is never left hidden.
  - ✅ 2026-12-05 (1.2.26) — **Adding a server says what to check:** a refused server proof names the next step, and the
    reason is kept in the audit trail.
  - ✅ 2026-12-05 (1.2.28) — **The jobs in Azure run without any server:** every job in Azure - the update job, the
    hourly status report, the commands job, the script package runners and the cloud job runner - treats a job list
    that does not exist yet as an empty list, so on a new installation with no server the cloud jobs, the update job,
    the status report and the licence request all work, and the licence request goes out on the first run. A job list
    that exists but cannot be read still stops the run; it is never taken as "no jobs". The install report's next steps
    say that a server is optional for cloud jobs. Get Started and the setup checklist still list a first server (or an
    Azure runner) as a step; that changes in a later release.
  - ✅ 2026-12-05 (1.2.28, installer 1.0.6) — **The installer creates the empty job list:** once, in the installation's
    own database, never over a list that is already there; the step is in the audit trail and the install report (and
    its mail) names the job list. If the write fails, the list is read again and called kept only when it is there.
  - ✅ 2026-12-05 (1.2.28, installer 1.0.6) — **Installs wait for Microsoft Entra and the database rights:** every
    change the installer makes to an app registration, sign-in identity, group or right it created moments before waits
    for Microsoft Entra to finish creating it (up to about a minute) instead of stopping; any other error stops at once.
    After the SQL admin group changes, the installer waits until the database admin rights are really there, not only
    the sign-in.
  - ✅ 2026-12-05 (installer 1.0.6) — **Two installs at once:** each installer run unpacks the release into its own work
    folder and removes only that folder at the end, also when it stops, so two installations on one computer never
    touch each other.
  - ✅ 2026-12-07 (in 1.2.31, installer 1.0.8) — **Install fixes:** Pro features are on in the same update run that
    brings the licence (no wait for the next run); the Security page's base-image check also runs when an installation is
    deployed from the release package; and the installation's production setting follows Invardia's Support environment,
    with a plain message naming the file and the right value when they differ.
  - ✅ 2026-12-08 (in 1.2.32) — **A Community installation completes:** the cloud jobs step accepts the signed release of
    either channel, Pro or Community, so a Community installation no longer stops at "Deploying the cloud jobs". The
    installation reports the version it runs, and the update job's log names the channel it used. When the step finds no usable release, a Community installation is told its own
    next step: wait for the update job to apply the Community release, then run the installer again.
  - ✅ 2026-12-07 (in 1.2.30) — **Queue-started jobs keep their trigger:** every change ScheduleIT makes to a job or the
    portal in Azure Container Apps (deploys, the update job, the run limit, the image patch, the portal's always-on
    choice) uses an API version that keeps the identity of a queue trigger; an older write is refused before it is
    sent, and a deploy reads each trigger's identity back. The security image update job gets it when the installer runs again.
  - ✅ 2026-12-07 (in 1.2.31) — **Every page says when a setting it depends on is off:** one bar at the top of the page
    names the setting as the Settings page does, what it means on that page (for example "a run on this board that
    fails is not mailed to anyone") and a link that opens the setting. Today, Jobs, History, Packages, Servers and Health
    show it for the alert mail, the alert level, the mail check mailbox, maintenance windows that hold runs now, a job's
    quiet hours and digest only, two-person package approval, the SuperAdmins, the rights for Azure jobs, on-demand test
    servers and support access. The state is read again on every page, so the bar is gone as soon as the setting is on.
    Pro features of another edition keep their own hint.
  - ✅ 2026-12-06 (in 1.2.29, installer 1.0.7) — **Community, Trial and Pro with one installer:** `-Edition Community`
    installs the free edition: no licence and no licence request, the signed release and every later update from
    Invardia's signed Community channel (ring 2 or 3; ring 3 when left out). `-Edition Trial` installs Pro with the free
    60-day trial licence (public network): the same install and the same licence request as Pro - Invardia knows the
    trial by the trial licence it issues. The edition the installer ran as is kept with the installation and named in the
    install report. `-NoHeartbeat` (Community only) is kept with the installation for the Community heartbeat of a later
    release.
  - ✅ 2026-12-06 (in 1.2.29) — **The trial in the portal:** a trial licence reads as Pro. A banner on every page says
    when the trial ends and how many days are left, then that it ended (with the date Pro features stop); the header
    says "Pro trial". When it has ended nothing is deleted and your jobs keep running.
  - ✅ 2026-12-06 (in 1.2.29, installer 1.0.7) — **Your update ring is kept:** without `-UpdateRing` the installer takes
    the ring Invardia has on record for your tenant, so running it again never moves an installation to another ring;
    ring 3 only when nothing is on record. Anything else Invardia answers stops the install and asks for `-UpdateRing`.
    The install report says where the ring came from.
  - ✅ 2026-12-08 (in 1.2.36) — **Invardia's support may change four settings for you, and nothing else:** during a support
    session you allow, at support level troubleshoot or setup, Invardia's support may change only these settings: the
    alert level of one job group (critical, standard or everything - there is no "off", and critical alerts are always
    mailed), a one-off maintenance window (at most 14 days) or the removal of one, a holiday calendar, and the
    installation's default number format. Each change names its ticket and a reason, is saved the same way and checked by
    the same rules as a change you make in the portal (a maintenance window or calendar is carried out by your server's
    agent, as yours are), and is written to your audit trail with the old and the new value - a refused attempt too, with
    why. Look under Audit, category support. Never on this list: users and roles, approvals, sign-in, the web app's
    availability (cost), retention or a safety check. It reaches an installation at its next installer run.
  - ✅ 2026-12-08 (in 1.2.36) — **Invardia's own installations are set up like yours:** they are deployed and updated
    through the Invardia Support app as a customer installation is - never a standing admin identity, one database admin path
    through the database admin group, and every temporary right opened for a run and closed and read back at its end.
  - ✅ 2026-12-06 (in 1.2.29, installer 1.0.7) — **Invardia support can take a one-run subscription right:** with
    `-SupportGrantsSubscription`, an install through the Invardia Support app - only where you gave it User Access
    Administrator at a management group or the tenant root, at support level setup - grants the Support app Contributor
    on the installation's subscription for that run only. It is removed at the end, also when the install stops, both
    are read back, and the install report lists them.
  - ✅ 2026-12-06 (in 1.2.29) — **A slow Azure region no longer stops an install:** the install waits up to 45 minutes for
    the Container Apps environment while Azure is still creating it, says every few minutes how long it has waited, and
    stops at once only when Azure reports it failed or was cancelled, with Azure's own error.
  - ✅ 2026-12-06 (in 1.2.29) — **No shared temporary files:** the portal build, the job and image patch builds and the
    first release's download each use their own temporary files, removed at the end (also on a stop), so two
    installations of the same release can deploy at the same time.
  - ✅ 2026-12-05 (1.2.25) — **Every run names its version:** runs in Azure record the ScheduleIT version that ran them,
    as runs on your servers do, and the hourly status report names the newest finished run that has a version.
  - ✅ 2026-12-05 (1.2.22) — **The database audit kept on every update:** ScheduleIT's update job checks the database
    audit every 15 minutes and puts it back when it differs - turned on, the same recorded events, read back and
    recorded in the audit trail. Only the routine statements of ScheduleIT's own high-volume service identities are left
    out; every sign-in and every change of roles, permissions, users or tables is recorded for everyone. The audit is
    kept 90 days. The update job holds a role made for that alone: the audit setting and nothing else, never the
    firewall or the sign-in settings. Only servers ScheduleIT itself enrolled are left out of the routine statement
    audit; the support app, the deploy and the database administrator are always audited. When your SQL server already
    sends its audit to a target of your own, ScheduleIT leaves it alone and says so. Until the update job has its right
    on the database server, the deploy keeps the audit and the state says so. An installation from before 1.2.22: run the
    installer again once to give it that right.
  - ✅ 2026-12-05 (1.2.22) — **The 7-day run limit kept on every update:** the update job keeps its own jobs in Azure at
    the 7-day run limit, read back and recorded, so an update never leaves them with a shorter limit. Every other job is
    kept at deploy: the update job may not change or start a job that holds rights it does not have.
  - ✅ 2026-12-05 (1.2.22) — **The package mailbox checked daily:** the identity that sends mail for script packages is
    checked once a day, by its own test send that is never delivered, to prove it may send only from the one mailbox you
    chose. If it could send as anyone, the alert recipients get one security mail a day until it is limited again.
  - ✅ 2026-12-05 (1.2.21) — **Find people by name in your directory:** the portal searches ScheduleIT's own list of
    people; a name it does not know yet is looked up in your directory by a background job and appears in about a minute.
    The portal itself never calls your directory. The lookup needs a read permission for that job that has not been
    decided yet; until then the picker says so, and people ScheduleIT knows or a typed sign-in address still work.
  - ✅ 2026-12-05 (1.2.21) — **One Settings page:** every setting on one page with quick links per area (Mail &
    notifications, Schedules & what runs, Licence & updates, Users & roles, Web app); each save is read back and shown on
    its card. Choose how numbers are shown (with a default for everyone), and the status bar names the time zone times
    are shown in.
  - ✅ 2026-12-05 (1.2.21) — **A full audit trail:** every change records who did it and from where, the outcome, the
    value before and after, and links a portal click to what the server did. The trail cannot be changed or deleted and
    is kept for 13 months - rows older than 13 full months are removed; only SuperAdmins see it (Security > Audit; Readers
    and Operators no longer do) - they search it, export it as CSV and print it as evidence, with every time in one date
    format and the time zone.
  - **Nothing happens silently:** Run now on a paused server, a job that is already running, or Stop on a job that is
    not running is refused at the click with the reason and where to change it. Every change you send is followed
    until the server answers: a bar at the top shows what is still waiting and what was refused, with the reason, and
    History shows runs that were refused before they started. Every refusal shows its error code.
  - ✅ 2026-12-05 (1.2.20) — **Every command ends in an outcome you can see:** a command is shown as waiting, taken up,
    done, refused with the reason, or lost (its server was removed) - with no time limit on the follow. A command still
    waiting for a server that is off, or a refusal you have not dismissed, stays in the bar for up to 7 days. A job's
    page lists its waiting and refused run and stop commands. The command line refuses a run or stop the server would
    refuse before sending it, and follows it until the server answers; a rerun of failed jobs goes to each job's own
    server.
  - ✅ 2026-12-05 (1.2.20) — **A fuller database audit:** sign-ins, every statement, and changes to roles, permissions,
    users, tables and the audit settings themselves are recorded; only ScheduleIT's own high-volume service identities
    are left out. Applied and read back when ScheduleIT is installed or redeployed (an update alone does not change it).
  - ✅ 2026-12-05 (1.2.20) — **Updates follow your recorded ring:** the installation asks Invardia which update ring it is
    on and follows it, and keeps its own ring when none is on record; the portal header shows the ring in use.
  - ✅ 2026-12-05 (1.2.20) — **Support installs check the exact app:** an install through the Invardia support app is
    refused unless it is the app recorded for your environment.
  - **A daily reminder:** while a required step is open, your alert recipients get one mail a day that names the step,
    says why it matters and has a blue button straight to it. It stops by itself when the steps are done. Alert mails
    now open the run with the same blue button.
  - **Counts where work waits:** Packages shows how many versions wait for approval, and Jobs and its Today tab how
    many of today's runs failed, as a number in the attention colour that clears itself.
  - **More info per setting:** next to eight settings - portal availability, alert mail, alert recipients per group,
    the on-demand test server, finding people in the directory, maintenance windows, calendars, and users and roles - a
    More info button explains in the portal what the setting does, what happens when it is set or not, the risk, what it
    needs and the default and recommended value. Switching on the on-demand test server (which turns its silent-server
    alert off) or the directory search asks first, with that text.
  - **Read-only steps:** the rights profiles set up for Azure jobs, the licence (Invardia assigns it, and it arrives by
    itself) and support access (you choose the level in the Invardia portal) are shown with where they are changed.
- ✅ 2026-12-04 — **Install in your own Azure subscription** (1.2.18). One installer, two lines: your tenant id and
  subscription id; every other setting has a default (resource group, region, database region, update ring, portal admins).
  - **Signed first:** it takes the signed release of your update ring and checks its signature, then the download's
    SHA-256 and size, before anything in it is used. It installs ScheduleIT Pro from Invardia's install package.
  - **It builds everything:** storage, a container registry, a Key Vault, managed identities, Azure SQL (Microsoft Entra
    sign-in only), the portal with its Microsoft sign-in (no secret), the job identities' rights and the cloud jobs.
  - **Who installs:** you, signed in through your browser (never a device code), or Invardia for you, with every change
    in your audit log. From your own computer, the database lets it in only for the install. Every step is safe to run
    again, your settings are kept between runs, and a stop says where and why, naming any right you are missing.
  - **The licence arrives by itself:** a Pro installation asks Invardia for its licence; once it is approved it gets its
    install key and its updates. Nothing is pasted into the product.
  - **Names and regions:** new installations get Azure names that cannot clash with anyone else's; a region check runs
    before anything is created, and the database may live in another region.
  - **Support only as you allow it:** your own admin group is the database's administrator. Invardia's support app keeps
    no standing admin right: it may read, and gets admin rights only during a support session you allow in the Invardia
    portal, for at most 8 hours. What the install needed for itself is closed again at its end, and checked.
  - ✅ 2026-12-10 (in 1.2.47) — **A support session needs Invardia's signed request:** a request from Invardia's support
    app alone no longer opens a support session: until Invardia signs each such request and ScheduleIT verifies the
    signature, opening one this way is refused with a plain reason, recorded in the audit trail, and nothing changes in
    the database. Closing a session still works at once. The settings Invardia support may change are refused the same
    way (from the next installer run). A session you allow yourself in the Invardia portal is not affected.
  - ✅ 2026-12-13 (in 1.2.48) — **Invardia's signed support requests are verified:** a support session asked by
    Invardia's support app now opens only when its signature is Invardia's, it is meant for this installation, it has not
    expired (judged by when it arrived), its ticket and level fit, and it has not been used before - each request can be
    used once. A support setting change needs such a signed approval for exactly that setting and value, used once within
    15 minutes. Anything else is refused with its reason and recorded in the audit trail; only Invardia's support app may
    send these requests, and the installer checks that on every run. An unsigned request is still refused. The database
    part of this check arrives with the next installer run.
  - **The portal on demand or around the clock:** by default the portal starts when someone opens it (the first page after
    a quiet period takes some seconds) and costs nothing while nobody uses it. Choose 24x7 in the installer
    (-WebAppAlwaysOn, the first value only) or in the portal's Settings, which decide from then on; since 1.2.21 a
    choice in the portal takes effect within about 15 minutes once ScheduleIT's update job has its right on the web app.
    An installation from before 1.2.21: run the installer again once to give it that right; until then the Settings card
    says so and a change applies at the next redeploy.
    Since 1.2.49 (2026-12-13) nothing of ScheduleIT's own keeps an on-demand portal running: its health check opens
    the portal once a day (every hour after a failed check), so the portal stops when nobody uses it.
  - **Your environment's name everywhere:** the portal's header and every mail show the name you gave the environment in
    the Invardia portal. Every mail's subject starts with it, and its first and last lines name the environment, the
    tenant and the ScheduleIT version.
  - **Your own time zone:** the portal shows times in your browser's time zone; schedules stay in Copenhagen time.
  - **A report at the end:** the installer writes one report with the addresses, what was created with every right, the
    result with times, and the next steps.
- ✅ 2026-12-04 — **Community and Pro editions** (1.2.17). ScheduleIT reads its signed licence.
  - **Community** (no licence): a complete scheduler on up to 2 of your own Windows servers. That covers jobs and schedules,
    groups, run and stop, retries and chains, the Today board, logs and history, Health, failure alerts, enrolling
    servers, SYSTEM and gMSA, roles and the audit.
  - **Pro** adds script packages and their approval workflow, Azure jobs, advanced scheduling
    (repeating windows, named calendars, wait-for, finish-by, catch-up), advanced alerting and run with options.
  - **The same in every edition:** script approval before anything runs, no stored passwords, package isolation, the
    audit, automatic security updates and signed releases.
  - **Lapse and limits:** if a licence lapses, running jobs keep running and nothing is deleted; new Pro settings, Pro actions
    and Pro-only alerts need the licence again. Community includes 2 servers and a Pro licence 5, with packs of 10 more. A new
    server beyond that is refused at enrolment; servers already enrolled keep running. The portal warns from 90 %. A Pro
    install that is waiting for its licence says so, and its Pro features start when the licence arrives.
- ✅ 2026-11-19 — **All scheduled jobs moved off VisualCron**, one at a time between two runs, each switch read back on
  both sides and reversible with one command. The jobs themselves are unchanged; only the thing that starts them changed.
- ✅ 2026-11-19 — Local jobs run on the server through Windows Task Scheduler as their own identity (system account or a
  group managed service account), with a timeout that stops the whole process tree.
- ✅ 2026-11-19 — Cloud jobs run as Azure Container Apps jobs, each with its own identity holding only the rights it needs.
- ✅ 2026-11-27 — **Unattended security image patches.** When a security patch is due, an Azure job rebuilds ScheduleIT's
  images on Microsoft's newest base (and the newest Ubuntu security updates), in Azure, without the source code: the
  application inside is byte-for-byte the tested release. It swaps only the image, so a running job is never stopped,
  proves the portal and the next job runs green, and otherwise puts the previous images back and says so. Only the images
  that run are kept in the registry. Nothing is built when nothing changed. It runs only when started, so it costs under
  1 USD a month.
  - ✅ 2026-12-05 (1.2.23) — **Security image patches in your own installation:** every installation has its own image
    patch job, with built-in Azure roles on its own registry, jobs and portal only. When a security image update reaches
    your update ring, your update job wakes it; the job checks Invardia's signature first and acts only on a signed
    update, then rebuilds, swaps, proves and otherwise puts the previous images back. Each step is in the audit trail. The
    support job is never changed by it.
  - ✅ 2026-12-07 (in 1.2.31) — **The image patch job updates itself:** with a signed security update it first brings its
    own code to that release - built in your own registry, only its image changed, its trigger, identity and time limit
    read back unchanged (otherwise it is put back as it was and says so), once per update. The next wake patches the other
    images with the new code. Since 1.2.33 no previous image is kept (only what runs; a fix rolls forward). Your installation reports it as a
    setup step. It holds one more right for this: on its own job only. ScheduleIT's own internal jobs are never in a
    customer installation's patch scope.
  - ✅ 2026-12-05 (1.2.23) — **Old images removed, said as it goes:** after a proven update only the images that run stay
    in your registry. Before it deletes anything it says per repository how many images there are, how many stay and how
    many go, and afterwards how many are left. It can be switched off per installation; it never fails an update.
  - ✅ 2026-12-08 (in 1.2.33) — **Ubuntu security updates at every build:** the job images ScheduleIT builds, and the
    security image update's own rebuild, take Ubuntu's latest security updates during the build and check that the image
    still starts. The portal image is unchanged: a minimal Microsoft image without a package manager.
  - ✅ 2026-12-08 (in 1.2.33) — **Old images cleaned up after every build:** every deploy that builds an image, and the
    security image update, keep only the images that run and the new one in your registry - no previous image; the rest
    is deleted with what belongs to it and the result is read back.
  - ✅ 2026-12-08 (in 1.2.35) — **The image clean-up works as intended:** it no longer stops when exactly one image is to be
    deleted, and its read-back counts the images kept because they are less than a day old instead of warning about them.
  - ✅ 2026-12-08 (in 1.2.36) — **A sturdier image clean-up:** the clean-up after a build counts and reads every list
    safely, also when there is exactly one image, tag or reference, and the whole clean-up is tested end to end under
    strict checks.
  - ✅ 2026-12-09 (in 1.2.37) — **The image patch job updates itself again:** it brings itself to its new image by
    changing only the image of its own job, as it does for the other jobs, so it needs no further right; a change that
    does not read back is put back. In the same change it restores the 7-day run limit (and no automatic retry) of the
    jobs it updates.
  - ✅ 2026-12-09 (in 1.2.37) — **Image updates named by Microsoft's image:** every security image update is named by
    Microsoft's image, its .NET version and Microsoft's release date - in What's new, the release notes, the update job's
    lines and audit trail and the Security page - never by a ScheduleIT version number.
  - ✅ 2026-12-09 (in 1.2.38) — **Old locked images cleaned up:** the image clean-up after a build also deletes an old
    image that is locked - it unlocks it first, in ScheduleIT's own repositories only, and never an image that runs or is
    kept - and reports, per repository, how many images it found, kept and deleted. No new right.
  - ✅ 2026-12-09 (in 1.2.40) — **A slow OS check no longer fails the image update:** the security image update job
    starts the registry's operating-system check for every image side by side and waits for each until it ends (at most
    11 minutes). A check still running is decided on the job's next check, which reads the same check again instead of
    starting a new one - never read as "nothing to update"; the images whose Microsoft base moved are updated meanwhile,
    only the undecided image waits. A check still undecided after three tries, or a check that really fails, is reported
    as an error. An installation's image update job gets this change with the next security image update or the next
    installer run; until then it works as before.
  - ✅ 2026-12-10 (in 1.2.42) — **Steadier security image updates:** the image update job defers a build that could not
    finish before its swap time, reuses an earlier operating-system check only when it belongs to the same update and is
    recent, says plainly when part of an update was already released, counts its waiting checks in one bound, refuses a
    state value longer than Azure keeps, and reads each saved state back at once (no write when nothing changed).
  - ✅ 2026-12-10 (in 1.2.45) — **An OS check held in the registry's queue is waited for:** the security image update
    job counts its wait for an operating-system check from the moment the check starts, not from when it was queued, and
    waits up to 15 minutes for a check the registry still holds in its queue. A check still queued after that is decided
    on the next run - never a failure - and the reason says it waited in the registry's queue.
  - ✅ 2026-12-10 (in 1.2.46) — **An old cryptography library removed from the images:** the job,
    package runner and image update images no longer carry the .NET SDK's unused developer tools, which held
    Microsoft.Bcl.Cryptography 10.0.2; every build - also a rebuild by the security image update job - fails if a copy is
    left. The portal uses the fixed 10.0.16.
  - ✅ 2026-12-10 (in 1.2.46) — **Security findings are closed by the scan, not by the update job:** a finding Invardia's
    image scan opened is closed by that scan once a rescan of the running image is clean; the security image update job
    never marks it solved itself, never fails on Invardia's refusal of such a close, and says plainly when a newer base
    image cannot clear the finding (a code release must). Such a finding never holds up a newer image update.
  - ✅ 2026-12-10 (in 1.2.47) — **A finding the update cannot clear is noted on its task:** when a newer Microsoft base
    image cannot clear a finding, the security image update job writes one short note saying so on Invardia's task (once
    per task; a refused note is a log line, never a failure), so the task shows as waiting for a code release.
  - ✅ 2026-12-10 (in 1.2.47) — **The status report names the images actually running:** the status report names, for
    each job and the portal, the image it really runs (its registry digest) and the Microsoft base image it is built on,
    and carries the result of the last image clean-up per repository (found, kept, deleted, failed).
  - ✅ 2026-12-10 (in 1.2.47) — **A new version is tried on its own images:** a new version reaches Invardia's own
    installation (the first ring) only once every job and the portal there run that version's own images, and its trial
    run and the later rings count only runs on those images. Customers' images still move with an installer run (a code
    release bringing them by itself is planned).
  - ✅ 2026-12-13 (in 1.2.48) — **Customer images follow each new version:** when a new version reaches your update
    ring, the update job stages it and wakes the security image update job, which checks the release's signature, builds
    the job, package runner and portal images for that version from the signed release in your own registry (every base
    image pinned on Microsoft's registry, with the Ubuntu security updates), swaps them in and proves them. Only then does
    the job code move to the new version. A database change the new version needs runs first and leaves the old images
    working. A failed proof puts the images back and that one version stays not applied - code and images always go
    together - and the next version is tried as usual; an image job that never answers lets the version apply as before,
    said and audited. It turns on by itself once the image update job runs 1.2.48 or newer: no installer run, no new
    right. Until then the setup step "images-follow" says it is waiting. Security image updates never wait on it.
  - ✅ 2026-12-13 (in 1.2.48) — **Steadier security image updates:** a brief error while the operating-system check reads
    Ubuntu's updates is no longer a failure - the check runs again on the next wake, keeps its build slot, and the log
    shows the first error line. The image clean-up no longer fails when an untagged attachment of a kept image was
    replaced by another process (one note instead). A finding Invardia's image scan opened is never closed by the job: it
    writes one note, once, and opens a follow-up task at most once.
  - ✅ 2026-12-13 (in 1.2.48) — **A fresh image clean-up result:** every clean-up - the deploy's, the installer's and the
    security image update job's - records its result with the version and time, and the status report sends it only for
    the version that runs, never an old value.
  - ✅ 2026-12-10 (in 1.2.45) — **A feature or fix release always takes a new version:** a release that changes code,
    features or security fixes always gets the next three-part version; the release tool refuses a four-part version for
    anything but an image-only update, before anything is released.
- ✅ 2026-12-09 (in 1.2.41) — **Your company's CA certificate for a firewall that inspects TLS (opt-in):** an
  installation may trust your company's own root and intermediate CA certificates (public certificates only, never a key)
  for ScheduleIT's own outbound calls, so it works behind a firewall that inspects TLS.
  - **Off by default, set up only with Invardia support:** Invardia support sets it up together with you during
    onboarding, through the Support app and the setup script `Set-ScheduleITCustomerTrustCa.ps1` (published at
    https://invardia.com/support/sit/, one self-contained file). Never self-service: there is no switch in ScheduleIT.
    `-WhatIf` shows the plan first; `-Remove` is the only way to take it off. The certificate is stored in your
    installation's own key vault, and each part of ScheduleIT may read only that one certificate, only while you have it.
  - **Checked before anything is written:** the file is checked by Invardia's shared check, the same in every product -
    CA certificates only; no key, no PFX; not expired; RSA keys of at least 2048 bits and EC keys of at least 256 bits; no
    MD5 or SHA-1 signature (SHA-1 only on a self-signed root); at most 10 certificates. A refusal names the certificate
    and the reason, and nothing is written. Every step is read back.
  - **Shown read-only:** Settings > Web app > "Customer CA certificate (firewall TLS inspection)" shows on or off, each
    certificate, its SHA-256 thumbprint and when it expires, and its alerts.
  - **Warnings:** your admins get a mail 30, 14 and 7 days before a certificate expires and when it has expired; a mail
    when it is not on every app and job, or when part of the stored file cannot be used; and one mail per episode,
    "The customer CA certificate in ScheduleIT cannot be read", when ScheduleIT could not read it on its last check - it
    then keeps the current setup unchanged. Each mail carries its own next step. Invardia sees the certificate's
    thumbprints and expiry (never the certificate file) and warns its support as well.
  - **Kept on updates:** image updates and installer re-runs keep the certificate (it lives outside the image) and never
    take it off.
  - **Hosts your firewall must not decrypt:** Azure platform traffic - Microsoft's container registry
    (`mcr.microsoft.com`, `*.data.mcr.microsoft.com`), your installation's own container registry and its data endpoint,
    `api.nuget.org` for image builds, the image build agents' Azure service tags (Key Vault, Storage, Event Hubs, Entra ID,
    Azure Monitor) - and Microsoft sign-in (`login.microsoftonline.com`). The setup script prints the list. Every other
    ScheduleIT host must still be allowed outbound and may be inspected.
  - **Windows servers:** the on-site agent uses the Windows certificate store. It only checks, read only, that the
    certificate is in the computer's trusted root store and says so in its log; you import it there.
  - ✅ 2026-12-10 (in 1.2.42) — **A certificate in use keeps working when it expires:** the certificate an app or job
    already carries is kept exactly as it is, also after it has expired, so an expired certificate never stops an update,
    an installer re-run or the update job (the expiry mails still go out). A new or changed certificate is checked in
    full, and an expired one is refused.
  - ✅ 2026-12-10 (in 1.2.42) — **A clean switch-off through support:** the setup script's `-Remove` marks the removal
    in your installation's key vault (a tag; every other tag is kept, and setting the certificate up again clears it)
    before it deletes the certificate, and reads the delete back as done only when the key vault answers that the
    certificate is not found - access denied, throttling or an error is never taken as removed. ScheduleIT then shows
    the certificate as off, with no warning open.
  - ✅ 2026-12-10 (in 1.2.42) — **A certificate deleted by hand stops nothing:** if the certificate is deleted from the
    key vault outside the setup script, the update job takes it off every app and job that still carries it - a
    reference to a missing certificate would stop that part from starting - with the rights it already has. It removes
    no right and reports only what it really took off; a part it may not change stays listed. A warning ("deleted outside
    setup") stays open until no part carries it and no read of it is left; the setup script's `-Remove` finishes it.
    Only a "not found" answer counts: a key vault that cannot be read (access denied, throttled, unavailable) changes
    nothing anywhere.
  - ✅ 2026-12-10 (in 1.2.43) — **A truer status:** after the certificate is gone, ScheduleIT shows it as off only when
    every app and job could be read and none still carries it; a part it could not read keeps the warning open and is
    named. When the key vault's removal mark cannot be read, the warning says so - that read is never taken as "deleted
    outside setup" and never as off.
  - ✅ 2026-12-10 (in 1.2.43) — **Every change recorded:** when the update job writes the certificate to a part or takes
    it off, the change is in the audit trail also when its read-back failed or was cut short (marked as such); the next
    check reads it again.
  - ✅ 2026-12-10 (in 1.2.43) — **A failed removal is never shown as removed:** the setup script 1.0.3's `-Remove` takes
    its removal mark off again (read back) when the delete or its read-back fails, and names it when even that fails. A
    removal mark found beside a certificate that is still there is reported in the update job's log; nothing changes.
  - ✅ 2026-12-10 (in 1.2.43) — **The setup page explains the switch-off:** the documentation's setup page says how a
    removal through support shows as off, and what happens when the certificate is deleted by hand.
  - ✅ 2026-12-10 (in 1.2.47) — **Safer removal and re-setup (setup script 1.0.4):** `-Remove` first checks that the
    installation's key vault answers (also with `-WhatIf`) and changes nothing at all when it does not - run it from a
    machine inside the installation's network, or ask Invardia support. A removal still only soft-deletes; a later setup
    restores the removed certificate first, then writes the new one and clears the removal mark.
  - ✅ 2026-12-13 (in 1.2.48) — **Removal disables instead of deleting (setup script 1.0.5):** `-Remove` now disables
    the certificate in your installation's key vault (never reading or deleting it) and reads that back; the removal mark
    is kept. A later setup writes a new, enabled version. ScheduleIT reads a disabled certificate with the removal mark as
    switched off and takes it off every app and job; one disabled without the mark shows the warning "disabled outside
    setup". A certificate an older script version deleted is still restored first.
- ✅ 2026-11-29 — **Security image release overview** (the portal's **Security** area, tab **Release timeline**): it shows, for each security image
  patch, when Microsoft's new image was detected, when the patch started, when it was built and when it went live, with
  the time between steps and the outcome. Only recorded times are shown: a step without one says "not recorded". The
  patch job can only add these records: it cannot read or change anything else.
- ✅ 2026-11-30 — **Help** in the top menu: **Help + glossary** (what each page is for and the words ScheduleIT uses),
  **Documentation** (this product's documentation, shown in the portal) and **What's new**: one card per version, newest
  first, with its new features and fixes, for every version ScheduleIT has shipped. A blue **New** mark shows on Help
  and What's new after an update until you open it; clicking the version in the header opens What's new too.
- ✅ 2026-12-03 — **The update notice says what changed** (1.2.16; owner 2026-12-02, framework UPDATE-NOTICE-1): after a
  security update of the Microsoft base image it reads "Security update: Microsoft base image patch (no feature
  changes)"; after a release it reads "Feature update to <version>" with its notes. Both use the portal's own font.
- ✅ 2026-11-30 — **Releases checked by what they change, and applied within minutes** (1.2.13).
  - Every change is labelled by what it actually changes: words, code, data or base image. A wording fix needs one
    review, anything else two; every change runs every test.
  - The tests stop at the first failure and report it at once.
  - A released version is applied a few minutes after release, instead of at the next 15-minute check.
  - Text customers read is checked for internal names, ids and placeholders on every save. Such a fix ships on its own,
    straight away.
  - ✅ 2026-12-08 (in 1.2.32) — **A new version goes wider only when no job got worse:** after a new version reaches the
    first installation, a proof run starts at once, and Invardia's check compares that installation's jobs with the
    previous version within about 2 hours. Until it says go, the version is held before the wider rings; a security
    update of the Microsoft images is never held by it.

- ✅ 2026-12-02 — **Managing jobs is easier** (1.2.15): a New job form that asks where it runs, what runs, as whom and when, with lists to pick from, only the fields that apply and the id made from the name; forms keep what you typed when something is refused; a planned run shows the job's last result and grey means only switched off; a Needs attention list on Today; job filters by server, account, type, group and status, sorting and CSV; task editing and package tasks; the Security page shows the base images, whether they are up to date and every patch; a file browser and version compare for packages; a function library in Help.
- ✅ 2026-12-01 — **The header, theme and menu follow Invardia's shared look** (1.2.14).
  - The header shows the environment and its ring, a health light (it opens Health), the package versions waiting for a
    second SuperAdmin's approval (**Pending**, it opens Packages), and one search box over jobs, servers and packages.
  - **Theme:** Auto (follows the computer), Light or Dark, remembered in the browser and applied before the page shows.
  - The menu holds **areas**: Jobs (Today, Jobs, History), Packages, Servers (servers and maintenance windows), Health,
    Security (Release timeline, and Audit for SuperAdmins), Settings (one page) and Help. On a narrow screen the areas open as menus.
  - Pages use the full window width; a status bar at the bottom shows what is running, what failed today and what waits
    for approval; input fields are white with a clear border.
- ✅ 2026-12-06 — **Update and status fixes** (in 1.2.29):
  - The status report reads the installation key from the installation's own key vault on every run, so a newly issued
    key is used at once (before, Azure could keep sending the old one for up to half an hour).
  - When Invardia has approved the licence but is still signing it, the update job waits and asks again a few minutes
    later; it no longer counts as a failed run.
  - A licence request Invardia refused is asked again after 1 hour instead of 24, and at once when Invardia's back office
    has been updated since it refused a request as invalid. The reason is in the update job's log.
  - The database audit never sends an empty filter to Azure when nobody is left out of it (Azure refuses that).
  - The update job checks the run limit only of the jobs your installation actually has, so it no longer warns every 15
    minutes about jobs that exist only at the vendor.
  - Invardia can ask ScheduleIT about a run that hangs or never starts and gets an answer at once; a forced update
    tells Invardia which version must be reported by when.
- ✅ 2026-12-06 — **An open AD Connect wizard is not a failure** (in 1.2.29): while someone has the AD Connect
  configuration wizard open, the AD Connect sync jobs end as a warning with the reason ("the AD Connect wizard is open on
  the server - the sync runs again once it is closed"). If the wizard stays open for more than 2 hours, the run fails, so
  a forgotten wizard does not stop the sync without anyone noticing.
- ✅ 2026-12-06 — **The admin cmdlets read the audit trail** (in 1.2.29, ScheduleIT.ps1 1.1.2): `Get-SitAudit` returns
  the audit rows of the portal's Audit view (time, who, action, target, outcome, details, reason), all pages, with the
  view's search, category and outcome filters.

## 2. Job management
- ✅ 2026-12-06 — **Two portal display fixes** (in 1.2.29): on the Jobs list, the column headers stay under the page
  header while you scroll and never cover a job's row (they sat one row down inside each group, over its second row);
  on the New job form, "In Azure" now hides the server-only fields completely - their search boxes stayed visible and
  pushed the labels and fields out of line.
- ✅ 2026-12-03 — **Servers and accounts** (1.2.16): move a job to another server or account, delete and reorder a job's
  tasks, and see each server's page with its run-as accounts, script folders and jobs. Add a gMSA there: the page shows
  the exact steps for the domain controller and the server, and the server checks the account (password retrieval and
  "Log on as a batch job") before any job may use it. ScheduleIT never grants that right itself. Today shows a paused or
  silent server's runs as such, not as missed, and alert mails open the run. Add server shows the install command
  with a Copy button that copies the whole command line.
- ✅ 2026-12-03 — **Run in Azure** (1.2.16): once a rights profile is set up for the install, a job can run an approved
  package in Azure, in a shared runner per rights profile. Profiles are read-only to start (none, Microsoft Graph read, Intune read, Azure read, mail from one mailbox),
  shown in plain words, with an estimate of the monthly runs and minutes. The approval screen shows what a package will
  run with. Run options reach a package in Azure, and a server job's chain can start an Azure job.
- ✅ 2026-12-03 — **From a script to a schedule** (1.2.16): create a job straight from an approved package; edit a
  package's settings, variables and run options as a form; convert a script into a draft package with what blocks it,
  the settings it should ask for and where it should run (a wizard, and `scheduleit package convert` for many);
  `scheduleit package new / check / run / push` for writing packages; a dry run that shows what a package would change
  before it really runs; the Developer role (saves versions, never approves); one test run by the author of a checked,
  unapproved version, in Azure with no rights, once the rights profile without rights is set up for the install.
- ✅ 2026-12-03 — **Schedule rules** (1.2.16): a Settings page for repeating maintenance windows (weekly, or after Patch
  Tuesday; skip or catch up afterwards, with a preview of the runs affected), named holiday calendars and alert
  recipients per group; per job: "finish by" (a LATE alert when it has not finished in time) and "wait for" other jobs
  (the run is Blocked if they did not finish in time).
- ✅ 2026-11-19 — Groups; activate / deactivate / run now / stop for one job, several jobs or a whole group; rerun all
  failed jobs; change a schedule and see the next 5 runs; add, clone and remove jobs; add tasks to a job. Every change is
  checked (quiet window, one job per 15 minutes, billing only later on the same day), versioned and audited.
- ✅ 2026-11-19 — Schedules: daily, weekly, every N minutes, chosen days of the month, first workday of the month, manual.
  Since 2026-11-20 cloud jobs take every type too (days of the month, first / last workday, Danish holidays skipped).
- ✅ 2026-11-19 — A job only runs an approved script: a changed script is refused until it is approved again. This
  also covers every code file the script loads (shared helpers it dot-sources, modules it imports), found automatically;
  plain settings files (.psd1 data) are not pinned, so they can be edited freely. Since 2026-11-30 (1.2.13) it also
  covers a whole folder of scripts that a module loads: an added, removed or changed file in it stops the job until it
  is approved again.

- ✅ 2026-11-28 — **A server can only write its run logs.** It reads releases and its configuration but can't change
  them, so nothing running on a server can replace the agent every server installs. Releases are published by the deploy
  identity alone.
- ✅ 2026-11-19 — **Servers**: add a server from the portal (one-time code + installer; the server signs in with its own
  Azure VM or Azure Arc identity - no password), pause it (every schedule and run-now stops, nothing is deleted), resume
  it, remove it. Agents update themselves from a SHA-256-checked package.
- ✅ 2026-11-19 — **Run types**: PowerShell 7.x, Windows PowerShell 5.1, Python, Azure CLI (signed in as the server's
  own identity), batch files and programs.

- ✅ 2026-11-19 — **Job rules** (portal: job > Rules): retries before a run counts as failed; chains (start other jobs on
  success / failure / always); Danish public holidays (skip, and first/last workday skip them too) + extra days off;
  "last workday of the month"; run with options (declared parameters only); per-job alert recipients, quiet hours,
  digest-only and a slow-run alert; job secrets from Key Vault as environment variables (masked in logs).
- ✅ 2026-11-19 — **Maintenance windows** for everything / a group / a server (Servers page).
- ✅ 2026-12-07 (in 1.2.31) — **No internet entry point for other systems:** the remote trigger, off at every installation
  since 1.2.23, is removed - its two API addresses, its setting, its admin cmdlets and its app role. The portal accepts only
  a person's sign-in and a server's one-time enrolment. A replacement based on a queue comes only after its own security
  review.
- ✅ 2026-11-20 — **Database**: all jobs, schedules, run history, audit and settings live in a managed SQL database,
  reachable only by ScheduleIT's own identities (no passwords), each limited to what it does; every version of the job
  list is kept, and the database is backed up continuously (point-in-time restore). Updates change the database on their
  own, without anyone holding admin rights, and a new server gets its own database access when it is added.
- ✅ 2026-11-20 — Changing a cloud job's script takes effect at its next run - no rebuild; each run checks the code it
  loads.
- ✅ 2026-11-19 — Cloud jobs: run now / stop from the portal and the CLI. Activating, deactivating or rescheduling a
  cloud job takes effect within 15 minutes, and its start time stays on Danish time across summer/winter time.
- ✅ 2026-11-24 — Cloud run now / stop from the portal act within about a minute, by an event-triggered worker. The portal
  only sends a wake-up and holds no right to start anything itself. A command can never be carried out twice. The
  background checks run every 15 minutes instead of every minute. From the CLI, cloud jobs start within 15 minutes.
- ✅ 2026-11-19 — Connected to the Invardia support backend: an hourly health report (jobs, last results, next runs,
  updates, mail) and a short record of every job run, so support sees a failing or stuck job without logging in.
- ✅ 2026-11-20 — **Setup health** at the support backend: once a day and whenever something changes, ScheduleIT
  reports its setup steps and its controls (updater, update ring, mail sender and its restriction, alert recipients,
  last successful run, servers reporting, server version, backup, failing jobs) - the same checks as the Health page.
  Job identities' rights are proven from use: every identity must have a good run each day, and a run refused a
  right turns the check red.
- ✅ 2026-11-19 — **Users** page (SuperAdmin): give people a role - Reader (sees jobs, runs, servers and packages; not the audit trail), Operator (runs, stops,
  changes jobs), SuperAdmin (also servers, users, removing jobs); every change is audited.
- ✅ 2026-11-19 — The portal shows its version and announces a new release with what changed.
- ✅ 2026-11-27 — **Packages** page (script library, live since 2026-11-28 on servers and in containers): write a script in the portal, upload one .ps1 (the portal writes
  the manifest) or a whole package as a .zip. Every saved version is checked automatically within seconds: no
  PowerShell modules, no Windows PowerShell 5.1, no code built at run time, no hardcoded secrets, plus the naming
  standard. Findings show line by line.
  - A saved version never changes: an edit is a new version, and you can compare it line by line with the one before.
  - A second SuperAdmin approves a version, signed in with MFA. The approval is bound to that exact version's hash.
    The database itself refuses an approval by the person who saved the version, unless single-admin mode is on, and
    then every such approval is marked.
  - Approvals are never changed or deleted. A revoke or a withdrawal takes the version off every server at once.
  - A job can run an approved package (task type "Approved package") on a server that has opted in to packages, as an
    identity that server allows. Each run checks the package again, every file against its approved hash. Package code
    runs in PowerShell's ConstrainedLanguage mode; the shared functions it uses do the .NET work.
  - **In a container:** a job can also run an approved package in Azure instead of on a server, with a rights profile.
    The first profile, "none", has no rights to Microsoft Graph, Azure or Exchange.
    - The package runs as a separate, unprivileged user with nothing in its environment, so it can never use the
      container's own identity.
    - Every deploy and every security patch proves that in the real image before a package job moves to it.
  - **Variables:** a package declares what it needs and you fill it in on the Packages page.
    - Value types: text, number, yes/no, a list, a choice, a value from a shared list, a connection, or a reference to a
      Key Vault secret. The secret itself is never stored: the job reads it when it runs.
    - Customer values (Customer.*) are entered once and shared by every package that uses them.
  - **Needs input:** a version that still needs a value is shown as "Needs input" and never runs. The servers keep
    running the newest version that is ready until you fill it in. Every change to a value is kept.
  - ✅ 2026-11-28 — **From a private GitHub repo:**
    - packages can live in a private repo of their own, where a developer works in branches and pull requests;
    - each pull request builds the changed packages and reports a broken one before the merge;
    - a merge delivers them, and each becomes a new version that is checked and waits for the MFA approval;
    - no secret is stored anywhere: GitHub signs in only from the repo's protected main-branch environment, and it can
      only drop a package into an inbox;
    - opening the Packages page collects new deliveries;
    - the repo carries a guide for AI coding assistants with the package rules and every function a package may call.
  - ✅ 2026-11-28 — **One source per package:** a package is managed in exactly one place:
    - the portal;
    - your package repo on GitHub;
    - or ScheduleIT, for a managed package.
    The Packages list shows where. A GitHub or managed package is read-only in the portal, and a version from anywhere
    else is refused with the reason, so two copies can never drift apart. ScheduleIT's managed packages are checked
    with ScheduleIT's own naming rules, and they can never replace one of ScheduleIT's own commands.
- ✅ 2026-11-29 — **A guided approval:** before you approve a version, the dialog shows:
  - which jobs will run it (or, for a library, which approved jobs use it and must be approved again to take it);
  - what values it still needs: worked out for every checked version, not only for approved ones;
  - every warning of the check, each with a tick box.
  You tick off every warning to approve. The ticks are recorded with the approval, and an approval that leaves one out
  is refused.
- ✅ 2026-11-29 — **Libraries are part of the job's approval:**
  - approving a job also approves the library versions it uses at that moment, and a run uses no other;
  - a new library version reaches a job only when you approve the job again, and the approval dialog says so;
  - when the newest of those versions still needs input, the job runs with the newest one that is ready, so one
    library version never stops the jobs that use it;
  - your own libraries run with the same restrictions as the job (PowerShell's ConstrainedLanguage, no .NET); only
    ScheduleIT's own managed libraries run in full mode.
- ✅ 2026-11-28 — **Accepted findings:** a known item a job keeps finding can be accepted for that job, with who,
  why and until when. It is then logged as accepted instead of mailed every day, and comes back for review when the
  time is up.

- ✅ 2026-11-20 — **The documentation is checked every day** against the running release: a page, setting or script it
  names that does not exist (or no longer matches) is reported the same morning.

## 3. Live view
- ✅ 2026-11-19 — Today's board (planned, running, done, failed, missed) and the live log of a running job, from anywhere.
- ✅ 2026-11-24 — The log viewer opened on a job's last log switches by itself to a new run of that job when one starts,
  and follows it live. Since 2026-11-27 also when that latest run is opened from Today or from the job's run list.
  One row per planned run: a run started by hand after a failed, missed or VisualCron slot is shown IN that slot (its
  result, and what happened before it), so a job never appears twice for one planned run.
- ✅ 2026-11-19 — Run history with duration, exit code, CPU and memory per run; full logs kept 180 days.
- ✅ 2026-11-20 — The run viewer shows a **trend** of the last 30 runs (duration and CPU, failures marked, click a bar to
  open that run) and the run's full record (JSON).
- ✅ 2026-11-20 — **Health** page: every setup check (portal, job list, updater, watcher, alert mail, servers, jobs,
  support link, cloud jobs) with its state and how to fix it - the same checks support sees - plus database size and
  the agent version on each server.

## 4. Connectivity
- ✅ 2026-11-19 — One standard way to connect for every job: managed identities or a certificate, no passwords or secrets
  in scripts, no PowerShell module dependencies.

## 5. Cloud jobs
- ✅ 2026-11-19 — Risky-user dismissal (every 10 minutes) and the Intune connectors, certificates and tokens check (daily).

## 6. Watcher / alerting
- ✅ 2026-11-19 — A watcher in Azure mails once per event when a job fails, goes silent, misses its start, or when the
  server's agent stops reporting — also when the server itself is down. Mail comes from a dedicated shared mailbox.
  A job that keeps failing sends ONE mail per failure streak (with the count), not one per run. Every day the watcher
  proves its mail right is limited to its own mailbox, and mails a security alert if it ever is not.
- ✅ 2026-11-19 — **Findings are mailed, the job stays green**: a job that ran fine but found something a person must fix
  (e.g. an Intune connector that stopped syncing) shows green and sends an ACTION mail with the findings - once a day
  while they last, and again as soon as they change. Red now only means the job itself did not work.
- ✅ 2026-11-19 — A failed run that a later run has recovered from shows grey ("recovered"), so red always means "still
  failing".
- ✅ 2026-11-30 — **Every run problem has a code support can explain** (1.2.12): failed, refused, timed out, stopped,
  ran with findings, could not be started by ScheduleIT, a secret not readable - each with a plain explanation and the
  steps to take, in Invardia support's error lookup. A timeout, a stop, a finding or an unreadable secret is reported as
  yours to act on; a failed or refused job and a job ScheduleIT itself could not start still go to the ScheduleIT team.
- ✅ 2026-12-05 — **Alert mails that help, at a level you choose** (1.2.22):
  - **Every alert mail explains:** what happened; the likely cause, read from the run's log and the run data (a script
    that wrote nothing until its time limit, a refused sign-in or right, a network call that failed, a missing command,
    module or file, a server that stopped reporting, a server that has not taken the newest job list); what ScheduleIT
    already did; and the one next step, with a blue button that opens the run, the job or the Servers page.
  - **One problem, one mail:** a problem (its kind and its job or server) keeps one open alert. It sends one mail, at
    most one "still happening (N times)" reminder a day while it lasts, and one "resolved" mail when it clears - for
    example when the failing job succeeds again, the missed job runs, or the server reports again. A problem that cannot
    be judged yet stays open; a job that is deactivated or removed, or a paused server, closes its alerts without a mail.
  - **The alert level:** Settings > Mail & notifications > Alert level - Critical only, Standard (the default) or
    Everything, for the whole installation and, if you like, a different level per job group. Saved by a SuperAdmin,
    recorded in the audit trail and read back on the card. Critical alerts always go out: failed, timed-out, refused or
    blocked runs, a run that stopped reporting, a server that stopped reporting or refused a job list, a run result that
    never arrived, and security. Standard adds missed and late runs, findings and the daily summary (the summary only for the job groups whose level includes it); Everything adds
    warnings such as a run that took much longer than usual.
  - **Nothing is lost:** a lower level sends fewer mails, never fewer records. Health lists every open alert - also the
    ones the level did not mail, and why - and those resolved in the last 7 days.
  - Mail comes from the installation's one alert sender, as UTF-8.
  - ✅ 2026-12-13 (in 1.2.48) — **One mail for one incident:** when three or more jobs fail on the same cause (the same
    error code and error line) in one check, ScheduleIT sends one incident mail that names the jobs, the count, the
    shared cause, what it did and the one next step - not one mail per job. A job that fails on that cause within the
    next hour joins the incident without a new mail, and the recovery sends one resolved mail. Each recipient list gets
    its own mail; every job's own alert and record are kept.
  - ✅ 2026-12-13 (in 1.2.48) — **A link to the Invardia portal:** a job's failure mail and the incident mail keep the
    button that opens ScheduleIT and add "See details and history" with a link to your environment's page in the
    Invardia portal (left out while the environment is not known yet).
  - ✅ 2026-12-13 (in 1.2.48) — **The run record before the mail:** a failed run's record reaches Invardia before its
    alert mail goes out, so support sees the run when the mail arrives.
- ✅ 2026-12-05 — **Missed only within a job's hours** (1.2.22): a job that runs every few minutes within set hours (for
  example 06:00-23:00) is not reported as missed outside them, and the count starts at the first planned run of the day.
- ✅ 2026-12-05 — **Run results always arrive** (1.2.22): when a finished run's result could not be sent at once, the
  server adds only the missing part of its log and records the run even when the log cannot be sent, so its alerts go
  out. A result that still cannot be sent is tried 8 times over about 90 minutes, then once a day, and raises one alert.
- ✅ 2026-12-06 — **A mail only for a problem that recurs** (in 1.2.29): a failed run or a missed start mails only after
  3 in a row with no success between; a job that runs once a day or less often still mails on the first, because 3 would
  take days. Each job can set its own number from 1 to 5 (the job's alert setting "fail after"), up to the starts one day holds. A run that stops
  reporting mails after 60 minutes, not 10. Below that the alert is still recorded: it is open in the alerts view with
  "mail after 3 in a row", in the hourly status report to Invardia and in the daily digest. While a problem lasts there
  is at most one "still happening" reminder a day, and one "resolved" mail only when the problem was mailed. Security
  alerts still mail at once at every level.
- ✅ 2026-12-06 — **A server restart no longer leaves a run "Running"** (in 1.2.29): when the agent starts after a
  restart, every run of that server that was still running before the restart is closed as failed, with the reason "the
  server restarted during the run". It is recorded in the audit trail, sent with the run results and named in the
  server's next report. It never sends a failure mail.
- ✅ 2026-12-06 — **The status report names the edition and the open alerts** (in 1.2.29): the hourly report to
  Invardia says whether the installation runs Pro, Community or a trial, and lists the open alerts (also those not mailed
  yet) with how many cleared in the last day and the alert level. Invardia watches the runs of Pro installations for a
  run that hangs or never starts and works it at once.
- ✅ 2026-12-07 — **The status report says the licence state, the images and the last day's runs** (in 1.2.31): the
  hourly report to Invardia names the licence state (valid, in grace with the grace end date, expired, waiting for the
  licence, unreadable or none), the Microsoft base image and .NET version each part of the installation runs on, and the
  user jobs' last 24 hours - started, succeeded, failed, missed and late starts - so Invardia can see that every
  installation runs the newest secure images and that a new version made no job worse.
- ✅ 2026-12-08 — **A finer licence state in the status report** (in 1.2.32): the report sends the licence state itself
  (valid, grace, expired, waiting, unreadable or none), and the grace end date only while the licence is in grace.
- ✅ 2026-12-08 — **The setup report is on by default** (in 1.2.32): every installation identified to Invardia sends its
  setup report - each setup step and control with its state - once a day and on every change, like the hourly status
  report. An installation deployed before starts sending it with this update, without a new deploy. It goes only where
  the status report goes (Community sends neither), and it can be switched off when the installation is deployed.
- ✅ 2026-12-08 — **The licence is checked once a day** (in 1.2.32): an installation with a licence asks Invardia at most
  once a day, with proof that it holds the licence, whether it is still the newest one. When it is, nothing is stored and
  only the time of the check is recorded; a replaced licence is picked up and checked exactly like the first one. A
  rejected request still waits 7 days, and a request Invardia has not answered yet is never asked again.
- ✅ 2026-12-08 — **The installation checks its own rights every day** (in 1.2.33): the update job reads the rights each
  of ScheduleIT's own identities really holds in Azure and Microsoft Entra, compares them with the rights it should hold
  and reports, per identity, a right that is missing or one it should never hold (a security finding). It also reports
  who can administer the installation's database and names a member who should not be there, and checks the key vault's
  protection settings. The read rights the check needs - Reader on the installation's resource group and two read-only
  Microsoft Graph application permissions that are tenant-wide (they read the tenant's app registrations and group
  memberships) - reach an installation at its next installer run;
  until then what it cannot read is reported as unknown, never as a failure.
- ✅ 2026-12-08 — **The base image of every part is reported** (in 1.2.33): the status report names the Microsoft base
  image each part runs, also for images built before this update - the update job proves the base once a day by
  comparing the image's layers with Microsoft's (a full match only), without a rebuild and without a new right.
- ✅ 2026-12-08 — **Database statistics and sign-in in the status report** (in 1.2.33): the hourly report says whether the
  database refreshes its statistics in the background and whether the portal is protected by Microsoft's built-in
  sign-in. After the next installer run it also says how many statistics are out of date and when they were last
  refreshed, read through one read-only database procedure that only the status report may run.
- ✅ 2026-12-08 — **The docs-check mail links to Health** (in 1.2.33): the daily documentation check mail carries the
  Health link like the other alert mails.
- ✅ 2026-12-08 — **A daily data-health verdict and notices when a run is held** (in 1.2.35): once a UTC day the
  installation tells Invardia whether its run data is healthy - its runs, stuck runs, the job list, the database, the
  status report and the run results - and turns unhealthy after three anomalous days in a row, healthy again after one
  good one. It sends a notice when a run is refused or blocked, or a server refused the newest job list, when what is held
  changes, and once more when it clears. It sends counts and states (and the job's name only when exactly one job is
  held), never a job's output, and only where the status report goes.
- ✅ 2026-12-08 — **The portal's health and a report right after a run** (in 1.2.35): the hourly status report says how
  often the portal restarted and failed its health check in the last hour and day, and when and why it last restarted
  (read every 15 minutes with the right the update job already holds). The installation also reports right after one of
  your jobs starts or ends, at most once every 15 minutes, and a run's record names the version that really ran it.
- ✅ 2026-12-08 — **Error text is masked before it leaves the installation** (in 1.2.35): common forms of tokens,
  keys and passwords (also with a prefixed name or URL-encoded), connection secrets and certificate blocks are replaced
  in error text before it goes into a run record, a setup step or a report.
- ✅ 2026-12-08 — **Fairer judging of job rights** (in 1.2.35): a job's identity is judged on its runs within twice the
  job's own interval - at least a day, at most eight days - so a weekly job is no longer shown as unknown.
- ✅ 2026-12-08 — **No mail flags without alert mail** (in 1.2.35): an installation that has no alert mail set up is no
  longer flagged for the mail sender, the mail check or the alert recipients in its setup report.
- ✅ 2026-12-08 — **Bounded error masking and held-run notices sent at once** (in 1.2.36): masking secrets in error
  text looks at a name prefix of at most 64 characters and at most 4096 characters of text, so a very long value cannot
  slow it down; a notice about held runs goes out at once when different jobs or servers are held, even at the same
  number; a failed write of the setup report's state is a warning.
- ✅ 2026-12-09 — **Each version's newest run in the status report** (in 1.2.37): next to the last finished run, the
  hourly status report carries the newest finished run of each version seen in the last 24 hours, and a failed step of
  the last run carries its error code and class, so a new version is judged on its own runs.
- ✅ 2026-12-09 — **Rights outside the list reported** (in 1.2.37): the installer reports, as a warning, any Azure role of
  ScheduleIT's own identities that its rights list does not name (it never removes one), and the status report says
  which optional parts the installation runs, so its rights are judged against the parts it has.
- ✅ 2026-12-09 — **The rights check runs on every update run** (in 1.2.38): the daily check of the installation's own
  rights (1.2.33) now runs on every update run, every 15 minutes, so a right removed or added by hand shows at once. It
  uses the same read-only rights - no new right - keeps one fixed-size record, and writes the full report only when the
  result changes (else one summary line with the read's cost).
- ✅ 2026-12-10 — **Rights Invardia grants on its own services are on the list** (in 1.2.45): the rights Invardia itself
  grants to ScheduleIT's own identities on Invardia's services (the events queue and the AI service of Invardia's own
  installation) are named on the rights list Invardia checks against, so they are no longer reported as extra. No
  ScheduleIT deploy grants them, and a customer's installation never has them.
- ✅ 2026-12-10 — **Support queries, prepared and off - safer when switched off** (in 1.2.45): the read-only support query
  path for private installations (1.2.44, still off) is taken down when it is switched off again: its database user, its
  job and the support sender right are removed and read back. Long run details are read in full (no empty steps or
  counts for a long run), and its rights show as waiting on a decision, never as approved, until that decision is made.
- ✅ 2026-12-10 — **Support queries, still off - lighter reads and a full switch-off** (in 1.2.47): the prepared support
  query path takes each view's newest rows first and reads their details only for those (the same rows, less work on a
  long history); switching it off also removes its reader's registry right and every right on its queue, then the queue
  itself, each read back. It stays off: nothing is created in your installation until it is enabled.
- ✅ 2026-12-10 — **Rights Invardia grants matched to the exact resource** (in 1.2.47): a right Invardia grants on its
  own services counts only on that exact queue or AI service; the same role anywhere else is still reported as extra.
- ✅ 2026-12-13 — **An "Open ScheduleIT" button in the Invardia portal** (in 1.2.48): every status report and the setup
  report carry the portal's https address - your own domain when one is bound, else the portal's Azure address, read
  from the running portal - and the installation's resource group, so the Invardia customer portal can show an "Open
  ScheduleIT" button for the environment. No new right is needed; a report Invardia refuses is sent again without them.
- ✅ 2026-12-13 — **Support sessions in the status report** (in 1.2.48): the status report lists the newest 20 support
  sessions - when each opened, until when, when it closed, its level and ticket - read through one narrow database
  procedure (from the next installer run); no reason and no person are sent.
- ✅ 2026-12-13 — **No job rights on the whole resource group** (in 1.2.48): no ScheduleIT identity may hold a right to
  change jobs on the installation's resource group or wider. The rights list is checked before anything is granted, the
  installer stops when it finds such a right in Azure, and the update job's daily rights check reports it as a security
  finding.
- ✅ 2026-12-13 — **A busy Invardia ends the report round** (in 1.2.48): when Invardia answers busy (503 / 429) during a
  report round, the installation logs it once and sends nothing more in that round; the next round carries on where it
  left off.
- ✅ 2026-12-13 — **Support queries, still off - ready to switch on** (in 1.2.48): the prepared support query path now
  carries Invardia's real signing keys, registers its reader with Invardia when it is switched on (and again when the
  reader is re-made), and stops itself at its time limit (2 minutes for a read) with a line naming the limit. It stays
  off: nothing is created in your installation until it is enabled.
- ✅ 2026-12-13 — **The last day's runs judged right without jobs of your own** (in 1.2.48): the setup report's check of
  the last day's runs uses ScheduleIT's own scheduled jobs when the installation has no job of its own, instead of
  showing an error.
- ✅ 2026-12-09 — **Clearer failure causes** (in 1.2.38): a run that fails because of Azure's own servers (a server
  error after the retries) is named as an Azure platform error, not a fault of your job; a run stopped by a forced update
  is reported as cancelled - a warning, not a failure; each run report carries a short detail of the error (at most 500
  characters, secrets masked first).
- ✅ 2026-12-09 — **Database statistics kept fresh automatically** (in 1.2.38): the installer turns on background
  statistics updates for the database and reads the setting back (a busy database is a warning, never a stopped install;
  the next installer run sets it); the update job refreshes only the statistics that are
  more than 10 % out of date - after it purges old audit rows, and once a day at the start of a run - bounded in time and
  never failing the run, with the rights it already holds.
- ✅ 2026-12-09 — **The job list stays in the status report** (in 1.2.38): when Invardia refuses one field of the hourly
  status report, the report is sent again without just that field; the job list, alerts and last run are always kept.
- ✅ 2026-12-09 — **Database statistics kept fresh on every table** (in 1.2.39): the statistics refresh runs through one
  approved database procedure that reads every ScheduleIT table and refreshes only the statistics more than 10 % out of
  date - sampled, at most 20 tables and 60 seconds a pass, never failing a run; the update job runs it once a day and
  after it purges old audit rows, the command job after it collects directory data. The installer sets the procedure up at
  its next run; until then the refresh is skipped with one warning.
- ✅ 2026-12-09 — **Failure causes judged only from ScheduleIT's own error handling** (in 1.2.39): a run is named as an
  Azure platform error only from the errors of ScheduleIT's own calls to Azure, never from a line the job printed.
- ✅ 2026-12-09 — **The rights check has its own time limit** (in 1.2.39): the rights check on every update run stops
  after 2 minutes at most and keeps the last result, so it never holds up the rest of the run.
