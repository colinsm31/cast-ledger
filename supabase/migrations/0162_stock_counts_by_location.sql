-- =============================================================================
-- 0162_stock_counts_by_location.sql — counting each store's stock (AceStock, Phase 6D)
--
--   1. One open count per store: the unique index moves to location_id. A
--      count is started at this register's store and lists that store's
--      products. Scanning or typing quantities into another store's count is
--      refused; posting and cancelling (admins) work from any register.
--   2. Expected numbers are the count's store's: stock_on_hand_at takes a store
--      (the old two-argument one is dropped), and stock_count_frames lists only
--      that store's frames as expected. A frame seen here that's recorded at
--      another store is "other_store": it counts as found, and posting moves it
--      here. A frame seen here that's on its way in a transfer is "in_transit":
--      it isn't counted or moved; the transfer is received first.
--   3. Count posts take turns (one advisory lock), so two stores posting at
--      once can't lose a frame one found and the other missed. Sales don't
--      wait for it.
-- Re-runnable.
-- =============================================================================

-- 1. One open count per store ---------------------------------------------------------------
drop index if exists uq_stock_counts_one_open;
create unique index if not exists uq_stock_counts_one_open_per_location
  on stock_counts (location_id) where status = 'open';

-- 2. On hand at a store at a moment ---------------------------------------------------------
drop function if exists stock_on_hand_at(uuid, timestamptz);
create or replace function stock_on_hand_at(p_product_id uuid, p_at timestamptz, p_location_id uuid)
returns numeric
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(sum(t.qty), 0) - coalesce(sum(t.qty) filter (where t.created_at > p_at), 0)
    from inventory_txns t
   where t.product_id = p_product_id and t.location_id = p_location_id;
$$;
comment on function stock_on_hand_at(uuid, timestamptz, uuid) is
  'Internal: how many of a counted product a store had at a moment (0162)';
revoke all on function stock_on_hand_at(uuid, timestamptz, uuid) from public, anon, authenticated;

-- The frames a count expects or saw (restated from 0133). Expected: the
-- count's store's frames. Seen here but recorded at another store:
-- other_store. Seen here but on the way in a transfer: in_transit.
create or replace view stock_count_frames with (security_invoker = true) as
  select l.stock_count_id,
         u.id as product_unit_id,
         u.product_id,
         u.barcode,
         u.status,
         u.created_at,
         s.product_unit_id is not null as seen,
         s.seen_at,
         case
           when c.status <> 'open' then
             case
               when s.product_unit_id is not null and u.status = 'in_stock' then 'found'
               when s.product_unit_id is not null then 'check'
               else 'missing'
             end
           when s.product_unit_id is not null and u.status = 'in_stock' and u.location_id = c.location_id then 'found'
           when s.product_unit_id is not null and u.status = 'in_stock' then 'other_store'
           when s.product_unit_id is not null and u.status = 'in_transit' then 'in_transit'
           when s.product_unit_id is not null and u.status = 'retired'
                and (select h.stock_count_id from unit_status_changes h
                      where h.product_unit_id = u.id and h.to_status = 'retired'
                      order by h.changed_at desc limit 1) is not null then 'back_in_stock'
           when s.product_unit_id is not null then 'check'
           when u.created_at > c.started_at
                or exists (select 1 from unit_status_changes h
                            where h.product_unit_id = u.id and h.to_status = 'in_stock'
                              and h.changed_at > c.started_at) then 'new'
           when exists (select 1 from held_tickets t
                          cross join lateral jsonb_array_elements(t.ticket -> 'lines') x(value)
                         where t.expires_at > now() and (x.value ->> 'productUnitId') = u.id::text) then 'held'
           when not l.in_area
                or not exists (select 1 from stock_count_units s2
                                 join product_units u2 on u2.id = s2.product_unit_id
                                where s2.stock_count_id = l.stock_count_id and u2.product_id = l.product_id) then 'uncounted'
           else 'missing'
         end as outcome,
         u.location_id
    from stock_count_lines l
    join stock_counts c on c.id = l.stock_count_id
    join products p on p.id = l.product_id and p.is_serialized
    join product_units u on u.product_id = l.product_id
    left join stock_count_units s on s.stock_count_id = l.stock_count_id and s.product_unit_id = u.id
   where (   (c.status = 'open' and u.status = 'in_stock' and u.location_id = c.location_id)
          or s.product_unit_id is not null
          or (c.status = 'posted'
              and exists (select 1 from unit_status_changes h
                           where h.product_unit_id = u.id and h.stock_count_id = c.id and h.to_status = 'retired')))
     and (c.status <> 'open' or s.product_unit_id is not null or u.barcode is null or auth.uid() is null or is_admin());

