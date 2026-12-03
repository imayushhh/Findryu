-- FindrYU rule tests 4 of 5: handover and reopening a collected item (requirements 35 and 36).
--
-- How to run: paste the whole file into the Supabase SQL Editor and press Run.
-- The result is a list of PASS / FAIL lines.
--
-- Nothing is saved. All the checks run inside one block that ends by raising an
-- error on purpose. Postgres then undoes every row, role switch and setting the
-- block touched. The report is kept in a variable, which the undo does not touch.
-- The checks use up a few FYU- reference numbers, so expect gaps in the numbering.
-- Needs migrations 001 to 014, including the seed data in 006.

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

-- ------------------------------------------------------------------ tests

create or replace function pg_temp.run_tests()
returns table (result text) language plpgsql as $$
declare
  report text[] := '{}';
  owner_user uuid;
  desk_staff uuid;
  other_staff uuid;
  item uuid;
  spare_item uuid;
  claim uuid;
  msg text;
begin
  begin
    owner_user := pg_temp.make_user('owner');
    desk_staff := pg_temp.make_user('central-staff', 'staff', 'Central Lost & Found');
    other_staff := pg_temp.make_user('scott-staff', 'staff', 'Scott Library circulation desk');

    -- An approved no-proof claim, so the claim carries a phone number.
    -- (The setting is -1 only while the claim is made, to get a hold that has
    -- already passed. See the same trick in 03_claims.sql.)
    insert into public.settings (key, value) values ('no_proof_hold_days', '7')
    on conflict (key) do update set value = excluded.value;
    item := pg_temp.make_item('Central Lost & Found', desk_staff);
    update public.settings set value = '-1' where key = 'no_proof_hold_days';
    msg := pg_temp.try(owner_user, format(
      $q$ select public.submit_claim(%L, 'blue lanyard', null, true, '416-555-0100', null, '{}') $q$, item));
    update public.settings set value = '7' where key = 'no_proof_hold_days';
    claim := (select id from public.claims where item_id = item and claimant_id = owner_user);
    msg := pg_temp.try(desk_staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim));
    if msg <> 'ok' then
      raise exception 'setup: the claim could not be approved: %', msg;
    end if;

    -- Requirement 35: a handover needs photo ID checked.
    msg := pg_temp.hand_over(desk_staff, claim, item, 'Central Lost & Found', false);
    report := report || pg_temp.line('35', 'a handover without photo ID checked fails',
      msg <> 'ok'
      and (select status from public.claims where id = claim) = 'approved'
      and (select status from public.items where id = item) = 'received');

    msg := pg_temp.hand_over(other_staff, claim, item, 'Scott Library circulation desk', true);
    report := report || pg_temp.line('35', 'staff at a different desk cannot record the handover',
      msg <> 'ok' and (select status from public.items where id = item) = 'received');

    msg := pg_temp.hand_over(desk_staff, claim, item, 'Central Lost & Found', true);
    report := report || pg_temp.line('35', 'a handover with photo ID checked is accepted', msg = 'ok');
    report := report || pg_temp.line('35', 'a handover sets the claim to collected',
      (select status from public.claims where id = claim) = 'collected');
    report := report || pg_temp.line('35', 'a handover sets the item to collected',
      (select status from public.items where id = item) = 'collected');

    -- Requirement 36: only a collected item can be reopened as contested.
    spare_item := pg_temp.make_item('Central Lost & Found', desk_staff);
    msg := pg_temp.try(desk_staff, format($q$ select public.reopen_contested(%L, 'owner came back') $q$, spare_item));
    report := report || pg_temp.line('36', 'an item that is not collected cannot be reopened',
      msg like '%collected%' and (select status from public.items where id = spare_item) = 'received');

    msg := pg_temp.try(owner_user, format($q$ select public.reopen_contested(%L, 'it is mine') $q$, item));
    report := report || pg_temp.line('36', 'a normal user cannot reopen a collected item',
      msg like '%collected%' and (select status from public.items where id = item) = 'collected');

    msg := pg_temp.try(desk_staff, format($q$ select public.reopen_contested(%L, '  ') $q$, item));
    report := report || pg_temp.line('36', 'reopening needs a reason',
      msg like '%reason%' and (select status from public.items where id = item) = 'collected');

    msg := pg_temp.try(desk_staff, format($q$ select public.reopen_contested(%L, 'second person has the receipt') $q$, item));
    report := report || pg_temp.line('36', 'staff at the desk can reopen a collected item',
      msg = 'ok' and (select status from public.items where id = item) = 'contested');
    report := report || pg_temp.line('36', 'the previous claim is closed as rejected, with the reason',
      (select status from public.claims where id = claim) = 'rejected'
      and (select rejection_reason from public.claims where id = claim) like 'Reopened as contested:%second person%');
    report := report || pg_temp.line('36', 'the previous claim keeps its contact details',
      (select contact_phone from public.claims where id = claim) = '416-555-0100');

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
