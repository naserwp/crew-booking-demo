-- Field Nation crew demo · database schema (Supabase / Postgres 15+)
-- Fictional work sample. Every visitor gets a private sandbox; nothing is shared
-- between visitors except anonymous aggregate stats.
--
-- Simulated clock: minute 0 = T-90 (90 minutes before the visit).
-- Cutoff = minute 60 (T-30). Visit = minute 90. Each decision adds 5 minutes.

create extension if not exists pgcrypto;

create schema if not exists crew_demo;
set search_path = crew_demo, public;

-- ---------------------------------------------------------------------------
-- Reference data (same for everyone, read-only to visitors)
-- ---------------------------------------------------------------------------
create table if not exists vendors (
  id           text primary key,
  name         text not null,
  is_original  boolean not null default false   -- the vendor that won the work order
);

create table if not exists technicians (
  id              text primary key,
  name            text not null,
  vendor_id       text references vendors(id),
  skills          text[] not null default '{}', -- e.g. {av_lead, av_assist}
  buyer_approved  boolean not null default false, -- in the buyer's approved pool
  free_from_min   int not null default 0,       -- earliest sim minute they can take a role
  earliest_arrival_min int not null default 60  -- earliest sim minute they could reach site (visit is minute 90)
);

-- ---------------------------------------------------------------------------
-- Per-visitor sandbox
-- ---------------------------------------------------------------------------
create table if not exists sandboxes (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null,                    -- auth.uid() of the anonymous visitor
  sim_min     int  not null default 0,
  created_at  timestamptz not null default now()
);
create index if not exists sandboxes_owner_idx on sandboxes(owner_id, created_at desc);

create table if not exists bookings (
  id            uuid primary key default gen_random_uuid(),
  sandbox_id    uuid not null references sandboxes(id) on delete cascade,
  store         text not null,
  title         text not null,
  site          text not null,
  window_label  text not null,
  revision      int  not null default 1,
  cutoff_min    int  not null default 60,
  status        text not null default 'confirmed' check (status in (
                  'confirmed',            -- both roles accepted for this revision
                  'recovering',           -- a role is open and dispatch is working
                  'awaiting_buyer',       -- named replacement waits on buyer approval
                  'awaiting_technician',  -- buyer approved, technician must still accept
                  'on_hold',              -- no eligible backup; new window needed
                  'reschedule_required',  -- cutoff passed without a confirmed pair
                  'reconfirming',         -- site or window changed; both must reconfirm
                  'checked_in',
                  'completed')),
  recovery_started_min int,                     -- sim minute of the latest cancellation
  created_at    timestamptz not null default now()
);

create table if not exists booking_roles (
  id             uuid primary key default gen_random_uuid(),
  booking_id     uuid not null references bookings(id) on delete cascade,
  role           text not null check (role in ('lead','assistant')),
  required_skill text not null,
  technician_id  text references technicians(id),
  state          text not null check (state in (
                   'accepted','cancelled','proposed','buyer_approved','needs_reconfirm','checked_in')),
  revision       int not null,
  unique (booking_id, role)
);

create table if not exists approvals (
  id             uuid primary key default gen_random_uuid(),
  booking_id     uuid not null references bookings(id) on delete cascade,
  role_id        uuid not null references booking_roles(id) on delete cascade,
  technician_id  text not null references technicians(id),
  revision       int  not null,
  status         text not null default 'pending' check (status in ('pending','approved','declined','superseded')),
  requested_min  int  not null,
  decided_min    int
);

create table if not exists tasks (                -- the "Team inbox"
  id           uuid primary key default gen_random_uuid(),
  sandbox_id   uuid not null references sandboxes(id) on delete cascade,
  booking_id   uuid not null references bookings(id) on delete cascade,
  team         text not null check (team in ('Buyer','Dispatch','Crew','Quality','Finance','Customer Success','Leadership')),
  title        text not null,
  status       text not null default 'open' check (status in ('open','done','superseded')),
  opened_min   int  not null,
  closed_min   int
);
create index if not exists tasks_open_idx on tasks(sandbox_id, status);

create table if not exists events (               -- product analytics events
  event_id      uuid primary key default gen_random_uuid(),  -- client may send its own id; retries dedupe here
  sandbox_id    uuid not null references sandboxes(id) on delete cascade,
  booking_id    uuid not null references bookings(id) on delete cascade,
  revision      int  not null,
  event_name    text not null check (event_name in (
                  'role_accepted','role_cancelled','replacement_proposed','no_backup_found',
                  'replacement_approved','replacement_declined','cutoff_missed',
                  'pair_confirmed','schedule_changed','crew_checked_in','visit_accepted')),
  actor         text not null,                    -- Buyer, Dispatch, Crew, System
  role          text,
  technician_id text,
  sim_min       int  not null,
  occurred_at   timestamptz not null default now(),
  note          text
);
create index if not exists events_booking_idx on events(booking_id, sim_min);

-- ---------------------------------------------------------------------------
-- Row level security: visitors only read their own sandbox; all writes go
-- through the functions in 02-functions.sql (security definer).
-- ---------------------------------------------------------------------------
alter table vendors       enable row level security;
alter table technicians   enable row level security;
alter table sandboxes     enable row level security;
alter table bookings      enable row level security;
alter table booking_roles enable row level security;
alter table approvals     enable row level security;
alter table tasks         enable row level security;
alter table events        enable row level security;

drop policy if exists read_vendors on vendors;
create policy read_vendors on vendors for select using (true);
drop policy if exists read_technicians on technicians;
create policy read_technicians on technicians for select using (true);

drop policy if exists own_sandbox on sandboxes;
create policy own_sandbox on sandboxes for select using (owner_id = auth.uid());

drop policy if exists own_bookings on bookings;
create policy own_bookings on bookings for select using (
  exists (select 1 from sandboxes s where s.id = sandbox_id and s.owner_id = auth.uid()));

drop policy if exists own_roles on booking_roles;
create policy own_roles on booking_roles for select using (
  exists (select 1 from bookings b join sandboxes s on s.id = b.sandbox_id
          where b.id = booking_id and s.owner_id = auth.uid()));

drop policy if exists own_approvals on approvals;
create policy own_approvals on approvals for select using (
  exists (select 1 from bookings b join sandboxes s on s.id = b.sandbox_id
          where b.id = booking_id and s.owner_id = auth.uid()));

drop policy if exists own_tasks on tasks;
create policy own_tasks on tasks for select using (
  exists (select 1 from sandboxes s where s.id = sandbox_id and s.owner_id = auth.uid()));

drop policy if exists own_events on events;
create policy own_events on events for select using (
  exists (select 1 from sandboxes s where s.id = sandbox_id and s.owner_id = auth.uid()));

grant usage on schema crew_demo to anon, authenticated;
grant select on all tables in schema crew_demo to anon, authenticated;
