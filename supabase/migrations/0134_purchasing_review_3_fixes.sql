-- =============================================================================
-- 0134_purchasing_review_3_fixes.sql — fixes from the review of 4C's second
--                                      round of fixes (AceStock, Phase 4C)
--
-- 1. Price history (0130) starts with each product's first price and cost:
--    a new product records them (source 'created'), and products made before
--    0130 get a starting row: the old amount of their first change, or what
--    they are now when they've never changed.
-- 2. receive_purchase_order (as in 0129) no longer checks a frame's barcode
--    itself: trg_guard_unique_barcode already refuses it, naming what the
--    barcode is on (any UPC or EAN form, any kind of tag), where 0129's check
--    only saw the same text on another frame and said "in use".
-- 3. report_stringing_summary (as in 0129) walks each line's refunds in
--    order, so a string-change give-back after a refund can't take back more
--    strings than the line had.
-- Re-runnable.
-- =============================================================================

-- 1. Price history: the starting price and cost ------------------------------------------
alter table product_price_changes drop constraint if exists product_price_changes_source_check;
alter table product_price_changes add constraint product_price_changes_source_check
  check (source in ('created', 'edit', 'receiving'));

create or replace function log_product_price_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_source text := case when current_setting('acestock.cost_source', true) = 'receiving' then 'receiving' else 'edit' end;
begin
  -- A new product: its first price and cost (0134).
  if tg_op = 'INSERT' then
    if new.sell_price is not null then
      insert into product_price_changes (product_id, field, old_value, new_value, source)
      values (new.id, 'sell_price', null, new.sell_price, 'created');
    end if;
    if new.cost is not null then
      insert into product_price_changes (product_id, field, old_value, new_value, source)
      values (new.id, 'cost', null, new.cost, 'created');
    end if;
    return null;
  end if;
  if new.sell_price is distinct from old.sell_price then
    insert into product_price_changes (product_id, field, old_value, new_value, source)
    values (new.id, 'sell_price', old.sell_price, new.sell_price, v_source);
  end if;
  if new.cost is distinct from old.cost then
    insert into product_price_changes (product_id, field, old_value, new_value, source)
    values (new.id, 'cost', old.cost, new.cost, v_source);
  end if;
  return null;
end;
$$;
revoke all on function log_product_price_change() from public, anon, authenticated;

drop trigger if exists trg_products_price_history_insert on products;
create trigger trg_products_price_history_insert after insert on products
  for each row execute function log_product_price_change();

-- Products made before: their starting amounts, as of when they were made.
insert into product_price_changes (product_id, field, old_value, new_value, source, changed_by, changed_at)
select p.id, f.field, null, f.starting, 'created', null, p.created_at
  from products p
 cross join lateral (
   select 'sell_price'::text as field,
          coalesce((select c.old_value from product_price_changes c
                     where c.product_id = p.id and c.field = 'sell_price' and c.source <> 'created'
                     order by c.changed_at, c.id limit 1), p.sell_price) as starting
   union all
   select 'cost',
          case when exists (select 1 from product_price_changes c
                             where c.product_id = p.id and c.field = 'cost' and c.source <> 'created')
               then (select c.old_value from product_price_changes c
                      where c.product_id = p.id and c.field = 'cost' and c.source <> 'created'
                      order by c.changed_at, c.id limit 1)
               else p.cost end
 ) f
 where f.starting is not null
   and not exists (select 1 from product_price_changes c
                    where c.product_id = p.id and c.field = f.field and c.source = 'created');

