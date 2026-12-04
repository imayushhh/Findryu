-- FindrYU rule tests 6: privacy cleanup of claim contact details.
--
-- How to run: paste the whole file into the Supabase SQL Editor and press Run.
-- The result is a list of PASS / FAIL lines.
--
-- Nothing is saved. All the checks run inside one block that ends by raising an
-- error on purpose. Postgres then undoes every row, role switch and setting the
-- block touched. The report is kept in a variable, which the undo does not touch.
-- The checks use up a few FYU- reference numbers, so expect gaps in the numbering.
--
-- Needs migrations 001 to 014, including the seed data in 006.
--
-- The rule (run_privacy_cleanup in 012): an admin run clears contact_phone and
-- contact_address on a collected claim once its handover (handovers.collected_at)
-- is older than the contact_retention_days setting. Each run is written to the
-- audit log. The checks are tagged 'privacy' because this rule has no
-- requirement number.

-- ---------------------------------------------------------------- helpers
-- The same helpers are at the top of every file in this folder.

create or replace function pg_temp.line(req text, what text, ok boolean)
returns text language sql as $$
  select case when ok then 'PASS: ' else 'FAIL: ' end || req || ' ' || what;
$$;

-- Acts as a signed-in user for the next statement: sets the JWT claims
-- auth.uid() reads, then switches to the authenticated database role.
create or replace function pg_temp.become(uid uuid)
returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  execute 'set local role authenticated';
end $$;

-- Runs one statement as a user (or as the SQL Editor role when uid is null).
-- Returns 'ok' or the error message. Deferred constraints are checked straight
-- away, so "no photo" errors show up here instead of at commit.
create or replace function pg_temp.try(uid uuid, stmt text)
returns text language plpgsql as $$
declare msg text := 'ok';
begin
  if uid is not null then perform pg_temp.become(uid); end if;
  begin
    execute stmt;
    execute 'set constraints all immediate';
  exception when others then
    msg := sqlerrm;
  end;
  execute 'set constraints all deferred';
  execute 'reset role';
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- A throwaway account. Staff get a desk. Admins have none.
create or replace function pg_temp.make_user(nm text, account_role text default 'user', desk text default null)
returns uuid language plpgsql as $$
declare uid uuid := gen_random_uuid();
begin
  insert into auth.users (id, email, aud, role)
  values (uid, 'test-' || nm || '-' || substr(uid::text, 1, 8) || '@my.yorku.ca', 'authenticated', 'authenticated');
  if account_role <> 'user' then
    update public.profiles
    set role = account_role::public.user_role,
        location_id = (select id from public.locations where name = desk)
    where id = uid;
  end if;
  return uid;
end $$;

-- A received item at a desk, with a photo and a hidden detail.
create or replace function pg_temp.make_item(desk text, by_staff uuid, hidden text default 'TEST hidden detail')
returns uuid language plpgsql as $$
declare
  item uuid := gen_random_uuid();
  desk_id uuid := (select id from public.locations where name = desk);
begin
  insert into public.items (id, category_id, description, building_id, found_at, intended_location_id, status)
  values (item, (select id from public.categories where name = 'Keys'), 'TEST: keys on a blue lanyard',
          (select id from public.buildings where name = 'Vari Hall'), now(), desk_id, 'reported');
  insert into public.item_photos (item_id, storage_path) values (item, 'test/' || item || '.jpg');
  insert into public.item_secrets (item_id, hidden_detail, recorded_by) values (item, hidden, by_staff);
  update public.items set status = 'received', current_location_id = desk_id where id = item;
  -- Run the queued photo checks now, so they are not left to fire during a later check.
  execute 'set constraints all immediate';
  execute 'set constraints all deferred';
  return item;
end $$;

-- A handover as a staff member, with or without the photo ID box ticked.
create or replace function pg_temp.hand_over(staff uuid, claim uuid, item uuid, desk text, id_checked boolean)
returns text language sql as $$
  select pg_temp.try(staff, format(
    $q$ insert into public.handovers (claim_id, item_id, staff_id, location_id, photo_id_checked)
        values (%L, %L, %L, (select id from public.locations where name = %L), %L) $q$,
    claim, item, staff, desk, id_checked));
$$;

-- An approved no-proof claim with a phone and an address, handed over so the
-- claim is collected. (The no-proof hold setting is -1 only while the claim is
-- made, to get a hold that has already passed. See the same trick in 03_claims.sql.)
-- Returns the claim id.
create or replace function pg_temp.collected_claim(claimant uuid, staff uuid, phone text, address text)
returns uuid language plpgsql as $$
declare
  item uuid;
  claim uuid;
  msg text;
begin
  item := pg_temp.make_item('Central Lost & Found', staff);
  update public.settings set value = '-1' where key = 'no_proof_hold_days';
  msg := pg_temp.try(claimant, format(
    $q$ select public.submit_claim(%L, 'blue lanyard', null, true, %L, %L, '{}') $q$, item, phone, address));
  update public.settings set value = '7' where key = 'no_proof_hold_days';
  claim := (select id from public.claims where item_id = item and claimant_id = claimant);
  msg := pg_temp.try(staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim));
  if msg <> 'ok' then
    raise exception 'setup: the claim could not be approved: %', msg;
  end if;
  msg := pg_temp.hand_over(staff, claim, item, 'Central Lost & Found', true);
  if msg <> 'ok' then
    raise exception 'setup: the handover failed: %', msg;
  end if;
  return claim;
