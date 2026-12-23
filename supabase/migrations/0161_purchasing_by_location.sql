-- =============================================================================
-- 0161_purchasing_by_location.sql — ordering and reordering per store (AceStock, Phase 6D)
--
--   1. location_reorder_points: a store's own reorder point for a product,
--      set by admins (set_location_reorder_point). A store without one uses
--      the product's reorder point only if it's set to (uses_shop_reorder_points);
--      location_stock.reorder_point and is_low follow that (6D review: a new
--      store showed low on everything).
--   2. Purchase orders are delivered to a store: save_purchase_order takes it
--      (old signature dropped; default: this register's store for a new
--      order), receive_purchase_order puts the stock there whichever register
--      checks it in, and the emailed order ships to that store's address.
--   3. report_reorder_suggestions takes a store (null: the whole shop). It
--      counts stock on the way and shows how many the other stores have.
--   4. receive_stock names this register's store and locks the product, as
--      planned in 0154 (6D review).
-- Re-runnable.
-- =============================================================================

-- 1. A store's own reorder points ---------------------------------------------------------
create table if not exists location_reorder_points (
  location_id    uuid not null references locations (id),
  product_id     uuid not null references products (id) on delete cascade,
  reorder_point  integer not null check (reorder_point >= 0 and reorder_point <= 99999),
  updated_at     timestamptz not null default now(),
  updated_by     uuid default auth.uid() references profiles (id),
  primary key (location_id, product_id)
);
comment on table location_reorder_points is 'A store''s own reorder point for a product, over the product''s (0161)';
create index if not exists idx_location_reorder_points_product on location_reorder_points (product_id);

alter table location_reorder_points enable row level security;
drop policy if exists location_reorder_points_staff_select on location_reorder_points;
create policy location_reorder_points_staff_select on location_reorder_points for select to authenticated using (is_staff());
revoke all on location_reorder_points from anon, authenticated;
grant select on location_reorder_points to authenticated;

drop trigger if exists trg_enforce_staff_writer on location_reorder_points;
create trigger trg_enforce_staff_writer before insert or update or delete on location_reorder_points
  for each statement execute function enforce_staff_writer();

-- Admins: sets a store's own reorder point for a product; null removes it, so
-- the store goes back to the product's (if it uses those).
create or replace function set_location_reorder_point(p_location_id uuid, p_product_id uuid, p_reorder_point integer)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform require_staff();
  perform require_admin();
  if not exists (select 1 from locations where id = p_location_id) then
    raise exception 'Unknown store' using errcode = 'P0002';
  end if;
  if not exists (select 1 from products where id = p_product_id) then
    raise exception 'Unknown product' using errcode = 'P0002';
  end if;
  if p_reorder_point is null then
    delete from location_reorder_points where location_id = p_location_id and product_id = p_product_id;
    return;
  end if;
  if p_reorder_point < 0 or p_reorder_point > 99999 then
    raise exception 'Enter a reorder point from 0 to 99,999' using errcode = '22023';
  end if;
  insert into location_reorder_points (location_id, product_id, reorder_point)
  values (p_location_id, p_product_id, p_reorder_point)
  on conflict (location_id, product_id)
  do update set reorder_point = excluded.reorder_point, updated_at = now(), updated_by = auth.uid();
end;
$$;
comment on function set_location_reorder_point(uuid, uuid, integer) is
  'Admins: a store''s own reorder point for a product; null goes back to the product''s (0161)';
revoke all on function set_location_reorder_point(uuid, uuid, integer) from public, anon;
grant execute on function set_location_reorder_point(uuid, uuid, integer) to authenticated;

