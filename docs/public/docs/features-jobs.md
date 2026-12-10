A **job** is a named unit of work with a schedule, a place to run, an identity to run as, a time limit and an ordered list of **tasks**. Each task runs one script, program or approved package.

## Create a job

**Jobs > New job** opens a guided form that asks four things:

1. **Where it runs:** one of your enrolled servers, or Azure (Pro).
2. **What runs:** a script on the server, or an approved package and its version (Pro).
3. **As whom:** the system account or a group managed service account. The form explains the difference.
4. **When:** the schedule.

Only the fields for your choices are shown, and the job id is made from its name. Fields with a known set of values are lists you type into to search. If something is wrong, the form stays open, keeps what you typed and says what to fix. A new job starts deactivated, so you can check it before you activate it.

With Pro you can also create a job straight from an approved package. See [Script packages](features-script-packages).

## Schedules

- Daily, weekly, every N minutes (optionally within a time window), chosen days of the month, the first or last workday of the month, and manual.
- Danish public holidays can be skipped, and first or last workday skip them too. Extra days off can be added to a job.
- A weekly or monthly schedule needs at least one day: a schedule that would never run is refused.
- The portal shows the next runs of a schedule before you save it.
- Schedules are defined in Copenhagen time and keep their time across summer and winter time. The portal shows every real moment, such as a run or an audit entry, in your browser's time zone.

## Work with many jobs

- **Groups** keep related jobs together. Run, stop, activate or deactivate one job, the jobs you tick, or a whole group. Ticking a group takes only the jobs the filter shows.
- **Filter** by server, account, type, group and status, **sort** by any column, and **download** the list as CSV.
- **Run again** reruns a failed or missed job; rerun all failed jobs at once.
- Add, clone and remove jobs; add, edit, delete and reorder tasks.
- Move a job to another server or another run-as account.

## Nothing happens silently

Run now on a paused server, a job that is already running, or Stop on a job that is not running is refused at the click, with the reason and where to change it. Every command you send is followed until the server answers. A bar at the top shows what is waiting, taken up, done, refused with the reason, or lost because its server was removed. History shows runs that were refused before they started, and every refusal shows its error code.

## Job rules

Open a job and choose **Rules**:

- **Retries** before a run counts as failed.
- **Chains:** start other jobs on success, on failure, or always. A server job's chain can start a job in Azure.
- **Job secrets:** values from your Azure Key Vault, passed to the job as environment variables and masked in the log. The secret itself is never stored in ScheduleIT.
- **Run with options (Pro):** the parameters a person may choose when starting a job by hand, from values you declare.
- **Finish by (Pro):** a LATE alert when the job has not finished in time.
- **Wait for (Pro):** the run waits for other jobs and is Blocked if they did not finish in time.

## Maintenance windows and schedule rules

- **Maintenance windows** for everything, a group or a server pause the jobs they cover.
- **Repeating maintenance windows (Pro):** weekly, or after Patch Tuesday. Runs inside the window are skipped or caught up afterwards, with a preview of the runs affected.
- **Named holiday calendars (Pro)** that jobs can use.
- **Alert recipients per group (Pro).**

## Every change is recorded

Every change to the job list is checked, versioned and written to the audit trail with who made it, from where, and the value before and after. Every version of the job list is kept.

## The command line

The `scheduleit` command line does the same work as the portal: list, run, stop, activate and deactivate jobs, and follow a run live. It refuses what the server would refuse, with the same reasons as the portal, before it sends a command.
