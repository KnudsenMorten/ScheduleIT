Support needs to look inside sometimes, but a vendor with standing admin rights is a risk you carry every day. ScheduleIT gives Invardia's support app read access at most, and admin rights only for a session you allow, for a limited time.

## You choose the level

You set the support level for your installation in the Invardia portal:

| Level | What the Invardia support app may do |
|---|---|
| **None** | Nothing. Every support request is refused, and the read-only access is taken away. |
| **Read** | Read ScheduleIT's data in the database. No admin session. |
| **Troubleshoot** | Read, and open a support session with admin rights when a support case needs it. |
| **Setup** | As troubleshoot, for setup work. |

An installation you install yourself starts at **none**. An installation Invardia installs for you starts at **troubleshoot**. An unknown level counts as none. If Invardia cannot be reached, the last level stays.

Get Started and the Settings page show your level and whether a support session is open, and until when.

## Read access

At the read level and above, the Invardia support app is a read-only user in ScheduleIT's database (it may read the data, not change it). It also holds one send right on one support queue in your installation, so it can ask for a session.

## Just-in-time admin access

1. A support session is opened at Invardia for a ticket, within the level you set.
2. Your installation's support job takes the one request, checks your level first, and accepts only a request with a reason, a ticket, who asked, a time no older than 15 minutes, and a length of 1 to 8 hours. Anything else is refused and audited.
3. A signed procedure in the database makes the support app a database admin for that session, and records it.
4. A session lasts at most 8 hours in total. When it ends, or Invardia closes it, the admin right is removed and read back. The expiry is enforced in the database, also when Invardia cannot be reached.

Every statement the support app runs is audited by Invardia, and the database audit records it in your installation too.

## Good to know

While a session is open, the support app is a database admin and could create its own lasting access in the database. The close removes the admin memberships the session added, and any admin membership that is not on record. Keep the level at none or read when no support case is open.

## Settings support may change

Since 1.2.36, during a support session you allow, Invardia's support may change four settings for you, and nothing else: the alert level of one job group (critical, standard or everything - never off), a one-off maintenance window of at most 14 days or the removal of one, a holiday calendar, and the installation's default number format. It may do so only within your support level (troubleshoot or setup), and each change names its ticket and a reason. A change is saved and checked by the same rules as a change you make in the portal, and is written to your audit trail with the old and the new value - a refused attempt too, with why. You see these changes under **Security > Audit**, category support. Users and roles, approvals, sign-in, the portal's availability, retention and safety checks are never on this list. An installation gets this with its next installer run.

## Installs by Invardia

When Invardia installs ScheduleIT for you, it does so through the support app of your tenant, and only the app recorded for your environment is accepted. Every change it makes is in your audit log. The support app's install-time rights are closed at the end of the install and read back, and it is removed as owner of ScheduleIT's sign-in app. Since 1.2.36 Invardia's own installations are set up and updated the same way, through the support app like a customer's installation: no standing admin identity, one database admin path through the database admin group, and every temporary right opened for a run and closed and read back at its end. See [Setup](setup#who-installs).