end $$;

-- ------------------------------------------------------------------ tests

create or replace function pg_temp.run_tests()
returns table (result text) language plpgsql as $$
declare
  report text[] := '{}';
  old_owner uuid;
  new_owner uuid;
  desk_staff uuid;
  admin_user uuid;
  old_claim uuid;
  new_claim uuid;
  msg text;
begin
  begin
    old_owner := pg_temp.make_user('old-owner');
    new_owner := pg_temp.make_user('new-owner');
    desk_staff := pg_temp.make_user('central-staff', 'staff', 'Central Lost & Found');
    admin_user := pg_temp.make_user('admin', 'admin');

    insert into public.settings (key, value) values ('no_proof_hold_days', '7')
    on conflict (key) do update set value = excluded.value;
    -- The window is 180 days, the seeded value, set here so the test does not depend on it.
    insert into public.settings (key, value) values ('contact_retention_days', '180')
    on conflict (key) do update set value = excluded.value;

    -- Two collected claims, both with a phone and an address.
    old_claim := pg_temp.collected_claim(old_owner, desk_staff, '416-555-0101', '1 Test Street');
    new_claim := pg_temp.collected_claim(new_owner, desk_staff, '416-555-0102', '2 Test Street');

    -- Age one handover to 200 days ago. The other one was collected just now.
    update public.handovers set collected_at = now() - interval '200 days' where claim_id = old_claim;

    report := report || pg_temp.line('privacy', 'both claims are collected and carry contact details before the cleanup',
      (select count(*) from public.claims
       where id in (old_claim, new_claim) and status = 'collected'
         and contact_phone is not null and contact_address is not null) = 2);

    -- Only an admin may run it.
    msg := pg_temp.try(desk_staff, 'select public.run_privacy_cleanup()');
    report := report || pg_temp.line('privacy', 'staff cannot run the privacy cleanup',
      msg <> 'ok'
      and (select contact_phone from public.claims where id = old_claim) = '416-555-0101');

    msg := pg_temp.try(old_owner, 'select public.run_privacy_cleanup()');
    report := report || pg_temp.line('privacy', 'a normal user cannot run the privacy cleanup',
      msg <> 'ok'
      and (select contact_phone from public.claims where id = old_claim) = '416-555-0101');

    msg := pg_temp.try(admin_user, 'select public.run_privacy_cleanup()');
    report := report || pg_temp.line('privacy', 'an admin can run the privacy cleanup', msg = 'ok');

    -- Older than the window: contact details are cleared, the claim stays.
    report := report || pg_temp.line('privacy', 'a claim collected 200 days ago loses its phone and address',
      (select contact_phone from public.claims where id = old_claim) is null
      and (select contact_address from public.claims where id = old_claim) is null);
    report := report || pg_temp.line('privacy', 'the cleared claim is still there and still collected',
      (select status from public.claims where id = old_claim) = 'collected');

    -- Inside the window: nothing is cleared.
    report := report || pg_temp.line('privacy', 'a claim collected just now keeps its phone and address',
      (select contact_phone from public.claims where id = new_claim) = '416-555-0102'
      and (select contact_address from public.claims where id = new_claim) = '2 Test Street');

    -- The run is logged.
    report := report || pg_temp.line('privacy', 'the run is written to the audit log by the admin',
      (select count(*) from public.audit_log
       where entity_type = 'privacy_cleanup' and action = 'privacy_cleanup'
         and actor_id = admin_user) = 1);
    report := report || pg_temp.line('privacy', 'the audit log entry records the 180 day window and at least one claim cleared',
      (select (details ->> 'retention_days')::int from public.audit_log
       where entity_type = 'privacy_cleanup' and actor_id = admin_user) = 180
      and (select (details ->> 'claims_cleared')::int from public.audit_log
       where entity_type = 'privacy_cleanup' and actor_id = admin_user) >= 1);

    -- A longer window leaves the 200 day old claim alone.
    update public.claims set contact_phone = '416-555-0101', contact_address = '1 Test Street'
    where id = old_claim;
    update public.settings set value = '300' where key = 'contact_retention_days';
    msg := pg_temp.try(admin_user, 'select public.run_privacy_cleanup()');
    report := report || pg_temp.line('privacy', 'with a 300 day window a 200 day old claim keeps its contact details',
      msg = 'ok'
      and (select contact_phone from public.claims where id = old_claim) = '416-555-0101'
      and (select contact_address from public.claims where id = old_claim) = '1 Test Street');

    raise exception 'FINDRYU_TEST_ROLLBACK';
  exception when others then
    if sqlerrm <> 'FINDRYU_TEST_ROLLBACK' then
      report := report || ('FAIL: the test stopped early, so later checks did not run: ' || sqlerrm);
    end if;
  end;

  return query
    select 'SUMMARY: ' || count(*) filter (where l like 'PASS:%') || ' passed, '
      || count(*) filter (where l not like 'PASS:%') || ' failed'
    from unnest(report) as l;
  return query select l from unnest(report) with ordinality as t(l, n) order by n;
end $$;

select * from pg_temp.run_tests();