-- 2. Receiving leaves duplicate barcodes to the guard --------------------------------------
create or replace function receive_purchase_order(p_po_id uuid, p_lines jsonb, p_note text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_po        purchase_orders%rowtype;
  v_receipt   uuid;
  v_el        jsonb;
  v_line      po_lines%rowtype;
  v_product   products%rowtype;
  v_name      text;
  v_qty       numeric;
  v_cost      numeric;
  v_open      numeric;
  v_code      text;
  v_codes     text[];
  v_txn       uuid;
  v_seen      uuid[] := '{}';
  v_all_codes text[] := '{}';
  v_count     integer := 0;
begin
  perform require_staff();

  select * into v_po from purchase_orders where id = p_po_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  if v_po.status = 'draft' then
    raise exception 'PO-% is still a draft; an admin marks it sent before it''s received', v_po.number
      using errcode = '22023';
  end if;
  if v_po.status <> 'sent' then
    raise exception 'PO-% is %; nothing more can be received on it', v_po.number, v_po.status
      using errcode = '22023';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' then
    raise exception 'Enter what arrived' using errcode = '22023';
  end if;
  if char_length(btrim(coalesce(p_note, ''))) > 500 then
    raise exception 'Keep the note to 500 characters' using errcode = '22023';
  end if;
  -- Lock the order's products in one order, so two deliveries at once (on
  -- different orders for the same products) can't deadlock on their costs
  -- (0126). "No key update" (0129): a sale's lines only take a key-share lock
  -- on their products, which this doesn't block, so a sale ringing the same
  -- products in another order can't deadlock with a delivery.
  perform 1 from products
   where id in (select product_id from po_lines where purchase_order_id = v_po.id)
   order by id
   for no key update;
  -- The price and cost history (0130) records these cost changes as receiving.
  perform set_config('acestock.cost_source', 'receiving', true);

  insert into po_receipts (purchase_order_id, note)
  values (v_po.id, nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_receipt;

  for v_el in select value from jsonb_array_elements(p_lines) loop
    if jsonb_typeof(v_el) <> 'object' or jsonb_typeof(v_el -> 'po_line_id') is distinct from 'string'
       or not is_uuid(v_el ->> 'po_line_id') then
      raise exception 'Each received line needs its order line' using errcode = '22023';
    end if;
    select * into v_line from po_lines
     where id = (v_el ->> 'po_line_id')::uuid and purchase_order_id = v_po.id
     for update;
    if not found then
      raise exception 'That line isn''t on PO-%', v_po.number using errcode = '22023';
    end if;
    if v_line.id = any(v_seen) then
      raise exception 'A line was sent twice; send each line once' using errcode = '22023';
    end if;
    v_seen := v_seen || v_line.id;
    select * into v_product from products where id = v_line.product_id;
    v_name := trim(coalesce(v_product.brand || ' ', '') || v_product.name);

    -- How many: one per barcode for a racquet, the typed quantity otherwise.
    if v_product.is_serialized then
      if jsonb_typeof(v_el -> 'barcodes') is distinct from 'array' then
        raise exception '% is tracked by unit; scan each frame (or leave its barcode blank)', v_name
          using errcode = '22023';
      end if;
      if exists (select 1 from jsonb_array_elements(v_el -> 'barcodes') e where jsonb_typeof(e) not in ('string', 'null')) then
        raise exception 'Each barcode for % must be text', v_name using errcode = '22023';
      end if;
      select coalesce(array_agg(nullif(btrim(coalesce(value #>> '{}', '')), '') order by ordinality), '{}')
        into v_codes
        from jsonb_array_elements(v_el -> 'barcodes') with ordinality;
      v_qty := cardinality(v_codes);
      if (select count(*) from unnest(v_codes) c where c is not null)
         <> (select count(distinct c) from unnest(v_codes) c where c is not null) then
        raise exception 'The same barcode was scanned twice for %', v_name using errcode = '22023';
      end if;
      select c into v_code from unnest(v_codes) c where c = any(v_all_codes) limit 1;
      if v_code is not null then
        raise exception 'Barcode % was scanned for two different lines', v_code using errcode = '22023';
      end if;
      v_all_codes := v_all_codes || array_remove(v_codes, null);
    else
      if v_el ? 'barcodes' then
        raise exception '% is counted, not tracked by unit; enter a quantity', v_name using errcode = '22023';
      end if;
      if jsonb_typeof(v_el -> 'qty') is distinct from 'number' then
        raise exception 'Enter how many % arrived', v_name using errcode = '22023';
      end if;
      v_qty := (v_el ->> 'qty')::numeric;
      perform require_half_units(v_qty, 'Quantity');
      if v_qty < 0 then
        raise exception 'The quantity of % can''t be negative', v_name using errcode = '22023';
      end if;
    end if;
    continue when v_qty = 0;

    v_open := v_line.qty_ordered - v_line.qty_received;
    if v_qty > v_open then
      raise exception 'Only % of % % still open on PO-%; an admin can add more to the order first',
        trim_scale(v_open), v_name, case when v_open = 1 then 'is' else 'are' end, v_po.number
        using errcode = '22023';
    end if;

    -- The order's cost, unless another is entered (any staff member, 0127).
    if jsonb_typeof(v_el -> 'unit_cost') = 'number' then
      v_cost := (v_el ->> 'unit_cost')::numeric;
      perform require_cents(v_cost, 'Unit cost');
      if v_cost < 0 then
        raise exception 'The unit cost of % can''t be negative', v_name using errcode = '22023';
      end if;
      if v_cost > 9999999999.99 then
        raise exception 'The unit cost of % is too large', v_name using errcode = '22023';
      end if;
    elsif v_el ? 'unit_cost' and jsonb_typeof(v_el -> 'unit_cost') <> 'null' then
      raise exception 'The unit cost of % must be a number', v_name using errcode = '22023';
    else
      v_cost := v_line.unit_cost;
    end if;

    if v_product.is_serialized then
      v_txn := null;
      foreach v_code in array v_codes loop
        insert into product_units (product_id, barcode, po_line_id) values (v_product.id, v_code, v_line.id);
      end loop;
    else
      insert into inventory_txns (txn_type, product_id, qty, unit_cost, note)
      values ('receive', v_product.id, v_qty, v_cost, 'PO-' || v_po.number)
      returning id into v_txn;
    end if;

    insert into po_receipt_lines (po_receipt_id, po_line_id, qty, unit_cost, inventory_txn_id)
    values (v_receipt, v_line.id, v_qty, v_cost, v_txn);
    update po_lines set qty_received = qty_received + v_qty where id = v_line.id;
    if v_cost is not null then
      update products set cost = v_cost where id = v_product.id and cost is distinct from v_cost;
    end if;
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'Enter what arrived' using errcode = '22023';
  end if;

  -- Everything in: the order is done.
  if not exists (select 1 from po_lines where purchase_order_id = v_po.id and qty_received < qty_ordered) then
    update purchase_orders set status = 'closed', closed_at = now(), closed_by = auth.uid() where id = v_po.id;
  end if;

  return v_receipt;
end;
$$;
revoke all on function receive_purchase_order(uuid, jsonb, text) from public, anon;
grant execute on function receive_purchase_order(uuid, jsonb, text) to authenticated;

-- 3. Stringing report: refunds walked in order -------------------------------------------
create or replace function report_stringing_summary(p_from timestamptz, p_to timestamptz)
returns table (
  jobs_entered    integer,
  rush_entered    integer,
  jobs_completed  integer,
  jobs_delivered  integer,
  jobs_cancelled  integer,
  jobs_waiting    integer,
  revenue         numeric,
  strings_revenue numeric,
  labor_revenue   numeric,
  refunds         numeric,
  net_revenue     numeric
)
language plpgsql
stable
set search_path = public, pg_temp
as $$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);

  return query
  with charge_lines as (
    -- Each stringing line sold in any period, with the strings part saved on
    -- the line when it was rung (0117).
    select sl.id, s.sold_at, sl.qty * sl.unit_price as amount, coalesce(sl.strings_amount, 0) as strings_part
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where sl.string_job_id is not null
  ),
  charges as (
    select amount, strings_part from charge_lines
     where sold_at >= p_from and sold_at < p_to
  ),
  given_back as (
    -- Each refund of a stringing line, walked in order per line (0134): a
    -- string change's give-back is strings, up to the strings still on the
    -- line; any other refund splits in the proportion of what's still on it.
    -- So a $48 job of $30 strings + $18 labour, $10 given back and then
    -- returned for $38, is $20 strings + $18 labour back (0128); returned for
    -- $38 first, a later $10 give-back is the $6.25 of strings left plus
    -- $3.75 labour, never more strings than the line had.
    with recursive in_period as (
      select distinct rl.sale_line_id
        from refund_lines rl join refunds r on r.id = rl.refund_id
       where r.refunded_at >= p_from and r.refunded_at < p_to
    ),
    ordered as (
      select rl.id, rl.sale_line_id, rl.kind, rl.qty * rl.unit_price as amount, r.refunded_at,
             row_number() over (partition by rl.sale_line_id order by r.refunded_at, r.id, rl.id) as step
        from refund_lines rl
        join refunds r on r.id = rl.refund_id
       where rl.sale_line_id in (select sale_line_id from in_period)
    ),
    walk as (
      select o.sale_line_id, o.step, o.refunded_at, o.amount, s.strings_part,
             c.strings_part - s.strings_part as strings_left, c.amount - o.amount as amount_left
        from ordered o
        join charge_lines c on c.id = o.sale_line_id
        cross join lateral (select case
                                     when o.kind = 'string_change' then least(o.amount, greatest(c.strings_part, 0))
                                     when c.amount <= 0 then 0
                                     else round(o.amount * greatest(c.strings_part, 0) / c.amount, 2)
                                   end as strings_part) s
       where o.step = 1
      union all
      select o.sale_line_id, o.step, o.refunded_at, o.amount, s.strings_part,
             w.strings_left - s.strings_part, w.amount_left - o.amount
        from walk w
        join ordered o on o.sale_line_id = w.sale_line_id and o.step = w.step + 1
        cross join lateral (select case
                                     when o.kind = 'string_change' then least(o.amount, greatest(w.strings_left, 0))
                                     when w.amount_left <= 0 then 0
                                     else round(o.amount * greatest(w.strings_left, 0) / w.amount_left, 2)
                                   end as strings_part) s
    )
    select amount, strings_part from walk
     where refunded_at >= p_from and refunded_at < p_to
  ),
  totals as (
    select coalesce((select sum(amount) from charges), 0)                                        as rev,
           coalesce((select sum(strings_part) from charges), 0)
             - coalesce((select sum(strings_part) from given_back), 0)                           as strings_rev,
           coalesce((select sum(amount) from given_back), 0)                                     as back
  )
  select
    (select count(*) from string_jobs j where j.entered_at >= p_from and j.entered_at < p_to)::int,
    (select count(*) from string_jobs j where j.entered_at >= p_from and j.entered_at < p_to and j.is_rush)::int,
    (select count(*) from string_jobs j where j.completed_at >= p_from and j.completed_at < p_to)::int,
    (select count(*) from string_jobs j where j.delivered_at >= p_from and j.delivered_at < p_to)::int,
    (select count(*) from string_jobs j where j.cancelled_at >= p_from and j.cancelled_at < p_to)::int,
    (select count(*) from string_jobs j where j.status = 'entered')::int,
    t.rev,
    t.strings_rev,
    t.rev - t.back - t.strings_rev,
    t.back,
    t.rev - t.back
  from totals t;
end;
$$;
revoke all on function report_stringing_summary(timestamptz, timestamptz) from public, anon;
grant execute on function report_stringing_summary(timestamptz, timestamptz) to authenticated;
