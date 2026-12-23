-- =============================================================================
-- 0163_import_by_location.sql — bringing in a store's stock (AceStock, Phase 6D)
--
--   1. An import batch records the store its stock goes to: this register's
--      by default, or one chosen (location_id can be set when the batch is
--      made; it must be a store in use).
--   2. Stock, frames and demo frames land at the batch's store, whichever
--      register posts it.
--   3. Opening stock with several stores: a product already here gets the
--      file's quantity at the batch's store only if it has no history there
--      (no stock movements, no frames). With one store nothing changes: stock
--      already here is never added to again.
-- Re-runnable.
-- =============================================================================

-- 1. The batch's store -----------------------------------------------------------------------
grant insert (location_id) on import_batches to authenticated;
drop policy if exists import_batches_admin_insert on import_batches;
create policy import_batches_admin_insert on import_batches for insert to authenticated
  with check (is_admin() and status = 'staged'
              and exists (select 1 from locations l where l.id = location_id and l.is_active));

-- " at Eastside" while several stores are in use, else nothing. Internal.
create or replace function import_store_phrase(p_batch import_batches)
returns text
language sql
stable
set search_path = public, pg_temp
as $$
  select case when (select count(*) from locations where is_active) > 1
              then ' at ' || (select name from locations where id = p_batch.location_id)
              else '' end;
$$;
revoke all on function import_store_phrase(import_batches) from public, anon, authenticated;

-- Whether a product already here takes the file's quantity as opening stock
-- at the batch's store: only with several stores, and only if it has no
-- history there. Internal.
create or replace function import_opening_stock_here(p_batch import_batches, p_product_id uuid)
returns boolean
language sql
stable
set search_path = public, pg_temp
as $$
  select (select count(*) from locations where is_active) > 1
     and not exists (select 1 from inventory_txns where product_id = p_product_id and location_id = p_batch.location_id)
     and not exists (select 1 from product_units where product_id = p_product_id and location_id = p_batch.location_id);
$$;
revoke all on function import_opening_stock_here(import_batches, uuid) from public, anon, authenticated;

-- Opening stock at the batch's store: a receipt for a counted product, or
-- that many frames for a racquet. Internal.
create or replace function import_opening_stock(p_batch import_batches, p_product_id uuid, p_serialized boolean,
                                                p_qty numeric, p_cost numeric, p_frame_status text, p_note text)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if coalesce(p_qty, 0) <= 0 then
    return;
  end if;
  if p_serialized then
    insert into product_units (product_id, status, note, location_id)
    select p_product_id, p_frame_status, p_note, p_batch.location_id from generate_series(1, p_qty::integer);
  else
    insert into inventory_txns (txn_type, product_id, qty, unit_cost, note, location_id)
    values ('receive', p_product_id, p_qty, p_cost, p_note, p_batch.location_id);
  end if;
end;
$$;
revoke all on function import_opening_stock(import_batches, uuid, boolean, numeric, numeric, text, text)
  from public, anon, authenticated;

-- 2. Checking and posting a product row (restated from 0149) ----------------------------------
CREATE OR REPLACE FUNCTION public.import_check_product(p_batch import_batches, p_data jsonb, OUT action text, OUT message text, OUT target_id uuid)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_notes       text[] := '{}';
  v_cat_name    text := import_text(p_data -> 'category');
  v_cat         record;
  v_name        text := import_text(p_data -> 'name');
  v_brand       text := import_text(p_data -> 'brand');
  v_sku         text := import_text(p_data -> 'sku');
  v_barcode     text := import_text(p_data -> 'barcode');
  v_vendor      text := import_text(p_data -> 'vendor');
  v_vendor_sku  text := import_text(p_data -> 'vendor_sku');
  v_frame       text := import_text(p_data -> 'frame_barcode');
  v_frame_status text := coalesce(import_text(p_data -> 'frame_status'), 'in_stock');
  v_price       numeric := import_number(p_data -> 'price');
  v_cost        numeric := import_number(p_data -> 'cost');
  v_qty         numeric := import_number(p_data -> 'qty');
  v_reorder     numeric := import_number(p_data -> 'reorder_point');
  v_attrs       jsonb := coalesce(p_data -> 'attributes', '{}');
  v_fields      jsonb;
  v_key         text;
  v_value       jsonb;
  v_def         jsonb;
  v_owner       text;
  v_product     products%rowtype;
  v_on_hand     numeric;
  v_frames      integer;
  v_unit        uuid;
  v_demo_now    integer;
  v_vendor_id   uuid;
  v_changes     text[] := '{}';
  v_at          text := import_store_phrase(p_batch);
