-- =============================================================================
-- 0146_import_matching_fixes.sql — an import never mixes up two products or two
-- customers (AceStock, 6E code review: findings 1, 2, 5, 9, 10, 11)
--
--   1. Products: a row found by name alone never matches a product whose UPC or
--      SKU differs from the file's (two grip colours with one name stay two
--      products). A product's UPC is never replaced; a SKU match with another
--      UPC is an error, and so is a name several products share.
--   2. Customers: a shared phone isn't enough. The last name must be the same
--      and the first name the same or a short form of it (Pat, Patricia);
--      otherwise the row is a separate customer, and the preview says whose
--      phone it shares. An email that belongs to someone with another first
--      name is an error. Numbers like 555-555-5555 never match.
--   3. Fields are saved the way the product page saves them (numbers as
--      numbers, yes/no as true/false), so an import finds products made by hand.
--   4. "12,50" is an error, not 1250: a comma only separates thousands.
--   5. A vendor that's new is set on a product that had none (it was added but
--      not set).
--   6. A demo out with a customer counts as a demo, so the same demo list never
--      adds it again; "demo" in a category not tracked one by one is an error.
--   7. A matched customer's tax exemption is never changed.
--   8. Values too big or too long for the shop's records are errors up front.
-- The check and post functions are restated from 0144/0145 with only these
-- changes. Re-runnable.
-- =============================================================================

-- A row's number: null when blank, NaN when it isn't one. "$1,299.00" and
-- "12.5" read as numbers; "about 3" and "12,50" don't.
create or replace function import_number(p_value jsonb)
returns numeric
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
           when import_text(p_value) is null then null
           when import_text(p_value) ~ '^-?\$?([0-9]+|[0-9]{1,3}(,[0-9]{3})+)(\.[0-9]+)?$'
             then replace(replace(import_text(p_value), '$', ''), ',', '')::numeric
           else 'NaN'::numeric
         end;
$$;

-- A row's yes/no; null when blank or neither.
create or replace function import_bool(p_value jsonb)
returns boolean
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
           when lower(import_text(p_value)) in ('yes', 'y', 'true', 't', '1') then true
           when lower(import_text(p_value)) in ('no', 'n', 'false', 'f', '0') then false
         end;
$$;

-- A row's fields as the product page saves them, by each field's type; blanks
-- left out. The values were checked first (import_check_product).
create or replace function import_typed_attributes(p_fields jsonb, p_attributes jsonb)
returns jsonb
language sql
immutable
set search_path = public, pg_temp
as $$
  select coalesce(jsonb_object_agg(a.key,
           case p_fields -> a.key ->> 'value_type'
             when 'number' then to_jsonb(trim_scale(import_number(a.value)))
             when 'bool' then to_jsonb(import_bool(a.value))
             else to_jsonb(import_text(a.value))
           end), '{}')
    from jsonb_each(p_attributes) a
   where import_text(a.value) is not null;
$$;

