-- =============================================================================
-- 0132_post_stock_counts.sql — review a stock count and post it
--                              (AceStock, Phase 4D)
--
-- Adds:
--   1. inventory_txns.stock_count_id and unit_status_changes.stock_count_id:
--      the count an adjustment or a frame's change came from.
--      log_unit_status (as in 0067) also records the count, read from
--      acestock.unit_stock_count_id like the reason.
--   2. stock_count_lines gains what posting found: expected_qty, unit_cost
--      and the adjustment (inventory_txn_id).
--   3. stock_count_frames (as in 0131) gains outcome: found, back_in_stock
--      (a retired frame seen), check (seen but sold, a demo or on loan),
--      missing (in stock, not seen) or new (received after the count began,
--      so it isn't counted as missing).
--   4. stock_count_review(count) — each line's counted and expected number,
--      the difference and its value at cost. The shop stays open while
--      counting, so "expected" is what was on hand when the line was counted:
--      on hand now, less every stock movement since then. A sale after a
--      shelf was counted isn't a shortage.
--   5. post_stock_count(count, zero_product_ids, reasons) — admins only.
--      Products listed in zero_product_ids that weren't counted count as 0;
--      other uncounted products are left as they are. Each difference is
--      posted as an 'adjust' with the note "Stock count SC-1001" and the
--      optional reason; missing frames are retired and frames found retired
--      go back in stock, with the same note. Frames seen but sold, a demo or
--      on loan are left for staff to check. Reasons are never required.
--   6. cancel_stock_count(count) — admins only; nothing changes.
--
-- Posting locks the count FOR UPDATE (so it waits for scans in progress and
-- later scans are refused), then the count's products FOR NO KEY UPDATE in id
-- order, which a sale's key-share lock on a product doesn't wait for (0129).
-- Re-runnable.
-- =============================================================================

-- 1. Where an adjustment or a frame's change came from ---------------------------
alter table inventory_txns add column if not exists stock_count_id uuid references stock_counts (id);
create index if not exists idx_inventory_txns_stock_count on inventory_txns (stock_count_id) where stock_count_id is not null;

alter table unit_status_changes add column if not exists stock_count_id uuid references stock_counts (id);
create index if not exists idx_unit_status_changes_stock_count on unit_status_changes (stock_count_id)
  where stock_count_id is not null;

create or replace function log_unit_status()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'UPDATE' and new.status is not distinct from old.status then
    return new;
  end if;
  insert into unit_status_changes (product_unit_id, from_status, to_status, reason, sale_id, refund_id, changed_by,
                                   stock_count_id)
  values (
    new.id,
    case when tg_op = 'UPDATE' then old.status end,
    new.status,
    nullif(current_setting('acestock.unit_status_reason', true), ''),
    case when new.status = 'sold' then new.sale_id end,
    nullif(current_setting('acestock.unit_refund_id', true), '')::uuid,
    auth.uid(),
    nullif(current_setting('acestock.unit_stock_count_id', true), '')::uuid
  );
  return new;
end;
$$;
revoke all on function log_unit_status() from public, anon, authenticated;

-- 2. What posting found -------------------------------------------------------------
alter table stock_count_lines add column if not exists expected_qty numeric(14, 3);
alter table stock_count_lines add column if not exists unit_cost numeric(12, 2);
alter table stock_count_lines add column if not exists inventory_txn_id uuid references inventory_txns (id);

-- 3. Frames, with what posting will do to each --------------------------------------
create or replace view stock_count_frames with (security_invoker = true) as
select l.stock_count_id,
       u.id          as product_unit_id,
       u.product_id,
       u.barcode,
       u.status,
       u.created_at,
       s.product_unit_id is not null as seen,
       s.seen_at,
       case
         when s.product_unit_id is not null and u.status = 'in_stock' then 'found'
         when s.product_unit_id is not null and u.status = 'retired' then 'back_in_stock'
         when s.product_unit_id is not null then 'check'
         when u.created_at > c.started_at then 'new'
         else 'missing'
       end as outcome
  from stock_count_lines l
  join stock_counts c on c.id = l.stock_count_id
  join products p on p.id = l.product_id and p.is_serialized
  join product_units u on u.product_id = l.product_id
  left join stock_count_units s on s.stock_count_id = l.stock_count_id and s.product_unit_id = u.id
 where u.status = 'in_stock' or s.product_unit_id is not null;
comment on view stock_count_frames is 'The frames a stock count is looking for, whether each was seen, and what posting does (0132)';
revoke all on stock_count_frames from anon, authenticated;
grant select on stock_count_frames to authenticated;

-- 4. Expected and review ----------------------------------------------------------------
-- What was on hand of a product (counted by quantity) at a moment: on hand now
-- less every movement after it. Runs with the reader's rights.
create or replace function stock_on_hand_at(p_product_id uuid, p_at timestamptz)
returns numeric
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(sum(t.qty), 0) - coalesce(sum(t.qty) filter (where t.created_at > p_at), 0)
    from inventory_txns t
   where t.product_id = p_product_id;
$$;
revoke all on function stock_on_hand_at(uuid, timestamptz) from public, anon;
grant execute on function stock_on_hand_at(uuid, timestamptz) to authenticated;

-- Every line of a count. For an open count, expected is worked out now; for a
-- posted one it's what posting found. A racquet's counted number is its frames
-- seen (in stock or retired) and expected its frames in stock when the count
-- began; posting keeps both on the line. Runs with the
-- reader's rights.
create or replace function stock_count_review(p_count_id uuid)
returns table (
  line_id        uuid,
  product_id     uuid,
  is_serialized  boolean,
  in_area        boolean,
  counted_qty    numeric,
  counted_at     timestamptz,
  expected_qty   numeric,
  variance       numeric,
  unit_cost      numeric,
  variance_value numeric,
  reason         text
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with lines as (
    select l.*, p.is_serialized, p.cost, c.status as count_status, c.started_at
      from stock_count_lines l
      join stock_counts c on c.id = l.stock_count_id
      join products p on p.id = l.product_id
     where l.stock_count_id = p_count_id
  ),
  figures as (
    select l.*,
           case
             when l.count_status = 'posted' or not l.is_serialized then l.counted_qty
             else (select count(*) from stock_count_frames f
                    where f.stock_count_id = l.stock_count_id and f.product_id = l.product_id
                      and f.outcome in ('found', 'back_in_stock'))::numeric
           end as counted,
           case
             when l.count_status = 'posted' then l.expected_qty
             when l.is_serialized then (select count(*) from stock_count_frames f
                                         where f.stock_count_id = l.stock_count_id and f.product_id = l.product_id
                                           and f.outcome in ('found', 'missing'))::numeric
             when l.counted_at is null then null
             else stock_on_hand_at(l.product_id, l.counted_at)
           end as expected,
           case when l.count_status = 'posted' then l.unit_cost else l.cost end as cost_each
      from lines l
  )
  select f.id, f.product_id, f.is_serialized, f.in_area,
         f.counted, f.counted_at, f.expected,
         f.counted - f.expected,
         f.cost_each,
         round((f.counted - f.expected) * coalesce(f.cost_each, 0), 2),
         f.reason
    from figures f;
$$;
revoke all on function stock_count_review(uuid) from public, anon;
grant execute on function stock_count_review(uuid) to authenticated;

-- 5. Posting and cancelling --------------------------------------------------------------
-- Internal: only admins post or cancel a count; it's locked FOR UPDATE and must be open.
create or replace function lock_stock_count_for_admin(p_count_id uuid)
returns stock_counts
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_count stock_counts%rowtype;
begin
  perform require_staff();
  if auth.uid() is not null and not is_admin() then
    raise exception 'Only an admin can post or cancel a stock count' using errcode = '42501';
  end if;
  select * into v_count from stock_counts where id = p_count_id for update;
  if not found then
    raise exception 'Stock count not found' using errcode = 'P0002';
  end if;
  if v_count.status <> 'open' then
    raise exception 'SC-% is already %', v_count.number, v_count.status using errcode = '22023';
  end if;
  return v_count;
end;
$$;
revoke all on function lock_stock_count_for_admin(uuid) from public, anon, authenticated;

-- p_reasons: {"<product_id>": "reason", …}, every one optional.
-- Returns {"adjusted": n, "units_up": +total, "units_down": -total,
--          "frames_retired": n, "frames_back": n}.
create or replace function post_stock_count(
  p_count_id         uuid,
  p_zero_product_ids uuid[],
  p_reasons          jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count      stock_counts%rowtype;
  v_label      text;
  v_reasons    jsonb := coalesce(p_reasons, '{}'::jsonb);
  v_key        text;
  v_value      jsonb;
  v_line       record;
  v_reason     text;
  v_note       text;
  v_expected   numeric;
  v_variance   numeric;
  v_txn        uuid;
  v_adjusted   integer := 0;
  v_up         numeric := 0;
  v_down       numeric := 0;
  v_retired    integer := 0;
  v_back       integer := 0;
  v_rows       integer;
  v_counted    numeric;
begin
  v_count := lock_stock_count_for_admin(p_count_id);
  v_label := 'SC-' || v_count.number;

  -- Reasons: an object of product id → text, at most 200 characters each.
  if jsonb_typeof(v_reasons) is distinct from 'object' then
    raise exception 'Reasons must be given per product' using errcode = '22023';
  end if;
  for v_key, v_value in select key, value from jsonb_each(v_reasons) loop
    if jsonb_typeof(v_value) not in ('string', 'null') then
      raise exception 'A reason must be text' using errcode = '22023';
    end if;
    if char_length(coalesce(v_value #>> '{}', '')) > 200 then
      raise exception 'Keep each reason to 200 characters' using errcode = '22023';
    end if;
    if not exists (select 1 from stock_count_lines l where l.stock_count_id = v_count.id and l.product_id::text = v_key) then
      raise exception 'A reason was given for a product that isn''t in %', v_label using errcode = '22023';
    end if;
  end loop;

  -- Products to count as 0: uncounted lines of this count, by quantity.
  if exists (select 1 from unnest(coalesce(p_zero_product_ids, '{}')) z(id)
              where not exists (select 1 from stock_count_lines l join products p on p.id = l.product_id
                                 where l.stock_count_id = v_count.id and l.product_id = z.id
                                   and l.counted_qty is null and not p.is_serialized)) then
    raise exception 'Only products in % that haven''t been counted can be counted as 0', v_label using errcode = '22023';
  end if;
  update stock_count_lines
     set counted_qty = 0, counted_at = now(), counted_by = auth.uid()
   where stock_count_id = v_count.id and product_id = any(coalesce(p_zero_product_ids, '{}'));

  -- Lock the count's products in id order, without holding up sales.
  perform 1 from products p
   where p.id in (select l.product_id from stock_count_lines l where l.stock_count_id = v_count.id)
   order by p.id
   for no key update;

  -- Products counted by quantity.
  for v_line in
    select l.id, l.product_id, l.counted_qty, l.counted_at, p.cost
      from stock_count_lines l join products p on p.id = l.product_id
     where l.stock_count_id = v_count.id and not p.is_serialized and l.counted_qty is not null
     order by l.product_id
  loop
    v_reason := nullif(btrim(coalesce(v_reasons ->> v_line.product_id::text, '')), '');
    v_expected := stock_on_hand_at(v_line.product_id, v_line.counted_at);
    v_variance := v_line.counted_qty - v_expected;
    v_txn := null;
    if v_variance <> 0 then
      v_note := 'Stock count ' || v_label || coalesce(': ' || v_reason, '');
      insert into inventory_txns (txn_type, product_id, qty, note, stock_count_id)
      values ('adjust', v_line.product_id, v_variance, v_note, v_count.id)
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
    select l.id, l.product_id, p.cost
      from stock_count_lines l join products p on p.id = l.product_id
     where l.stock_count_id = v_count.id and p.is_serialized
     order by l.product_id
  loop
    v_reason := nullif(btrim(coalesce(v_reasons ->> v_line.product_id::text, '')), '');
    select count(*) filter (where f.outcome in ('found', 'missing')),
           count(*) filter (where f.outcome in ('found', 'back_in_stock'))
      into v_expected, v_counted
      from stock_count_frames f where f.stock_count_id = v_count.id and f.product_id = v_line.product_id;

    perform set_config('acestock.unit_status_reason', 'Not found in stock count ' || v_label || coalesce(': ' || v_reason, ''), true);
    update product_units u
       set status = 'retired', updated_at = now()
     where u.product_id = v_line.product_id
       and u.status = 'in_stock'
       and u.created_at <= v_count.started_at
       and not exists (select 1 from stock_count_units s where s.stock_count_id = v_count.id and s.product_unit_id = u.id);
    get diagnostics v_rows = row_count;
    v_retired := v_retired + v_rows;
    v_down := v_down - v_rows;
    v_variance := -v_rows;

    perform set_config('acestock.unit_status_reason', 'Found in stock count ' || v_label || coalesce(': ' || v_reason, ''), true);
    update product_units u
       set status = 'in_stock', updated_at = now()
     where u.product_id = v_line.product_id
       and u.status = 'retired'
       and exists (select 1 from stock_count_units s where s.stock_count_id = v_count.id and s.product_unit_id = u.id);
    get diagnostics v_rows = row_count;
    v_back := v_back + v_rows;
    v_up := v_up + v_rows;
    v_variance := v_variance + v_rows;
    if v_variance <> 0 then v_adjusted := v_adjusted + 1; end if;

    update stock_count_lines
       set expected_qty = v_expected, counted_qty = v_counted, counted_at = coalesce(counted_at, now()),
           unit_cost = v_line.cost, reason = v_reason
     where id = v_line.id;
  end loop;
  perform set_config('acestock.unit_status_reason', '', true);
  perform set_config('acestock.unit_stock_count_id', '', true);

  update stock_counts set status = 'posted', posted_at = now(), posted_by = auth.uid() where id = v_count.id;

  return jsonb_build_object('adjusted', v_adjusted, 'units_up', v_up, 'units_down', v_down,
                            'frames_retired', v_retired, 'frames_back', v_back);
end;
$$;
revoke all on function post_stock_count(uuid, uuid[], jsonb) from public, anon;
grant execute on function post_stock_count(uuid, uuid[], jsonb) to authenticated;

create or replace function cancel_stock_count(p_count_id uuid)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count stock_counts%rowtype;
begin
  v_count := lock_stock_count_for_admin(p_count_id);
  update stock_counts set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid() where id = v_count.id;
  return 'cancelled';
end;
$$;
revoke all on function cancel_stock_count(uuid) from public, anon;
grant execute on function cancel_stock_count(uuid) to authenticated;
