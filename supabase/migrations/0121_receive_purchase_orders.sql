-- =============================================================================
-- 0121_receive_purchase_orders.sql — receiving a shipment against its purchase
-- order (AceStock, Phase 4C)
--
-- Adds:
--   1. po_receipts / po_receipt_lines — each delivery checked in against an
--      order: who, when, and per line how many came in at what unit cost (and
--      the stock entry it made).
--   2. product_units.po_line_id — the order line a racquet came in on.
--   3. receive_purchase_order(order, lines, note) — any staff member checks in
--      what arrived on a sent order:
--        • counted stock goes on the stock ledger as a receipt at its cost;
--        • a racquet line takes one barcode per frame (blank = label it
--          later), each becoming a unit in stock;
--        • nothing beyond what's still open on a line is taken;
--        • the order's unit cost is used; only an admin can enter another;
--        • the product's cost becomes the latest received cost;
--        • the order closes itself once nothing is left open.
--   4. save_purchase_order (0120) again, the same but for one fix: a line with
--      no product or no quantity at all is refused with a message, instead of
--      slipping past the check (a missing key isn't "not a number" in SQL;
--      it's unknown) and failing on a not-null column.
--
-- Receipts are read by everyone signed in and written only by the function.
-- Re-runnable.
-- =============================================================================

-- 1. Receipts --------------------------------------------------------------------
create table if not exists po_receipts (
  id                 uuid primary key default gen_random_uuid(),
  purchase_order_id  uuid not null references purchase_orders (id),
  received_at        timestamptz not null default now(),
  received_by        uuid default auth.uid() references profiles (id),
  note               text check (char_length(note) <= 500)
);
comment on table po_receipts is 'A delivery checked in against a purchase order (0121)';
create index if not exists idx_po_receipts_order on po_receipts (purchase_order_id, received_at);

create table if not exists po_receipt_lines (
  id                uuid primary key default gen_random_uuid(),
  po_receipt_id     uuid not null references po_receipts (id),
  po_line_id        uuid not null references po_lines (id),
  qty               numeric(14, 3) not null check (qty > 0),
  unit_cost         numeric(12, 2) check (unit_cost >= 0),
  inventory_txn_id  uuid references inventory_txns (id)
);
comment on table po_receipt_lines is 'How much of one order line came in on a delivery, at what cost (0121)';
create index if not exists idx_po_receipt_lines_receipt on po_receipt_lines (po_receipt_id);
create index if not exists idx_po_receipt_lines_line on po_receipt_lines (po_line_id);

alter table po_receipts enable row level security;
alter table po_receipt_lines enable row level security;
drop policy if exists po_receipts_staff_select on po_receipts;
drop policy if exists po_receipt_lines_staff_select on po_receipt_lines;
create policy po_receipts_staff_select on po_receipts for select to authenticated using (is_staff());
create policy po_receipt_lines_staff_select on po_receipt_lines for select to authenticated using (is_staff());
revoke all on po_receipts, po_receipt_lines from anon, authenticated;
grant select on po_receipts, po_receipt_lines to authenticated;

drop trigger if exists trg_enforce_staff_writer on po_receipts;
create trigger trg_enforce_staff_writer before insert or update or delete on po_receipts
  for each statement execute function enforce_staff_writer();
drop trigger if exists trg_enforce_staff_writer on po_receipt_lines;
create trigger trg_enforce_staff_writer before insert or update or delete on po_receipt_lines
  for each statement execute function enforce_staff_writer();

-- 2. The order line a unit came in on ----------------------------------------------
alter table product_units add column if not exists po_line_id uuid references po_lines (id);
comment on column product_units.po_line_id is 'The purchase order line this unit was received on (0121)';
create index if not exists idx_product_units_po_line on product_units (po_line_id) where po_line_id is not null;

-- 3. receive_purchase_order ----------------------------------------------------------
-- p_lines: [{"po_line_id": …, "qty": 4, "unit_cost": 7.50}                 counted stock
--           {"po_line_id": …, "barcodes": ["RQ-1", "", "RQ-3"]}]           racquets
-- unit_cost may be left out (the order's cost is used). Lines with nothing
-- received can be left out or sent with qty 0. Returns the receipt's id.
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

  insert into po_receipts (purchase_order_id, note)
  values (v_po.id, nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_receipt;

  for v_el in select value from jsonb_array_elements(p_lines) loop
    if jsonb_typeof(v_el) <> 'object' or jsonb_typeof(v_el -> 'po_line_id') is distinct from 'string' then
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
      select coalesce(array_agg(nullif(btrim(coalesce(value #>> '{}', '')), '') order by ordinality), '{}')
        into v_codes
        from jsonb_array_elements(v_el -> 'barcodes') with ordinality;
      v_qty := cardinality(v_codes);
      if (select count(*) from unnest(v_codes) c where c is not null)
         <> (select count(distinct c) from unnest(v_codes) c where c is not null) then
        raise exception 'The same barcode was scanned twice for %', v_name using errcode = '22023';
      end if;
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

    -- The order's cost, unless an admin enters another.
    if jsonb_typeof(v_el -> 'unit_cost') = 'number' then
      v_cost := (v_el ->> 'unit_cost')::numeric;
      perform require_cents(v_cost, 'Unit cost');
      if v_cost < 0 then
        raise exception 'The unit cost of % can''t be negative', v_name using errcode = '22023';
      end if;
      if v_cost is distinct from v_line.unit_cost and auth.uid() is not null and not is_admin() then
        raise exception 'Only an admin can change a cost while receiving' using errcode = '42501';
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

-- 4. save_purchase_order: a line missing its product or quantity -------------------
create or replace function save_purchase_order(
  p_po_id     uuid,
  p_vendor_id uuid,
  p_lines     jsonb,
  p_note      text
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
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
begin
  perform require_purchasing_admin();

  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one product to the order' using errcode = '22023';
  end if;

  select * into v_vendor from vendors where id = p_vendor_id;
  if not found then
    raise exception 'Choose a vendor for the order' using errcode = '22023';
  end if;

  if p_po_id is null then
    if not v_vendor.is_active then
      raise exception '% is inactive; make it active to order from it', v_vendor.name using errcode = '22023';
    end if;
    insert into purchase_orders (vendor_id, note) values (p_vendor_id, v_note)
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
    update purchase_orders set vendor_id = p_vendor_id, note = v_note where id = v_po.id;
  end if;

  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_no := v_no + 1;
    if jsonb_typeof(v_line) <> 'object' or jsonb_typeof(v_line -> 'product_id') is distinct from 'string' then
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
    elsif v_line ? 'unit_cost' and jsonb_typeof(v_line -> 'unit_cost') <> 'null' then
      raise exception 'Line %: the unit cost must be a number', v_no using errcode = '22023';
    else
      v_cost := null;
    end if;
    v_sku := nullif(btrim(coalesce(v_line ->> 'vendor_sku', '')), '');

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

  return v_po.id;
end;
$$;
revoke all on function save_purchase_order(uuid, uuid, jsonb, text) from public, anon;
grant execute on function save_purchase_order(uuid, uuid, jsonb, text) to authenticated;
