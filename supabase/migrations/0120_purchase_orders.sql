-- =============================================================================
-- 0120_purchase_orders.sql — purchase orders to vendors (AceStock, Phase 4C)
--
-- Adds:
--   1. purchase_orders — one order to one vendor, numbered PO-1001, PO-1002…
--      Stored statuses: draft → sent → closed, or cancelled. Whether a sent
--      order is partly or fully received is worked out from its lines.
--   2. po_lines — what's ordered: one line per product, with the quantity, the
--      unit cost and the vendor's SKU as entered on the order. qty_received
--      counts what's come in (receiving against the order arrives in 0121).
--   3. save_purchase_order(id, vendor, lines, note) — create an order, or edit
--      a draft or sent one. A line already partly received can't drop below
--      what's in, or be removed. Admins only.
--   4. set_purchase_order_status(id, action) — 'send', 'close' (stop waiting
--      for the rest of a partly received order) or 'cancel' (nothing
--      received yet). Admins only.
--
-- Everyone signed in reads orders (staff receive against them); they change
-- only through the two functions. Re-runnable.
-- =============================================================================

-- 1. Purchase orders -----------------------------------------------------------
create sequence if not exists purchase_order_number_seq start with 1001;

create table if not exists purchase_orders (
  id          uuid primary key default gen_random_uuid(),
  number      integer not null unique default nextval('purchase_order_number_seq'),
  vendor_id   uuid not null references vendors (id),
  status      text not null default 'draft' check (status in ('draft', 'sent', 'closed', 'cancelled')),
  note        text check (char_length(note) <= 1000),
  created_by  uuid default auth.uid() references profiles (id),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  sent_at     timestamptz,
  sent_by     uuid references profiles (id),
  closed_at   timestamptz,
  closed_by   uuid references profiles (id),
  constraint ck_purchase_orders_sent check (status = 'draft' or status = 'cancelled' or sent_at is not null),
  constraint ck_purchase_orders_closed check ((status in ('closed', 'cancelled')) = (closed_at is not null))
);
alter sequence purchase_order_number_seq owned by purchase_orders.number;
comment on table purchase_orders is 'An order to a vendor, numbered PO-<number> (0120)';
create index if not exists idx_purchase_orders_vendor on purchase_orders (vendor_id, created_at desc);
create index if not exists idx_purchase_orders_open on purchase_orders (created_at desc) where status in ('draft', 'sent');

drop trigger if exists trg_purchase_orders_updated_at on purchase_orders;
create trigger trg_purchase_orders_updated_at before update on purchase_orders
  for each row execute function set_updated_at();

alter table purchase_orders enable row level security;
drop policy if exists purchase_orders_staff_select on purchase_orders;
create policy purchase_orders_staff_select on purchase_orders for select to authenticated using (is_staff());
revoke all on purchase_orders from anon, authenticated;
grant select on purchase_orders to authenticated;
revoke all on sequence purchase_order_number_seq from anon, authenticated;

drop trigger if exists trg_enforce_staff_writer on purchase_orders;
create trigger trg_enforce_staff_writer before insert or update or delete on purchase_orders
  for each statement execute function enforce_staff_writer();

-- 2. Lines ----------------------------------------------------------------------
create table if not exists po_lines (
  id                 uuid primary key default gen_random_uuid(),
  purchase_order_id  uuid not null references purchase_orders (id) on delete cascade,
  line_no            integer not null check (line_no > 0),
  product_id         uuid not null references products (id),
  vendor_sku         text check (vendor_sku is null or char_length(btrim(vendor_sku)) between 1 and 60),
  qty_ordered        numeric(14, 3) not null check (qty_ordered > 0 and qty_ordered <= 99999),
  unit_cost          numeric(12, 2) check (unit_cost >= 0 and unit_cost <> 'NaN'),
  qty_received       numeric(14, 3) not null default 0 check (qty_received >= 0),
  constraint ck_po_lines_received check (qty_received <= qty_ordered),
  constraint uq_po_lines_product unique (purchase_order_id, product_id)
);
comment on table po_lines is 'What a purchase order asks for, and how much has come in (0120)';
create index if not exists idx_po_lines_product on po_lines (product_id);

alter table po_lines enable row level security;
drop policy if exists po_lines_staff_select on po_lines;
create policy po_lines_staff_select on po_lines for select to authenticated using (is_staff());
revoke all on po_lines from anon, authenticated;
grant select on po_lines to authenticated;

drop trigger if exists trg_enforce_staff_writer on po_lines;
create trigger trg_enforce_staff_writer before insert or update or delete on po_lines
  for each statement execute function enforce_staff_writer();

-- 3. Internal: only admins manage purchase orders --------------------------------
create or replace function require_purchasing_admin()
returns void
language plpgsql
stable
set search_path = public, pg_temp
as $$
begin
  perform require_staff();
  if auth.uid() is not null and not is_admin() then
    raise exception 'Only an admin can create or change purchase orders' using errcode = '42501';
  end if;
end;
$$;
revoke all on function require_purchasing_admin() from public, anon, authenticated;

-- 4. save_purchase_order ----------------------------------------------------------
-- p_lines: [{"product_id": …, "qty": 6, "unit_cost": 12.50, "vendor_sku": "AB-1"}, …]
-- in the order they're shown. Returns the order's id.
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
    if jsonb_typeof(v_line) <> 'object' or jsonb_typeof(v_line -> 'product_id') <> 'string' then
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

    if jsonb_typeof(v_line -> 'qty') <> 'number' then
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

-- 5. set_purchase_order_status ------------------------------------------------------
create or replace function set_purchase_order_status(p_po_id uuid, p_action text)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_po        purchase_orders%rowtype;
  v_received  boolean;
begin
  perform require_purchasing_admin();
  select * into v_po from purchase_orders where id = p_po_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  v_received := exists (select 1 from po_lines where purchase_order_id = v_po.id and qty_received > 0);

  if v_po.status in ('closed', 'cancelled') then
    raise exception 'PO-% is already %', v_po.number, v_po.status using errcode = '22023';
  end if;

  case p_action
    when 'send' then
      if v_po.status = 'draft' then
        update purchase_orders set status = 'sent', sent_at = now(), sent_by = auth.uid() where id = v_po.id;
      end if;
      return 'sent';
    when 'close' then
      if not v_received then
        raise exception 'Nothing has been received on PO-%; cancel it instead', v_po.number using errcode = '22023';
      end if;
      update purchase_orders set status = 'closed', closed_at = now(), closed_by = auth.uid() where id = v_po.id;
      return 'closed';
    when 'cancel' then
      if v_received then
        raise exception 'Items have been received on PO-%; close it instead', v_po.number using errcode = '22023';
      end if;
      update purchase_orders set status = 'cancelled', closed_at = now(), closed_by = auth.uid() where id = v_po.id;
      return 'cancelled';
    else
      raise exception 'Unknown purchase order action: %', p_action using errcode = '22023';
  end case;
end;
$$;
revoke all on function set_purchase_order_status(uuid, text) from public, anon;
grant execute on function set_purchase_order_status(uuid, text) to authenticated;
