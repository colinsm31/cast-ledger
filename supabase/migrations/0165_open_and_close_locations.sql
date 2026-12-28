-- =============================================================================
-- 0165_open_and_close_locations.sql — adding, changing and closing stores
-- (AceStock, Phase 6D)
--
--   1. Admins add stores and change a store's name, address, tax rate and
--      whether products' own reorder points apply there.
--   2. set_location_active() opens or closes a store. A store closes only
--      once nothing is left there: stock, frames (demos included), demos out,
--      an open drawer, an open stock count, transfers, string jobs waiting or
--      ready, open purchase orders, held tickets. The last store in use can't
--      close. The checks run under a short lock on the tables that add to a
--      store, so nothing slips in while it closes.
--   3. Nothing new is recorded at a closed store (refuse_closed_location).
--   4. Review carry-over (0154, 0155):
--      - hold_ticket only re-holds this store's ticket, and staff can change
--        or delete only their store's held tickets.
--      - move_string_job locks the strings before the job, as a sale does,
--        and every move is recorded with who and when (string_job_moves).
--      - A job keeps strings it already holds when they've been retired, so a
--        waiting job can still move or have its tension changed.
--      - The job status page says "plus tax" whenever the store the customer
--        pays at could add it: payment is taxed where it's taken.
-- Re-runnable.
-- =============================================================================

-- 1. Adding and changing stores --------------------------------------------------------------
grant insert (name, address, tax_rate, uses_shop_reorder_points),
      update (name, address, tax_rate, uses_shop_reorder_points) on locations to authenticated;
drop policy if exists locations_admin_insert on locations;
create policy locations_admin_insert on locations for insert to authenticated
  with check (is_admin() and is_active);
drop policy if exists locations_admin_update on locations;
create policy locations_admin_update on locations for update to authenticated
  using (is_admin()) with check (is_admin());

