-- Field Nation crew demo · business rules as database functions
-- The page calls these with supabase.rpc(...). The rules live here, not in the
-- browser, so the page can honestly say "Backend rules".

set search_path = crew_demo, public;

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------
create or replace function _assert_owner(p_sandbox uuid) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
begin
  if not exists (select 1 from sandboxes where id = p_sandbox and owner_id = auth.uid()) then
    raise exception 'Not your sandbox' using errcode = '42501';
  end if;
end $$;

create or replace function _booking_ctx(p_booking uuid, out sandbox_id uuid, out sim_min int)
language plpgsql security definer set search_path = crew_demo, public as $$
begin
  select b.sandbox_id, s.sim_min into sandbox_id, sim_min
  from bookings b join sandboxes s on s.id = b.sandbox_id where b.id = p_booking;
  if sandbox_id is null then raise exception 'Booking not found'; end if;
  perform _assert_owner(sandbox_id);
end $$;

create or replace function _event(p_booking uuid, p_name text, p_actor text,
  p_role text default null, p_tech text default null, p_note text default null) returns void
language sql security definer set search_path = crew_demo, public as $$
  insert into events (sandbox_id, booking_id, revision, event_name, actor, role, technician_id, sim_min, note)
  select b.sandbox_id, b.id, b.revision, p_name, p_actor, p_role, p_tech, s.sim_min, p_note
  from bookings b join sandboxes s on s.id = b.sandbox_id where b.id = p_booking;
$$;

create or replace function _task(p_booking uuid, p_team text, p_title text) returns void
language sql security definer set search_path = crew_demo, public as $$
  insert into tasks (sandbox_id, booking_id, team, title, opened_min)
  select b.sandbox_id, b.id, p_team, p_title, s.sim_min
  from bookings b join sandboxes s on s.id = b.sandbox_id where b.id = p_booking;
$$;

-- Close every open task on a booking (done or superseded)
create or replace function _close_tasks(p_booking uuid, p_status text) returns void
language sql security definer set search_path = crew_demo, public as $$
  update tasks t set status = p_status, closed_min = s.sim_min
  from sandboxes s where s.id = t.sandbox_id and t.booking_id = p_booking and t.status = 'open';
$$;

-- Advance the simulated clock and apply the cutoff rule
create or replace function _tick(p_sandbox uuid, p_minutes int) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare b record;
begin
  update sandboxes set sim_min = sim_min + p_minutes where id = p_sandbox;
  for b in
    select bk.id from bookings bk join sandboxes s on s.id = bk.sandbox_id
    where bk.sandbox_id = p_sandbox
      and bk.status in ('recovering','awaiting_buyer','awaiting_technician','reconfirming','on_hold')
      and s.sim_min > bk.cutoff_min
  loop
    update bookings set status = 'reschedule_required' where id = b.id;
    update approvals set status = 'superseded' where booking_id = b.id and status = 'pending';
    perform _event(b.id, 'cutoff_missed', 'System', null, null, 'Pair not confirmed by the cutoff');
    perform _close_tasks(b.id, 'superseded');
    perform _task(b.id, 'Dispatch', 'Cutoff passed: propose a new window and reconfirm both roles');
    perform _task(b.id, 'Buyer', 'Visit moved: confirm the new window');
  end loop;
end $$;

-- Mark the booking confirmed when every role has accepted the current revision
create or replace function _maybe_confirm(p_booking uuid) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
begin
  if not exists (select 1 from booking_roles where booking_id = p_booking and state <> 'accepted') then
    update bookings set status = 'confirmed' where id = p_booking;
    perform _close_tasks(p_booking, 'done');
    perform _event(p_booking, 'pair_confirmed', 'System', null, null, 'Both roles accepted the current revision');
  end if;
end $$;

