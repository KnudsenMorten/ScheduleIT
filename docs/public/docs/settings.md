A setting that changes quietly, or that nobody can explain, is how an installation drifts. ScheduleIT keeps every setting on one page, reads each save back, and explains every setting where you change it.

## The Settings page

Every setting is on one page under **Settings**, with quick links per area:

| Area | What you set there |
|---|---|
| **Mail & notifications** | The alert level, the alert mailbox and its recipients, alert recipients per job group (Pro), and the mail check mailbox |
| **Schedules & what runs** | Maintenance windows, repeating windows and named calendars (Pro) |
| **Licence & updates** | The edition and license, how long it is valid, and the servers used against the limit |
| **Users & roles** | Who may sign in and with which role |
| **Web app** | Portal availability (on demand or around the clock), how numbers are shown by default, and the read-only card Customer CA certificate (firewall TLS inspection) |

Each save is read back and shown on its card, with the reason when it did not land. Several settings also appear in **Get Started**, and save exactly the same way. One setting lives on a server's own page: **On-demand test server**, under **Servers**, for a server that is switched off on purpose between uses.

## Every setting explains itself

Next to the settings that need it, a **More info** button explains what the setting does, what happens when it is set or not, the risk, what it needs, and the default and recommended value. Switching on a setting with a risk - such as the on-demand test server, which turns its silent-server alert off - asks first, with that text.

## Who may change settings

Only a SuperAdmin changes settings. Every change is written to the audit trail with who made it, from where, and the value before and after.

## What happens when you change a setting

- Most settings take effect at once.
- **Portal availability** is applied by ScheduleIT's update job within about 15 minutes, and read back.
- The values given to the installer are only first values: once the portal holds a setting, the portal decides.

## When a setting is off

When a setting a page depends on is off, Today, Jobs, History, Packages, Servers and Health show one bar at the top: the setting in the Settings page's words, what it means on that page (for example, that a failed run on the board is not mailed to anyone) and a link that opens the setting. The state is read again on every page, so the bar is gone as soon as the setting is on.

## The settings at a glance

| Setting | Default |
|---|---|
| Alert level | Standard |
| Alert mail (sender and recipients) | The values given at install |
| Alert recipients per job group (Pro) | None |
| Mail check mailbox | Not set, or the value given at install |
| Portal availability | On demand |
| Number format | From each browser's language |
| On-demand test server | Off: always on |
| Maintenance windows | None |
| Calendars (Pro) | None: no days off |
| Users and roles | The admin who installed ScheduleIT is SuperAdmin |

## The settings catalog

Every setting, with its More info text, is also listed in the [ScheduleIT settings catalog](https://invardia.com/docs/sit/settings/).
