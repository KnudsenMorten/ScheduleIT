A job that fails at 03:00 matters only if someone hears about it - once, with enough to act on. ScheduleIT shows every run as it happens and sends one alert mail per problem, at the level you choose.

## Today

The **Today** board shows every planned run of the day as planned, running, done, failed or missed. A run that is still to come shows how the job did last time. Grey means switched off, and a failed run that a later run recovered from shows as recovered, so red always means "still failing". **Needs attention** at the top lists what failed or was missed, with the log and **Run again**. A paused or silent server's runs show as such, not as missed.

## Live logs and history

- The log of a running job is shown live, from anywhere. A log viewer opened on a job switches by itself to the job's next run and follows it.
- **History** keeps every run with its duration, exit code, CPU and memory. Full logs are kept for 180 days.
- The run viewer shows a trend of the job's last 30 runs (duration and CPU, failures marked) and the run's full record.
- Every run records the ScheduleIT version that ran it.
- When a server cannot send a finished run's result at once, it sends only the missing part of the log later, and records the run even when the log cannot be sent.
- A server restart never leaves a run "Running": when the agent starts again, a run the restart cut off is closed as failed with the reason "the server restarted during the run", recorded in the audit trail and reported. It sends no failure mail.
- While someone has the AD Connect configuration wizard open on the server, the AD Connect sync jobs end as a warning with the reason, not as a failure. If the wizard stays open for more than 2 hours, the run fails, so a forgotten wizard does not stop the sync unnoticed.

## Health

The **Health** page lists every setup check - the portal, the job list, the update job, the alert job, alert mail, servers, jobs, cloud jobs and the Invardia support link - with its state and how to fix it, plus the database size and the agent version on each server. It also lists every open alert, also the ones your alert level did not mail and why, and the alerts resolved in the last 7 days.

## Alert mails that explain

Each alert mail says:

- what happened;
- the likely cause, read from the run's log and the run data - for example a script that wrote nothing until its time limit, a refused sign-in or right, a network call that failed, a missing command, module or file, or a server that stopped reporting;
- what ScheduleIT already did;
- the one next step, with a button that opens the run, the job or the Servers page.

Every mail's subject starts with your environment's name, and its first and last lines name the environment, the tenant and the ScheduleIT version. Mail comes from the one alert mailbox of your installation.

## One problem, one mail

A problem - its kind and its job or server - keeps one open alert. It sends one mail, at most one "still happening (N times)" reminder a day while it lasts, and one "resolved" mail when it clears: for example when the failing job succeeds again, the missed job runs, or the server reports again. A job that is deactivated or removed, or a paused server, closes its alerts without a mail.

## A mail only for a problem that recurs

- A failed run or a missed start is mailed only after 3 in a row with no success between. A job that runs once a day or less often still mails on the first, because 3 would take days.
- Each job can set its own number from 1 to 5 (the job's alert setting "fail after"), up to the starts one day holds.
- A run that stops reporting is mailed after 60 minutes.
- Below that number the alert is still recorded: it is open on the Health page with "mail after 3 in a row" and in the daily digest. A threshold holds back the mail, never the record.
- The "resolved" mail goes only for a problem that was mailed. Security alerts always mail at once.

## Alert levels

Choose the level under **Settings > Mail & notifications > Alert level**, for the whole installation and, if you like, a different level per job group. A SuperAdmin saves it; the change is in the audit trail and read back on the card.

| Level | What is mailed |
|---|---|
| Critical only | Failed, timed-out, refused or blocked runs; a run or server that stopped reporting; a server that refused a job list; a run result that never arrived; security alerts |
| Standard (the default) | Everything in Critical, plus missed and late runs, findings and the daily summary |
| Everything | Everything in Standard, plus warnings such as a run that took much longer than usual |

Critical alerts always go out at every level, once the problem has recurred as described above; security alerts go out at once. A lower level sends fewer mails, never fewer records.

## Findings

A job that ran fine but found something a person must fix stays green and sends a findings mail - once a day while the findings last, and again when they change. Red only means the job itself did not work. Findings mails are a Pro feature.

## Advanced alerting (Pro)

- A daily digest instead of single mails.
- Quiet hours.
- A slow-run alert when a job runs much longer than usual.
- Alert recipients per job group.

## Reminders

While a required Get Started step is open, your alert recipients get one mail a day that names the step, says why it matters and has a button straight to it. It stops by itself when the steps are done.

## Run problem codes

Every run problem has a code with a plain explanation and the steps to take. The portal, the alert mail and Invardia support use the same codes. See [Reference](reference#run-problem-codes).
