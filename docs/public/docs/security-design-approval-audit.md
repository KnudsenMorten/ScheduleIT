What a scheduler runs at night must be what a person approved in the day, and every change must leave a record. ScheduleIT pins every script to its approval and writes every change to a trail that cannot be edited.

## Only approved scripts run

- A job runs a script only from the folders the server allows, and only while the script matches the fingerprint an administrator approved. A changed script is refused until it is approved again.
- The approval covers every code file the script loads, found automatically, and every file in a folder of scripts that a module loads. An added, removed or changed file stops the job until it is approved again. Plain settings files are not pinned, so they can be edited freely.
- Commands from the portal or the command line only name a job; they never carry a command line.
- A job in Azure checks the code it loads at every run.

## Package approval (Pro)

- A second SuperAdmin approves a package version, signed in with multifactor authentication. The approval is bound to that version's hash.
- The database refuses an approval by the person who saved the version, unless single-admin mode is on, and then every such approval is marked.
- Every warning of the automatic check must be ticked off, and the ticks are recorded with the approval.
- Approvals are never changed or deleted. Revoking or withdrawing a version takes it off every server at once.
- Each run checks the package again, every file against its approved hash.

See [Script packages](features-script-packages).

## The audit trail

- Every change records who made it and from where, the outcome, and the value before and after. Refused actions are recorded too, and a click in the portal is linked to what the server did.
- ScheduleIT's own jobs write their steps too: security image updates, the portal availability setting, the database audit setting, and support sessions. Since 1.2.36 every setting Invardia's support changes in a support session is recorded as well, in category support, with its ticket, its reason and the old and the new value - a refused attempt too.
- The trail cannot be changed or deleted. Rows are kept for 13 months, and rows older than 13 full months are removed.
- Only SuperAdmins see it, under **Security > Audit**. They search it, export it as CSV and print it as evidence, with every time in one date format and the time zone.

## The database audit

Azure SQL's own audit records every sign-in and every change of roles, permissions, users, tables and the audit settings, for everyone. Only the routine statements of ScheduleIT's own high-volume service identities are left out. The Invardia support app, the deploy and the database administrator are always audited. The audit is kept 90 days.

ScheduleIT's update job checks this audit every 15 minutes and puts it back when it differs, read back and written to the audit trail. It holds a role made for that alone. When your SQL server already sends its audit to a target of your own, ScheduleIT leaves it alone and says so.

## The mail right is checked every day

Every day the alert job proves that its right to send mail is limited to its own mailbox, using the mail check mailbox you named. An installation without alert mail is not flagged for the mail checks or the alert recipients (since 1.2.35). The identity that sends mail for script packages proves the same for its mailbox, with a test send that is never delivered. If either could send as anyone, the alert recipients get one security mail a day until it is limited again.

## The Security area

- **Release timeline:** for each security image update, when Microsoft's new image was detected, when the update started, when it was built and when it went live, with the time between steps and the outcome. A step without a recorded time says "not recorded".
- **Base images:** the Microsoft base image each part runs on, its .NET version, and whether it was up to date at the last check.
- **Audit:** the audit trail, for SuperAdmins.