-- Build the starting booking for a sandbox
create or replace function _seed_booking(p_sandbox uuid) returns uuid
language plpgsql security definer set search_path = crew_demo, public as $$
declare v_booking uuid;
begin
  insert into bookings (sandbox_id, store, title, site, window_label)
  values (p_sandbox, 'Store 104', 'Menu board upgrade', 'Store 104 · drive-thru', '10:00–12:00')
  returning id into v_booking;

  insert into booking_roles (booking_id, role, required_skill, technician_id, state, revision) values
    (v_booking, 'lead',      'av_lead',   'tech_alex',   'accepted', 1),
    (v_booking, 'assistant', 'av_assist', 'tech_jordan', 'accepted', 1);

  perform _event(v_booking, 'role_accepted', 'Crew', 'lead', 'tech_alex');
  perform _event(v_booking, 'role_accepted', 'Crew', 'assistant', 'tech_jordan');
  perform _event(v_booking, 'pair_confirmed', 'System');
  return v_booking;
end $$;

-- ---------------------------------------------------------------------------
-- Public API (called from the page)
-- ---------------------------------------------------------------------------

-- Start a fresh private sandbox. Max 30 per visitor per day.
create or replace function start_sandbox() returns uuid
language plpgsql security definer set search_path = crew_demo, public as $$
declare v_sandbox uuid;
begin
  if auth.uid() is null then raise exception 'Sign in anonymously first'; end if;
  if (select count(*) from sandboxes where owner_id = auth.uid()
      and created_at > now() - interval '1 day') >= 30 then
    raise exception 'Daily sandbox limit reached';
  end if;
  insert into sandboxes (owner_id) values (auth.uid()) returning id into v_sandbox;
  perform _seed_booking(v_sandbox);
  return v_sandbox;
end $$;

-- Reset = start a clean sandbox (fixes the mixed decision log). The old run is
-- kept for the anonymous totals and removed by purge_old_sandboxes after 7 days.
create or replace function reset_sandbox(p_sandbox uuid) returns uuid
language plpgsql security definer set search_path = crew_demo, public as $$
begin
  perform _assert_owner(p_sandbox);
  return start_sandbox();
end $$;

-- A technician drops out
create or replace function cancel_role(p_booking uuid, p_role text) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare c record; v_tech text; v_n int;
begin
  select * into c from _booking_ctx(p_booking);
  select technician_id into v_tech from booking_roles where booking_id = p_booking and role = p_role;
  update booking_roles set state = 'cancelled'
   where booking_id = p_booking and role = p_role and state not in ('cancelled','checked_in');
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'Role is already open'; end if;

  update approvals set status = 'superseded' where role_id in
    (select id from booking_roles where booking_id = p_booking and role = p_role) and status = 'pending';
  update bookings set status = 'recovering', recovery_started_min = c.sim_min where id = p_booking;
  perform _close_tasks(p_booking, 'superseded');
  perform _event(p_booking, 'role_cancelled', 'Crew', p_role, v_tech);
  perform _task(p_booking, 'Dispatch', 'Find a qualified ' || p_role || ' before the cutoff');
  perform _tick(c.sandbox_id, 5);
end $$;

