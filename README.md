# Crew booking demo

A database-backed demo of a marketplace problem: booking a **two-technician crew** for an on-site job, and recovering when one of them cancels.

It is a product work sample. The rules shown in the demo are the rules the database actually enforces, and every visitor gets a private sandbox, so one person's clicks never change what another person sees. All names and companies in the starter data are fictional.

**Stack:** PostgreSQL 16 · Supabase (row-level security, RPC functions, anonymous sign-in) · supabase-js v2

## Files

| File | What it does |
|---|---|
| `01-schema.sql` | Tables, allowed values and row-level security (visitors can only see their own sandbox) |
| `02-functions.sql` | Every demo action as a database function; all writes happen here |
| `03-seed.sql` | Fictional vendors and technicians; safe to run more than once |
| `04-test.sql` | Plays all four demo paths end to end and checks sandbox isolation (run on a test project only) |

## How the demo works

- Simulated clock in minutes: minute 0 = 90 minutes before the visit, the
  confirmation cutoff is minute 60 (30 minutes before), the visit is minute 90.
  Each decision moves the clock 5 minutes. `wait_minutes` moves it on by hand.
- Booking statuses: confirmed, recovering, awaiting_buyer, awaiting_technician,
  on_hold, reschedule_required, reconfirming, checked_in, completed.
- Role states: accepted, cancelled, proposed, buyer_approved, needs_reconfirm, checked_in.
- Every change writes an event (role_cancelled, replacement_proposed,
  replacement_approved, cutoff_missed, pair_confirmed and so on) and opens or
  closes tasks for the right team (Buyer, Dispatch, Crew, Quality, Finance,
  Customer Success, Leadership).

### Rules that really run (so the page can say them truthfully)

1. A booking is only "confirmed" when both the lead and the assistant have accepted.
2. A backup must have the right skill, be free now, be able to arrive in time,
   and be from the original vendor or the buyer's approved list. The original
   vendor is tried first. The person who cancelled, anyone already on the job,
   and anyone the buyer declined are skipped.
3. The buyer must approve a replacement before it counts.
4. If the cutoff passes before both roles are confirmed, the booking becomes
   "reschedule required", open approvals are closed, and Dispatch and the Buyer
   each get a task.
5. Changing the site or time window makes a new revision. Anyone who had
   accepted must reconfirm.
6. Payout is released only after the buyer accepts the finished visit (a Finance task opens).

### The four paths in the starter data

1. **Assistant cancels:** backup Morgan is found, buyer approves, Morgan accepts → confirmed with 40 minutes to spare.
2. **Buyer declines Morgan:** the next backup is Riley.
3. **Lead cancels:** nobody can arrive in time → on hold → buyer moves the window → Casey is found → confirmed.
4. **Nobody acts:** wait past the cutoff → reschedule required.

## Setup

1. Create a Supabase project and turn on Anonymous sign-ins (with CAPTCHA, so bots can't create thousands of sandboxes).
2. Run `01-schema.sql`, `02-functions.sql` and `03-seed.sql` in the SQL editor, in that order. Run `04-test.sql` only on a throwaway project.
3. Add `crew_demo` to the exposed schemas (Project Settings → Data API).
4. Optional clean-up: with `pg_cron`, schedule `select crew_demo.purge_old_sandboxes()` daily to delete sandboxes older than 7 days.

## Wiring the page (supabase-js v2)

```js
import { createClient } from '@supabase/supabase-js'
const sb = createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, { db: { schema: 'crew_demo' } })

// 1. Give the visitor an anonymous session (once).
const { data: { session } } = await sb.auth.getSession()
if (!session) await sb.auth.signInAnonymously({ options: { captchaToken } })

// 2. Reuse their sandbox, or start one.
let sandbox = localStorage.getItem('crewSandbox')
if (!sandbox) {
  const { data } = await sb.rpc('start_sandbox')
  sandbox = data; localStorage.setItem('crewSandbox', sandbox)
}

// 3. After every action, redraw from one call.
async function refresh() {
  const { data: s, error } = await sb.rpc('get_state', { p_sandbox: sandbox })
  if (error) { /* e.g. sandbox purged: clear localStorage and start again */ }
  render(s) // s.sandbox, s.booking, s.minutes_left_before_cutoff, s.roles,
            // s.pending_approval, s.tasks, s.events, s.run
}
```

### Button → function

| Button on the page | Call |
|---|---|
| Lead / assistant cancels | `rpc('cancel_role', { p_booking, p_role: 'lead' \| 'assistant' })` |
| Find backup | `rpc('find_backup', { p_booking, p_role })` (returns the technician id, or null and the booking goes on hold) |
| Buyer approves / declines | `rpc('decide_replacement', { p_approval, p_approve: true \| false })` |
| Technician accepts | `rpc('accept_role', { p_role_id })` |
| Change site or window | `rpc('change_booking', { p_booking, p_site, p_window, p_shift_min: 120 })` |
| Wait 15 min | `rpc('wait_minutes', { p_sandbox, p_minutes: 15 })` |
| Crew checks in | `rpc('check_in', { p_booking })` |
| Buyer accepts the visit | `rpc('accept_visit', { p_booking })` |
| Start over | `rpc('reset_sandbox', { p_sandbox })` → save the new id it returns |
| Public totals tile | `rpc('demo_stats')` (works without sign-in) |

`get_state` gives everything the page needs: timeline (`events`), inbox by team
(`tasks`), the countdown (`minutes_left_before_cutoff`), and a run card
(`run.handoffs`, `run.recovery_minutes`).

## Limits

- Times are simulated minutes, not real clock time.
- Each visitor can start up to 30 sandboxes a day.
- Tested on PostgreSQL 16 locally with a stand-in for Supabase's `auth.uid()`.
