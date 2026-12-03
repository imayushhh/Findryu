-- FindrYU rule tests 3 of 5: claims (requirements 27, 31, 32 and 33).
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

-- Claims go through the same function the app calls, as the claimant.
-- With proof: a short note. Without proof: a phone number, which starts the hold.
create or replace function pg_temp.claim_with_proof(claimant uuid, item uuid)
returns text language sql as $$
  select pg_temp.try(claimant, format(
    $q$ select public.submit_claim(%L, 'a silver key ring', 'photo of the receipt', false, null, null, '{}') $q$, item));
$$;

create or replace function pg_temp.claim_without_proof(claimant uuid, item uuid)
returns text language sql as $$
  select pg_temp.try(claimant, format(
    $q$ select public.submit_claim(%L, 'blue lanyard', null, true, '416-555-0100', null, '{}') $q$, item));
$$;

-- ------------------------------------------------------------------ tests

create or replace function pg_temp.run_tests()
returns table (result text) language plpgsql as $$
declare
  report text[] := '{}';
  user_1 uuid;
  user_2 uuid;
  user_3 uuid;
  user_4 uuid;
  desk_staff uuid;
  other_staff uuid;
  item_1 uuid;
  item_2 uuid;
  item_3 uuid;
  claim_1 uuid;
  claim_2 uuid;
  claim_3 uuid;
  claim_4 uuid;
  msg text;
begin
  begin
    user_1 := pg_temp.make_user('claimant-1');
    user_2 := pg_temp.make_user('claimant-2');
    user_3 := pg_temp.make_user('claimant-3');
    user_4 := pg_temp.make_user('claimant-4');
    desk_staff := pg_temp.make_user('central-staff', 'staff', 'Central Lost & Found');
    other_staff := pg_temp.make_user('scott-staff', 'staff', 'Scott Library circulation desk');

    -- A known hold length, so the checks do not depend on what an admin set.
    insert into public.settings (key, value) values ('no_proof_hold_days', '7')
    on conflict (key) do update set value = excluded.value;

    -- Requirement 27: one claim per person per item.
    item_1 := pg_temp.make_item('Central Lost & Found', desk_staff);
    msg := pg_temp.claim_with_proof(user_1, item_1);
    report := report || pg_temp.line('27', 'a first claim on an item is accepted', msg = 'ok');

    msg := pg_temp.claim_with_proof(user_1, item_1);
    report := report || pg_temp.line('27', 'a second claim by the same user on the same item fails',
      msg like '%claims_one_per_claimant%');

    msg := pg_temp.claim_with_proof(user_2, item_1);
    report := report || pg_temp.line('27', 'a different user can still claim that item', msg = 'ok');

    claim_1 := (select id from public.claims where item_id = item_1 and claimant_id = user_1);
    claim_2 := (select id from public.claims where item_id = item_1 and claimant_id = user_2);

    -- Requirement 31: only staff decide a claim. An update that RLS hides changes
    -- no rows and raises no error, so these checks look at the status afterwards.
    msg := pg_temp.try(user_1, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim_1));
    report := report || pg_temp.line('31', 'a normal user cannot approve their own claim',
      (select status from public.claims where id = claim_1) = 'pending');

    msg := pg_temp.try(user_2, format(
      $q$ update public.claims set status = 'rejected', rejection_reason = 'not yours' where id = %L $q$, claim_1));
    report := report || pg_temp.line('31', 'a normal user cannot reject another person''s claim',
      (select status from public.claims where id = claim_1) = 'pending');

    msg := pg_temp.try(other_staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim_1));
    report := report || pg_temp.line('31', 'staff at another desk cannot approve the claim',
      (select status from public.claims where id = claim_1) = 'pending');

    msg := pg_temp.try(desk_staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim_1));
    report := report || pg_temp.line('31', 'staff at the item''s desk can approve a proof claim',
      msg = 'ok' and (select status from public.claims where id = claim_1) = 'approved');

    -- Requirement 32: a rejection needs a reason.
    msg := pg_temp.try(desk_staff, format($q$ update public.claims set status = 'rejected' where id = %L $q$, claim_2));
    report := report || pg_temp.line('32', 'rejecting a claim without a reason fails',
      msg like '%reason%' and (select status from public.claims where id = claim_2) = 'pending');

    msg := pg_temp.try(desk_staff, format(
      $q$ update public.claims set status = 'rejected', rejection_reason = '   ' where id = %L $q$, claim_2));
    report := report || pg_temp.line('32', 'a blank reason is refused too',
      msg like '%reason%' and (select status from public.claims where id = claim_2) = 'pending');

    msg := pg_temp.try(desk_staff, format(
      $q$ update public.claims set status = 'rejected', rejection_reason = 'Hidden detail did not match' where id = %L $q$, claim_2));
    report := report || pg_temp.line('32', 'rejecting with a reason works',
      msg = 'ok' and (select status from public.claims where id = claim_2) = 'rejected');

    -- Requirement 33: a no-proof claim waits out the hold before it can be approved.
    item_2 := pg_temp.make_item('Central Lost & Found', desk_staff);
    msg := pg_temp.claim_without_proof(user_3, item_2);
    claim_3 := (select id from public.claims where item_id = item_2 and claimant_id = user_3);
    report := report || pg_temp.line('33', 'a no-proof claim starts on hold for the hold period',
      msg = 'ok'
      and (select status from public.claims where id = claim_3) = 'on_hold'
      and (select hold_until from public.claims where id = claim_3) > now() + interval '6 days');

    msg := pg_temp.try(desk_staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim_3));
    report := report || pg_temp.line('33', 'approving a no-proof claim during the hold fails',
      msg like '%on hold until%' and (select status from public.claims where id = claim_3) = 'on_hold');

    -- hold_until cannot be edited, and a test cannot wait 7 days. So this claim is
    -- made while the setting is -1, which puts hold_until in the past. The setting
    -- goes back to 7 before the approval, so the hold rule itself is still active.
    update public.settings set value = '-1' where key = 'no_proof_hold_days';
    item_3 := pg_temp.make_item('Central Lost & Found', desk_staff);
    msg := pg_temp.claim_without_proof(user_4, item_3);
    claim_4 := (select id from public.claims where item_id = item_3 and claimant_id = user_4);
    update public.settings set value = '7' where key = 'no_proof_hold_days';

    msg := pg_temp.try(desk_staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim_4));
    report := report || pg_temp.line('33', 'a no-proof claim can be approved once hold_until has passed',
      msg = 'ok'
      and (select hold_until from public.claims where id = claim_4) < now()
      and (select status from public.claims where id = claim_4) = 'approved');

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