-- Dispatch looks for a backup: original vendor first, then the buyer-approved pool
create or replace function find_backup(p_booking uuid, p_role text) returns text
language plpgsql security definer set search_path = crew_demo, public as $$
declare c record; r record; v_cand text; v_visit int;
begin
  select * into c from _booking_ctx(p_booking);
  if (select status from bookings where id = p_booking) not in ('recovering','on_hold') then
    raise exception 'Nothing to recover in this state';
  end if;
  select * into r from booking_roles where booking_id = p_booking and role = p_role;
  if r.state <> 'cancelled' then raise exception 'Role is not open'; end if;
  select cutoff_min + 30 into v_visit from bookings where id = p_booking;

  select t.id into v_cand
  from technicians t left join vendors v on v.id = t.vendor_id
  where r.required_skill = any(t.skills)
    and t.free_from_min <= c.sim_min
    and t.earliest_arrival_min <= v_visit
    and (coalesce(v.is_original, false) or t.buyer_approved)
    and t.id not in (select technician_id from booking_roles where booking_id = p_booking and technician_id is not null)
    and t.id not in (select technician_id from approvals a join bookings b on b.id = a.booking_id
                     where a.role_id = r.id and a.status = 'declined' and a.revision = b.revision)
    and t.id not in (select technician_id from events where booking_id = p_booking and event_name = 'role_cancelled')
  order by coalesce(v.is_original, false) desc, t.buyer_approved desc, t.free_from_min
  limit 1;

  perform _close_tasks(p_booking, 'superseded');
  if v_cand is null then
    update bookings set status = 'on_hold' where id = p_booking;
    perform _event(p_booking, 'no_backup_found', 'Dispatch', p_role);
    perform _task(p_booking, 'Dispatch', 'No eligible ' || p_role || ': propose a new window');
  else
    update booking_roles set state = 'proposed', technician_id = v_cand where id = r.id;
    insert into approvals (booking_id, role_id, technician_id, revision, requested_min)
      select p_booking, r.id, v_cand, revision, c.sim_min from bookings where id = p_booking;
    update bookings set status = 'awaiting_buyer' where id = p_booking;
    perform _event(p_booking, 'replacement_proposed', 'Dispatch', p_role, v_cand);
    perform _task(p_booking, 'Buyer', 'Approve ' || (select name from technicians where id = v_cand) || ' as ' || p_role);
  end if;
  perform _tick(c.sandbox_id, 5);
  return v_cand;
end $$;

-- Buyer approves or declines the named replacement
create or replace function decide_replacement(p_approval uuid, p_approve boolean) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare a record; c record;
begin
  select * into a from approvals where id = p_approval and status = 'pending';
  if a.id is null then raise exception 'No pending approval'; end if;
  select * into c from _booking_ctx(a.booking_id);
  update approvals set status = case when p_approve then 'approved' else 'declined' end,
                       decided_min = c.sim_min where id = p_approval;
  perform _close_tasks(a.booking_id, 'superseded');
  if p_approve then
    update booking_roles set state = 'buyer_approved' where id = a.role_id;
    update bookings set status = 'awaiting_technician' where id = a.booking_id;
    perform _event(a.booking_id, 'replacement_approved', 'Buyer',
                   (select role from booking_roles where id = a.role_id), a.technician_id);
    perform _task(a.booking_id, 'Crew', (select name from technicians where id = a.technician_id)
                  || ': accept the role for the current window');
  else
    update booking_roles set state = 'cancelled' where id = a.role_id;
    update bookings set status = 'recovering' where id = a.booking_id;
    perform _event(a.booking_id, 'replacement_declined', 'Buyer',
                   (select role from booking_roles where id = a.role_id), a.technician_id);
    perform _task(a.booking_id, 'Dispatch', 'Buyer declined: find another backup');
  end if;
  perform _tick(c.sandbox_id, 5);
end $$;

-- A technician accepts (new replacement) or reconfirms (after a change)
create or replace function accept_role(p_role_id uuid) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare r record; c record;
begin
  select * into r from booking_roles where id = p_role_id;
  if r.id is null then raise exception 'Role not found'; end if;
  select * into c from _booking_ctx(r.booking_id);
  if r.state not in ('buyer_approved','needs_reconfirm') then
    raise exception 'This role is not waiting on the technician';
  end if;
  if (select status from bookings where id = r.booking_id) = 'reschedule_required' then
    raise exception 'Cutoff passed: change the window first';
  end if;
  update booking_roles set state = 'accepted',
         revision = (select revision from bookings where id = r.booking_id) where id = p_role_id;
  perform _event(r.booking_id, 'role_accepted', 'Crew', r.role, r.technician_id);
  update tasks set status = 'done', closed_min = c.sim_min
   where booking_id = r.booking_id and team = 'Crew' and status = 'open'
     and title like (select name from technicians where id = r.technician_id) || ':%';
  perform _maybe_confirm(r.booking_id);
  perform _tick(c.sandbox_id, 5);
