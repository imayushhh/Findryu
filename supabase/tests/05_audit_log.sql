-- FindrYU rule tests 5 of 5: the audit log (requirement 42).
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

-- Runs one query as a user and returns its first value as text.
create or replace function pg_temp.val(uid uuid, q text)
returns text language plpgsql as $$
declare result text;
begin
  if uid is not null then perform pg_temp.become(uid); end if;
  begin
    execute q into result;
  exception when others then
    result := 'ERROR: ' || sqlerrm;
  end;
  execute 'reset role';
  perform set_config('request.jwt.claims', '', true);
  return result;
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

-- ------------------------------------------------------------------ tests

create or replace function pg_temp.run_tests()
returns table (result text) language plpgsql as $$
declare
  report text[] := '{}';
  keys uuid := (select id from public.categories where name = 'Keys');
  hall uuid := (select id from public.buildings where name = 'Vari Hall');
  central uuid := (select id from public.locations where name = 'Central Lost & Found');
  owner_user uuid;
  desk_staff uuid;
  item uuid;
  claim uuid;
  msg text;
begin
  begin
    owner_user := pg_temp.make_user('owner');
    desk_staff := pg_temp.make_user('central-staff', 'staff', 'Central Lost & Found');

    -- Real actions, in the order the app does them, each as the right person.
    -- 1. Staff log a walk-in item (the app's own function, so the item starts as received).
    item := pg_temp.val(desk_staff, format(
      $q$ select public.log_walk_in_item(%L, 'TEST: keys on a blue lanyard', %L, now(), %L, 'test/audit.jpg', 'TEST hidden detail')::text $q$,
      keys, hall, central))::uuid;

    -- 2. A student claims it. 3. Staff approve. 4. Staff hand it over.
    msg := pg_temp.try(owner_user, format(
      $q$ select public.submit_claim(%L, 'a silver key ring', 'photo of the receipt', false, null, null, '{}') $q$, item));
    claim := (select id from public.claims where item_id = item and claimant_id = owner_user);
    msg := pg_temp.try(desk_staff, format($q$ update public.claims set status = 'approved' where id = %L $q$, claim));
    msg := pg_temp.try(desk_staff, format(
      $q$ insert into public.handovers (claim_id, item_id, staff_id, location_id, photo_id_checked)
          values (%L, %L, %L, %L, true) $q$, claim, item, desk_staff, central));

    -- Requirement 42: every status change leaves a row, with who did it.
    report := report || pg_temp.line('42', 'logging an item writes an audit row (created as received, by staff)',
      (select count(*) from public.audit_log
        where entity_type = 'item' and entity_id = item and action = 'insert'
          and new_status = 'received' and actor_id = desk_staff) = 1);

    report := report || pg_temp.line('42', 'submitting a claim writes an audit row (by the claimant)',
      (select count(*) from public.audit_log
        where entity_type = 'claim' and entity_id = claim and action = 'insert'
          and new_status = 'pending' and actor_id = owner_user) = 1);

    report := report || pg_temp.line('42', 'approving a claim writes an audit row (pending to approved, by staff)',
      (select count(*) from public.audit_log
        where entity_type = 'claim' and entity_id = claim and action = 'status_change'
          and old_status = 'pending' and new_status = 'approved' and actor_id = desk_staff) = 1);

    report := report || pg_temp.line('42', 'a handover writes audit rows for the item and the claim (to collected)',
      (select count(*) from public.audit_log
        where entity_id = item and entity_type = 'item' and old_status = 'received' and new_status = 'collected') = 1
      and (select count(*) from public.audit_log
        where entity_id = claim and entity_type = 'claim' and old_status = 'approved' and new_status = 'collected') = 1);

    -- Requirement 42: nobody can edit or remove a row, not even the SQL Editor role.
    msg := pg_temp.try(null, format($q$ update public.audit_log set action = 'edited' where entity_id = %L $q$, item));
    report := report || pg_temp.line('42', 'an audit row cannot be updated, even by the SQL Editor role',
      msg like '%append-only%'
      and (select count(*) from public.audit_log where entity_id = item and action = 'edited') = 0);

    msg := pg_temp.try(null, format($q$ delete from public.audit_log where entity_id = %L $q$, item));
    report := report || pg_temp.line('42', 'an audit row cannot be deleted, even by the SQL Editor role',
      msg like '%append-only%'
      and (select count(*) from public.audit_log where entity_id = item) > 0);

    msg := pg_temp.try(desk_staff, format($q$ update public.audit_log set action = 'edited' where entity_id = %L $q$, item));
    report := report || pg_temp.line('42', 'staff cannot update the audit log',
      msg <> 'ok' and (select count(*) from public.audit_log where entity_id = item and action = 'edited') = 0);

    msg := pg_temp.try(desk_staff, format($q$ delete from public.audit_log where entity_id = %L $q$, item));
    report := report || pg_temp.line('42', 'staff cannot delete from the audit log',
      msg <> 'ok' and (select count(*) from public.audit_log where entity_id = item) > 0);

    msg := pg_temp.val(owner_user, 'select count(*) from public.audit_log');
    report := report || pg_temp.line('42', 'a normal user cannot read the audit log', msg = '0');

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
