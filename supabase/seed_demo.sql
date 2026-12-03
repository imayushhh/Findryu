-- Demo data for FindrYU: 8 Keele items to click through during a presentation.
-- Every description starts with "DEMO:" so reset_demo.sql can find and remove them.
--
-- Before you run this:
--   1. Sign in once with the staff account you will demo with, and make that
--      account staff (or admin) on the Admin, People page.
--   2. Put its email below, then run the whole file in the Supabase SQL Editor.
--
-- What you get: 7 items already received at three desks (Central Lost & Found,
-- Scott Library, Steacie Library), each with a hidden detail, and 1 item that is
-- reported and waiting at your own desk, so you can demo "mark as received".
-- One of the 8 is a YU-card, which shows the "send to YU Card Office" banner.
--
-- Photos: the rows point at files that do not exist in the item-photos bucket
-- (demo/<item id>.jpg), so the photo area stays empty. To show real photos,
-- upload an image under that exact name in Storage, item-photos.
-- Staff only see items at their own desk. Sign in as an admin to see all three.
-- Running it twice is refused. Run reset_demo.sql first.

do $$
declare
  staff_email text := 'staff@my.yorku.ca';

  staff_profile public.profiles;
  waiting_desk text;
  demo record;
  new_id uuid;
  inserted integer;
begin
  if staff_email = 'staff@my.yorku.ca' then
    raise exception 'Replace staff@my.yorku.ca with the email of your staff account';
  end if;

  select * into staff_profile
  from public.profiles
  where email = lower(staff_email) and role in ('staff', 'admin');

  if not found then
    raise exception 'No staff or admin account for %. Sign in with it first, make it staff, then run this again.', staff_email;
  end if;

  if exists (select 1 from public.items where description like 'DEMO:%') then
    raise exception 'Demo items already exist. Run reset_demo.sql first.';
  end if;

  -- The waiting item goes to the staff member's own desk. Admins have none, so Central.
  select coalesce((select name from public.locations where id = staff_profile.location_id), 'Central Lost & Found')
  into waiting_desk;

  for demo in
    select * from (values
      ('Phone', 'Vari Hall', 'Central Lost & Found',
        'DEMO: Black iPhone 14 in a red case with a cracked corner',
        'The lock screen is a photo of a golden retriever', 1),
      ('Laptop or tablet', 'Steacie Science and Engineering Library', 'Steacie Science and Engineering Library circulation desk',
        'DEMO: Silver 14-inch laptop with a Toronto Raptors sticker on the lid',
        'The serial number on the bottom ends in 4K9X', 2),
      ('Keys', 'Ross Building', 'Central Lost & Found',
        'DEMO: Three keys on a blue York University lanyard',
        'The smallest key has a green rubber cap', 3),
      ('Wallet or purse', 'Scott Library', 'Scott Library circulation desk',
        'DEMO: Brown leather wallet with no cash inside',
        'A Tim Hortons gift card is tucked behind the bus pass', 1),
      ('YU-card', 'Student Centre', 'Central Lost & Found',
        'DEMO: YU-card found on the floor near the Student Centre food court',
        'The card is in an orange plastic sleeve', 2),
      ('Bag or backpack', 'Lassonde Building', waiting_desk,
        'DEMO: Navy backpack with a laptop charger and a water bottle inside',
        null, 0),
      ('Water bottle', 'Tait McKenzie Centre', 'Central Lost & Found',
        'DEMO: Green insulated water bottle with a dent near the base',
        'A first name is written in marker under the lid', 4),
      ('Headphones or earbuds', 'Scott Library', 'Scott Library circulation desk',
        'DEMO: Black over-ear headphones in a grey travel case',
        'The left ear cup has a small white star sticker', 2)
    ) as t(category, building, desk, description, hidden_detail, days_ago)
  loop
    new_id := gen_random_uuid();

    -- Every item starts as reported. Only the app (a signed-in staff member)
    -- may insert one that is already received, so received items are moved up below.
    insert into public.items (
      id, category_id, description, building_id, found_at,
      reported_by, logged_by_staff, intended_location_id, status
    )
    select
      new_id, c.id, demo.description, b.id, now() - make_interval(days => demo.days_ago),
      case when demo.hidden_detail is null then staff_profile.id end,
      case when demo.hidden_detail is not null then staff_profile.id end,
      l.id, 'reported'
    from public.categories c, public.buildings b, public.locations l
    where c.name = demo.category and b.name = demo.building and l.name = demo.desk;

    get diagnostics inserted = row_count;
    if inserted = 0 then
      raise exception 'Seed data missing for "%": check the category, building and desk names (migration 006).', demo.description;
    end if;

    insert into public.item_photos (item_id, storage_path)
    values (new_id, 'demo/' || new_id || '.jpg');

    if demo.hidden_detail is not null then
      insert into public.item_secrets (item_id, hidden_detail, recorded_by)
      values (new_id, demo.hidden_detail, staff_profile.id);

      update public.items
      set status = 'received', current_location_id = intended_location_id
      where id = new_id;
    end if;
  end loop;
end;
$$;

-- What was created.
select i.ref_code, i.status, l.name as desk, c.name as category, i.description
from public.items i
join public.locations l on l.id = coalesce(i.current_location_id, i.intended_location_id)
join public.categories c on c.id = i.category_id
where i.description like 'DEMO:%'
order by i.ref_code;
