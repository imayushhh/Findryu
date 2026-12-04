-- Removes the demo items made by seed_demo.sql, and everything attached to them,
-- so the next demo starts clean. Run it in the Supabase SQL Editor.
--
-- It deletes the demo items, plus their claims, claim proofs, handovers,
-- transfers, photos, secrets and lost-report alerts. A demo item is either
-- one whose description starts with "DEMO:" (made by seed_demo.sql), or one of
-- the five items already on the live project that had the prefix removed
-- so they look real (ref codes FYU-000038 to FYU-000042).
-- Accounts, lost reports and every other item are not touched.
-- audit_log is never touched: it is append-only, so the demo history stays there.
--
-- Files that people uploaded during the demo (item photos, claim proofs) are
-- not in the database. Delete them in Storage, buckets item-photos and claim-proofs.

do $$
declare
  demo_items uuid[];
begin
  select coalesce(array_agg(id), '{}') into demo_items
  from public.items
  where description like 'DEMO:%'
     or ref_code in ('FYU-000038', 'FYU-000039', 'FYU-000040', 'FYU-000041', 'FYU-000042');

  -- Children first. A handover blocks deleting its claim, and a claim blocks its item.
  delete from public.handovers where item_id = any (demo_items);
  delete from public.claim_proofs
  where claim_id in (select id from public.claims where item_id = any (demo_items));
  delete from public.claims where item_id = any (demo_items);
  delete from public.item_transfers where item_id = any (demo_items);
  delete from public.lost_report_alerts where item_id = any (demo_items);
  delete from public.item_secrets where item_id = any (demo_items);
  delete from public.item_photos where item_id = any (demo_items);
  delete from public.items where id = any (demo_items);
end;
$$;

-- Should say 0.
select count(*) as demo_items_left from public.items
where description like 'DEMO:%'
   or ref_code in ('FYU-000038', 'FYU-000039', 'FYU-000040', 'FYU-000041', 'FYU-000042');
