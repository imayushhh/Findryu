-- Sign-in is limited to @my.yorku.ca.
-- York's mail servers reject outside mail to @yorku.ca, so those addresses
-- cannot receive a sign-in link or any later notification.

create or replace function public.enforce_york_email()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  normalised text;
  domain text;
begin
  normalised := lower(btrim(new.email));
  domain := split_part(normalised, '@', 2);

  if normalised is null
    or normalised = ''
    or array_length(string_to_array(normalised, '@'), 1) <> 2
    or split_part(normalised, '@', 1) = ''
    or domain <> 'my.yorku.ca' then
    raise exception 'Only @my.yorku.ca email addresses can sign in'
      using errcode = 'check_violation';
  end if;

  new.email := normalised;
  return new;
end;
$$;