end $$;

-- Change the site and/or window: new revision, both technicians must reconfirm
create or replace function change_booking(p_booking uuid, p_site text default null, p_window text default null,
  p_shift_min int default 120)
returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare c record; v_tech record;
begin
  select * into c from _booking_ctx(p_booking);
  if p_site is null and p_window is null then raise exception 'Nothing to change'; end if;
  if (select status from bookings where id = p_booking) in ('checked_in','completed') then
    raise exception 'Visit already started';
  end if;

  update bookings set revision = revision + 1,
         site = coalesce(p_site, site),
         window_label = coalesce(p_window, window_label),
         cutoff_min = case when p_window is not null then greatest(cutoff_min + p_shift_min, c.sim_min + 30) else cutoff_min end
   where id = p_booking;
  update approvals set status = 'superseded' where booking_id = p_booking and status = 'pending';
  update booking_roles set state = 'cancelled', technician_id = null
   where booking_id = p_booking and state = 'proposed';
  update booking_roles set state = 'needs_reconfirm'
   where booking_id = p_booking and state in ('accepted','buyer_approved');

  update bookings set status = case
      when exists (select 1 from booking_roles where booking_id = p_booking and state = 'cancelled') then 'recovering'
      else 'reconfirming' end
   where id = p_booking;

  perform _close_tasks(p_booking, 'superseded');
  perform _event(p_booking, 'schedule_changed', 'Dispatch', null, null,
                 concat_ws(' · ', 'site: ' || p_site, 'window: ' || p_window));
  for v_tech in select t.name from booking_roles r join technicians t on t.id = r.technician_id
                where r.booking_id = p_booking and r.state = 'needs_reconfirm' loop
    perform _task(p_booking, 'Crew', v_tech.name || ': reconfirm the new site and window');
  end loop;
  if exists (select 1 from booking_roles where booking_id = p_booking and state = 'cancelled') then
    perform _task(p_booking, 'Dispatch', 'Find a backup for the open role in the new window');
  end if;
  perform _tick(c.sandbox_id, 5);
end $$;

-- Let time pass (the "15-minute delay" control)
create or replace function wait_minutes(p_sandbox uuid, p_minutes int default 15) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
begin
  perform _assert_owner(p_sandbox);
  if p_minutes not between 1 and 60 then raise exception 'Wait 1 to 60 minutes'; end if;
  perform _tick(p_sandbox, p_minutes);
end $$;

create or replace function check_in(p_booking uuid) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare c record;
begin
  select * into c from _booking_ctx(p_booking);
  if (select status from bookings where id = p_booking) <> 'confirmed' then
    raise exception 'Both roles must be confirmed before check-in';
  end if;
  update booking_roles set state = 'checked_in' where booking_id = p_booking;
  update bookings set status = 'checked_in' where id = p_booking;
  perform _event(p_booking, 'crew_checked_in', 'Crew');
  perform _task(p_booking, 'Buyer', 'Review the evidence and accept the visit');
end $$;

create or replace function accept_visit(p_booking uuid) returns void
language plpgsql security definer set search_path = crew_demo, public as $$
declare c record;
begin
  select * into c from _booking_ctx(p_booking);
  if (select status from bookings where id = p_booking) <> 'checked_in' then
    raise exception 'Crew has not checked in';
  end if;
  update bookings set status = 'completed' where id = p_booking;
  perform _close_tasks(p_booking, 'done');
  perform _event(p_booking, 'visit_accepted', 'Buyer');
  perform _task(p_booking, 'Finance', 'Release payout for both technicians');
end $$;

