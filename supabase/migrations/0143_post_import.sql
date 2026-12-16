-- =============================================================================
-- 0143_post_import.sql — posting a checked import (AceStock, Phase 6E)
--
-- post_import(batch, skip_errors) brings a staged batch (0142) into the shop
-- in one transaction:
--   1. adds the categories and fields the admin chose to add with it;
--   2. goes through the rows in file order, checking each again with the same
--      rules as the preview (so an earlier row's new product is matched by a
--      later row of the same racquet):
--        - new: the product is created, with its vendor (added if new), and
--          its stock received as "Import IMP-1001" at the file's cost; a
--          racquet's quantity becomes that many frames (barcodes added later
--          from the frame labels), a frame barcode one frame, in stock or a
--          demo;
--        - update: only the price, cost, reorder point, SKU, UPC and vendor
--          the file gives are changed, and a frame barcode not yet here is
--          added. Stock already here is never added to again, so posting the
--          same file twice changes nothing;
--      a dropdown choice the row uses that isn't on the list yet is added;
--   3. marks the batch posted with its totals.
-- Rows with errors stop the whole post unless skip_errors is set, when they
-- are left out (and stay listed as errors). Admins only; like the other
-- admin-only functions (e.g. lock_stock_count_for_admin), a server-side call
-- with no signed-in user (the service role) is let through, so 0142's
-- import_lock_batch is restated with that rule. Re-runnable.
-- =============================================================================

-- The admin who may run an import, and the batch, locked; staged only.
-- (0142, now letting a server-side call through like the other admin checks.)
create or replace function import_lock_batch(p_batch_id uuid)
returns import_batches
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_batch import_batches%rowtype;
begin
  perform require_staff();
  if auth.uid() is not null and not is_admin() then
    raise exception 'Only admins can import' using errcode = '42501';
  end if;
  -- One import at a time: two posting at once could both create the same product.
  perform pg_advisory_xact_lock(hashtext('acestock.import'));
  select * into v_batch from import_batches where id = p_batch_id for update;
  if not found then
    raise exception 'Unknown import %', p_batch_id;
  end if;
  if v_batch.status <> 'staged' then
    raise exception 'IMP-% is already %', v_batch.number, v_batch.status;
  end if;
  return v_batch;
end;
$$;

-- Adds the categories and fields a batch brings. Internal.
create or replace function import_add_categories_and_fields(p_batch import_batches)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_el  jsonb;
  v_cat uuid;
begin
  for v_el in select * from jsonb_array_elements(p_batch.new_categories) loop
    if not exists (select 1 from categories where lower(name) = lower(btrim(v_el ->> 'name'))) then
      insert into categories (name, sort_order, serialized_default)
      values (btrim(v_el ->> 'name'),
              coalesce((select max(sort_order) + 1 from categories), 0),
              coalesce((v_el ->> 'serialized')::boolean, false));
    end if;
  end loop;

  for v_el in select * from jsonb_array_elements(p_batch.new_attributes) loop
    select id into v_cat from categories where lower(name) = lower(btrim(v_el ->> 'category'));
    if v_cat is null then
      raise exception 'The new field % is for the category %, which isn''t set up',
        v_el ->> 'name', v_el ->> 'category';
    end if;
    insert into attribute_defs (category_id, name, value_type, unit, required, enum_values, sort_order)
    values (v_cat, v_el ->> 'name', v_el ->> 'value_type', nullif(btrim(v_el ->> 'unit'), ''), false,
            case when v_el ->> 'value_type' = 'enum' then '[]'::jsonb end,
            coalesce((select max(sort_order) + 1 from attribute_defs where category_id = v_cat), 1))
    on conflict (category_id, name) do nothing;
  end loop;
end;
$$;

-- Adds the dropdown choices a row uses that aren't on the list yet. Internal.
create or replace function import_add_enum_values(p_category_id uuid, p_attributes jsonb)
returns void
language sql
set search_path = public, pg_temp
as $$
  update attribute_defs a
     set enum_values = coalesce(a.enum_values, '[]'::jsonb) || to_jsonb(p_attributes ->> a.name)
   where a.category_id = p_category_id
     and a.value_type = 'enum'
     and nullif(btrim(p_attributes ->> a.name), '') is not null
     and not coalesce(a.enum_values, '[]'::jsonb) ? (p_attributes ->> a.name);
$$;

-- Posts one product row after it was checked; returns the product. Internal.
create or replace function import_post_product(p_batch import_batches, p_data jsonb, p_action text, p_target uuid)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_note        text := 'Import IMP-' || p_batch.number;
  v_category_id uuid := (select id from categories where lower(name) = lower(import_text(p_data -> 'category')));
  v_attrs       jsonb := coalesce(p_data -> 'attributes', '{}');
  v_price       numeric := import_number(p_data -> 'price');
  v_cost        numeric := import_number(p_data -> 'cost');
  v_qty         numeric := import_number(p_data -> 'qty');
  v_reorder     integer := import_number(p_data -> 'reorder_point')::integer;
  v_sku         text := import_text(p_data -> 'sku');
  v_barcode     text := import_text(p_data -> 'barcode');
  v_vendor_name text := import_text(p_data -> 'vendor');
  v_vendor_sku  text := import_text(p_data -> 'vendor_sku');
  v_frame       text := import_text(p_data -> 'frame_barcode');
  v_frame_status text := coalesce(import_text(p_data -> 'frame_status'), 'in_stock');
  v_vendor_id   uuid;
  v_product_id  uuid := p_target;
  v_serialized  boolean;
