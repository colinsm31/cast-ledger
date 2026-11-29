-- =============================================================================
-- 0127_staff_receive_at_cost.sql — any staff member can enter the cost that
-- arrived (AceStock, Phase 4C review)
--
-- The user chose (2026-11-28) that employees change costs as well as prices:
-- staff already edit a product's cost on the product, so receiving against an
-- order no longer limits a different unit cost to admins.
--
-- receive_purchase_order is as in 0126 without that check. Re-runnable.
-- =============================================================================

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
  -- different orders for the same products) can't deadlock on their costs (0126).
  perform 1 from products
   where id in (select product_id from po_lines where purchase_order_id = v_po.id)
   order by id
   for update;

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