-- One call that returns everything the page draws
create or replace function get_state(p_sandbox uuid) returns jsonb
language plpgsql security definer set search_path = crew_demo, public as $$
declare v jsonb;
begin
  perform _assert_owner(p_sandbox);
  select jsonb_build_object(
    'sandbox', jsonb_build_object('id', s.id, 'sim_min', s.sim_min, 'minutes_before_visit', b.cutoff_min + 30 - s.sim_min),
    'booking', to_jsonb(b) - 'sandbox_id',
    'minutes_left_before_cutoff', b.cutoff_min - s.sim_min,
    'roles', (select jsonb_agg(jsonb_build_object('id', r.id, 'role', r.role, 'state', r.state,
                'technician', t.name) order by r.role desc)
              from booking_roles r left join technicians t on t.id = r.technician_id where r.booking_id = b.id),
    'pending_approval', (select jsonb_build_object('id', a.id, 'technician', t.name)
              from approvals a join technicians t on t.id = a.technician_id
              where a.booking_id = b.id and a.status = 'pending' limit 1),
    'tasks', (select coalesce(jsonb_agg(jsonb_build_object('team', k.team, 'title', k.title,
                'status', k.status, 'opened_min', k.opened_min, 'closed_min', k.closed_min)
                order by k.status = 'open' desc, k.opened_min desc), '[]')
              from tasks k where k.booking_id = b.id),
    'events', (select coalesce(jsonb_agg(jsonb_build_object('event', e.event_name, 'actor', e.actor,
                'role', e.role, 'technician', t.name, 'sim_min', e.sim_min, 'revision', e.revision, 'note', e.note)
                order by e.sim_min, e.occurred_at), '[]')
              from events e left join technicians t on t.id = e.technician_id where e.booking_id = b.id),
    'run', (select jsonb_build_object(
                'handoffs', count(*) filter (where e.actor in ('Dispatch','Buyer','Crew') and e.sim_min >= coalesce(b.recovery_started_min, 0)),
                'recovery_minutes', case when b.status in ('confirmed','checked_in','completed') and b.recovery_started_min is not null
                    then max(e.sim_min) filter (where e.event_name = 'pair_confirmed') - b.recovery_started_min end)
              from events e where e.booking_id = b.id)
  ) into v
  from sandboxes s join bookings b on b.sandbox_id = s.id where s.id = p_sandbox;
  return v;
end $$;

-- Anonymous totals across all visitors (no personal data). Safe to show publicly.
create or replace function demo_stats() returns jsonb
language sql security definer stable set search_path = crew_demo, public as $$
  with c as (
    select b.id, min(e.sim_min) filter (where e.event_name = 'role_cancelled') as cancelled_at,
           bool_or(e.event_name = 'cutoff_missed') as missed
    from bookings b join events e on e.booking_id = b.id group by b.id
  ), runs as (
    select c.*, (select min(e.sim_min) from events e where e.booking_id = c.id
                 and e.event_name = 'pair_confirmed' and e.sim_min > c.cancelled_at) as confirmed_at
    from c
  )
  select jsonb_build_object(
    'sandboxes_started', (select count(*) from sandboxes),
    'recovery_runs', count(*) filter (where cancelled_at is not null),
    'recovered_before_cutoff', count(*) filter (where cancelled_at is not null and confirmed_at is not null and not missed),
    'median_recovery_minutes', percentile_cont(0.5) within group (order by confirmed_at - cancelled_at)
                               filter (where cancelled_at is not null and confirmed_at is not null and not missed))
  from runs;
$$;

-- Housekeeping: delete sandboxes older than 7 days (schedule with pg_cron)
create or replace function purge_old_sandboxes() returns int
language sql security definer set search_path = crew_demo, public as $$
  with d as (delete from sandboxes where created_at < now() - interval '7 days' returning 1)
  select count(*)::int from d;
$$;

-- Visitors may only call the public API
revoke all on all functions in schema crew_demo from public, anon, authenticated;
grant execute on function start_sandbox(), reset_sandbox(uuid), cancel_role(uuid, text),
  find_backup(uuid, text), decide_replacement(uuid, boolean), accept_role(uuid),
  change_booking(uuid, text, text, int), wait_minutes(uuid, int), check_in(uuid),
  accept_visit(uuid), get_state(uuid) to authenticated;
grant execute on function demo_stats() to anon, authenticated;