-- 2. Closing a store -------------------------------------------------------------------------
-- "1 frame" / "3 frames". Internal.
create or replace function count_phrase(p_count bigint, p_one text, p_many text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select case when p_count = 1 then '1 ' || p_one else p_count || ' ' || p_many end;
$$;
revoke all on function count_phrase(bigint, text, text) from public, anon, authenticated;

-- What's still at a store, each as a phrase; empty when it can close. Internal.
create or replace function location_close_blockers(p_location_id uuid)
returns text[]
language sql
stable
set search_path = public, pg_temp
as $$
  select array_remove(array[
    (select count_phrase(count(*), 'product in stock', 'products in stock')
       from location_stock ls join products p on p.id = ls.product_id
      where ls.location_id = p_location_id and not p.is_serialized and ls.on_hand <> 0 having count(*) > 0),
    (select count_phrase(count(*), 'frame', 'frames') from product_units
      where location_id = p_location_id and status in ('in_stock', 'demo', 'assigned') having count(*) > 0),
    (select count_phrase(count(*), 'demo out', 'demos out') from demo_loans
      where location_id = p_location_id and back_at is null having count(*) > 0),
    (select count_phrase(count(*), 'open drawer', 'open drawers')
       from drawer_sessions s join drawers d on d.id = s.drawer_id
      where d.location_id = p_location_id and s.closed_at is null having count(*) > 0),
    (select 'an open stock count' from stock_counts
      where location_id = p_location_id and status = 'open' limit 1),
    (select count_phrase(count(*), 'transfer', 'transfers') from stock_transfers
      where p_location_id in (from_location_id, to_location_id) and status in ('draft', 'sent') having count(*) > 0),
    (select count_phrase(count(*), 'string job', 'string jobs') from string_jobs
      where location_id = p_location_id and status in ('entered', 'complete') having count(*) > 0),
    (select count_phrase(count(*), 'open purchase order', 'open purchase orders') from purchase_orders
      where location_id = p_location_id and status in ('draft', 'sent') having count(*) > 0),
    (select count_phrase(count(*), 'held ticket', 'held tickets') from held_tickets
      where location_id = p_location_id and expires_at > now() having count(*) > 0)
  ], null);
$$;
revoke all on function location_close_blockers(uuid) from public, anon, authenticated;

create or replace function set_location_active(p_location_id uuid, p_active boolean)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_store    locations%rowtype;
  v_blockers text[];
begin
  perform require_admin();
  if p_active is null then
    raise exception 'Say whether the store opens or closes' using errcode = '22023';
  end if;
  select * into v_store from locations where id = p_location_id for update;
  if not found then
    raise exception 'Unknown store %', p_location_id using errcode = '22023';
  end if;
  if v_store.is_active = p_active then
    return;
  end if;

  if not p_active then
    if not exists (select 1 from locations where is_active and id <> p_location_id) then
      raise exception '% is the only store in use, so it can''t close', v_store.name using errcode = '22023';
    end if;
    -- Wait for anything adding to a store to finish, and hold off new ones
    -- until this commits; they then find the store closed.
    lock table inventory_txns, product_units, demo_loans, drawer_sessions, stock_counts, stock_transfers,
               string_jobs, purchase_orders, held_tickets in share mode;
    v_blockers := location_close_blockers(p_location_id);
    if cardinality(v_blockers) > 0 then
      raise exception '% can''t close yet: %. Move, finish or cancel them first', v_store.name, array_to_string(v_blockers, ', ')
        using errcode = '22023';
    end if;
  end if;

  update locations set is_active = p_active where id = p_location_id;
end;
$$;
revoke all on function set_location_active(uuid, boolean) from public, anon;
grant execute on function set_location_active(uuid, boolean) to authenticated;
comment on function set_location_active(uuid, boolean) is
  'Open or close a store; a store closes only once nothing is left there (0165)';

-- 3. Nothing new at a closed store -----------------------------------------------------------
-- The trigger's arguments name the store columns to check. A row that keeps
-- its store on an update is left alone. Internal.
create or replace function refuse_closed_location()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_column text;
  v_id     uuid;
  v_name   text;
begin
  foreach v_column in array tg_argv loop
    v_id := (to_jsonb(new) ->> v_column)::uuid;
    continue when v_id is null
               or (tg_op = 'UPDATE' and v_id is not distinct from (to_jsonb(old) ->> v_column)::uuid);
    select name into v_name from locations where id = v_id and not is_active;
    if found then
      raise exception '% is closed, so nothing new can be recorded there', v_name using errcode = '22023';
    end if;
  end loop;
  return new;
end;
$$;
revoke all on function refuse_closed_location() from public, anon, authenticated;

do $$
declare
  v_table record;
begin
  for v_table in
    select * from (values
      ('inventory_txns', 'location_id'), ('product_units', 'location_id'), ('sales', 'location_id'),
      ('refunds', 'location_id'), ('demo_loans', 'location_id'), ('drawers', 'location_id'),
      ('stock_counts', 'location_id'), ('stock_transfers', 'from_location_id, to_location_id'),
      ('string_jobs', 'location_id'), ('purchase_orders', 'location_id'), ('held_tickets', 'location_id'),
      ('po_receipts', 'location_id'), ('gift_card_txns', 'location_id'), ('store_credit_txns', 'location_id')
    ) t (name, columns)
  loop
    execute format('drop trigger if exists trg_refuse_closed_location on %I', v_table.name);
    execute format('create trigger trg_refuse_closed_location before insert or update of %s on %I '
                   'for each row execute function refuse_closed_location(%s)',
                   v_table.columns, v_table.name,
                   (select string_agg(quote_literal(btrim(c)), ', ') from unnest(string_to_array(v_table.columns, ',')) c));
  end loop;
end;
$$;

-- 4. Review carry-over -------------------------------------------------------------------------
-- Held tickets stay with their store.

CREATE OR REPLACE FUNCTION public.hold_ticket(p_name text, p_customer_id uuid, p_ticket jsonb, p_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_hours   integer;
  v_id      uuid;
  v_expires timestamptz;
begin
  perform require_staff();
  if nullif(trim(p_name), '') is null then
    raise exception 'Give the held ticket a name';
  end if;
  if char_length(trim(p_name)) > 60 then
    raise exception 'A held ticket''s name can be at most 60 characters';
  end if;
  if jsonb_typeof(p_ticket->'lines') is distinct from 'array' or jsonb_array_length(p_ticket->'lines') = 0 then
    raise exception 'There''s nothing on the ticket to hold';
  end if;

  delete from held_tickets where expires_at <= now();
  select held_ticket_hours into v_hours from settings where id = true;
  v_expires := now() + make_interval(hours => coalesce(v_hours, 72));

  if p_id is not null then
    update held_tickets
       set name = trim(p_name), customer_id = p_customer_id, ticket = p_ticket, held_at = now(), expires_at = v_expires
     where id = p_id and location_id = current_location_id()
    returning id into v_id;
    if v_id is null then
      raise exception 'That held ticket was recalled at another register or has expired';
    end if;
    return v_id;
  end if;

  insert into held_tickets (name, customer_id, ticket, expires_at)
  values (trim(p_name), p_customer_id, p_ticket, v_expires)
  returning id into v_id;
  return v_id;
end;
$function$;

drop policy if exists held_tickets_staff_update on held_tickets;
create policy held_tickets_staff_update on held_tickets for update to authenticated
  using (is_staff() and location_id = current_location_id())
  with check (is_staff() and location_id = current_location_id());
drop policy if exists held_tickets_staff_delete on held_tickets;
create policy held_tickets_staff_delete on held_tickets for delete to authenticated
  using (is_staff() and location_id = current_location_id());

-- Who moved a job, from where to where, and when.
create table if not exists string_job_moves (
  id               uuid primary key default gen_random_uuid(),
  string_job_id    uuid not null references string_jobs (id) on delete cascade,
  from_location_id uuid not null references locations (id),
  to_location_id   uuid not null references locations (id),
  moved_by         uuid default auth.uid() references profiles (id),
  moved_at         timestamptz not null default now()
);
comment on table string_job_moves is 'Each move of a string job to another store (0165)';
create index if not exists idx_string_job_moves_job on string_job_moves (string_job_id, moved_at);
alter table string_job_moves enable row level security;
drop policy if exists string_job_moves_staff_select on string_job_moves;
create policy string_job_moves_staff_select on string_job_moves for select to authenticated using (is_staff());
revoke all on string_job_moves from anon, authenticated;
grant select on string_job_moves to authenticated;
drop trigger if exists trg_enforce_staff_writer on string_job_moves;
create trigger trg_enforce_staff_writer before insert or update or delete on string_job_moves
  for each statement execute function enforce_staff_writer();

create or replace function move_string_job(p_job_id uuid, p_location_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_job   string_jobs%rowtype;
  v_main  uuid;
  v_cross uuid;
begin
  perform require_staff();
  if not exists (select 1 from locations where id = p_location_id and is_active) then
    raise exception 'Choose a store that''s in use' using errcode = '22023';
  end if;
  select main_product_id, cross_product_id into v_main, v_cross from string_jobs where id = p_job_id;
  if not found then
    raise exception 'Unknown string job %', p_job_id;
  end if;
  -- Strings first, in id order, then the job, as a sale and completing a job
  -- take them, so neither waits on the other in a circle.
  perform 1 from products where id in (v_main, v_cross) order by id for no key update;
  select * into v_job from string_jobs where id = p_job_id for update;
  if (v_job.main_product_id, v_job.cross_product_id) is distinct from (v_main, v_cross) then
    raise exception 'The job''s strings changed while it was being moved; try again' using errcode = '40001';
  end if;
  if v_job.status <> 'entered' then
    raise exception 'Only a job that hasn''t been strung yet can move to another store (this one is %)', v_job.status
      using errcode = '22023';
  end if;
  if v_job.location_id = p_location_id then
    return;
  end if;
  update string_jobs set location_id = p_location_id where id = p_job_id;
  insert into string_job_moves (string_job_id, from_location_id, to_location_id)
  values (p_job_id, v_job.location_id, p_location_id);
end;
$$;
revoke all on function move_string_job(uuid, uuid) from public, anon;
grant execute on function move_string_job(uuid, uuid) to authenticated;

-- A job keeps a string it already holds, even once the string is retired.

CREATE OR REPLACE FUNCTION public.string_job_side(p_product_id uuid, p_job_id uuid, p_check_available boolean, p_side text, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(brand text, name text, specs jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_product   products%rowtype;
  v_category  text;
  v_label     text;
  v_missing   text;
  v_on_hand   numeric;
  v_committed integer;
  v_location  uuid;
begin
  perform require_staff();

  select p.* into v_product from products p where p.id = p_product_id for no key update;
  if not found then
    raise exception 'Unknown string %', p_product_id;
  end if;
  select c.name into v_category from categories c where c.id = v_product.category_id;
  v_label := trim(coalesce(v_product.brand || ' ', '') || v_product.name);

  if v_category is distinct from 'Strings' then
    raise exception 'The % (%) isn''t a string', p_side, v_label;
  end if;
  if not v_product.is_active
     and not exists (select 1 from string_jobs j where j.id = p_job_id and p_product_id in (j.main_product_id, j.cross_product_id)) then
    raise exception '% is no longer active, so it can''t be used for a string job', v_label;
  end if;

  -- Every string attribute (color, gauge, …) must be set on the catalog string.
  select string_agg(a.name, ', ' order by a.sort_order) into v_missing
    from attribute_defs a
    join categories c on c.id = a.category_id and c.name = 'Strings'
   where coalesce(v_product.attributes->>a.name, '') = '';
  if v_missing is not null then
    raise exception '% has no % set in the catalog', v_label, v_missing;
  end if;

  select coalesce(jsonb_object_agg(a.name, v_product.attributes->a.name), '{}'::jsonb) into specs
    from attribute_defs a
    join categories c on c.id = a.category_id and c.name = 'Strings';

  if p_check_available and coalesce((select block_oversell from settings where id), false) then
    v_location := coalesce(p_location_id, current_location_id());
    select coalesce(sum(t.qty), 0) into v_on_hand from inventory_txns t
     where t.product_id = p_product_id and t.location_id = v_location;
    select count(*) into v_committed
      from string_jobs j
     where j.status = 'entered'
       and j.location_id = v_location
       and j.id is distinct from p_job_id
       and (j.main_product_id = p_product_id or j.cross_product_id = p_product_id);
    if v_on_hand - v_committed < 1 then
      raise exception '% (%) has none available%', v_label,
        (select string_agg(value, ' ' order by key) from jsonb_each_text(specs)),
        -- Which store only matters once there's more than one.
        case when (select count(*) from locations where is_active) > 1
             then ' at ' || (select l.name from locations l where l.id = v_location) else '' end;
    end if;
  end if;

  brand := v_product.brand;
  name  := v_product.name;
  return next;
end;
$function$;

-- The status page: "plus tax" if the store the customer pays at could add it.

CREATE OR REPLACE FUNCTION public.job_status_for_link(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_job      string_jobs%rowtype;
  v_customer customers%rowtype;
  v_racket   customer_rackets%rowtype;
  v_settings settings%rowtype;
  v_closed   timestamptz;
  v_open     boolean;
  v_group_cut numeric;
  v_balance  numeric;
begin
  if p_token is null or p_token !~ '^[A-Za-z0-9_-]{22}$' then
    return null;
  end if;
  select * into v_settings from settings where id;
  if nullif(btrim(v_settings.status_link_base_url), '') is null then
    return null;
  end if;
  select * into v_job from string_jobs where status_token = p_token;
  if not found then
    return null;
  end if;
  v_closed := case v_job.status
                when 'delivered' then v_job.delivered_at
                -- Not updated_at: any later edit would keep the link alive (0139).
                when 'cancelled' then coalesce(v_job.cancelled_at, v_job.refunded_at, v_job.entered_at)
              end;
  if v_closed is not null and v_closed < now() - make_interval(days => v_settings.status_link_days) then
    return null;
  end if;
  select * into v_racket from customer_rackets where id = v_job.customer_racket_id;
  select * into v_customer from customers where id = v_racket.customer_id;
  v_open := v_job.status <> 'cancelled' and v_job.paid_sale_id is null;
  -- What's owed at the customer's best group labour price (0139), as the
  -- register would charge it.
  select max(greatest(0, coalesce(v_job.labor_price, 0) - g.stringing_labor_price)) into v_group_cut
    from customer_group_members m join customer_groups g on g.id = m.group_id
   where m.customer_id = v_customer.id and g.is_active and g.stringing_labor_price is not null;
  v_balance := case when v_open then greatest(0, coalesce(v_job.price, 0) - least(coalesce(v_job.price, 0), coalesce(v_group_cut, 0)))
                    else 0 end;

  return jsonb_build_object(
    'shop_name',     coalesce(nullif(btrim(v_settings.shop_name), ''), 'the shop'),
    'shop_address',  nullif(btrim(location_address(v_job.location_id)), ''),
    'time_zone',     v_settings.time_zone,
    'job_number',    'J' || v_job.job_number,
    'first_name',    v_customer.first_name,
    'racquet',       coalesce(nullif(btrim(concat_ws(' ', v_racket.brand, v_racket.model)), ''), 'Racquet'),
    'status',        v_job.status,
    'is_rush',       v_job.is_rush,
    'promised_at',   v_job.promised_at,
    'entered_at',    v_job.entered_at,
    'completed_at',  v_job.completed_at,
    'delivered_at',  v_job.delivered_at,
    'mains',         jsonb_build_object(
                       'string',            nullif(btrim(concat_ws(' ', v_job.main_brand, v_job.main_string)), ''),
                       'tension',           v_job.main_tension,
                       'customer_supplied', v_job.main_customer_supplied),
    'crosses',       jsonb_build_object(
                       'string',            nullif(btrim(concat_ws(' ', v_job.cross_brand, v_job.cross_string)), ''),
                       'tension',           v_job.cross_tension,
                       'customer_supplied', v_job.cross_customer_supplied),
    'price',         v_job.price,
    'paid',          v_job.paid_sale_id is not null,
    'refunded',      v_job.refunded_at is not null,
    'balance_due',   v_balance,
    'plus_tax',      v_open and v_balance > 0 and coalesce(v_settings.tax_stringing, false)
                       -- Taxed at the store where it's paid, which can be any (0165).
                       and exists (select 1 from locations l where l.is_active and location_tax_rate(l.id) > 0)
                       and not coalesce(v_customer.tax_exempt, false))
    || case when (select count(*) from locations where is_active) > 1
            then jsonb_build_object('store_name', (select name from locations where id = v_job.location_id))
            else '{}'::jsonb end;
end;
$function$;