begin
  -- Plain mistakes first: these rows can't be posted.
  if v_cat_name is null then
    action := 'error'; message := 'No category'; return;
  end if;
  select * into v_cat from import_category(p_batch, v_cat_name);
  if not v_cat.is_known then
    action := 'error';
    message := format('Category "%s" isn''t set up: choose one of yours or add it', v_cat_name);
    return;
  end if;
  if v_name is null then
    action := 'error'; message := 'No product name'; return;
  end if;
  if char_length(v_name) > 200 or char_length(coalesce(v_brand, '')) > 100 then
    action := 'error'; message := 'Name or brand is too long'; return;
  end if;
  if jsonb_typeof(v_attrs) <> 'object' then
    action := 'error'; message := 'Fields aren''t readable'; return;
  end if;
  if v_price = 'NaN' or v_cost = 'NaN' or v_qty = 'NaN' or v_reorder = 'NaN' then
    action := 'error';
    message := 'Not a number: ' || concat_ws(', ',
      case when v_price = 'NaN' then format('price "%s"', import_text(p_data -> 'price')) end,
      case when v_cost = 'NaN' then format('cost "%s"', import_text(p_data -> 'cost')) end,
      case when v_qty = 'NaN' then format('quantity "%s"', import_text(p_data -> 'qty')) end,
      case when v_reorder = 'NaN' then format('reorder point "%s"', import_text(p_data -> 'reorder_point')) end);
    return;
  end if;
  if v_price < 0 or v_cost < 0 or v_qty < 0 or v_reorder < 0 then
    action := 'error'; message := 'Price, cost, quantity and reorder point can''t be below zero'; return;
  end if;
  if v_price <> round(v_price, 2) or v_cost <> round(v_cost, 2) then
    action := 'error'; message := 'Price and cost must be in whole cents'; return;
  end if;
  if v_price > 9999999999.99 or v_cost > 9999999999.99 or v_qty > 1000000 or v_reorder > 1000000 then
    action := 'error'; message := 'A price, cost, quantity or reorder point is too big: check the column'; return;
  end if;
  if v_reorder <> trunc(v_reorder) then
    action := 'error'; message := 'The reorder point must be a whole number'; return;
  end if;
  if v_cat.serialized and v_qty <> trunc(v_qty) then
    action := 'error'; message := format('%s are counted one by one: the quantity must be a whole number', v_cat_name); return;
  end if;
  if v_cat.serialized and v_qty > 1000 then
    action := 'error'; message := 'More than 1,000 frames on one row: check the quantity column'; return;
  end if;
  if not v_cat.serialized and v_qty * 2 <> trunc(v_qty * 2) then
    action := 'error'; message := 'The quantity must be whole or a half'; return;
  end if;
  if v_frame is not null and not v_cat.serialized then
    action := 'error'; message := format('%s aren''t tracked one by one, so they have no frame barcodes', v_cat_name); return;
  end if;
  if v_frame_status not in ('in_stock', 'demo') then
    action := 'error'; message := 'A frame is either in stock or a demo'; return;
  end if;
  if v_frame_status = 'demo' and not v_cat.serialized then
    action := 'error'; message := format('%s aren''t tracked one by one, so they can''t be demos', v_cat_name); return;
  end if;
  if v_vendor is not null and char_length(v_vendor) > 100 then
    action := 'error'; message := 'The vendor name is too long'; return;
  end if;
  if v_vendor_sku is not null and char_length(v_vendor_sku) > 60 then
    action := 'error'; message := 'The vendor SKU is too long'; return;
  end if;

  -- Every field must be one the category has (or the batch adds), with a
  -- usable value; a new choice for a dropdown is added when posting.
  v_fields := import_category_fields(p_batch, v_cat.category_id, v_cat_name);
  for v_key, v_value in select * from jsonb_each(v_attrs) loop
    v_def := v_fields -> v_key;
    if v_def is null then
      action := 'error'; message := format('%s has no field "%s"', v_cat_name, v_key); return;
    end if;
    if jsonb_typeof(v_value) not in ('string', 'number', 'boolean') then
      action := 'error'; message := format('"%s" isn''t a single value', v_key); return;
    end if;
    if v_def ->> 'value_type' = 'number' and import_number(v_value) = 'NaN' then
      action := 'error'; message := format('%s isn''t a number: "%s"', v_key, v_value #>> '{}'); return;
    end if;
    if v_def ->> 'value_type' = 'bool' and import_text(v_value) is not null and import_bool(v_value) is null then
      action := 'error'; message := format('%s isn''t yes or no: "%s"', v_key, v_value #>> '{}'); return;
    end if;
    if v_def ->> 'value_type' = 'enum' and import_text(v_value) is not null
       and not (v_def -> 'enum_values') ? import_text(v_value) then
      v_notes := v_notes || format('adds "%s" to %s', import_text(v_value), v_key);
    end if;
  end loop;
  -- Compared and saved the way the product page saves them: numbers as
  -- numbers, yes/no as true/false.
  v_attrs := import_typed_attributes(v_fields, v_attrs);

  target_id := import_product_match(v_cat.category_id, v_brand, v_name, v_attrs, v_sku, v_barcode);

  -- Found by name alone, and more than one product has that name: which one
  -- is meant can't be told.
  if target_id is not null
     and not exists (select 1 from products p where p.id = target_id
                       and (p.sku = v_sku or barcode_canonical(p.barcode) = barcode_canonical(v_barcode)))
     and (select count(*) from import_product_name_matches(v_cat.category_id, v_brand, v_name, v_attrs, v_sku, v_barcode)) > 1 then
    target_id := null;
    action := 'error'; message := 'More than one product here has this name: add a column with the UPC or SKU'; return;
  end if;

  -- A code already on something else can't be used again.
  if v_barcode is not null then
    v_owner := barcode_owner(v_barcode, 'products', target_id);
    if v_owner is not null then
      action := 'error'; message := format('UPC %s is already %s', v_barcode, v_owner); return;
    end if;
  end if;
  if v_sku is not null and exists (select 1 from products p where p.sku = v_sku and p.id is distinct from target_id) then
    action := 'error'; message := format('SKU %s is already another product''s', v_sku); return;
  end if;
  if v_frame is not null then
    -- The product's own frame with this barcode is no clash (it's already here).
    select u.id into v_unit from product_units u
     where u.product_id = target_id and barcode_canonical(u.barcode) = barcode_canonical(v_frame);
    v_owner := barcode_owner(v_frame, 'product_units', v_unit);
    if v_owner is not null then
      action := 'error'; message := format('Frame barcode %s is already %s', v_frame, v_owner); return;
    end if;
  end if;

  if target_id is null then
    if exists (select 1 from import_product_name_matches(v_cat.category_id, v_brand, v_name, v_attrs, null, null)) then
      v_notes := array['same name as a product here, but a different UPC or SKU']::text[] || v_notes;
    end if;
    if exists (select 1 from jsonb_array_elements(p_batch.new_categories) n
                where lower(btrim(n ->> 'name')) = lower(v_cat_name)) then
      v_notes := array[format('in the new category %s', v_cat_name)] || v_notes;
    end if;
    -- Required fields only bind a new product.
    for v_key in select key from jsonb_each(v_fields) where (value ->> 'required')::boolean loop
      if import_text(v_attrs -> v_key) is null then
        action := 'error'; message := format('%s needs %s', v_cat_name, v_key); return;
      end if;
    end loop;
    action := 'new';
    v_frames := case when v_frame is not null then 1 else coalesce(v_qty, 0)::integer end;
    message := concat_ws(' · ',
      'New product',
      case when v_cat.serialized and v_frames > 0
           then format('%s frame%s%s', v_frames, case when v_frames = 1 then '' else 's' end,
                       case when v_frame_status = 'demo' then ' (demo)' else '' end)
           when not v_cat.serialized and coalesce(v_qty, 0) > 0 then format('%s on hand', trim_scale(v_qty)) end
        || v_at,
      case when v_vendor is not null and not exists (select 1 from vendors where lower(btrim(name)) = lower(v_vendor))
           then format('adds vendor %s', v_vendor) end,
      nullif(array_to_string(v_notes, ' · '), ''));
    return;
  end if;

  -- An existing product: only what the file changes. A UPC or SKU that
  -- belongs to a product in another category is a mix-up, not an update.
  select * into v_product from products where id = target_id;
  if v_product.category_id is distinct from v_cat.category_id then
    action := 'error';
    message := format('%s is %s in %s, not %s',
                      coalesce('UPC ' || v_barcode, 'SKU ' || v_sku),
                      trim(coalesce(v_product.brand || ' ', '') || v_product.name),
                      (select name from categories where id = v_product.category_id), v_cat_name);
    target_id := null;
    return;
  end if;
  -- A SKU match whose UPC differs: the product's own UPC is never replaced.
  if v_barcode is not null and barcode_canonical(v_product.barcode) <> barcode_canonical(v_barcode) then
    action := 'error';
    message := format('SKU %s is %s, which has UPC %s, not %s', v_sku,
                      trim(coalesce(v_product.brand || ' ', '') || v_product.name), v_product.barcode, v_barcode);
    target_id := null;
    return;
  end if;
  v_notes := '{}';  -- new dropdown choices only come with a new product
  if v_price is not null and v_price is distinct from v_product.sell_price then
    v_changes := v_changes || format('price %s → %s', coalesce(v_product.sell_price::text, 'none'), v_price);
  end if;
  if v_cost is not null and v_cost is distinct from v_product.cost then
    v_changes := v_changes || format('cost %s → %s', coalesce(v_product.cost::text, 'none'), v_cost);
  end if;
  if v_reorder is not null and v_reorder::integer is distinct from v_product.reorder_point then
    v_changes := v_changes || format('reorder point %s → %s', coalesce(v_product.reorder_point::text, 'none'), v_reorder);
  end if;
  if v_sku is not null and v_sku is distinct from v_product.sku then
    v_changes := v_changes || format('SKU %s', v_sku);
  end if;
  if v_barcode is not null and v_product.barcode is null then
    v_changes := v_changes || format('UPC %s', v_barcode);
  end if;
  if v_vendor is not null then
    -- A vendor that isn't here yet is added, so it's a change too.
    select id into v_vendor_id from vendors where lower(btrim(name)) = lower(v_vendor);
    if v_vendor_id is null or v_product.vendor_id is distinct from v_vendor_id then
      v_changes := v_changes || format('vendor %s', v_vendor);
    end if;
  end if;
  if v_vendor_sku is not null and v_vendor_sku is distinct from v_product.vendor_sku then
    v_changes := v_changes || format('vendor SKU %s', v_vendor_sku);
  end if;
  if v_frame is not null and v_unit is null then
    v_changes := v_changes || (format('adds frame %s%s', v_frame, case when v_frame_status = 'demo' then ' (demo)' else '' end) || v_at);
  end if;
  -- Demo frames (0145) are brought up to the file's count, never past it, so
  -- a demo list for models already for sale adds its demos once. A demo out
  -- with a customer ('assigned') still counts. Counted at the batch's store (0163).
  if v_cat.serialized and v_frame is null and v_frame_status = 'demo' and v_qty is not null then
    select count(*) into v_demo_now from product_units
     where product_id = target_id and status in ('demo', 'assigned') and location_id = p_batch.location_id;
    if v_qty > v_demo_now then
      v_changes := v_changes || (format('adds %s demo frame%s', v_qty - v_demo_now, case when v_qty - v_demo_now = 1 then '' else 's' end)
                                 || v_at);
    end if;
  end if;

  -- Stock already here is never added to again: a second file (or the same
  -- one twice) would count it twice. Counts are corrected with a stock count.
  -- With several stores (0163), a store where the product has no history yet
  -- gets the file's quantity as its opening stock.
  if v_qty is not null and v_frame is null and v_frame_status <> 'demo' and v_qty > 0
     and import_opening_stock_here(p_batch, target_id) then
    v_changes := v_changes || (case when v_cat.serialized
                                    then format('%s frame%s', trim_scale(v_qty), case when v_qty = 1 then '' else 's' end)
                                    else format('%s on hand', trim_scale(v_qty)) end || v_at);
  elsif v_qty is not null and v_frame is null and v_frame_status <> 'demo' then
    select on_hand into v_on_hand from location_stock where product_id = target_id and location_id = p_batch.location_id;
    if v_on_hand is distinct from v_qty then
      v_notes := v_notes || format('stock stays at %s (file: %s); correct it with a stock count', trim_scale(v_on_hand), trim_scale(v_qty));
    end if;
  end if;

  if cardinality(v_changes) = 0 then
    action := 'skip';
    message := concat_ws(' · ', 'Already here, no changes', nullif(array_to_string(v_notes, ' · '), ''));
  else
    action := 'update';
    message := concat_ws(' · ', 'Update: ' || array_to_string(v_changes, ', '), nullif(array_to_string(v_notes, ' · '), ''));
  end if;
end;
$function$;
revoke all on function import_check_product(import_batches,jsonb) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.import_post_product(p_batch import_batches, p_data jsonb, p_action text, p_target uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_note        text := 'Import IMP-' || p_batch.number;
  v_category_id uuid := import_category_id(import_text(p_data -> 'category'));
  v_attrs       jsonb;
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
  v_attrs := import_typed_attributes(
    import_category_fields(p_batch, v_category_id, import_text(p_data -> 'category')),
    coalesce(p_data -> 'attributes', '{}'));
  if v_product_id is null then
    perform import_add_enum_values(v_category_id, v_attrs);
  end if;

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

    perform import_opening_stock(p_batch, v_product_id, v_serialized, v_qty, v_cost, v_frame_status, v_note);
  elsif p_action = 'update' then
    update products
       set sell_price    = coalesce(v_price, sell_price),
           cost          = coalesce(v_cost, cost),
           reorder_point = coalesce(v_reorder, reorder_point),
           sku           = coalesce(v_sku, sku),
           barcode       = coalesce(barcode, v_barcode),
           vendor_id     = coalesce(v_vendor_id, vendor_id),
           vendor_sku    = coalesce(v_vendor_sku, vendor_sku)
     where id = v_product_id;
  end if;

  -- Opening stock for a product already here, at a store where it has none
  -- yet (several stores only, 0163).
  if p_target is not null and v_frame is null and v_frame_status <> 'demo' and coalesce(v_qty, 0) > 0
     and import_opening_stock_here(p_batch, v_product_id) then
    perform import_opening_stock(p_batch, v_product_id, (select is_serialized from products where id = v_product_id),
                                 v_qty, v_cost, v_frame_status, v_note);
  end if;

  -- Demo frames of a product already here: up to the file's count (0145).
  if p_target is not null and v_frame is null and v_frame_status = 'demo' and coalesce(v_qty, 0) > 0
     and (select is_serialized from products where id = v_product_id) then
    insert into product_units (product_id, status, note, location_id)
    select v_product_id, 'demo', v_note, p_batch.location_id
      from generate_series(1, v_qty::integer - (select count(*)::integer from product_units
                                                where product_id = v_product_id and status in ('demo', 'assigned')
                                                  and location_id = p_batch.location_id));
  end if;

  if v_frame is not null and not exists (
       select 1 from product_units u
        where u.product_id = v_product_id and barcode_canonical(u.barcode) = barcode_canonical(v_frame)) then
    insert into product_units (product_id, barcode, status, note, location_id)
    values (v_product_id, v_frame, v_frame_status, v_note, p_batch.location_id);
  end if;

  return v_product_id;
end;
$function$;
revoke all on function import_post_product(import_batches,jsonb,text,uuid) from public, anon, authenticated;

