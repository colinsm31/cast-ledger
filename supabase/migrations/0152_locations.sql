-- =============================================================================
-- 0152_locations.sql — the shop's stores, and which one a register is in
-- (AceStock, Phase 6D)
--
-- Adds:
--   1. locations — the shop's stores. Every shop starts with one, "Main
--      store". A store can have its own address and sales tax rate; blank
--      means the shop's. Nobody can add a second store yet: that comes once
--      every feature keeps its records by store.
--   2. current_location_id() — the store a request comes from. A register
--      names its store in the x-acestock-location request header, as it names
--      its drawer (0109). With no header, or one naming a store that's closed
--      or gone, it's the only store in use; with several in use it refuses
--      rather than guess. The header says where a register is; it isn't a
--      permission.
--   3. location_tax_rate() and location_address().
--
-- Staff read stores. Re-runnable.
-- =============================================================================

-- 1. Stores ---------------------------------------------------------------------
create table if not exists locations (
  id                       uuid primary key default gen_random_uuid(),
  name                     text not null check (char_length(btrim(name)) between 1 and 50),
  address                  text check (char_length(address) <= 500),
  tax_rate                 numeric(6, 3) check (tax_rate >= 0 and tax_rate <= 100),
  uses_shop_reorder_points boolean not null default true,
  is_active                boolean not null default true,
  created_by               uuid default auth.uid() references profiles (id),
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now()
);
comment on table locations is 'The shop''s stores (0152)';
comment on column locations.address is 'Null = the shop''s address (settings.shop_address)';
comment on column locations.tax_rate is 'Sales tax percent here; null = the shop''s rate (settings.tax_rate)';
comment on column locations.uses_shop_reorder_points is
  'Whether a product''s own reorder point applies here when this store has none of its own for it';
create unique index if not exists uq_locations_name on locations (lower(btrim(name)));

drop trigger if exists trg_locations_updated_at on locations;
create trigger trg_locations_updated_at before update on locations
  for each row execute function set_updated_at();

alter table locations enable row level security;
drop policy if exists locations_staff_select on locations;
create policy locations_staff_select on locations for select to authenticated using (is_staff());
revoke all on locations from anon, authenticated;
grant select on locations to authenticated;

drop trigger if exists trg_enforce_staff_writer on locations;
create trigger trg_enforce_staff_writer before insert or update or delete on locations
  for each statement execute function enforce_staff_writer();

insert into locations (name)
select 'Main store' where not exists (select 1 from locations);

-- 2. The register's store ---------------------------------------------------------
-- A plain check on text; the default on every store's records runs it as the
-- signed-in user.
grant execute on function is_uuid(text) to authenticated;

-- The store in use that the request names, or null.
create or replace function requested_location_id()
returns uuid
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_value text;
  v_id    uuid;
begin
  v_value := nullif(current_setting('request.headers', true), '')::json ->> 'x-acestock-location';
  if v_value is null or not is_uuid(v_value) then
    return null;
  end if;
  select id into v_id from locations where id = v_value::uuid and is_active;
  return v_id;
end;
$$;
revoke all on function requested_location_id() from public, anon;
grant execute on function requested_location_id() to authenticated;

create or replace function current_location_id()
returns uuid
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_id  uuid := requested_location_id();
  v_ids uuid[];
begin
  if v_id is not null then
    return v_id;
  end if;
  select array_agg(id) into v_ids from (select id from locations where is_active limit 2) l;
  if cardinality(v_ids) = 1 then
    return v_ids[1];
  end if;
  raise exception 'Choose which store this register is in first'
    using errcode = '22023', hint = 'choose_store';
end;
$$;
revoke all on function current_location_id() from public, anon;
grant execute on function current_location_id() to authenticated;
comment on function current_location_id() is 'The store this request comes from; refuses when it can''t tell (0152)';

-- 3. What a store falls back to the shop for ------------------------------------------
create or replace function location_tax_rate(p_location_id uuid)
returns numeric
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce((select tax_rate from locations where id = p_location_id),
                  (select tax_rate from settings where id));
$$;
revoke all on function location_tax_rate(uuid) from public, anon;
grant execute on function location_tax_rate(uuid) to authenticated;

create or replace function location_address(p_location_id uuid)
returns text
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce((select nullif(btrim(address), '') from locations where id = p_location_id),
                  (select shop_address from settings where id));
$$;
revoke all on function location_address(uuid) from public, anon;
grant execute on function location_address(uuid) to authenticated;