-- The products with a row's category, brand, name and fields whose UPC and
-- SKU don't say otherwise: a code on both sides must be the same.
-- ("is not distinct from" keeps the lookup on the name's index, not the
-- category's, which would read the whole category for every row.)
create or replace function import_product_name_matches(p_category_id uuid, p_brand text, p_name text,
                                                       p_attributes jsonb, p_sku text, p_barcode text)
returns setof uuid
language sql
stable
set search_path = public, pg_temp
as $$
  select p.id from products p
   where p.category_id is not distinct from p_category_id
     and lower(coalesce(p.brand, '')) = lower(coalesce(p_brand, ''))
     and lower(p.name) = lower(p_name)
     and p.attributes = p_attributes
     and (p.barcode is null or p_barcode is null or barcode_canonical(p.barcode) = barcode_canonical(p_barcode))
     and (p.sku is null or p_sku is null or p.sku = p_sku)
   order by p.created_at;
$$;

-- The existing product a row is: same UPC, else same SKU, else the same name
-- (above).
create or replace function import_product_match(p_category_id uuid, p_brand text, p_name text,
                                                p_attributes jsonb, p_sku text, p_barcode text)
returns uuid
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(
    (select p.id from products p
      where p_barcode is not null and p.barcode is not null
        and barcode_canonical(p.barcode) = barcode_canonical(p_barcode)
      limit 1),
    (select p.id from products p where p_sku is not null and p.sku = p_sku limit 1),
    (select m from import_product_name_matches(p_category_id, p_brand, p_name, p_attributes, p_sku, p_barcode) m limit 1));
$$;

-- What posting one product row would do, and why (0145, with the changes above).
create or replace function import_check_product(p_batch import_batches, p_data jsonb,
                                                out action text, out message text, out target_id uuid)
language plpgsql
stable
set search_path = public, pg_temp
as $$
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
           when not v_cat.serialized and coalesce(v_qty, 0) > 0 then format('%s on hand', trim_scale(v_qty)) end,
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
    v_changes := v_changes || format('adds frame %s%s', v_frame, case when v_frame_status = 'demo' then ' (demo)' else '' end);
  end if;
  -- Demo frames (0145) are brought up to the file's count, never past it, so
  -- a demo list for models already for sale adds its demos once. A demo out
  -- with a customer ('assigned') still counts.
  if v_cat.serialized and v_frame is null and v_frame_status = 'demo' and v_qty is not null then
    select count(*) into v_demo_now from product_units where product_id = target_id and status in ('demo', 'assigned');
    if v_qty > v_demo_now then
      v_changes := v_changes || format('adds %s demo frame%s', v_qty - v_demo_now, case when v_qty - v_demo_now = 1 then '' else 's' end);
    end if;
  end if;

  -- Stock already here is never added to again: a second file (or the same
  -- one twice) would count it twice. Counts are corrected with a stock count.
  if v_qty is not null and v_frame is null and v_frame_status <> 'demo' then
    select on_hand into v_on_hand from product_stock where product_id = target_id;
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

    if not v_serialized and coalesce(v_qty, 0) > 0 then
      perform receive_stock(v_product_id, v_qty, v_cost, null, v_note);
    elsif v_serialized and v_frame is null and coalesce(v_qty, 0) > 0 then
      insert into product_units (product_id, status, note)
      select v_product_id, v_frame_status, v_note from generate_series(1, v_qty::integer);
    end if;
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

  -- Demo frames of a product already here: up to the file's count (0145).
  if p_target is not null and v_frame is null and v_frame_status = 'demo' and coalesce(v_qty, 0) > 0
     and (select is_serialized from products where id = v_product_id) then
    insert into product_units (product_id, status, note)
    select v_product_id, 'demo', v_note
      from generate_series(1, v_qty::integer - (select count(*)::integer from product_units
                                                where product_id = v_product_id and status in ('demo', 'assigned')));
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

-- The last 10 digits of a phone number, for matching; null when too short or a
-- placeholder of one digit (555-555-5555).
create or replace function import_phone_key(p_phone text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select case when char_length(d) >= 7 and right(d, 10) !~ '^(\d)\1*$' then right(d, 10) end
    from (select regexp_replace(coalesce(p_phone, ''), '\D', '', 'g') as d) digits;
$$;

-- Whether two first names can be one person's: the same, or one the start of
-- the other (Pat, Patricia). A missing name only fits a missing name.
create or replace function import_same_first_name(p_a text, p_b text)
returns boolean
language sql
immutable
set search_path = public, pg_temp
as $$
  select case when a = '' or b = '' then a = b else starts_with(a, b) or starts_with(b, a) end
    from (select lower(btrim(coalesce(p_a, ''))) as a, lower(btrim(coalesce(p_b, ''))) as b) names;
$$;

-- The customer already here a row is: same email and first name, else same
-- phone and full name.
drop function if exists import_customer_match(text, text);
create or replace function import_customer_match(p_first text, p_last text, p_email text, p_phone text)
returns uuid
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(
    (select c.id from customers c
      where p_email is not null and lower(btrim(c.email)) = lower(p_email)
        and import_same_first_name(c.first_name, p_first)
      order by c.is_active desc, c.created_at limit 1),
    (select c.id from customers c
      where import_phone_key(p_phone) is not null and import_phone_key(c.phone_number) = import_phone_key(p_phone)
        and lower(btrim(coalesce(c.last_name, ''))) = lower(btrim(coalesce(p_last, '')))
        and import_same_first_name(c.first_name, p_first)
      order by c.is_active desc, c.created_at limit 1));
$$;

-- What posting one customer row would do, and why (0144, with the changes above).
create or replace function import_check_customer(p_data jsonb,
                                                 out action text, out message text, out target_id uuid)
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_first     text := import_text(p_data -> 'first_name');
  v_last      text := import_text(p_data -> 'last_name');
  v_phone     text := import_text(p_data -> 'phone');
  v_email     text := import_text(p_data -> 'email');
  v_exempt_id text := import_text(p_data -> 'tax_exempt_id');
  v_notes     text := import_text(p_data -> 'player_notes');
  v_credit    numeric := import_number(p_data -> 'store_credit');
  v_card      text := import_text(p_data -> 'gift_card_code');
  v_card_bal  numeric := import_number(p_data -> 'gift_card_balance');
  v_r_brand   text := import_text(p_data -> 'racquet_brand');
  v_r_model   text := import_text(p_data -> 'racquet_model');
  v_r_grip    text := import_text(p_data -> 'racquet_grip');
  v_r_barcode text := import_text(p_data -> 'racquet_barcode');
  v_customer  customers%rowtype;
  v_owner     text;
  v_card_id   uuid;
  v_has_racquet boolean;
  v_changes   text[] := '{}';
  v_notes_out text[] := '{}';
  v_other     text;
begin
  if v_first is null and v_last is null then
    action := 'error'; message := 'No name'; return;
  end if;
  if char_length(coalesce(v_first, '')) > 100 or char_length(coalesce(v_last, '')) > 100 then
    action := 'error'; message := 'The name is too long'; return;
  end if;
  if v_email is not null and not is_valid_email(v_email) then
    action := 'error'; message := format('"%s" isn''t an email address', v_email); return;
  end if;
  if v_phone is not null and char_length(v_phone) > 40 then
    action := 'error'; message := 'The phone number is too long'; return;
  end if;
  if v_exempt_id is not null and char_length(v_exempt_id) > 50 then
    action := 'error'; message := 'The tax exempt ID is too long'; return;
  end if;
  if char_length(coalesce(v_notes, '')) > 500 then
    action := 'error'; message := 'The notes are longer than 500 characters'; return;
  end if;
  if v_credit = 'NaN' or v_card_bal = 'NaN' then
    action := 'error';
    message := 'Not a number: ' || concat_ws(', ',
      case when v_credit = 'NaN' then format('store credit "%s"', import_text(p_data -> 'store_credit')) end,
      case when v_card_bal = 'NaN' then format('gift card balance "%s"', import_text(p_data -> 'gift_card_balance')) end);
    return;
  end if;
  if v_credit < 0 or v_card_bal < 0 or v_credit <> round(v_credit, 2) or v_card_bal <> round(v_card_bal, 2) then
    action := 'error'; message := 'Store credit and gift card balances must be whole cents, not below zero'; return;
  end if;
  if v_credit > 9999999999.99 or v_card_bal > 9999999999.99 then
    action := 'error'; message := 'A store credit or gift card balance is too big: check the column'; return;
  end if;
  if v_card_bal > 0 and v_card is null then
    action := 'error'; message := 'A gift card balance needs the card''s code'; return;
  end if;
  if (v_r_barcode is not null or v_r_grip is not null) and v_r_model is null then
    action := 'error'; message := 'A racquet needs its model'; return;
  end if;

  target_id := import_customer_match(v_first, v_last, v_email, v_phone);
  if target_id is null then
    -- Someone else with this email or phone: never mixed up with them (0146).
    select trim(c.first_name || ' ' || c.last_name) into v_other from customers c
     where v_email is not null and lower(btrim(c.email)) = lower(v_email) limit 1;
    if v_other is not null then
      action := 'error';
      message := format('%s is already %s''s email: fix the name or leave the email blank', v_email, v_other);
      return;
    end if;
    select trim(c.first_name || ' ' || c.last_name) into v_other from customers c
     where import_phone_key(c.phone_number) = import_phone_key(v_phone) limit 1;
  end if;

  if v_card is not null then
    select id into v_card_id from gift_cards where barcode_canonical(code) = barcode_canonical(v_card);
    if v_card_id is null then
      v_owner := barcode_owner(v_card, 'gift_cards', null);
      if v_owner is not null then
        action := 'error'; message := format('Gift card code %s is already %s', v_card, v_owner); return;
      end if;
    end if;
  end if;
  if v_r_barcode is not null then
    v_owner := barcode_owner(v_r_barcode, 'customer_rackets',
                             (select r.id from customer_rackets r
                               where r.customer_id = target_id and r.is_active
                                 and barcode_canonical(r.barcode) = barcode_canonical(v_r_barcode)));
    if v_owner is not null then
      action := 'error'; message := format('Racquet tag %s is already %s', v_r_barcode, v_owner); return;
    end if;
  end if;

  v_has_racquet := v_r_model is not null and exists (
    select 1 from customer_rackets r
     where r.customer_id = target_id and r.is_active
       and ((v_r_barcode is not null and barcode_canonical(r.barcode) = barcode_canonical(v_r_barcode))
            or (v_r_barcode is null and lower(coalesce(r.brand, '')) = lower(coalesce(v_r_brand, ''))
                and lower(r.model) = lower(v_r_model))));

  if target_id is null then
    action := 'new';
    message := concat_ws(' · ', 'New customer',
      case when v_exempt_id is not null then 'tax exempt' end,
      case when v_credit > 0 then format('%s store credit', to_char(v_credit, 'FM$999,999,990.00')) end,
      case when v_card is not null and v_card_id is null
           then format('gift card %s%s', v_card,
                       case when v_card_bal > 0 then ' ' || to_char(v_card_bal, 'FM$999,999,990.00') else '' end) end,
      case when v_card_id is not null then format('gift card %s is already here, left as it is', v_card) end,
      case when v_r_model is not null then format('racquet %s', trim(coalesce(v_r_brand || ' ', '') || v_r_model)) end,
      case when v_other is not null then format('same phone as %s, added separately', v_other) end);
    return;
  end if;

  select * into v_customer from customers where id = target_id;
  if v_phone is not null and v_customer.phone_number is null then v_changes := v_changes || 'phone'::text; end if;
  if v_email is not null and v_customer.email is null then v_changes := v_changes || 'email'::text; end if;
  if v_notes is not null and v_customer.player_notes is null then v_changes := v_changes || 'notes'::text; end if;
  if v_card is not null and v_card_id is null then v_changes := v_changes || format('gift card %s', v_card); end if;
  if v_r_model is not null and not v_has_racquet then
    v_changes := v_changes || format('racquet %s', trim(coalesce(v_r_brand || ' ', '') || v_r_model));
  end if;
  -- Not exempt here may be someone's decision, so an import never turns it on.
  if v_exempt_id is not null and not v_customer.tax_exempt then
    v_notes_out := v_notes_out || 'tax exemption not changed: set it on their page'::text;
  end if;
  if v_credit > 0 then
    v_notes_out := v_notes_out || 'store credit not added: they''re already here'::text;
  end if;
  if not v_customer.is_active and cardinality(v_changes) > 0 then
    action := 'error'; message := format('%s %s is inactive', v_customer.first_name, v_customer.last_name); return;
  end if;

  if cardinality(v_changes) = 0 then
    action := 'skip';
    message := concat_ws(' · ', format('Already here (%s %s), no changes', v_customer.first_name, v_customer.last_name),
                         nullif(array_to_string(v_notes_out, ' · '), ''));
  else
    action := 'update';
    message := concat_ws(' · ', format('%s %s: adds %s', v_customer.first_name, v_customer.last_name,
                                       array_to_string(v_changes, ', ')),
                         nullif(array_to_string(v_notes_out, ' · '), ''));
  end if;
end;
$$;

-- Posts one customer row after it was checked; returns the customer. Internal.
create or replace function import_post_customer(p_batch import_batches, p_data jsonb, p_action text, p_target uuid)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_note      text := 'Import IMP-' || p_batch.number;
  v_phone     text := import_text(p_data -> 'phone');
  v_email     text := import_text(p_data -> 'email');
  v_exempt_id text := import_text(p_data -> 'tax_exempt_id');
  v_notes     text := import_text(p_data -> 'player_notes');
  v_credit    numeric := import_number(p_data -> 'store_credit');
  v_card      text := import_text(p_data -> 'gift_card_code');
  v_card_bal  numeric := import_number(p_data -> 'gift_card_balance');
  v_r_model   text := import_text(p_data -> 'racquet_model');
  v_r_brand   text := import_text(p_data -> 'racquet_brand');
  v_r_barcode text := import_text(p_data -> 'racquet_barcode');
  v_id        uuid := p_target;
  v_card_id   uuid;
begin
  if v_id is null then
    insert into customers (first_name, last_name, phone_number, email, tax_exempt, tax_exempt_id, player_notes)
    values (coalesce(import_text(p_data -> 'first_name'), ''), coalesce(import_text(p_data -> 'last_name'), ''),
            v_phone, v_email, v_exempt_id is not null, v_exempt_id, v_notes)
    returning id into v_id;
    if v_credit > 0 then
      perform add_store_credit(v_id, v_credit, v_note);
    end if;
  elsif p_action = 'update' then
    update customers
       set phone_number  = coalesce(phone_number, v_phone),
           email         = coalesce(email, v_email),
           player_notes  = coalesce(player_notes, v_notes)
     where id = v_id;
  end if;

  if v_card is not null and not exists (select 1 from gift_cards where barcode_canonical(code) = barcode_canonical(v_card)) then
    v_card_id := ensure_gift_card(v_card, v_id);
    if v_card_bal > 0 then
      perform adjust_gift_card(v_card_id, v_card_bal, v_note);
    end if;
  end if;

  if v_r_model is not null and not exists (
       select 1 from customer_rackets r
        where r.customer_id = v_id and r.is_active
          and ((v_r_barcode is not null and barcode_canonical(r.barcode) = barcode_canonical(v_r_barcode))
               or (v_r_barcode is null and lower(coalesce(r.brand, '')) = lower(coalesce(v_r_brand, ''))
                   and lower(r.model) = lower(v_r_model)))) then
    insert into customer_rackets (customer_id, brand, model, grip_size, barcode)
    values (v_id, v_r_brand, v_r_model, import_text(p_data -> 'racquet_grip'), v_r_barcode);
  end if;

  return v_id;
end;
$$;

revoke all on function import_number(jsonb), import_bool(jsonb), import_typed_attributes(jsonb, jsonb),
  import_product_name_matches(uuid, text, text, jsonb, text, text),
  import_product_match(uuid, text, text, jsonb, text, text),
  import_check_product(import_batches, jsonb), import_post_product(import_batches, jsonb, text, uuid),
  import_phone_key(text), import_same_first_name(text, text), import_customer_match(text, text, text, text),
  import_check_customer(jsonb), import_post_customer(import_batches, jsonb, text, uuid)
  from public, anon, authenticated;

-- The lookups above, for shops with thousands of products and customers.
-- Adding a customer works out their phone key for its index, so staff may run
-- that one (it only reads the digits it's given).
grant execute on function import_phone_key(text) to authenticated;
create index if not exists idx_products_import_name   on products (lower(name), category_id);
create index if not exists idx_customers_import_email on customers (lower(btrim(email)));
create index if not exists idx_customers_import_phone on customers (import_phone_key(phone_number));