-- The store's point, else the product's if the store uses those (restated from 0153).
create or replace view location_stock with (security_invoker = true) as
  select p.id as product_id,
         l.id as location_id,
         x.on_hand,
         r.reorder_point,
         r.reorder_point is not null and x.on_hand <= r.reorder_point::numeric as is_low
    from products p
    cross join locations l
    left join (select inventory_txns.product_id, inventory_txns.location_id, sum(inventory_txns.qty) as qty
                 from inventory_txns
                group by inventory_txns.product_id, inventory_txns.location_id) t
      on t.product_id = p.id and t.location_id = l.id and not p.is_serialized
    left join (select product_units.product_id, product_units.location_id, count(*) as qty
                 from product_units
                where product_units.status = 'in_stock'
                group by product_units.product_id, product_units.location_id) u
      on u.product_id = p.id and u.location_id = l.id and p.is_serialized
    left join location_reorder_points lrp on lrp.location_id = l.id and lrp.product_id = p.id
    cross join lateral (select coalesce(t.qty, u.qty::numeric, 0::numeric) as on_hand) x
    cross join lateral (
      select coalesce(lrp.reorder_point, case when l.uses_shop_reorder_points then p.reorder_point end) as reorder_point
    ) r
   where l.is_active or x.on_hand <> 0;

