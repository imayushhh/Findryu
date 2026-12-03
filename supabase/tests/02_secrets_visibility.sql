-- FindrYU rule tests 2 of 5: who can read an item's hidden detail (requirements 13 and 30).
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

-- ------------------------------------------------------------------ tests

create or replace function pg_temp.run_tests()
returns table (result text) language plpgsql as $$
declare
  report text[] := '{}';
  student uuid;
  desk_staff uuid;
  other_staff uuid;
  admin_user uuid;
  item uuid;
  msg text;
  secret_query text;
begin
  begin
    student := pg_temp.make_user('student');
    desk_staff := pg_temp.make_user('central-staff', 'staff', 'Central Lost & Found');
    other_staff := pg_temp.make_user('scott-staff', 'staff', 'Scott Library circulation desk');
    admin_user := pg_temp.make_user('admin', 'admin');

    -- The item is held at Central Lost & Found.
    item := pg_temp.make_item('Central Lost & Found', desk_staff, 'TEST: initials JM scratched inside');
    secret_query := format('select count(*) from public.item_secrets where item_id = %L', item);

    -- Requirement 13: a regular user never sees the hidden detail.
    msg := pg_temp.val(student, secret_query);
    report := report || pg_temp.line('13', 'a normal user cannot read item_secrets', msg = '0');

    msg := pg_temp.try(student, format($q$
      insert into public.item_secrets (item_id, hidden_detail, recorded_by) values (%L, 'forged', %L) $q$, item, student));
    report := report || pg_temp.line('13', 'a normal user cannot write item_secrets', msg like '%row-level security%');

    -- Requirement 30: only staff at the item's own desk (and admins) can read it.
    msg := pg_temp.val(desk_staff, format('select hidden_detail from public.item_secrets where item_id = %L', item));
    report := report || pg_temp.line('30', 'staff at the item''s desk can read the hidden detail',
      msg = 'TEST: initials JM scratched inside');

    msg := pg_temp.val(other_staff, secret_query);
    report := report || pg_temp.line('30', 'staff at another desk cannot read it', msg = '0');

    msg := pg_temp.val(admin_user, secret_query);
    report := report || pg_temp.line('30', 'an admin can read it at any desk', msg = '1');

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
