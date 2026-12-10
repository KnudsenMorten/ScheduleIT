Scheduled work goes wrong at night and is fixed in the morning. This chapter shows how you run ScheduleIT day to day, so that a failure is seen, understood and fixed, and every change is on the record.

## The daily loop

1. **Check what needs you.** **Jobs > Today** shows the day's runs, with **Needs attention** at the top: what failed or was missed, with the log and **Run again**. The status bar at the bottom shows what runs, what failed today and what waits for approval.
2. **Read the alert.** An alert mail names the likely cause and the one next step, with a button that opens the run, the job or the Servers page.
3. **Fix and prove it.** Fix the script or its target, then use **Run now**, or wait for the next scheduled run. The alert sends one "resolved" mail when it clears.
4. **Approve what waits (Pro).** The header's **Pending** count opens the package versions that wait for a second SuperAdmin's approval.

## Where to look when something is wrong

| You see | Go to |
|---|---|
| A job failed | **History**, open the run: the last lines of its log say what the task could not do. The run problem code is explained in [Reference](reference#run-problem-codes). |
| A job did not start | The bar at the top: a refused command shows its reason and error code. **History** shows runs refused before they started. |
| A server's runs show as paused or silent | **Servers**: the server's state and its agent version. |
| A setup check is red | **Health**: every check with its state and how to fix it - the same checks Invardia support sees. |
| An alert was not mailed | **Health** lists every open alert, also those your alert level did not mail, and why. |
| You need to know who changed something | **Security > Audit** (SuperAdmins). |

## Pause and maintenance

- **Pause a server** to stop every schedule and run now on it, without deleting anything. Resume it when the work is done.
- **Maintenance windows** pause the jobs of everything, a group or a server for a time. With Pro, windows repeat weekly or after Patch Tuesday, and runs inside them are skipped or caught up afterwards.

## Pages in this chapter

| Page | What it covers |
|---|---|
| [Settings](settings) | How settings work, who may change them and what each one does |

For setup, see [Setup](setup). For the codes a run problem can carry, see [Reference](reference).
