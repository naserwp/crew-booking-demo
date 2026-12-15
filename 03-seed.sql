-- Field Nation crew demo · starter data (all fictional)
-- Designed so every demo path works:
--   Cancel the assistant -> Morgan (original vendor) can cover -> buyer approves -> Morgan accepts
--   Buyer declines Morgan -> Riley (buyer-approved pool) is next
--   Cancel the lead      -> no lead can reach site by the visit -> on hold
--                         -> change window -> Casey can make the later window -> approve -> accept

set search_path = crew_demo, public;

insert into vendors (id, name, is_original) values
  ('vendor_northline', 'Northline AV Services', true),
  ('vendor_brightpath', 'Brightpath Field Crew', false),
  ('vendor_keystone',  'Keystone Install Co',   false)
on conflict (id) do update set name = excluded.name, is_original = excluded.is_original;

insert into technicians (id, name, vendor_id, skills, buyer_approved, free_from_min, earliest_arrival_min) values
  ('tech_alex',   'Alex',   'vendor_northline',  '{av_lead,av_assist}', true,  0, 60),
  ('tech_jordan', 'Jordan', 'vendor_northline',  '{av_assist}',         true,  0, 60),
  ('tech_morgan', 'Morgan', 'vendor_northline',  '{av_assist}',         false, 0, 60),
  ('tech_riley',  'Riley',  'vendor_brightpath', '{av_assist}',         true,  0, 60),
  ('tech_casey',  'Casey',  'vendor_brightpath', '{av_lead,av_assist}', true,  0, 150),
  ('tech_sam',    'Sam',    'vendor_keystone',   '{av_assist}',         false, 0, 60),  -- not approved: never offered
  ('tech_drew',   'Drew',   'vendor_keystone',   '{general}',           true,  0, 60)   -- wrong skill: never offered
on conflict (id) do update set name = excluded.name, vendor_id = excluded.vendor_id,
  skills = excluded.skills, buyer_approved = excluded.buyer_approved,
  free_from_min = excluded.free_from_min, earliest_arrival_min = excluded.earliest_arrival_min;
