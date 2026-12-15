-- Field Nation crew demo · end-to-end test (run on a test project; it creates test rows)
-- Pretends to be two anonymous visitors and walks every demo path.
\set ON_ERROR_STOP 1
set role authenticated;
set request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
set search_path = crew_demo, public;

-- Path 1: assistant cancels, Morgan covers
select start_sandbox() as sb \gset
select id as bk from bookings where sandbox_id = :'sb' \gset
select cancel_role(:'bk', 'assistant');
select find_backup(:'bk', 'assistant') as cand;
select id as ap from approvals where booking_id = :'bk' and status='pending' \gset
select decide_replacement(:'ap', true);
select id as rl from booking_roles where booking_id = :'bk' and role='assistant' \gset
select accept_role(:'rl');
select get_state(:'sb')->'minutes_left_before_cutoff' as left1, get_state(:'sb')->'booking'->>'status' as status1, get_state(:'sb')->'run' as run1;
select check_in(:'bk'); select accept_visit(:'bk');
select get_state(:'sb')->'booking'->>'status' as status1_final;

-- Path 2: buyer declines Morgan -> Riley
select reset_sandbox(:'sb') as sb \gset
select id as bk from bookings where sandbox_id = :'sb' \gset
select cancel_role(:'bk', 'assistant');
select find_backup(:'bk', 'assistant') as first_cand;
select id as ap from approvals where booking_id = :'bk' and status='pending' \gset
select decide_replacement(:'ap', false);
select find_backup(:'bk', 'assistant') as second_cand;

-- Path 3: lead cancels -> on hold -> new window -> Casey
select reset_sandbox(:'sb') as sb \gset
select id as bk from bookings where sandbox_id = :'sb' \gset
select cancel_role(:'bk', 'lead');
select find_backup(:'bk', 'lead') as lead_cand;
select status as status3a from bookings where id = :'bk';
select change_booking(:'bk', null, '14:00–16:00');
select status as status3b, revision, cutoff_min from bookings where id = :'bk';
select find_backup(:'bk', 'lead') as lead_cand2;
select id as ap from approvals where booking_id = :'bk' and status='pending' \gset
select decide_replacement(:'ap', true);
select id as rl from booking_roles where booking_id = :'bk' and role='lead' \gset
select accept_role(:'rl');
select id as rl2 from booking_roles where booking_id = :'bk' and role='assistant' \gset
select accept_role(:'rl2');
select status as status3c from bookings where id = :'bk';
select jsonb_array_length(get_state(:'sb')->'events') as n_events, get_state(:'sb')->'tasks'->0 as top_task;

-- Path 4: cutoff missed
select reset_sandbox(:'sb') as sb \gset
select id as bk from bookings where sandbox_id = :'sb' \gset
select cancel_role(:'bk', 'assistant');
select wait_minutes(:'sb', 60);
select status as status4 from bookings where id = :'bk';
select team, title from tasks where booking_id = :'bk' and status='open';

-- Isolation: another visitor
set request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';
select count(*) as other_sees_bookings from bookings;
-- Visitor 2 must NOT be able to read or change visitor 1 (both lines below should fail):
-- select get_state(:'sb');
-- select cancel_role(:'bk','lead');
set role anon;
select demo_stats();
