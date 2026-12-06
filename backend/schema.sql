-- Air box backend: accounts, boxes and readings.
-- Paste this whole file into the Supabase SQL editor and run it once.
-- Safe to run again: it only creates what is missing and replaces the functions.

create table if not exists public.devices (
  id          uuid primary key default gen_random_uuid(),
  name        text not null default 'Air box',
  owner       uuid references auth.users (id) on delete set null,   -- null until a customer links the box
  claim_code  text not null unique,                                  -- printed on the box, typed in once to link it
  key_hash    text not null,                                         -- SHA-256 of the secret the box sends
  created_at  timestamptz not null default now(),
  last_seen   timestamptz
);

create table if not exists public.readings (
  device_id   uuid not null references public.devices (id) on delete cascade,
  t           timestamptz not null,
  pm1 real, pm2_5 real, pm4 real, pm10 real,
  humidity real, temperature real, voc_index real, nox_index real, co2 real, hcho real,
  primary key (device_id, t)
);

-- Row-level security: a signed-in user sees only boxes linked to their account, and only those boxes' readings.
alter table public.devices  enable row level security;
alter table public.readings enable row level security;

revoke all on public.devices, public.readings from anon, authenticated;
grant select (id, name, owner, created_at, last_seen) on public.devices to authenticated;
grant update (name) on public.devices to authenticated;
grant select on public.readings to authenticated;

drop policy if exists "own boxes" on public.devices;
create policy "own boxes" on public.devices for select to authenticated
  using (owner = (select auth.uid()));
drop policy if exists "rename own boxes" on public.devices;
create policy "rename own boxes" on public.devices for update to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
drop policy if exists "readings of own boxes" on public.readings;
create policy "readings of own boxes" on public.readings for select to authenticated
  using (exists (select 1 from public.devices d where d.id = device_id and d.owner = (select auth.uid())));

-- Called by the box. It proves who it is with its device id and secret key; nothing else can write readings.
create or replace function public.ingest(p_device uuid, p_key text, p_rows jsonb)
returns integer language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if not exists (select 1 from public.devices d
                 where d.id = p_device and d.key_hash = encode(sha256(convert_to(p_key, 'UTF8')), 'hex')) then
    raise exception 'unknown box or wrong key' using errcode = '28000';
  end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 500 then
    raise exception 'send an array of at most 500 readings' using errcode = '22023';
  end if;
  insert into public.readings (device_id, t, pm1, pm2_5, pm4, pm10, humidity, temperature, voc_index, nox_index, co2, hcho)
  select p_device, to_timestamp(x.t), x.pm1, x.pm2_5, x.pm4, x.pm10, x.humidity, x.temperature, x.voc_index, x.nox_index, x.co2, x.hcho
  from jsonb_to_recordset(p_rows) as x(t bigint, pm1 real, pm2_5 real, pm4 real, pm10 real, humidity real,
                                       temperature real, voc_index real, nox_index real, co2 real, hcho real)
  where x.t between 1700000000 and extract(epoch from now())::bigint + 600     -- ignore readings with a broken clock
  on conflict (device_id, t) do nothing;
  get diagnostics n = row_count;
  update public.devices set last_seen = now() where id = p_device;
  return n;
end $$;

-- Called by a signed-in user to link a box to their account with the code printed on it.
create or replace function public.claim_device(p_code text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if (select auth.uid()) is null then
    raise exception 'sign in first' using errcode = '28000';
  end if;
  update public.devices set owner = (select auth.uid())
  where claim_code = upper(regexp_replace(p_code, '[^A-Za-z0-9]', '', 'g')) and owner is null
  returning id into v_id;
  if v_id is null then
    raise exception 'That code was not found, or the box is already linked to an account.' using errcode = 'P0002';
  end if;
  return v_id;
end $$;

-- Called by the dashboard. Row-level security applies, so it only returns the caller's own boxes.
-- Returns one JSON array of [epoch_seconds, pm1, pm2_5, pm4, pm10, humidity, temperature, voc_index, nox_index, co2, hcho].
-- p_step <= 60 gives every reading; larger steps give the median of each p_step-second bucket.
create or replace function public.get_readings(p_device uuid, p_from timestamptz, p_to timestamptz, p_step integer default 60)
returns jsonb language sql stable security invoker set search_path = '' as $$
  with lim as (
    select greatest(p_from, p_to - interval '32 days') as f, p_to as t,
           greatest(coalesce(p_step, 60), 60, ceil(extract(epoch from (p_to - greatest(p_from, p_to - interval '32 days'))) / 5000)::int) as step
  ), raw as (
    select r.* from public.readings r, lim where r.device_id = p_device and r.t >= lim.f and r.t <= lim.t
  ), b as (
    select floor(extract(epoch from raw.t) / lim.step) * lim.step + case when lim.step > 60 then lim.step / 2 else 0 end as e,
      percentile_cont(0.5) within group (order by pm1) as pm1, percentile_cont(0.5) within group (order by pm2_5) as pm2_5,
      percentile_cont(0.5) within group (order by pm4) as pm4, percentile_cont(0.5) within group (order by pm10) as pm10,
      percentile_cont(0.5) within group (order by humidity) as humidity, percentile_cont(0.5) within group (order by temperature) as temperature,
      percentile_cont(0.5) within group (order by voc_index) as voc_index, percentile_cont(0.5) within group (order by nox_index) as nox_index,
      percentile_cont(0.5) within group (order by co2) as co2, percentile_cont(0.5) within group (order by hcho) as hcho
    from raw, lim group by 1
  )
  select coalesce(jsonb_agg(jsonb_build_array(e, round(pm1::numeric, 1), round(pm2_5::numeric, 1), round(pm4::numeric, 1), round(pm10::numeric, 1),
           round(humidity::numeric, 1), round(temperature::numeric, 2), round(voc_index::numeric, 0), round(nox_index::numeric, 0),
           round(co2::numeric, 0), round(hcho::numeric, 1)) order by e), '[]'::jsonb)
  from b
$$;

-- For you only (run it in the SQL editor): creates a new box and shows its id, secret key and claim code ONCE.
-- Put the id and key into that box's firmware; give the claim code to the customer.
create or replace function public.register_device(p_name text default 'Air box')
returns table (device_id uuid, device_key text, claim_code text)
language plpgsql security definer set search_path = '' as $$
declare
  v_key  text := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  v_raw  bytea := uuid_send(gen_random_uuid());
  v_abc  constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';   -- no I, O, 0 or 1, so codes are easy to read
  v_code text := '';
  i int;
begin
  foreach i in array array[0, 1, 2, 3, 4, 5, 10, 11] loop     -- the fully random bytes of a v4 UUID
    v_code := v_code || substr(v_abc, 1 + get_byte(v_raw, i) % 32, 1);
  end loop;
  return query
    insert into public.devices as d (name, claim_code, key_hash)
    values (p_name, v_code, encode(sha256(convert_to(v_key, 'UTF8')), 'hex'))
    returning d.id, v_key, d.claim_code;
end $$;

revoke all on function public.ingest(uuid, text, jsonb), public.claim_device(text),
  public.get_readings(uuid, timestamptz, timestamptz, integer), public.register_device(text) from public, anon, authenticated;
grant execute on function public.ingest(uuid, text, jsonb) to anon, authenticated;
grant execute on function public.claim_device(text) to authenticated;
grant execute on function public.get_readings(uuid, timestamptz, timestamptz, integer) to authenticated;