-- 3. Counting at the count's store ------------------------------------------------------------

-- Locks an open count for counting into it, at its own store (0162). Internal.
CREATE OR REPLACE FUNCTION public.lock_open_stock_count(p_count_id uuid)
 RETURNS stock_counts
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_count stock_counts%rowtype;
begin
  select * into v_count from stock_counts where id = p_count_id for share;
  if not found then
    raise exception 'Stock count not found' using errcode = 'P0002';
  end if;
  if v_count.status <> 'open' then
    raise exception 'SC-% is %; nothing more can be counted in it', v_count.number, v_count.status
      using errcode = '55000';
  end if;
  if v_count.location_id <> current_location_id() then
    raise exception 'SC-% is counting %; switch to that store to count in it', v_count.number,
      (select name from locations where id = v_count.location_id) using errcode = '22023';
  end if;
  return v_count;
end;
$function$;
revoke all on function lock_open_stock_count(uuid) from public, anon, authenticated;

-- A count is started at this register's store, over that store's products (restated from 0131).
CREATE OR REPLACE FUNCTION public.start_stock_count(p_category_ids uuid[], p_brands text[], p_note text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_categories uuid[];
  v_brands     text[];
  v_note       text := nullif(btrim(coalesce(p_note, '')), '');
  v_open       integer;
  v_count      stock_counts%rowtype;
  v_lines      integer;
  v_store      uuid;
begin
  perform require_staff();
  v_store := current_location_id();

  select coalesce(array_agg(distinct c order by c), '{}') into v_categories
    from unnest(coalesce(p_category_ids, '{}')) c where c is not null;
  if exists (select 1 from unnest(v_categories) c where not exists (select 1 from categories where id = c)) then
    raise exception 'One of the chosen categories no longer exists' using errcode = '22023';
  end if;
  -- An empty brand ('') is "(No brand)".
  select coalesce(array_agg(distinct btrim(b) order by btrim(b)), '{}') into v_brands
    from unnest(coalesce(p_brands, '{}')) b where b is not null;
  if char_length(coalesce(v_note, '')) > 1000 then
    raise exception 'Keep the note to 1000 characters' using errcode = '22023';
  end if;

  -- One open count per store (0162).
  select number into v_open from stock_counts where status = 'open' and location_id = v_store;
  if found then
    raise exception 'SC-% is still open; post or cancel it before starting another', v_open using errcode = '22023';
  end if;

  begin
    insert into stock_counts (category_ids, brands, note, location_id) values (v_categories, v_brands, v_note, v_store)
      returning * into v_count;
  exception when unique_violation then
    -- Another register at this store started one at the same moment.
    select number into v_open from stock_counts where status = 'open' and location_id = v_store;
    raise exception 'SC-% is still open; post or cancel it before starting another', v_open using errcode = '22023';
  end;

  insert into stock_count_lines (stock_count_id, product_id, in_area)
  select v_count.id, p.id, true
    from products p
    join location_stock s on s.product_id = p.id and s.location_id = v_store
   where stock_count_area_has(v_categories, v_brands, p.category_id, p.brand)
     and (p.is_active or s.on_hand <> 0);
  get diagnostics v_lines = row_count;
  if v_lines = 0 then
    raise exception 'No products are in that part of the store' using errcode = '22023';
  end if;

  return v_count.id;
end;
$function$;
revoke all on function start_stock_count(uuid[], text[], text) from public, anon;
grant execute on function start_stock_count(uuid[], text[], text) to authenticated;

-- What a count expects, at its store (restated from 0133).
CREATE OR REPLACE FUNCTION public.stock_count_review(p_count_id uuid)
 RETURNS TABLE(line_id uuid, product_id uuid, is_serialized boolean, in_area boolean, counted_qty numeric, counted_at timestamp with time zone, expected_qty numeric, variance numeric, unit_cost numeric, variance_value numeric, reason text, moved_during_count boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_status text;
  v_store  uuid;
begin
  perform require_staff();
  select c.status, c.location_id into v_status, v_store from stock_counts c where c.id = p_count_id;
  if not found then
    raise exception 'Stock count not found' using errcode = 'P0002';
  end if;
  if v_status = 'open' and auth.uid() is not null and not is_admin() then
    raise exception 'Only an admin can see what a count expects while it''s open' using errcode = '42501';
  end if;

  return query
  with lines as (
    select l.*, p.is_serialized as serialized, p.cost
      from stock_count_lines l
      join products p on p.id = l.product_id
     where l.stock_count_id = p_count_id
  ),
  frames as (
    -- A frame recorded at another store but here counts as found (0162).
    select f.product_id,
           count(*) filter (where f.seen) as seen_n,
           count(*) filter (where f.outcome in ('found', 'back_in_stock', 'other_store')) as counted_n,
           count(*) filter (where f.outcome in ('found', 'missing')) as expected_n,
           count(*) filter (where f.outcome = 'uncounted') as uncounted_n
      from stock_count_frames f
     where f.stock_count_id = p_count_id
     group by f.product_id
  ),
  figures as (
    select l.id, l.product_id, l.serialized, l.in_area, l.counted_at, l.reason,
           case
             when v_status = 'posted' or not l.serialized then l.counted_qty
             when coalesce(fr.seen_n, 0) = 0 then null
             else fr.counted_n::numeric
           end as counted,
           case
             when v_status = 'posted' then l.expected_qty
             when l.serialized and coalesce(fr.seen_n, 0) = 0 then coalesce(fr.uncounted_n, 0)::numeric
             when l.serialized then fr.expected_n::numeric
             else stock_on_hand_at(l.product_id, coalesce(l.counted_at, now()), v_store)
           end as expected,
           case when v_status = 'posted' then l.unit_cost else l.cost end as cost_each,
           (not l.serialized and l.counted_at is not null and l.last_counted_at > l.counted_at
            and exists (select 1 from inventory_txns t
                         where t.product_id = l.product_id and t.location_id = v_store and t.stock_count_id is null
                           and t.created_at > l.counted_at and t.created_at <= l.last_counted_at)) as moved
      from lines l
      left join frames fr on fr.product_id = l.product_id
  )
  select f.id, f.product_id, f.serialized, f.in_area,
         f.counted, f.counted_at, f.expected,
         f.counted - f.expected,
         f.cost_each,
         round((f.counted - f.expected) * coalesce(f.cost_each, 0), 2),
         f.reason,
         f.moved
    from figures f;
end;
$function$;
revoke all on function stock_count_review(uuid) from public, anon;
grant execute on function stock_count_review(uuid) to authenticated;

-- Posting, at the count's store, one post at a time (restated from 0133).
CREATE OR REPLACE FUNCTION public.post_stock_count(p_count_id uuid, p_zero_product_ids uuid[], p_reasons jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_count      stock_counts%rowtype;
  v_label      text;
  v_reasons    jsonb := '{}'::jsonb;
  v_zero       uuid[];
  v_key        text;
  v_value      jsonb;
  v_product    uuid;
  v_names      text;
  v_line       record;
  v_reason     text;
  v_note       text;
  v_expected   numeric;
  v_counted    numeric;
  v_variance   numeric;
  v_txn        uuid;
  v_retire     uuid[];
  v_back       uuid[];
  v_move       uuid[];
  v_adjusted   integer := 0;
  v_up         numeric := 0;
  v_down       numeric := 0;
  v_retired_n  integer := 0;
  v_back_n     integer := 0;
  v_moved_n    integer := 0;
  v_rows       integer;
begin
  v_count := lock_stock_count_for_admin(p_count_id);
  v_label := 'SC-' || v_count.number;
  -- Posts take turns (0162): a frame one store missed and another found ends
  -- up found, whichever posts first. Everything below reads after the other
  -- post has committed.
  perform pg_advisory_xact_lock(hashtext('acestock.post_stock_count'));

  -- Reasons: an object of product id → text, at most 200 characters each.
  if jsonb_typeof(coalesce(p_reasons, '{}'::jsonb)) is distinct from 'object' then
    raise exception 'Reasons must be given per product' using errcode = '22023';
  end if;
  for v_key, v_value in select key, value from jsonb_each(coalesce(p_reasons, '{}'::jsonb)) loop
    if jsonb_typeof(v_value) not in ('string', 'null') then
      raise exception 'A reason must be text' using errcode = '22023';
    end if;
    if char_length(coalesce(v_value #>> '{}', '')) > 200 then
      raise exception 'Keep each reason to 200 characters' using errcode = '22023';
    end if;
    begin
      v_product := v_key::uuid;
    exception when invalid_text_representation then
      raise exception 'A reason was given for a product that isn''t in %', v_label using errcode = '22023';
    end;
    if not exists (select 1 from stock_count_lines l where l.stock_count_id = v_count.id and l.product_id = v_product) then
      raise exception 'A reason was given for a product that isn''t in %', v_label using errcode = '22023';
    end if;
    v_reasons := v_reasons || jsonb_build_object(v_product::text, v_value);
  end loop;

  -- Products to count as 0: lines of this count not counted yet (for a racquet,
  -- no frame seen). Named when one was counted since the review was loaded.
  select coalesce(array_agg(distinct z), '{}') into v_zero
    from unnest(coalesce(p_zero_product_ids, '{}')) z where z is not null;
  if exists (select 1 from unnest(v_zero) z
              where not exists (select 1 from stock_count_lines l where l.stock_count_id = v_count.id and l.product_id = z)) then
    raise exception 'Only products in % can be counted as 0', v_label using errcode = '22023';
  end if;
  select string_agg(trim(coalesce(p.brand || ' ', '') || p.name), ', ' order by p.name) into v_names
    from stock_count_lines l join products p on p.id = l.product_id
   where l.stock_count_id = v_count.id and l.product_id = any(v_zero)
     and (case when p.is_serialized
               then exists (select 1 from stock_count_units s join product_units u on u.id = s.product_unit_id
                             where s.stock_count_id = v_count.id and u.product_id = p.id)
               else l.counted_qty is not null end);
  if v_names is not null then
    raise exception '% has been counted since, so it can''t be counted as 0. Refresh the review.', v_names
      using errcode = '22023';
  end if;
  update stock_count_lines l
     set counted_qty = 0, counted_at = now(), last_counted_at = now(), counted_by = auth.uid()
    from products p
   where p.id = l.product_id and not p.is_serialized
     and l.stock_count_id = v_count.id and l.product_id = any(v_zero);

  -- A reason for a product that isn't counted (and isn't counted as 0) would be lost.
  select string_agg(trim(coalesce(p.brand || ' ', '') || p.name), ', ' order by p.name) into v_names
    from stock_count_lines l join products p on p.id = l.product_id
   where l.stock_count_id = v_count.id
     and nullif(btrim(coalesce(v_reasons ->> l.product_id::text, '')), '') is not null
     and not (l.product_id = any(v_zero))
     and (case when p.is_serialized
               then not exists (select 1 from stock_count_units s join product_units u on u.id = s.product_unit_id
                                 where s.stock_count_id = v_count.id and u.product_id = p.id)
               else l.counted_qty is null end);
  if v_names is not null then
    raise exception '% isn''t counted any more, so its reason can''t be kept. Refresh the review.', v_names
      using errcode = '22023';
  end if;

  -- Products counted by quantity. Each difference is a delta against what the
  -- count's store had when the line was counted, so sales during the post
  -- don't matter and aren't held up.
  for v_line in
    select l.id, l.product_id, l.counted_qty, l.counted_at, p.cost
      from stock_count_lines l join products p on p.id = l.product_id
     where l.stock_count_id = v_count.id and not p.is_serialized and l.counted_qty is not null
     order by l.product_id
  loop
    v_reason := nullif(btrim(coalesce(v_reasons ->> v_line.product_id::text, '')), '');
    v_expected := stock_on_hand_at(v_line.product_id, v_line.counted_at, v_count.location_id);
    v_variance := v_line.counted_qty - v_expected;
    v_txn := null;
    if v_variance <> 0 then
      v_note := 'Stock count ' || v_label || coalesce(': ' || v_reason, '');
      insert into inventory_txns (txn_type, product_id, qty, note, stock_count_id, location_id)
      values ('adjust', v_line.product_id, v_variance, v_note, v_count.id, v_count.location_id)
      returning id into v_txn;
      v_adjusted := v_adjusted + 1;
      if v_variance > 0 then v_up := v_up + v_variance; else v_down := v_down + v_variance; end if;
    end if;
    update stock_count_lines
       set expected_qty = v_expected, unit_cost = v_line.cost, inventory_txn_id = v_txn, reason = v_reason
     where id = v_line.id;
  end loop;

  -- Racquets, frame by frame. Each product's frames get its reason.
  perform set_config('acestock.unit_stock_count_id', v_count.id::text, true);
  for v_line in
    select l.id, l.product_id, p.cost, l.product_id = any(v_zero) as zeroed
      from stock_count_lines l join products p on p.id = l.product_id
     where l.stock_count_id = v_count.id and p.is_serialized
     order by l.product_id
  loop
    v_reason := nullif(btrim(coalesce(v_reasons ->> v_line.product_id::text, '')), '');
    -- What the frames are before anything changes.
    select case
             when v_line.zeroed then 0
             when count(*) filter (where f.seen) = 0 then null
             else count(*) filter (where f.outcome in ('found', 'back_in_stock', 'other_store'))
           end,
           case
             when v_line.zeroed or count(*) filter (where f.seen) = 0 then count(*) filter (where f.outcome = 'uncounted')
             else count(*) filter (where f.outcome in ('found', 'missing'))
           end,
           coalesce(array_agg(f.product_unit_id) filter (
             where f.outcome = 'missing' or (v_line.zeroed and f.outcome = 'uncounted')), '{}'),
           coalesce(array_agg(f.product_unit_id) filter (where f.outcome = 'back_in_stock'), '{}'),
           coalesce(array_agg(f.product_unit_id) filter (where f.outcome = 'other_store'), '{}')
      into v_counted, v_expected, v_retire, v_back, v_move
      from stock_count_frames f
     where f.stock_count_id = v_count.id and f.product_id = v_line.product_id;

    perform set_config('acestock.unit_status_reason',
                       'Not found in stock count ' || v_label || coalesce(': ' || v_reason, ''), true);
    update product_units set status = 'retired', updated_at = now()
     where id = any(v_retire) and status = 'in_stock' and location_id = v_count.location_id;
    get diagnostics v_rows = row_count;
    v_retired_n := v_retired_n + v_rows;
    v_down := v_down - v_rows;
    v_variance := v_rows;

    perform set_config('acestock.unit_status_reason',
                       'Found in stock count ' || v_label || coalesce(': ' || v_reason, ''), true);
    update product_units set status = 'in_stock', location_id = v_count.location_id, updated_at = now()
     where id = any(v_back) and status = 'retired';
    get diagnostics v_rows = row_count;
    v_back_n := v_back_n + v_rows;
    v_up := v_up + v_rows;
    v_variance := v_variance + v_rows;

    -- Frames recorded at another store but found here move here (0162); the
    -- history says "Moved from <store> to <store>".
    perform set_config('acestock.unit_status_reason', '', true);
    update product_units set location_id = v_count.location_id, updated_at = now()
     where id = any(v_move) and status = 'in_stock' and location_id <> v_count.location_id;
    get diagnostics v_rows = row_count;
    v_moved_n := v_moved_n + v_rows;
    v_up := v_up + v_rows;
    if v_variance + v_rows > 0 then v_adjusted := v_adjusted + 1; end if;

    update stock_count_lines
       set expected_qty = v_expected, counted_qty = v_counted,
           counted_at = case when v_counted is null then null else coalesce(counted_at, now()) end,
           last_counted_at = case when v_counted is null then null else coalesce(last_counted_at, now()) end,
           counted_by = case when v_counted is null then null else coalesce(counted_by, auth.uid()) end,
           unit_cost = v_line.cost, reason = v_reason
     where id = v_line.id;
  end loop;
  perform set_config('acestock.unit_status_reason', '', true);
  perform set_config('acestock.unit_stock_count_id', '', true);

  update stock_counts set status = 'posted', posted_at = now(), posted_by = auth.uid() where id = v_count.id;

  return jsonb_build_object('adjusted', v_adjusted, 'units_up', v_up, 'units_down', v_down,
                            'frames_retired', v_retired_n, 'frames_back', v_back_n, 'frames_moved', v_moved_n);
end;
$function$;
revoke all on function post_stock_count(uuid, uuid[], jsonb) from public, anon;
grant execute on function post_stock_count(uuid, uuid[], jsonb) to authenticated;