begin
  perform import_add_enum_values(v_category_id, v_attrs);

  if v_vendor_name is not null then
    select id into v_vendor_id from vendors where lower(btrim(name)) = lower(v_vendor_name);
    if v_vendor_id is null then
      insert into vendors (name) values (v_vendor_name) returning id into v_vendor_id;
    end if;
  end if;

  if v_product_id is null then
    insert into products (category_id, brand, name, description, attributes, sell_price, cost,
                          reorder_point, sku, barcode, vendor_id, vendor_sku)
    values (v_category_id, import_text(p_data -> 'brand'), import_text(p_data -> 'name'),
            import_text(p_data -> 'description'), v_attrs, v_price, v_cost, v_reorder, v_sku, v_barcode,
            v_vendor_id, v_vendor_sku)
    returning id, is_serialized into v_product_id, v_serialized;

    if not v_serialized and coalesce(v_qty, 0) > 0 then
      perform receive_stock(v_product_id, v_qty, v_cost, null, v_note);
    elsif v_serialized and v_frame is null and coalesce(v_qty, 0) > 0 then
      insert into product_units (product_id, status, note)
      select v_product_id, 'in_stock', v_note from generate_series(1, v_qty::integer);
    end if;
  elsif p_action = 'update' then
    update products
       set sell_price    = coalesce(v_price, sell_price),
           cost          = coalesce(v_cost, cost),
           reorder_point = coalesce(v_reorder, reorder_point),
           sku           = coalesce(v_sku, sku),
           barcode       = coalesce(v_barcode, barcode),
           vendor_id     = coalesce(v_vendor_id, vendor_id),
           vendor_sku    = coalesce(v_vendor_sku, vendor_sku)
     where id = v_product_id;
  end if;

  if v_frame is not null and not exists (
       select 1 from product_units u
        where u.product_id = v_product_id and barcode_canonical(u.barcode) = barcode_canonical(v_frame)) then
    insert into product_units (product_id, barcode, status, note)
    values (v_product_id, v_frame, v_frame_status, v_note);
  end if;

  return v_product_id;
end;
$$;

create or replace function post_import(p_batch_id uuid, p_skip_errors boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_batch   import_batches%rowtype;
  v_row     import_rows%rowtype;
  v_check   record;
  v_errors  integer;
  v_summary jsonb;
begin
  -- Check every row first (and lock the batch); refuse while rows have errors
  -- unless they're to be left out.
  v_summary := preview_import(p_batch_id);
  v_errors := (v_summary ->> 'error')::integer;
  if v_errors > 0 and not coalesce(p_skip_errors, false) then
    raise exception '% row% of this import can''t be brought in; fix them or leave them out',
      v_errors, case when v_errors = 1 then '' else 's' end;
  end if;

  select * into v_batch from import_batches where id = p_batch_id;
  perform import_add_categories_and_fields(v_batch);

  for v_row in select * from import_rows where batch_id = p_batch_id and action <> 'error' order by row_no loop
    -- Checked again now that earlier rows (and the new categories) are in.
    select * into v_check from import_check_product(v_batch, v_row.data);
    if v_check.action = 'error' then
      raise exception 'Row %: %', v_row.row_no, v_check.message;
    end if;
    update import_rows
       set action = v_check.action,
           message = v_check.message,
           target_id = import_post_product(v_batch, v_row.data, v_check.action, v_check.target_id)
     where batch_id = p_batch_id and row_no = v_row.row_no;
  end loop;

  select jsonb_build_object(
           'new',    count(*) filter (where action = 'new'),
           'update', count(*) filter (where action = 'update'),
           'skip',   count(*) filter (where action = 'skip'),
           'error',  count(*) filter (where action = 'error'))
    into v_summary
    from import_rows where batch_id = p_batch_id;
  update import_batches
     set status = 'posted', posted_by = auth.uid(), posted_at = now(), summary = v_summary
   where id = p_batch_id;
  return v_summary;
end;
$$;

comment on function post_import(uuid, boolean) is
  'Brings a staged import into the shop in one go: new categories and fields, new and updated products, their stock and frames. Admins only (0143).';

revoke all on function import_lock_batch(uuid), import_add_categories_and_fields(import_batches),
  import_add_enum_values(uuid, jsonb), import_post_product(import_batches, jsonb, text, uuid)
  from public, anon, authenticated;
revoke all on function post_import(uuid, boolean) from public, anon;
grant execute on function post_import(uuid, boolean) to authenticated;