-- 2. Purchase orders go to a store ------------------------------------------------------------
drop function if exists save_purchase_order(uuid, uuid, jsonb, text);
CREATE OR REPLACE FUNCTION public.save_purchase_order(p_po_id uuid, p_vendor_id uuid, p_lines jsonb, p_note text,
                                                      p_location_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_po        purchase_orders%rowtype;
  v_vendor    vendors%rowtype;
  v_line      jsonb;
  v_no        integer := 0;
  v_product   products%rowtype;
  v_qty       numeric;
  v_cost      numeric;
  v_sku       text;
  v_existing  po_lines%rowtype;
  v_seen      uuid[] := '{}';
  v_note      text := nullif(btrim(coalesce(p_note, '')), '');
  v_store     uuid;
begin
  perform require_purchasing_admin();
  if char_length(v_note) > 1000 then
    raise exception 'Keep the note to 1,000 characters' using errcode = '22023';
  end if;

  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one product to the order' using errcode = '22023';
  end if;

  -- The store it's delivered to (0161): the one chosen, else this register's
  -- for a new order, else where it was going.
  if p_location_id is not null and not exists (select 1 from locations where id = p_location_id and is_active) then
    raise exception 'That store isn''t in use' using errcode = '22023';
  end if;

  select * into v_vendor from vendors where id = p_vendor_id;
  if not found then
    raise exception 'Choose a vendor for the order' using errcode = '22023';
  end if;

  if p_po_id is null then
    if not v_vendor.is_active then
      raise exception '% is inactive; make it active to order from it', v_vendor.name using errcode = '22023';
    end if;
    insert into purchase_orders (vendor_id, note, location_id)
    values (p_vendor_id, v_note, coalesce(p_location_id, current_location_id()))
      returning * into v_po;
  else
    select * into v_po from purchase_orders where id = p_po_id for update;
    if not found then
      raise exception 'Purchase order not found' using errcode = 'P0002';
    end if;
    if v_po.status not in ('draft', 'sent') then
      raise exception 'PO-% is %; it can''t be changed', v_po.number, v_po.status using errcode = '22023';
    end if;
    if v_po.vendor_id <> p_vendor_id then
      if exists (select 1 from po_lines where purchase_order_id = v_po.id and qty_received > 0) then
        raise exception 'PO-% has items received from %; its vendor can''t change', v_po.number,
          (select name from vendors where id = v_po.vendor_id) using errcode = '22023';
      end if;
      if not v_vendor.is_active then
        raise exception '% is inactive; make it active to order from it', v_vendor.name using errcode = '22023';
      end if;
    end if;
    v_store := coalesce(p_location_id, v_po.location_id);
    if v_store <> v_po.location_id
       and exists (select 1 from po_lines where purchase_order_id = v_po.id and qty_received > 0) then
      raise exception 'PO-% has items received at %; where it''s delivered can''t change', v_po.number,
        (select name from locations where id = v_po.location_id) using errcode = '22023';
    end if;
    update purchase_orders set vendor_id = p_vendor_id, note = v_note, location_id = v_store where id = v_po.id;
  end if;

  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_no := v_no + 1;
    if jsonb_typeof(v_line) <> 'object' or jsonb_typeof(v_line -> 'product_id') is distinct from 'string'
       or not is_uuid(v_line ->> 'product_id') then
      raise exception 'Line %: choose a product', v_no using errcode = '22023';
    end if;
    select * into v_product from products where id = (v_line ->> 'product_id')::uuid;
    if not found then
      raise exception 'Line %: unknown product', v_no using errcode = '22023';
    end if;
    if v_product.id = any(v_seen) then
      raise exception '% is on the order twice; put it on one line', trim(coalesce(v_product.brand || ' ', '') || v_product.name)
        using errcode = '22023';
    end if;
    v_seen := v_seen || v_product.id;

    if jsonb_typeof(v_line -> 'qty') is distinct from 'number' then
      raise exception 'Line %: enter a quantity', v_no using errcode = '22023';
    end if;
    v_qty := (v_line ->> 'qty')::numeric;
    perform require_half_units(v_qty, 'Quantity');
    if v_qty <= 0 then
      raise exception 'Line %: the quantity must be more than 0', v_no using errcode = '22023';
    end if;
    if v_qty > 99999 then
      raise exception 'Line %: the quantity can be at most 99,999', v_no using errcode = '22023';
    end if;
    if v_product.is_serialized and v_qty <> trunc(v_qty) then
      raise exception '% is tracked by unit; order whole units', trim(coalesce(v_product.brand || ' ', '') || v_product.name)
        using errcode = '22023';
    end if;

    if v_line ? 'unit_cost' and jsonb_typeof(v_line -> 'unit_cost') = 'number' then
      v_cost := (v_line ->> 'unit_cost')::numeric;
      perform require_cents(v_cost, 'Unit cost');
      if v_cost < 0 then
        raise exception 'Line %: the unit cost can''t be negative', v_no using errcode = '22023';
      end if;
      if v_cost > 9999999999.99 then
        raise exception 'Line %: that unit cost is too large', v_no using errcode = '22023';
      end if;
    elsif v_line ? 'unit_cost' and jsonb_typeof(v_line -> 'unit_cost') <> 'null' then
      raise exception 'Line %: the unit cost must be a number', v_no using errcode = '22023';
    else
      v_cost := null;
    end if;
    if v_line ? 'vendor_sku' and jsonb_typeof(v_line -> 'vendor_sku') not in ('string', 'null') then
      raise exception 'Line %: the vendor SKU must be text', v_no using errcode = '22023';
    end if;
    v_sku := nullif(btrim(coalesce(v_line ->> 'vendor_sku', '')), '');
    if char_length(v_sku) > 60 then
      raise exception 'Line %: keep the vendor SKU to 60 characters', v_no using errcode = '22023';
    end if;

    select * into v_existing from po_lines
     where purchase_order_id = v_po.id and product_id = v_product.id
     for update;
    if found then
      if v_qty < v_existing.qty_received then
        raise exception '% of % have been received; the order can''t be for fewer',
          trim_scale(v_existing.qty_received), trim(coalesce(v_product.brand || ' ', '') || v_product.name)
          using errcode = '22023';
      end if;
      update po_lines
         set line_no = v_no, qty_ordered = v_qty, unit_cost = v_cost, vendor_sku = v_sku
       where id = v_existing.id;
    else
      if not v_product.is_active then
        raise exception '% is inactive; it can''t be added to an order',
          trim(coalesce(v_product.brand || ' ', '') || v_product.name) using errcode = '22023';
      end if;
      insert into po_lines (purchase_order_id, line_no, product_id, vendor_sku, qty_ordered, unit_cost)
      values (v_po.id, v_no, v_product.id, v_sku, v_qty, v_cost);
    end if;
  end loop;

  -- Lines left off the list are removed, unless something has come in on them.
  select l.* into v_existing from po_lines l
   where l.purchase_order_id = v_po.id and not (l.product_id = any(v_seen)) and l.qty_received > 0
   limit 1;
  if found then
    raise exception '% has been received on PO-%; it stays on the order',
      (select trim(coalesce(brand || ' ', '') || name) from products where id = v_existing.product_id), v_po.number
      using errcode = '22023';
  end if;
  delete from po_lines where purchase_order_id = v_po.id and not (product_id = any(v_seen));

  -- A sent order cut down to what's already in has nothing left to wait for (0126).
  if v_po.status = 'sent'
     and not exists (select 1 from po_lines where purchase_order_id = v_po.id and qty_received < qty_ordered) then
    update purchase_orders set status = 'closed', closed_at = now(), closed_by = auth.uid() where id = v_po.id;
  end if;

  return v_po.id;
end;
$function$;

comment on function save_purchase_order(uuid, uuid, jsonb, text, uuid) is
  'Admins: saves an order, delivered to a store (default: this register''s for a new one) (0161)';
revoke all on function save_purchase_order(uuid, uuid, jsonb, text, uuid) from public, anon;
grant execute on function save_purchase_order(uuid, uuid, jsonb, text, uuid) to authenticated;

-- Stock goes into the order's store (restated from 0129).
CREATE OR REPLACE FUNCTION public.receive_purchase_order(p_po_id uuid, p_lines jsonb, p_note text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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

  -- Stock goes into the order's store, whichever register checks it in (0161).
  insert into po_receipts (purchase_order_id, note, location_id)
  values (v_po.id, nullif(btrim(coalesce(p_note, '')), ''), v_po.location_id)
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
        insert into product_units (product_id, barcode, po_line_id, location_id)
        values (v_product.id, v_code, v_line.id, v_po.location_id);
      end loop;
    else
      insert into inventory_txns (txn_type, product_id, qty, unit_cost, note, location_id)
      values ('receive', v_product.id, v_qty, v_cost, 'PO-' || v_po.number, v_po.location_id)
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
$function$;
revoke all on function receive_purchase_order(uuid, jsonb, text) from public, anon;
grant execute on function receive_purchase_order(uuid, jsonb, text) to authenticated;

-- The emailed order ships to its store (restated from 0129).
CREATE OR REPLACE FUNCTION public.purchase_order_email_content(p_po_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_po        purchase_orders%rowtype;
  v_vendor    vendors%rowtype;
  v_settings  settings%rowtype;
  v_zone      text;
  v_label     text;
  v_date      text;
  v_address   text[];
  v_details   text[][] := '{}';  -- {label, value}
  v_line      record;
  v_total     numeric := 0;
  v_any_cost  boolean := false;
  v_rows_html text := '';
  v_text      text[] := '{}';
  v_html      text;
  i           integer;
begin
  select * into v_po from purchase_orders where id = p_po_id;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  select * into v_vendor from vendors where id = v_po.vendor_id;
  select * into v_settings from settings where id;
  v_zone := coalesce(v_settings.time_zone, 'UTC');
  v_label := 'PO-' || v_po.number;
  v_date := to_char(coalesce(v_po.sent_at, now()) at time zone v_zone, 'Mon FMDD, YYYY');

  select coalesce(array_agg(btrim(l) order by n), '{}') into v_address
    from unnest(string_to_array(coalesce(location_address(v_po.location_id), ''), E'\n')) with ordinality as a(l, n)
   where btrim(l) <> '';

  v_details := array[array['Vendor', v_vendor.name]];
  -- With several stores, the address above is the store it's delivered to (0161).
  if (select count(*) from locations where is_active) > 1 then
    v_details := v_details || array[array['Ship to', (select name from locations where id = v_po.location_id)]];
  end if;
  if v_vendor.contact_name is not null then
    v_details := v_details || array[array['Attention', v_vendor.contact_name]];
  end if;
  if v_vendor.account_number is not null then
    v_details := v_details || array[array['Our account', v_vendor.account_number]];
  end if;
  if v_vendor.terms is not null then
    v_details := v_details || array[array['Terms', v_vendor.terms]];
  end if;

  -- Header (text).
  v_text := v_text
    || coalesce(nullif(btrim(v_settings.shop_name), ''), 'Purchase order')
    || v_address
    || ''::text
    || ('Purchase order ' || v_label)
    || v_date;
  for i in 1 .. array_length(v_details, 1) loop
    v_text := v_text || (v_details[i][1] || ': ' || v_details[i][2]);
  end loop;
  v_text := v_text || ''::text;

  for v_line in
    select l.*, trim(coalesce(p.brand || ' ', '') || p.name) as product
      from po_lines l
      join products p on p.id = l.product_id
     where l.purchase_order_id = p_po_id
     order by l.line_no
  loop
    if v_line.unit_cost is not null then
      v_any_cost := true;
      v_total := v_total + v_line.qty_ordered * v_line.unit_cost;
    end if;
    v_rows_html := v_rows_html || format(
      E'<tr style="border-bottom:1px solid #ddd;"><td style="padding:4px 8px 4px 0;font-family:monospace;">%s</td>'
      || '<td style="padding:4px 8px 4px 0;">%s</td><td style="padding:4px 0;text-align:right;">%s</td>'
      || '<td style="padding:4px 0 4px 8px;text-align:right;">%s</td><td style="padding:4px 0 4px 8px;text-align:right;">%s</td></tr>\n',
      coalesce(html_escape(v_line.vendor_sku), ''),
      html_escape(v_line.product),
      trim_scale(v_line.qty_ordered),
      coalesce(receipt_dollars(v_line.unit_cost), ''),
      coalesce(receipt_dollars(v_line.qty_ordered * v_line.unit_cost), ''));
    v_text := v_text || (
      trim_scale(v_line.qty_ordered) || ' × ' || v_line.product
      || coalesce(' (' || v_line.vendor_sku || ')', '')
      || coalesce(' @ ' || receipt_dollars(v_line.unit_cost), ''));
  end loop;

  if v_any_cost then
    v_text := v_text || ''::text || ('Total: ' || receipt_dollars(v_total));
  end if;
  if v_po.note is not null then
    v_text := v_text || ''::text || ('Note: ' || v_po.note);
  end if;

  v_html := format(
    E'<!doctype html>\n'
    || E'<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Purchase order %s</title></head>\n'
    || E'<body style="margin:0;padding:16px;background:#ffffff;color:#000000;font-family:Helvetica,Arial,sans-serif;font-size:14px;">\n'
    || E'<div style="max-width:720px;margin:0 auto;">\n'
    || E'<table role="presentation" style="width:100%%;border-collapse:collapse;margin-bottom:20px;"><tr>\n'
    || E'<td style="vertical-align:top;">%s%s</td>\n'
    || E'<td style="vertical-align:top;text-align:right;"><div style="font-size:18px;font-weight:bold;">Purchase order %s</div><div>%s</div></td>\n'
    || E'</tr></table>\n'
    || E'<table role="presentation" style="border-collapse:collapse;margin-bottom:16px;">%s</table>\n'
    || E'<table style="width:100%%;border-collapse:collapse;">\n'
    || E'<thead><tr style="border-bottom:1px solid #000;text-align:left;">'
    || '<th style="padding:4px 8px 4px 0;">Vendor SKU</th><th style="padding:4px 8px 4px 0;">Item</th>'
    || '<th style="padding:4px 0;text-align:right;">Qty</th><th style="padding:4px 0 4px 8px;text-align:right;">Unit cost</th>'
    || E'<th style="padding:4px 0 4px 8px;text-align:right;">Total</th></tr></thead>\n'
    || E'<tbody>\n%s</tbody></table>\n%s%s</div>\n</body></html>',
    html_escape(v_label),
    coalesce('<h1 style="font-size:22px;margin:0 0 4px;">' || html_escape(nullif(btrim(v_settings.shop_name), '')) || '</h1>', ''),
    (select coalesce(string_agg('<div>' || html_escape(l) || '</div>', '' order by n), '')
       from unnest(v_address) with ordinality as a(l, n)),
    html_escape(v_label),
    html_escape(v_date),
    (select string_agg('<tr><td style="padding:2px 12px 2px 0;color:#555;">' || html_escape(v_details[n][1])
                       || '</td><td style="padding:2px 0;font-weight:bold;">' || html_escape(v_details[n][2]) || '</td></tr>', ''
                       order by n)
       from generate_series(1, array_length(v_details, 1)) as n),
    v_rows_html,
    case when v_any_cost then
      '<p style="text-align:right;font-weight:bold;margin:12px 0 0;">Total ' || receipt_dollars(v_total) || E'</p>\n'
    else '' end,
    coalesce('<p style="white-space:pre-line;border-top:1px solid #000;margin-top:16px;padding-top:8px;">'
             || html_escape(v_po.note) || E'</p>\n', ''));

  return jsonb_build_object('text', array_to_string(v_text, E'\n'), 'html', v_html);
end;
$function$;
revoke all on function purchase_order_email_content(uuid) from public, anon, authenticated;

-- 3. Reorder suggestions for a store -------------------------------------------------------------
drop function if exists report_reorder_suggestions(integer, text);
create or replace function report_reorder_suggestions(p_weeks integer, p_time_zone text, p_location_id uuid default null)
returns table(product_id uuid, product text, brand text, vendor_id uuid, vendor text, vendor_is_active boolean,
              vendor_sku text, is_serialized boolean, cost numeric, reorder_point integer, on_hand numeric,
              available numeric, on_order numeric, on_the_way numeric, other_stores numeric, sold numeric,
              suggested_qty numeric)
language plpgsql
stable
set search_path = public, pg_temp
as $$
#variable_conflict use_column
declare
  v_from timestamptz;
begin
  perform require_admin();
  if p_weeks is null or p_weeks < 1 or p_weeks > 52 then
    raise exception 'Choose between 1 and 52 weeks of sales' using errcode = '22023';
  end if;
  if p_time_zone is null or not is_time_zone(p_time_zone) then
    raise exception 'Unknown time zone: %', p_time_zone using errcode = '22023';
  end if;
  if p_location_id is not null and not exists (select 1 from locations where id = p_location_id) then
    raise exception 'Unknown store' using errcode = 'P0002';
  end if;
  -- From the start of the day N weeks ago, in the shop's time zone, to now.
  v_from := (((now() at time zone p_time_zone)::date - p_weeks * 7)::timestamp) at time zone p_time_zone;

  return query
  with sold_qty as (
    select sl.product_id as pid, sum(sl.qty)::numeric as qty
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where s.sold_at >= v_from and sl.product_id is not null
       and (p_location_id is null or s.location_id = p_location_id)
     group by sl.product_id
  ), returned_qty as (
    select sl.product_id as pid, sum(rl.qty)::numeric as qty
      from refund_lines rl
      join refunds r on r.id = rl.refund_id
      join sale_lines sl on sl.id = rl.sale_line_id
     where r.refunded_at >= v_from and sl.product_id is not null
       and (p_location_id is null or r.location_id = p_location_id)
     group by sl.product_id
  ), consumed_qty as (
    -- String used on string jobs leaves stock as a 'consume' entry, not a sale line.
    select t.product_id as pid, -sum(t.qty)::numeric as qty
      from inventory_txns t
     where t.txn_type = 'consume' and t.created_at >= v_from
       and (p_location_id is null or t.location_id = p_location_id)
     group by t.product_id
  ), ordered as (
    select l.product_id as pid, sum(l.qty_ordered - l.qty_received) as qty
      from po_lines l
      join purchase_orders o on o.id = l.purchase_order_id
     where o.status in ('draft', 'sent')
       and (p_location_id is null or o.location_id = p_location_id)
     group by l.product_id
  ), coming as (
    -- Sent from one store and not yet in at another (0160): part of the shop's
    -- stock, and on its way to this store.
    select w.product_id as pid, sum(w.qty) as qty
      from stock_on_the_way w
     where p_location_id is null or w.location_id = p_location_id
     group by w.product_id
  ), elsewhere as (
    select ls.product_id as pid, sum(greatest(ls.on_hand, 0)) as qty
      from location_stock ls
      join locations lo on lo.id = ls.location_id and lo.is_active
     where p_location_id is not null and ls.location_id <> p_location_id
     group by ls.product_id
  ), stock as (
    select pa.product_id as pid, pa.on_hand, pa.available, p.reorder_point as point
      from product_available pa
      join products p on p.id = pa.product_id
     where p_location_id is null
    union all
    select la.product_id, la.on_hand, la.available, ls.reorder_point
      from location_available la
      join location_stock ls on ls.product_id = la.product_id and ls.location_id = la.location_id
     where la.location_id = p_location_id
  ), low as (
    select p.id, p.brand, p.name, p.vendor_id, p.vendor_sku, p.is_serialized, p.cost, st.point,
           st.on_hand, st.available,
           coalesce(o.qty, 0) as on_order,
           coalesce(c.qty, 0) as on_the_way,
           coalesce(e.qty, 0) as other_stores,
           greatest(coalesce(sq.qty, 0) - coalesce(rq.qty, 0), 0) + greatest(coalesce(cq.qty, 0), 0) as sold
      from products p
      join stock st on st.pid = p.id
      left join ordered o on o.pid = p.id
      left join coming c on c.pid = p.id
      left join elsewhere e on e.pid = p.id
      left join sold_qty sq on sq.pid = p.id
      left join returned_qty rq on rq.pid = p.id
      left join consumed_qty cq on cq.pid = p.id
     where p.is_active
       and st.point is not null
       and (st.on_hand <= st.point or st.available <= st.point)
  )
  select l.id,
         trim(coalesce(l.brand, '') || ' ' || l.name),
         nullif(trim(l.brand), ''),
         l.vendor_id,
         v.name,
         v.is_active,
         l.vendor_sku,
         l.is_serialized,
         l.cost,
         l.point,
         l.on_hand,
         l.available,
         l.on_order,
         l.on_the_way,
         l.other_stores,
         l.sold,
         greatest(ceil(l.point + l.sold - l.available - l.on_order - l.on_the_way), 0)
    from low l
    left join vendors v on v.id = l.vendor_id
   order by v.name nulls last, l.vendor_id, l.brand nulls last, l.name, l.id;
end;
$$;
comment on function report_reorder_suggestions(integer, text, uuid) is
  'Admins: what to reorder, for a store or (null) the whole shop, counting what''s on order and on the way (0161)';
revoke all on function report_reorder_suggestions(integer, text, uuid) from public, anon;
grant execute on function report_reorder_suggestions(integer, text, uuid) to authenticated;

-- 4. Receiving outside an order (restated from 0154) ----------------------------------------------
CREATE OR REPLACE FUNCTION public.receive_stock(p_product_id uuid, p_qty numeric, p_unit_cost numeric, p_location text, p_note text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_id         uuid := gen_random_uuid();
  v_serialized boolean;
  v_name       text;
begin
  perform require_cents(p_unit_cost, 'Unit cost');
  perform require_half_units(p_qty, 'Quantity');
  if p_qty is null or p_qty <= 0 then
    raise exception 'Receive quantity must be positive';
  end if;
  -- Lock the product, as adjust_stock does, so a sale of it waits (0161).
  select is_serialized, trim(coalesce(brand || ' ', '') || name) into v_serialized, v_name
    from products where id = p_product_id
    for no key update;
  if not found then
    raise exception 'Unknown product_id %', p_product_id;
  end if;
  if v_serialized then
    raise exception '% is tracked by unit; receive each one with its own barcode', v_name;
  end if;
  insert into inventory_txns (id, txn_type, product_id, qty, unit_cost, location, note, location_id)
  values (v_id, 'receive', p_product_id, p_qty, p_unit_cost, nullif(trim(p_location),''), nullif(trim(p_note),''),
          current_location_id());
  return v_id;
end;
$function$;
revoke all on function receive_stock(uuid, numeric, numeric, text, text) from public, anon;
grant execute on function receive_stock(uuid, numeric, numeric, text, text) to authenticated;
